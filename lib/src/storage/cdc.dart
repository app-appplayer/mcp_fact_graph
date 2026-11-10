/// Change data capture (storage contract §8.4): a change event per write, a
/// publisher and a subscriber, an outbox for publishing after the write, and a
/// recorder that applies the capture configuration.
library;

import 'dart:async';

// ---- events -----------------------------------------------------------------------------

enum ChangeOperation {
  insert,
  update,
  delete,
  restore,
  archive,
  anonymize,
  bulk,
  migrate
}

class ChangeEvent {
  const ChangeEvent({
    required this.sequenceId,
    required this.eventId,
    required this.operation,
    required this.entityType,
    required this.entityId,
    required this.timestamp,
    this.transactionId,
    this.before,
    this.after,
    this.changedFields,
    this.changedBy,
    this.metadata,
  });

  /// Assigned by the publisher, in order, from 1.
  final int sequenceId;
  final String eventId;
  final ChangeOperation operation;
  final String entityType, entityId;
  final DateTime timestamp;
  final String? transactionId;
  final Map<String, dynamic>? before, after;
  final List<String>? changedFields;
  final String? changedBy;
  final Map<String, dynamic>? metadata;

  ChangeEvent withSequence(int id) => ChangeEvent(
        sequenceId: id,
        eventId: eventId,
        operation: operation,
        entityType: entityType,
        entityId: entityId,
        timestamp: timestamp,
        transactionId: transactionId,
        before: before,
        after: after,
        changedFields: changedFields,
        changedBy: changedBy,
        metadata: metadata,
      );

  factory ChangeEvent.fromJson(Map<String, dynamic> j) => ChangeEvent(
        sequenceId: j['sequenceId'] as int,
        eventId: j['eventId'] as String,
        operation: ChangeOperation.values.byName(j['operation'] as String),
        entityType: j['entityType'] as String,
        entityId: j['entityId'] as String,
        timestamp: DateTime.parse(j['timestamp'] as String),
        transactionId: j['transactionId'] as String?,
        before: (j['before'] as Map?)?.cast<String, dynamic>(),
        after: (j['after'] as Map?)?.cast<String, dynamic>(),
        changedFields: (j['changedFields'] as List?)?.cast<String>(),
        changedBy: j['changedBy'] as String?,
        metadata: (j['metadata'] as Map?)?.cast<String, dynamic>(),
      );

  Map<String, dynamic> toJson() => {
        'sequenceId': sequenceId,
        'eventId': eventId,
        'operation': operation.name,
        'entityType': entityType,
        'entityId': entityId,
        'timestamp': timestamp.toUtc().toIso8601String(),
        'transactionId': transactionId,
        'before': before,
        'after': after,
        'changedFields': changedFields,
        'changedBy': changedBy,
        'metadata': metadata,
      };
}

// ---- configuration --------------------------------------------------------------------------

enum CDCPublishMode { sync, async, outbox }

enum DataCaptureLevel { idsOnly, changedFieldsOnly, keyFieldsOnly, full }

enum CDCErrorStrategy { retry, skip, stop, deadLetter }

class CDCBatchConfig {
  const CDCBatchConfig({
    this.maxBatchSize = 100,
    this.maxBatchDelay = const Duration(milliseconds: 100),
    this.enableCompression = true,
  });
  final int maxBatchSize;
  final Duration maxBatchDelay;
  final bool enableCompression;
}

class CDCRetryConfig {
  const CDCRetryConfig({
    this.maxRetries = 3,
    this.initialDelay = const Duration(milliseconds: 100),
    this.backoffMultiplier = 2.0,
    this.maxDelay = const Duration(seconds: 30),
  });
  final int maxRetries;
  final Duration initialDelay;
  final double backoffMultiplier;
  final Duration maxDelay;

  Duration delayFor(int attempt) {
    var micros = initialDelay.inMicroseconds.toDouble();
    for (var i = 0; i < attempt; i++) {
      micros *= backoffMultiplier;
    }
    return Duration(
        microseconds: micros.round().clamp(0, maxDelay.inMicroseconds));
  }
}

class CDCPublisherConfig {
  const CDCPublisherConfig({
    this.enabled = true,
    this.mode = CDCPublishMode.async,
    this.batch = const CDCBatchConfig(),
    this.retry = const CDCRetryConfig(),
    this.includeEntityTypes,
    this.excludeEntityTypes,
    this.includeOperations,
    this.includeBefore = true,
    this.includeAfter = true,
    this.captureLevel = DataCaptureLevel.full,
  });

  final bool enabled;
  final CDCPublishMode mode;
  final CDCBatchConfig batch;
  final CDCRetryConfig retry;

  /// Null or `["*"]` = every type.
  final List<String>? includeEntityTypes, excludeEntityTypes;
  final List<ChangeOperation>? includeOperations;
  final bool includeBefore, includeAfter;
  final DataCaptureLevel captureLevel;

  /// Whether a change of this type and operation is captured.
  bool captures(String entityType, ChangeOperation op) {
    if (!enabled) return false;
    final inc = includeEntityTypes;
    if (inc != null && !inc.contains('*') && !inc.contains(entityType))
      return false;
    if (excludeEntityTypes?.contains(entityType) ?? false) return false;
    final ops = includeOperations;
    return ops == null || ops.contains(op);
  }
}

class CDCSubscriptionConfig {
  const CDCSubscriptionConfig({
    required this.subscriberId,
    this.batchSize = 100,
    this.processingTimeout = const Duration(seconds: 30),
    this.autoAcknowledge = true,
    this.errorStrategy = CDCErrorStrategy.retry,
  });
  final String subscriberId;
  final int batchSize;
  final Duration processingTimeout;
  final bool autoAcknowledge;
  final CDCErrorStrategy errorStrategy;
}

// ---- publisher and subscriber ---------------------------------------------------------------------

abstract class CDCPublisher {
  /// Publish one event; the publisher assigns its `sequenceId`.
  Future<void> publish(ChangeEvent event);
  Future<void> publishBatch(List<ChangeEvent> events);
  Future<int> getLatestSequenceId();
  Future<bool> isHealthy();
}

abstract class CDCSubscriber {
  Stream<ChangeEvent> subscribe({
    List<String>? entityTypes,
    List<ChangeOperation>? operations,
    int? fromSequenceId,
    CDCSubscriptionConfig? config,
  });

  Future<List<ChangeEvent>> getChangesSince(
    int sequenceId, {
    List<String>? entityTypes,
    List<ChangeOperation>? operations,
    int limit = 1000,
  });

  /// How many events the subscriber is behind [currentSequenceId].
  Future<int> getLag(int currentSequenceId);
  Future<void> acknowledge(String subscriberId, int sequenceId);
  Future<int?> getLastAcknowledged(String subscriberId);
}

/// An ordered change log kept in memory that is both publisher and subscriber.
/// A host with a database backs the same two interfaces with a change table.
class InMemoryChangeLog implements CDCPublisher, CDCSubscriber {
  InMemoryChangeLog({DateTime Function()? clock})
      : _clock = clock ?? DateTime.now;

  final DateTime Function() _clock;
  final List<ChangeEvent> _events = [];
  final Map<String, int> _acked = {};
  final List<StreamController<ChangeEvent>> _live = [];
  DateTime? lastPublishTime;

  List<ChangeEvent> get events => List.unmodifiable(_events);

  @override
  Future<void> publish(ChangeEvent event) async {
    final e = event.withSequence(_events.length + 1);
    _events.add(e);
    lastPublishTime = _clock();
    for (final c in [..._live]) {
      if (!c.isClosed) c.add(e);
    }
  }

  @override
  Future<void> publishBatch(List<ChangeEvent> events) async {
    for (final e in events) {
      await publish(e);
    }
  }

  @override
  Future<int> getLatestSequenceId() async => _events.length;

  @override
  Future<bool> isHealthy() async => true;

  bool _matches(
          ChangeEvent e, List<String>? types, List<ChangeOperation>? ops) =>
      (types == null || types.contains(e.entityType)) &&
      (ops == null || ops.contains(e.operation));

  @override
  Stream<ChangeEvent> subscribe({
    List<String>? entityTypes,
    List<ChangeOperation>? operations,
    int? fromSequenceId,
    CDCSubscriptionConfig? config,
  }) {
    late StreamController<ChangeEvent> c;
    c = StreamController<ChangeEvent>(
      onListen: () {
        for (final e in _events) {
          if (e.sequenceId > (fromSequenceId ?? _events.length) &&
              _matches(e, entityTypes, operations)) {
            c.add(e);
          }
        }
      },
      onCancel: () => _live.remove(c),
    );
    late StreamSubscription<ChangeEvent> inner;
    final filtered = StreamController<ChangeEvent>(
      sync: true,
      onCancel: () => inner.cancel(),
    );
    _live.add(c);
    inner = c.stream
        .where((e) => _matches(e, entityTypes, operations))
        .listen(filtered.add, onDone: filtered.close);
    return filtered.stream;
  }

  @override
  Future<List<ChangeEvent>> getChangesSince(
    int sequenceId, {
    List<String>? entityTypes,
    List<ChangeOperation>? operations,
    int limit = 1000,
  }) async =>
      [
        for (final e in _events)
          if (e.sequenceId > sequenceId && _matches(e, entityTypes, operations))
            e,
      ].take(limit).toList();

  @override
  Future<int> getLag(int currentSequenceId) async =>
      _events.length - currentSequenceId;

  @override
  Future<void> acknowledge(String subscriberId, int sequenceId) async {
    if ((_acked[subscriberId] ?? 0) < sequenceId)
      _acked[subscriberId] = sequenceId;
  }

  @override
  Future<int?> getLastAcknowledged(String subscriberId) async =>
      _acked[subscriberId];
}

// ---- outbox -----------------------------------------------------------------------------------------

enum OutboxStatus { pending, processing, published, failed }

class OutboxEntry {
  const OutboxEntry({
    required this.entryId,
    required this.entityType,
    required this.entityId,
    required this.operation,
    required this.payload,
    required this.createdAt,
    this.status = OutboxStatus.pending,
    this.retryCount = 0,
    this.lastRetryAt,
    this.errorMessage,
  });

  final String entryId, entityType, entityId;
  final ChangeOperation operation;
  final Map<String, dynamic> payload;
  final DateTime createdAt;
  final OutboxStatus status;
  final int retryCount;
  final DateTime? lastRetryAt;
  final String? errorMessage;

  OutboxEntry copyWith(
          {OutboxStatus? status,
          int? retryCount,
          DateTime? lastRetryAt,
          String? errorMessage}) =>
      OutboxEntry(
        entryId: entryId,
        entityType: entityType,
        entityId: entityId,
        operation: operation,
        payload: payload,
        createdAt: createdAt,
        status: status ?? this.status,
        retryCount: retryCount ?? this.retryCount,
        lastRetryAt: lastRetryAt ?? this.lastRetryAt,
        errorMessage: errorMessage ?? this.errorMessage,
      );
}

class OutboxStats {
  const OutboxStats({
    required this.pendingCount,
    required this.processingCount,
    required this.failedCount,
    required this.publishedCount,
    this.oldestPending,
    required this.avgProcessingTimeMs,
  });
  final int pendingCount, processingCount, failedCount, publishedCount;
  final DateTime? oldestPending;
  final double avgProcessingTimeMs;
}

abstract class OutboxRepository {
  Future<OutboxEntry> add(OutboxEntry entry);
  Future<List<OutboxEntry>> getPending({int limit = 100, Duration? olderThan});
  Future<void> markProcessing(String entryId);
  Future<void> markPublished(String entryId);
  Future<void> markFailed(String entryId, String errorMessage);

  /// Put failed entries older than [minAge] back to pending.
  Future<void> retryFailed(
      {Duration minAge = const Duration(minutes: 5), int limit = 100});
  Future<int> cleanupPublished(Duration olderThan);
  Future<OutboxStats> getStats();
}

class InMemoryOutbox implements OutboxRepository {
  InMemoryOutbox({DateTime Function()? clock}) : _clock = clock ?? DateTime.now;

  final DateTime Function() _clock;
  final Map<String, OutboxEntry> _entries = {};
  final Map<String, DateTime> _startedAt = {};
  final Map<String, DateTime> _publishedAt = {};
  final List<int> _durationsMs = [];

  @override
  Future<OutboxEntry> add(OutboxEntry entry) async =>
      _entries[entry.entryId] = entry;

  @override
  Future<List<OutboxEntry>> getPending(
      {int limit = 100, Duration? olderThan}) async {
    final now = _clock();
    return [
      for (final e in _entries.values)
        if (e.status == OutboxStatus.pending &&
            (olderThan == null || now.difference(e.createdAt) >= olderThan))
          e,
    ]..sort((a, b) => a.createdAt.compareTo(b.createdAt));
  }

  OutboxEntry _need(String id) =>
      _entries[id] ?? (throw ArgumentError('Outbox entry not found: $id'));

  @override
  Future<void> markProcessing(String entryId) async {
    _entries[entryId] =
        _need(entryId).copyWith(status: OutboxStatus.processing);
    _startedAt[entryId] = _clock();
  }

  @override
  Future<void> markPublished(String entryId) async {
    _entries[entryId] = _need(entryId).copyWith(status: OutboxStatus.published);
    final s = _startedAt[entryId];
    if (s != null) _durationsMs.add(_clock().difference(s).inMilliseconds);
    _publishedAt[entryId] = _clock();
  }

  @override
  Future<void> markFailed(String entryId, String errorMessage) async {
    final e = _need(entryId);
    _entries[entryId] = e.copyWith(
        status: OutboxStatus.failed,
        errorMessage: errorMessage,
        retryCount: e.retryCount + 1,
        lastRetryAt: _clock());
  }

  /// A publish that failed but will be tried again: back to pending with its
  /// retry count raised.
  Future<void> markRetry(String entryId, String errorMessage) async {
    final e = _need(entryId);
    _entries[entryId] = e.copyWith(
        status: OutboxStatus.pending,
        errorMessage: errorMessage,
        retryCount: e.retryCount + 1,
        lastRetryAt: _clock());
  }

  @override
  Future<void> retryFailed(
      {Duration minAge = const Duration(minutes: 5), int limit = 100}) async {
    final now = _clock();
    var n = 0;
    for (final e in _entries.values.toList()) {
      if (n >= limit) break;
      if (e.status == OutboxStatus.failed &&
          now.difference(e.lastRetryAt ?? e.createdAt) >= minAge) {
        _entries[e.entryId] = e.copyWith(status: OutboxStatus.pending);
        n++;
      }
    }
  }

  @override
  Future<int> cleanupPublished(Duration olderThan) async {
    final now = _clock();
    final gone = [
      for (final e in _entries.values)
        if (e.status == OutboxStatus.published &&
            now.difference(_publishedAt[e.entryId] ?? e.createdAt) >= olderThan)
          e.entryId,
    ];
    gone.forEach(_entries.remove);
    return gone.length;
  }

  @override
  Future<OutboxStats> getStats() async {
    int count(OutboxStatus s) =>
        _entries.values.where((e) => e.status == s).length;
    final pending =
        _entries.values.where((e) => e.status == OutboxStatus.pending).toList();
    return OutboxStats(
      pendingCount: count(OutboxStatus.pending),
      processingCount: count(OutboxStatus.processing),
      failedCount: count(OutboxStatus.failed),
      publishedCount: count(OutboxStatus.published),
      oldestPending: pending.isEmpty
          ? null
          : pending
              .map((e) => e.createdAt)
              .reduce((a, b) => a.isBefore(b) ? a : b),
      avgProcessingTimeMs: _durationsMs.isEmpty
          ? 0
          : _durationsMs.reduce((a, b) => a + b) / _durationsMs.length,
    );
  }
}

class OutboxProcessorConfig {
  const OutboxProcessorConfig({
    this.batchSize = 100,
    this.minAge = Duration.zero,
    this.maxRetries = 5,
    this.processingInterval = const Duration(seconds: 5),
  });
  final int batchSize;
  final Duration minAge;
  final int maxRetries;
  final Duration processingInterval;
}

class ProcessingResult {
  int published = 0, failed = 0, retried = 0;
}

/// Publishes pending outbox entries: published ones are marked so, a failure is
/// retried until [OutboxProcessorConfig.maxRetries] and then marked failed.
class OutboxProcessor {
  OutboxProcessor(this.outbox, this.publisher,
      [this.config = const OutboxProcessorConfig()]);

  final OutboxRepository outbox;
  final CDCPublisher publisher;
  final OutboxProcessorConfig config;

  Future<ProcessingResult> processPending() async {
    final result = ProcessingResult();
    final entries = await outbox.getPending(
        limit: config.batchSize, olderThan: config.minAge);
    for (final entry in entries) {
      try {
        await outbox.markProcessing(entry.entryId);
        await publisher.publish(ChangeEvent(
          sequenceId: 0,
          eventId: entry.entryId,
          operation: entry.operation,
          entityType: entry.entityType,
          entityId: entry.entityId,
          timestamp: entry.createdAt,
          after: entry.payload,
        ));
        await outbox.markPublished(entry.entryId);
        result.published++;
      } catch (e) {
        if (entry.retryCount >= config.maxRetries) {
          await outbox.markFailed(entry.entryId, e.toString());
          result.failed++;
        } else {
          final box = outbox;
          if (box is InMemoryOutbox) {
            await box.markRetry(entry.entryId, e.toString());
          } else {
            await outbox.markFailed(entry.entryId, e.toString());
            await outbox.retryFailed(minAge: Duration.zero, limit: 1);
          }
          result.retried++;
        }
      }
    }
    return result;
  }
}

// ---- capture ----------------------------------------------------------------------------------------

class CDCStatus {
  const CDCStatus({
    required this.enabled,
    required this.latestSequenceId,
    required this.pendingOutboxCount,
    required this.subscriberLags,
    this.lastPublishTime,
    this.lastErrorTime,
    this.lastError,
  });
  final bool enabled;
  final int latestSequenceId, pendingOutboxCount;
  final Map<String, int> subscriberLags;
  final DateTime? lastPublishTime, lastErrorTime;
  final String? lastError;
}

/// What a storage with change capture offers (spec `CDCEnabledStoragePort`).
abstract interface class CDCEnabledStoragePort {
  CDCPublisher get cdcPublisher;
  CDCSubscriber get cdcSubscriber;
  Future<void> configureCDC(CDCPublisherConfig config);
  Future<void> setCDCEnabled(bool enabled);
  Future<CDCStatus> getCDCStatus();
}

/// Turns writes into change events under a [CDCPublisherConfig]: the filters,
/// the capture level (ids only, changed fields only, key fields only, full),
/// and the publish mode: `sync` publishes before returning, `async` publishes
/// in the background, `outbox` records an entry for an [OutboxProcessor]. A
/// publish is retried with the configured backoff.
class ChangeRecorder implements CDCEnabledStoragePort {
  ChangeRecorder({
    CDCPublisherConfig config =
        const CDCPublisherConfig(mode: CDCPublishMode.sync),
    InMemoryChangeLog? log,
    OutboxRepository? outbox,
    DateTime Function()? clock,
    Future<void> Function(Duration)? sleep,
    String Function()? newEventId,
  })  : _config = config,
        log = log ?? InMemoryChangeLog(clock: clock),
        outbox = outbox ?? InMemoryOutbox(clock: clock),
        _clock = clock ?? DateTime.now,
        _sleep = sleep ?? Future<void>.delayed,
        _newId = newEventId ?? _defaultId;

  CDCPublisherConfig _config;
  final InMemoryChangeLog log;
  final OutboxRepository outbox;
  final DateTime Function() _clock;
  final Future<void> Function(Duration) _sleep;
  final String Function() _newId;
  DateTime? _lastErrorTime;
  String? _lastError;
  static int _counter = 0;
  static String _defaultId() =>
      'chg_${DateTime.now().microsecondsSinceEpoch}_${_counter++}';

  CDCPublisherConfig get config => _config;

  @override
  CDCPublisher get cdcPublisher => log;
  @override
  CDCSubscriber get cdcSubscriber => log;

  @override
  Future<void> configureCDC(CDCPublisherConfig config) async =>
      _config = config;

  @override
  Future<void> setCDCEnabled(bool enabled) async =>
      _config = CDCPublisherConfig(
        enabled: enabled,
        mode: _config.mode,
        batch: _config.batch,
        retry: _config.retry,
        includeEntityTypes: _config.includeEntityTypes,
        excludeEntityTypes: _config.excludeEntityTypes,
        includeOperations: _config.includeOperations,
        includeBefore: _config.includeBefore,
        includeAfter: _config.includeAfter,
        captureLevel: _config.captureLevel,
      );

  @override
  Future<CDCStatus> getCDCStatus() async {
    final latest = await log.getLatestSequenceId();
    final stats = await outbox.getStats();
    return CDCStatus(
      enabled: _config.enabled,
      latestSequenceId: latest,
      pendingOutboxCount: stats.pendingCount,
      subscriberLags: {
        for (final e in log._acked.entries) e.key: latest - e.value,
      },
      lastPublishTime: log.lastPublishTime,
      lastErrorTime: _lastErrorTime,
      lastError: _lastError,
    );
  }

  /// Record a write. [before] and [after] are the entity as a map, or null.
  /// Returns whether the change was captured.
  Future<bool> record(
    String entityType,
    String entityId,
    ChangeOperation operation, {
    Map<String, dynamic>? before,
    Map<String, dynamic>? after,
    String? changedBy,
    String? transactionId,
    Map<String, dynamic>? metadata,
  }) async {
    if (!_config.captures(entityType, operation)) return false;
    final changed = _changedFields(before, after);
    final shaped = _shape(before, after, changed);
    final event = ChangeEvent(
      sequenceId: 0,
      eventId: _newId(),
      operation: operation,
      entityType: entityType,
      entityId: entityId,
      timestamp: _clock(),
      transactionId: transactionId,
      before: _config.includeBefore ? shaped.$1 : null,
      after: _config.includeAfter ? shaped.$2 : null,
      changedFields: changed,
      changedBy: changedBy,
      metadata: metadata,
    );
    switch (_config.mode) {
      case CDCPublishMode.sync:
        await _publishWithRetry(event);
      case CDCPublishMode.async:
        unawaited(_publishWithRetry(event).catchError((Object _) {}));
      case CDCPublishMode.outbox:
        await outbox.add(OutboxEntry(
          entryId: event.eventId,
          entityType: entityType,
          entityId: entityId,
          operation: operation,
          payload: event.after ?? event.before ?? const {},
          createdAt: event.timestamp,
        ));
    }
    return true;
  }

  Future<void> _publishWithRetry(ChangeEvent event) async {
    for (var attempt = 0;; attempt++) {
      try {
        await log.publish(event);
        return;
      } catch (e) {
        _lastErrorTime = _clock();
        _lastError = '$e';
        if (attempt >= _config.retry.maxRetries) rethrow;
        await _sleep(_config.retry.delayFor(attempt));
      }
    }
  }

  List<String>? _changedFields(
      Map<String, dynamic>? b, Map<String, dynamic>? a) {
    if (b == null || a == null) return null;
    return [
      for (final k in {...b.keys, ...a.keys})
        if ('${b[k]}' != '${a[k]}') k,
    ]..sort();
  }

  (Map<String, dynamic>?, Map<String, dynamic>?) _shape(
    Map<String, dynamic>? b,
    Map<String, dynamic>? a,
    List<String>? changed,
  ) {
    Map<String, dynamic>? pick(
            Map<String, dynamic>? m, bool Function(String) keep) =>
        m == null
            ? null
            : {
                for (final e in m.entries)
                  if (keep(e.key)) e.key: e.value
              };
    switch (_config.captureLevel) {
      case DataCaptureLevel.idsOnly:
        return (null, null);
      case DataCaptureLevel.changedFieldsOnly:
        final set = changed?.toSet();
        return (
          pick(b, (k) => set == null || set.contains(k)),
          pick(a, (k) => set == null || set.contains(k))
        );
      case DataCaptureLevel.keyFieldsOnly:
        bool key(String k) => k == 'id' || k.endsWith('Id');
        return (pick(b, key), pick(a, key));
      case DataCaptureLevel.full:
        return (b, a);
    }
  }
}
