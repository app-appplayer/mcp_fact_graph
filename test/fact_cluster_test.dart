// FactCluster (FR-GRAPH-004): the same occurrence reported by several sources.

import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:test/test.dart';

void main() {
  late InMemoryStorageContainer c;
  late FactClusterService svc;

  Fact fact(String id,
          {String type = 'meeting',
          int day = 1,
          Map<String, dynamic> payload = const {},
          String ws = 'w1'}) =>
      Fact(
        factId: id,
        workspaceId: ws,
        factType: type,
        summary: id,
        payload: payload,
        occurredAt: DateTime.utc(2026, 6, day),
        candidateId: 'c',
        createdAt: DateTime.utc(2026, 6, 20),
      );

  Future<void> seed() async {
    await c.facts.saveFact(
        fact('email', day: 1, payload: {'when': '10am', 'who': 'Bo'}));
    await c.facts.saveFact(
        fact('calendar', day: 2, payload: {'when': '10:00', 'room': 'A'}));
    await c.facts.saveFact(fact('chat', day: 3, payload: {'topic': 'launch'}));
    await c.facts.saveFact(fact('other', type: 'expense'));
    await c.facts.saveFact(fact('foreign', ws: 'w2'));
  }

  setUp(() async {
    c = InMemoryStorageContainer();
    svc = FactClusterService(
        clusters: c.factClusters,
        facts: c.facts,
        clock: () => DateTime.utc(2026, 7));
    await seed();
  });

  test(
      'merge: primary defaults to the most recent, payload fills the gaps, facts point back',
      () async {
    final cl =
        await svc.merge(['email', 'calendar', 'chat'], reason: 'same meeting');
    expect(cl.primaryFactId, 'chat');
    expect(cl.memberFactIds, unorderedEquals(['email', 'calendar', 'chat']));
    // primary's keys win; the rest fill in, most recent first
    expect(cl.mergedPayload,
        {'topic': 'launch', 'when': '10:00', 'room': 'A', 'who': 'Bo'});
    expect(cl.status, FactClusterStatus.active);
    expect(cl.auditTrail.first.action, 'created');
    expect(cl.auditTrail.where((a) => a.action == 'added').length, 3);
    for (final id in ['email', 'calendar', 'chat']) {
      expect((await c.facts.getFact(id))!.factClusterId, cl.factClusterId);
    }
    expect((await svc.forFact('email'))!.factClusterId, cl.factClusterId);
    expect((await svc.list(workspaceId: 'w1')).length, 1);
  });

  test('a named primary is used; it must be one of the facts', () async {
    final cl = await svc.merge(['email', 'calendar'], primaryFactId: 'email');
    expect(cl.primaryFactId, 'email');
    expect(cl.mergedPayload['when'], '10am');
    await expectLater(svc.merge(['email', 'calendar'], primaryFactId: 'chat'),
        throwsArgumentError);
  });

  test('refusals: too few, unknown, other type, other workspace', () async {
    await expectLater(svc.merge(['email']), throwsArgumentError);
    await expectLater(svc.merge(['email', 'email']), throwsArgumentError);
    await expectLater(svc.merge(['email', 'ghost']), throwsArgumentError);
    await expectLater(svc.merge(['email', 'other']), throwsArgumentError);
    await expectLater(svc.merge(['email', 'foreign']), throwsArgumentError);
    expect(await c.factClusters.queryFactClusters(const FactClusterQuery()),
        isEmpty);
  });

  test('merging a fact that is already clustered absorbs its cluster',
      () async {
    final first = await svc.merge(['email', 'calendar']);
    final second = await svc.merge(['calendar', 'chat'], reason: 'also chat');
    expect(
        second.memberFactIds, unorderedEquals(['email', 'calendar', 'chat']));
    final old = (await c.factClusters.getFactCluster(first.factClusterId))!;
    expect(old.status, FactClusterStatus.merged);
    expect(old.mergedInto, second.factClusterId);
    expect((await svc.list(workspaceId: 'w1')).single.factClusterId,
        second.factClusterId);
    expect(
        (await c.facts.getFact('email'))!.factClusterId, second.factClusterId);
  });

  test('split: the fact gets a cluster of its own; the original keeps the rest',
      () async {
    final cl = await svc.merge(['email', 'calendar', 'chat']);
    final res =
        await svc.split(cl.factClusterId, 'chat', reason: 'different meeting');
    expect(res.created.memberFactIds, ['chat']);
    expect(res.created.primaryFactId, 'chat');
    expect(res.original.memberFactIds, unorderedEquals(['email', 'calendar']));
    expect(res.original.primaryFactId,
        'calendar'); // chat was primary; next most recent
    expect(res.original.mergedPayload,
        {'when': '10:00', 'room': 'A', 'who': 'Bo'});
    expect(res.original.auditTrail.last.action, 'removed');
    expect((await c.facts.getFact('chat'))!.factClusterId,
        res.created.factClusterId);
    expect((await c.facts.getFact('email'))!.factClusterId, cl.factClusterId);
    await expectLater(svc.split(cl.factClusterId, 'chat'),
        throwsArgumentError); // no longer a member
  });

  test('splitting the last member archives the original', () async {
    final cl = await svc.merge(['email', 'calendar']);
    await svc.split(cl.factClusterId, 'email');
    final res = await svc.split(cl.factClusterId, 'calendar');
    expect(res.original.status, FactClusterStatus.archived);
    expect(res.original.memberFactIds, isEmpty);
    expect((await svc.list(workspaceId: 'w1')).length, 2); // one cluster each
  });

  test('archive keeps the cluster as history', () async {
    final cl = await svc.merge(['email', 'calendar']);
    final a = await svc.archive(cl.factClusterId, reason: 'obsolete');
    expect(a.status, FactClusterStatus.archived);
    expect(await svc.forFact('email'), isNull);
    expect(
        (await svc.get(cl.factClusterId))!.auditTrail.last.action, 'archived');
  });

  test('representatives: one fact per cluster for counting', () async {
    final cl = await svc.merge(['email', 'calendar', 'chat']);
    final all = [
      for (final id in ['email', 'calendar', 'chat', 'other'])
        (await c.facts.getFact(id))!,
    ];
    final reps = await svc.representatives(all);
    expect(reps.map((f) => f.factId), ['chat', 'other']);
    await svc.archive(cl.factClusterId);
    expect((await svc.representatives(all)).length,
        4); // archived: all count again
  });

  test('tools and runtime', () async {
    final rt = FactGraphRuntime.inMemory(defaultWorkspaceId: 'w1');
    expect(rt.factClusterService, isNotNull);
    await rt.factGraphService; // runtime stack exists
    final kit = FactGraphToolkit(rt, defaultWorkspaceId: 'w1');
    expect(kit.tool('factgraph.factcluster.merge'), isNotNull);
    expect(kit.tool('factgraph.factcluster.split'), isNotNull);
    final bad = await kit.call('factgraph.factcluster.merge', {
      'factIds': ['a', 'b']
    });
    expect(bad['ok'], false);
  });
}
