/// The tool surface of the fact graph (spec 04 and 15): named tools with JSON
/// input schemas, each calling the engine's services.
///
/// The registry is transport-free: it lists tools and calls them with a map of
/// arguments, returning a JSON-safe map. Exposing them over MCP (stdio, SSE,
/// streamable HTTP) is the job of an MCP server adapter, which registers each
/// [FactGraphTool] under its name and passes the arguments through.
///
/// Every call returns `{ok: true, ...}` or `{ok: false, error: {code,
/// message}}`; a tool never throws to its caller. A call that carries an
/// `idempotencyKey` runs once per key (when the runtime has an idempotency
/// service): a repeat returns the first response with `replayed: true`.
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../domain/entities/candidate.dart';
import '../domain/entities/evaluation_run.dart';
import '../domain/entities/relation.dart';
import '../domain/entities/rubric.dart';
import '../domain/entities/fact_policy.dart' show FactPolicy, PolicyType;
import '../domain/entities/claim.dart' show ClaimStatus;
import '../domain/entities/response_validation.dart' show ValidationResult;
import '../domain/entities/fragment.dart'
    show Fragment, ExtractorType, ExtractionMethod;
import '../ports/profile_storage_port.dart';
import '../domain/entities/pattern.dart'
    show Pattern, PatternScope, PatternStatus;
import '../domain/entities/extraction_rule.dart' show RuleStatus;
import '../services/bridge_feedback.dart' show ClassificationFeedbackAction;
import '../services/evidence_governance.dart'
    show SupersessionType, DeletionReason;
import '../services/summary_refresh_service.dart' show RefreshModifier;
import '../domain/entities/automation.dart';
import '../domain/entities/evidence.dart' show EvidenceSourceType;
import '../domain/entities/skill.dart';
import '../domain/entities/summary_node.dart';
import '../domain/entities/view.dart';
import '../ports/storage_port.dart';
import '../integrity/integrity_gate.dart' show IntegrityViolationError;
import '../runtime/fact_graph_runtime.dart';
import '../services/fact_graph_service.dart'
    show
        CandidateIncompleteError,
        FactAlreadySupersededError,
        ArchivedFactError;
import 'tool_workflow.dart';
import '../services/skill_run_service.dart' show SkillTestCase;
import '../domain/entities/claim_signal.dart';
import '../services/claim_extractor.dart';
import '../services/rubric_explainer.dart';
import '../services/text_terms.dart';
import '../services/context_builder.dart';
import '../services/claim_pattern_mining.dart';
import '../services/automation_service.dart';
import '../services/classification_service.dart';
import '../services/ingestion_source.dart'
    show IngestionInput, ExtractionConfig;
import '../services/llm_reduction_service.dart';
import '../services/skill_ops_service.dart' show SkillExecutionResult;
import '../domain/entities/disambiguation_decision.dart';

typedef ToolHandler = Future<Map<String, dynamic>> Function(
    Map<String, dynamic> args);

class FactGraphTool {
  const FactGraphTool({
    required this.name,
    required this.description,
    required this.inputSchema,
    required this.handler,
    this.mutates = false,
  });

  /// `factgraph.<group>.<action>`.
  final String name;
  final String description;

  /// JSON Schema of the arguments.
  final Map<String, dynamic> inputSchema;
  final ToolHandler handler;

  /// Whether the tool changes data (and so honours `idempotencyKey`).
  final bool mutates;

  List<String> get required =>
      [for (final r in (inputSchema['required'] as List? ?? const [])) '$r'];
}

/// A tool argument was missing or malformed.
class ToolArgumentError extends ArgumentError {
  ToolArgumentError(String message) : super(message);
}

Map<String, dynamic> _schema(Map<String, Map<String, dynamic>> props,
        [List<String> required = const []]) =>
    {
      'type': 'object',
      'properties': {
        ...props,
        'idempotencyKey': {'type': 'string'},
      },
      if (required.isNotEmpty) 'required': required,
    };

const _str = {'type': 'string'};
const _num = {'type': 'number'};
const _int = {'type': 'integer'};
const _bool = {'type': 'boolean'};
const _obj = {'type': 'object'};
const _strList = {
  'type': 'array',
  'items': {'type': 'string'}
};

/// Make [v] JSON-safe: entities by their `toJson`, dates as ISO strings,
/// enums by name.
Object? toJsonSafe(Object? v) {
  if (v == null || v is String || v is num || v is bool) return v;
  if (v is DateTime) return v.toUtc().toIso8601String();
  if (v is Enum) return v.name;
  if (v is Map)
    return {for (final e in v.entries) '${e.key}': toJsonSafe(e.value)};
  if (v is Iterable) return [for (final e in v) toJsonSafe(e)];
  try {
    return toJsonSafe((v as dynamic).toJson());
  } on NoSuchMethodError {
    // A value with no JSON form would otherwise reach the caller as its
    // `toString`; fail so the missing `toJson` is found.
    throw StateError(
        '${v.runtimeType} has no toJson, so a tool cannot return it');
  }
}

/// A tool call failed with a specific code (`INVALID_CURSOR`, ...).
class ToolError implements Exception {
  ToolError(this.code, this.message);
  final String code, message;
}

const _paginationProps = <String, Map<String, dynamic>>{
  'paginationMode': {
    'type': 'string',
    'enum': ['offset', 'cursor'],
    'default': 'offset'
  },
  'limit': {'type': 'integer', 'minimum': 0, 'maximum': 100, 'default': 20},
  'offset': {'type': 'integer', 'minimum': 0, 'default': 0},
  'cursor': {'type': 'string'},
  'direction': {
    'type': 'string',
    'enum': ['forward', 'backward'],
    'default': 'forward'
  },
};

class FactGraphToolkit {
  FactGraphToolkit(
    this.runtime, {
    this.defaultWorkspaceId = 'default',
    this.automationExecutor,
    this.contentResolver,
    this.claimLlm,
    DateTime Function()? clock,
    WorkflowRegistry? workflows,
  })  : _clock = clock ?? DateTime.now,
        workflows = workflows ?? WorkflowRegistry() {
    for (final d in builtInWorkflowDefinitions().values) {
      final w = ToolWorkflow.fromJson((d as Map).cast<String, dynamic>());
      if (this.workflows.get(w.id) == null) this.workflows.register(w);
    }
    _register();
  }

  /// The workflows `workflow.execute` can run by id (the two built-in patterns
  /// of the specification and any registered).
  final WorkflowRegistry workflows;

  final FactGraphRuntime runtime;
  final String defaultWorkspaceId;

  /// Runs due automations for `factgraph.automation.rundue`. Without one the
  /// tool only reports what is due (a dry run).
  final AutomationExecutor? automationExecutor;

  /// Fetches the content a `contentRef` names (stored content the host holds).
  final Future<String> Function(String contentRef)? contentResolver;

  /// A model that finds claims in text (the host's), for `claim.extract`.
  final LlmClaimExtractor? claimLlm;
  final DateTime Function() _clock;
  final Map<String, FactGraphTool> _tools = {};
  final Map<String, List<Map<String, Object?>>> _queueHistory = {};

  /// Extracts claims for `claim.extract`; give one with a model to enable the
  /// `llm` and `hybrid` modes' model step.
  late final TextClaimExtractor claimExtractor =
      TextClaimExtractor(llm: claimLlm);
  late final ToolWorkflowExecutor _workflowExecutor = ToolWorkflowExecutor(
    call: (name, args) => call(name, args),
    registry: workflows,
    knownTools: _tools.keys.toSet(),
    clock: _clock,
  );

  /// All tools, by name.
  List<FactGraphTool> get tools => _tools.values.toList();
  FactGraphTool? tool(String name) => _tools[name];

  /// Call a tool. Never throws: failures come back as `{ok: false, error}`.
  Future<Map<String, dynamic>> call(String name,
      [Map<String, dynamic> args = const {}]) async {
    final t = _tools[name];
    if (t == null) {
      return _fail('unknown_tool', 'No tool named $name');
    }
    try {
      for (final r in t.required) {
        if (args[r] == null) throw ToolArgumentError('$r is required');
      }
      final key = args['idempotencyKey'] as String?;
      final idem = runtime.idempotencyService;
      if (t.mutates && key != null && idem != null) {
        final r = await idem.execute(key, name, () async => t.handler(args));
        return {...r.response, if (r.replayed) 'replayed': true};
      }
      return await t.handler(args);
    } on ToolError catch (e) {
      return _fail(e.code, e.message);
    } on ToolArgumentError catch (e) {
      return _fail('invalid_argument', e.message.toString());
    } on ArgumentError catch (e) {
      final m = '${e.message}';
      return _fail(
          RegExp(r'not found', caseSensitive: false).hasMatch(m)
              ? 'NOT_FOUND'
              : 'invalid_argument',
          m);
    } on OperationInProgress catch (e) {
      return _fail('in_progress', e.message);
    } on FactAlreadySupersededError catch (e) {
      return _fail('ALREADY_SUPERSEDED', e.message);
    } on ArchivedFactError catch (e) {
      return _fail('ARCHIVED_FACT', e.message);
    } on CandidateIncompleteError catch (e) {
      return _fail('CANDIDATE_NOT_READY', e.message);
    } on IntegrityViolationError catch (e) {
      return _fail('VALIDATION_FAILED', e.message);
    } on StateError catch (e) {
      return _fail('conflict', e.message);
    } catch (e) {
      return _fail('error', '$e');
    }
  }

  Map<String, dynamic> _fail(String code, String message) => {
        'ok': false,
        'error': {'code': code, 'message': message},
      };

  Map<String, dynamic> _ok(Map<String, Object?> data) => {
        'ok': true,
        ...{for (final e in data.entries) e.key: toJsonSafe(e.value)}
      };

  String _ws(Map<String, dynamic> a) =>
      (a['workspaceId'] as String?) ?? defaultWorkspaceId;

  String _need(Map<String, dynamic> a, String k) {
    final v = a[k];
    if (v is! String || v.isEmpty) throw ToolArgumentError('$k is required');
    return v;
  }

  DateTime _date(Map<String, dynamic> a, String k) {
    final d = DateTime.tryParse('${a[k]}');
    if (d == null) throw ToolArgumentError('$k must be an ISO date');
    return d;
  }

  Map<String, dynamic> _executionJson(SkillExecutionResult r) => {
        'executionId': r.executionId,
        'skillId': r.skillId,
        'input': r.input,
        'output': r.output,
        'durationMs': r.durationMs,
        'success': r.success,
        'error': r.error,
      };

  /// The fragments with these ids in the workspace (or of [evidenceId] when
  /// given; without ids, all of that evidence's fragments).
  Future<List<Fragment>> _fragmentsByIds(
      String workspaceId, List<String>? ids, String? evidenceId) async {
    final r = runtime;
    if (evidenceId != null) {
      final all = await r.evidenceService.getFragments(evidenceId);
      return [
        for (final f in all)
          if (ids == null || ids.contains(f.fragmentId)) f
      ];
    }
    if (ids == null || ids.isEmpty) return const [];
    // Each fragment by its id (the store's fragment lookup when it has one;
    // else the evidence of the workspace is read).
    final out = <Fragment>[];
    for (final id in {...ids}) {
      final f = await findFragmentById(r.evidenceStorage, id,
          workspaceId: workspaceId);
      if (f == null) throw ArgumentError('Fragment not found: $id');
      out.add(f);
    }
    return out;
  }

  Map<String, Object?> _candidateOut(Candidate c, {bool withAudit = false}) => {
        'candidateId': c.candidateId,
        'status': c.status.name,
        'fieldBag': {for (final e in c.fields.entries) e.key: e.value.value},
        'updatedAt': c.updatedAt,
        if (withAudit && c.auditTrail.isNotEmpty)
          'auditEntry': c.auditTrail.last,
        'candidate': c,
      };

  static const _cursorLifetime = Duration(hours: 24);

  String _encodeCursor(String pk, String dir) {
    final ts = _clock().toUtc().toIso8601String();
    final chk = sha256
        .convert(utf8.encode('1|$pk|$ts|$dir'))
        .toString()
        .substring(0, 12);
    return base64Url.encode(utf8.encode(
        jsonEncode({'v': 1, 'pk': pk, 'ts': ts, 'dir': dir, 'chk': chk})));
  }

  ({String pk, String dir}) _decodeCursor(String cursor) {
    try {
      final m = jsonDecode(utf8.decode(base64Url.decode(cursor)))
          as Map<String, dynamic>;
      final pk = m['pk'] as String,
          ts = m['ts'] as String,
          dir = m['dir'] as String;
      final chk = sha256
          .convert(utf8.encode('${m['v']}|$pk|$ts|$dir'))
          .toString()
          .substring(0, 12);
      if (m['v'] != 1 || chk != m['chk'])
        throw const FormatException('checksum');
      if (_clock().difference(DateTime.parse(ts)) > _cursorLifetime) {
        throw ToolError('CURSOR_EXPIRED', 'The cursor is older than 24 hours');
      }
      return (pk: pk, dir: dir);
    } on ToolError {
      rethrow;
    } catch (_) {
      throw ToolError('INVALID_CURSOR', 'The cursor is malformed');
    }
  }

  /// A page of [all] as the specification's pagination output: `items`,
  /// `total`, `hasMore`, `pagination {nextCursor, prevCursor, currentOffset}`.
  /// Items are ordered by [key] so pages are stable. Offset mode takes `limit`
  /// (default 20, at most 100) and `offset` (at most 10000); cursor mode takes
  /// a `cursor` from an earlier page and a `direction`.
  Map<String, dynamic> _page<T>(
    List<T> all,
    Map<String, dynamic> a, {
    required String Function(T) key,
  }) {
    final limit = (a['limit'] as num?)?.toInt() ?? 20;
    if (limit < 0 || limit > 100) {
      throw ToolError('LIMIT_EXCEEDED', 'limit must be between 0 and 100');
    }
    final sorted = [...all]..sort((x, y) => key(x).compareTo(key(y)));
    final mode = (a['paginationMode'] as String?) ?? 'offset';
    List<T> items;
    bool hasMore;
    Map<String, dynamic> pagination;
    if (mode == 'cursor') {
      final backward = a['direction'] == 'backward';
      var from = 0, to = sorted.length;
      final cursor = a['cursor'] as String?;
      if (cursor != null) {
        final c = _decodeCursor(cursor);
        if (backward) {
          to = sorted.where((e) => key(e).compareTo(c.pk) < 0).length;
          from = (to - limit).clamp(0, to);
        } else {
          from = sorted.where((e) => key(e).compareTo(c.pk) <= 0).length;
          to = (from + limit).clamp(0, sorted.length);
        }
      } else if (backward) {
        from = (sorted.length - limit).clamp(0, sorted.length);
      } else {
        to = limit.clamp(0, sorted.length);
      }
      items = sorted.sublist(from, to);
      hasMore = backward ? from > 0 : to < sorted.length;
      pagination = {
        'nextCursor': items.isNotEmpty && to < sorted.length
            ? _encodeCursor(key(items.last), 'f')
            : null,
        'prevCursor': items.isNotEmpty && from > 0
            ? _encodeCursor(key(items.first), 'b')
            : null,
      };
    } else {
      final offset = (a['offset'] as num?)?.toInt() ?? 0;
      if (offset > 10000) {
        throw ToolError(
            'OFFSET_TOO_LARGE', 'offset is over 10000; use cursor pagination');
      }
      final from = offset.clamp(0, sorted.length);
      final to = (from + limit).clamp(0, sorted.length);
      items = sorted.sublist(from, to);
      hasMore = to < sorted.length;
      pagination = {
        'currentOffset': offset,
        'nextCursor': items.isNotEmpty && hasMore
            ? _encodeCursor(key(items.last), 'f')
            : null,
      };
    }
    return _ok({
      'items': items,
      'total': sorted.length,
      'hasMore': hasMore,
      'pagination': pagination,
    });
  }

  void _add(String name, String description, Map<String, dynamic> schema,
      ToolHandler handler,
      {bool mutates = false}) {
    _tools[name] = FactGraphTool(
        name: name,
        description: description,
        inputSchema: schema,
        handler: handler,
        mutates: mutates);
  }

  void _register() {
    final r = runtime;
    final w = {'workspaceId': _str};

    // ---- evidence and fragments ----------------------------------------------------------
    _add(
        'factgraph.evidence.add',
        'Add new evidence to the system',
        _schema({
          ...w,
          'sourceType': {
            'type': 'string',
            'enum': ['text', 'image', 'file', 'message', 'api']
          },
          'content': _str,
          'contentRef': _str,
          'timestamp': _str,
          'extractedFragments': {
            'type': 'array',
            'items': _obj,
          },
          'metadata': _obj,
          'sourceId': _str,
        }, [
          'sourceType'
        ]), (a) async {
      var content = a['content'] as String?;
      final ref = a['contentRef'] as String?;
      if (content == null && ref != null) {
        final resolve = contentResolver;
        if (resolve == null) {
          throw ToolArgumentError(
              'contentRef needs a content resolver, and none is configured');
        }
        content = await resolve(ref);
      }
      if (content == null)
        throw ToolArgumentError('content or contentRef is required');
      final meta = (a['metadata'] as Map?)?.cast<String, dynamic>() ?? const {};
      final e = await r.evidenceService.ingestEvidence(IngestionInput(
        workspaceId: _ws(a),
        sourceId: (a['sourceId'] as String?) ??
            (meta['sourceId'] as String?) ??
            'tool:${a['sourceType']}',
        sourceType: EvidenceSourceType.fromString(_need(a, 'sourceType')),
        content: content,
        metadata: meta,
        author: (meta['author'] as String?) ?? a['author'] as String?,
        capturedAt: a['timestamp'] == null ? null : _date(a, 'timestamp'),
      ));
      final fragmentIds = <String>[];
      final made = <Fragment>[];
      for (final f in (a['extractedFragments'] as List?) ?? const []) {
        final fm = (f as Map).cast<String, dynamic>();
        final frag = await r.evidenceService.addFragment(
          e.evidenceId,
          ((fm['fields'] as Map?) ?? fm).cast<String, dynamic>(),
          confidence: (fm['confidence'] as num?)?.toDouble() ?? 1.0,
          extractor: ExtractorType.llm,
        );
        fragmentIds.add(frag.fragmentId);
        made.add(frag);
      }
      final proposed = made.isEmpty
          ? const <Candidate>[]
          : await r.factGraphService.proposeCandidates(_ws(a), made);
      return _ok({
        'evidenceId': e.evidenceId,
        'contentHash': e.contentHash,
        'createdAt': e.createdAt,
        'fragmentIds': fragmentIds,
        'candidateId': proposed.isEmpty ? null : proposed.first.candidateId,
        'metadata': e.metadata,
        'evidence': e,
      });
    }, mutates: true);
    _add('factgraph.evidence.get', 'Retrieve evidence by ID',
        _schema({'evidenceId': _str}, ['evidenceId']), (a) async {
      final e = await r.evidenceService.getEvidence(_need(a, 'evidenceId'));
      if (e == null) throw ArgumentError('Evidence not found');
      return _ok({
        'evidence': e,
        'metadata': {
          'status': e.status.name,
          'fragmentCount': e.fragmentIds.length,
          'ingestedAt': e.ingestedAt,
        },
      });
    });
    _add(
        'factgraph.evidence.search',
        'Query evidence by criteria',
        _schema({
          ...w,
          'query': _str,
          'sourceType': {
            'type': 'string',
            'enum': ['text', 'image', 'file', 'message', 'api']
          },
          'startDate': _str,
          'endDate': _str,
          'limit': {
            'type': 'integer',
            'minimum': 0,
            'maximum': 100,
            'default': 20
          },
          'offset': {'type': 'integer', 'minimum': 0, 'default': 0},
        }), (a) async {
      final list = await r.evidenceService.queryEvidence(EvidenceQuery(
        workspaceId: _ws(a),
        sourceType: a['sourceType'] == null
            ? null
            : EvidenceSourceType.fromString('${a['sourceType']}'),
        fromDate: a['startDate'] == null ? null : _date(a, 'startDate'),
        toDate: a['endDate'] == null ? null : _date(a, 'endDate'),
      ));
      final q = a['query'] as String?;
      final terms = q == null ? null : TextTerms.of(q);
      final hits = terms == null || terms.isEmpty
          ? list
          : [
              for (final e in list)
                if (terms.any(TextTerms.of(e.content).contains)) e,
            ];
      final page = _page(hits, a, key: (e) => e.evidenceId);
      return {
        ...page,
        'metadata': {'query': q}
      };
    });
    _add(
        'factgraph.fragment.extract',
        'Extract fragments from evidence',
        _schema({
          'evidenceId': _str,
          'mode': {
            'type': 'string',
            'enum': ['rule', 'ocr', 'llm', 'auto'],
            'default': 'auto'
          },
          'hints': _obj,
          'autoCandidates': {'type': 'boolean', 'default': true},
        }, [
          'evidenceId'
        ]), (a) async {
      final mode = (a['mode'] as String?) ?? 'auto';
      final f = await r.evidenceService.extractFragments(
        _need(a, 'evidenceId'),
        config: ExtractionConfig(
          method: mode == 'auto'
              ? ExtractionMethod.llm
              : ExtractorType.fromString(mode),
          options: {
            'mode': mode,
            ...?(a['hints'] as Map?)?.cast<String, dynamic>(),
          },
        ),
      );
      final candidates = a['autoCandidates'] == false
          ? const <Candidate>[]
          : await r.factGraphService.proposeCandidates(_ws(a), f);
      return _ok({
        'fragmentIds': [for (final x in f) x.fragmentId],
        'fragments': f,
        'count': f.length,
        'metadata': {
          'mode': mode,
          'candidateIds': [for (final c in candidates) c.candidateId],
        },
      });
    }, mutates: true);
    _add(
        'factgraph.fragment.list',
        'Get fragments for evidence',
        _schema({
          'evidenceId': _str,
          'status': {
            'type': 'string',
            'enum': ['proposed', 'confirmed', 'rejected']
          },
        }, [
          'evidenceId'
        ]), (a) async {
      final all = await r.evidenceService.getFragments(_need(a, 'evidenceId'));
      final f = a['status'] == null
          ? all
          : [
              for (final x in all)
                if (x.status.name == a['status']) x
            ];
      return _ok(
          {'items': f, 'total': f.length, 'fragments': f, 'count': f.length});
    });

    // ---- candidates and facts -----------------------------------------------------------
    _add(
        'factgraph.candidate.create',
        'Create a new candidate',
        _schema({
          ...w,
          'objectType': {
            'type': 'string',
            'enum': [
              'appointment',
              'expense',
              'income',
              'shipment',
              'actionItem',
              'decision',
              'note'
            ]
          },
          'fragmentIds': _strList,
          'fields': _obj,
          'evidenceId': _str,
          'additionalData': _obj,
        }, [
          'objectType'
        ]), (a) async {
      final fragments = await _fragmentsByIds(
          _ws(a),
          (a['fragmentIds'] as List?)?.cast<String>(),
          a['evidenceId'] as String?);
      final fields = (a['fields'] as Map?)?.cast<String, dynamic>() ?? const {};
      final extra =
          (a['additionalData'] as Map?)?.cast<String, dynamic>() ?? const {};
      final c = await r.factGraphService.createCandidate(
        workspaceId: _ws(a),
        objectType: _need(a, 'objectType'),
        fragments: fragments,
        additionalData: extra.isEmpty ? null : extra,
        fields: fields.isEmpty ? null : fields,
      );
      return _ok({
        'candidateId': c.candidateId,
        'status': c.status.name,
        'fieldBag': {for (final e in c.fields.entries) e.key: e.value.value},
        'createdAt': c.createdAt,
        'candidate': c,
      });
    }, mutates: true);
    _add('factgraph.candidate.reject', 'Reject a candidate',
        _schema({'candidateId': _str, 'reason': _str}, ['candidateId']),
        (a) async {
      final c = await r.factGraphService.rejectCandidate(
          _need(a, 'candidateId'),
          reason: a['reason'] as String?);
      return _ok({
        'candidateId': c.candidateId,
        'status': c.status.name,
        'rejectedAt': c.updatedAt,
        'candidate': c,
      });
    }, mutates: true);
    _add(
        'factgraph.candidate.list',
        'List candidates with filters',
        _schema({
          ...w,
          'status': {
            'type': 'string',
            'enum': [
              'open',
              'qualifying',
              'ready',
              'confirmed',
              'rejected',
              'promoted',
              'orphaned',
              'merged'
            ]
          },
          'objectType': _str,
          'resolutionState': {
            'type': 'string',
            'enum': ['unresolved', 'partial', 'resolved']
          },
          'limit': {
            'type': 'integer',
            'minimum': 0,
            'maximum': 100,
            'default': 20
          },
          'offset': {'type': 'integer', 'minimum': 0, 'default': 0},
          'paginationMode': {
            'type': 'string',
            'enum': ['offset', 'cursor']
          },
          'cursor': _str,
          'direction': {
            'type': 'string',
            'enum': ['forward', 'backward']
          },
        }), (a) async {
      final status = a['status'] == null
          ? null
          : CandidateStatus.values.byName(a['status'] as String);
      var list = await r.factGraphService.queryCandidates(CandidateQuery(
        workspaceId: _ws(a),
        status: status,
        candidateType: a['objectType'] as String?,
      ));
      final rs = a['resolutionState'] as String?;
      if (rs != null)
        list = [
          for (final c in list)
            if (c.resolutionState.name == rs) c
        ];
      return _page(list, a, key: (c) => c.candidateId);
    });
    _add(
        'factgraph.candidate.merge',
        'Merge fragments into an existing candidate',
        _schema({
          'candidateId': _str,
          'fragmentIds': _strList,
          'fields': _obj,
          'reason': _str,
          'absorbedId': _str,
          'survivingId': _str,
        }, [
          'candidateId'
        ]), (a) async {
      final absorbed = a['absorbedId'] as String?;
      if (absorbed != null) {
        // A whole candidate folded into this one (duplicate candidates).
        final c = await r.factGraphService.mergeCandidates(
            _need(a, 'candidateId'), absorbed,
            reason: a['reason'] as String?);
        return _ok(_candidateOut(c, withAudit: true));
      }
      final existing =
          await r.factGraphService.getCandidate(_need(a, 'candidateId'));
      if (existing == null) throw ArgumentError('Candidate not found');
      final fragments = await _fragmentsByIds(existing.workspaceId,
          (a['fragmentIds'] as List?)?.cast<String>(), null);
      final c = await r.factGraphService.addToCandidate(
        _need(a, 'candidateId'),
        fragments: fragments,
        fields: (a['fields'] as Map?)?.cast<String, dynamic>() ?? const {},
        reason: a['reason'] as String?,
      );
      return _ok(_candidateOut(c, withAudit: true));
    }, mutates: true);
    _add(
        'factgraph.candidate.split',
        'Split a candidate into multiple',
        _schema({
          'candidateId': _str,
          'strategy': {
            'type': 'string',
            'enum': ['byDate', 'byType', 'manual']
          },
          'splitConfig': {
            'type': 'object',
            'properties': {
              'fieldGroups': {'type': 'array', 'items': _strList},
              'groups': _obj,
            },
          },
          'reason': _str,
          'fieldGroups': {'type': 'array', 'items': _strList},
        }, [
          'candidateId',
          'strategy'
        ]), (a) async {
      final candidate =
          await r.factGraphService.getCandidate(_need(a, 'candidateId'));
      if (candidate == null) throw ArgumentError('Candidate not found');
      final cfg =
          (a['splitConfig'] as Map?)?.cast<String, dynamic>() ?? const {};
      List<List<String>> groups;
      switch (_need(a, 'strategy')) {
        case 'manual':
          final raw = (cfg['fieldGroups'] ?? a['fieldGroups']) as List?;
          if (raw == null)
            throw ToolArgumentError(
                'splitConfig.fieldGroups is required for the manual strategy');
          groups = [for (final g in raw) (g as List).cast<String>()];
        case 'byDate':
          // Date-valued fields, one group per calendar day.
          final byDay = <String, List<String>>{};
          candidate.fields.forEach((k, v) {
            final d = DateTime.tryParse('${v.value}');
            if (d != null)
              (byDay['${d.year}-${d.month}-${d.day}'] ??= []).add(k);
          });
          groups = byDay.values.toList();
        case 'byType':
          // splitConfig.groups: type name -> its field names.
          final raw = (cfg['groups'] as Map?)?.cast<String, dynamic>();
          if (raw == null)
            throw ToolArgumentError(
                'splitConfig.groups (type -> fields) is required for the byType strategy');
          groups = [for (final g in raw.values) (g as List).cast<String>()];
        default:
          throw ToolArgumentError('strategy must be byDate, byType or manual');
      }
      if (groups.isEmpty)
        throw ToolArgumentError('The strategy found nothing to split');
      final out = await r.factGraphService.splitCandidate(candidate.candidateId,
          fieldGroups: groups, reason: a['reason'] as String?);
      return _ok({
        'candidateIds': [for (final c in out) c.candidateId],
        'candidates': out,
      });
    }, mutates: true);
    _add(
        'factgraph.candidate.confirm',
        'Confirm a candidate, promoting it to a fact',
        _schema({
          'candidateId': _str,
          'overrides': _obj,
          'classifications': {'type': 'array', 'items': _obj},
          'policyVersion': _str,
          'actor': _str,
        }, [
          'candidateId'
        ]), (a) async {
      final id = _need(a, 'candidateId');
      final existing = await r.factGraphService.getCandidate(id);
      if (existing == null) throw ArgumentError('Candidate not found');
      if (existing.status == CandidateStatus.confirmed ||
          existing.status == CandidateStatus.promoted) {
        throw ToolError('CANDIDATE_ALREADY_CONFIRMED',
            'Candidate $id is already confirmed');
      }
      final overrides = (a['overrides'] as Map?)?.cast<String, dynamic>();
      if (overrides != null && overrides.isNotEmpty) {
        await r.factGraphService.addToCandidate(id,
            fields: overrides, reason: 'overrides at confirmation');
      }
      final res = await r.factGraphService.confirmCandidate(id,
          policyVersion: a['policyVersion'] as String?,
          actor: a['actor'] as String?);
      final fact = res.factId == null
          ? null
          : await r.factGraphService.getFact(res.factId!);
      final cls = r.classificationService;
      final classified = <Object?>[];
      if (cls != null && fact != null) {
        for (final c in (a['classifications'] as List?) ?? const []) {
          final m = (c as Map).cast<String, dynamic>();
          classified.add(await cls.propose(
            targetType: 'fact',
            targetId: fact.factId,
            taxonomyId: '${m['taxonomyId']}',
            categoryId: '${m['categoryId']}',
            policyVersion: '${m['policyVersion'] ?? '1.0.0'}',
            confidence: (m['confidence'] as num?)?.toDouble() ?? 1.0,
          ));
        }
      }
      final after = await r.factGraphService.getCandidate(id);
      return _ok({
        'candidateId': res.candidateId,
        'factId': res.factId,
        'entityId': res.entityId,
        'fact': fact,
        'candidateStatus': after?.status.name,
        if (classified.isNotEmpty) 'classifications': classified,
      });
    }, mutates: true);
    _add(
        'factgraph.fact.correct',
        'Create a correcting fact that supersedes an existing fact',
        _schema({
          'factId': _str,
          'corrections': _obj,
          'reason': _str,
          'reclassifications': {'type': 'array', 'items': _obj},
          'correctedBy': _str,
        }, [
          'factId',
          'corrections'
        ]), (a) async {
      final corrections = (a['corrections'] as Map).cast<String, dynamic>();
      final res = await r.factGraphService.applyFactCorrection(
        _need(a, 'factId'),
        corrections,
        reason: a['reason'] as String?,
        correctedBy: a['correctedBy'] as String?,
      );
      final cls = r.classificationService;
      if (cls != null) {
        for (final c in (a['reclassifications'] as List?) ?? const []) {
          final m = (c as Map).cast<String, dynamic>();
          await cls.propose(
            targetType: 'fact',
            targetId: res.newFact.factId,
            taxonomyId: '${m['taxonomyId']}',
            categoryId: '${m['categoryId']}',
            policyVersion: '${m['policyVersion'] ?? '1.0.0'}',
            confidence: (m['confidence'] as num?)?.toDouble() ?? 1.0,
          );
        }
      }
      return _ok({
        'newFactId': res.newFact.factId,
        'newFact': res.newFact,
        'supersededFactId': res.supersededFact.factId,
        'supersededFactStatus': res.supersededFact.status.name,
        'fact': res.newFact,
      });
    }, mutates: true);
    _add('factgraph.fact.get', 'Get a fact',
        _schema({'factId': _str}, ['factId']), (a) async {
      final f = await r.factGraphService.getFact(_need(a, 'factId'));
      if (f == null) throw ArgumentError('Fact not found');
      return _ok({'fact': f});
    });
    _add('factgraph.fact.retract', 'Retract a fact',
        _schema({'factId': _str, 'retractedBy': _str}, ['factId']), (a) async {
      final f = await r.factGraphService.retractFact(_need(a, 'factId'),
          retractedBy: a['retractedBy'] as String?);
      return _ok({'fact': f});
    }, mutates: true);

    // ---- entities and relations -------------------------------------------------------------
    _add(
        'factgraph.entity.search',
        'Search for entities by name or alias',
        _schema({
          'query': _str,
          'type': {
            'type': 'string',
            'enum': ['person', 'organization', 'project', 'product', 'location']
          },
          'limit': {
            'type': 'integer',
            'minimum': 0,
            'maximum': 100,
            'default': 10
          },
          'offset': {'type': 'integer', 'minimum': 0, 'default': 0},
          'paginationMode': {
            'type': 'string',
            'enum': ['offset', 'cursor']
          },
          'cursor': _str,
          'direction': {
            'type': 'string',
            'enum': ['forward', 'backward']
          },
        }, [
          'query'
        ]), (a) async {
      var list = await r.factGraphService.findEntitiesByName(_need(a, 'query'));
      final type = a['type'] as String?;
      if (type != null)
        list = [
          for (final e in list)
            if (e.type == type) e
        ];
      return _page(list, {'limit': 10, ...a}, key: (e) => e.entityId);
    });
    _add(
        'factgraph.entity.upsert',
        'Create an entity, or update one by id',
        _schema({
          ...w,
          'entityId': _str,
          'type': {
            'type': 'string',
            'enum': ['person', 'organization', 'project', 'product', 'location']
          },
          'canonicalName': _str,
          'aliases': _strList,
          'attributes': _obj,
        }, [
          'type',
          'canonicalName'
        ]), (a) async {
      final name = _need(a, 'canonicalName');
      final aliases = (a['aliases'] as List?)?.cast<String>() ?? const [];
      final attributes = (a['attributes'] as Map?)?.cast<String, dynamic>();
      final id = a['entityId'] as String?;
      if (id != null) {
        final existing = await r.entityStorage.getEntity(id);
        if (existing == null) throw ArgumentError('Entity not found: $id');
        final updated = existing.copyWith(
          canonicalName: name,
          aliases: {...existing.aliases, ...aliases}.toList(),
          attributes: {...existing.attributes, ...?attributes},
          updatedAt: _clock(),
        );
        await r.entityStorage.saveEntity(updated);
        return _ok({'entityId': id, 'entity': updated, 'created': false});
      }
      final before = await findEntitiesByExactName(r.entityStorage, name,
          workspaceId: _ws(a));
      var e = await r.factGraphService.resolveOrCreateEntity(
        workspaceId: _ws(a),
        name: name,
        type: _need(a, 'type'),
        aliases: aliases,
      );
      final created = !before.any((x) => x.entityId == e.entityId);
      if (attributes != null && attributes.isNotEmpty) {
        e = e.copyWith(
            attributes: {...e.attributes, ...attributes}, updatedAt: _clock());
        await r.entityStorage.saveEntity(e);
      }
      return _ok({'entityId': e.entityId, 'entity': e, 'created': created});
    }, mutates: true);
    _add(
        'factgraph.entity.merge',
        'Merge two entities',
        _schema({
          'survivingId': _str,
          'absorbedId': _str,
          'targetId': _str,
          'sourceId': _str,
        }), (a) async {
      // `targetId` / `sourceId` are the names the workflow examples use for the
      // surviving and the absorbed entity.
      final e = await r.factGraphService.mergeEntities(
          survivingId: _need(
              a, a.containsKey('survivingId') ? 'survivingId' : 'targetId'),
          absorbedId: _need(
              a, a.containsKey('absorbedId') ? 'absorbedId' : 'sourceId'));
      return _ok({'entity': e});
    }, mutates: true);
    _add(
        'factgraph.entity.link',
        'Link an entity to a candidate',
        _schema({'candidateId': _str, 'entityId': _str, 'role': _str},
            ['candidateId', 'entityId', 'role']), (a) async {
      final link = EntityLink(
          entityId: _need(a, 'entityId'),
          role: _need(a, 'role'),
          status: LinkStatus.confirmed);
      final c = await r.factGraphService
          .linkEntities(_need(a, 'candidateId'), [link]);
      return _ok({
        'candidateId': c.candidateId,
        'link': {
          'entityId': link.entityId,
          'role': link.role,
          'status': link.status.name
        },
        'candidate': c,
      });
    }, mutates: true);
    _add(
        'factgraph.relation.propose',
        'Propose a relation between two entities',
        _schema({
          'fromEntityId': _str,
          'toEntityId': _str,
          'relationType': _str,
          'evidenceRefs': _strList,
          'validFrom': _str,
          'validTo': _str,
          'workspaceId': _str,
        }, [
          'fromEntityId',
          'toEntityId',
          'relationType'
        ]), (a) async {
      final rel = Relation(
        relationId: 'rel_${_clock().microsecondsSinceEpoch}',
        fromEntityId: _need(a, 'fromEntityId'),
        toEntityId: _need(a, 'toEntityId'),
        relationType: _need(a, 'relationType'),
        evidenceRefs: (a['evidenceRefs'] as List?)?.cast<String>() ?? const [],
        validFrom: a['validFrom'] == null ? null : _date(a, 'validFrom'),
        validTo: a['validTo'] == null ? null : _date(a, 'validTo'),
        workspaceId: _ws(a),
        createdAt: _clock(),
      );
      await r.relationStorage.saveRelation(rel);
      return _ok({'relationId': rel.relationId, 'relation': rel});
    }, mutates: true);
    _add('factgraph.relation.confirm', 'Confirm a proposed relation',
        _schema({'relationId': _str, 'confirmedBy': _str}, ['relationId']),
        (a) async {
      final rel = await r.factGraphService.confirmRelation(
          _need(a, 'relationId'),
          confirmedBy: a['confirmedBy'] as String?);
      return _ok({
        'relationId': rel.relationId,
        'status': rel.status.name,
        'confirmedAt': rel.updatedAt ?? _clock(),
        'relation': rel,
      });
    }, mutates: true);

    // ---- classification and policy ------------------------------------------------------------
    final cls = r.classificationService;
    if (cls != null) {
      _add(
          'factgraph.classification.propose',
          'Propose a category for a candidate or fact',
          _schema({
            'targetType': _str,
            'targetId': _str,
            'taxonomyId': _str,
            'categoryId': _str,
            'policyVersion': _str,
            'confidence': _num,
            'rationale': _str,
          }, [
            'targetType',
            'targetId',
            'taxonomyId',
            'categoryId'
          ]), (a) async {
        var policyVersion = a['policyVersion'] as String?;
        if (policyVersion == null) {
          // The version of the classification policy in force.
          final polSvc = r.policyService;
          final active = polSvc == null
              ? const <FactPolicy>[]
              : await polSvc.list(PolicyQuery(
                  policyType: PolicyType.classification, activeOnly: true));
          if (active.isEmpty) {
            throw ToolArgumentError(
                'policyVersion is required: no classification policy is in force');
          }
          policyVersion = active.last.version;
        }
        try {
          final c = await cls.propose(
            targetType: _need(a, 'targetType'),
            targetId: _need(a, 'targetId'),
            taxonomyId: _need(a, 'taxonomyId'),
            categoryId: _need(a, 'categoryId'),
            policyVersion: policyVersion,
            confidence: (a['confidence'] as num?)?.toDouble() ?? 1.0,
            rationale: a['rationale'] as String?,
          );
          return _ok(
              {'classificationId': c.classificationId, 'classification': c});
        } on ClassificationError catch (e) {
          return {
            'ok': false,
            'error': {'code': e.rule, 'message': '${e.message}'},
          };
        }
      }, mutates: true);
      _add('factgraph.classification.confirm', 'Confirm a classification',
          _schema({'classificationId': _str}, ['classificationId']), (a) async {
        final c = await cls.confirm(_need(a, 'classificationId'));
        return _ok({
          'classificationId': c.classificationId,
          'status': c.status.name,
          'confirmedAt': c.updatedAt,
          'classification': c,
        });
      }, mutates: true);
    }
    final pol = r.policyService;
    if (pol != null) {
      _add(
          'factgraph.policy.list',
          'List policies',
          _schema({
            ...w,
            'type': {
              'type': 'string',
              'enum': ['classification', 'evaluation', 'settlement', 'alert']
            },
            'scope': _str,
            'activeOnly': {'type': 'boolean', 'default': true},
            'entityType': _str,
            'asOf': _str,
          }), (a) async {
        final active = a['activeOnly'] != false;
        final list = await pol.list(PolicyQuery(
          workspaceId: a['workspaceId'] as String?,
          policyType:
              a['type'] == null ? null : PolicyType.fromString('${a['type']}'),
          scope: a['scope'] as String?,
          entityType: a['entityType'] as String?,
          activeOnly: active,
          asOf: a['asOf'] == null ? null : _date(a, 'asOf'),
        ));
        return _ok({
          'items': list,
          'total': list.length,
          'policies': list,
          'count': list.length,
        });
      });
      _add('factgraph.policy.activate', 'Activate a policy version',
          _schema({'policyId': _str, 'version': _str}, ['policyId', 'version']),
          (a) async {
        final p = await pol.activate(_need(a, 'policyId'), _need(a, 'version'));
        return _ok({
          'policyId': p.policyId,
          'version': p.version,
          'activatedAt': _clock(),
          'policy': p,
        });
      }, mutates: true);
    }

    // ---- views, reports, automation ---------------------------------------------------------------
    ViewPeriod period(Map<String, dynamic> a) => ViewPeriod(
        start: _date(
            a['period'] is Map
                ? (a['period'] as Map).cast<String, dynamic>()
                : a,
            'start'),
        end: _date(
            a['period'] is Map
                ? (a['period'] as Map).cast<String, dynamic>()
                : a,
            'end'));
    const periodProp = {
      'type': 'object',
      'properties': {'start': _str, 'end': _str},
      'required': ['start', 'end'],
    };
    const viewTypes = [
      'scheduleDaily',
      'scheduleWeekly',
      'expenseDaily',
      'expenseMonthly',
      'projectStatus'
    ];
    String queryHash(Map<String, Object?> input) =>
        sha256.convert(utf8.encode(jsonEncode(toJsonSafe(input)))).toString();
    Map<String, Object?> viewIdentity(
            Map<String, dynamic> a, DateTime asOf, String policy) =>
        {
          'viewType': _need(a, 'viewType'),
          'period': {
            'start': period(a).start.toUtc().toIso8601String(),
            'end': period(a).end.toUtc().toIso8601String(),
          },
          'scope': (a['scope'] as String?) ?? 'all',
          'asOf': asOf.toUtc().toIso8601String(),
          'policyVersion': policy,
        };
    _add(
        'factgraph.view.get',
        'Get a view snapshot with full reproducibility support',
        _schema({
          ...w,
          'viewType': {'type': 'string', 'enum': viewTypes},
          'period': periodProp,
          'scope': _str,
          'asOf': _str,
          'policyVersion': _str,
          'viewId': _str,
        }, [
          'viewType',
          'period'
        ]), (a) async {
      final stored = a['viewId'] as String?;
      if (stored != null) {
        final v = await r.factGraphService.getView(stored);
        if (v == null) throw ArgumentError('View not found');
        return _ok({
          'view': v,
          'reproducibility': {'asOf': v.asOf, 'policyVersion': v.policyVersion},
          'metadata': {'generatedAt': v.computedAt, 'cached': true},
        });
      }
      // asOf is taken when processing starts, and returned.
      final asOf = a['asOf'] == null ? _clock() : _date(a, 'asOf');
      final policy = (a['policyVersion'] as String?) ?? '1.0.0';
      final identity = viewIdentity(a, asOf, policy);
      final p = period(a);
      final existing = [
        for (final v in await r.factGraphService.queryViews(ViewQuery(
          workspaceId: _ws(a),
          viewType: _need(a, 'viewType'),
          scope: (a['scope'] as String?) ?? 'all',
        )))
          if (v.period.start == p.start &&
              v.period.end == p.end &&
              v.asOf == asOf &&
              v.policyVersion == policy)
            v,
      ];
      final cached = existing.isNotEmpty;
      final view = cached
          ? existing.first
          : await r.factGraphService.computeView(
              workspaceId: _ws(a),
              viewType: _need(a, 'viewType'),
              title: _need(a, 'viewType'),
              period: p,
              scope: (a['scope'] as String?) ?? 'all',
              policyVersion: policy,
              asOf: asOf,
            );
      return _ok({
        'view': view,
        'reproducibility': {
          'asOf': asOf,
          'policyVersion': policy,
          'queryHash': queryHash(identity),
        },
        'metadata': {
          'generatedAt': view.computedAt,
          'sourceCount': view.metrics['count'] ?? view.metrics['factCount'],
          'cached': cached,
        },
      });
    });
    _add(
        'factgraph.view.refresh',
        'Force refresh a view with reproducibility support',
        _schema({
          ...w,
          'viewType': _str,
          'title': _str,
          'period': periodProp,
          'scope': _str,
          'asOf': _str,
          'policyVersion': _str,
        }, [
          'viewType',
          'period'
        ]), (a) async {
      final asOf = a['asOf'] == null ? _clock() : _date(a, 'asOf');
      final policy = (a['policyVersion'] as String?) ?? '1.0.0';
      final identity = viewIdentity(a, asOf, policy);
      final v = await r.factGraphService.computeView(
        workspaceId: _ws(a),
        viewType: _need(a, 'viewType'),
        title: (a['title'] as String?) ?? _need(a, 'viewType'),
        period: period(a),
        scope: (a['scope'] as String?) ?? 'all',
        policyVersion: policy,
        asOf: asOf,
      );
      return _ok({
        'viewId': v.viewId,
        'view': v,
        'reproducibility': {
          'asOf': asOf,
          'policyVersion': policy,
          'queryHash': queryHash(identity),
        },
        'refreshedAt': v.computedAt,
      });
    }, mutates: true);
    final report = r.reportService;
    if (report != null) {
      _add(
          'factgraph.report.materialize',
          'Materialize a reproducible report from views',
          _schema({
            ...w,
            'requestType': _str,
            'period': periodProp,
            'scope': _str,
            'format': _str,
            'asOf': _str,
            'policyVersion': _str,
            'options': _obj,
          }, [
            'requestType',
            'period'
          ]), (a) async {
        final res = await report.materialize(
          workspaceId: _ws(a),
          requestType: _need(a, 'requestType'),
          period: period(a),
          scope: a['scope'] as String?,
          format: (a['format'] as String?) ?? 'markdown',
          asOf: a['asOf'] == null ? null : _date(a, 'asOf'),
          policyVersion: (a['policyVersion'] as String?) ?? '',
          options: (a['options'] as Map?)?.cast<String, dynamic>() ?? const {},
        );
        return _ok({
          'artifactRef': res.artifact.artifactId,
          'content': res.content,
          'format': res.artifact.format,
          'reproducibility': res.reproducibility,
          'reused': res.reused,
          'metadata': {
            'generatedAt': res.artifact.createdAt,
            'sourceViewCount': res.artifact.meta['sourceViewCount'],
          },
        });
      }, mutates: true);
    }
    final auto = r.automationService;
    if (auto != null) {
      _add(
          'factgraph.automation.upsert',
          'Create or update an automation',
          _schema({
            ...w,
            'jobId': _str,
            'name': _str,
            'trigger': {
              'type': 'string',
              'enum': ['schedule', 'condition', 'manual']
            },
            'condition': _str,
            'action': _str,
            'enabled': {'type': 'boolean', 'default': true},
            'schedule': {
              'type': 'object',
              'properties': {'cron': _str, 'timezone': _str},
            },
            'retryPolicy': {
              'type': 'object',
              'properties': {'maxRetries': _int, 'backoffSeconds': _int},
            },
            'cron': _str,
            'timezone': _str,
          }, [
            'trigger',
            'action'
          ]), (a) async {
        final trigger =
            AutomationTriggerType.values.byName(_need(a, 'trigger'));
        final sched = (a['schedule'] as Map?)?.cast<String, dynamic>();
        final cron = (sched?['cron'] ?? a['cron']) as String?;
        final retry = (a['retryPolicy'] as Map?)?.cast<String, dynamic>();
        final id =
            (a['jobId'] as String?) ?? 'job_${_clock().microsecondsSinceEpoch}';
        final now = _clock();
        final res = await auto.upsert(Automation(
          jobId: id,
          name: (a['name'] as String?) ?? id,
          trigger: trigger,
          condition: a['condition'] as String?,
          action: _need(a, 'action'),
          enabled: (a['enabled'] as bool?) ?? true,
          scheduleMeta: cron == null
              ? null
              : ScheduleMeta(
                  cron: cron,
                  timezone:
                      (sched?['timezone'] ?? a['timezone'] ?? 'UTC') as String),
          retryPolicy: retry == null
              ? const RetryPolicy()
              : RetryPolicy(
                  maxRetries: (retry['maxRetries'] as num?)?.toInt() ?? 3,
                  backoffSeconds:
                      (retry['backoffSeconds'] as num?)?.toInt() ?? 60),
          workspaceId: _ws(a),
          createdAt: now,
          updatedAt: now,
        ));
        return _ok({
          'jobId': id,
          'automation': res.automation,
          'created': res.created
        });
      }, mutates: true);
      _add(
          'factgraph.automation.rundue',
          'Run (or list) the automations due now',
          _schema({'asOf': _str, 'dryRun': _bool, 'context': _obj}), (a) async {
        final exec = automationExecutor;
        final dry = (a['dryRun'] as bool?) ?? exec == null;
        final res = await auto.runDue(
          exec ?? (job, run) async => null,
          asOf: a['asOf'] == null ? null : _date(a, 'asOf'),
          dryRun: dry,
          context: (a['context'] as Map?)?.cast<String, dynamic>() ?? const {},
        );
        return _ok({
          'dryRun': dry,
          'totalDue': res.totalDue,
          'executed': [
            for (final e in res.executed)
              {
                'jobId': e.jobId,
                'runId': e.runId,
                'status': e.status.name,
                'attempt': e.attempt
              },
          ],
          'skipped': [
            for (final s in res.skipped) {'jobId': s.jobId, 'reason': s.reason},
          ],
          'summary': {
            'totalDue': res.totalDue,
            'executed': res.executed.length,
            'skipped': res.skipped.length,
            'failed': res.failed,
          },
        });
      }, mutates: true);
    }

    final fc = r.factClusterService;
    if (fc != null) {
      _add(
          'factgraph.factcluster.merge',
          'Group facts that describe the same occurrence into one cluster',
          _schema({
            'factIds': _strList,
            'primaryFactId': _str,
            'reason': _str,
          }, [
            'factIds'
          ]), (a) async {
        final c = await fc.merge((a['factIds'] as List).cast<String>(),
            primaryFactId: a['primaryFactId'] as String?,
            reason: a['reason'] as String?);
        return _ok({
          'factClusterId': c.factClusterId,
          'factCluster': c,
          'mergedFactIds': c.memberFactIds,
        });
      }, mutates: true);
      _add(
          'factgraph.factcluster.split',
          'Split a fact out of its cluster',
          _schema({'factClusterId': _str, 'factId': _str, 'reason': _str},
              ['factClusterId', 'factId']), (a) async {
        final res = await fc.split(
            _need(a, 'factClusterId'), _need(a, 'factId'),
            reason: a['reason'] as String?);
        return _ok({
          'originalCanonicalId': res.original.factClusterId,
          'newCanonicalId': res.created.factClusterId,
          'splitFactId': _need(a, 'factId'),
        });
      }, mutates: true);
    }

    // ---- learning (model call reduction) ----------------------------------------------------------
    final extractor = r.ruleExtractor;
    if (extractor != null) {
      _add(
          'factgraph.learning.extract',
          'Extract fields from text with rules and validators, before any model',
          _schema({
            ...w,
            'sourceType': _str,
            'text': _str,
            'factType': _str,
            'requiredFields': _strList,
          }, [
            'sourceType',
            'text'
          ]), (a) async {
        final o = await extractor.extract(
          _need(a, 'sourceType'),
          _need(a, 'text'),
          factType: a['factType'] as String?,
          workspaceId: _ws(a),
          requiredFields:
              (a['requiredFields'] as List?)?.cast<String>() ?? const [],
        );
        return _ok({
          'fields': o.fields,
          'ruleIds': o.ruleIds,
          'missingFields': o.missingFields,
          'needsModel': o.needsModel,
          'validations': [
            for (final v in o.validations)
              {
                'validatorId': v.validatorId,
                'passed': v.passed,
                'message': v.message,
              },
          ],
        });
      }, mutates: true);
    }
    final dis = r.disambiguationService;
    if (dis != null) {
      _add(
          'factgraph.learning.record',
          'Record a decision so the same ambiguity is not asked again',
          _schema({
            ...w,
            'decisionType': _str,
            'context': _obj,
            'choice': _obj,
            'rationale': _str,
          }, [
            'decisionType',
            'context',
            'choice'
          ]), (a) async {
        final ctx = (a['context'] as Map).cast<String, dynamic>();
        final type = DecisionType.fromString(_need(a, 'decisionType'));
        final earlier = r.llmReduction == null
            ? const <DisambiguationDecision>[]
            : await r.llmReduction!.disambiguations.queryDecisions(
                workspaceId: _ws(a),
                type: type,
                contextHash: ContextHasher.hash(ctx));
        final d = await dis.record(
          DecisionType.fromString(_need(a, 'decisionType')),
          (a['context'] as Map).cast<String, dynamic>(),
          (a['choice'] as Map).cast<String, dynamic>(),
          rationale: a['rationale'] as String?,
          workspaceId: _ws(a),
        );
        return _ok({
          'decisionId': d.decisionId,
          'contextHash': d.contextHash,
          // Decisions for the identical context recorded before this one.
          'similarDecisions': earlier.length,
          'decision': d,
        });
      }, mutates: true);
    }
    final logger = r.llmCallLogger;
    if (logger != null) {
      _add(
          'factgraph.learning.stats',
          'Get model usage and learning statistics',
          _schema({
            ...w,
            'period': {
              'type': 'object',
              'properties': {'start': _str, 'end': _str},
            },
          }), (a) async {
        final pd = (a['period'] as Map?)?.cast<String, dynamic>();
        final from =
            pd?['start'] == null ? null : DateTime.parse('${pd!['start']}');
        final to = pd?['end'] == null ? null : DateTime.parse('${pd!['end']}');
        final ws = _ws(a);
        final u = await logger.usage(workspaceId: ws, from: from, to: to);
        // The trend compares with the period just before, as long as this one.
        double? callReduction, costReduction;
        if (from != null && to != null) {
          final span = to.difference(from);
          final before = await logger.usage(
              workspaceId: ws, from: from.subtract(span), to: from);
          if (before.calls > 0)
            callReduction = (before.calls - u.calls) / before.calls * 100;
          if (before.totalCost > 0)
            costReduction =
                (before.totalCost - u.totalCost) / before.totalCost * 100;
        }
        final red = r.llmReduction;
        var activeRules = 0, memories = 0, decisions = 0;
        var hits = 0;
        if (red != null) {
          final rules = await red.extractionRules.queryExtractionRules(
              ExtractionRuleQuery(workspaceId: ws, status: RuleStatus.active));
          activeRules = rules.length;
          hits = rules.fold(0, (s, x) => s + x.usageCount);
          memories = (await red.classifierMemories.queryClassifierMemories(
                  ClassifierMemoryQuery(workspaceId: ws)))
              .length;
          decisions =
              (await red.disambiguations.queryDecisions(workspaceId: ws))
                  .length;
        }
        final extractionCalls = u.costByPurpose.isEmpty ? 0 : u.calls;
        return _ok({
          'llmCalls': {
            'total': u.calls,
            'byPurpose': u.costByPurpose,
            'estimatedCost': u.totalCost,
            'unnecessaryCount': u.unnecessaryCalls,
          },
          'learning': {
            'activeRules': activeRules,
            'classifierMemories': memories,
            'disambiguationDecisions': decisions,
            'ruleHitRate': hits + extractionCalls == 0
                ? 0.0
                : hits / (hits + extractionCalls) * 100,
          },
          'trend': {
            'llmCallReduction': callReduction,
            'costReduction': costReduction,
          },
          'calls': u.calls,
          'inputTokens': u.inputTokens,
          'outputTokens': u.outputTokens,
          'totalCost': u.totalCost,
          'unnecessaryCalls': u.unnecessaryCalls,
          'unnecessaryCost': u.unnecessaryCost,
          'averageLatencyMs': u.averageLatencyMs,
          'successRate': u.successRate,
        });
      });
    }

    // ---- context ------------------------------------------------------------------------------------
    _add(
        'factgraph.context.build',
        'Build a context bundle from a query for LLM consumption',
        _schema({
          ...w,
          'query': _str,
          'filters': {
            'type': 'object',
            'properties': {
              'workspaceId': _str,
              'asOf': _str,
              'period': {
                'type': 'object',
                'properties': {'start': _str, 'end': _str},
              },
              'policyVersion': _str,
              'minConfidence': _num,
              'factTypes': _strList,
            },
          },
          'budget': {
            'type': 'object',
            'properties': {
              'maxNodes': _int,
              'maxTokens': _int,
              'maxSentences': {'type': 'integer', 'default': 100},
            },
          },
          'includeSummaries': {'type': 'boolean', 'default': true},
          'includeOpenQuestions': {'type': 'boolean', 'default': true},
          'expansion': {
            'type': 'object',
            'properties': {
              'hops': {
                'type': 'integer',
                'minimum': 0,
                'maximum': 5,
                'default': 2
              },
              'relationTypes': _strList,
              'excludeRelationTypes': _strList,
              'entityTypes': _strList,
              'direction': {
                'type': 'string',
                'enum': ['outgoing', 'incoming', 'both'],
                'default': 'both'
              },
              'decayFactor': {'type': 'number', 'default': 0.7},
              'minRelevance': {'type': 'number', 'default': 0.1},
              'maxNodesPerHop': {'type': 'integer', 'default': 20},
            },
          },
          'tokenBudget': _int,
          'maxNodes': _int,
          'asOf': _str,
          'policyVersion': _str,
          'seedEntityIds': _strList,
        }, [
          'query'
        ]), (a) async {
      final f = (a['filters'] as Map?)?.cast<String, dynamic>() ?? const {};
      final bud = (a['budget'] as Map?)?.cast<String, dynamic>() ?? const {};
      final x = (a['expansion'] as Map?)?.cast<String, dynamic>() ?? const {};
      final period = (f['period'] as Map?)?.cast<String, dynamic>();
      List<String>? strs(Object? v) => (v as List?)?.cast<String>();
      Object? pick(String k) => f[k] ?? a[k];
      final ws = (f['workspaceId'] as String?) ?? _ws(a);
      final b = await r.contextService.buildContext(
        workspaceId: ws,
        query: _need(a, 'query'),
        tokenBudget: (bud['maxTokens'] as num?)?.toInt() ??
            (a['tokenBudget'] as num?)?.toInt() ??
            4096,
        maxNodes: (bud['maxNodes'] as num?)?.toInt() ??
            (a['maxNodes'] as num?)?.toInt() ??
            0,
        maxSentences: (bud['maxSentences'] as num?)?.toInt() ?? 100,
        asOf: pick('asOf') == null ? null : DateTime.parse('${pick('asOf')}'),
        policyVersion: (pick('policyVersion') as String?) ?? '1.0.0',
        seedEntityIds: strs(a['seedEntityIds']) ?? const [],
        filters: ContextFilters(
          periodStart: period?['start'] == null
              ? (f['periodStart'] == null
                  ? null
                  : DateTime.parse('${f['periodStart']}'))
              : DateTime.parse('${period!['start']}'),
          periodEnd: period?['end'] == null
              ? (f['periodEnd'] == null
                  ? null
                  : DateTime.parse('${f['periodEnd']}'))
              : DateTime.parse('${period!['end']}'),
          minConfidence: (f['minConfidence'] as num?)?.toDouble() ?? 0.0,
          factTypes: strs(f['factTypes']),
        ),
        expansion: ExpansionConfig(
          hops: (x['hops'] as num?)?.toInt() ?? 2,
          relationTypes: strs(x['relationTypes']),
          excludeRelationTypes: strs(x['excludeRelationTypes']),
          entityTypes: strs(x['entityTypes']),
          direction: (x['direction'] as String?) ?? 'both',
          decayFactor: (x['decayFactor'] as num?)?.toDouble() ?? 0.7,
          minRelevance: (x['minRelevance'] as num?)?.toDouble() ?? 0.1,
          maxNodesPerHop: (x['maxNodesPerHop'] as num?)?.toInt() ?? 20,
        ),
      );
      final withSummaries = a['includeSummaries'] != false;
      final withQuestions = a['includeOpenQuestions'] != false;
      return _ok({
        'bundleId': b.bundleId,
        'bundle': {
          'facts': b.facts,
          'summaries': withSummaries ? b.summaries : const [],
          'evidenceRefs': b.evidenceRefs,
          'openQuestions': withQuestions
              ? [
                  for (final q in b.openQuestions)
                    {
                      'questionId': q.questionId,
                      'questionType': q.questionType,
                      'description': q.description,
                      'relatedIds': q.relatedIds,
                      'reasonCode': q.reasonCode,
                    },
                ]
              : const [],
          'tokenEstimate': b.tokenEstimate,
          'asOf': b.asOf,
          'policyVersion': b.policyVersion,
        },
        'metadata': {
          'generatedAt': b.createdAt,
          'algorithm': b.metadata['algorithm'],
          'budgetUsage': b.metadata['budgetUsage'],
        },
      });
    }, mutates: true);
    _add(
        'factgraph.context.format',
        'Format a context bundle for an LLM prompt',
        _schema({
          'bundleId': _str,
          'format': {
            'type': 'string',
            'enum': ['markdown', 'json', 'structured', 'compact'],
            'default': 'markdown'
          },
          'includeMetadata': {'type': 'boolean', 'default': true},
        }, [
          'bundleId'
        ]), (a) async {
      final b = await r.contextService.getContextBundle(_need(a, 'bundleId'));
      if (b == null) throw ArgumentError('Context bundle not found');
      final meta = (a['includeMetadata'] as bool?) ?? true;
      final format = (a['format'] as String?) ?? 'markdown';
      final asOf = b.asOf.toUtc().toIso8601String();
      String text;
      switch (format) {
        case 'json':
          text = jsonEncode(toJsonSafe({
            'query': b.query,
            'summaries': [for (final s in b.summaries) s.summaryText],
            'facts': [
              for (final f in b.facts) {'id': f.factId, 'summary': f.summary}
            ],
            'openQuestions': [for (final q in b.openQuestions) q.description],
            if (meta) 'asOf': asOf,
            if (meta) 'policyVersion': b.policyVersion,
          }));
        case 'structured':
          text = [
            'QUERY: ${b.query}',
            if (meta) 'AS_OF: $asOf',
            if (meta) 'POLICY: ${b.policyVersion}',
            for (final s in b.summaries) 'SUMMARY: ${s.summaryText}',
            for (final f in b.facts) 'FACT[${f.factId}]: ${f.summary}',
            for (final q in b.openQuestions)
              'OPEN[${q.questionType}]: ${q.description}',
          ].join('\n');
        case 'compact':
          text = [
            for (final s in b.summaries) s.summaryText,
            for (final f in b.facts) f.summary,
          ].join('; ');
        default:
          text = [
            '## Context for: ${b.query}',
            if (meta) '_As of $asOf, policy ${b.policyVersion}_',
            if (b.summaries.isNotEmpty) '\n### Summaries',
            for (final s in b.summaries) '- ${s.summaryText}',
            if (b.facts.isNotEmpty) '\n### Facts',
            for (final f in b.facts) '- [${f.factId}] ${f.summary}',
            if (b.openQuestions.isNotEmpty) '\n### Open questions',
            for (final q in b.openQuestions)
              '- (${q.questionType}) ${q.description}',
          ].join('\n');
      }
      return _ok({
        'formattedContext': text,
        'tokenCount': ContextBuilder.estimateTokens(text),
        if (meta)
          'metadata': {'asOf': b.asOf, 'policyVersion': b.policyVersion},
      });
    });
    Future<SummaryNode?> findSummary(Map<String, dynamic> a) async {
      final id = a['summaryId'] as String?;
      if (id != null) return r.contextService.getSummaryNode(id);
      final sc = (a['scope'] as Map?)?.cast<String, dynamic>();
      if (sc == null) throw ToolArgumentError('summaryId or scope is required');
      final nodes = await r.contextStorage.querySummaryNodes(SummaryNodeQuery(
          workspaceId: _ws(a), scopeType: sc['scopeType'] as String?));
      final period = (sc['period'] as Map?)?.cast<String, dynamic>();
      final asOf = a['asOf'] == null ? null : _date(a, 'asOf');
      final matches = [
        for (final n in nodes)
          if ((sc['entityId'] == null || n.scope.entityId == sc['entityId']) &&
              (period == null ||
                  (n.scope.period != null &&
                      n.scope.period!.start ==
                          DateTime.parse('${period['start']}') &&
                      n.scope.period!.end ==
                          DateTime.parse('${period['end']}'))) &&
              (asOf == null || !n.asOf.isAfter(asOf)) &&
              (a['activeOnly'] == false || n.status == SummaryStatus.active))
            n,
      ]..sort((x, y) => y.asOf.compareTo(x.asOf));
      return matches.isEmpty ? null : matches.first;
    }

    _add(
        'factgraph.summary.get',
        'Get a summary by id or scope',
        _schema({
          ...w,
          'summaryId': _str,
          'scope': {
            'type': 'object',
            'properties': {
              'scopeType': {
                'type': 'string',
                'enum': ['period', 'entity', 'project', 'topic']
              },
              'entityId': _str,
              'period': {
                'type': 'object',
                'properties': {'start': _str, 'end': _str},
              },
            },
          },
          'asOf': _str,
          'activeOnly': {'type': 'boolean', 'default': true},
        }), (a) async {
      final s = await findSummary(a);
      if (s == null) throw ArgumentError('Summary not found');
      final newer = [
        for (final n in await r.contextStorage
            .querySummaryNodes(SummaryNodeQuery(workspaceId: s.workspaceId)))
          if (n.supersedes == s.summaryId) n.summaryId,
      ];
      return _ok({
        'summary': s,
        'coveredFacts': s.coversFactIds,
        'supersededBy': newer.isEmpty ? null : newer.first,
      });
    });
    _add('factgraph.summary.create', 'Create a summary node over facts',
        _schema({...w, 'factIds': _strList, 'scopeType': _str}, ['factIds']),
        (a) async {
      final s = await r.contextService.createSummary(
        workspaceId: _ws(a),
        factIds: (a['factIds'] as List).cast<String>(),
        scope: SummaryScope(scopeType: (a['scopeType'] as String?) ?? 'topic'),
      );
      return _ok({'summary': s});
    }, mutates: true);
    _add(
        'factgraph.summary.refresh',
        'Refresh stale summaries',
        _schema({
          ...w,
          'summaryId': _str,
          'scope': _obj,
          'staleOnly': {'type': 'boolean', 'default': true},
          'force': {'type': 'boolean', 'default': false},
        }), (a) async {
      final staleOnly = a['staleOnly'] != false;
      final force = a['force'] == true;
      final List<SummaryNode> targets;
      if (a['summaryId'] != null || a['scope'] != null) {
        final one = await findSummary({...a, 'activeOnly': false});
        if (one == null) throw ArgumentError('Summary not found');
        targets = [one];
      } else {
        targets = [
          for (final n in await r.contextStorage
              .querySummaryNodes(SummaryNodeQuery(workspaceId: _ws(a))))
            if (n.status == SummaryStatus.stale || !staleOnly) n,
        ];
      }
      final refreshed = <Map<String, Object?>>[];
      final skipped = <Map<String, Object?>>[];
      for (final n in targets) {
        if (staleOnly && !force && n.status != SummaryStatus.stale) {
          skipped.add({
            'summaryId': n.summaryId,
            'reason': 'not stale (${n.status.name})'
          });
          continue;
        }
        final (fresh, used) = await r.summaryRefreshService!
            .refreshNow(n.summaryId, strategy: null);
        refreshed.add({
          'summaryId': fresh.summaryId,
          'strategy': used.name,
          'previousStatus': n.status.name,
          'newStatus': fresh.status.name,
          'factsIncluded': fresh.coversFactIds.length,
        });
      }
      return _ok({
        'refreshed': refreshed,
        'skipped': skipped,
        'summary': {
          'totalRefreshed': refreshed.length,
          'totalSkipped': skipped.length
        },
      });
    }, mutates: true);
    final gate = r.responseValidationService;
    if (gate != null) {
      _add(
          'factgraph.response.validate',
          'Validate a model response against the fact graph',
          _schema({
            ...w,
            'response': _str,
            'bundleId': _str,
            'asOf': _str,
            'policyVersion': _str,
            'strictMode': {'type': 'boolean', 'default': false},
            'extractClaims': {'type': 'boolean', 'default': true},
            'responseText': _str,
            'responseId': _str,
          }, [
            'response'
          ]), (a) async {
        final text = (a['response'] ?? a['responseText']) as String;
        Set<String>? only;
        final bundleId = a['bundleId'] as String?;
        if (bundleId != null) {
          final bundle = await r.contextService.getContextBundle(bundleId);
          if (bundle == null) throw ArgumentError('Context bundle not found');
          only = {for (final f in bundle.facts) f.factId};
        }
        final v = await gate.validate(
          workspaceId: _ws(a),
          responseText: text,
          responseId: a['responseId'] as String?,
          asOf: a['asOf'] == null ? null : _date(a, 'asOf'),
          policyVersion: (a['policyVersion'] as String?) ?? '1.0.0',
          onlyFactIds: only,
          strict: a['strictMode'] == true,
        );
        // Every validated claim leaves a signal for pattern mining.
        final store = r.claimSignals;
        if (store != null) {
          for (final c in v.extractedClaims) {
            await store.saveSignal(
                _ws(a),
                extractClaimSignal(
                  c,
                  ValidationContext(
                    validationId: v.validationId,
                    queryType: 'response',
                    validatedAt: _clock(),
                    policyVersion: v.policyVersion,
                  ),
                  now: _clock(),
                ));
          }
        }
        int count(ClaimStatus s) =>
            v.extractedClaims.where((c) => c.verificationStatus == s).length;
        return _ok({
          'validationId': v.validationId,
          'result': v.result.name,
          if (a['extractClaims'] != false) 'extractedClaims': v.extractedClaims,
          'issues': [
            for (final i in v.issues)
              {
                'issueId': i.issueId,
                'type': i.issueType.name,
                'severity': i.severity.name,
                'description': i.description,
                'relatedClaimIds': i.relatedClaimIds,
                'suggestedAction': i.suggestedAction,
              },
          ],
          'sanitizedResponse':
              v.result == ValidationResult.passed ? null : v.sanitizedResponse,
          'statistics': {
            'totalClaims': v.extractedClaims.length,
            'supportedClaims': count(ClaimStatus.supported),
            'unsupportedClaims': v.extractedClaims
                .where((c) =>
                    c.verificationStatus == ClaimStatus.unsupported ||
                    c.verificationStatus == ClaimStatus.speculation)
                .length,
            'conflictingClaims': count(ClaimStatus.conflicting),
          },
          'metadata': {'asOf': v.asOf, 'policyVersion': v.policyVersion},
        });
      }, mutates: true);
    }
    _add(
        'factgraph.claim.extract',
        'Extract claims from arbitrary text for analysis or validation',
        _schema({
          ...w,
          'text': _str,
          'extractionMode': {
            'type': 'string',
            'enum': ['rule', 'llm', 'hybrid'],
            'default': 'hybrid'
          },
          'claimTypes': _strList,
          'context': {
            'type': 'object',
            'properties': {
              'domain': _str,
              'entityHints': _strList,
              'bundleId': _str
            },
          },
          'linkToGraph': {'type': 'boolean', 'default': false},
          'asOf': _str,
        }, [
          'text'
        ]), (a) async {
      final asOf = a['asOf'] == null ? null : _date(a, 'asOf');
      final link = a['linkToGraph'] == true;
      final text = _need(a, 'text');
      // Linking compares each claim with the entities named in the text and
      // the facts that share a word with it; both come from the store
      // indexes (a store without them returns more, and the extractor's own
      // comparison keeps the result the same).
      final res = await claimExtractor.extract(
        text,
        mode: ClaimExtractionMode.values
            .byName((a['extractionMode'] as String?) ?? 'hybrid'),
        claimTypes: (a['claimTypes'] as List?)?.cast<String>() ?? const [],
        linkToGraph: link,
        entities: link
            ? await findEntitiesMentionedIn(r.entityStorage, text,
                workspaceId: _ws(a))
            : const [],
        facts: link
            ? await r.factGraphService.queryFacts(
                FactQuery(workspaceId: _ws(a), anyTerms: TextTerms.of(text)))
            : const [],
        asOf: asOf,
      );
      return _ok({
        'claims': [for (final c in res.claims) c.toJson(graph: link)],
        'count': res.claims.length,
        'statistics': res.statistics,
        'metadata': res.metadata,
      });
    });

    // ---- patterns, skills, rubrics ---------------------------------------------------------------------
    _add(
        'factgraph.pattern.upsert',
        'Create or update a pattern',
        _schema({
          ...w,
          'patternId': _str,
          'name': _str,
          'description': _str,
          'scope': {
            'type': 'string',
            'enum': ['person', 'team', 'project', 'global']
          },
          'features': _obj,
          'supportingFactIds': _strList,
          'confidence': _num,
          'status': {
            'type': 'string',
            'enum': [for (final s in PatternStatus.values) s.name]
          },
        }, [
          'name',
          'scope',
          'features'
        ]), (a) async {
      final (p, created) = await r.skillOpsService.upsertPattern(
        patternId: a['patternId'] as String?,
        workspaceId: _ws(a),
        name: _need(a, 'name'),
        description: (a['description'] as String?) ?? '',
        scope: PatternScope.values.byName(_need(a, 'scope')),
        features: (a['features'] as Map).cast<String, dynamic>(),
        supportingFactIds: (a['supportingFactIds'] as List?)?.cast<String>(),
        confidence: (a['confidence'] as num?)?.toDouble(),
        status: a['status'] == null
            ? null
            : PatternStatus.values.byName('${a['status']}'),
      );
      return _ok({'patternId': p.patternId, 'pattern': p, 'created': created});
    }, mutates: true);
    _add(
        'factgraph.pattern.list',
        'List patterns',
        _schema({
          ...w,
          'scope': {
            'type': 'string',
            'enum': ['person', 'team', 'project', 'global']
          },
          'status': {
            'type': 'string',
            'enum': [for (final s in PatternStatus.values) s.name]
          },
          'minConfidence': _num,
          'limit': {
            'type': 'integer',
            'minimum': 0,
            'maximum': 100,
            'default': 20
          },
          'offset': {'type': 'integer', 'minimum': 0, 'default': 0},
          'paginationMode': {
            'type': 'string',
            'enum': ['offset', 'cursor']
          },
          'cursor': _str,
          'direction': {
            'type': 'string',
            'enum': ['forward', 'backward']
          },
        }), (a) async {
      final all = await r.skillOpsStorage
          .queryPatterns(PatternQuery(workspaceId: _ws(a)));
      final scope = a['scope'] as String?, status = a['status'] as String?;
      final min = (a['minConfidence'] as num?)?.toDouble();
      final list = [
        for (final p in all)
          if ((scope == null || p.scope.name == scope) &&
              (status == null
                  ? p.status != PatternStatus.archived
                  : p.status.name == status) &&
              (min == null || p.confidence >= min))
            p,
      ];
      return _page(list, a, key: (p) => p.patternId);
    });
    _add(
        'factgraph.pattern.mine',
        'Mine patterns from fact history and collected signals',
        _schema({
          ...w,
          'scope': {
            'type': 'string',
            'enum': ['person', 'team', 'project', 'global'],
            'default': 'person'
          },
          'domain': _str,
          'factTypes': _strList,
          'windowDays': {'type': 'integer', 'default': 7},
          'minObservations': {'type': 'integer', 'default': 5},
          'minClusterSize': {'type': 'integer', 'default': 5},
          'maxContradictionRate': {'type': 'number', 'default': 0.2},
          'minConfidence': {'type': 'number', 'default': 0.6},
          'useLLM': {'type': 'boolean', 'default': false},
          'dryRun': {'type': 'boolean', 'default': false},
          'minSignalsForMining': _int,
          'source': {
            'type': 'string',
            'enum': ['facts', 'signals', 'both'],
            'default': 'both'
          },
        }), (a) async {
      if (a['useLLM'] == true) {
        throw ToolArgumentError(
            'useLLM needs a model for pattern naming, and none is configured');
      }
      final source = (a['source'] as String?) ?? 'both';
      final dry = a['dryRun'] == true;
      final minConf = (a['minConfidence'] as num?)?.toDouble() ?? 0.6;
      final domain = a['domain'] as String?;
      final scope =
          PatternScope.values.byName((a['scope'] as String?) ?? 'person');
      final found = <Pattern>[];
      var signalsUsed = 0;
      final rejected = <String, int>{};
      final store = r.claimSignals;
      if (source != 'facts' && store != null) {
        final config = PatternMiningConfig(
          windowDays: (a['windowDays'] as num?)?.toInt() ?? 7,
          minSignalsForMining:
              (a['minSignalsForMining'] as num?)?.toInt() ?? 10,
          minClusterSize: (a['minClusterSize'] as num?)?.toInt() ?? 5,
          minObservations: (a['minObservations'] as num?)?.toInt() ?? 5,
          maxContradictionRate:
              (a['maxContradictionRate'] as num?)?.toDouble() ?? 0.2,
        );
        final now = _clock();
        var signals = await store.querySignals(_ws(a),
            since: now.subtract(Duration(days: config.windowDays)));
        if (domain != null) {
          signals = [
            for (final s in signals)
              if (s.features.domain == domain) s
          ];
        }
        final existing = await r.skillOpsStorage
            .queryPatterns(PatternQuery(workspaceId: _ws(a)));
        final res = minePatterns(_ws(a), signals,
            existing: existing, config: config, now: now);
        signalsUsed = res.signalsUsed;
        rejected.addAll(
            {for (final e in res.rejected.entries) e.key.name: e.value});
        for (var p in res.patterns) {
          if (p.confidence < minConf) {
            rejected['belowMinConfidence'] =
                (rejected['belowMinConfidence'] ?? 0) + 1;
            continue;
          }
          p = p.copyWith(scope: scope, metadata: {
            ...p.metadata,
            'mining': {
              'minedAt': _clock().toUtc().toIso8601String(),
              'algorithm': 'sequence',
              'factsAnalyzed': res.signalsUsed,
              'patternsFound': res.patterns.length,
              'miningDuration':
                  (_clock().difference(now).inMilliseconds) / 1000.0,
            },
          });
          if (!dry) await r.skillOpsStorage.savePattern(p);
          found.add(p);
        }
      } else if (source == 'signals') {
        throw StateError('No claim signal store is configured');
      }
      var fromFacts = 0;
      final miner = r.patternMiner;
      if (source != 'signals' && miner != null && !dry) {
        fromFacts = (await miner.mineAll(_ws(a))).length;
      }
      return _ok({
        'patterns': found,
        'summary': {
          'created': dry ? 0 : found.length,
          'proposed': found.length,
          'fromFacts': fromFacts,
          'signalsUsed': signalsUsed,
          'rejected': rejected,
          'dryRun': dry,
        },
        'created': dry ? 0 : found.length,
        'signalsUsed': signalsUsed,
      });
    }, mutates: true);
    _add(
        'factgraph.skill.define',
        'Create or update a skill',
        _schema({
          ...w,
          'skillId': _str,
          'name': _str,
          'description': _str,
          'version': _str,
          'steps': {'type': 'array', 'items': _obj},
          'requiredEvidenceTypes': _strList,
          'qualityGates': {'type': 'array', 'items': _obj},
          'applicability': _strList,
          'status': {
            'type': 'string',
            'enum': [for (final s in SkillStatus.values) s.name],
            'default': 'draft'
          },
        }, [
          'name',
          'steps'
        ]), (a) async {
      final (s, created) = await r.skillOpsService.defineSkill(
        skillId: a['skillId'] as String?,
        workspaceId: _ws(a),
        name: _need(a, 'name'),
        description: (a['description'] as String?) ?? '',
        version: a['version'] as String?,
        steps: [
          for (final x in (a['steps'] as List))
            SkillStep.fromJson((x as Map).cast<String, dynamic>()),
        ],
        requiredEvidenceTypes:
            (a['requiredEvidenceTypes'] as List?)?.cast<String>(),
        qualityGates: a['qualityGates'] == null
            ? null
            : [
                for (final x in (a['qualityGates'] as List))
                  QualityGate.fromJson((x as Map).cast<String, dynamic>()),
              ],
        applicability: (a['applicability'] as List?)?.cast<String>(),
        status: SkillStatus.values.byName((a['status'] as String?) ?? 'draft'),
      );
      return _ok({'skillId': s.skillId, 'skill': s, 'created': created});
    }, mutates: true);
    _add(
        'factgraph.skill.run',
        'Execute a skill and record the run',
        _schema({
          ...w,
          'skillId': _str,
          'inputs': _obj,
          'targetId': _str,
          'dryRun': {'type': 'boolean', 'default': false},
          'continueOnWarning': {'type': 'boolean', 'default': true},
          'input': _obj,
        }, [
          'skillId'
        ]), (a) async {
      final inputs = {
        ...?(a['input'] as Map?)?.cast<String, dynamic>(),
        ...?(a['inputs'] as Map?)?.cast<String, dynamic>(),
        if (a['targetId'] != null) 'targetId': a['targetId'],
      };
      final runs = r.skillRunService;
      if (runs == null) {
        final res = await r.skillOpsService
            .executeSkill(skillId: _need(a, 'skillId'), input: inputs);
        return _ok({
          'runId': res.runId ?? res.executionId,
          'outputs': res.output,
          'artifactIds': const <String>[],
          'stepResults': const <Object>[],
          'gateResults': const <Object>[],
          'result': _executionJson(res),
        });
      }
      final dry = a['dryRun'] == true;
      final run = await runs.execute(
        _need(a, 'skillId'),
        inputs,
        workspaceId: _ws(a),
        dryRun: dry,
        requireAvailable: !dry,
        continueOnWarning: a['continueOnWarning'] != false,
      );
      return _ok({
        'runId': run.runId,
        'skillRun': run,
        'stepResults': [
          for (final x in run.stepExecutions)
            {
              'stepId': x.stepId,
              'status': x.status.name,
              'outputs': x.outputs,
              'duration': (x.finishedAt ?? x.startedAt)
                  .difference(x.startedAt)
                  .inMilliseconds,
              if (x.failureReason != null) 'failureReason': x.failureReason,
            },
        ],
        'gateResults': [
          for (final g in run.gateChecks)
            {
              'gateId': g.gateId,
              'passed': g.passed,
              'action': g.actionTaken.name
            },
        ],
        'outputs': run.outputs ?? const {},
        'artifactIds': run.artifactIds,
        'status': run.status.name,
        if (run.blockReason != null) 'blockReason': run.blockReason,
      });
    }, mutates: true);
    _add(
        'factgraph.skill.list',
        'List skills',
        _schema({
          ...w,
          'status': {
            'type': 'string',
            'enum': [for (final s in SkillStatus.values) s.name]
          },
          'applicability': _str,
          'limit': {
            'type': 'integer',
            'minimum': 0,
            'maximum': 100,
            'default': 20
          },
          'offset': {'type': 'integer', 'minimum': 0, 'default': 0},
          'paginationMode': {
            'type': 'string',
            'enum': ['offset', 'cursor']
          },
          'cursor': _str,
          'direction': {
            'type': 'string',
            'enum': ['forward', 'backward']
          },
        }), (a) async {
      final all = await r.skillOpsStorage.querySkills(SkillQuery(
        workspaceId: _ws(a),
        status: a['status'] == null
            ? null
            : SkillStatus.values.byName(a['status'] as String),
      ));
      final ap = a['applicability'] as String?;
      final list = [
        for (final s in all)
          if (ap == null || s.applicability.contains(ap)) s
      ];
      return _page(list, a, key: (x) => x.skillId);
    });
    _add(
        'factgraph.rubric.define',
        'Create or update an evaluation rubric',
        _schema({
          ...w,
          'rubricId': _str,
          'name': _str,
          'description': _str,
          'version': _str,
          'dimensions': {'type': 'array', 'items': _obj},
          'weights': _obj,
          'thresholds': _obj,
          'policyBinding': _str,
          'status': {
            'type': 'string',
            'enum': ['draft', 'active', 'deprecated'],
            'default': 'draft'
          },
        }, [
          'name',
          'dimensions',
          'weights'
        ]), (a) async {
      final (rub, created) = await r.skillOpsService.defineRubric(
        rubricId: a['rubricId'] as String?,
        workspaceId: _ws(a),
        name: _need(a, 'name'),
        description: (a['description'] as String?) ?? '',
        version: a['version'] as String?,
        dimensions: [
          for (final d in (a['dimensions'] as List))
            RubricDimension.fromJson((d as Map).cast<String, dynamic>()),
        ],
        weights: {
          for (final e in (a['weights'] as Map).entries)
            '${e.key}': (e.value as num).toDouble(),
        },
        thresholds: (a['thresholds'] as Map?)?.cast<String, dynamic>(),
        policyBinding: a['policyBinding'] as String?,
        status: RubricStatus.values.byName((a['status'] as String?) ?? 'draft'),
      );
      return _ok({'rubricId': rub.rubricId, 'rubric': rub, 'created': created});
    }, mutates: true);
    _add(
        'factgraph.rubric.evaluate',
        'Run a deterministic evaluation using a rubric',
        _schema({
          ...w,
          'rubricId': _str,
          'rubricVersion': _str,
          'input': {
            'type': 'object',
            'properties': {
              'targetType': _str,
              'targetId': _str,
              'factIds': _strList,
              'viewIds': _strList,
              'params': _obj,
            },
          },
          'asOf': _str,
          'period': {
            'type': 'object',
            'properties': {'start': _str, 'end': _str},
          },
          'policyVersion': _str,
          'idempotencyKey': _str,
          'targetType': _str,
          'targetId': _str,
          'factIds': _strList,
        }, [
          'rubricId',
          'input'
        ]), (a) async {
      final inp = (a['input'] as Map).cast<String, dynamic>();
      final pd = (a['period'] as Map?)?.cast<String, dynamic>();
      final asOf = a['asOf'] == null ? null : _date(a, 'asOf');
      final run = await r.skillOpsService.evaluate(
        workspaceId: _ws(a),
        rubricId: _need(a, 'rubricId'),
        rubricVersion: a['rubricVersion'] as String?,
        asOf: asOf,
        period: pd == null
            ? null
            : Period(
                start: DateTime.parse('${pd['start']}'),
                end: DateTime.parse('${pd['end']}')),
        policyVersion: (a['policyVersion'] as String?) ?? '1.0.0',
        idempotencyKey: a['idempotencyKey'] as String?,
        input: EvaluationInput(
          targetType: (inp['targetType'] as String?) ?? 'custom',
          targetId: inp['targetId'] as String?,
          factIds: (inp['factIds'] as List?)?.cast<String>() ?? const [],
          viewIds: (inp['viewIds'] as List?)?.cast<String>() ?? const [],
          params: (inp['params'] as Map?)?.cast<String, dynamic>() ?? const {},
        ),
      );
      return _ok({
        'evaluationId': run.evaluationId,
        'evaluationRun': run,
        'evaluation': run,
        'output': run.output,
        'reproducibility': {
          'rubricVersion': run.rubricVersion,
          'policyVersion': run.policyVersion,
          'asOf': run.asOf,
          'idempotencyKey': run.idempotencyKey,
        },
      });
    }, mutates: true);
    _add(
        'factgraph.rubric.list',
        'List rubrics',
        _schema({
          ...w,
          'status': {
            'type': 'string',
            'enum': ['draft', 'active', 'deprecated']
          },
          'policyBinding': _str,
          'limit': {
            'type': 'integer',
            'minimum': 0,
            'maximum': 100,
            'default': 20
          },
          'offset': {'type': 'integer', 'minimum': 0, 'default': 0},
          'paginationMode': {
            'type': 'string',
            'enum': ['offset', 'cursor']
          },
          'cursor': _str,
          'direction': {
            'type': 'string',
            'enum': ['forward', 'backward']
          },
        }), (a) async {
      final all = await r.skillOpsStorage
          .queryRubrics(RubricQuery(workspaceId: _ws(a)));
      final st = a['status'] as String?, pb = a['policyBinding'] as String?;
      final list = [
        for (final x in all)
          if ((st == null || x.status.name == st) &&
              (pb == null || x.policyBinding == pb))
            x,
      ];
      return _page(list, a, key: (x) => x.rubricId);
    });

    // ---- additional tools (spec 15) --------------------------------------------------------------
    _add(
        'factgraph.context.prioritize',
        'Rank facts for a context by recency, centrality and confidence within a budget',
        _schema({
          ...w,
          'query': {
            'type': 'object',
            'properties': {
              'entityIds': _strList,
              'factTypes': _strList,
              'recencyWeight': {'type': 'number', 'default': 0.3},
              'centralityWeight': {'type': 'number', 'default': 0.3},
              'confidenceWeight': {'type': 'number', 'default': 0.4},
            },
          },
          'budget': {
            'type': 'object',
            'properties': {'maxTokens': _int, 'maxNodes': _int},
          },
          'asOf': _str,
        }, [
          'query',
          'budget'
        ]), (a) async {
      final q = (a['query'] as Map).cast<String, dynamic>();
      final bud = (a['budget'] as Map).cast<String, dynamic>();
      final res = await r.contextService.builder.prioritize(
        workspaceId: _ws(a),
        entityIds: (q['entityIds'] as List?)?.cast<String>() ?? const [],
        factTypes: (q['factTypes'] as List?)?.cast<String>(),
        recencyWeight: (q['recencyWeight'] as num?)?.toDouble() ?? 0.3,
        centralityWeight: (q['centralityWeight'] as num?)?.toDouble() ?? 0.3,
        confidenceWeight: (q['confidenceWeight'] as num?)?.toDouble() ?? 0.4,
        maxTokens: (bud['maxTokens'] as num?)?.toInt() ?? 4096,
        maxNodes: (bud['maxNodes'] as num?)?.toInt() ?? 0,
        asOf: a['asOf'] == null ? null : _date(a, 'asOf'),
      );
      return _ok({
        'prioritizedNodes': [
          for (final n in res.nodes)
            {
              'nodeId': n.nodeId,
              'nodeType': n.nodeType,
              'priorityScore': n.priorityScore,
              'tokenEstimate': n.tokenEstimate,
              'inclusionReason': n.inclusionReason,
            },
        ],
        'budget': {
          'tokensUsed': res.tokensUsed,
          'nodesIncluded': res.nodesIncluded,
          'tokenUtilization': res.tokenUtilization,
        },
        'cutoffScore': res.cutoffScore,
      });
    });
    final refresh = r.summaryRefreshService;
    if (refresh != null) {
      _add(
          'factgraph.summary.cascade',
          'Batch mark summaries stale based on source changes',
          _schema({
            ...w,
            'sourceId': _str,
            'sourceType': {
              'type': 'string',
              'enum': ['evidence', 'fact', 'summary']
            },
            'cascadeDepth': {
              'type': 'integer',
              'minimum': 1,
              'maximum': 10,
              'default': 5
            },
            'dryRun': {'type': 'boolean', 'default': false},
          }, [
            'sourceId',
            'sourceType'
          ]), (a) async {
        final depth = (a['cascadeDepth'] as num?)?.toInt() ?? 5;
        if (depth < 1 || depth > 10)
          throw ToolArgumentError('cascadeDepth must be 1..10');
        final res = await refresh.cascadeFromSource(
          _ws(a),
          _need(a, 'sourceId'),
          _need(a, 'sourceType'),
          maxDepth: depth,
          dryRun: a['dryRun'] == true,
        );
        return _ok({
          'affectedSummaries': [
            for (final e in res.affected)
              {
                'summaryId': e.summaryId,
                'depth': e.depth,
                'previousState': e.previousState,
                'reason': e.reason,
              },
          ],
          'totalAffected': res.affected.length,
          'cascadeTree': res.tree,
          'dryRun': a['dryRun'] == true,
        });
      }, mutates: true);
    }
    final queue = r.claimValidationQueue;
    if (queue != null) {
      _add(
          'factgraph.claim.dispute',
          'Record and manage claim contradictions',
          _schema({
            ...w,
            'claimId': _str,
            'contradictingClaimId': _str,
            'contradictingFactId': _str,
            'disputeType': {
              'type': 'string',
              'enum': ['factual', 'logical', 'temporal', 'semantic']
            },
            'evidence': _str,
            'severity': {
              'type': 'string',
              'enum': ['minor', 'moderate', 'critical'],
              'default': 'moderate'
            },
          }, [
            'claimId',
            'disputeType'
          ]), (a) async {
        final d = await queue.recordDispute(
          _need(a, 'claimId'),
          contradictingClaimId: a['contradictingClaimId'] as String?,
          contradictingFactId: a['contradictingFactId'] as String?,
          disputeType: _need(a, 'disputeType'),
          evidence: a['evidence'] as String?,
          severity: (a['severity'] as String?) ?? 'moderate',
        );
        return _ok({
          'disputeId': d.disputeId,
          'status': d.status,
          'affectedClaims': d.affectedClaims,
          'recommendedAction': d.recommendedAction,
        });
      }, mutates: true);
      _add(
          'factgraph.claim.priority',
          'Get validation priority for claims',
          _schema({
            ...w,
            'claimIds': _strList,
            'limit': {'type': 'integer', 'default': 100},
            'minPriority': {'type': 'number', 'minimum': 0, 'maximum': 1},
            'domain': _str,
          }), (a) async {
        final ws = _ws(a);
        final all = await queue.peek(ws, limit: 1 << 30);
        final pos = {
          for (var i = 0; i < all.length; i++) all[i].claim.claimId: i + 1
        };
        final rep = await queue.report(ws);
        final perSecond =
            ((rep['processingRate'] as num?)?.toDouble() ?? 0) / 3600;
        String? wait(int? p) => p == null
            ? null
            : perSecond <= 0
                ? 'unknown'
                : '${(p / perSecond).round()}s';
        final ids = (a['claimIds'] as List?)?.cast<String>();
        final minP = (a['minPriority'] as num?)?.toDouble();
        final limit = (a['limit'] as num?)?.toInt() ?? 100;
        final list = [
          for (final q in all)
            if ((ids == null || ids.isEmpty || ids.contains(q.claim.claimId)) &&
                (minP == null || q.scores.total >= minP) &&
                (a['domain'] == null ||
                    ((q.claim.metadata['validation'] as Map?)?['domain'] ==
                        a['domain'])))
              q,
        ].take(limit).toList();
        return _ok({
          'claims': [
            for (final q in list)
              {
                'claimId': q.claim.claimId,
                'priority': q.scores.total,
                'bucket': q.scores.bucket.name,
                'queuePosition': pos[q.claim.claimId],
                'estimatedWait': wait(pos[q.claim.claimId]),
                'factors': {
                  'risk': q.scores.risk,
                  'impact': q.scores.impact,
                  'urgency': q.scores.urgency,
                  'confidenceGap': q.scores.confidenceGap,
                  'source': q.scores.source,
                },
              },
          ],
          'queueStats': {
            'totalPending': rep['totalPending'],
            'byBucket': rep['byBucket'],
            'averageWait': rep['averageWaitTime'],
          },
        });
      });
    }
    _add(
        'factgraph.pattern.deprecate',
        'Deprecate a confirmed pattern',
        _schema({
          'patternId': _str,
          'reason': _str,
          'replacementPatternId': _str,
          'effectiveDate': _str,
          'migrateSkills': {'type': 'boolean', 'default': true},
        }, [
          'patternId',
          'reason'
        ]), (a) async {
      final d = await r.skillOpsService.deprecatePattern(
        _need(a, 'patternId'),
        reason: _need(a, 'reason'),
        replacementPatternId: a['replacementPatternId'] as String?,
        effectiveDate:
            a['effectiveDate'] == null ? null : _date(a, 'effectiveDate'),
        migrateSkills: a['migrateSkills'] != false,
      );
      return _ok({
        'success': true,
        'affectedSkills': [
          for (final s in d.affectedSkills)
            {
              'skillId': s.skillId,
              'action': s.action,
              if (s.newPatternId != null) 'newPatternId': s.newPatternId,
            },
        ],
        'deprecationRecord': {
          'deprecationId': d.record['deprecationId'],
          'timestamp': d.record['timestamp'],
        },
      });
    }, mutates: true);
    _add(
        'factgraph.skill.test',
        'Test a skill without side effects',
        _schema({
          'skillId': _str,
          'version': _str,
          'testCases': {
            'type': 'array',
            'items': {
              'type': 'object',
              'properties': {
                'name': _str,
                'inputs': _obj,
                'expectedOutput': _obj,
                'timeout': _int,
              },
            },
          },
          'contextOverrides': _obj,
          'mockPorts': {
            'type': 'object',
            'properties': {'llm': _obj, 'mcp': _obj},
          },
          'input': _obj,
        }, [
          'skillId'
        ]), (a) async {
      final runs = r.skillRunService;
      final cases = [
        for (final c in (a['testCases'] as List?) ?? const [])
          SkillTestCase(
            name: '${(c as Map)['name'] ?? 'case'}',
            inputs: (c['inputs'] as Map?)?.cast<String, dynamic>() ?? const {},
            expectedOutput:
                (c['expectedOutput'] as Map?)?.cast<String, dynamic>(),
            timeoutMs: (c['timeout'] as num?)?.toInt(),
          ),
      ];
      if (runs == null) {
        // Without run storage the skill is tried once through the service.
        final res = await r.skillOpsService.testSkill(
            skillId: _need(a, 'skillId'),
            input: (a['input'] as Map?)?.cast<String, dynamic>() ?? const {});
        return _ok({
          'results': [
            {
              'testCase': 'default',
              'passed': res.success,
              'actualOutput': res.output,
              'duration': res.durationMs,
              if (res.error != null) 'error': res.error,
            },
          ],
          'summary': {
            'total': 1,
            'passed': res.success ? 1 : 0,
            'failed': res.success ? 0 : 1,
            'passRate': res.success ? 1.0 : 0.0
          },
          'coverage': {
            'stepsExecuted': res.success ? 1 : 0,
            'totalSteps': 1,
            'branchesCovered': const <String>[]
          },
          'result': _executionJson(res),
        });
      }
      final rep = await runs.test(
        _need(a, 'skillId'),
        version: a['version'] as String?,
        cases: cases,
        contextOverrides:
            (a['contextOverrides'] as Map?)?.cast<String, dynamic>() ??
                const {},
        mockPorts:
            (a['mockPorts'] as Map?)?.cast<String, dynamic>() ?? const {},
      );
      return _ok({
        'results': [
          for (final x in rep.results)
            {
              'testCase': x.testCase,
              'passed': x.passed,
              'actualOutput': x.actualOutput,
              'expectedOutput': x.expectedOutput,
              'diff': x.diff,
              'duration': x.durationMs,
              if (x.error != null) 'error': x.error,
            },
        ],
        'summary': {
          'total': rep.results.length,
          'passed': rep.passed,
          'failed': rep.results.length - rep.passed,
          'passRate':
              rep.results.isEmpty ? 0.0 : rep.passed / rep.results.length,
        },
        'coverage': {
          'stepsExecuted': rep.stepsExecuted,
          'totalSteps': rep.totalSteps,
          'branchesCovered': rep.branchesCovered,
        },
      });
    });
    _add(
        'factgraph.rubric.explain',
        'Generate a rubric explanation',
        _schema({
          'rubricId': _str,
          'evaluationRunId': _str,
          'format': {
            'type': 'string',
            'enum': ['summary', 'detailed', 'technical'],
            'default': 'summary'
          },
          'language': {'type': 'string', 'default': 'en'},
        }, [
          'rubricId'
        ]), (a) async {
      final rubric = await r.skillOpsService.getRubric(_need(a, 'rubricId'));
      if (rubric == null) throw ArgumentError('Rubric not found');
      final fmt = (a['format'] as String?) ?? 'summary';
      final lang = (a['language'] as String?) ?? 'en';
      EvaluationRun? run;
      if (a['evaluationRunId'] != null) {
        run =
            await r.skillOpsService.getEvaluationRun('${a['evaluationRunId']}');
        if (run == null) throw ArgumentError('Evaluation run not found');
      }
      return _ok({
        'explanation':
            explainRubricStructured(rubric, format: fmt, language: lang),
        if (run != null)
          'evaluationExplanation':
              explainEvaluation(rubric, run, format: fmt, language: lang),
        'text': explainRubric(rubric),
      });
    });
    final signalStore = r.claimSignals;
    if (signalStore != null) {
      _add(
          'factgraph.signal.collect',
          'Collect claim signals for pattern mining',
          _schema({
            ...w,
            'domain': _str,
            'signalTypes': {
              'type': 'array',
              'items': {
                'type': 'string',
                'enum': ['positive', 'negative', 'conflict', 'pending']
              },
            },
            'fromDate': _str,
            'toDate': _str,
            'limit': {'type': 'integer', 'default': 1000},
          }, [
            'fromDate',
            'toDate'
          ]), (a) async {
        final from = _date(a, 'fromDate'), to = _date(a, 'toDate');
        final types = (a['signalTypes'] as List?)?.cast<String>();
        final domain = a['domain'] as String?;
        final limit = (a['limit'] as num?)?.toInt() ?? 1000;
        final all = await signalStore.querySignals(_ws(a), since: from);
        final signals = [
          for (final s in all)
            if (!s.timestamp.isAfter(to) &&
                (types == null || types.contains(s.type.name)) &&
                (domain == null || s.features.domain == domain))
              s,
        ].take(limit).toList();
        final byType = <String, int>{}, byDomain = <String, int>{};
        for (final s in signals) {
          byType[s.type.name] = (byType[s.type.name] ?? 0) + 1;
          byDomain[s.features.domain] = (byDomain[s.features.domain] ?? 0) + 1;
        }
        return _ok({
          'signals': [
            for (final s in signals)
              {
                'signalId': s.signalId,
                'claimId': s.claimId,
                'type': s.type.name,
                'timestamp': s.timestamp,
                'domain': s.features.domain,
                'strength': s.signalStrength,
                'features': {
                  'claimType': s.features.claimType,
                  'structuralPattern': s.features.structuralPattern,
                  'factTypes': s.features.factTypes,
                },
              },
          ],
          'summary': {
            'total': signals.length,
            'byType': byType,
            'byDomain': byDomain
          },
        });
      });
    }
    final fb = r.patternFeedback;
    if (fb != null) {
      _add(
          'factgraph.feedback.trigger',
          'Trigger L3 to L1 feedback processing',
          _schema({
            ...w,
            'sourceType': {
              'type': 'string',
              'enum': ['pattern', 'skill', 'evaluation']
            },
            'sourceId': _str,
            'feedbackType': {
              'type': 'string',
              'enum': [
                'strengthenClassification',
                'weakenClassification',
                'proposeNewCategory',
                'triggerPolicyReview'
              ]
            },
            'autoApply': {'type': 'boolean', 'default': false},
            'knownCategories': _strList,
          }, [
            'sourceType',
            'sourceId'
          ]), (a) async {
        final id = _need(a, 'sourceId');
        final apply = a['autoApply'] == true;
        final known = (a['knownCategories'] as List?)?.cast<String>().toSet();
        final want = a['feedbackType'] as String?;
        final updates = <Map<String, dynamic>>[];
        final needsApproval = <Map<String, dynamic>>[];
        var classifications = 0, policies = 0;

        bool wanted(ClassificationFeedbackAction act) =>
            want == null ||
            switch (act) {
              ClassificationFeedbackAction.strengthen =>
                want == 'strengthenClassification',
              ClassificationFeedbackAction.flagForReview =>
                want == 'weakenClassification' || want == 'triggerPolicyReview',
              _ => want == 'proposeNewCategory',
            };

        Future<void> fromPattern(Pattern? p) async {
          if (p == null) return;
          for (final f in await fb.onPatternConfirmed(p,
              knownCategories: known, apply: apply)) {
            if (!wanted(f.action)) continue;
            classifications++;
            if (f.action == ClassificationFeedbackAction.flagForReview)
              policies++;
            final updateId = 'upd_${updates.length + 1}';
            final applied = f.applied;
            updates.add({
              'updateId': updateId,
              'entityType': 'classification',
              'entityId': f.classificationId ?? f.proposedCategoryId,
              'updateType': f.action.name,
              'before': f.before,
              'after': f.after,
              'applied': applied,
              'reason': f.reason,
            });
            if (!applied) {
              needsApproval.add({
                'updateId': updateId,
                'reason': f.action == ClassificationFeedbackAction.strengthen
                    ? 'autoApply is off'
                    : 'needs a person: ${f.reason}',
              });
            }
          }
        }

        switch (_need(a, 'sourceType')) {
          case 'pattern':
            final p = await r.skillOpsService.getPattern(id);
            if (p == null) throw ArgumentError('Pattern not found');
            await fromPattern(p);
          case 'skill':
            final skill = await r.skillOpsStorage.getSkill(id);
            if (skill == null) throw ArgumentError('Skill not found');
            final pid = skill.metadata['sourcePatternId'] as String?;
            await fromPattern(
                pid == null ? null : await r.skillOpsService.getPattern(pid));
          case 'evaluation':
            final ev = await r.skillOpsStorage.getEvaluationRun(id);
            if (ev == null) throw ArgumentError('Evaluation not found');
            final promo = r.skillPromotionService;
            Pattern? p;
            if (promo != null && apply) {
              p = await promo.processEvaluation(ev);
            } else {
              final skill = ev.input.targetId == null
                  ? null
                  : await r.skillOpsStorage.getSkill(ev.input.targetId!);
              final pid = skill?.metadata['sourcePatternId'] as String?;
              p = pid == null ? null : await r.skillOpsService.getPattern(pid);
              if (p != null) {
                final total = ev.output.totalScore;
                final delta = total >= 90
                    ? 0.05
                    : total < 60
                        ? -0.1
                        : 0.0;
                if (delta != 0) {
                  updates.add({
                    'updateId': 'upd_${updates.length + 1}',
                    'entityType': 'pattern',
                    'entityId': p.patternId,
                    'updateType':
                        delta > 0 ? 'raiseConfidence' : 'lowerConfidence',
                    'before': {'confidence': p.confidence},
                    'after': {
                      'confidence': (p.confidence + delta).clamp(0.0, 1.0)
                    },
                    'applied': false,
                  });
                  needsApproval.add({
                    'updateId': 'upd_${updates.length}',
                    'reason': 'autoApply is off'
                  });
                }
              }
            }
            if (p != null && apply) {
              updates.add({
                'updateId': 'upd_${updates.length + 1}',
                'entityType': 'pattern',
                'entityId': p.patternId,
                'updateType': 'confidenceUpdated',
                'before': null,
                'after': {'confidence': p.confidence},
                'applied': true,
              });
            }
            if (p != null &&
                (p.status == PatternStatus.confirmed ||
                    p.status == PatternStatus.codified)) {
              await fromPattern(p);
            }
          default:
            throw ArgumentError(
                'sourceType must be pattern, skill or evaluation');
        }
        return _ok({
          'feedbackId': 'fb_${_clock().microsecondsSinceEpoch}',
          'updates': updates,
          'classificationsAffected': classifications,
          'policiesReviewed': policies,
          'requiresApproval': needsApproval,
        });
      }, mutates: true);
    }
    _add(
        'factgraph.view.reproduce',
        'Compute a view again and verify it reproduces',
        _schema({
          'viewId': _str,
          'asOf': _str,
          'policyVersion': _str,
        }, [
          'viewId'
        ]), (a) async {
      final res = await r.factGraphService.reproduceView(
        _need(a, 'viewId'),
        asOf: a['asOf'] == null ? null : _date(a, 'asOf'),
        policyVersion: a['policyVersion'] as String?,
      );
      final queryHash = sha256
          .convert(utf8.encode(jsonEncode([
            res.view.viewType,
            res.view.period.start.toUtc().toIso8601String(),
            res.view.period.end.toUtc().toIso8601String(),
            res.view.scope,
            res.asOf.toUtc().toIso8601String(),
            res.policyVersion,
          ])))
          .toString();
      return _ok({
        'view': res.view,
        'identical': res.identical,
        'recomputedMetrics': res.recomputed,
        'reproducibility': {
          'inputHash': res.inputHash,
          'queryHash': queryHash,
          'policyVersion': res.policyVersion,
          'asOf': res.asOf,
          'snapshotId': 'snap_${res.inputHash.substring(0, 16)}',
          'budgetUsed': {'tokens': 0, 'nodes': res.factCount},
          'algorithm': 'view-v1',
        },
        'verification': {
          'canReproduce': res.identical,
          'reproductionCommand': jsonEncode({
            'tool': 'factgraph.view.get',
            'arguments': {
              'viewType': res.view.viewType,
              'period': {
                'start': res.view.period.start.toUtc().toIso8601String(),
                'end': res.view.period.end.toUtc().toIso8601String(),
              },
              'scope': res.view.scope,
              'asOf': res.asOf.toUtc().toIso8601String(),
              'policyVersion': res.policyVersion,
            },
          }),
        },
      });
    });
    _add(
        'factgraph.context.reproduce',
        'Build a context bundle with full reproducibility',
        _schema({
          ...w,
          'query': {
            'type': 'object',
            'properties': {
              'text': _str,
              'entityIds': _strList,
              'factTypes': _strList,
            },
          },
          'budget': {
            'type': 'object',
            'properties': {
              'maxTokens': _int,
              'maxNodes': _int,
              'maxSentences': _int
            },
          },
          'asOf': _str,
        }, [
          'query',
          'budget'
        ]), (a) async {
      final q = a['query'];
      final qm = q is Map ? q.cast<String, dynamic>() : {'text': '$q'};
      final bud = (a['budget'] as Map).cast<String, dynamic>();
      final asOf = a['asOf'] == null ? _clock() : _date(a, 'asOf');
      final text = (qm['text'] ?? qm['query'] ?? '') as String;
      final b = await r.contextService.buildContext(
        workspaceId: _ws(a),
        query: text,
        tokenBudget: (bud['maxTokens'] as num?)?.toInt() ?? 4096,
        maxNodes: (bud['maxNodes'] as num?)?.toInt() ?? 0,
        maxSentences: (bud['maxSentences'] as num?)?.toInt() ?? 100,
        asOf: asOf,
        seedEntityIds: (qm['entityIds'] as List?)?.cast<String>() ?? const [],
        filters: ContextFilters(
            factTypes: (qm['factTypes'] as List?)?.cast<String>()),
      );
      String hash(Object? v) =>
          sha256.convert(utf8.encode(jsonEncode(v))).toString();
      final usage = (b.metadata['budgetUsage'] as Map?) ?? const {};
      return _ok({
        'bundleId': b.bundleId,
        'bundle': {
          'facts': b.facts,
          'summaries': b.summaries,
          'evidenceRefs': b.evidenceRefs,
          'openQuestions': [for (final x in b.openQuestions) x.description],
          'tokenEstimate': b.tokenEstimate,
          'asOf': b.asOf,
          'policyVersion': b.policyVersion,
        },
        'reproducibility': {
          'bundleHash': hash([
            for (final s in b.summaries) 's:${s.summaryId}',
            for (final f in b.facts) 'f:${f.factId}',
          ]),
          'inputHash': hash([
            text,
            qm['entityIds'],
            qm['factTypes'],
            bud,
            asOf.toUtc().toIso8601String(),
          ]),
          'queryHash': hash(qm),
          'asOf': b.asOf,
          'budgetUsed': {
            'tokens': usage['tokensUsed'],
            'nodes': usage['nodesUsed'],
            'cutoffScore': null,
          },
          'algorithm': {
            'prioritization': 'composite-v1',
            'expansion': 'khop-v1',
            'version': '1',
          },
          'snapshotId': 'snap_${hash([
                asOf.toUtc().toIso8601String(),
                b.facts.length
              ]).substring(0, 16)}',
        },
      });
    }, mutates: true);
    _add(
        'factgraph.queue.stats',
        'Show the state of the work queues',
        _schema({
          ...w,
          'queues': {
            'type': 'array',
            'items': {
              'type': 'string',
              'enum': ['validation', 'refresh', 'mining', 'evaluation']
            },
          },
          'includeHistory': {'type': 'boolean', 'default': false},
          'historyHours': {'type': 'integer', 'default': 24},
        }), (a) async {
      final ws = _ws(a);
      final want = (a['queues'] as List?)?.cast<String>() ??
          const ['validation', 'refresh', 'mining', 'evaluation'];
      final out = <String, Map<String, Object?>>{};
      String? secs(Duration? d) => d == null ? null : '${d.inSeconds}s';
      if (want.contains('validation') && r.claimValidationQueue != null) {
        final rep = await r.claimValidationQueue!.report(ws);
        final st = await r.claimValidationQueue!.stats(ws);
        final waits =
            ((rep['averageWaitTime'] as Map?) ?? const {}).values.cast<int>();
        out['validation'] = {
          'depth': st.totalQueued,
          'processing': st.inProgress,
          'failed': st.disputed,
          'avgWaitTime': waits.isEmpty
              ? null
              : '${waits.reduce((x, y) => x + y) ~/ waits.length}s',
          'avgProcessTime': null,
          'throughput': (rep['processingRate'] as num?)?.toDouble() ?? 0.0,
          'oldestItem': secs(st.oldestWait),
        };
      }
      if (want.contains('refresh') && r.summaryRefreshService != null) {
        final st = await r.summaryRefreshService!.stats(ws);
        out['refresh'] = {
          'depth': st.pending + st.retrying,
          'processing': st.inProgress,
          'failed': st.failed,
          'avgWaitTime': secs(st.oldestWait),
          'avgProcessTime': null,
          'throughput': 0.0,
          'oldestItem': secs(st.oldestWait),
        };
      }
      if (want.contains('mining') && r.claimSignals != null) {
        final since = _clock().subtract(const Duration(days: 7));
        final pending =
            (await r.claimSignals!.querySignals(ws, since: since)).length;
        out['mining'] = {
          'depth': pending,
          'processing': 0,
          'failed': 0,
          'avgWaitTime': null,
          'avgProcessTime': null,
          'throughput': 0.0,
          'oldestItem': null,
        };
      }
      if (want.contains('evaluation')) {
        final runs = await r.skillOpsStorage
            .queryEvaluationRuns(EvaluationRunQuery(workspaceId: ws));
        out['evaluation'] = {
          'depth':
              runs.where((x) => x.status == EvaluationStatus.pending).length,
          'processing':
              runs.where((x) => x.status == EvaluationStatus.running).length,
          'failed':
              runs.where((x) => x.status == EvaluationStatus.failed).length,
          'avgWaitTime': null,
          'avgProcessTime': null,
          'throughput': 0.0,
          'oldestItem': null,
        };
      }
      // Each call is a point of the history.
      final now = _clock();
      for (final e in out.entries) {
        (_queueHistory[e.key] ??= []).add({
          'timestamp': now.toUtc().toIso8601String(),
          'depth': e.value['depth'],
          'throughput': e.value['throughput'],
        });
      }
      final hours = (a['historyHours'] as num?)?.toInt() ?? 24;
      final cutoff = now.subtract(Duration(hours: hours));
      Object? history;
      if (a['includeHistory'] == true) {
        history = {
          for (final e in out.keys)
            e: [
              for (final p
                  in _queueHistory[e] ?? const <Map<String, Object?>>[])
                if (!DateTime.parse('${p['timestamp']}').isBefore(cutoff)) p,
            ],
        };
      }
      return _ok({
        'queues': out,
        if (history != null) 'history': history,
      });
    });
    _add(
        'factgraph.health.check',
        'Check the health of the system',
        _schema({
          ...w,
          'components': {
            'type': 'array',
            'items': {
              'type': 'string',
              'enum': ['storage', 'llm', 'mcp', 'queues', 'cache']
            },
          },
          'deep': {'type': 'boolean', 'default': false},
        }), (a) async {
      final want = (a['components'] as List?)?.cast<String>() ??
          const ['storage', 'llm', 'mcp', 'queues', 'cache'];
      final comps = <String, Map<String, Object?>>{};
      final alerts = <Map<String, Object?>>[];
      Future<void> probe(String name, Future<String?> Function() body) async {
        final t0 = _clock();
        String status = 'healthy';
        String? message;
        try {
          message = await body();
          if (message != null && message.startsWith('!')) {
            status = 'degraded';
            message = message.substring(1);
          }
        } catch (e) {
          status = 'unhealthy';
          message = '$e';
        }
        comps[name] = {
          'status': status,
          'latency': _clock().difference(t0).inMilliseconds,
          if (message != null) 'message': message,
          'lastChecked': _clock().toUtc().toIso8601String(),
        };
        if (status != 'healthy') {
          alerts.add({
            'component': name,
            'severity': status == 'unhealthy' ? 'critical' : 'warning',
            'message': message ?? status
          });
        }
      }

      final ws = _ws(a);
      if (want.contains('storage')) {
        await probe('storage', () async {
          await r.evidenceStorage
              .queryEvidence(EvidenceQuery(workspaceId: ws, limit: 1));
          await r.factGraphService
              .queryFacts(FactQuery(workspaceId: ws, limit: 1));
          await r.entityStorage
              .queryEntities(EntityQuery(workspaceId: ws, limit: 1));
          if (a['deep'] == true && r.integrityService != null) {
            final rep = await r.integrityService!.verify(ws);
            if (!rep.isValid)
              return '!integrity violations: ${rep.countsByRule}';
          }
          return null;
        });
      }
      if (want.contains('llm')) {
        await probe(
            'llm',
            () async => claimLlm == null && r.llmReduction == null
                ? 'not configured'
                : null);
      }
      if (want.contains('mcp')) {
        await probe(
            'mcp',
            () async => r.skillRunService == null
                ? 'no skill runner configured'
                : null);
      }
      if (want.contains('queues')) {
        await probe('queues', () async {
          final problems = <String>[];
          if (r.summaryRefreshService != null) {
            final st = await r.summaryRefreshService!.stats(ws);
            if (st.failed > 0)
              problems.add('${st.failed} summaries failed to refresh');
          }
          if (r.stateTimeoutSweeper != null) {
            final due = await r.stateTimeoutSweeper!
                .sweep(ws, now: _clock(), dryRun: true);
            if (due.applied.isNotEmpty)
              problems.add('${due.applied.length} state timeouts are due');
          }
          return problems.isEmpty ? null : '!${problems.join('; ')}';
        });
      }
      if (want.contains('cache')) {
        await probe('cache', () async {
          final idem = r.idempotencyService;
          if (idem == null) return 'not configured';
          return null;
        });
      }
      final statuses = comps.values.map((c) => c['status']);
      final status = statuses.contains('unhealthy')
          ? 'unhealthy'
          : statuses.contains('degraded')
              ? 'degraded'
              : 'healthy';
      return _ok({'status': status, 'components': comps, 'alerts': alerts});
    });

    // ---- tools defined by the topic specifications ---------------------------------------
    _add(
        'factgraph.fragment.add',
        'Manually add a fragment to evidence',
        _schema({
          'evidenceId': _str,
          'fields': _obj,
          'confidence': {
            'type': 'number',
            'minimum': 0,
            'maximum': 1,
            'default': 1.0
          },
          'metadata': _obj,
        }, [
          'evidenceId',
          'fields'
        ]), (a) async {
      final f = await r.evidenceService.addFragment(
        _need(a, 'evidenceId'),
        (a['fields'] as Map).cast<String, dynamic>(),
        confidence: (a['confidence'] as num?)?.toDouble() ?? 1.0,
        metadata: (a['metadata'] as Map?)?.cast<String, dynamic>() ?? const {},
      );
      return _ok({
        'fragmentId': f.fragmentId,
        'status': f.status.name,
        'createdAt': f.createdAt
      });
    }, mutates: true);
    final rules = r.extractionRuleStorage;
    if (rules != null) {
      _add(
          'factgraph.learning.rules',
          'Get extraction rules for a source type',
          _schema({
            ...w,
            'sourceType': {
              'type': 'string',
              'enum': ['text', 'image', 'file', 'message']
            },
            'targetField': _str,
            'minAccuracy': {
              'type': 'number',
              'minimum': 0,
              'maximum': 1,
              'default': 0.8
            },
            'activeOnly': {'type': 'boolean', 'default': true},
          }), (a) async {
        final list = await rules.queryExtractionRules(ExtractionRuleQuery(
          workspaceId: _ws(a),
          sourceType: a['sourceType'] as String?,
          targetField: a['targetField'] as String?,
          status: (a['activeOnly'] as bool? ?? true) ? RuleStatus.active : null,
          minAccuracy: (a['minAccuracy'] as num?)?.toDouble() ?? 0.8,
        ));
        return _ok({'rules': list, 'total': list.length});
      });
    }
    final gov = r.evidenceGovernance;
    if (gov != null) {
      _add(
          'factgraph.evidence.correct',
          'Apply a metadata correction to evidence',
          _schema({
            'evidenceId': _str,
            'field': {
              'type': 'string',
              'enum': ['tags', 'annotations', 'context', 'quality']
            },
            'newValue': {},
            'reason': _str,
            'supportingEvidenceId': _str,
            'correctedBy': _str,
          }, [
            'evidenceId',
            'field',
            'newValue',
            'reason'
          ]), (a) async {
        final e = await gov.correctMetadata(
          _need(a, 'evidenceId'),
          _need(a, 'field'),
          a['newValue'],
          reason: _need(a, 'reason'),
          correctedBy: (a['correctedBy'] as String?) ?? 'system',
          supportingEvidenceId: a['supportingEvidenceId'] as String?,
        );
        return _ok({'evidence': e});
      }, mutates: true);
      _add(
          'factgraph.evidence.supersede',
          'Create new evidence that supersedes existing evidence',
          _schema({
            ...w,
            'originalEvidenceId': _str,
            'newEvidence': {
              'type': 'object',
              'properties': {
                'content': _str,
                'sourceId': _str,
                'sourceType': _str
              },
            },
            'reason': _str,
            'supersessionType': {
              'type': 'string',
              'enum': ['correction', 'update', 'replacement']
            },
            'performedBy': _str,
          }, [
            'originalEvidenceId',
            'newEvidence',
            'reason',
            'supersessionType'
          ]), (a) async {
        final n = (a['newEvidence'] as Map).cast<String, dynamic>();
        final res = await gov.supersede(
          _need(a, 'originalEvidenceId'),
          IngestionInput(
            workspaceId: _ws(a),
            sourceId: (n['sourceId'] as String?) ?? 'supersession',
            sourceType: EvidenceSourceType.fromString(
                (n['sourceType'] as String?) ?? 'text'),
            content: '${n['content']}',
          ),
          reason: _need(a, 'reason'),
          type: SupersessionType.values.byName(_need(a, 'supersessionType')),
          performedBy: (a['performedBy'] as String?) ?? 'system',
        );
        return _ok({
          'originalId': res.originalId,
          'newId': res.newId,
          'affectedFactIds': res.affectedFactIds,
          'staleSummaryIds': res.staleSummaryIds,
        });
      }, mutates: true);
      _add(
          'factgraph.evidence.verify',
          'Verify the integrity of an evidence record',
          _schema({'evidenceId': _str}, ['evidenceId']), (a) async {
        final id = _need(a, 'evidenceId');
        final e = await r.evidenceService.getEvidence(id);
        if (e == null) throw ArgumentError('Evidence not found');
        final issues = <String>[];
        final hashOk =
            sha256.convert(utf8.encode(e.content)).toString() == e.contentHash;
        if (!hashOk) issues.add('content hash does not match the content');
        final chain = await gov.audit.verify(id);
        if (!chain.valid) issues.add('audit chain: ${chain.reason}');
        return _ok({
          'valid': issues.isEmpty,
          'contentHashValid': hashOk,
          'auditChainValid': chain.valid,
          'issues': issues,
        });
      });
      _add(
          'factgraph.evidence.audit',
          'Get the audit trail of evidence',
          _schema({'evidenceId': _str, 'fromDate': _str, 'toDate': _str},
              ['evidenceId']), (a) async {
        final id = _need(a, 'evidenceId');
        final from = a['fromDate'] == null ? null : _date(a, 'fromDate');
        final to = a['toDate'] == null ? null : _date(a, 'toDate');
        final all = await gov.audit.chain(id);
        final records = [
          for (final x in all)
            if ((from == null || !x.timestamp.isBefore(from)) &&
                (to == null || !x.timestamp.isAfter(to)))
              x,
        ];
        final chain = await gov.audit.verify(id);
        return _ok({
          'records': [
            for (final x in records)
              {
                'id': x.id,
                'action': x.action.name,
                'timestamp': x.timestamp,
                'performedBy': x.performedBy,
                'previousState': x.previousState,
                'newState': x.newState,
                'reason': x.reason,
                'auditHash': x.auditHash,
              },
          ],
          'chainValid': chain.valid,
        });
      });
      _add(
          'factgraph.evidence.delete',
          'Retire evidence: it moves to a terminal state and is never erased',
          _schema({
            'evidenceId': _str,
            'reason': {
              'type': 'string',
              'enum': [
                'invalid',
                'duplicate',
                'expired',
                'compliance',
                'retraction'
              ]
            },
            'note': _str,
            'performedBy': _str,
          }, [
            'evidenceId',
            'reason'
          ]), (a) async {
        final e = await gov.requestDeletion(
          _need(a, 'evidenceId'),
          DeletionReason.values.byName(_need(a, 'reason')),
          note: a['note'] as String?,
          performedBy: (a['performedBy'] as String?) ?? 'system',
        );
        return _ok({'evidence': e});
      }, mutates: true);
    }
    final vq = r.claimValidationQueue;
    if (vq != null) {
      _add(
          'factgraph.claim.validate',
          'Trigger validation for a claim: put it in the priority queue',
          _schema({
            'claimId': _str,
            'methods': {
              'type': 'array',
              'items': {
                'type': 'string',
                'enum': [
                  'auto',
                  'rule',
                  'corroboration',
                  'llm',
                  'expert',
                  'external'
                ]
              },
              'default': ['auto']
            },
            'priority': {
              'type': 'string',
              'enum': ['critical', 'high', 'normal', 'low'],
              'default': 'normal'
            },
          }, [
            'claimId'
          ]), (a) async {
        final id = _need(a, 'claimId');
        final q = await vq.enqueue(id);
        final floor = switch (a['priority']) {
          'critical' => 0.9,
          'high' => 0.7,
          'low' => 0.2,
          _ => null,
        };
        if (floor != null) {
          await vq.updatePriority(
              id, floor, 'requested priority ${a['priority']}');
        }
        final methods =
            (a['methods'] as List?)?.cast<String>() ?? const ['auto'];
        final claim = await r.contextService.getClaim(id);
        if (claim != null) {
          await r.contextStorage.saveClaim(claim.copyWith(metadata: {
            ...claim.metadata,
            'requestedMethods': methods,
          }));
        }
        return _ok({'status': await vq.statusOf(id), 'queuedAt': q.queuedAt});
      }, mutates: true);
      _add('factgraph.claim.status', 'Get the validation status of a claim',
          _schema({'claimId': _str}, ['claimId']), (a) async {
        return _ok(await vq.statusOf(_need(a, 'claimId')));
      });
      _add(
          'factgraph.validation.resolve',
          'Resolve a contradiction between claims',
          _schema({
            'contradictionId': _str,
            'resolution': {
              'type': 'string',
              'enum': [
                'preferFirst',
                'preferSecond',
                'bothValid',
                'bothInvalid',
                'merge'
              ]
            },
            'reason': _str,
          }, [
            'contradictionId',
            'resolution',
            'reason'
          ]), (a) async {
        final res = await vq.resolveDispute(
            _need(a, 'contradictionId'), _need(a, 'resolution'),
            reason: _need(a, 'reason'));
        return _ok({
          'winnerId': res.winnerId,
          'loserId': res.loserId,
          'loserConfidencePenalty': res.loserConfidencePenalty,
        });
      }, mutates: true);
      _add('factgraph.validation.stats', 'Get validation queue statistics',
          _schema({...w}), (a) async {
        return _ok(await vq.report(_ws(a)));
      });
    }
    _add(
        'factgraph.claim.link',
        'Manually link a claim to an existing pattern',
        _schema({
          'claimId': _str,
          'patternId': _str,
          'linkType': {
            'type': 'string',
            'enum': ['supports', 'contradicts']
          },
        }, [
          'claimId',
          'patternId',
          'linkType'
        ]), (a) async {
      final claim = await r.contextService.getClaim(_need(a, 'claimId'));
      if (claim == null) throw ArgumentError('Claim not found');
      final supports = _need(a, 'linkType') == 'supports';
      final base = extractClaimSignal(
        claim,
        ValidationContext(
          validationId: 'manual-link',
          queryType: 'manual',
          validatedAt: _clock(),
          policyVersion: '1.0.0',
        ),
        now: _clock(),
      );
      final signal = ClaimSignal(
        signalId: base.signalId,
        claimId: base.claimId,
        type: supports ? ClaimSignalType.positive : ClaimSignalType.conflict,
        timestamp: base.timestamp,
        context: base.context,
        features: base.features,
        signalStrength: base.signalStrength,
        createdAt: base.createdAt,
      );
      final p = await r.skillOpsService.applyClaimSignal(
          _need(a, 'patternId'), signal,
          factId: supports ? claim.claimId : null);
      return _ok({'pattern': p});
    }, mutates: true);
    _add(
        'factgraph.pattern.score',
        'Calculate the confidence score of a pattern',
        _schema({'patternId': _str, 'asOf': _str}, ['patternId']), (a) async {
      final (_, res) = await r.skillOpsService.recalculatePattern(
          _need(a, 'patternId'),
          asOf: a['asOf'] == null ? null : _date(a, 'asOf'));
      return _ok({
        'score': res.score,
        'level': res.level.name,
        'components': {
          'observation': res.components.observation,
          'stability': res.components.stability,
          'contradiction': res.components.contradiction,
          'approval': res.components.approval,
          'recency': res.components.recency,
        },
        'weakestComponent': res.components.weakestComponent,
        'factors': {
          'decay': res.factors.decay,
          'diversity': res.factors.diversity
        },
        'suggestedActions': [for (final x in res.suggestedActions) x.name],
        'calculatedAt': res.calculatedAt,
      });
    }, mutates: true);
    final refreshSvc = r.summaryRefreshService;
    if (refreshSvc != null) {
      _add(
          'factgraph.summary.expire',
          'Manually mark a summary as stale',
          _schema({
            'summaryId': _str,
            'reason': _str,
            'priority': {
              'type': 'string',
              'enum': ['URGENT', 'HIGH', 'NORMAL', 'LOW'],
              'default': 'NORMAL'
            },
          }, [
            'summaryId'
          ]), (a) async {
        final n = await refreshSvc.markStale(_need(a, 'summaryId'),
            event: (a['reason'] as String?) ?? 'manual.expire',
            modifier: RefreshModifier.values.byName(
                ((a['priority'] as String?) ?? 'NORMAL').toLowerCase()));
        return _ok({'summary': n});
      }, mutates: true);
      _add('factgraph.summary.status', 'Get the refresh status of a summary',
          _schema({'summaryId': _str}, ['summaryId']), (a) async {
        final id = _need(a, 'summaryId');
        final n = await r.contextService.getSummaryNode(id);
        if (n == null) throw ArgumentError('Summary not found');
        final meta =
            (n.metadata?['refresh'] as Map?)?.cast<String, dynamic>() ??
                const {};
        return _ok({
          'state': n.status.name,
          'queuePosition': await refreshSvc.position(n.workspaceId, id),
          'lastRefreshedAt': meta['lastRefreshedAt'],
          'lastAttemptError': meta['lastError'],
        });
      });
    }
    final promo = r.skillPromotionService;
    if (promo != null) {
      _add('factgraph.skill.export', 'Export a skill as a SkillBundle',
          _schema({'skillId': _str}, ['skillId']), (a) async {
        final b = await promo.exportBundle(_need(a, 'skillId'));
        return _ok({'bundle': b.toJson(), 'intact': b.intact});
      });
    }

    final prof = r.profileService;
    if (prof != null) {
      const scopes = ['person', 'team', 'project', 'global'];
      List<Map<String, dynamic>> maps(Object? v) => [
            for (final x in (v as List?) ?? const [])
              (x as Map).cast<String, dynamic>()
          ];
      _add(
          'factgraph.profile.create',
          'Create a new profile entity',
          _schema({
            ...w,
            'name': _str,
            'scope': {'type': 'string', 'enum': scopes},
            'metrics': {'type': 'array'},
            'decisionPolicies': {'type': 'array'},
            'expressionPolicies': {'type': 'array'},
            'applicableSkillIds': _strList,
            'description': _str,
          }, [
            'name',
            'scope',
            'metrics'
          ]), (a) async {
        final p = await prof.create(
          workspaceId: _ws(a),
          name: _need(a, 'name'),
          scope: ProfileEntityScope.values.byName(_need(a, 'scope')),
          metrics: maps(a['metrics']),
          decisionPolicies: maps(a['decisionPolicies']),
          expressionPolicies: maps(a['expressionPolicies']),
          applicableSkillIds:
              (a['applicableSkillIds'] as List?)?.cast<String>() ?? const [],
          description: (a['description'] as String?) ?? '',
        );
        return _ok({'profile': p});
      }, mutates: true);
      _add(
          'factgraph.profile.promote',
          'Promote a pattern to a profile',
          _schema({'patternId': _str, 'applicableSkillIds': _strList},
              ['patternId']), (a) async {
        final pattern =
            await r.skillOpsService.getPattern(_need(a, 'patternId'));
        if (pattern == null) throw ArgumentError('Pattern not found');
        final p = await prof.promotePattern(pattern,
            applicableSkillIds:
                (a['applicableSkillIds'] as List?)?.cast<String>() ?? const []);
        return _ok({'profile': p});
      }, mutates: true);
      _add(
          'factgraph.profile.get',
          'Get a profile by id',
          _schema({'profileId': _str, 'includeApplicationHistory': _bool},
              ['profileId']), (a) async {
        final id = _need(a, 'profileId');
        final p = await prof.get(id);
        if (p == null) throw ArgumentError('Profile not found');
        return _ok({
          'profile': p,
          if (a['includeApplicationHistory'] == true)
            'applications': [
              for (final x in await prof.applications(id))
                {
                  'recordId': x.recordId,
                  'contextId': x.contextId,
                  'skillId': x.skillId,
                  'appliedAt': x.appliedAt,
                  'decision': x.decision,
                  'aggregatedScore': x.aggregatedScore,
                  'outcome': x.outcome == null
                      ? null
                      : {
                          'type': x.outcome!.type.name,
                          'feedback': x.outcome!.feedback,
                          'effectivenessScore': x.outcome!.effectivenessScore,
                        },
                },
            ],
        });
      });
      _add(
          'factgraph.profile.list',
          'List profiles',
          _schema({
            ...w,
            'scope': {'type': 'string', 'enum': scopes},
            'status': {
              'type': 'string',
              'enum': [for (final s in ProfileEntityStatus.values) s.name]
            },
            'skillId': _str,
            ..._paginationProps,
          }), (a) async {
        final list = await prof.list(
          workspaceId: _ws(a),
          scope: a['scope'] == null
              ? null
              : ProfileEntityScope.values.byName('${a['scope']}'),
          status: a['status'] == null
              ? null
              : ProfileEntityStatus.values.byName('${a['status']}'),
          skillId: a['skillId'] as String?,
        );
        return _page(list, a, key: (p) => p.profileId);
      });
      _add(
          'factgraph.profile.apply',
          'Record a profile application for learning',
          _schema({
            'profileId': _str,
            'contextId': _str,
            'skillId': _str,
            'metrics': _obj,
            'decision': _str,
          }, [
            'profileId',
            'contextId',
            'metrics',
            'decision'
          ]), (a) async {
        final rec = await prof.recordApplication(
          _need(a, 'profileId'),
          contextId: _need(a, 'contextId'),
          metrics: {
            for (final e in (a['metrics'] as Map).entries)
              '${e.key}': (e.value as num).toDouble(),
          },
          decision: _need(a, 'decision'),
          skillId: a['skillId'] as String?,
        );
        return _ok({
          'recordId': rec.recordId,
          'aggregatedScore': rec.aggregatedScore,
          'appliedAt': rec.appliedAt,
        });
      }, mutates: true);
      _add(
          'factgraph.profile.outcome',
          'Record the outcome of a profile application for the learning loop',
          _schema({
            'recordId': _str,
            'outcomeType': {
              'type': 'string',
              'enum': ['accepted', 'overridden', 'effective', 'ineffective']
            },
            'feedback': _str,
            'effectivenessScore': _num,
          }, [
            'recordId',
            'outcomeType'
          ]), (a) async {
        final p = await prof.recordOutcome(
          _need(a, 'recordId'),
          ProfileOutcomeType.values.byName(_need(a, 'outcomeType')),
          feedback: a['feedback'] as String?,
          effectivenessScore: (a['effectivenessScore'] as num?)?.toDouble(),
        );
        return _ok({'profile': p});
      }, mutates: true);
    }

    // ---- workflow execution (spec 04 §2.7.10) ------------------------------------------------------
    _add(
        'factgraph.workflow.execute',
        'Run a tool workflow: steps that call tools, run in parallel, branch, loop or run another workflow',
        _schema({
          ...w,
          'workflow': {
            'type': 'object',
            'description':
                'A workflow definition, or {"workflowId": "..."} for a registered one',
          },
          'inputs': _obj,
          'options': {
            'type': 'object',
            'properties': {
              'dryRun': _bool,
              'async': _bool,
              'traceLevel': {
                'type': 'string',
                'enum': ['none', 'summary', 'detailed']
              },
            },
          },
        }, [
          'workflow'
        ]), (a) async {
      final def = (a['workflow'] as Map).cast<String, dynamic>();
      final wf = def.keys.length == 1 && def['workflowId'] != null
          ? workflows.get('${def['workflowId']}')
          : ToolWorkflow.fromJson(def);
      if (wf == null)
        throw ArgumentError('Workflow not found: ${def['workflowId']}');
      final opts = (a['options'] as Map?)?.cast<String, dynamic>() ?? const {};
      final ex = await _workflowExecutor.execute(
        wf,
        (a['inputs'] as Map?)?.cast<String, dynamic>() ?? const {},
        context: {'workspaceId': _ws(a)},
        dryRun: opts['dryRun'] == true,
        async: opts['async'] == true,
        traceLevel: (opts['traceLevel'] as String?) ?? 'summary',
      );
      return _ok(ex.toJson());
    }, mutates: true);
    _add('factgraph.workflow.status', 'Read the state of a workflow execution',
        _schema({'executionId': _str}, ['executionId']), (a) async {
      final ex = _workflowExecutor.status(_need(a, 'executionId'));
      if (ex == null) throw ArgumentError('Execution not found');
      return _ok(ex.toJson());
    });

    // ---- integrity ---------------------------------------------------------------------------------------
    final integrity = r.integrityService;
    if (integrity != null) {
      _add(
          'factgraph.integrity.verify',
          'Verify stored data against the integrity schema',
          _schema({...w, 'rules': _strList}), (a) async {
        final report = await integrity.verify(_ws(a),
            rules: (a['rules'] as List?)?.cast<String>().toSet());
        return _ok({
          'valid': report.isValid,
          'checked': report.checked,
          'countsByRule': report.countsByRule,
          'violations': [
            for (final v in report.violations)
              {
                'rule': v.rule,
                'entityType': v.entityType,
                'entityId': v.entityId,
                'message': v.message,
              },
          ],
        });
      });
    }
  }

  /// A JSON description of every tool, for registering with an MCP server.
  List<Map<String, dynamic>> describe() => [
        for (final t in tools)
          {
            'name': t.name,
            'description': t.description,
            'inputSchema': t.inputSchema,
          },
      ];

  /// The tool list as JSON text.
  String describeJson() => jsonEncode(describe());
}
