// Change capture: filters, batches, replayed subscriptions, async publishing,
// and an outbox that is not in memory.

import 'dart:async';

import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:test/test.dart';

/// An outbox that only has the interface (no in-memory retry shortcut).
class _PlainOutbox implements OutboxRepository {
  final _inner = InMemoryOutbox();
  final calls = <String>[];
  @override
  Future<OutboxEntry> add(OutboxEntry e) => _inner.add(e);
  @override
  Future<List<OutboxEntry>> getPending(
          {int limit = 100, Duration? olderThan}) =>
      _inner.getPending(limit: limit, olderThan: olderThan);
  @override
  Future<void> markProcessing(String id) => _inner.markProcessing(id);
  @override
  Future<void> markPublished(String id) => _inner.markPublished(id);
  @override
  Future<void> markFailed(String id, String message) {
    calls.add('failed');
    return _inner.markFailed(id, message);
  }

  @override
  Future<void> retryFailed(
      {Duration minAge = const Duration(minutes: 5), int limit = 100}) {
    calls.add('retry');
    return _inner.retryFailed(minAge: minAge, limit: limit);
  }

  @override
  Future<int> cleanupPublished(Duration olderThan) =>
      _inner.cleanupPublished(olderThan);
  @override
  Future<OutboxStats> getStats() => _inner.getStats();
}

class _Broken implements CDCPublisher {
  @override
  Future<void> publish(ChangeEvent event) async => throw StateError('down');
  @override
  Future<void> publishBatch(List<ChangeEvent> events) async =>
      throw StateError('down');
  @override
  Future<int> getLatestSequenceId() async => 0;
  @override
  Future<bool> isHealthy() async => false;
}

void main() {
  final t0 = DateTime.utc(2026, 6, 1, 12);

  test(
      'an include list of other types captures nothing; subscription configs are plain values',
      () async {
    const c = CDCPublisherConfig(
        mode: CDCPublishMode.sync, includeEntityTypes: ['entity']);
    expect(c.captures('fact', ChangeOperation.insert), isFalse);
    expect(c.captures('entity', ChangeOperation.insert), isTrue);
    expect(
        const CDCPublisherConfig(includeEntityTypes: ['*'])
            .captures('fact', ChangeOperation.insert),
        isTrue);
    final s = CDCSubscriptionConfig(subscriberId: 's');
    expect(s.batchSize, 100);
    expect(s.autoAcknowledge, isTrue);
  });

  test(
      'the change log publishes batches, reports health, replays and unsubscribes',
      () async {
    final log = InMemoryChangeLog(clock: () => t0);
    ChangeEvent ev(String id) => ChangeEvent(
        sequenceId: 0,
        eventId: id,
        operation: ChangeOperation.insert,
        entityType: 'fact',
        entityId: id,
        timestamp: t0);
    await log.publishBatch([ev('a'), ev('b'), ev('c')]);
    expect(await log.getLatestSequenceId(), 3);
    expect(await log.isHealthy(), isTrue);
    final got = <int>[];
    final sub =
        log.subscribe(fromSequenceId: 1).listen((e) => got.add(e.sequenceId));
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(got, [2, 3]);
    await log.publish(ev('d'));
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(got, [2, 3, 4]);
    await sub.cancel();
    await log.publish(ev('e'));
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(got, [2, 3, 4]);
    expect(log.events, hasLength(5));
  });

  test('outbox entries copy with unchanged fields', () {
    final e = OutboxEntry(
        entryId: 'o',
        entityType: 'fact',
        entityId: 'f',
        operation: ChangeOperation.insert,
        payload: const {},
        createdAt: t0);
    final copy = e.copyWith(retryCount: 2);
    expect(copy.status, e.status);
    expect(copy.retryCount, 2);
    expect(copy.errorMessage, isNull);
  });

  test('an outbox without an in-memory retry marks failed then retries',
      () async {
    final box = _PlainOutbox();
    await box.add(OutboxEntry(
        entryId: 'o1',
        entityType: 'fact',
        entityId: 'f',
        operation: ChangeOperation.insert,
        payload: const {},
        createdAt: t0));
    final p = OutboxProcessor(
        box, _Broken(), const OutboxProcessorConfig(maxRetries: 3));
    final r = await p.processPending();
    expect(r.retried, 1);
    expect(box.calls, ['failed', 'retry']);
  });

  test('the recorder exposes its configuration and publishes asynchronously',
      () async {
    final rec = ChangeRecorder(
        config: const CDCPublisherConfig(mode: CDCPublishMode.async),
        clock: () => t0);
    expect(rec.config.mode, CDCPublishMode.async);
    expect(rec.cdcPublisher, same(rec.log));
    expect(rec.cdcSubscriber, same(rec.log));
    await rec.record('fact', 'f', ChangeOperation.insert);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(await rec.log.getLatestSequenceId(), 1);
    await rec.configureCDC(const CDCPublisherConfig(mode: CDCPublishMode.sync));
    expect(rec.config.mode, CDCPublishMode.sync);
    await rec.setCDCEnabled(false);
    expect(rec.config.enabled, isFalse);
  });
}
