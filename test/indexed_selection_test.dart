// A context bundle asks the store indexes instead of reading the workspace:
// the term and entity indexes of facts, the name and mention indexes of
// entities, the (workspace, status) index of candidates and the status index
// of claims.

import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:mcp_fact_graph/src/ports/storage_port.dart';
import 'package:test/test.dart';

/// A fact store that counts the facts it hands out.
class _CountingFacts extends InMemoryFactStorage {
  int handedOut = 0;
  @override
  Future<List<Fact>> queryFacts(FactQuery query) async {
    final r = await super.queryFacts(query);
    handedOut += r.length;
    return r;
  }
}

/// A fact store that cannot narrow: it ignores entity ids, terms, order, limit
/// and offset, and gives back every fact the other filters allow.
class _Ignoring implements FactStoragePort {
  final InMemoryFactStorage _inner = InMemoryFactStorage();
  // Neither narrows a query nor counts terms: the builder reads the facts
  // once to find the common words, and the bundle is the same.
  @override
  Future<void> saveFact(Fact f) => _inner.saveFact(f);
  @override
  Future<Fact?> getFact(String id) => _inner.getFact(id);
  @override
  Future<List<Fact>> getFactsForEntity(String id) =>
      _inner.getFactsForEntity(id);
  @override
  Future<void> deleteFact(String id) => _inner.deleteFact(id);
  @override
  Future<List<Fact>> queryFacts(FactQuery q) => _inner.queryFacts(FactQuery(
      workspaceId: q.workspaceId,
      factType: q.factType,
      status: q.status,
      fromDate: q.fromDate,
      toDate: q.toDate,
      asOf: q.asOf,
      includeRetracted: q.includeRetracted));
}

class _PlainHost implements FactGraphStorages {
  final InMemoryStorageContainer _h = InMemoryStorageContainer();
  final _Ignoring _facts = _Ignoring();
  @override
  EvidenceStoragePort get evidence => _h.evidence;
  @override
  CandidateStoragePort get candidates => _h.candidates;
  @override
  EntityStoragePort get entities => _h.entities;
  @override
  FactStoragePort get facts => _facts;
  @override
  ViewStoragePort get views => _h.views;
  @override
  ContextStoragePort get context => _h.context;
  @override
  SkillOpsStoragePort get skillOps => _h.skillOps;
  @override
  RelationStoragePort get relations => _h.relations;
  @override
  RunStoragePort get runs => _h.runs;
  @override
  ArtifactStoragePort get artifacts => _h.artifacts;
  @override
  PolicyStoragePort get policies => _h.policies;
  @override
  ClassificationStoragePort get classifications => _h.classifications;
  @override
  AutomationStoragePort get automations => _h.automations;
  @override
  EdgeStoragePort get edges => _h.edges;
  @override
  FactClusterStoragePort get factClusters => _h.factClusters;
  @override
  ProfileStoragePort get profiles => _h.profiles;
}

class _NoIndexEntities implements EntityStoragePort {
  _NoIndexEntities(this._inner);
  final InMemoryEntityStorage _inner;
  @override
  Future<void> saveEntity(Entity e) => _inner.saveEntity(e);
  @override
  Future<Entity?> getEntity(String id) => _inner.getEntity(id);
  @override
  Future<List<Entity>> queryEntities(EntityQuery q) => _inner.queryEntities(q);
  @override
  Future<List<Entity>> findByName(String q) => _inner.findByName(q);
  @override
  Future<List<Entity>> getRelated(String id) => _inner.getRelated(id);
  @override
  Future<void> deleteEntity(String id) => _inner.deleteEntity(id);
}

void main() {
  final t0 = DateTime.utc(2026, 6, 1, 12);

  Fact fact(String id, String summary,
          {String ws = 'w1',
          String type = 'note',
          List<String> entities = const [],
          Map<String, dynamic> payload = const {},
          int day = 0}) =>
      Fact(
          factId: id,
          workspaceId: ws,
          factType: type,
          summary: summary,
          payload: payload,
          occurredAt: t0,
          candidateId: 'c',
          entityRefs: entities,
          status: FactStatus.confirmed,
          createdAt: t0.add(Duration(days: day)));

  Entity entity(String id, String name,
          {String ws = 'w1',
          List<String> aliases = const [],
          EntityStatus status = EntityStatus.active}) =>
      Entity(
          entityId: id,
          workspaceId: ws,
          type: 'person',
          canonicalName: name,
          aliases: aliases,
          status: status,
          createdAt: t0,
          updatedAt: t0);

  group('fact store', () {
    late InMemoryFactStorage facts;
    setUp(() => facts = InMemoryFactStorage());

    Future<List<String>> ids(FactQuery q) async =>
        [for (final f in await facts.queryFacts(q)) f.factId];

    test(
        'terms find the facts that have one, and follow an update and a delete',
        () async {
      await facts
          .saveFact(fact('a', 'lunch with Alice', payload: {'amount': 12000}));
      await facts.saveFact(fact('b', 'taxi home'));
      await facts.saveFact(fact('c', 'lunch at noon', ws: 'w2'));
      expect(await ids(const FactQuery(workspaceId: 'w1', anyTerms: {'lunch'})),
          ['a']);
      expect(
          await ids(
              const FactQuery(workspaceId: 'w1', anyTerms: {'12000', 'taxi'})),
          ['a', 'b']);
      expect(await ids(const FactQuery(anyTerms: {'lunch'})), ['a', 'c']);
      expect(
          await ids(const FactQuery(workspaceId: 'w1', anyTerms: <String>{})),
          isEmpty);
      await facts.saveFact(fact('a', 'dinner with Alice'));
      expect(await ids(const FactQuery(workspaceId: 'w1', anyTerms: {'lunch'})),
          isEmpty);
      expect(
          await ids(const FactQuery(workspaceId: 'w1', anyTerms: {'dinner'})),
          ['a']);
      await facts.deleteFact('a');
      expect(
          await ids(const FactQuery(workspaceId: 'w1', anyTerms: {'dinner'})),
          isEmpty);
    });

    test('terms combine with a type, an entity and a smaller workspace',
        () async {
      for (var i = 0; i < 6; i++) {
        await facts.saveFact(fact('n$i', 'kiwi $i',
            entities: [if (i.isEven) 'e1'], type: i < 3 ? 'note' : 'expense'));
      }
      await facts.saveFact(fact('other', 'kiwi', ws: 'w2'));
      expect(
          await ids(const FactQuery(
              workspaceId: 'w1', anyTerms: {'kiwi'}, factType: 'expense')),
          ['n3', 'n4', 'n5']);
      expect(
          await ids(const FactQuery(
              workspaceId: 'w1', anyTerms: {'kiwi'}, entityIds: ['e1'])),
          ['n0', 'n2', 'n4']);
      expect(await ids(const FactQuery(workspaceId: 'w2', anyTerms: {'kiwi'})),
          ['other']);
    });

    test('the number of shared terms per fact comes from the index', () async {
      await facts
          .saveFact(fact('a', 'lunch with Alice', payload: {'amount': 12000}));
      await facts.saveFact(fact('b', 'lunch at noon'));
      await facts.saveFact(fact('c', 'lunch', ws: 'w2'));
      expect(
          await facts
              .countSharedTerms({'lunch', 'alice', '12000'}, workspaceId: 'w1'),
          {'a': 3, 'b': 1});
      expect((await facts.countSharedTerms({'lunch'}))!.keys.toSet(),
          {'a', 'b', 'c'});
      final wrapped = ValidatingStorages(InMemoryStorageContainer());
      expect(await (wrapped.facts as FactTermIndex).countSharedTerms({'x'}),
          isEmpty);
      expect(
          await (ValidatingStorages(_PlainHost()).facts as FactTermIndex)
              .countSharedTerms({'x'}),
          isNull);
    });

    test(
        'newest first reads the latest recorded, with offset and every kind of narrowing',
        () async {
      for (var i = 0; i < 5; i++) {
        await facts.saveFact(fact('f$i', 'item $i',
            entities: [if (i != 2) 'e1'],
            type: i == 4 ? 'expense' : 'note',
            day: i));
      }
      await facts.saveFact(fact('x', 'elsewhere', ws: 'w2', day: 10));
      await facts.deleteFact('f3');
      expect(
          await ids(
              const FactQuery(workspaceId: 'w1', newestFirst: true, limit: 2)),
          ['f4', 'f2']);
      expect(
          await ids(const FactQuery(
              workspaceId: 'w1', newestFirst: true, limit: 2, offset: 1)),
          ['f2', 'f1']);
      expect(await ids(const FactQuery(workspaceId: 'w1', newestFirst: true)),
          ['f4', 'f2', 'f1', 'f0']);
      expect(
          await ids(const FactQuery(
              workspaceId: 'w1', newestFirst: true, entityIds: ['e1'])),
          ['f4', 'f1', 'f0']);
      expect(
          await ids(const FactQuery(
              workspaceId: 'w1', newestFirst: true, factType: 'expense')),
          ['f4']);
      expect(
          await ids(const FactQuery(newestFirst: true, limit: 2)), ['x', 'f4']);
      expect(await ids(const FactQuery(workspaceId: 'zz', newestFirst: true)),
          isEmpty);
    });

    test('a fact moved to another workspace is found there, newest first',
        () async {
      await facts.saveFact(fact('m', 'moving'));
      await facts.saveFact(fact('m', 'moving', ws: 'w2'));
      expect(await ids(const FactQuery(workspaceId: 'w2', newestFirst: true)),
          ['m']);
      expect(await ids(const FactQuery(workspaceId: 'w1')), isEmpty);
      facts.clear();
      expect(
          await ids(const FactQuery(
              workspaceId: 'w2', newestFirst: true, anyTerms: {'moving'})),
          isEmpty);
    });
  });

  group('entity store', () {
    late InMemoryEntityStorage entities;
    setUp(() => entities = InMemoryEntityStorage());

    Future<Set<String>> mentioned(String text, {String? ws = 'w1'}) async => {
          for (final e in await entities.findMentionedIn(text, workspaceId: ws))
            e.entityId
        };

    test('names and aliases are found inside a text, in any language',
        () async {
      await entities.saveEntity(entity('alice', 'Alice Kim', aliases: ['Ali']));
      await entities.saveEntity(entity('cs', '김철수'));
      await entities.saveEntity(entity('bob', 'Bob Lee'));
      await entities.saveEntity(entity('zed', 'Zed', ws: 'w2'));
      await entities.saveEntity(
          entity('merged', 'Old Name', status: EntityStatus.merged));
      await entities.saveEntity(
          entity('gone', 'Gone Name', status: EntityStatus.deleted));
      expect(await mentioned('What did Ali buy?'), {'alice'});
      expect(await mentioned('alice kim and bob lee met'), {'alice', 'bob'});
      expect(await mentioned('어제 김철수에게 전화했다'), {'cs'});
      expect(await mentioned('old name gone name zed'), isEmpty);
      expect(await mentioned('zed', ws: null), {'zed'});
      expect(await mentioned(''), isEmpty);
    });

    test('a changed or removed name is no longer found', () async {
      await entities.saveEntity(entity('a', 'Alpha', aliases: ['Al']));
      await entities.saveEntity(entity('b', 'Alpha'));
      await entities.saveEntity(entity('a', 'Beta'));
      expect(await mentioned('alpha'), {'b'});
      expect(await mentioned('beta'), {'a'});
      await entities.deleteEntity('b');
      expect(await mentioned('alpha'), isEmpty);
      entities.clear();
      expect(await mentioned('beta'), isEmpty);
    });

    test('a store without the index is scanned and gives the same answer',
        () async {
      final plain = InMemoryEntityStorage();
      await plain.saveEntity(entity('alice', 'Alice Kim', aliases: ['Ali']));
      await plain.saveEntity(
          entity('merged', 'Old Name', status: EntityStatus.merged));
      await plain.saveEntity(entity('blank', ' ', aliases: ['']));
      final scanned = await findEntitiesMentionedIn(
          _NoIndexEntities(plain), 'Ali and old name',
          workspaceId: 'w1');
      final indexed = await findEntitiesMentionedIn(plain, 'Ali and old name',
          workspaceId: 'w1');
      expect([for (final e in scanned) e.entityId], ['alice']);
      expect([for (final e in indexed) e.entityId], ['alice']);
    });
  });

  group('candidate and claim stores', () {
    test('candidates are found by several statuses and follow a change',
        () async {
      final store = InMemoryCandidateStorage();
      Candidate cand(String id, CandidateStatus st,
              {String ws = 'w1', double conf = 0.9, String type = 'note'}) =>
          Candidate(
              candidateId: id,
              workspaceId: ws,
              objectType: type,
              confidence: conf,
              status: st,
              createdAt: t0,
              updatedAt: t0);
      await store.saveCandidate(cand('a', CandidateStatus.open));
      await store
          .saveCandidate(cand('b', CandidateStatus.qualifying, conf: 0.2));
      await store.saveCandidate(cand('c', CandidateStatus.rejected));
      await store.saveCandidate(cand('d', CandidateStatus.open, ws: 'w2'));
      await store
          .saveCandidate(cand('e', CandidateStatus.open, type: 'expense'));
      Future<List<String>> q(CandidateQuery query) async =>
          [for (final c in await store.queryCandidates(query)) c.candidateId];
      expect(
          await q(const CandidateQuery(
              workspaceId: 'w1',
              statuses: {CandidateStatus.open, CandidateStatus.qualifying})),
          ['a', 'e', 'b']);
      expect(
          await q(const CandidateQuery(
              workspaceId: 'w1', status: CandidateStatus.open)),
          ['a', 'e']);
      expect(
          await q(const CandidateQuery(
              workspaceId: 'w1',
              status: CandidateStatus.open,
              statuses: {CandidateStatus.open, CandidateStatus.rejected})),
          ['a', 'e']);
      expect(
          await q(const CandidateQuery(
              workspaceId: 'w1',
              statuses: {CandidateStatus.open},
              candidateType: 'expense')),
          ['e']);
      expect(
          await q(const CandidateQuery(
              workspaceId: 'w1',
              statuses: {CandidateStatus.open, CandidateStatus.qualifying},
              minConfidence: 0.5,
              limit: 1,
              offset: 1)),
          ['e']);
      expect(await q(const CandidateQuery(statuses: {CandidateStatus.open})),
          ['a', 'd', 'e']);
      expect(
          await q(const CandidateQuery(
              workspaceId: 'w1',
              statuses: {CandidateStatus.open},
              needsReview: true)),
          isEmpty);
      await store.updateCandidateStatus('a', CandidateStatus.confirmed);
      await store.updateCandidateStatus('missing', CandidateStatus.confirmed);
      await store.saveCandidate(cand('e', CandidateStatus.open,
          type: 'expense')); // same status: keeps its place
      expect(
          await q(const CandidateQuery(
              workspaceId: 'w1', status: CandidateStatus.open)),
          ['e']);
      await store.deleteCandidate('e');
      await store.deleteCandidate('nope');
      expect(
          await q(const CandidateQuery(
              workspaceId: 'w1', status: CandidateStatus.open)),
          isEmpty);
      store.clear();
      expect(
          await q(const CandidateQuery(
              workspaceId: 'w1', status: CandidateStatus.confirmed)),
          isEmpty);
    });

    test('claims are found by status and follow a change', () async {
      final store = InMemoryContextStorage();
      VerifiableClaim claim(String id, ClaimStatus st) => VerifiableClaim(
          claimId: id,
          workspaceId: 'w1',
          statement: id,
          verificationStatus: st,
          createdAt: t0);
      await store.saveClaim(claim('a', ClaimStatus.pending));
      await store.saveClaim(claim('b', ClaimStatus.conflicting));
      await store.saveClaim(claim('a', ClaimStatus.conflicting));
      expect((await store.getPendingClaims()), isEmpty);
      final conflicting = await store.queryClaims(const ClaimQuery(
          workspaceId: 'w1', verificationStatus: ClaimStatus.conflicting));
      expect(conflicting.map((c) => c.claimId).toSet(), {'a', 'b'});
      expect(
          await store.queryClaims(
              const ClaimQuery(verificationStatus: ClaimStatus.disputed)),
          isEmpty);
      store.clear();
      expect(
          await store.queryClaims(
              const ClaimQuery(verificationStatus: ClaimStatus.conflicting)),
          isEmpty);
    });
  });

  group('the bundle', () {
    late _CountingFacts facts;
    late InMemoryStorageContainer c;
    late ContextService svc;

    ContextService service(
            {Future<double> Function(String, Fact)? scorer,
            int scorerWindow = 200}) =>
        ContextService(
            storage: c.context,
            factStorage: facts,
            entityStorage: c.entities,
            relationStorage: c.relations,
            candidateStorage: c.candidates,
            relevanceScorer: scorer,
            scorerWindow: scorerWindow);

    Future<InternalContextBundle> build(ContextService s, String q,
            {ContextFilters f = const ContextFilters()}) =>
        s.buildContext(
            workspaceId: 'w1',
            query: q,
            tokenBudget: 100000,
            asOf: t0.add(const Duration(days: 400)),
            filters: f);

    setUp(() async {
      facts = _CountingFacts();
      c = InMemoryStorageContainer();
      svc = service();
      await c.entities.saveEntity(entity('alice', 'Alice Kim'));
      for (var i = 0; i < 300; i++) {
        await facts
            .saveFact(fact('bulk$i', 'routine entry number $i', day: i % 300));
      }
      await facts.saveFact(
          fact('lunch', 'lunch with Alice', entities: ['alice'], day: 1));
      await facts.saveFact(fact('kiwi', 'bought kiwi at the market', day: 2));
    });

    test('a query reads the facts it concerns, not the workspace', () async {
      facts.handedOut = 0;
      final b = await build(svc, 'what did Alice Kim buy, any kiwi?');
      expect(b.facts.map((f) => f.factId), containsAll(['lunch', 'kiwi']));
      expect(facts.handedOut, lessThan(60)); // 302 facts are stored
    });

    test(
        'filling up to the minimum takes the latest recorded facts that pass the filters',
        () async {
      final b = await build(svc, 'zzz nothing matches',
          f: ContextFilters(
              excludeFactTypes: const ['expense'],
              include: (f) => f.factId != 'kiwi'));
      expect(b.facts, hasLength(5));
      expect(b.facts.map((f) => f.factId), isNot(contains('kiwi')));
    });

    test('filling up pages through facts that the filters refuse', () async {
      for (var i = 0; i < 80; i++) {
        await facts
            .saveFact(fact('late$i', 'late $i', type: 'expense', day: 310 + i));
      }
      final b = await build(svc, 'zzz nothing matches',
          f: const ContextFilters(excludeFactTypes: ['expense']));
      expect(b.facts, hasLength(5));
      expect(b.facts.every((f) => f.factType == 'note'), isTrue);
    });

    test('fewer facts than the minimum end the filling up', () async {
      facts = _CountingFacts();
      await facts.saveFact(fact('only', 'the only fact'));
      expect(
          (await build(service(), 'zzz')).facts.map((f) => f.factId), ['only']);
    });

    test('a host scorer ranks the graph, word and recent facts', () async {
      final seen = <String>[];
      final scorer = service(
          scorerWindow: 10,
          scorer: (q, f) async {
            seen.add(f.factId);
            return f.factId == 'bulk299' ? 1.0 : 0.0;
          });
      final b = await build(scorer, 'paraphrase of nothing');
      expect(b.facts.map((f) => f.factId), contains('bulk299'));
      expect(seen.length, lessThan(30));
    });

    test(
        'open questions come from the open candidates and the claims in conflict',
        () async {
      await c.candidates.saveCandidate(Candidate(
          candidateId: 'open1',
          workspaceId: 'w1',
          objectType: 'note',
          confidence: 0.5,
          fields: {
            't': CandidateField(value: 'kiwi purchase', confidence: 0.5)
          },
          createdAt: t0,
          updatedAt: t0));
      await c.context.saveClaim(VerifiableClaim(
          claimId: 'cl',
          workspaceId: 'w1',
          statement: 'kiwi purchase happened',
          verificationStatus: ClaimStatus.disputed,
          createdAt: t0));
      final b = await build(svc, 'kiwi purchase');
      expect(b.openQuestions.map((q) => q.questionType),
          containsAll(['unresolved', 'conflict']));
    });

    test('prioritizing by entities reads the facts of those entities',
        () async {
      facts.handedOut = 0;
      final r = await ContextBuilder(
              facts: facts,
              context: c.context,
              entities: c.entities,
              relations: c.relations)
          .prioritize(
              workspaceId: 'w1',
              entityIds: ['alice'],
              asOf: t0.add(const Duration(days: 400)));
      expect(r.nodes.map((n) => n.nodeId), ['lunch']);
      expect(facts.handedOut, 1);
    });
  });

  group('the same bundle whatever the store can narrow', () {
    test(
        'an indexed store and one that cannot narrow give the same facts, also when nothing is touched',
        () async {
      final indexed = InMemoryFactStorage();
      final plain = _Ignoring();
      final c = InMemoryStorageContainer();
      await c.entities.saveEntity(entity('alice', 'Alice Kim'));
      for (var i = 0; i < 130; i++) {
        final f = fact('n$i', 'entry $i',
            type: i % 7 == 0 ? 'expense' : 'note',
            entities: [if (i % 5 == 0) 'alice'],
            day: i % 40); // many equal times
        await indexed.saveFact(f);
        await plain.saveFact(f);
      }
      await indexed.saveFact(fact('kiwi', 'bought kiwi', day: 3));
      await plain.saveFact(fact('kiwi', 'bought kiwi', day: 3));
      ContextService svc(FactStoragePort facts) => ContextService(
          storage: InMemoryContextStorage(),
          factStorage: facts,
          entityStorage: c.entities,
          relationStorage: c.relations);
      for (final query in [
        'nothing known here',
        'what about Alice Kim',
        'kiwi',
        'alice kiwi entry'
      ]) {
        for (final filters in [
          const ContextFilters(),
          const ContextFilters(excludeFactTypes: ['note'])
        ]) {
          final a = await svc(indexed).buildContext(
              workspaceId: 'w1',
              query: query,
              tokenBudget: 100000,
              asOf: t0.add(const Duration(days: 400)),
              filters: filters);
          final b = await svc(plain).buildContext(
              workspaceId: 'w1',
              query: query,
              tokenBudget: 100000,
              asOf: t0.add(const Duration(days: 400)),
              filters: filters);
          expect(a.facts.map((f) => f.factId).toList(),
              b.facts.map((f) => f.factId).toList(),
              reason: '$query / ${filters.excludeFactTypes}');
        }
      }
    });

    test(
        'a store that cannot narrow does not make the filling up loop when every fact is refused',
        () async {
      final plain = _Ignoring();
      for (var i = 0; i < 120; i++) {
        await plain.saveFact(fact('e$i', 'entry $i', type: 'expense'));
      }
      final s =
          ContextService(storage: InMemoryContextStorage(), factStorage: plain);
      final b = await s.buildContext(
          workspaceId: 'w1',
          query: 'zzz',
          filters: const ContextFilters(excludeFactTypes: ['expense']),
          asOf: t0.add(const Duration(days: 1)));
      expect(b.facts, isEmpty);
    });
  });
}
