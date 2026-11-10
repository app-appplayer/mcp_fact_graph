/// Tool composition (spec 04 §2.7): a workflow is steps that call tools, run
/// in parallel, branch, loop or run another workflow, with retry, fallback,
/// compensation and a trace. [ToolWorkflowExecutor] runs one over any
/// `call(toolName, arguments)`, normally `FactGraphToolkit.call`.
library;

import 'dart:async';
import 'dart:convert';

import 'package:mcp_bundle/mcp_bundle.dart'
    show EvaluationContext, ExpressionEvaluator, Lexer, Parser;

typedef ToolCall = Future<Map<String, dynamic>> Function(
    String toolName, Map<String, dynamic> arguments);

/// A failure of a step, with an error code to match `retryOn`.
class WorkflowStepError implements Exception {
  WorkflowStepError(this.message, {this.code});
  final String message;
  final String? code;
  @override
  String toString() => message;
}

class WorkflowValidationError extends StateError {
  WorkflowValidationError(super.message);
}

/// "5m", "30s", "250ms", "2h", "1d" or a number of milliseconds.
Duration? parseDuration(Object? v) {
  if (v == null) return null;
  if (v is num) return Duration(milliseconds: v.toInt());
  final m = RegExp(r'^(\d+(?:\.\d+)?)\s*(ms|s|m|h|d)$').firstMatch('$v'.trim());
  if (m == null) throw WorkflowValidationError('Not a duration: $v');
  final n = double.parse(m.group(1)!);
  return switch (m.group(2)) {
    'ms' => Duration(microseconds: (n * 1000).round()),
    's' => Duration(milliseconds: (n * 1000).round()),
    'm' => Duration(seconds: (n * 60).round()),
    'h' => Duration(minutes: (n * 60).round()),
    _ => Duration(hours: (n * 24).round()),
  };
}

class WorkflowInputDef {
  const WorkflowInputDef(
      this.name, this.type, this.required, this.defaultValue);
  final String name, type;
  final bool required;
  final Object? defaultValue;

  factory WorkflowInputDef.fromJson(Map<String, dynamic> j) => WorkflowInputDef(
      j['name'] as String,
      (j['type'] as String?) ?? 'string',
      (j['required'] as bool?) ?? false,
      j['default']);
}

class ToolWorkflow {
  const ToolWorkflow({
    required this.id,
    required this.name,
    required this.version,
    required this.inputs,
    required this.steps,
    required this.outputs,
    this.errorHandling = const {},
    this.transaction = const {},
    this.description,
  });

  final String id, name, version;
  final String? description;
  final List<WorkflowInputDef> inputs;
  final List<Map<String, dynamic>> steps;
  final List<Map<String, dynamic>> outputs;
  final Map<String, dynamic> errorHandling, transaction;

  factory ToolWorkflow.fromJson(Map<String, dynamic> j) {
    List<Map<String, dynamic>> maps(Object? v) => [
          for (final x in (v as List?) ?? const [])
            (x as Map).cast<String, dynamic>()
        ];
    return ToolWorkflow(
      id: j['id'] as String,
      name: (j['name'] as String?) ?? j['id'] as String,
      version: (j['version'] as String?) ?? '1.0.0',
      description: j['description'] as String?,
      inputs: [for (final i in maps(j['inputs'])) WorkflowInputDef.fromJson(i)],
      steps: maps(j['steps']),
      outputs: maps(j['outputs']),
      errorHandling:
          (j['errorHandling'] as Map?)?.cast<String, dynamic>() ?? const {},
      transaction:
          (j['transaction'] as Map?)?.cast<String, dynamic>() ?? const {},
    );
  }
}

class StepTrace {
  StepTrace(this.stepId, this.startedAt);
  final String stepId;
  final DateTime startedAt;
  DateTime? completedAt;
  String status = 'running'; // completed | failed | skipped | compensated
  Object? input, output;
  String? error;

  Map<String, dynamic> toJson({bool detailed = true}) => {
        'stepId': stepId,
        'status': status,
        'startedAt': startedAt.toUtc().toIso8601String(),
        'completedAt': completedAt?.toUtc().toIso8601String(),
        if (detailed) 'input': input,
        if (detailed) 'output': output,
        if (error != null) 'error': error,
      };
}

class ToolWorkflowExecution {
  ToolWorkflowExecution(this.executionId, this.status);
  final String executionId;
  String status; // completed | failed | pending | running
  Map<String, dynamic>? outputs;
  Map<String, dynamic>? error;
  List<StepTrace> trace = [];
  Duration? duration;
  String traceLevel = 'summary';

  Map<String, dynamic> toJson() => {
        'executionId': executionId,
        'status': status,
        if (outputs != null) 'outputs': outputs,
        if (error != null) 'error': error,
        if (traceLevel != 'none')
          'trace': {
            'steps': [
              for (final t in trace)
                t.toJson(detailed: traceLevel == 'detailed')
            ],
          },
        if (duration != null) 'duration': duration!.inMilliseconds,
      };
}

/// Workflows by id, for `subworkflow` steps and `{workflowId}` references.
class WorkflowRegistry {
  final Map<String, ToolWorkflow> _byId = {};
  void register(ToolWorkflow w) => _byId[w.id] = w;
  ToolWorkflow? get(String id) => _byId[id];
  List<ToolWorkflow> get all => _byId.values.toList();
}

class _Scope {
  _Scope(this.inputs, this.context,
      [Map<String, Object?>? loop, Map<String, Object?>? steps])
      : loop = loop ?? {},
        steps = steps ?? {};
  final Map<String, Object?> inputs, context;
  final Map<String, Object?> loop;
  final Map<String, Object?> steps; // stepId -> {output: ...}

  _Scope withLoop(Map<String, Object?> extra) =>
      _Scope(inputs, context, {...loop, ...extra}, steps);
}

class ToolWorkflowExecutor {
  ToolWorkflowExecutor({
    required this.call,
    this.registry,
    this.knownTools,
    DateTime Function()? clock,
    Future<void> Function(Duration)? sleep,
    String Function()? newId,
  })  : _clock = clock ?? DateTime.now,
        _sleep = sleep ?? Future<void>.delayed,
        _newId = newId ??
            (() => 'wf_${DateTime.now().microsecondsSinceEpoch}_${_n++}');

  final ToolCall call;
  final WorkflowRegistry? registry;

  /// The tool names that exist; a dry run checks the workflow against them.
  final Set<String>? knownTools;
  final DateTime Function() _clock;
  final Future<void> Function(Duration) _sleep;
  final String Function() _newId;
  static int _n = 0;
  final Map<String, ToolWorkflowExecution> _executions = {};

  ToolWorkflowExecution? status(String executionId) => _executions[executionId];

  // ---- validation -----------------------------------------------------------------

  /// The problems with a workflow: a duplicate step id, a `dependsOn` that
  /// names no step, a dependency cycle, a missing tool, an unknown step type.
  List<String> validate(ToolWorkflow w) {
    final issues = <String>[];
    final ids = <String>{};
    void walk(Map<String, dynamic> s, {bool top = false}) {
      final id = s['id'] as String? ?? '';
      if (id.isEmpty) issues.add('a step has no id');
      if (!ids.add(id)) issues.add('duplicate step id $id');
      final type = s['type'] as String?;
      switch (type) {
        case 'tool':
          final name = (s['tool'] as Map?)?['toolName'] as String?;
          if (name == null) {
            issues.add('step $id has no toolName');
          } else if (knownTools != null && !knownTools!.contains(name)) {
            issues.add('step $id calls unknown tool $name');
          }
        case 'parallel':
          for (final b
              in ((s['parallel'] as Map?)?['branches'] as List?) ?? const []) {
            walk((b as Map).cast<String, dynamic>());
          }
        case 'conditional':
          final c = (s['conditional'] as Map?)?.cast<String, dynamic>();
          if (c?['then'] != null)
            walk((c!['then'] as Map).cast<String, dynamic>());
          if (c?['else'] != null)
            walk((c!['else'] as Map).cast<String, dynamic>());
        case 'loop':
          final b = (s['loop'] as Map?)?['body'];
          if (b != null) walk((b as Map).cast<String, dynamic>());
        case 'subworkflow':
          final wid = (s['subworkflow'] as Map?)?['workflowId'] as String?;
          if (wid == null || registry?.get(wid) == null)
            issues.add('step $id runs unknown workflow $wid');
        default:
          issues.add('step $id has unknown type $type');
      }
    }

    for (final s in w.steps) {
      walk(s, top: true);
    }
    final top = {for (final s in w.steps) s['id'] as String: s};
    for (final s in w.steps) {
      for (final d in ((s['dependsOn'] as List?) ?? const []).cast<String>()) {
        if (!top.containsKey(d))
          issues.add('step ${s['id']} depends on unknown step $d');
      }
    }
    if (issues.isEmpty && _order(w.steps).length != w.steps.length)
      issues.add('the steps depend on each other in a cycle');
    return issues;
  }

  List<Map<String, dynamic>> _order(List<Map<String, dynamic>> steps) {
    final done = <String>{};
    final out = <Map<String, dynamic>>[];
    var progress = true;
    while (out.length < steps.length && progress) {
      progress = false;
      for (final s in steps) {
        final id = s['id'] as String;
        if (done.contains(id)) continue;
        final deps = ((s['dependsOn'] as List?) ?? const []).cast<String>();
        if (deps.every(done.contains)) {
          out.add(s);
          done.add(id);
          progress = true;
        }
      }
    }
    return out;
  }

  // ---- running ------------------------------------------------------------------------

  /// Run [workflow] on [inputs]. With `dryRun` it validates and returns the
  /// planned steps without calling any tool; with `async` it returns at once
  /// as `pending` and the result is read with [status].
  Future<ToolWorkflowExecution> execute(
    ToolWorkflow workflow,
    Map<String, dynamic> inputs, {
    Map<String, dynamic> context = const {},
    bool dryRun = false,
    bool async = false,
    String traceLevel = 'summary',
  }) async {
    final ex = ToolWorkflowExecution(_newId(), 'running')
      ..traceLevel = traceLevel;
    _executions[ex.executionId] = ex;
    final issues = validate(workflow);
    if (issues.isNotEmpty) {
      ex
        ..status = 'failed'
        ..error = {'code': 'INVALID_WORKFLOW', 'message': issues.join('; ')};
      return ex;
    }
    final resolved = <String, Object?>{};
    for (final d in workflow.inputs) {
      if (inputs.containsKey(d.name)) {
        resolved[d.name] = inputs[d.name];
      } else if (d.defaultValue != null) {
        resolved[d.name] = d.defaultValue;
      } else if (d.required) {
        ex
          ..status = 'failed'
          ..error = {
            'code': 'MISSING_INPUT',
            'message': 'Input ${d.name} is required'
          };
        return ex;
      }
    }
    if (dryRun) {
      for (final s in _order(workflow.steps)) {
        ex.trace.add(StepTrace(s['id'] as String, _clock())
          ..status = 'skipped'
          ..completedAt = _clock());
      }
      ex.status = 'completed';
      return ex;
    }
    if (async) {
      // The caller gets the execution as it is now; the run goes on and is
      // read with [status].
      final snapshot = ToolWorkflowExecution(ex.executionId, 'pending')
        ..traceLevel = traceLevel;
      unawaited(_run(workflow, resolved, context, ex));
      return snapshot;
    }
    await _run(workflow, resolved, context, ex);
    return ex;
  }

  Future<void> _run(ToolWorkflow w, Map<String, Object?> inputs,
      Map<String, dynamic> context, ToolWorkflowExecution ex) async {
    final started = _clock();
    ex.status = 'running';
    final scope = _Scope(inputs, {...context});
    final completed = <Map<String, dynamic>>[];
    final timeout = parseDuration(w.transaction['timeout']);
    Future<void> body() async {
      for (final s in _order(w.steps)) {
        await _step(s, scope, ex, w, completed);
        completed.add(s);
      }
    }

    try {
      await (timeout == null
          ? body()
          : body().timeout(timeout,
              onTimeout: () => throw WorkflowStepError('Workflow timed out',
                  code: 'TIMEOUT')));
      ex.outputs = {
        for (final o in w.outputs)
          o['name'] as String: _resolve(o['source'], scope),
      };
      ex.status = 'completed';
    } catch (e) {
      ex.status = 'failed';
      ex.error = {
        'code':
            e is WorkflowStepError ? (e.code ?? 'STEP_FAILED') : 'STEP_FAILED',
        'message': '$e'
      };
      final mode =
          '${w.errorHandling['compensationMode'] ?? (w.transaction['autoRollback'] == true ? 'automatic' : 'none')}';
      final txMode = '${w.transaction['mode'] ?? 'none'}';
      if (mode == 'automatic' && txMode != 'none') {
        await _compensate(completed.reversed.toList(), scope, ex);
      }
    }
    ex.duration = _clock().difference(started);
  }

  Future<void> _compensate(List<Map<String, dynamic>> steps, _Scope scope,
      ToolWorkflowExecution ex) async {
    for (final s in steps) {
      final c = (s['compensation'] as Map?)?.cast<String, dynamic>();
      if (c == null) continue;
      final trace = StepTrace('${s['id']}:compensation', _clock());
      ex.trace.add(trace);
      try {
        final args = _inputs(c['inputs'], scope);
        trace.input = args;
        await _tool(c['toolName'] as String, args, parseDuration(c['timeout']));
        trace.status = 'compensated';
      } catch (e) {
        trace
          ..status = 'failed'
          ..error = '$e';
      }
      trace.completedAt = _clock();
    }
  }

  Future<Object?> _step(
    Map<String, dynamic> s,
    _Scope scope,
    ToolWorkflowExecution ex,
    ToolWorkflow w,
    List<Map<String, dynamic>> completed,
  ) async {
    final id = s['id'] as String;
    final trace = StepTrace(id, _clock());
    ex.trace.add(trace);
    final handler = (s['onError'] as Map?)?.cast<String, dynamic>() ??
        (w.errorHandling['defaultHandler'] as Map?)?.cast<String, dynamic>();
    final globalRetry =
        (w.errorHandling['globalRetry'] as Map?)?.cast<String, dynamic>();

    Future<Object?> once() => _runOnce(s, scope, ex, w, completed, trace);

    Object? out;
    try {
      final retry = (handler?['action'] == 'retry'
              ? (handler!['retry'] as Map?)?.cast<String, dynamic>()
              : null) ??
          ((s['tool'] as Map?)?['retry'] as Map?)?.cast<String, dynamic>() ??
          globalRetry;
      out = await _withRetry(retry, once);
      trace
        ..status = 'completed'
        ..output = out
        ..completedAt = _clock();
    } catch (e) {
      trace
        ..status = 'failed'
        ..error = '$e'
        ..completedAt = _clock();
      switch (handler?['action']) {
        case 'skip':
          trace.status = 'skipped';
          out = null;
        case 'fallback':
          final fb = (handler!['fallback'] as Map?)?.cast<String, dynamic>();
          if (fb == null) rethrow;
          out = await _step(fb, scope, ex, w, completed);
          trace.status = 'completed';
        case 'compensate':
          await _compensate(completed.reversed.toList(), scope, ex);
          rethrow;
        default:
          if (handler?['continueOnError'] == true) {
            out = null;
          } else {
            rethrow;
          }
      }
    }
    scope.steps[id] = {'output': out};
    return out;
  }

  Future<Object?> _withRetry(
      Map<String, dynamic>? retry, Future<Object?> Function() body) async {
    final max = (retry?['maxAttempts'] as num?)?.toInt() ?? 1;
    final retryOn = (retry?['retryOn'] as List?)?.cast<String>();
    var delay = parseDuration(retry?['initialDelay']) ?? Duration.zero;
    final maxDelay = parseDuration(retry?['maxDelay']);
    final mult = (retry?['backoffMultiplier'] as num?)?.toDouble() ?? 2.0;
    for (var attempt = 1;; attempt++) {
      try {
        return await body();
      } catch (e) {
        final code = e is WorkflowStepError ? e.code : null;
        final retryable =
            retryOn == null || (code != null && retryOn.contains(code));
        if (attempt >= max || !retryable) rethrow;
        await _sleep(delay);
        final next =
            Duration(microseconds: (delay.inMicroseconds * mult).round());
        delay = maxDelay != null && next > maxDelay ? maxDelay : next;
      }
    }
  }

  Future<Object?> _runOnce(
    Map<String, dynamic> s,
    _Scope scope,
    ToolWorkflowExecution ex,
    ToolWorkflow w,
    List<Map<String, dynamic>> completed,
    StepTrace trace,
  ) async {
    switch (s['type']) {
      case 'tool':
        final t = (s['tool'] as Map).cast<String, dynamic>();
        final args = _inputs(t['inputs'], scope);
        trace.input = args;
        final res = await _tool(
            t['toolName'] as String, args, parseDuration(t['timeout']));
        return _mapOutput(
            res, (t['outputMapping'] as Map?)?.cast<String, dynamic>());
      case 'parallel':
        return _parallel((s['parallel'] as Map).cast<String, dynamic>(), scope,
            ex, w, completed);
      case 'conditional':
        final c = (s['conditional'] as Map).cast<String, dynamic>();
        final holds = _condition('${c['condition']}', scope);
        trace.input = {'condition': holds};
        final branch = holds ? c['then'] : c['else'];
        if (branch == null) return null;
        return _step(
            (branch as Map).cast<String, dynamic>(), scope, ex, w, completed);
      case 'loop':
        return _loop((s['loop'] as Map).cast<String, dynamic>(), scope, ex, w,
            completed);
      default: // 'subworkflow': validation admits no other type
        final sw = (s['subworkflow'] as Map).cast<String, dynamic>();
        final child = registry!.get(sw['workflowId'] as String)!;
        final args = {
          for (final e in ((sw['inputs'] as Map?) ?? const {}).entries)
            '${e.key}': _inputOne(e.value, scope)
        };
        final sub = await execute(child, args,
            context: scope.context.cast<String, dynamic>(),
            traceLevel: ex.traceLevel);
        ex.trace.addAll(sub.trace);
        if (sub.status != 'completed') {
          throw WorkflowStepError('${sub.error?['message']}',
              code: '${sub.error?['code']}');
        }
        return sub.outputs;
    }
  }

  Future<Map<String, dynamic>> _tool(
      String name, Map<String, dynamic> args, Duration? timeout) async {
    final f = call(name, args);
    final res = await (timeout == null
        ? f
        : f.timeout(timeout,
            onTimeout: () => throw WorkflowStepError('Tool $name timed out',
                code: 'TIMEOUT')));
    if (res['ok'] == false) {
      final err = (res['error'] as Map?)?.cast<String, dynamic>();
      throw WorkflowStepError('${err?['message'] ?? 'tool failed'}',
          code: err?['code'] as String?);
    }
    return res;
  }

  Object? _mapOutput(Map<String, dynamic> res, Map<String, dynamic>? mapping) {
    final body = Map<String, dynamic>.from(res)..remove('ok');
    if (mapping == null) return body;
    final fields = (mapping['fields'] as Map?)?.cast<String, dynamic>();
    final mapped = fields == null
        ? Map<String, dynamic>.from(body)
        : {
            for (final e in fields.entries)
              e.key: _path(body, '${e.value}'.split('.'))
          };
    return mapped;
  }

  Future<Object?> _parallel(
      Map<String, dynamic> p,
      _Scope scope,
      ToolWorkflowExecution ex,
      ToolWorkflow w,
      List<Map<String, dynamic>> completed) async {
    final branches = [
      for (final b in (p['branches'] as List))
        (b as Map).cast<String, dynamic>()
    ];
    final strategy = '${p['waitStrategy'] ?? 'all'}';
    final need = strategy == 'any'
        ? 1
        : strategy == 'n_of_m'
            ? (p['minSuccess'] as num?)?.toInt() ?? 1
            : branches.length;
    final width = (p['maxConcurrency'] as num?)?.toInt() ?? branches.length;
    final results = <Object?>[];
    var ok = 0;
    Object? firstError;
    for (var from = 0; from < branches.length; from += width) {
      final window = branches.skip(from).take(width);
      final outs = await Future.wait([
        for (final b in window)
          _step(b, scope, ex, w, completed).then<({bool ok, Object? v})>(
              (v) => (ok: true, v: v), onError: (Object e) {
            firstError ??= e;
            return (ok: false, v: null);
          }),
      ]);
      for (final o in outs) {
        if (o.ok) {
          ok++;
          results.add(o.v);
        }
      }
      if (ok >= need && strategy != 'all') break;
    }
    if (ok < need)
      throw firstError ??
          WorkflowStepError('Not enough parallel branches succeeded',
              code: 'PARALLEL_FAILED');
    final merge = (p['mergeStrategy'] as Map?)?.cast<String, dynamic>() ??
        const {'type': 'array'};
    switch (merge['type']) {
      case 'object':
        return {
          for (final r in results)
            if (r is Map) ...r.cast<String, dynamic>(),
        };
      case 'first':
        return results.isEmpty ? null : results.first;
      default:
        return results;
    }
  }

  Future<Object?> _loop(
      Map<String, dynamic> l,
      _Scope scope,
      ToolWorkflowExecution ex,
      ToolWorkflow w,
      List<Map<String, dynamic>> completed) async {
    final coll = _inputOne(l['collection'], scope);
    if (coll is! List)
      throw WorkflowStepError('Loop collection is not a list',
          code: 'INVALID_LOOP');
    final max = (l['maxIterations'] as num?)?.toInt() ?? 1000;
    final item = '${l['itemVariable'] ?? 'item'}';
    final index = l['indexVariable'] as String?;
    final cont = l['continueOnError'] == true;
    final body = (l['body'] as Map).cast<String, dynamic>();
    final outs = <Object?>[];
    for (var i = 0; i < coll.length && i < max; i++) {
      final inner =
          scope.withLoop({item: coll[i], if (index != null) index: i});
      try {
        outs.add(await _step(body, inner, ex, w, completed));
      } catch (e) {
        if (!cont) rethrow;
        outs.add(null);
      }
    }
    return outs;
  }

  // ---- references and expressions ---------------------------------------------------------------------

  Map<String, dynamic> _inputs(Object? defs, _Scope scope) => {
        for (final e in ((defs as Map?) ?? const {}).entries)
          '${e.key}': _inputOne(e.value, scope),
      };

  Object? _inputOne(Object? def, _Scope scope) {
    if (def is! Map || !def.containsKey('type')) return _resolve(def, scope);
    return switch (def['type']) {
      'literal' => def['value'],
      'input' || 'step' || 'context' => _resolve(def['ref'], scope),
      'expression' => _expression('${def['expr']}', scope),
      _ => _resolve(def, scope),
    };
  }

  static final _ref = RegExp(r'\$\{([^}]+)\}');

  /// A string that is one `${path}` gives the value itself; otherwise every
  /// `${path}` in it is replaced by the value's text. Maps and lists are
  /// resolved inside.
  Object? _resolve(Object? v, _Scope scope) {
    if (v is String) {
      final whole = _ref.firstMatch(v);
      if (whole != null && whole.group(0) == v)
        return _lookup(whole.group(1)!.trim(), scope);
      return v.replaceAllMapped(_ref, (m) {
        final x = _lookup(m.group(1)!.trim(), scope);
        return x is String ? x : jsonEncode(x);
      });
    }
    if (v is Map)
      return {for (final e in v.entries) '${e.key}': _resolve(e.value, scope)};
    if (v is List) return [for (final x in v) _resolve(x, scope)];
    return v;
  }

  Object? _lookup(String path, _Scope scope) {
    final parts = path.split('.');
    final root = switch (parts.first) {
      'inputs' => scope.inputs,
      'context' => scope.context,
      'loop' => scope.loop,
      'steps' => scope.steps,
      _ => null,
    };
    if (root == null) return null;
    return _path(root, parts.skip(1).toList());
  }

  Object? _path(Object? from, List<String> parts) {
    var cur = from;
    for (final p in parts) {
      if (cur is Map) {
        cur = cur[p];
      } else if (cur is List && int.tryParse(p) != null) {
        final i = int.parse(p);
        cur = i < cur.length ? cur[i] : null;
      } else {
        return null;
      }
    }
    return cur;
  }

  /// An expression: every `${path}` becomes a literal and the result is
  /// evaluated; if it cannot be evaluated the substituted text stands.
  Object? _expression(String expr, _Scope scope) {
    final whole = _ref.firstMatch(expr);
    if (whole != null && whole.group(0) == expr.trim())
      return _lookup(whole.group(1)!.trim(), scope);
    final substituted = expr.replaceAllMapped(
        _ref, (m) => jsonEncode(_lookup(m.group(1)!.trim(), scope)));
    try {
      final r = ExpressionEvaluator(EvaluationContext(variables: {}))
          .evaluate(Parser(Lexer(substituted).tokenize()).parse());
      if (r.success) return r.value;
    } catch (_) {}
    try {
      return jsonDecode(substituted);
    } catch (_) {
      return _resolve(expr, scope);
    }
  }

  bool _condition(String expr, _Scope scope) {
    final v = _expression(expr, scope);
    return v == true;
  }
}

/// The two workflow patterns of the specification (§2.7.9), by id.
Map<String, Object?> builtInWorkflowDefinitions() => {
      'evidence_to_fact': {
        'id': 'evidence_to_fact',
        'name': 'Evidence to Fact Pipeline',
        'version': '1.0.0',
        'inputs': [
          {'name': 'evidenceContent', 'type': 'string', 'required': true},
          {'name': 'evidenceType', 'type': 'string', 'required': true},
          {'name': 'workspaceId', 'type': 'string', 'required': true},
          {
            'name': 'sourceId',
            'type': 'string',
            'required': false,
            'default': 'workflow'
          },
        ],
        'steps': [
          {
            'id': 'add_evidence',
            'type': 'tool',
            'tool': {
              'toolName': 'factgraph.evidence.add',
              'inputs': {
                'content': {
                  'type': 'input',
                  'ref': r'${inputs.evidenceContent}'
                },
                'sourceType': {
                  'type': 'input',
                  'ref': r'${inputs.evidenceType}'
                },
                'sourceId': {'type': 'input', 'ref': r'${inputs.sourceId}'},
                'workspaceId': {
                  'type': 'input',
                  'ref': r'${inputs.workspaceId}'
                },
              },
              'outputMapping': {
                'fields': {'id': 'evidence.evidenceId'},
              },
            },
            'compensation': {
              'toolName': 'factgraph.evidence.delete',
              'inputs': {
                'evidenceId': {
                  'type': 'step',
                  'ref': r'${steps.add_evidence.output.id}'
                },
                'reason': {'type': 'literal', 'value': 'invalid'},
              },
            },
          },
          {
            'id': 'extract_fragments',
            'type': 'tool',
            'dependsOn': ['add_evidence'],
            'tool': {
              'toolName': 'factgraph.fragment.extract',
              'inputs': {
                'evidenceId': {
                  'type': 'step',
                  'ref': r'${steps.add_evidence.output.id}'
                },
              },
            },
          },
        ],
        'outputs': [
          {'name': 'evidenceId', 'source': r'${steps.add_evidence.output.id}'},
          {
            'name': 'fragments',
            'source': r'${steps.extract_fragments.output.fragments}'
          },
        ],
        'transaction': {
          'mode': 'compensating',
          'autoRollback': true,
          'timeout': '5m'
        },
      },
      'batch_entity_merge': {
        'id': 'batch_entity_merge',
        'name': 'Batch Entity Merge',
        'version': '1.0.0',
        'inputs': [
          {'name': 'entityPairs', 'type': 'array', 'required': true},
        ],
        'steps': [
          {
            'id': 'merge_entities',
            'type': 'loop',
            'loop': {
              'collection': {'type': 'input', 'ref': r'${inputs.entityPairs}'},
              'itemVariable': 'pair',
              'body': {
                'id': 'merge_pair',
                'type': 'tool',
                'tool': {
                  'toolName': 'factgraph.entity.merge',
                  'inputs': {
                    'sourceId': {
                      'type': 'expression',
                      'expr': r'${loop.pair.sourceId}'
                    },
                    'targetId': {
                      'type': 'expression',
                      'expr': r'${loop.pair.targetId}'
                    },
                  },
                },
                'onError': {'action': 'skip', 'continueOnError': true},
              },
              'maxIterations': 1000,
            },
          },
        ],
        'outputs': [
          {'name': 'mergeResults', 'source': r'${steps.merge_entities.output}'},
        ],
      },
    };
