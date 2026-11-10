// The context bundle algorithm: targets, k-hop expansion, scoring, summaries
// first, budget cut, open questions, evidence, reproducibility.

import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:test/test.dart';

void main() {
  late InMemoryStorageContainer c;
  late ContextService svc;
  final now = DateTime.utc(2026, 6, 30, 12);

  Entity ent(String id, String name,
          {String type = 'person', List<String> aliases = const []}) =>
      Entity(
          entityId: id,
          workspaceId: 'w1',
          type: type,
          canonicalName: name,
          aliases: aliases,
          createdAt: now,
          updatedAt: now);

  Future<void> rel(String id, String a, String b,
          {String type = 'knows',
          RelationStatus st = RelationStatus.confirmed}) =>
      c.relations.saveRelation(Relation(
          relationId: id,
          fromEntityId: a,
          toEntityId: b,
          relationType: type,
          status: st,
          evidenceRefs: const ['e'],
          attributes: const {'workspaceId': 'w1'},
          createdAt: now));

  Future<void> fact(String id, String summary,
          {List<String> entities = const [],
          List<String> evidence = const ['ev1'],
          int daysAgo = 1,
          String type = 'note',
          Map<String, dynamic> meta = const {}}) =>
      c.facts.saveFact(Fact(
          factId: id,
          workspaceId: 'w1',
          factType: type,
          summary: summary,
          occurredAt: now.subtract(Duration(days: daysAgo)),
          candidateId: 'c',
          entityRefs: entities,
          evidenceRefs: evidence,
          metadata: meta,
          createdAt: now.subtract(Duration(days: daysAgo))));

  Future<InternalContextBundle> build(String q,
          {int budget = 4096,
          int maxNodes = 0,
          ExpansionConfig exp = const ExpansionConfig(),
          ContextFilters f = const ContextFilters(),
          DateTime? asOf,
          List<String> seeds = const []}) =>
      svc.buildContext(
          workspaceId: 'w1',
          query: q,
          tokenBudget: budget,
          maxNodes: maxNodes,
          expansion: exp,
          filters: f,
          asOf: asOf ?? now,
          seedEntityIds: seeds);

  setUp(() async {
    c = InMemoryStorageContainer();
    svc = ContextService(
        storage: c.context,
        factStorage: c.facts,
        entityStorage: c.entities,
        relationStorage: c.relations,
        candidateStorage: c.candidates);
    await c.entities.saveEntity(ent('alice', 'Alice Kim', aliases: ['Ali']));
    await c.entities.saveEntity(ent('bob', 'Bob Lee'));
    await c.entities.saveEntity(ent('carol', 'Carol Park'));
    await c.entities.saveEntity(ent('acme', 'Acme', type: 'organization'));
    await rel('r1', 'alice', 'bob');
    await rel('r2', 'bob', 'carol');
    await rel('r3', 'alice', 'acme', type: 'works_at');
  });

  group('targets and expansion', () {
    test(
        'the query names an entity by name or alias; its facts come in without a word match',
        () async {
      await fact('f-alice', 'Dinner on Friday', entities: ['alice']);
      await fact('f-other', 'Quarterly report due', entities: []);
      final b = await build('what did Ali do');
      expect(b.metadata['targets'], ['alice']);
      expect(b.facts.first.factId,
          'f-alice'); // graph relevance outranks the unrelated fact
    });

    test(
        'relevance decays by hop and by relation strength; hops limit the reach',
        () async {
      final bundle = ContextBuilder(
          facts: c.facts,
          context: c.context,
          entities: c.entities,
          relations: c.relations);
      final nodes = await bundle.expand(['alice'], const ExpansionConfig());
      expect(nodes['alice']!.relevance, 1.0);
      expect(nodes['bob']!.relevance, closeTo(0.7, 1e-9));
      expect(nodes['bob']!.hopDistance, 1);
      expect(nodes['carol']!.relevance, closeTo(0.49, 1e-9));
      expect(nodes['carol']!.path, ['alice', 'bob', 'carol']);
      expect(
          (await bundle.expand(['alice'], const ExpansionConfig(hops: 1)))
              .containsKey('carol'),
          isFalse);
      expect(
          (await bundle.expand(['alice'], const ExpansionConfig(hops: 0))).keys,
          ['alice']);
      // a proposed relation counts for less
      await rel('r4', 'alice', 'dan', st: RelationStatus.proposed);
      expect(
          (await bundle.expand(['alice'], const ExpansionConfig()))['dan']!
              .relevance,
          closeTo(0.7 * 0.6, 1e-9));
    });

    test(
        'minRelevance, direction, relation and entity type filters, per-hop cap',
        () async {
      final b = ContextBuilder(
          facts: c.facts,
          context: c.context,
          entities: c.entities,
          relations: c.relations);
      expect(
          (await b.expand(['alice'], const ExpansionConfig(minRelevance: 0.6)))
              .keys
              .toSet(),
          {'alice', 'bob', 'acme'}); // 0.7 passes, 0.49 does not
      expect(
          (await b.expand(['bob'],
                  const ExpansionConfig(direction: 'outgoing', hops: 1)))
              .keys
              .toSet(),
          {'bob', 'carol'});
      expect(
          (await b.expand(['bob'],
                  const ExpansionConfig(direction: 'incoming', hops: 1)))
              .keys
              .toSet(),
          {'bob', 'alice'});
      expect(
          (await b.expand(['alice'],
                  const ExpansionConfig(relationTypes: ['works_at'])))
              .keys
              .toSet(),
          {'alice', 'acme'});
      expect(
          (await b.expand(['alice'],
                  const ExpansionConfig(excludeRelationTypes: ['works_at'])))
              .keys
              .toSet(),
          {'alice', 'bob', 'carol'});
      expect(
          (await b.expand(['alice'],
                  const ExpansionConfig(entityTypes: ['organization'])))
              .keys
              .toSet(),
          {'alice', 'acme'});
      expect(
          (await b.expand(
                  ['alice'], const ExpansionConfig(maxNodesPerHop: 1, hops: 1)))
              .length,
          2);
    });

    test('facts of expanded entities are found; nearer entities rank higher',
        () async {
      await fact('f-alice', 'zzz one', entities: ['alice']);
      await fact('f-bob', 'zzz two', entities: ['bob']);
      await fact('f-carol', 'zzz three', entities: ['carol']);
      final b = await build('Alice Kim');
      expect(b.facts.map((f) => f.factId).take(3),
          ['f-alice', 'f-bob', 'f-carol']);
    });
  });

  group('filters, asOf, scoring', () {
    test('period, type, confidence', () async {
      await fact('old', 'budget note', daysAgo: 100);
      await fact('new', 'budget note', daysAgo: 2);
      await fact('typed', 'budget note', daysAgo: 2, type: 'expense');
      await fact('shaky', 'budget note', daysAgo: 2, meta: {'confidence': 0.3});
      expect(
          (await build('budget',
                  f: ContextFilters(
                      periodStart: now.subtract(const Duration(days: 30)))))
              .facts
              .map((f) => f.factId)
              .toSet(),
          {'new', 'typed', 'shaky'});
      expect(
          (await build('budget',
                  f: const ContextFilters(factTypes: ['expense'])))
              .facts
              .single
              .factId,
          'typed');
      expect(
          (await build('budget', f: const ContextFilters(minConfidence: 0.5)))
              .facts
              .map((f) => f.factId),
          isNot(contains('shaky')));
    });

    test(
        'asOf: later facts are not seen, and the bundle records asOf and policy version',
        () async {
      await fact('past', 'launch plan', daysAgo: 10);
      await fact('future', 'launch plan', daysAgo: 0);
      final b = await svc.buildContext(
          workspaceId: 'w1',
          query: 'launch plan',
          asOf: now.subtract(const Duration(days: 5)),
          policyVersion: '2.1.0');
      expect(b.facts.map((f) => f.factId), ['past']);
      expect(b.asOf, now.subtract(const Duration(days: 5)));
      expect(b.policyVersion, '2.1.0');
    });

    test(
        'the score weighs relevance, confidence, recency (a closer match wins; then newer)',
        () async {
      await fact('exact', 'tax filing deadline', daysAgo: 50);
      await fact('partial', 'tax', daysAgo: 1);
      await fact('stale', 'tax filing deadline', daysAgo: 300);
      final ids = (await build('tax filing deadline'))
          .facts
          .map((f) => f.factId)
          .toList();
      expect(ids.indexOf('exact'), lessThan(ids.indexOf('partial')));
      expect(ids.indexOf('exact'),
          lessThan(ids.indexOf('stale'))); // same words, newer first
    });
  });

  group('summaries first and the budget', () {
    test('an active summary goes in first and the facts it covers are left out',
        () async {
      await fact('f1', 'shipment delayed in port', daysAgo: 3);
      await fact('f2', 'shipment cleared customs', daysAgo: 2);
      await fact('f3', 'unrelated shipment bonus', daysAgo: 1);
      await c.context.saveSummaryNode(SummaryNode(
          summaryId: 's1',
          workspaceId: 'w1',
          summaryText: 'The shipment was delayed then cleared.',
          coversFactIds: const ['f1', 'f2'],
          asOf: now,
          policyVersion: '1',
          status: SummaryStatus.active,
          scope: const SummaryScope(scopeType: 'topic'),
          createdAt: now,
          updatedAt: now));
      final b = await build('shipment');
      expect(b.summaries.map((s) => s.summaryId), ['s1']);
      expect(b.facts.map((f) => f.factId), ['f3']);
      // a stale summary is not used
      await c.context.saveSummaryNode(SummaryNode(
          summaryId: 's2',
          workspaceId: 'w1',
          summaryText: 'old',
          coversFactIds: const ['f3'],
          asOf: now,
          policyVersion: '1',
          status: SummaryStatus.stale,
          scope: const SummaryScope(scopeType: 'topic'),
          createdAt: now,
          updatedAt: now));
      expect(
          (await build('shipment')).summaries.map((s) => s.summaryId), ['s1']);
    });

    test('budget cut: tokens and nodes; the best facts survive', () async {
      for (var i = 0; i < 10; i++) {
        await fact('f$i', 'invoice number $i for client', daysAgo: i + 1);
      }
      final small = await build('invoice client', budget: 25);
      expect(small.tokenEstimate, lessThanOrEqualTo(25));
      expect(small.facts.length, lessThan(10));
      expect(small.facts.first.factId, 'f0'); // the newest of equal matches
      final two = await build('invoice client', maxNodes: 2);
      expect(two.facts.length, 2);
      expect(two.metadata['budgetUsage']['nodesUsed'], 2);
      expect(two.budget.maxNodes, 2);
    });

    test(
        'the bundle passes the CB rules when saved through the checking stores',
        () async {
      final host = InMemoryStorageContainer();
      final rt = FactGraphRuntime.fromStorages(host, defaultWorkspaceId: 'w1');
      await host.facts.saveFact(Fact(
          factId: 'f',
          workspaceId: 'w1',
          factType: 'n',
          summary: 'hello world',
          occurredAt: now,
          candidateId: 'c',
          createdAt: now));
      final b = await rt.contextService
          .buildContext(workspaceId: 'w1', query: 'hello', tokenBudget: 50);
      expect(b.tokenEstimate, lessThanOrEqualTo(50));
    });
  });

  group('evidence and open questions', () {
    test('evidence refs are those of the included facts', () async {
      await fact('f1', 'alpha topic', evidence: ['ev1', 'ev2']);
      await fact('f2', 'alpha subject', evidence: ['ev2', 'ev3']);
      final b = await build('alpha');
      expect(b.evidenceRefs.toSet(), {'ev1', 'ev2', 'ev3'});
    });

    test(
        'unresolved candidates, conflicting claims and facts without evidence are open questions',
        () async {
      await fact('noev', 'gamma finding', evidence: const []);
      await c.candidates.saveCandidate(Candidate(
          candidateId: 'cand1',
          workspaceId: 'w1',
          objectType: 'note',
          confidence: 0.5,
          fields: {
            'text': CandidateField(value: 'gamma follow-up', confidence: 0.5)
          },
          createdAt: now,
          updatedAt: now));
      await c.context.saveClaim(VerifiableClaim(
          claimId: 'cl1',
          workspaceId: 'w1',
          statement: 'gamma finding was wrong',
          verificationStatus: ClaimStatus.conflicting,
          metadata: const {'conflictReason': 'x'},
          createdAt: now));
      final b = await build('gamma');
      final byType = {for (final q in b.openQuestions) q.questionType: q};
      expect(
          byType.keys.toSet(), {'unresolved', 'conflict', 'missingEvidence'});
      expect(byType['unresolved']!.relatedIds, ['cand1']);
      expect(byType['conflict']!.relatedIds.first, 'cl1');
      expect(byType['missingEvidence']!.relatedIds, ['noev']);
      expect(byType['unresolved']!.reasonCode, isNotNull);
    });
  });

  test('without entity or relation stores it is the plain word-ranked bundle',
      () async {
    final plain = ContextService(storage: c.context, factStorage: c.facts);
    await fact('f1', 'hello there world');
    final b =
        await plain.buildContext(workspaceId: 'w1', query: 'hello', asOf: now);
    expect(b.facts.single.factId, 'f1');
    expect(b.metadata['expandedEntities'], 0);
  });
}
