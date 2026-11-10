/// Deleting for compliance (storage contract §8.3): hard delete, soft delete,
/// archive and anonymize, chosen per entity type by a policy, with legal holds
/// and an audit trail.
///
/// The records are handled as maps, so the same code serves every entity type;
/// the host tells it how to read, remove and restore a record in active storage
/// ([EntityAccess]).
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../exceptions/storage_exceptions.dart';
import 'batch.dart';

// ---- soft delete ---------------------------------------------------------------------------

enum DeletionType {
  userRequest,
  systemCleanup,
  compliance,
  privacyRequest,
  administrative,
  cascade
}

class SoftDeleteMetadata {
  const SoftDeleteMetadata({
    required this.deletedAt,
    required this.deletedBy,
    this.reason,
    required this.type,
    this.purgeAfter,
    this.additionalContext,
  });

  final DateTime deletedAt;
  final String deletedBy;
  final String? reason;
  final DeletionType type;
  final DateTime? purgeAfter;
  final Map<String, dynamic>? additionalContext;
}

class SoftDeleted {
  const SoftDeleted(this.entityType, this.entityId, this.data, this.metadata);
  final String entityType, entityId;
  final Map<String, dynamic> data;
  final SoftDeleteMetadata metadata;
}

/// Soft-deleted records: kept out of normal queries, recoverable until purged.
abstract class SoftDeleteStore {
  Future<SoftDeleted> softDelete(
    String entityType,
    String entityId,
    Map<String, dynamic> data, {
    required String deletedBy,
    String? reason,
    DeletionType type = DeletionType.userRequest,
    Duration? retentionPeriod,
    Map<String, dynamic>? context,
  });

  /// The record as it was; the host puts it back in active storage.
  Future<SoftDeleted> restore(String entityType, String entityId,
      {required String restoredBy});
  Future<SoftDeleted?> findByIdIncludingDeleted(
      String entityType, String entityId);
  Future<List<SoftDeleted>> queryIncludingDeleted({
    String? entityType,
    DateTime? deletedAfter,
    DateTime? deletedBefore,
    DeletionType? deletionType,
    int limit = 50,
    int offset = 0,
  });

  /// Remove for good the records deleted [olderThan] ago whose purge date has
  /// passed. Returns how many.
  Future<int> purgeDeleted(
      {required Duration olderThan, DeletionType? type, int batchSize = 100});
  Future<int> countDeleted({DateTime? deletedAfter, DateTime? deletedBefore});
}

class InMemorySoftDeleteStore implements SoftDeleteStore {
  InMemorySoftDeleteStore({DateTime Function()? clock})
      : _clock = clock ?? DateTime.now;

  final DateTime Function() _clock;
  final Map<String, SoftDeleted> _rows = {};
  static String _k(String t, String id) => '$t/$id';

  @override
  Future<SoftDeleted> softDelete(
    String entityType,
    String entityId,
    Map<String, dynamic> data, {
    required String deletedBy,
    String? reason,
    DeletionType type = DeletionType.userRequest,
    Duration? retentionPeriod,
    Map<String, dynamic>? context,
  }) async {
    final now = _clock();
    final row = SoftDeleted(
      entityType,
      entityId,
      data,
      SoftDeleteMetadata(
        deletedAt: now,
        deletedBy: deletedBy,
        reason: reason,
        type: type,
        purgeAfter: retentionPeriod == null ? null : now.add(retentionPeriod),
        additionalContext: context,
      ),
    );
    return _rows[_k(entityType, entityId)] = row;
  }

  @override
  Future<SoftDeleted> restore(String entityType, String entityId,
      {required String restoredBy}) async {
    final row = _rows.remove(_k(entityType, entityId));
    if (row == null) throw NotFoundException(entityType, entityId);
    return row;
  }

  @override
  Future<SoftDeleted?> findByIdIncludingDeleted(
          String entityType, String entityId) async =>
      _rows[_k(entityType, entityId)];

  @override
  Future<List<SoftDeleted>> queryIncludingDeleted({
    String? entityType,
    DateTime? deletedAfter,
    DateTime? deletedBefore,
    DeletionType? deletionType,
    int limit = 50,
    int offset = 0,
  }) async =>
      [
        for (final r in _rows.values)
          if ((entityType == null || r.entityType == entityType) &&
              (deletedAfter == null ||
                  r.metadata.deletedAt.isAfter(deletedAfter)) &&
              (deletedBefore == null ||
                  r.metadata.deletedAt.isBefore(deletedBefore)) &&
              (deletionType == null || r.metadata.type == deletionType))
            r,
      ].skip(offset).take(limit).toList();

  @override
  Future<int> purgeDeleted(
      {required Duration olderThan,
      DeletionType? type,
      int batchSize = 100}) async {
    final now = _clock();
    final gone = [
      for (final e in _rows.entries)
        if (now.difference(e.value.metadata.deletedAt) >= olderThan &&
            (e.value.metadata.purgeAfter == null ||
                !now.isBefore(e.value.metadata.purgeAfter!)) &&
            (type == null || e.value.metadata.type == type))
          e.key,
    ].take(batchSize).toList();
    gone.forEach(_rows.remove);
    return gone.length;
  }

  @override
  Future<int> countDeleted(
          {DateTime? deletedAfter, DateTime? deletedBefore}) async =>
      _rows.values
          .where((r) =>
              (deletedAfter == null ||
                  r.metadata.deletedAt.isAfter(deletedAfter)) &&
              (deletedBefore == null ||
                  r.metadata.deletedAt.isBefore(deletedBefore)))
          .length;
}

// ---- archive --------------------------------------------------------------------------------

enum ArchiveStorageType { separateTable, coldStorage, archiveDatabase }

enum ArchiveCompression { none, gzip, lz4, zstd }

enum PartitionStrategy { monthly, yearly, byType, none }

enum ArchiveReason {
  retentionPolicy,
  userRequest,
  legalHold,
  compliance,
  performance,
  migration
}

class EncryptionConfig {
  const EncryptionConfig({this.algorithm = 'aes256', this.keyId});
  final String algorithm;
  final String? keyId;
}

class ArchiveConfig {
  const ArchiveConfig({
    this.storage = ArchiveStorageType.separateTable,
    this.compression = ArchiveCompression.gzip,
    this.encryption,
    required this.retentionPeriod,
    this.indexEnabled = false,
    this.partitioning = PartitionStrategy.monthly,
  });

  final ArchiveStorageType storage;
  final ArchiveCompression compression;
  final EncryptionConfig? encryption;
  final Duration retentionPeriod;
  final bool indexEnabled;
  final PartitionStrategy partitioning;
}

class ArchiveMetadata {
  const ArchiveMetadata({
    required this.archivedAt,
    required this.archivedBy,
    required this.reason,
    this.policyId,
    required this.originalVersion,
    this.tags,
    this.relatedArchiveIds,
  });

  final DateTime archivedAt;
  final String archivedBy;
  final ArchiveReason reason;
  final String? policyId;
  final String originalVersion;
  final Map<String, String>? tags;
  final List<String>? relatedArchiveIds;
}

class ArchiveRecord {
  const ArchiveRecord({
    required this.archiveId,
    required this.entityType,
    required this.originalId,
    required this.data,
    required this.dataHash,
    required this.metadata,
    required this.expiresAt,
  });

  final String archiveId, entityType, originalId;

  /// The record as JSON text (compression and encryption are the host
  /// adapter's, applied when it writes this to its archive storage).
  final String data;

  /// `sha256:` hash of [data].
  final String dataHash;
  final ArchiveMetadata metadata;
  final DateTime expiresAt;
}

class ArchiveRequest {
  const ArchiveRequest({
    required this.entityType,
    required this.entityId,
    required this.data,
    required this.archivedBy,
    required this.reason,
    this.policyId,
    this.customRetention,
    this.tags,
  });

  final String entityType, entityId, archivedBy;
  final Map<String, dynamic> data;
  final ArchiveReason reason;
  final String? policyId;
  final Duration? customRetention;
  final Map<String, String>? tags;
}

class IntegrityCheckResult {
  const IntegrityCheckResult({
    required this.archiveId,
    required this.isValid,
    this.error,
    required this.expectedHash,
    required this.actualHash,
    required this.checkedAt,
  });

  final String archiveId;
  final bool isValid;
  final String? error;
  final String expectedHash, actualHash;
  final DateTime checkedAt;
}

class ArchiveStats {
  const ArchiveStats({
    required this.totalArchives,
    required this.totalSizeBytes,
    required this.compressedSizeBytes,
    required this.countByEntityType,
    required this.countByReason,
    required this.expiringSoon,
    required this.underLegalHold,
  });

  final int totalArchives, totalSizeBytes, compressedSizeBytes;
  final Map<String, int> countByEntityType;
  final Map<ArchiveReason, int> countByReason;

  /// Expiring within 30 days.
  final int expiringSoon;
  final int underLegalHold;

  double get compressionRatio =>
      totalSizeBytes > 0 ? compressedSizeBytes / totalSizeBytes : 1.0;
}

class LegalHoldException extends StorageException {
  LegalHoldException(this.entityType, this.entityId)
      : super('$entityType $entityId is under a legal hold');
  final String entityType, entityId;
}

abstract class ArchiveRepository {
  Future<ArchiveRecord> archive(
    String entityType,
    String entityId,
    Map<String, dynamic> data, {
    required String archivedBy,
    required ArchiveReason reason,
    String? policyId,
    Duration? customRetention,
    Map<String, String>? tags,
  });

  Future<BatchResult<ArchiveRecord>> archiveBatch(
    List<ArchiveRequest> requests, {
    BatchConfig config = BatchConfig.bestEffort,
  });

  /// The archived data; the host puts it back in active storage.
  Future<Map<String, dynamic>> restore(String archiveId);
  Future<ArchiveRecord?> findById(String archiveId);
  Future<ArchiveRecord?> findByOriginalId(String entityType, String originalId);
  Future<List<ArchiveRecord>> query({
    String? entityType,
    DateTime? archivedAfter,
    DateTime? archivedBefore,
    ArchiveReason? reason,
    Map<String, String>? tags,
    int limit = 100,
    int offset = 0,
  });
  Future<IntegrityCheckResult> verifyIntegrity(String archiveId);

  /// Remove archives past their expiry, except those under a legal hold.
  Future<int> purgeExpired({int batchSize = 100});
  Future<void> applyLegalHold(String archiveId,
      {required String holdId, required String reason, DateTime? releaseDate});
  Future<void> releaseLegalHold(String archiveId, String holdId);
  Future<ArchiveStats> getStats();
}

String _hash(String s) => 'sha256:${sha256.convert(utf8.encode(s))}';

class InMemoryArchiveRepository implements ArchiveRepository {
  InMemoryArchiveRepository({
    this.config = const ArchiveConfig(retentionPeriod: Duration(days: 2555)),
    DateTime Function()? clock,
    String Function()? newId,
  })  : _clock = clock ?? DateTime.now,
        _newId = newId ??
            (() => 'arc_${DateTime.now().microsecondsSinceEpoch}_${_n++}');

  final ArchiveConfig config;
  final DateTime Function() _clock;
  final String Function() _newId;
  static int _n = 0;
  final Map<String, ArchiveRecord> _rows = {};
  final Map<String, Map<String, ({String reason, DateTime? release})>> _holds =
      {};

  bool _held(String id) {
    final now = _clock();
    final h = _holds[id];
    if (h == null) return false;
    h.removeWhere((_, v) => v.release != null && !now.isBefore(v.release!));
    return h.isNotEmpty;
  }

  @override
  Future<ArchiveRecord> archive(
    String entityType,
    String entityId,
    Map<String, dynamic> data, {
    required String archivedBy,
    required ArchiveReason reason,
    String? policyId,
    Duration? customRetention,
    Map<String, String>? tags,
  }) async {
    final text = jsonEncode(data);
    final now = _clock();
    final rec = ArchiveRecord(
      archiveId: _newId(),
      entityType: entityType,
      originalId: entityId,
      data: text,
      dataHash: _hash(text),
      metadata: ArchiveMetadata(
        archivedAt: now,
        archivedBy: archivedBy,
        reason: reason,
        policyId: policyId,
        originalVersion: '${data['version'] ?? '1'}',
        tags: tags,
      ),
      expiresAt: now.add(customRetention ?? config.retentionPeriod),
    );
    return _rows[rec.archiveId] = rec;
  }

  @override
  Future<BatchResult<ArchiveRecord>> archiveBatch(
    List<ArchiveRequest> requests, {
    BatchConfig config = BatchConfig.bestEffort,
  }) =>
      BatchExecutor<ArchiveRequest, ArchiveRecord>(
        config,
        (r, _) => archive(r.entityType, r.entityId, r.data,
            archivedBy: r.archivedBy,
            reason: r.reason,
            policyId: r.policyId,
            customRetention: r.customRetention,
            tags: r.tags),
        compensate: (_, rec) async => _rows.remove(rec.archiveId),
        clock: _clock,
      ).execute(requests, (r) => '${r.entityType}/${r.entityId}');

  @override
  Future<Map<String, dynamic>> restore(String archiveId) async {
    final r = _rows[archiveId];
    if (r == null) throw NotFoundException('archive', archiveId);
    final check = await verifyIntegrity(archiveId);
    if (!check.isValid)
      throw ConstraintException(
          'archive.integrity', 'Archive $archiveId failed its integrity check');
    return (jsonDecode(r.data) as Map).cast<String, dynamic>();
  }

  @override
  Future<ArchiveRecord?> findById(String archiveId) async => _rows[archiveId];

  @override
  Future<ArchiveRecord?> findByOriginalId(
      String entityType, String originalId) async {
    ArchiveRecord? best;
    for (final r in _rows.values) {
      if (r.entityType == entityType &&
          r.originalId == originalId &&
          (best == null ||
              r.metadata.archivedAt.isAfter(best.metadata.archivedAt))) {
        best = r;
      }
    }
    return best;
  }

  @override
  Future<List<ArchiveRecord>> query({
    String? entityType,
    DateTime? archivedAfter,
    DateTime? archivedBefore,
    ArchiveReason? reason,
    Map<String, String>? tags,
    int limit = 100,
    int offset = 0,
  }) async =>
      [
        for (final r in _rows.values)
          if ((entityType == null || r.entityType == entityType) &&
              (archivedAfter == null ||
                  r.metadata.archivedAt.isAfter(archivedAfter)) &&
              (archivedBefore == null ||
                  r.metadata.archivedAt.isBefore(archivedBefore)) &&
              (reason == null || r.metadata.reason == reason) &&
              (tags == null ||
                  tags.entries
                      .every((t) => r.metadata.tags?[t.key] == t.value)))
            r,
      ].skip(offset).take(limit).toList();

  @override
  Future<IntegrityCheckResult> verifyIntegrity(String archiveId) async {
    final r = _rows[archiveId];
    if (r == null) throw NotFoundException('archive', archiveId);
    final actual = _hash(r.data);
    final ok = actual == r.dataHash;
    return IntegrityCheckResult(
      archiveId: archiveId,
      isValid: ok,
      error: ok ? null : 'hash mismatch',
      expectedHash: r.dataHash,
      actualHash: actual,
      checkedAt: _clock(),
    );
  }

  @override
  Future<int> purgeExpired({int batchSize = 100}) async {
    final now = _clock();
    final gone = [
      for (final r in _rows.values)
        if (!now.isBefore(r.expiresAt) && !_held(r.archiveId)) r.archiveId,
    ].take(batchSize).toList();
    gone.forEach(_rows.remove);
    return gone.length;
  }

  @override
  Future<void> applyLegalHold(String archiveId,
      {required String holdId,
      required String reason,
      DateTime? releaseDate}) async {
    if (!_rows.containsKey(archiveId))
      throw NotFoundException('archive', archiveId);
    (_holds[archiveId] ??= {})[holdId] = (reason: reason, release: releaseDate);
  }

  @override
  Future<void> releaseLegalHold(String archiveId, String holdId) async {
    _holds[archiveId]?.remove(holdId);
  }

  bool isHeld(String archiveId) => _held(archiveId);

  @override
  Future<ArchiveStats> getStats() async {
    final now = _clock();
    final byType = <String, int>{};
    final byReason = <ArchiveReason, int>{};
    var size = 0, soon = 0, held = 0;
    for (final r in _rows.values) {
      byType[r.entityType] = (byType[r.entityType] ?? 0) + 1;
      byReason[r.metadata.reason] = (byReason[r.metadata.reason] ?? 0) + 1;
      size += utf8.encode(r.data).length;
      if (r.expiresAt.difference(now) <= const Duration(days: 30)) soon++;
      if (_held(r.archiveId)) held++;
    }
    return ArchiveStats(
      totalArchives: _rows.length,
      totalSizeBytes: size,
      compressedSizeBytes: size,
      countByEntityType: byType,
      countByReason: byReason,
      expiringSoon: soon,
      underLegalHold: held,
    );
  }
}

// ---- anonymization -------------------------------------------------------------------------------

enum MaskPattern {
  keepFirst,
  keepLast,
  keepFirstAndLast,
  maskMiddle,
  replaceAll
}

enum GeneralizationType {
  dateToYear,
  dateToMonth,
  ageToRange,
  locationToRegion,
  zipToPrefix,
  numericToRange
}

enum AnonymizationReason {
  gdprErasure,
  ccpaRequest,
  accountDeletion,
  retentionPolicy,
  legal
}

class HashFieldConfig {
  const HashFieldConfig(
      {required this.field, this.algorithm = 'sha256', this.salt});
  final String field, algorithm;

  /// The same salt gives the same hash for the same value, so records stay
  /// joinable.
  final String? salt;
}

class MaskFieldConfig {
  const MaskFieldConfig({
    required this.field,
    required this.pattern,
    this.maskChar = '*',
    this.keepChars = 4,
  });
  final String field, maskChar;
  final MaskPattern pattern;

  /// How many characters `keepFirst` / `keepLast` / `keepFirstAndLast` keep.
  final int keepChars;
}

class GeneralizeFieldConfig {
  const GeneralizeFieldConfig(
      {required this.field, required this.type, this.parameter});
  final String field;
  final GeneralizationType type;

  /// `numericToRange`: the range width; `locationToRegion`: a map of place to
  /// region; `zipToPrefix`: how many digits to keep (default 3).
  final Object? parameter;
}

class AnonymizationConfig {
  const AnonymizationConfig({
    required this.entityType,
    this.removeFields = const [],
    this.hashFields = const [],
    this.maskFields = const [],
    this.generalizeFields = const [],
    this.preserveFields = const [],
  });

  final String entityType;
  final List<String> removeFields;
  final List<HashFieldConfig> hashFields;
  final List<MaskFieldConfig> maskFields;
  final List<GeneralizeFieldConfig> generalizeFields;

  /// Fields left as they are even when another rule names them.
  final List<String> preserveFields;

  List<String> get touchedFields => [
        ...removeFields,
        for (final h in hashFields) h.field,
        for (final m in maskFields) m.field,
        for (final g in generalizeFields) g.field,
      ];
}

String _maskValue(String v, MaskFieldConfig c) {
  final ch = c.maskChar;
  final n = v.length;
  final k = c.keepChars.clamp(0, n);
  switch (c.pattern) {
    case MaskPattern.keepFirst:
      return v.substring(0, k) + ch * (n - k);
    case MaskPattern.keepLast:
      return ch * (n - k) + v.substring(n - k);
    case MaskPattern.keepFirstAndLast:
      final e = (k ~/ 2).clamp(0, n ~/ 2);
      return v.substring(0, e) + ch * (n - 2 * e) + v.substring(n - e);
    case MaskPattern.maskMiddle:
      if (n <= 2) return ch * n;
      return v[0] + ch * (n - 2) + v[n - 1];
    case MaskPattern.replaceAll:
      return ch * n;
  }
}

Object? _generalize(Object? v, GeneralizeFieldConfig g) {
  if (v == null) return null;
  switch (g.type) {
    case GeneralizationType.dateToYear:
      final d = DateTime.tryParse('$v');
      return d == null ? null : '${d.year}';
    case GeneralizationType.dateToMonth:
      final d = DateTime.tryParse('$v');
      return d == null
          ? null
          : '${d.year}-${d.month.toString().padLeft(2, '0')}';
    case GeneralizationType.ageToRange:
      final a = v is num ? v.toInt() : int.tryParse('$v');
      if (a == null) return null;
      final lo = a ~/ 10 * 10;
      return '$lo-${lo + 9}';
    case GeneralizationType.locationToRegion:
      final map = g.parameter;
      return map is Map ? (map['$v'] ?? 'other') : 'other';
    case GeneralizationType.zipToPrefix:
      final keep = g.parameter is int ? g.parameter as int : 3;
      final s = '$v';
      return s.length <= keep ? s : s.substring(0, keep);
    case GeneralizationType.numericToRange:
      final n = v is num ? v : num.tryParse('$v');
      final w = g.parameter is num ? (g.parameter as num) : 10;
      if (n == null) return null;
      final lo = (n / w).floor() * w;
      return '$lo-${lo + w}';
  }
}

/// [data] with [config] applied: removed fields dropped, hashed fields
/// replaced by their hash, masked and generalized fields rewritten, preserved
/// fields untouched. The input is not changed.
Map<String, dynamic> anonymizeData(
    Map<String, dynamic> data, AnonymizationConfig config) {
  final out = Map<String, dynamic>.from(data);
  final keep = config.preserveFields.toSet();
  for (final f in config.removeFields) {
    if (!keep.contains(f)) out.remove(f);
  }
  for (final h in config.hashFields) {
    if (keep.contains(h.field) ||
        !out.containsKey(h.field) ||
        out[h.field] == null) continue;
    final bytes = utf8.encode('${h.salt ?? ''}${out[h.field]}');
    out[h.field] = switch (h.algorithm) {
      'sha512' => sha512.convert(bytes).toString(),
      'sha1' => sha1.convert(bytes).toString(),
      _ => sha256.convert(bytes).toString(),
    };
  }
  for (final m in config.maskFields) {
    if (keep.contains(m.field) || out[m.field] == null) continue;
    out[m.field] = _maskValue('${out[m.field]}', m);
  }
  for (final g in config.generalizeFields) {
    if (keep.contains(g.field) || !out.containsKey(g.field)) continue;
    out[g.field] = _generalize(out[g.field], g);
  }
  return out;
}

class AnonymizationAuditEntry {
  const AnonymizationAuditEntry({
    required this.entityType,
    required this.entityId,
    required this.performedAt,
    required this.performedBy,
    required this.reason,
    this.requestId,
    required this.fieldsAffected,
    required this.configHash,
  });

  final String entityType, entityId, performedBy, configHash;
  final DateTime performedAt;
  final AnonymizationReason reason;
  final String? requestId;
  final List<String> fieldsAffected;
}

class AnonymizationVerifyResult {
  const AnonymizationVerifyResult(this.isValid, this.problems);
  final bool isValid;
  final List<String> problems;
}

/// How the host reads, removes, restores and writes a record in active storage.
class EntityAccess {
  const EntityAccess({
    required this.read,
    required this.write,
    required this.removeActive,
    this.children,
  });

  final Future<Map<String, dynamic>?> Function(
      String entityType, String entityId) read;
  final Future<void> Function(
      String entityType, String entityId, Map<String, dynamic> data) write;
  final Future<void> Function(String entityType, String entityId) removeActive;

  /// The records that belong to one (for `cascadeToFragments`): type and id.
  final Future<List<(String, String)>> Function(
      String entityType, String entityId)? children;
}

class AnonymizationService {
  AnonymizationService({
    required this.configs,
    required this.access,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final Map<String, AnonymizationConfig> configs;
  final EntityAccess access;
  final DateTime Function() _clock;
  final List<AnonymizationAuditEntry> _audit = [];

  Map<String, dynamic> anonymize(String entityType, Map<String, dynamic> data,
          AnonymizationConfig config) =>
      anonymizeData(data, config);

  Future<void> anonymizeEntity(
    String entityType,
    String entityId, {
    required String requestedBy,
    required AnonymizationReason reason,
    String? requestId,
  }) async {
    final config = configs[entityType];
    if (config == null)
      throw ConstraintException(
          'anonymization.config', 'No anonymization config for $entityType');
    final data = await access.read(entityType, entityId);
    if (data == null) throw NotFoundException(entityType, entityId);
    await access.write(entityType, entityId, anonymizeData(data, config));
    _audit.add(AnonymizationAuditEntry(
      entityType: entityType,
      entityId: entityId,
      performedAt: _clock(),
      performedBy: requestedBy,
      reason: reason,
      requestId: requestId,
      fieldsAffected: [
        for (final f in config.touchedFields)
          if (data.containsKey(f)) f
      ],
      configHash: 'sha256:${sha256.convert(utf8.encode(jsonEncode({
            'remove': config.removeFields,
            'hash': [for (final h in config.hashFields) h.field],
            'mask': [for (final m in config.maskFields) m.field],
            'gen': [for (final g in config.generalizeFields) g.field],
            'keep': config.preserveFields,
          })))}',
    ));
  }

  Future<BatchResult<void>> anonymizeBatch(
    String entityType,
    List<String> entityIds, {
    required String requestedBy,
    required AnonymizationReason reason,
    BatchConfig config = BatchConfig.bestEffort,
  }) =>
      BatchExecutor<String, void>(
        config,
        (id, _) => anonymizeEntity(entityType, id,
            requestedBy: requestedBy, reason: reason),
        clock: _clock,
      ).execute(entityIds, (id) => id);

  /// Whether the stored record no longer holds what the config removes or
  /// rewrites.
  Future<AnonymizationVerifyResult> verify(
      String entityType, String entityId, AnonymizationConfig config) async {
    final data = await access.read(entityType, entityId);
    if (data == null) throw NotFoundException(entityType, entityId);
    final problems = <String>[];
    for (final f in config.removeFields) {
      if (!config.preserveFields.contains(f) && data.containsKey(f))
        problems.add('$f was not removed');
    }
    for (final h in config.hashFields) {
      final v = data[h.field];
      if (!config.preserveFields.contains(h.field) &&
          v is String &&
          !RegExp(r'^[0-9a-f]{40,128}$').hasMatch(v)) {
        problems.add('${h.field} is not hashed');
      }
    }
    for (final m in config.maskFields) {
      final v = data[m.field];
      if (!config.preserveFields.contains(m.field) &&
          v is String &&
          v.isNotEmpty &&
          !v.contains(m.maskChar)) {
        problems.add('${m.field} is not masked');
      }
    }
    return AnonymizationVerifyResult(problems.isEmpty, problems);
  }

  Future<List<AnonymizationAuditEntry>> getAuditLog({
    String? entityType,
    String? entityId,
    DateTime? after,
    DateTime? before,
    int limit = 100,
  }) async =>
      [
        for (final e in _audit)
          if ((entityType == null || e.entityType == entityType) &&
              (entityId == null || e.entityId == entityId) &&
              (after == null || e.performedAt.isAfter(after)) &&
              (before == null || e.performedAt.isBefore(before)))
            e,
      ].take(limit).toList();
}

// ---- the delete flow -----------------------------------------------------------------------------

enum DeleteMode { hardDelete, softDelete, archive, anonymize }

/// Why a delete was asked for; it picks the archive and anonymization reason.
enum DeleteReason {
  userRequest,
  retentionExpired,
  legalRequirement,
  privacyRequest,
  administrative,
  systemCleanup
}

class ComplianceDeletePolicy {
  const ComplianceDeletePolicy({
    required this.mode,
    this.retentionDays = 90,
    this.allowRestore = true,
    this.auditRequired = true,
    this.cascadeToFragments = false,
    this.noCascade = false,
    this.legalHoldEnabled = true,
    this.archiveConfig,
    this.anonymizationConfig,
  });

  final DeleteMode mode;
  final int retentionDays;
  final bool allowRestore,
      auditRequired,
      cascadeToFragments,
      noCascade,
      legalHoldEnabled;
  final ArchiveConfig? archiveConfig;
  final AnonymizationConfig? anonymizationConfig;
}

class DeleteOperationResult {
  const DeleteOperationResult({
    required this.entityType,
    required this.entityId,
    required this.mode,
    required this.success,
    this.archiveId,
    this.retentionUntil,
    required this.recoverable,
    this.error,
    this.cascaded = const [],
  });

  final String entityType, entityId;
  final DeleteMode mode;
  final bool success;
  final String? archiveId;
  final DateTime? retentionUntil;
  final bool recoverable;
  final String? error;
  final List<DeleteOperationResult> cascaded;
}

class ComplianceAuditEntry {
  const ComplianceAuditEntry(
      this.kind, this.at, this.entityType, this.entityId, this.detail);
  final String
      kind; // delete.requested | delete.completed | delete.blocked | restored | purged
  final DateTime at;
  final String entityType, entityId;
  final Map<String, dynamic> detail;
}

/// Applies the delete policy of an entity type (or `default`).
class ComplianceDeleteService {
  ComplianceDeleteService({
    required this.policies,
    required this.softDeletes,
    required this.archives,
    required this.access,
    this.anonymizer,
    Future<bool> Function(String entityType, String entityId)? hasLegalHold,
    DateTime Function()? clock,
  })  : _hold = hasLegalHold,
        _clock = clock ?? DateTime.now;

  final Map<String, ComplianceDeletePolicy> policies;
  final SoftDeleteStore softDeletes;
  final ArchiveRepository archives;
  final EntityAccess access;
  final AnonymizationService? anonymizer;
  final Future<bool> Function(String, String)? _hold;
  final DateTime Function() _clock;
  final List<ComplianceAuditEntry> audit = [];

  ComplianceDeletePolicy policyFor(String entityType) =>
      policies[entityType] ??
      policies['default'] ??
      (throw ConstraintException('compliance.policy',
          'No delete policy for $entityType and no default'));

  ArchiveReason _archiveReason(DeleteReason r) => switch (r) {
        DeleteReason.userRequest => ArchiveReason.userRequest,
        DeleteReason.retentionExpired => ArchiveReason.retentionPolicy,
        DeleteReason.legalRequirement => ArchiveReason.legalHold,
        DeleteReason.privacyRequest => ArchiveReason.compliance,
        DeleteReason.administrative => ArchiveReason.compliance,
        DeleteReason.systemCleanup => ArchiveReason.performance,
      };

  AnonymizationReason _anonReason(DeleteReason r) => switch (r) {
        DeleteReason.privacyRequest => AnonymizationReason.gdprErasure,
        DeleteReason.userRequest => AnonymizationReason.accountDeletion,
        DeleteReason.retentionExpired => AnonymizationReason.retentionPolicy,
        _ => AnonymizationReason.legal,
      };

  DeletionType _deletionType(DeleteReason r) => switch (r) {
        DeleteReason.userRequest => DeletionType.userRequest,
        DeleteReason.retentionExpired => DeletionType.systemCleanup,
        DeleteReason.legalRequirement => DeletionType.compliance,
        DeleteReason.privacyRequest => DeletionType.privacyRequest,
        DeleteReason.administrative => DeletionType.administrative,
        DeleteReason.systemCleanup => DeletionType.systemCleanup,
      };

  /// Delete one record under its policy. A legal hold refuses it unless
  /// [force]. With `cascadeToFragments` (and no `noCascade`) the records that
  /// belong to it go the same way.
  Future<DeleteOperationResult> executeDelete(
    String entityType,
    String entityId, {
    required String requestedBy,
    required DeleteReason reason,
    String? requestId,
    bool force = false,
    bool cascade = true,
  }) async {
    final policy = policyFor(entityType);
    if (policy.legalHoldEnabled &&
        _hold != null &&
        await _hold!(entityType, entityId) &&
        !force) {
      audit.add(ComplianceAuditEntry('delete.blocked', _clock(), entityType,
          entityId, {'reason': 'legal hold'}));
      throw LegalHoldException(entityType, entityId);
    }
    audit.add(ComplianceAuditEntry(
        'delete.requested', _clock(), entityType, entityId, {
      'requestedBy': requestedBy,
      'reason': reason.name,
      'mode': policy.mode.name,
      if (requestId != null) 'requestId': requestId,
    }));
    final data = await access.read(entityType, entityId);
    if (data == null) throw NotFoundException(entityType, entityId);
    final children = cascade &&
            policy.cascadeToFragments &&
            !policy.noCascade &&
            access.children != null
        ? await access.children!(entityType, entityId)
        : const <(String, String)>[];

    late DeleteOperationResult result;
    switch (policy.mode) {
      case DeleteMode.hardDelete:
        await access.removeActive(entityType, entityId);
        result = DeleteOperationResult(
            entityType: entityType,
            entityId: entityId,
            mode: policy.mode,
            success: true,
            recoverable: false);
      case DeleteMode.softDelete:
        await softDeletes.softDelete(entityType, entityId, data,
            deletedBy: requestedBy,
            reason: reason.name,
            type: _deletionType(reason),
            retentionPeriod: Duration(days: policy.retentionDays),
            context: children.isEmpty
                ? null
                : {
                    'children': [
                      for (final (t, id) in children)
                        {'entityType': t, 'entityId': id},
                    ],
                  });
        await access.removeActive(entityType, entityId);
        result = DeleteOperationResult(
            entityType: entityType,
            entityId: entityId,
            mode: policy.mode,
            success: true,
            retentionUntil: _clock().add(Duration(days: policy.retentionDays)),
            recoverable: policy.allowRestore);
      case DeleteMode.archive:
        final rec = await archives.archive(entityType, entityId, data,
            archivedBy: requestedBy,
            reason: _archiveReason(reason),
            customRetention: Duration(days: policy.retentionDays));
        await access.removeActive(entityType, entityId);
        result = DeleteOperationResult(
            entityType: entityType,
            entityId: entityId,
            mode: policy.mode,
            success: true,
            archiveId: rec.archiveId,
            retentionUntil: rec.expiresAt,
            recoverable: policy.allowRestore);
      case DeleteMode.anonymize:
        final svc = anonymizer;
        if (svc == null)
          throw ConstraintException(
              'compliance.anonymizer', 'No anonymization service configured');
        await svc.anonymizeEntity(entityType, entityId,
            requestedBy: requestedBy,
            reason: _anonReason(reason),
            requestId: requestId);
        result = DeleteOperationResult(
            entityType: entityType,
            entityId: entityId,
            mode: policy.mode,
            success: true,
            recoverable: false);
    }
    final cascaded = <DeleteOperationResult>[];
    for (final (t, id) in children) {
      try {
        cascaded.add(await executeDelete(t, id,
            requestedBy: requestedBy,
            reason: reason,
            requestId: requestId,
            force: force,
            cascade: false));
      } on NotFoundException {
        // A child that is already gone needs nothing.
      }
    }
    final full = DeleteOperationResult(
      entityType: result.entityType,
      entityId: result.entityId,
      mode: result.mode,
      success: true,
      archiveId: result.archiveId,
      retentionUntil: result.retentionUntil,
      recoverable: result.recoverable,
      cascaded: cascaded,
    );
    audit.add(ComplianceAuditEntry(
        'delete.completed', _clock(), entityType, entityId, {
      'mode': full.mode.name,
      'recoverable': full.recoverable,
      if (full.archiveId != null) 'archiveId': full.archiveId,
      'cascaded': cascaded.length,
    }));
    return full;
  }

  /// Bring back a soft-deleted or archived record when its policy allows.
  Future<void> restore(String entityType, String entityId,
      {required String restoredBy, String? archiveId}) async {
    final policy = policyFor(entityType);
    if (!policy.allowRestore) {
      throw ConstraintException(
          'compliance.restore', '$entityType records cannot be restored');
    }
    Map<String, dynamic> data;
    if (archiveId != null) {
      data = await archives.restore(archiveId);
    } else if (policy.mode == DeleteMode.archive) {
      final rec = await archives.findByOriginalId(entityType, entityId);
      if (rec == null) throw NotFoundException(entityType, entityId);
      data = await archives.restore(rec.archiveId);
    } else {
      final row = await softDeletes.restore(entityType, entityId,
          restoredBy: restoredBy);
      data = row.data;
      for (final c in (row.metadata.additionalContext?['children'] as List?) ??
          const []) {
        final m = (c as Map).cast<String, String>();
        if (await softDeletes.findByIdIncludingDeleted(
                m['entityType']!, m['entityId']!) !=
            null) {
          final child = await softDeletes.restore(
              m['entityType']!, m['entityId']!,
              restoredBy: restoredBy);
          await access.write(m['entityType']!, m['entityId']!, child.data);
        }
      }
    }
    await access.write(entityType, entityId, data);
    audit.add(ComplianceAuditEntry('restored', _clock(), entityType, entityId,
        {'restoredBy': restoredBy}));
  }

  /// Purge what has passed its retention: soft-deleted records and archives.
  /// Archives under a legal hold stay.
  Future<({int softDeleted, int archived})> purgeExpired(
      {int batchSize = 1000}) async {
    final s = await softDeletes.purgeDeleted(
        olderThan: Duration.zero, batchSize: batchSize);
    final a = await archives.purgeExpired(batchSize: batchSize);
    audit.add(ComplianceAuditEntry(
        'purged', _clock(), '*', '*', {'softDeleted': s, 'archived': a}));
    return (softDeleted: s, archived: a);
  }
}
