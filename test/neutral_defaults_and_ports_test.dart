// The package ships mechanisms and neutral defaults; the words, object types
// and views that carry judgement are the host's, chosen explicitly (the
// starter sets and the multilingual policy), and the language rules the
// package does not have come in through ports (query term expander, token
// estimator, name normalizer).
import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:test/test.dart';

void main() {
  final t0 = DateTime.utc(2026, 11, 1);

  Fact fact(String id, String summary,
          {String ws = 'w', String type = 'note', int day = 0}) =>
      Fact(
          factId: id,
          workspaceId: ws,
          factType: type,
          summary: summary,
          payload: const {},
          occurredAt: t0.add(Duration(days: day)),
          candidateId: 'c',
          entityRefs: const [],
          evidenceRefs: const [],
          status: FactStatus.confirmed,
          createdAt: t0.add(Duration(days: day)));

  Fragment fragment(String id, Map<String, dynamic> fields) => Fragment(
      fragmentId: id,
      workspaceId: 'w',
      evidenceId: 'e',
      fields: fields,
      confidence: 0.9,
      extractor: ExtractorType.rule,
      createdAt: t0);

  group('response policy', () {
    test('the default lists no words; the multilingual set does', () {
      const neutral = ResponsePolicy();
      expect(neutral.opinionMarkers, isEmpty);
      expect(neutral.negationMarkers, isEmpty);
      expect(neutral.contradictionPairs, isEmpty);
      expect(neutral.negationPrefixes, isEmpty);
      expect(neutral.onDisagreement, DisagreementPolicy.needsReview);
      const multi = ResponsePolicy.multilingual(minAnchoredOverlap: 0.3);
      expect(multi.opinionMarkers, ResponsePolicy.multilingualOpinionMarkers);
      expect(multi.negationMarkers, ResponsePolicy.multilingualNegationMarkers);
      expect(multi.contradictionPairs,
          ResponsePolicy.multilingualContradictionPairs);
      expect(multi.negationPrefixes, ['un', 'non']);
      expect(multi.minAnchoredOverlap, 0.3);
    });

    test('with the neutral policy an opinion is checked like any claim',
        () async {
      final c = InMemoryStorageContainer();
      final gate =
          ResponseValidationService(facts: c.facts, context: c.context);
      final v = await gate.validate(
          workspaceId: 'w', responseText: 'Maybe the office is in Busan.');
      expect(v.extractedClaims.single.claimType, isNot(ClaimType.opinion));
    });
  });

  group('minimum fields and views are the host\'s choice', () {
    late InMemoryStorageContainer c;
    setUp(() => c = InMemoryStorageContainer());

    FactGraphService service(
            {Map<String, List<String>> minimumFields = const {},
            Map<String, ViewComputer> viewComputers = const {}}) =>
        FactGraphService(
            candidateStorage: c.candidates,
            entityStorage: c.entities,
            factStorage: c.facts,
            viewStorage: c.views,
            minimumFields: minimumFields,
            viewComputers: viewComputers);

    test('by default no object type requires a field', () async {
      final g = service();
      final cand = await g
          .createCandidate(workspaceId: 'w', objectType: 'expense', fragments: [
        fragment('f1', {'amount': 15})
      ]);
      final r = await g.confirmCandidate(cand.candidateId);
      expect(r.factId, isNotNull);
    });

    test('the starter set brings back the ledger requirements', () async {
      final g = service(minimumFields: FactGraphService.starterMinimumFields);
      final cand = await g
          .createCandidate(workspaceId: 'w', objectType: 'expense', fragments: [
        fragment('f1', {'amount': 15})
      ]);
      await expectLater(g.confirmCandidate(cand.candidateId),
          throwsA(isA<CandidateIncompleteError>()));
      // ignore: deprecated_member_use_from_same_package
      expect(FactGraphService.defaultMinimumFields,
          FactGraphService.starterMinimumFields);
    });

    test('by default an expense view is the basic view', () async {
      await c.facts.saveFact(Fact(
          factId: 'e1',
          workspaceId: 'w',
          factType: 'expense',
          summary: 's',
          payload: const {'amount': 100},
          occurredAt: t0,
          candidateId: 'c',
          status: FactStatus.confirmed,
          createdAt: t0));
      final period = ViewPeriod(
          start: DateTime.utc(2026, 1, 1), end: DateTime.utc(2027, 1, 1));
      final plain = await service().computeView(
          workspaceId: 'w',
          viewType: 'expense',
          title: 'x',
          period: period,
          scope: 'all',
          policyVersion: 'v1');
      expect(plain.metrics['factCount'], 1);
      expect(plain.metrics.containsKey('total'), isFalse);
      final ledger = await service(viewComputers: starterViewComputers)
          .computeView(
              workspaceId: 'w',
              viewType: 'expense',
              title: 'x',
              period: period,
              scope: 'all',
              policyVersion: 'v1');
      expect(ledger.metrics['total'], 100);
      // ignore: deprecated_member_use_from_same_package
      expect(defaultViewComputers.keys.toSet(),
          {...starterViewComputers.keys, ...basicViewComputers.keys});
    });
  });

  group('common query words', () {
    test('a word in half of a large workspace is not a query term', () async {
      final r = FactGraphRuntime.inMemory(defaultWorkspaceId: 'w');
      await r.initialize();
      // 30 facts carry `the`; the three about dinner do not.
      for (var i = 0; i < 30; i++) {
        await r.factStorage.saveFact(fact('n$i', 'the note number $i', day: 0));
      }
      await r.factStorage
          .saveFact(fact('d1', 'Expense: team dinner 620,000 KRW', day: 5));
      await r.factStorage.saveFact(fact('d2', 'dinner receipt kept', day: 5));
      final builder = r.contextService.builder;
      expect(await builder.queryTermsOf('review the dinner', 'w'),
          {'review', 'dinner'});
      final b = await r.contextService.buildContext(
          workspaceId: 'w', query: 'review the dinner', tokenBudget: 100000);
      final ids = b.facts.map((f) => f.factId).toSet();
      expect(ids, containsAll(['d1', 'd2']));
      // `the` did not make the thirty notes "touch": only the fill brought
      // some of them in.
      expect(ids.length, lessThanOrEqualTo(5));
    });

    test('in a small workspace no word is common; 1.0 keeps every word',
        () async {
      final r = FactGraphRuntime.inMemory(defaultWorkspaceId: 'w');
      await r.initialize();
      for (var i = 0; i < 5; i++) {
        await r.factStorage.saveFact(fact('n$i', 'the note $i'));
      }
      expect(await r.contextService.builder.queryTermsOf('the note', 'w'),
          {'the', 'note'});
      final keepAll = FactGraphRuntime.inMemory(
          defaultWorkspaceId: 'w', commonTermShare: 1.0);
      await keepAll.initialize();
      for (var i = 0; i < 30; i++) {
        await keepAll.factStorage.saveFact(fact('n$i', 'the note $i'));
      }
      expect(await keepAll.contextService.builder.queryTermsOf('the note', 'w'),
          {'the', 'note'});
    });

    test('the in-memory store counts term documents per workspace', () async {
      final s = InMemoryFactStorage();
      await s.saveFact(fact('a', 'kiwi and apple'));
      await s.saveFact(fact('b', 'kiwi only'));
      await s.saveFact(fact('c', 'kiwi elsewhere', ws: 'other'));
      final all = (await s.termDocumentCounts({'kiwi', 'apple', 'none'}))!;
      expect(all.counts, {'kiwi': 3, 'apple': 1});
      expect(all.total, 3);
      final scoped =
          (await s.termDocumentCounts({'kiwi', 'apple'}, workspaceId: 'w'))!;
      expect(scoped.counts, {'kiwi': 2, 'apple': 1});
      expect(scoped.total, 2);
    });

    test('a query of common words only keeps them', () async {
      final r = FactGraphRuntime.inMemory(defaultWorkspaceId: 'w');
      await r.initialize();
      for (var i = 0; i < 40; i++) {
        await r.factStorage
            .saveFact(fact('s$i', 'Server storage detail number $i'));
      }
      expect(await r.contextService.builder.queryTermsOf('server storage', 'w'),
          {'server', 'storage'});
      expect(
          await r.contextService.builder
              .queryTermsOf('server storage detail 7', 'w'),
          {'7'});
    });

    test('a store without the frequency index gives the same query terms',
        () async {
      final indexed = InMemoryFactStorage();
      final plain = _NoCounting();
      for (var i = 0; i < 30; i++) {
        final f = fact('n$i', 'the note number $i');
        await indexed.saveFact(f);
        await plain.saveFact(f);
      }
      final f = fact('d', 'the dinner');
      await indexed.saveFact(f);
      await plain.saveFact(f);
      final c = InMemoryStorageContainer();
      final a = ContextBuilder(facts: indexed, context: c.context);
      final b = ContextBuilder(facts: plain, context: c.context);
      expect(await a.queryTermsOf('the dinner', 'w'), {'dinner'});
      expect(await b.queryTermsOf('the dinner', 'w'), {'dinner'});
    });
  });

  group('query term expander', () {
    test('English singulars are added for plurals', () {
      expect(TextTerms.withEnglishSingulars({'expenses', 'invoices', 'tax'}),
          {'expenses', 'expense', 'invoices', 'invoice', 'tax'});
      expect(TextTerms.withEnglishSingulars({'policies', 'boxes', 'glass'}),
          {'policies', 'policy', 'boxes', 'box', 'glass'});
      expect(TextTerms.withEnglishSingulars({'is', 'yes', '2026s'}),
          {'is', 'yes', '2026s'});
    });

    test('with the expander a plural query touches a singular fact', () async {
      Future<Set<String>> selected(
          Set<String> Function(Set<String>)? expander) async {
        final r = FactGraphRuntime.inMemory(
            defaultWorkspaceId: 'w', queryTermExpander: expander);
        await r.initialize();
        await r.factStorage.saveFact(fact('e', 'Expense: dinner 620,000 KRW'));
        for (var i = 0; i < 6; i++) {
          await r.factStorage.saveFact(fact('n$i', 'note $i', day: 1));
        }
        final b = await r.contextService.buildContext(
            workspaceId: 'w', query: 'expenses', tokenBudget: 9999);
        final touching = b.facts.where((f) => f.factId == 'e');
        final search = await r.factGraphService
            .searchFacts(workspaceId: 'w', query: 'expenses');
        return {
          if (touching.isNotEmpty) 'context',
          if (search.any((f) => f.factId == 'e')) 'search',
        };
      }

      // Without the expander `expenses` touches nothing: the fill picks the
      // newest notes and the search finds nothing.
      expect(await selected(null), isEmpty);
      expect(await selected(TextTerms.withEnglishSingulars),
          {'context', 'search'});
    });
  });

  group('token estimator', () {
    test('the host\'s estimator decides the budget', () async {
      var calls = 0;
      final r = FactGraphRuntime.inMemory(
          defaultWorkspaceId: 'w',
          tokenEstimator: (text) {
            calls++;
            return 1000;
          });
      await r.initialize();
      await r.factStorage.saveFact(fact('a', 'kiwi one'));
      await r.factStorage.saveFact(fact('b', 'kiwi two', day: 1));
      final b = await r.contextService
          .buildContext(workspaceId: 'w', query: 'kiwi', tokenBudget: 1500);
      expect(calls, greaterThan(0));
      expect(b.facts, hasLength(1));
    });
  });

  group('name normalizer', () {
    test('the resolver and the learner use the host\'s normal form', () async {
      final entities = InMemoryEntityStorage();
      await entities.saveEntity(Entity(
          entityId: 'acme',
          workspaceId: 'w',
          type: 'organization',
          canonicalName: 'Acme',
          aliases: const [],
          createdAt: t0,
          updatedAt: t0));
      String stripHash(String? type, String name) =>
          name.toLowerCase().replaceAll('#', '').trim();
      final resolver =
          AliasEntityResolver(entities: entities, nameNormalizer: stripHash);
      final matches = await resolver.resolveMatches('#Acme',
          context: const AliasMatchContext(workspaceId: 'w'));
      expect(matches.first.entity.entityId, 'acme');
      final byDefault = AliasEntityResolver(entities: entities);
      final plain = await byDefault.resolveMatches('#Acme',
          context: const AliasMatchContext(workspaceId: 'w'));
      // The default drops punctuation too, so this still matches; the
      // normalizer is what differs for a host rule the default lacks.
      expect(plain.first.entity.entityId, 'acme');
      final learner =
          AliasLearning(entities: entities, nameNormalizer: stripHash);
      final learned =
          await learner.learn('acme', '#acme', AliasSource.values.first);
      expect(learned.alreadyKnown, isTrue);
    });
  });
}

/// A fact store that neither narrows nor counts terms: every query returns
/// what the plain filters allow.
class _NoCounting implements FactStoragePort {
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
  Future<List<Fact>> queryFacts(EngineFactQuery q) =>
      _inner.queryFacts(EngineFactQuery(
          workspaceId: q.workspaceId,
          factType: q.factType,
          status: q.status,
          fromDate: q.fromDate,
          toDate: q.toDate,
          asOf: q.asOf,
          includeRetracted: q.includeRetracted));
}
