/// Evidence governance (evidence immutability policy §4, §6, §7): the audit
/// chain, correction, supersession, deletion that only archives, legal hold and
/// the rights a person has over data about them.
///
/// Evidence is never edited. A wrong value is corrected by an appended
/// correction, wrong content by new evidence that supersedes it, and removal is
/// a move to a terminal state; each of these adds a hash-linked audit record,
/// and what is derived from the evidence is told it changed.
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../domain/entities/evidence.dart';
import '../graph/fact_edge.dart';
import '../ports/evidence_audit_port.dart';
import '../ports/storage_port.dart';
import '../state/transitions.dart';
import 'edge_trigger_service.dart';
import 'evidence_service.dart';
import 'id_generator.dart';
import 'ingestion_source.dart' show IngestionInput;
import 'summary_refresh_service.dart';
import 'text_terms.dart';

/// A correction was asked for a field that never changes.
class UncorrectableFieldError extends ArgumentError {
  UncorrectableFieldError(String field)
      : super('$field is fixed at capture and cannot be corrected');
}

/// The evidence is under legal hold, which blocks the change.
class LegalHoldError extends StateError {
  LegalHoldError(String evidenceId)
      : super('Evidence $evidenceId is under legal hold');
}

/// The fields tier 0 fixes (their names as the policy uses them).
const Set<String> tier0Fields = {
  'id',
  'evidenceId',
  'content',
  'contentHash',
  'capturedAt',
  'timestamp',
  'sourceUri',
  'source',
  'type',
  'sourceType',
  'capturedBy',
  'author',
  'schemaVersion',
  'createdAt',
};

enum DeletionReason { invalid, duplicate, expired, compliance, retraction }

enum SupersessionType { correction, update, replacement }

class AuditChainVerification {
  const AuditChainVerification.valid(this.recordCount, this.chainHash)
      : valid = true,
        reason = null;
  const AuditChainVerification.invalid(this.reason)
      : valid = false,
        recordCount = 0,
        chainHash = null;

  final bool valid;
  final int recordCount;
  final String? chainHash, reason;
}

/// The hash-linked audit chain of evidence.
class AuditChain {
  AuditChain(this._store, {DateTime Function()? clock})
      : _clock = clock ?? DateTime.now;

  final EvidenceAuditStoragePort _store;
  final DateTime Function() _clock;

  static String hashOf(EvidenceAuditRecord r) => sha256
      .convert(utf8.encode(jsonEncode({
        'id': r.id,
        'evidenceId': r.evidenceId,
        'action': r.action.name,
        'timestamp': r.timestamp.toUtc().toIso8601String(),
        'performedBy': r.performedBy,
        'previousState': r.previousState,
        'newState': r.newState,
        'reason': r.reason,
        'previousAuditHash': r.previousAuditHash,
      })))
      .toString();

  /// Add a record after the evidence's last one.
  Future<EvidenceAuditRecord> append(
    String evidenceId,
    AuditAction action, {
    String performedBy = 'system',
    Map<String, dynamic>? previousState,
    Map<String, dynamic>? newState,
    String? reason,
    Map<String, dynamic>? metadata,
  }) async {
    final chain = await _store.chain(evidenceId);
    final draft = EvidenceAuditRecord(
      id: generateId('aud'),
      evidenceId: evidenceId,
      action: action,
      timestamp: _clock(),
      performedBy: performedBy,
      previousAuditHash: chain.isEmpty ? null : chain.last.auditHash,
      previousState: previousState,
      newState: newState,
      reason: reason,
      metadata: metadata,
      auditHash: '',
    );
    final record = EvidenceAuditRecord(
      id: draft.id,
      evidenceId: evidenceId,
      action: action,
      timestamp: draft.timestamp,
      performedBy: performedBy,
      previousAuditHash: draft.previousAuditHash,
      previousState: previousState,
      newState: newState,
      reason: reason,
      metadata: metadata,
      auditHash: hashOf(draft),
    );
    await _store.append(record);
    return record;
  }

  /// The chain of an evidence, oldest first.
  Future<List<EvidenceAuditRecord>> chain(String evidenceId) =>
      _store.chain(evidenceId);

  /// The chain starts with `created`, each record names the hash of the one
  /// before, and each hash is the hash of its record.
  Future<AuditChainVerification> verify(String evidenceId) async {
    final records = await _store.chain(evidenceId);
    if (records.isEmpty) {
      return const AuditChainVerification.invalid('No audit records found');
    }
    if (records.first.action != AuditAction.created) {
      return const AuditChainVerification.invalid('Missing creation record');
    }
    String? expected;
    for (final r in records) {
      if (r.previousAuditHash != expected) {
        return AuditChainVerification.invalid('Hash chain broken at ${r.id}');
      }
      if (hashOf(r) != r.auditHash) {
        return AuditChainVerification.invalid('Hash mismatch at ${r.id}');
      }
      expected = r.auditHash;
    }
    return AuditChainVerification.valid(records.length, records.last.auditHash);
  }
}

class SupersessionResult {
  const SupersessionResult({
    required this.originalId,
    required this.newId,
    required this.affectedFactIds,
    required this.staleSummaryIds,
  });

  final String originalId, newId;

  /// Facts that cite the original evidence.
  final List<String> affectedFactIds;

  /// Summaries marked stale because they cover those facts.
  final List<String> staleSummaryIds;
}

class EvidenceGovernance {
  EvidenceGovernance({
    required EvidenceService evidence,
    required EvidenceStoragePort evidenceStorage,
    required FactStoragePort facts,
    required AuditChain audit,
    EdgeTriggerService? edges,
    SummaryRefreshService? summaryRefresh,
    this.minRelatedness = 0.5,
    DateTime Function()? clock,
  })  : _evidence = evidence,
        _storage = evidenceStorage,
        _facts = facts,
        audit = audit,
        _edges = edges,
        _refresh = summaryRefresh,
        _clock = clock ?? DateTime.now;

  final EvidenceService _evidence;
  final EvidenceStoragePort _storage;
  final FactStoragePort _facts;
  final EdgeTriggerService? _edges;
  final SummaryRefreshService? _refresh;
  final DateTime Function() _clock;
  final AuditChain audit;

  /// How alike superseding evidence must be to the original (shared words).
  final double minRelatedness;

  Future<Evidence> _require(String id) async {
    final e = await _storage.getEvidence(id);
    if (e == null) throw ArgumentError('Evidence not found: $id');
    return e;
  }

  List<Map<String, dynamic>> _holds(Evidence e) => [
        for (final h in (e.metadata['legalHolds'] as List? ?? const []))
          Map<String, dynamic>.from(h as Map),
      ];

  bool _held(Evidence e) => _holds(e).any((h) => h['releasedAt'] == null);

  // ---- creation record ---------------------------------------------------------------

  /// Open the audit chain of new evidence (call after ingesting it).
  Future<EvidenceAuditRecord> recordCreated(Evidence e,
          {String performedBy = 'system'}) =>
      audit.append(e.evidenceId, AuditAction.created,
          performedBy: performedBy,
          newState: {'status': e.status.name, 'contentHash': e.contentHash});

  // ---- state ------------------------------------------------------------------------------

  /// Move evidence along its lifecycle and record it. Blocked by a legal hold.
  Future<Evidence> transition(
    String evidenceId,
    String trigger, {
    bool? guardHolds,
    String? reason,
    String performedBy = 'system',
  }) async {
    final before = await _require(evidenceId);
    if (_held(before)) throw LegalHoldError(evidenceId);
    final after = await _evidence.transitionEvidence(evidenceId, trigger,
        guardHolds: guardHolds, reason: reason);
    await audit.append(evidenceId, AuditAction.stateChanged,
        performedBy: performedBy,
        previousState: {'status': before.status.name},
        newState: {'status': after.status.name, 'trigger': trigger},
        reason: reason);
    return after;
  }

  // ---- correction (tier 1) -------------------------------------------------------------------

  /// Correct a field other than the fixed ones: the correction is appended to
  /// `metadata['corrections']` with the value it replaces, the reason and the
  /// person; the latest correction of a field is its effective value
  /// ([effectiveValue]). Dependents are told through [onChange].
  Future<Evidence> correctMetadata(
    String evidenceId,
    String field,
    Object? newValue, {
    required String reason,
    required String correctedBy,
    String? supportingEvidenceId,
    Future<void> Function(Evidence evidence, Map<String, dynamic> correction)?
        onChange,
  }) async {
    if (tier0Fields.contains(field)) throw UncorrectableFieldError(field);
    if (reason.trim().isEmpty)
      throw ArgumentError('A correction needs a reason');
    final e = await _require(evidenceId);
    if (_held(e)) throw LegalHoldError(evidenceId);
    final previous = effectiveValue(e, field);
    final correction = {
      'id': generateId('cor'),
      'field': field,
      'previousValue': previous,
      'correctedValue': newValue,
      'reason': reason,
      'correctedBy': correctedBy,
      'correctedAt': _clock().toUtc().toIso8601String(),
      if (supportingEvidenceId != null)
        'supportingEvidenceId': supportingEvidenceId,
    };
    final updated = e.copyWith(metadata: {
      ...e.metadata,
      'corrections': [
        ...(e.metadata['corrections'] as List? ?? const []),
        correction
      ],
    });
    await _storage.saveEvidence(updated);
    await audit.append(evidenceId, AuditAction.metadataCorrected,
        performedBy: correctedBy,
        previousState: {field: previous},
        newState: {field: newValue},
        reason: reason);
    await onChange?.call(updated, correction);
    return updated;
  }

  /// The value of [field] after the corrections: the latest one, else the
  /// evidence's own (`metadata[field]`).
  static Object? effectiveValue(Evidence e, String field) {
    final corrections = (e.metadata['corrections'] as List?) ?? const [];
    for (final c in corrections.reversed) {
      if (c is Map && c['field'] == field) return c['correctedValue'];
    }
    return e.metadata[field];
  }

  /// Add a note to the evidence (`metadata['annotations']`, append-only).
  Future<Evidence> annotate(
      String evidenceId, String text, String author) async {
    final e = await _require(evidenceId);
    final updated = e.copyWith(metadata: {
      ...e.metadata,
      'annotations': [
        ...(e.metadata['annotations'] as List? ?? const []),
        {
          'text': text,
          'author': author,
          'at': _clock().toUtc().toIso8601String()
        },
      ],
    });
    await _storage.saveEvidence(updated);
    return updated;
  }

  // ---- supersession -------------------------------------------------------------------------------

  double _relatedness(Evidence a, IngestionInput b) {
    final x = TextTerms.of(a.content), y = TextTerms.of(b.content);
    final overlap = x.isEmpty || y.isEmpty
        ? 0.0
        : x.intersection(y).length /
            (x.length < y.length ? x.length : y.length);
    final sameSource = a.source.name == b.sourceId ? 0.5 : 0.0;
    return overlap > sameSource ? overlap : sameSource;
  }

  /// Wrong content is superseded by new evidence: the original must be
  /// `verified` and the new content related to it (shared words or the same
  /// source). The original moves to `superseded`, a `supersedes` edge joins the
  /// two, the facts that cite the original are listed and the summaries over
  /// them go stale.
  Future<SupersessionResult> supersede(
    String originalId,
    IngestionInput replacement, {
    required String reason,
    SupersessionType type = SupersessionType.correction,
    String performedBy = 'system',
  }) async {
    final original = await _require(originalId);
    if (_held(original)) throw LegalHoldError(originalId);
    final state = lifecycleState('evidence', original.status);
    if (state != 'VERIFIED') {
      throw StateError(
          'Only verified evidence can be superseded (it is $state)');
    }
    if (_relatedness(original, replacement) < minRelatedness) {
      throw ArgumentError(
          'Superseding evidence must be related to the original');
    }
    final created = await _evidence.ingestEvidence(replacement);
    await recordCreated(created, performedBy: performedBy);
    await _evidence.transitionEvidence(
        created.evidenceId, 'validation.complete',
        guardHolds: true, reason: 'supersedes $originalId');
    await _evidence.transitionEvidence(originalId, 'supersession.requested',
        guardHolds: true, reason: reason);
    await audit.append(originalId, AuditAction.superseded,
        performedBy: performedBy,
        previousState: {'status': original.status.name},
        newState: {'supersededBy': created.evidenceId, 'type': type.name},
        reason: reason);
    await audit.append(created.evidenceId, AuditAction.edgeCreated,
        performedBy: performedBy,
        newState: {'supersedes': originalId},
        reason: reason);
    await _edges?.link(EdgeType.supersedes, created.evidenceId, originalId,
        workspaceId: original.workspaceId,
        metadata: {'reason': reason, 'type': type.name});

    // The facts that cite the evidence, from the store's evidence index (a
    // store without one returns every fact; the check keeps the result the
    // same).
    final cited = [
      for (final f in await _facts.queryFacts(FactQuery(
          workspaceId: original.workspaceId, evidenceIds: [originalId])))
        if (f.evidenceRefs.contains(originalId)) f.factId,
    ];
    final stale = cited.isEmpty
        ? const <String>[]
        : await _refresh?.onSourceChanged(original.workspaceId, cited,
                event: 'evidence.superseded') ??
            const <String>[];
    return SupersessionResult(
        originalId: originalId,
        newId: created.evidenceId,
        affectedFactIds: cited,
        staleSummaryIds: stale);
  }

  // ---- deletion that only archives (6.3) ---------------------------------------------------------------

  /// Evidence is never deleted: it moves to a terminal state by [reason]:
  /// `invalid` → rejected, `duplicate` → superseded, `expired` and
  /// `compliance` → archived, `retraction` → deprecated. Compliance also
  /// anonymizes. Blocked by a legal hold. Returns the evidence as it is now.
  Future<Evidence> requestDeletion(
    String evidenceId,
    DeletionReason reason, {
    String? note,
    String performedBy = 'system',
  }) async {
    final e = await _require(evidenceId);
    if (_held(e)) throw LegalHoldError(evidenceId);
    final state = lifecycleState('evidence', e.status);
    if (reason == DeletionReason.invalid && state == 'CAPTURED') {
      // Evidence withdrawn before it was verified goes through quarantine to
      // rejection, so the rejection has a review step on record.
      await transition(evidenceId, 'validation.suspicious',
          guardHolds: true,
          reason: note ?? 'withdrawn as invalid',
          performedBy: performedBy);
    }
    final String trigger = switch (reason) {
      DeletionReason.invalid => lifecycleState(
                  'evidence', (await _require(evidenceId)).status) ==
              'QUARANTINE'
          ? 'review.rejected'
          : throw StateError(
              'Only captured or quarantined evidence can be rejected (it is $state)'),
      DeletionReason.duplicate => 'supersession.requested',
      DeletionReason.retraction => 'deprecation.requested',
      DeletionReason.expired ||
      DeletionReason.compliance =>
        state == 'DEPRECATED' || state == 'SUPERSEDED'
            ? 'archival.scheduled'
            : 'archival.requested',
    };
    final moved = await transition(evidenceId, trigger,
        guardHolds: true,
        reason: note ?? reason.name,
        performedBy: performedBy);
    if (reason == DeletionReason.compliance) {
      return anonymize(evidenceId, performedBy: performedBy);
    }
    return moved;
  }

  // ---- compliance (7) ----------------------------------------------------------------------------------

  /// Right to erasure: the person fields (`author`, and the authors of
  /// annotations and corrections) are replaced by [redactedMarker]. This is the
  /// one change tier 0 allows for `author`; it is marked and audited.
  Future<Evidence> anonymize(String evidenceId,
      {String performedBy = 'system'}) async {
    final e = await _require(evidenceId);
    List<dynamic> redact(List? list, String key) => [
          for (final a in list ?? const [])
            if (a is Map) {...a, key: redactedMarker} else a,
        ];
    final updated = e.copyWith(
      author: e.author == null ? null : redactedMarker,
      metadata: {
        ...e.metadata,
        'annotations': redact(e.metadata['annotations'] as List?, 'author'),
        'corrections':
            redact(e.metadata['corrections'] as List?, 'correctedBy'),
        'anonymization': {
          'at': _clock().toUtc().toIso8601String(),
          'by': performedBy
        },
      },
    );
    await _storage.saveEvidence(updated);
    await audit.append(evidenceId, AuditAction.anonymized,
        performedBy: performedBy,
        previousState: {'author': e.author},
        newState: {'author': updated.author});
    return updated;
  }

  /// Right of access: the evidence, its audit trail and what is derived from it.
  Future<Map<String, dynamic>> accessRequest(String evidenceId,
      {String requestedBy = 'subject'}) async {
    final e = await _require(evidenceId);
    await audit.append(evidenceId, AuditAction.accessed,
        performedBy: requestedBy);
    final chain = await audit.chain(evidenceId);
    final facts = [
      for (final f in await _facts.queryFacts(
          FactQuery(workspaceId: e.workspaceId, evidenceIds: [evidenceId])))
        if (f.evidenceRefs.contains(evidenceId)) f,
    ];
    return {
      'evidence': {
        'evidenceId': e.evidenceId,
        'content': e.content,
        'contentHash': e.contentHash,
        'author': e.author,
        'status': e.status.name,
        'metadata': e.metadata,
      },
      'auditTrail': [
        for (final r in chain)
          {
            'action': r.action.name,
            'at': r.timestamp.toUtc().toIso8601String(),
            'by': r.performedBy,
            if (r.reason != null) 'reason': r.reason,
          },
      ],
      'derivations': [
        for (final f in facts) {'factId': f.factId, 'summary': f.summary}
      ],
    };
  }

  /// Data portability: the evidence as `json` or `csv` text. Recorded as an
  /// export in the audit trail.
  Future<String> exportPortable(String evidenceId,
      {String format = 'json', String requestedBy = 'subject'}) async {
    final e = await _require(evidenceId);
    await audit.append(evidenceId, AuditAction.exported,
        performedBy: requestedBy, metadata: {'format': format});
    if (format == 'csv') {
      String q(Object? v) => '"${'${v ?? ''}'.replaceAll('"', '""')}"';
      return 'evidenceId,author,status,contentHash,content\n'
          '${[
        e.evidenceId,
        e.author,
        e.status.name,
        e.contentHash,
        e.content
      ].map(q).join(',')}\n';
    }
    return const JsonEncoder.withIndent('  ').convert({
      'evidenceId': e.evidenceId,
      'content': e.content,
      'contentHash': e.contentHash,
      'author': e.author,
      'status': e.status.name,
      'capturedAt': e.timestamp?.toUtc().toIso8601String(),
    });
  }

  // ---- legal hold (7.2) -------------------------------------------------------------------------------------

  /// Put evidence under legal hold: no state change, correction, supersession or
  /// deletion until every hold is released.
  Future<Evidence> applyHold(
    String evidenceId, {
    required String caseReference,
    String? reason,
    String performedBy = 'system',
  }) async {
    final e = await _require(evidenceId);
    final hold = {
      'id': generateId('hold'),
      'caseReference': caseReference,
      'reason': reason,
      'appliedAt': _clock().toUtc().toIso8601String(),
      'releasedAt': null,
    };
    final updated = e.copyWith(metadata: {
      ...e.metadata,
      'legalHolds': [..._holds(e), hold],
    });
    await _storage.saveEvidence(updated);
    await audit.append(evidenceId, AuditAction.legalHoldApplied,
        performedBy: performedBy,
        newState: {'caseReference': caseReference},
        reason: reason);
    return updated;
  }

  Future<Evidence> releaseHold(String evidenceId, String holdId,
      {String performedBy = 'system'}) async {
    final e = await _require(evidenceId);
    final holds = _holds(e);
    final i = holds.indexWhere((h) => h['id'] == holdId);
    if (i < 0) throw ArgumentError('Hold not found: $holdId');
    holds[i] = {...holds[i], 'releasedAt': _clock().toUtc().toIso8601String()};
    final updated = e.copyWith(metadata: {...e.metadata, 'legalHolds': holds});
    await _storage.saveEvidence(updated);
    await audit.append(evidenceId, AuditAction.legalHoldReleased,
        performedBy: performedBy, newState: {'holdId': holdId});
    return updated;
  }

  bool isHeld(Evidence e) => _held(e);
}
