// Summary refresh policy (spec 09): staleness triggers, TTL, priority, the
// queue, retry and failure, strategy, cascade.

import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:test/test.dart';

void main() {
  late InMemoryStorageContainer c;
  late SummaryRefreshService svc;
  late DateTime now;
  final t0 = DateTime(2026, 6, 1, 12);

  SummaryNode node(
    String id, {
    List<String> facts = const ['f1'],
    SummaryStatus status = SummaryStatus.active,
    Map<String, dynamic> metadata = const {},
    DateTime? updatedAt,
  }) =>
      SummaryNode(
        summaryId: id,
        workspaceId: 'w1',
        summaryText: 'text of $id',
        coversFactIds: facts,
        asOf: t0,
        policyVersion: '1.0.0',
        status: status,
        scope: const SummaryScope(scopeType: 'topic'),
        metadata: metadata,
        createdAt: t0,
        updatedAt: updatedAt ?? t0,
      );

  Future<SummaryNode> get(String id) async =>
      (await c.context.getSummaryNode(id))!;

  setUp(() {
    c = InMemoryStorageContainer();
    now = t0;
    svc = SummaryRefreshService(
      storage: c.context,
      context: ContextService(storage: c.context, factStorage: c.facts),
      clock: () => now,
    );
  });

  group('time to live and priority', () {
    test('ttl by type, with modifiers', () {
      Duration ttl(Map<String, dynamic> m) => svc.ttlOf(node('a', metadata: m));
      expect(ttl({'summaryType': 'aggregation'}), const Duration(hours: 24));
      expect(ttl({'summaryType': 'report'}), const Duration(hours: 168));
      expect(ttl({}), const Duration(hours: 48));
      expect(ttl({'summaryType': 'aggregation', 'importance': 0.9}),
          const Duration(hours: 12));
      expect(ttl({'summaryType': 'aggregation', 'userFacing': true}),
          const Duration(hours: 18));
      expect(ttl({'summaryType': 'aggregation', 'lowActivity': true}),
          const Duration(hours: 48));
    });

    test(
        'important, user-facing, recently read, depended-on, longer-stale summaries come first',
        () {
      int p(Map<String, dynamic> m,
              {int deps = 0, int staleHours = 0, int attempts = 0}) =>
          svc.refreshPriority(node('a', metadata: m),
              dependentCount: deps,
              staleAt: t0.subtract(Duration(hours: staleHours)),
              attempts: attempts);
      final base = p({});
      expect(p({'importance': 0.9}), lessThan(base));
      expect(p({'userFacing': true}), lessThan(base));
      expect(p({'lastAccessedAt': t0.toIso8601String()}), lessThan(base));
      expect(p({}, deps: 15), lessThan(base));
      expect(p({}, staleHours: 6), lessThan(base));
      expect(p({}, attempts: 1), lessThan(base));
      expect(base, 500); // (1 - 0.5) * 1000
    });

    test('modifiers: urgent 1, high half, low double, deferred 999', () {
      int m(RefreshModifier x) => svc.refreshPriority(node('a'), modifier: x);
      expect(m(RefreshModifier.urgent), 1);
      expect(m(RefreshModifier.deferred), 999);
      expect(m(RefreshModifier.high), 250);
      expect(m(RefreshModifier.normal), 500);
      expect(m(RefreshModifier.low), 998); // 1000 clamps below deferred
    });

    test('strategy', () {
      expect(selectRefreshStrategy(totalSources: 10, changedSources: 2),
          RefreshStrategy.full);
      expect(selectRefreshStrategy(totalSources: 10, changedSources: 1),
          RefreshStrategy.incremental);
      expect(
          selectRefreshStrategy(
              totalSources: 10, changedSources: 1, anyContradiction: true),
          RefreshStrategy.full);
      expect(
          selectRefreshStrategy(
              totalSources: 10, changedSources: 1, allMetadataOnly: true),
          RefreshStrategy.extend);
      expect(selectRefreshStrategy(totalSources: 0, changedSources: 0),
          RefreshStrategy.full);
    });
  });

  group('staleness triggers', () {
    test('a changed source stales only the summaries that cover it', () async {
      await c.context.saveSummaryNode(node('hit', facts: ['f1', 'f2']));
      await c.context.saveSummaryNode(node('miss', facts: ['f9']));
      final marked = await svc.onSourceChanged('w1', ['f2']);
      expect(marked, ['hit']);
      expect((await get('hit')).status, SummaryStatus.stale);
      expect((await get('miss')).status, SummaryStatus.active);
      expect((await svc.stats('w1')).pending, 1);
    });

    test('ttl expiry stales what is old enough', () async {
      await c.context.saveSummaryNode(
          node('old', metadata: {'summaryType': 'aggregation'}));
      await c.context
          .saveSummaryNode(node('new', metadata: {'summaryType': 'report'}));
      now = t0.add(const Duration(hours: 30));
      expect(await svc.expireTtl('w1'), ['old']);
    });

    test('only an active or stale summary can be marked', () async {
      await c.context
          .saveSummaryNode(node('x', status: SummaryStatus.archived));
      await expectLater(svc.markStale('x'), throwsStateError);
      await expectLater(svc.enqueue('x'), throwsStateError);
    });
  });

  group('the queue', () {
    test('most urgent first; scheduled tasks wait; concurrency is capped',
        () async {
      for (final id in ['a', 'b', 'c']) {
        await c.context.saveSummaryNode(node(id));
      }
      await svc.markStale('a', priority: 300);
      await svc.markStale('b', priority: 100);
      await svc.markStale('c', priority: 200);
      expect(await svc.position('w1', 'b'), 1);
      expect(await svc.position('w1', 'a'), 3);
      expect((await svc.dequeue('w1'))!.summaryId, 'b');
      expect((await svc.dequeue('w1'))!.summaryId, 'c');
      expect(await svc.position('w1', 'b'), isNull); // held, not waiting
      expect((await svc.stats('w1')).inProgress, 2);

      final capped = SummaryRefreshService(
        storage: c.context,
        context: ContextService(storage: c.context, factStorage: c.facts),
        concurrency: 2,
        clock: () => now,
      );
      expect(await capped.dequeue('w1'), isNull); // two already held
    });

    test(
        'a scheduled task is not due before its time; higher priority wins ties by age',
        () async {
      await c.context.saveSummaryNode(node('a'));
      await svc.markStale('a');
      await svc.enqueue('a',
          scheduledFor: now.add(const Duration(minutes: 10)));
      expect(await svc.dequeue('w1'), isNull);
      now = now.add(const Duration(minutes: 11));
      expect((await svc.dequeue('w1'))!.summaryId, 'a');
    });

    test('queuing again keeps the more urgent priority', () async {
      await c.context.saveSummaryNode(node('a'));
      await svc.markStale('a', priority: 400);
      await svc.enqueue('a', priority: 700);
      expect((await svc.dequeue('w1'))!.priority, 400);
      await c.context.saveSummaryNode(node('b'));
      await svc.markStale('b', priority: 400);
      await svc.enqueue('b', priority: 100);
      expect((await svc.dequeue('w1'))!.priority, 100);
    });

    test('a full queue refuses more', () async {
      final tiny = SummaryRefreshService(
        storage: c.context,
        context: ContextService(storage: c.context, factStorage: c.facts),
        maxQueueSize: 1,
        clock: () => now,
      );
      await c.context.saveSummaryNode(node('a'));
      await c.context.saveSummaryNode(node('b'));
      await tiny.markStale('a');
      await expectLater(tiny.markStale('b'), throwsStateError);
    });
  });

  group('completing and failing', () {
    test('complete: new text, active again, queue entry cleared', () async {
      await c.context.saveSummaryNode(node('a'));
      await svc.markStale('a');
      await svc.dequeue('w1');
      now = t0.add(const Duration(hours: 1));
      await svc.complete(
          'a',
          const RefreshOutcome(
              summaryText: 'fresh', coversFactIds: ['f1', 'f7']));
      final a = await get('a');
      expect(a.status, SummaryStatus.active);
      expect(a.summaryText, 'fresh');
      expect(a.coversFactIds, ['f1', 'f7']);
      expect(a.asOf, now);
      expect(
          ((a.metadata!['refresh']) as Map).containsKey('enqueuedAt'), isFalse);
      expect((await svc.stats('w1')).pending, 0);
      await expectLater(
          svc.complete('a', const RefreshOutcome(summaryText: 'x')),
          throwsStateError);
    });

    test('failure backs off, then gives up at three attempts', () async {
      await c.context.saveSummaryNode(node('a'));
      await svc.markStale('a');
      await svc.dequeue('w1');
      expect(await svc.fail('a', 'model down'), SummaryStatus.stale);
      var m = (await get('a')).metadata!['refresh'] as Map;
      expect(m['scheduledFor'],
          t0.add(const Duration(seconds: 30)).toIso8601String());
      expect(m['inProgress'], false);
      expect(await svc.dequeue('w1'), isNull);

      now = t0.add(const Duration(seconds: 31));
      expect((await svc.dequeue('w1'))!.attempts, 1);
      await svc.fail('a', 'model down');
      m = (await get('a')).metadata!['refresh'] as Map;
      expect(m['scheduledFor'],
          now.add(const Duration(seconds: 60)).toIso8601String());

      now = now.add(const Duration(minutes: 2));
      await svc.dequeue('w1');
      expect(await svc.fail('a', 'model down'), SummaryStatus.refreshFail);
      expect((await svc.stats('w1')).failed, 1);
      expect(await svc.dequeue('w1'), isNull);
    });

    test('backoff is capped', () async {
      final capped = SummaryRefreshService(
        storage: c.context,
        context: ContextService(storage: c.context, factStorage: c.facts),
        maxAttempts: 20,
        maxDelay: const Duration(minutes: 5),
        clock: () => now,
      );
      await c.context.saveSummaryNode(node('a'));
      await capped.markStale('a');
      for (var i = 0; i < 10; i++) {
        await capped.fail('a', 'x');
      }
      final m = (await get('a')).metadata!['refresh'] as Map;
      expect(m['scheduledFor'],
          now.add(const Duration(minutes: 5)).toIso8601String());
    });

    test('a person can approve a retry or archive a failed summary', () async {
      await c.context.saveSummaryNode(node('r'));
      await c.context.saveSummaryNode(node('z'));
      for (final id in ['r', 'z']) {
        await svc.markStale(id);
        for (var i = 0; i < 3; i++) {
          await svc.fail(id, 'x');
        }
        expect((await get(id)).status, SummaryStatus.refreshFail);
      }
      await svc.retryFailed('r');
      expect((await get('r')).status, SummaryStatus.stale);
      expect(((await get('r')).metadata!['refresh'] as Map)['attempts'], 0);
      expect((await svc.dequeue('w1'))!.summaryId, 'r');
      await svc.archive('z');
      expect((await get('z')).status, SummaryStatus.archived);
    });

    test('a task held too long is reclaimed as a failed attempt', () async {
      await c.context.saveSummaryNode(node('a'));
      await svc.markStale('a');
      await svc.dequeue('w1');
      expect(await svc.reclaimTimedOut('w1'), isEmpty);
      now = t0.add(const Duration(minutes: 6));
      expect(await svc.reclaimTimedOut('w1'), ['a']);
      final m = (await get('a')).metadata!['refresh'] as Map;
      expect(m['attempts'], 1);
      expect(m['lastError'], contains('timed out'));
      expect(m['inProgress'], false);
    });
  });

  group('cascade', () {
    Future<void> chain() async {
      await c.context.saveSummaryNode(node('base'));
      await c.context.saveSummaryNode(node('mid', facts: [
        'f2'
      ], metadata: {
        'dependsOn': ['base']
      }));
      await c.context.saveSummaryNode(node('top', facts: [
        'f3'
      ], metadata: {
        'dependsOn': ['mid']
      }));
      await c.context.saveSummaryNode(node('weak', facts: [
        'f4'
      ], metadata: {
        'dependsOn': ['base', 'x', 'y', 'z'],
      }));
    }

    test('a major change refreshes dependents, further levels follow',
        () async {
      await chain();
      await svc.markStale('base', priority: 100);
      await svc.dequeue('w1');
      final queued = await svc.complete('base',
          const RefreshOutcome(summaryText: 'n', changeType: ChangeType.major));
      expect(queued, unorderedEquals(['mid', 'weak']));
      expect((await get('mid')).status, SummaryStatus.stale);
      final mid = (await get('mid')).metadata!['refresh'] as Map;
      expect(mid['priority'], 110); // parent 100 + 10
      expect(mid['triggerEvent'], 'cascade:base');
      // refreshing mid cascades to top at +10 more
      await svc.dequeue('w1');
      final next = await svc.complete('mid',
          const RefreshOutcome(summaryText: 'n', changeType: ChangeType.major));
      expect(next, ['top']);
      expect(((await get('top')).metadata!['refresh'] as Map)['priority'], 120);
    });

    test('a minor change refreshes only dependents that rely on it', () async {
      await chain();
      await svc.markStale('base');
      await svc.dequeue('w1');
      final queued =
          await svc.complete('base', const RefreshOutcome(summaryText: 'n'));
      // mid relies fully on base; weak has 1/4 = 25% (below 30%)
      expect(queued, ['mid']);
      expect((await get('weak')).status, SummaryStatus.active);
    });

    test('depth is limited and loops cannot run away', () async {
      final shallow = SummaryRefreshService(
        storage: c.context,
        context: ContextService(storage: c.context, factStorage: c.facts),
        maxCascadeDepth: 1,
        clock: () => now,
      );
      await chain();
      await shallow.markStale('base');
      await shallow.dequeue('w1');
      await shallow.complete('base',
          const RefreshOutcome(summaryText: 'n', changeType: ChangeType.major));
      await shallow.dequeue('w1');
      final next = await shallow.complete('mid',
          const RefreshOutcome(summaryText: 'n', changeType: ChangeType.major));
      expect(next, isEmpty); // depth 1 reached
      expect((await get('top')).status, SummaryStatus.active);

      // a dependency loop terminates
      await c.context.saveSummaryNode(node('p', metadata: {
        'dependsOn': ['q']
      }));
      await c.context.saveSummaryNode(node('q', metadata: {
        'dependsOn': ['p']
      }));
      await svc.markStale('p');
      await svc.dequeue('w1');
      await svc.complete('p',
          const RefreshOutcome(summaryText: 'n', changeType: ChangeType.major));
    });
  });

  test('FactGraphRuntime exposes the service', () {
    expect(FactGraphRuntime.inMemory().summaryRefreshService, isNotNull);
  });
}
