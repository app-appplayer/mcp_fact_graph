/// The audit trail of evidence (evidence immutability policy §4).
///
/// Every change to a piece of evidence adds a record; each record carries the
/// hash of the one before it, so removing or rewriting a record breaks the
/// chain.
library;

/// What an anonymized field holds.
const String redactedMarker = '[redacted]';

enum AuditAction {
  created,
  stateChanged,
  metadataCorrected,
  versionUpdated,
  accessed,
  exported,
  edgeCreated,
  edgeRemoved,
  superseded,
  legalHoldApplied,
  legalHoldReleased,
  anonymized,
}

class EvidenceAuditRecord {
  const EvidenceAuditRecord({
    required this.id,
    required this.evidenceId,
    required this.action,
    required this.timestamp,
    required this.performedBy,
    required this.auditHash,
    this.previousAuditHash,
    this.previousState,
    this.newState,
    this.reason,
    this.metadata,
  });

  final String id, evidenceId, performedBy, auditHash;
  final AuditAction action;
  final DateTime timestamp;

  /// Hash of the record before this one; null for the first.
  final String? previousAuditHash;
  final Map<String, dynamic>? previousState, newState, metadata;
  final String? reason;

  Map<String, dynamic> toJson() => {
        'id': id,
        'evidenceId': evidenceId,
        'action': action.name,
        'timestamp': timestamp.toUtc().toIso8601String(),
        'performedBy': performedBy,
        'auditHash': auditHash,
        if (previousAuditHash != null) 'previousAuditHash': previousAuditHash,
        if (previousState != null) 'previousState': previousState,
        if (newState != null) 'newState': newState,
        if (reason != null) 'reason': reason,
        if (metadata != null) 'metadata': metadata,
      };

  factory EvidenceAuditRecord.fromJson(Map<String, dynamic> j) {
    Map<String, dynamic>? map(Object? v) =>
        v == null ? null : Map<String, dynamic>.from(v as Map);
    return EvidenceAuditRecord(
      id: j['id'] as String,
      evidenceId: j['evidenceId'] as String,
      action: AuditAction.values.byName(j['action'] as String),
      timestamp: DateTime.parse(j['timestamp'] as String),
      performedBy: j['performedBy'] as String,
      auditHash: j['auditHash'] as String,
      previousAuditHash: j['previousAuditHash'] as String?,
      previousState: map(j['previousState']),
      newState: map(j['newState']),
      reason: j['reason'] as String?,
      metadata: map(j['metadata']),
    );
  }
}

abstract class EvidenceAuditStoragePort {
  /// Add a record at the end of the evidence's chain.
  Future<void> append(EvidenceAuditRecord record);

  /// The chain of an evidence, oldest first.
  Future<List<EvidenceAuditRecord>> chain(String evidenceId);
}

class InMemoryEvidenceAuditStorage implements EvidenceAuditStoragePort {
  final Map<String, List<EvidenceAuditRecord>> _chains = {};

  @override
  Future<void> append(EvidenceAuditRecord record) async =>
      _chains.putIfAbsent(record.evidenceId, () => []).add(record);

  @override
  Future<List<EvidenceAuditRecord>> chain(String evidenceId) async =>
      List.unmodifiable(_chains[evidenceId] ?? const []);

  /// For tests: replace a chain (to simulate tampering).
  void replaceChain(String evidenceId, List<EvidenceAuditRecord> records) =>
      _chains[evidenceId] = [...records];
}
