// The reads that used to go through a whole workspace now ask an index, and
// the answers are the ones a full read gave: retrieval, the response gate,
// fact search, the claim queue, evidence back-references, the mining trigger,
// fragment lookup, claim linking; the in-memory edge and relation stores are
// indexed; mentions stop at word boundaries; numbers are read in one
// spelling; the anchored rule needs negation to agree; merges and corrections
// are atomic; the checking stores read a record once per write.

import 'package:mcp_bundle/mcp_bundle.dart' as bundle;
import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:mcp_fact_graph/src/ports/storage_port.dart';
import 'package:test/test.dart';

/// A fact store that counts the facts it hands out and the reads it serves.
class _CountingFacts extends InMemoryFactStorage {
  int handedOut = 0, gets = 0;
  final queries = <FactQuery>[];
  @override
  Future<List<Fact>> queryFacts(FactQuery query) async {
    queries.add(query);
    final r = await super.queryFacts(query);
    handedOut += r.length;
    return r;
  }

  @override
  Future<Fact?> getFact(String id) {
    gets++;
    return super.getFact(id);
  }
}

/// A fact store without the term and evidence indexes: it ignores `anyTerms`
/// and `evidenceIds` and gives back every fact the other filters allow.
class _Ignoring implements FactStoragePort {
  final InMemoryFactStorage _inner = InMemoryFactStorage();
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
      entityIds: q.entityIds,
      newestFirst: q.newestFirst,
      limit: q.limit,
      offset: q.offset,
      asOf: q.asOf,
      includeRetracted: q.includeRetracted));
}

class _CountingEntities extends InMemoryEntityStorage {
  int gets = 0;
  @override
  Future<Entity?> getEntity(String id) {
    gets++;
    return super.getEntity(id);
  }
}

class _CountingContext extends InMemoryContextStorage {
  final claimQueries = <ClaimQuery>[];
  @override
  Future<List<VerifiableClaim>> queryClaims(ClaimQuery q) {
    claimQueries.add(q);
    return super.queryClaims(q);
  }
}

/// A relation store whose second save fails, to break a merge half way.
class _FailingRelations extends InMemoryRelationStorage {
  int saves = 0;
  @override
  Future<void> saveRelation(Relation r) async {
    if (++saves == 3) throw StateError('relation store down');
    await super.saveRelation(r);
  }
}

class _Host implements FactGraphStorages {
  _Host(
      {FactStoragePort? facts,
      EntityStoragePort? entities,
      RelationStoragePort? relations})
      : _facts = facts,
        _entities = entities,
        _relations = relations;
  final InMemoryStorageContainer _h = InMemoryStorageContainer();
  final FactStoragePort? _facts;
  final EntityStoragePort? _entities;
  final RelationStoragePort? _relations;
  @override
  EvidenceStoragePort get evidence => _h.evidence;
  @override
  CandidateStoragePort get candidates => _h.candidates;
  @override
  EntityStoragePort get entities => _entities ?? _h.entities;
  @override
  FactStoragePort get facts => _facts ?? _h.facts;
  @override
  ViewStoragePort get views => _h.views;
  @override
  ContextStoragePort get context => _h.context;
  @override
  SkillOpsStoragePort get skillOps => _h.skillOps;
  @override
  RelationStoragePort get relations => _relations ?? _h.relations;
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

void main() {
  final t0 = DateTime.utc(2026, 6, 1, 12);

  Fact fact(String id, String summary,
          {String ws = 'w1',
          String type = 'note',
          List<String> entities = const [],
          List<String> evidence = const [],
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
          evidenceRefs: evidence,
          status: FactStatus.confirmed,
          createdAt: t0.add(Duration(days: day)));

  Entity entity(String id, String name,
          {String ws = 'w1', List<String> aliases = const []}) =>
      Entity(
          entityId: id,
          workspaceId: ws,
          type: 'person',
          canonicalName: name,
          aliases: aliases,
          createdAt: t0,
          updatedAt: t0);

  group('retrieval port', () {
    late _CountingFacts facts;
    late InMemoryStorageContainer c;
    FactGraphService service(FactStoragePort store) => FactGraphService(
        candidateStorage: c.candidates,
        entityStorage: c.entities,
        factStorage: store,
        viewStorage: c.views);

    setUp(() async {
      facts = _CountingFacts();
      c = InMemoryStorageContainer();
      for (var i = 0; i < 200; i++) {
        await facts.saveFact(fact('bulk$i', 'routine entry $i', day: i));
      }
      await facts.saveFact(fact('kiwi', 'bought kiwi', day: 1));
      await facts.saveFact(
          fact('vendor', 'lunch', payload: {'vendor': 'Kiwi Cafe'}, day: 2));
    });

    test('asks the term index and reads only facts that share a term',
        () async {
      final port = RetrievalPortAdapter(
          factGraphService: service(facts), defaultWorkspaceId: 'w1');
      facts.handedOut = 0;
      final r = await port.queryKnowledge('kiwi');
      expect(r.passages.map((p) => p.id).toSet(), {'kiwi', 'vendor'});
      expect(facts.handedOut, 2);
      expect(r.passages.first.content.toLowerCase(), contains('kiwi'));
    });

    test('a store that cannot narrow gives the same passages', () async {
      final plain = _Ignoring();
      for (final f in await facts.queryFacts(const FactQuery())) {
        await plain.saveFact(f);
      }
      for (final q in ['kiwi', 'routine entry 7', 'nothing here', 'cafe']) {
        final a = await RetrievalPortAdapter(
                factGraphService: service(facts), defaultWorkspaceId: 'w1')
            .queryKnowledge(q);
        final b = await RetrievalPortAdapter(
                factGraphService: service(plain), defaultWorkspaceId: 'w1')
            .queryKnowledge(q, filters: {'workspaceId': 'w1'});
        expect([
          for (final p in a.passages) (p.id, p.score)
        ], [
          for (final p in b.passages) (p.id, p.score)
        ], reason: q);
      }
    });

    test('a minimum score of zero reads the workspace, as documented',
        () async {
      final port = RetrievalPortAdapter(
          factGraphService: service(facts),
          defaultWorkspaceId: 'w1',
          minScore: 0);
      facts.handedOut = 0;
      final r = await port.queryKnowledge('kiwi', maxResults: 5);
      expect(r.passages, hasLength(5));
      expect(facts.handedOut, 202);
    });
  });

  group('response gate', () {
    late _CountingFacts facts;
    late InMemoryStorageContainer c;
    ResponseValidationService gate({ResponsePolicy? policy}) =>
        ResponseValidationService(
            facts: facts,
            context: c.context,
            policy: policy ?? const ResponsePolicy.multilingual(),
            clock: () => DateTime.utc(2026, 7));

    setUp(() async {
      facts = _CountingFacts();
      c = InMemoryStorageContainer();
      for (var i = 0; i < 100; i++) {
        await facts.saveFact(fact('bulk$i', 'routine entry $i'));
      }
      await facts.saveFact(fact('ko', '법무 검토 결과는 11월 8일까지 공유하기로 함'));
      await facts.saveFact(fact('inv', 'Invoice 7 is paid'));
      await facts.saveFact(fact('big', 'Budget is 1,000 dollars'));
    });

    test('reads the facts that share a term with the claims, not the workspace',
        () async {
      facts.handedOut = 0;
      final v = await gate().validate(
          workspaceId: 'w1', responseText: 'Invoice 7 is paid in full.');
      expect(
          v.extractedClaims.single.verificationStatus, ClaimStatus.supported);
      expect(facts.handedOut, lessThan(10));
    });

    test('an answer with no claims reads nothing', () async {
      facts.handedOut = 0;
      final v = await gate()
          .validate(workspaceId: 'w1', responseText: 'Here is what I found:');
      expect(v.extractedClaims, isEmpty);
      expect(facts.handedOut, 0);
      expect(facts.queries, isEmpty);
    });

    test('a store that cannot narrow gives the same verdicts', () async {
      final plain = _Ignoring();
      for (final f in await facts.queryFacts(const FactQuery())) {
        await plain.saveFact(f);
      }
      for (final text in [
        'Invoice 7 is paid in full. The budget is 1000 dollars.',
        '법무 검토 결과는 11월 08일까지 공유하기로 되어 있습니다.',
        'Invoice 9 is paid. Nothing else is known.',
      ]) {
        final a = await gate().validate(workspaceId: 'w1', responseText: text);
        final b = await ResponseValidationService(
                facts: plain,
                context: c.context,
                clock: () => DateTime.utc(2026, 7))
            .validate(workspaceId: 'w1', responseText: text);
        expect([
          for (final cl in a.extractedClaims) cl.verificationStatus
        ], [
          for (final cl in b.extractedClaims) cl.verificationStatus
        ], reason: text);
        expect(a.sanitizedResponse, b.sanitizedResponse);
      }
    });

    test('numbers are read in one spelling: 08 is 8, 1,000 is 1000', () async {
      final v1 = await gate().validate(
          workspaceId: 'w1',
          responseText: '법무 검토 결과는 11월 08일까지 공유하기로 되어 있습니다.');
      expect(
          v1.extractedClaims.single.verificationStatus, ClaimStatus.supported);
      final v2 = await gate().validate(
          workspaceId: 'w1', responseText: 'The budget is 1000 dollars today.');
      expect(
          v2.extractedClaims.single.verificationStatus, ClaimStatus.supported);
      expect(TextTerms.normalizeNumber('007.050'), '7.050');
      expect(TextTerms.normalizeNumber('0'), '0');
      expect(TextTerms.numbersOf('on 2026-11-07 at 09:05'),
          {'2026', '11', '7', '9', '5'});
    });

    test('the anchored rule needs the claim and the fact to agree on negation',
        () async {
      // Half the words are shared: only the anchored rule could support it.
      const claim = 'Invoice 7 is not paid, the vendor says.';
      final v = await gate().validate(workspaceId: 'w1', responseText: claim);
      expect(v.extractedClaims.single.verificationStatus,
          isNot(ClaimStatus.supported));
      const policy = ResponsePolicy(negationMarkers: []);
      final loose = await gate(policy: policy)
          .validate(workspaceId: 'w1', responseText: claim);
      expect(loose.extractedClaims.single.verificationStatus,
          ClaimStatus.supported);
      await facts.saveFact(fact('neg', 'Invoice 8 is not paid'));
      final both = await gate().validate(
          workspaceId: 'w1',
          responseText: 'Invoice 8 is not paid, says the vendor on Monday.');
      expect(both.extractedClaims.single.verificationStatus,
          ClaimStatus.supported);
    });

    test('a bundle limits the check to its facts, read by id', () async {
      final bundle = await ContextService(
              storage: c.context,
              factStorage: facts,
              clock: ManualClock(DateTime.utc(2026, 7)))
          .buildContext(workspaceId: 'w1', query: 'invoice');
      facts.handedOut = 0;
      facts.gets = 0;
      final v = await gate().validate(
          workspaceId: 'w1',
          responseText: 'Invoice 7 is paid in full.',
          onlyFactIds: {for (final f in bundle.facts) f.factId});
      expect(
          v.extractedClaims.single.verificationStatus, ClaimStatus.supported);
      expect(facts.handedOut, 0);
      expect(facts.gets, bundle.facts.length);
    });
  });

  group('fact search', () {
    test('ranks from the term index and the same without it', () async {
      final c = InMemoryStorageContainer();
      final plain = _Ignoring();
      for (final f in [
        fact('a', 'pilot schedule fixed'),
        fact('b', 'pilot schedule fixed budget', day: 1),
        fact('c', 'pilot only', day: 2),
        fact('d', 'other things', day: 3),
      ]) {
        await c.facts.saveFact(f);
        await plain.saveFact(f);
      }
      FactGraphService svc(FactStoragePort s) => FactGraphService(
          candidateStorage: c.candidates,
          entityStorage: c.entities,
          factStorage: s,
          viewStorage: c.views);
      final a = await svc(c.facts)
          .searchFacts(workspaceId: 'w1', query: 'pilot schedule fixed');
      final b = await svc(plain)
          .searchFacts(workspaceId: 'w1', query: 'pilot schedule fixed');
      expect(a.map((f) => f.factId), ['b', 'a', 'c']);
      expect(b.map((f) => f.factId), ['b', 'a', 'c']);
      expect(await svc(plain).countSharedTerms({'pilot'}), isNull);
    });
  });

  group('edge and relation stores', () {
    test('edges are found by source, target and workspace from indexes',
        () async {
      final s = InMemoryEdgeStorage();
      FactEdge e(String id, String from, String to,
              [EdgeType t = EdgeType.supports]) =>
          FactEdge(id: id, type: t, sourceId: from, targetId: to);
      await s.saveEdge(e('1', 'a', 'b'), workspaceId: 'w1');
      await s.saveEdge(e('2', 'a', 'c', EdgeType.derivedFrom),
          workspaceId: 'w2');
      await s.saveEdge(e('3', 'c', 'b'), workspaceId: 'w1');
      expect(
          (await s.queryEdges(const EdgeQuery(sourceId: 'a'))).map((x) => x.id),
          ['1', '2']);
      expect(
          (await s.queryEdges(const EdgeQuery(targetId: 'b'))).map((x) => x.id),
          ['1', '3']);
      expect(
          (await s.queryEdges(const EdgeQuery(workspaceId: 'w2')))
              .map((x) => x.id),
          ['2']);
      expect(
          (await s.queryEdges(const EdgeQuery(
                  type: EdgeType.supports, sourceId: 'a', targetId: 'b')))
              .map((x) => x.id),
          ['1']);
      expect((await s.queryEdges(const EdgeQuery())).length, 3);
      expect((await s.edgesOf('b')).map((x) => x.id), ['1', '3']);
      // A re-saved edge with other ends leaves its old index entries.
      await s.saveEdge(e('1', 'z', 'b'));
      expect(
          (await s.queryEdges(const EdgeQuery(sourceId: 'a'))).map((x) => x.id),
          ['2']);
      expect(
          (await s.queryEdges(const EdgeQuery(workspaceId: 'w1')))
              .map((x) => x.id),
          ['1', '3']);
      await s.deleteEdge('1');
      await s.deleteEdge('missing');
      expect((await s.edgesOf('b')).map((x) => x.id), ['3']);
      expect((await s.queryEdges(const EdgeQuery(sourceId: 'z'))), isEmpty);
    });

    test('relations of an entity come from the index and follow changes',
        () async {
      final s = InMemoryRelationStorage();
      Relation r(String id, String from, String to) => Relation(
          relationId: id,
          fromEntityId: from,
          toEntityId: to,
          relationType: 'knows',
          workspaceId: 'w1',
          createdAt: t0);
      await s.saveRelation(r('1', 'a', 'b'));
      await s.saveRelation(r('2', 'b', 'c'));
      await s.saveRelation(r('3', 'a', 'a'));
      expect((await s.getRelationsForEntity('a')).map((x) => x.relationId),
          unorderedEquals(['1', '3']));
      await s.saveRelation(r('1', 'c', 'd'));
      expect(
          (await s.getRelationsForEntity('a')).map((x) => x.relationId), ['3']);
      expect(
          (await s.getRelationsForEntity('d')).map((x) => x.relationId), ['1']);
      await s.deleteRelation('3');
      await s.deleteRelation('missing');
      expect(await s.getRelationsForEntity('a'), isEmpty);
      s.clear();
      expect(await s.getRelationsForEntity('d'), isEmpty);
    });
  });

  group('fragments and evidence back-references', () {
    test('a fragment is found by id, follows a move and a delete', () async {
      final s = InMemoryEvidenceStorage();
      Fragment f(String id, String ev) => Fragment(
          fragmentId: id,
          workspaceId: 'w1',
          evidenceId: ev,
          confidence: 1,
          createdAt: t0);
      Evidence ev(String id) => Evidence(
          evidenceId: id,
          workspaceId: 'w1',
          sourceType: EvidenceSourceType.text,
          content: 'c',
          contentHash: 'h',
          source: const SourceInfo(name: 's'),
          createdAt: t0,
          ingestedAt: t0);
      await s.saveEvidence(ev('e1'));
      await s.saveEvidence(ev('e2'));
      await s.saveFragments([f('x', 'e1')]);
      expect((await s.getFragment('x'))!.evidenceId, 'e1');
      expect(await findFragmentById(s, 'x', workspaceId: 'w1'), isNotNull);
      expect(await findFragmentById(s, 'x', workspaceId: 'other'), isNull);
      await s.saveFragments([f('x', 'e2')]);
      expect((await s.getFragment('x'))!.evidenceId, 'e2');
      expect(await s.getFragments('e1'), isEmpty);
      await s.deleteEvidence('e2');
      expect(await s.getFragment('x'), isNull);
      expect(await s.getFragment('nope'), isNull);
      s.clear();
    });

    test('a store without the lookup is read through the evidence', () async {
      final c = InMemoryStorageContainer();
      final rt = FactGraphRuntime.fromStorages(c, defaultWorkspaceId: 'w1');
      final e = await rt.evidenceService.ingestEvidence(IngestionInput(
          workspaceId: 'w1',
          sourceType: EvidenceSourceType.text,
          sourceId: 's',
          content: 'total 12'));
      final frag = await rt.evidenceService.addFragment(e.evidenceId, {'k': 1});
      // The checking store forwards nothing of the lookup: scanned.
      expect(rt.evidenceStorage is FragmentLookup, isFalse);
      final found = await findFragmentById(rt.evidenceStorage, frag.fragmentId,
          workspaceId: 'w1');
      expect(found!.fragmentId, frag.fragmentId);
      expect(await findFragmentById(rt.evidenceStorage, 'nope'), isNull);
    });

    test('facts citing evidence come from the evidence index', () async {
      final s = _CountingFacts();
      for (var i = 0; i < 50; i++) {
        await s.saveFact(fact('f$i', 'x', evidence: ['ev${i % 5}']));
      }
      s.handedOut = 0;
      final got = await s
          .queryFacts(const FactQuery(workspaceId: 'w1', evidenceIds: ['ev1']));
      expect(got.length, 10);
      expect(got.every((f) => f.evidenceRefs.contains('ev1')), isTrue);
      await s.saveFact(fact('f1', 'x', evidence: ['ev9']));
      expect((await s.queryFacts(const FactQuery(evidenceIds: ['ev1']))).length,
          9);
      await s.deleteFact('f6');
      expect((await s.queryFacts(const FactQuery(evidenceIds: ['ev1']))).length,
          8);
      expect(
          await s.queryFacts(const FactQuery(evidenceIds: [])), hasLength(49));
    });
  });

  group('mentions', () {
    test(
        'a name inside a longer word is not a mention, in the index and the scan',
        () async {
      final indexed = InMemoryEntityStorage();
      await indexed.saveEntity(entity('lee', 'Lee'));
      await indexed.saveEntity(entity('cs', '김철수'));
      await indexed.saveEntity(entity('al', 'Alice Kim', aliases: ['Al']));
      Future<Set<String>> found(EntityStoragePort s, String text) async => {
            for (final e
                in await findEntitiesMentionedIn(s, text, workspaceId: 'w1'))
              e.entityId
          };
      final plain = _PlainEntities(indexed);
      for (final (text, want) in [
        ('the fleet sailed', <String>{}),
        ('Lee, the captain', {'lee'}),
        ('lee', {'lee'}),
        ('always on time', <String>{}),
        ('Al is here', {'al'}),
        ('어제 김철수에게 전화했다', {'cs'}),
        ('', <String>{}),
      ]) {
        expect(await found(indexed, text), want, reason: 'index: $text');
        expect(await found(plain, text), want, reason: 'scan: $text');
      }
      expect(nameOccursIn('abc', ''), isFalse);
    });
  });

  group('budget and filling', () {
    test('a Korean character counts as a token', () {
      expect(TextTerms.estimateTokens('abcd'), 1);
      expect(TextTerms.estimateTokens('법무 검토'), 4 + 1);
      expect(ContextBuilder.estimateTokens('日本語'), 3);
    });

    test('filling up with one fact type asks the type index', () async {
      final facts = _CountingFacts();
      final c = InMemoryStorageContainer();
      for (var i = 0; i < 120; i++) {
        await facts.saveFact(fact('n$i', 'entry $i',
            type: i % 10 == 0 ? 'expense' : 'note', day: i));
      }
      final svc = ContextService(storage: c.context, factStorage: facts);
      facts.handedOut = 0;
      final b = await svc.buildContext(
          workspaceId: 'w1',
          query: 'zzz',
          asOf: t0.add(const Duration(days: 400)),
          filters: const ContextFilters(factTypes: ['expense']));
      expect(b.facts, hasLength(5));
      expect(b.facts.every((f) => f.factType == 'expense'), isTrue);
      expect(facts.handedOut, lessThan(60));
      final excluded = await svc.buildContext(
          workspaceId: 'w1',
          query: 'zzz',
          asOf: t0.add(const Duration(days: 400)),
          filters: const ContextFilters(
              factTypes: ['expense'], excludeFactTypes: ['expense']));
      expect(excluded.facts, isEmpty);
    });
  });

  group('queues and triggers', () {
    test('the claim queue reads claims by status', () async {
      final c = InMemoryStorageContainer();
      final context = _CountingContext();
      final ctx = ContextService(storage: context, factStorage: c.facts);
      final queue = ClaimValidationQueue(storage: context, context: ctx);
      for (var i = 0; i < 3; i++) {
        await context.saveClaim(VerifiableClaim(
            claimId: 'c$i',
            workspaceId: 'w1',
            statement: 'claim $i',
            createdAt: t0));
        await queue.enqueue('c$i');
      }
      context.claimQueries.clear();
      expect(await queue.dequeue('w1'), isNotNull);
      expect(await queue.peek('w1'), hasLength(2));
      expect(await queue.recheckDeferred('w1'), isEmpty);
      expect(await queue.escalateOverdue('w1'), isEmpty);
      expect((await queue.report('w1'))['totalPending'], 2);
      expect(context.claimQueries.every((q) => q.verificationStatus != null),
          isTrue);
    });

    test('the mining trigger reads at most the threshold of facts', () async {
      final facts = _CountingFacts();
      for (var i = 0; i < 300; i++) {
        await facts.saveFact(fact('f$i', 'x', day: i));
      }
      final trigger = PatternMiningTrigger(
          facts: facts,
          scheduled: const Duration(days: 10000),
          clock: () => t0.add(const Duration(days: 300)));
      trigger.restore('w1', t0.add(const Duration(days: 150)));
      facts.handedOut = 0;
      expect(await trigger.due('w1'), 'factThreshold');
      expect(facts.handedOut, 100);
      trigger.restore('w1', t0.add(const Duration(days: 299, hours: 1)));
      expect(await trigger.due('w1'), isNull);
    });
  });

  group('atomic merge and correction', () {
    test(
        'a merge that fails half way leaves the entities, facts and relations as they were',
        () async {
      final relations = _FailingRelations();
      final host = _Host(relations: relations);
      final rt = FactGraphRuntime.fromStorages(host,
          defaultWorkspaceId: 'w1',
          integrity: const IntegrityConfig(onWrite: IntegrityMode.disabled));
      final a = await rt.factGraphService
          .resolveOrCreateEntity(workspaceId: 'w1', name: 'A');
      final b = await rt.factGraphService
          .resolveOrCreateEntity(workspaceId: 'w1', name: 'B');
      await host.facts.saveFact(fact('fa', 'about b', entities: [b.entityId]));
      await relations.saveRelation(Relation(
          relationId: 'r1',
          fromEntityId: b.entityId,
          toEntityId: 'x',
          relationType: 'knows',
          workspaceId: 'w1',
          createdAt: t0));
      await relations.saveRelation(Relation(
          relationId: 'r2',
          fromEntityId: 'y',
          toEntityId: b.entityId,
          relationType: 'knows',
          workspaceId: 'w1',
          createdAt: t0));
      await expectLater(
          rt.factGraphService
              .mergeEntities(survivingId: a.entityId, absorbedId: b.entityId),
          throwsStateError);
      expect((await host.entities.getEntity(b.entityId))!.status,
          EntityStatus.active);
      expect((await host.entities.getEntity(a.entityId))!.aliases, isEmpty);
      expect((await host.facts.getFact('fa'))!.entityRefs, [b.entityId]);
      expect((await relations.getRelationsForEntity(b.entityId)).length, 2);
      expect((await relations.getRelationsForEntity(a.entityId)), isEmpty);
    });

    test('a correction that fails leaves the old fact current', () async {
      final c = InMemoryStorageContainer();
      final failing = _FailOnSecondSave(c.facts);
      final svc = FactGraphService(
          candidateStorage: c.candidates,
          entityStorage: c.entities,
          factStorage: failing,
          viewStorage: c.views);
      await c.facts.saveFact(fact('old', 'amount 10', payload: {'amount': 10}));
      await expectLater(
          svc.applyFactCorrection('old', {'amount': 12}), throwsStateError);
      final old = (await c.facts.getFact('old'))!;
      expect(old.isRetracted, isFalse);
      expect(old.status, FactStatus.confirmed);
      expect(
          (await c.facts.queryFacts(const FactQuery(workspaceId: 'w1')))
              .map((f) => f.factId),
          ['old']);
      // Two saves were counted; the next correction's second save fails.
      failing.failAt = 4;
      await c.facts
          .saveFact(fact('fresh', 'amount 12', payload: {'amount': 12}));
      await expectLater(
          svc.correctFact(factId: 'old', newFactId: 'fresh'), throwsStateError);
      expect((await c.facts.getFact('fresh'))!.supersedes, isNull);
      expect((await c.facts.getFact('old'))!.isRetracted, isFalse);
    });
  });

  group('checking stores', () {
    test(
        'a write reads the record once; entity writes are captured only for a recorder',
        () async {
      final entities = _CountingEntities();
      final facts = _CountingFacts();
      final host = _Host(entities: entities, facts: facts);
      final plain =
          FactGraphRuntime.fromStorages(host, defaultWorkspaceId: 'w1');
      expect(plain.entityStorage, same(entities));
      entities.gets = 0;
      await plain.entityStorage.saveEntity(entity('e', 'E'));
      expect(entities.gets, 0);
      facts.gets = 0;
      await plain.factStorage.saveFact(fact('f', 'x'));
      expect(facts.gets, 1);

      final log = <String>[];
      final recorder = ChangeRecorder(clock: () => t0);
      final recorded = FactGraphRuntime.fromStorages(host,
          defaultWorkspaceId: 'w1', changeRecorder: recorder);
      expect(recorded.entityStorage, isNot(same(entities)));
      entities.gets = 0;
      await recorded.entityStorage.saveEntity(entity('e2', 'E2'));
      expect(entities.gets, 1);
      log.addAll(
          recorder.log.events.map((e) => '${e.entityType}:${e.entityId}'));
      expect(log, contains('entity:e2'));
      // The capturing store forwards its reads and keeps the indexes.
      final captured = recorded.entityStorage;
      expect((await captured.getEntity('e2'))!.canonicalName, 'E2');
      expect(await captured.queryEntities(const EntityQuery(workspaceId: 'w1')),
          hasLength(2));
      expect(await captured.findByName('e2'), hasLength(1));
      expect(
          (await findEntitiesMentionedIn(captured, 'about E2 today',
                  workspaceId: 'w1'))
              .map((e) => e.entityId),
          ['e2']);
      expect(
          (await findEntitiesByExactName(captured, 'E', workspaceId: 'w1'))
              .map((e) => e.entityId),
          ['e']);
    });
  });

  group('conformance report', () {
    test('names the index capabilities of the store', () async {
      final full = await checkStorageConformance(InMemoryStorageContainer());
      expect(full.failed, isEmpty, reason: '$full');
      expect(full.capabilities, {
        'FactTermIndex': true,
        'EntityNameIndex': true,
        'EntityMentionIndex': true,
        'FragmentLookup': true,
        'anyTerms narrowing': true,
        'evidenceIds narrowing': true,
        'FactTermFrequency': true,
      });
      expect('$full', contains('has  FactTermIndex'));
      final plain = await checkStorageConformance(_Host(
          facts: _Ignoring(),
          entities: _PlainEntities(InMemoryEntityStorage())));
      expect(plain.failed, isEmpty, reason: '$plain');
      expect(plain.capabilities['FactTermIndex'], isFalse);
      expect(plain.capabilities['anyTerms narrowing'], isFalse);
      expect(plain.capabilities['evidenceIds narrowing'], isFalse);
      expect(plain.capabilities['FactTermFrequency'], isFalse);
      expect('$plain', contains('lacks FactTermIndex'));
      // The checking wrapper forwards the capability only when the store
      // underneath has it.
      final wrapped = ValidatingStorages(_Host(
          facts: _Ignoring(),
          entities: _PlainEntities(InMemoryEntityStorage())));
      expect(
          await (wrapped.facts as FactTermFrequency)
              .termDocumentCounts({'x'}, workspaceId: 'w1'),
          isNull);
    });
  });

  group('adopting evidence', () {
    test('adopted evidence gets the audit chain and the extractedFrom edges',
        () async {
      final c = InMemoryStorageContainer();
      final rt = FactGraphRuntime.fromStorages(c, defaultWorkspaceId: 'w1');
      final ev = Evidence(
          evidenceId: 'ev1',
          workspaceId: 'w1',
          sourceType: EvidenceSourceType.text,
          content: 'total 12',
          contentHash: 'h',
          source: const SourceInfo(name: 'pipeline'),
          createdAt: t0,
          ingestedAt: t0);
      final frag = Fragment(
          fragmentId: 'fr1',
          workspaceId: 'w1',
          evidenceId: 'ev1',
          fields: const {'total': 12},
          confidence: 1,
          createdAt: t0);
      final adopted =
          await rt.evidenceService.adoptEvidence(ev, fragments: [frag]);
      expect(adopted.fragmentIds, ['fr1']);
      expect(
          (await rt.evidenceStorage.getEvidence('ev1'))!.fragmentIds, ['fr1']);
      expect(await rt.evidenceStorage.getFragments('ev1'), hasLength(1));
      expect(await c.evidenceAudit.chain('ev1'), hasLength(1));
      expect(
          (await c.edges.queryEdges(const EdgeQuery(
                  type: EdgeType.extractedFrom, sourceId: 'fr1')))
              .single
              .targetId,
          'ev1');
      // Adopting again adds nothing twice.
      await rt.evidenceService.adoptEvidence(adopted, fragments: [frag]);
      expect(
          (await rt.evidenceStorage.getEvidence('ev1'))!.fragmentIds, ['fr1']);
      expect(
          await c.edges
              .queryEdges(const EdgeQuery(type: EdgeType.extractedFrom)),
          hasLength(1));
      expect(
          await rt.evidenceService
              .adoptEvidence(ev.copyWith(evidenceId: 'ev2')),
          isA<Evidence>());
    });

    test('a fragment of another evidence or workspace is refused', () async {
      final rt = FactGraphRuntime.inMemory(defaultWorkspaceId: 'w1');
      final ev = Evidence(
          evidenceId: 'ev1',
          workspaceId: 'w1',
          sourceType: EvidenceSourceType.text,
          content: 'c',
          contentHash: 'h',
          source: const SourceInfo(name: 's'),
          createdAt: t0,
          ingestedAt: t0);
      Fragment f(String ev, String ws) => Fragment(
          fragmentId: 'x',
          workspaceId: ws,
          evidenceId: ev,
          confidence: 1,
          createdAt: t0);
      await expectLater(
          rt.evidenceService.adoptEvidence(ev, fragments: [f('other', 'w1')]),
          throwsArgumentError);
      await expectLater(
          rt.evidenceService.adoptEvidence(ev, fragments: [f('ev1', 'w2')]),
          throwsArgumentError);
    });
  });

  group('claim linking', () {
    test('links against the entities named and the facts sharing a word',
        () async {
      final facts = _CountingFacts();
      final host = _Host(facts: facts);
      final rt = FactGraphRuntime.fromStorages(host, defaultWorkspaceId: 'w1');
      await host.entities.saveEntity(entity('lee', 'Lee'));
      await host.entities.saveEntity(entity('kim', 'Kim'));
      for (var i = 0; i < 80; i++) {
        await facts.saveFact(fact('bulk$i', 'routine entry $i'));
      }
      await facts.saveFact(fact('inv', 'Invoice 7 is paid by Lee'));
      final kit = FactGraphToolkit(rt, defaultWorkspaceId: 'w1');
      facts.handedOut = 0;
      final r = await kit.call('factgraph.claim.extract', {
        'text': 'Invoice 7 is paid by Lee.',
        'linkToGraph': true,
      });
      final claims = r['claims'] as List;
      expect(claims, isNotEmpty);
      final first = claims.first as Map;
      final links = first['graphLinks'] as Map;
      expect(links['linkedEntities'], ['lee']);
      expect(links['supporting'], ['inv']);
      expect(facts.handedOut, lessThan(10));
    });
  });

  test('a RetrievalPort result is the bundle result type', () async {
    final rt = FactGraphRuntime.inMemory(defaultWorkspaceId: 'w1');
    final r = await rt.retrieval.queryKnowledge('nothing');
    expect(r, isA<bundle.RetrievalResult>());
    expect(r.passages, isEmpty);
  });
}

/// An entity store without the name indexes: scanned.
class _PlainEntities implements EntityStoragePort {
  _PlainEntities(this._inner);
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

/// A fact store whose [failAt]-th save throws.
class _FailOnSecondSave implements FactStoragePort {
  _FailOnSecondSave(this._inner);
  final FactStoragePort _inner;
  int saves = 0;
  int failAt = 2;
  @override
  Future<void> saveFact(Fact f) async {
    if (++saves == failAt) throw StateError('fact store down');
    await _inner.saveFact(f);
  }

  @override
  Future<Fact?> getFact(String id) => _inner.getFact(id);
  @override
  Future<List<Fact>> queryFacts(FactQuery q) => _inner.queryFacts(q);
  @override
  Future<List<Fact>> getFactsForEntity(String id) =>
      _inner.getFactsForEntity(id);
  @override
  Future<void> deleteFact(String id) => _inner.deleteFact(id);
}
