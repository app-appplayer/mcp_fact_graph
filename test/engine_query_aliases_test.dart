// The engine query types are public through the barrel under the
// `Engine*Query` aliases (their own names clash with `mcp_bundle`). A host
// that depends on both packages names them without a `src` import, and
// `EngineFactQuery(includeRetracted: true)` is the documented way to read
// retracted facts through `FactGraphService.queryFacts`.
import 'package:mcp_bundle/mcp_bundle.dart' as bundle;
import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:test/test.dart';

void main() {
  final t0 = DateTime.utc(2026, 1, 1);

  Fact fact(String id, String summary, {int day = 0}) => Fact(
      factId: id,
      workspaceId: 'w1',
      factType: 'note',
      summary: summary,
      payload: const {},
      occurredAt: t0,
      candidateId: 'c',
      entityRefs: const ['key-1'],
      evidenceRefs: const [],
      status: FactStatus.confirmed,
      createdAt: t0.add(Duration(days: day)));

  test('the five aliases construct the engine queries, const included', () {
    const facts = EngineFactQuery(workspaceId: 'w1', includeRetracted: true);
    const claims = EngineClaimQuery(workspaceId: 'w1');
    const entities = EngineEntityQuery(workspaceId: 'w1');
    const patterns = EnginePatternQuery(workspaceId: 'w1');
    const runs = EngineRunQuery(workspaceId: 'w1');
    expect(facts.includeRetracted, isTrue);
    expect([
      claims.workspaceId,
      entities.workspaceId,
      patterns.workspaceId,
      runs.workspaceId,
    ], everyElement('w1'));
    // The bundle descriptor of the same name is a different type, and both
    // are nameable from one file.
    const other = bundle.FactQuery(workspaceId: 'w1');
    expect(other, isNot(isA<EngineFactQuery>()));
  });

  test('queryFacts with includeRetracted returns a retracted version',
      () async {
    final runtime = FactGraphRuntime.inMemory(defaultWorkspaceId: 'w1');
    await runtime.initialize();
    final store = runtime.factStorage;
    await store.saveFact(fact('v1', 'price is 10'));
    await store.saveFact(fact('v2', 'price is 12', day: 1));
    await runtime.factGraphService.retractFact('v1', retractedBy: 'test');

    final current = await runtime.factGraphService.queryFacts(
        const EngineFactQuery(workspaceId: 'w1', entityIds: ['key-1']));
    expect(current.map((f) => f.factId), ['v2']);

    final history = await runtime.factGraphService.queryFacts(
        const EngineFactQuery(
            workspaceId: 'w1', entityIds: ['key-1'], includeRetracted: true));
    expect(history.map((f) => f.factId).toSet(), {'v1', 'v2'});
    expect(history.firstWhere((f) => f.factId == 'v1').isRetracted, isTrue);
  });
}
