// FactGraphService.searchFacts: ranked, read-only fact search.

import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:test/test.dart';

void main() {
  final t0 = DateTime.utc(2026, 6, 1);
  late InMemoryStorageContainer c;
  late FactGraphService graph;

  Future<void> record(String id, String summary,
          {String ws = 'w1', DateTime? at, Map<String, dynamic>? payload}) =>
      c.facts.saveFact(Fact(
        factId: id,
        workspaceId: ws,
        factType: 'note',
        summary: summary,
        payload: payload ?? const {},
        status: FactStatus.confirmed,
        occurredAt: t0,
        candidateId: 'c',
        createdAt: at ?? t0,
      ));

  setUp(() {
    c = InMemoryStorageContainer();
    graph = FactGraphService(
      candidateStorage: c.candidates,
      entityStorage: c.entities,
      factStorage: c.facts,
      viewStorage: c.views,
    );
  });

  test('ranks by shared terms, then newest, then id', () async {
    await record('a', 'pilot schedule fixed');
    await record('b', 'pilot schedule fixed budget',
        at: t0.add(const Duration(days: 1)));
    await record('c', 'pilot only', at: t0.add(const Duration(days: 2)));
    await record('d', 'pilot only', at: t0.add(const Duration(days: 2)));
    final r = await graph.searchFacts(
        workspaceId: 'w1', query: 'pilot schedule fixed');
    expect(r.map((f) => f.factId), ['b', 'a', 'c', 'd']);
  });

  test('matches Korean and payload values; limit and empty query', () async {
    await record('k', '파일럿 일정 확정');
    await record('p', 'note', payload: {'owner': 'Lee'});
    expect(
        (await graph.searchFacts(workspaceId: 'w1', query: '파일럿 일정'))
            .map((f) => f.factId),
        ['k']);
    expect(
        (await graph.searchFacts(workspaceId: 'w1', query: 'lee'))
            .map((f) => f.factId),
        ['p']);
    expect(await graph.searchFacts(workspaceId: 'w1', query: ' ... '), isEmpty);
    expect(await graph.searchFacts(workspaceId: 'w1', query: 'note', limit: 0),
        isEmpty);
    await record('k2', '파일럿 일정 변경');
    expect(
        await graph.searchFacts(workspaceId: 'w1', query: '파일럿 일정', limit: 1),
        hasLength(1));
  });

  test('stays in the workspace, honours asOf, and stores nothing', () async {
    await record('mine', 'pilot schedule');
    await record('other', 'pilot schedule', ws: 'w2');
    await record('late', 'pilot schedule', at: t0.add(const Duration(days: 9)));
    final r = await graph.searchFacts(
        workspaceId: 'w1',
        query: 'pilot',
        asOf: t0.add(const Duration(days: 1)));
    expect(r.map((f) => f.factId), ['mine']);
    final bundles = await c.context
        .queryContextBundles(ContextBundleQuery(workspaceId: 'w1'));
    expect(bundles, isEmpty);
  });
}
