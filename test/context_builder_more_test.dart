// Context building: paths that reach a node twice, fact-type limits when
// prioritizing, a host relevance scorer, and open questions that skip settled
// candidates and claims.

import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:test/test.dart';

void main() {
  late InMemoryStorageContainer c;
  final now = DateTime.utc(2026, 6, 30, 12);

  Entity ent(String id, String name) => Entity(
      entityId: id,
      workspaceId: 'w1',
      type: 'person',
      canonicalName: name,
      createdAt: now,
      updatedAt: now);

  Future<void> rel(String id, String a, String b,
          {RelationStatus st = RelationStatus.confirmed}) =>
      c.relations.saveRelation(Relation(
          relationId: id,
          fromEntityId: a,
          toEntityId: b,
          relationType: 'knows',
          status: st,
          evidenceRefs: const ['e'],
          attributes: const {'workspaceId': 'w1'},
          createdAt: now));

  Future<void> fact(String id, String summary,
          {String type = 'note', List<String> entities = const []}) =>
      c.facts.saveFact(Fact(
          factId: id,
          workspaceId: 'w1',
          factType: type,
          summary: summary,
          occurredAt: now.subtract(const Duration(days: 1)),
          candidateId: 'c',
          entityRefs: entities,
          evidenceRefs: const ['ev1'],
          createdAt: now));

  ContextService service({Future<double> Function(String, Fact)? scorer}) =>
      ContextService(
          storage: c.context,
          factStorage: c.facts,
          entityStorage: c.entities,
          relationStorage: c.relations,
          candidateStorage: c.candidates,
          relevanceScorer: scorer);

  setUp(() async {
    c = InMemoryStorageContainer();
    for (final e in ['alice', 'bob', 'carol']) {
      await c.entities
          .saveEntity(ent(e, '${e[0].toUpperCase()}${e.substring(1)} Kim'));
    }
  });

  test('a node reached again by a stronger path keeps the stronger relevance',
      () async {
    await rel('r1', 'alice', 'bob');
    await rel('r2', 'bob', 'carol');
    await rel('r3', 'alice', 'carol', st: RelationStatus.proposed);
    final nodes = await ContextBuilder(
            facts: c.facts,
            context: c.context,
            entities: c.entities,
            relations: c.relations)
        .expand(['alice', 'bob'], const ExpansionConfig(hops: 1));
    expect(nodes['carol']!.relevance, greaterThan(0.6 * 0.8));
  });

  test('prioritizing can be limited to some fact types', () async {
    await fact('f1', 'one', type: 'note');
    await fact('f2', 'two', type: 'expense');
    final r = await ContextBuilder(facts: c.facts, context: c.context)
        .prioritize(workspaceId: 'w1', factTypes: ['expense'], asOf: now);
    expect(r.nodes.map((n) => n.nodeId), ['f2']);
  });

  test('a host relevance scorer decides what is relevant', () async {
    await fact('f1', 'lunch with Alice');
    await fact('f2', 'unrelated');
    final bundle =
        await service(scorer: (q, f) async => f.factId == 'f2' ? 1.0 : 0.0)
            .buildContext(
                workspaceId: 'w1',
                query: 'lunch',
                tokenBudget: 4096,
                asOf: now,
                filters: const ContextFilters(factTypes: ['note']));
    expect(bundle.facts.map((f) => f.factId), contains('f2'));
  });

  test('open questions skip candidates and claims that are settled', () async {
    await c.candidates.saveCandidate(Candidate(
        candidateId: 'k1',
        workspaceId: 'w1',
        objectType: 'note',
        confidence: 0.9,
        status: CandidateStatus.confirmed,
        fields: {
          'text': CandidateField(value: 'lunch with Alice', confidence: 0.9)
        },
        createdAt: now,
        updatedAt: now));
    await c.context.saveClaim(VerifiableClaim(
        claimId: 'cl1',
        workspaceId: 'w1',
        statement: 'lunch with Alice',
        confidence: 0.9,
        verificationStatus: ClaimStatus.supported,
        createdAt: now));
    final bundle = await service().buildContext(
        workspaceId: 'w1',
        query: 'lunch with Alice',
        tokenBudget: 4096,
        asOf: now);
    expect(bundle.openQuestions, isEmpty);
  });
}
