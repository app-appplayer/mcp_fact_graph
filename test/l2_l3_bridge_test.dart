// L2/L3 bridge (spec 13): signals, features, clustering, mining, feedback to
// L1 and L2, staleness and expiration.

import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:test/test.dart';

void main() {
  final now = DateTime.utc(2026, 6, 15, 12);

  ValidationContext vctx() => ValidationContext(
      validationId: 'v', queryType: 'q', validatedAt: now, policyVersion: '1');

  ClaimSignal signal(String id,
          {ClaimSignalType type = ClaimSignalType.positive,
          String pattern = 'X causes Y',
          String domain = 'finance',
          String claimType = 'fact',
          List<String> factTypes = const ['expense'],
          Duration age = const Duration(days: 1),
          List<String> supporting = const []}) =>
      ClaimSignal(
        signalId: id,
        claimId: 'c$id',
        type: type,
        timestamp: now.subtract(age),
        context: vctx(),
        features: ClaimFeatures(
          claimType: claimType,
          domain: domain,
          structuralPattern: pattern,
          factTypes: factTypes,
          outcome: ValidationOutcome(
              isValid: type == ClaimSignalType.positive,
              supportingFactIds: supporting,
              evidenceStrength: 0.9),
        ),
        signalStrength: 1,
        createdAt: now,
      );

  List<ClaimSignal> batch(String prefix, int n,
          {String pattern = 'X causes Y',
          String domain = 'finance',
          ClaimSignalType type = ClaimSignalType.positive}) =>
      [
        for (var i = 0; i < n; i++)
          signal('$prefix$i',
              pattern: pattern,
              domain: domain,
              type: type,
              supporting: ['f$prefix$i']),
      ];

  group('signals', () {
    VerifiableClaim claim(ClaimStatus s, {double conf = 0.95}) =>
        VerifiableClaim(
            claimId: 'c',
            workspaceId: 'w1',
            statement: 'Rain causes floods in spring',
            subject: 'rain',
            predicate: 'causes',
            object: 'floods',
            verificationStatus: s,
            confidence: conf,
            createdAt: now);

    test('type and strength follow the claim\'s outcome', () {
      expect(signalTypeOf(ClaimStatus.supported), ClaimSignalType.positive);
      expect(signalTypeOf(ClaimStatus.validated), ClaimSignalType.positive);
      expect(signalTypeOf(ClaimStatus.unsupported), ClaimSignalType.negative);
      expect(signalTypeOf(ClaimStatus.disputed), ClaimSignalType.conflict);
      expect(signalTypeOf(ClaimStatus.pending), ClaimSignalType.pending);
      expect(signalStrengthOf(ClaimStatus.supported, 0.95), 1.0);
      expect(signalStrengthOf(ClaimStatus.supported, 0.8), 0.8);
      expect(signalStrengthOf(ClaimStatus.unsupported, 0.95), 1.0);
      expect(signalStrengthOf(ClaimStatus.unsupported, 0.5), 0.7);
      expect(signalStrengthOf(ClaimStatus.conflicting, 0.5), 0.9);
      expect(signalStrengthOf(ClaimStatus.pending, 0.5), 0.3);
    });

    test('a signal carries the claim\'s structure and domain', () {
      final s = extractClaimSignal(claim(ClaimStatus.supported), vctx(),
          domain: 'weather', now: now);
      expect(s.type, ClaimSignalType.positive);
      expect(s.features.structuralPattern, 'X causes Y');
      expect(s.features.domain, 'weather');
      expect(s.signalStrength, 1.0);
      expect(s.features.outcome.isValid, isTrue);
      final free = extractClaimSignal(
          VerifiableClaim(
              claimId: 'x',
              workspaceId: 'w1',
              statement: 'The quick brown fox jumps over the lazy dog today',
              createdAt: now),
          vctx());
      expect(free.features.structuralPattern, 'the quick brown fox jumps over');
    });
  });

  group('features and clustering', () {
    test('distance: zero to itself, larger for another structure and domain',
        () {
      final signals = [
        signal('a'),
        signal('b'),
        signal('c', pattern: 'sales drop on holidays', domain: 'retail'),
      ];
      final enc = ClaimFeatureEncoder(signals);
      final v = [for (final s in signals) enc.encode(s, now: now)];
      expect(claimFeatureDistance(v[0], v[0]), closeTo(0, 1e-9));
      expect(claimFeatureDistance(v[0], v[1]), lessThan(0.05));
      expect(claimFeatureDistance(v[0], v[2]), greaterThan(0.4));
      expect(v[0].structural, hasLength(structuralDimensions));
      expect(v[0].toVector().length,
          structuralDimensions + 1 + 1 + 1 + 1 + 4 + 1 + 3 - 0);
    });

    test('building blocks', () {
      expect(cosineDistance([1, 0], [1, 0]), closeTo(0, 1e-6));
      expect(cosineDistance([1, 0], [0, 1]), closeTo(1, 1e-6));
      expect(hammingDistance([1, 0, 1], [1, 1, 1]), closeTo(1 / 3, 1e-9));
      expect(jaccardDistance([1, 1, 0], [1, 0, 0]), closeTo(0.5, 1e-6));
      expect(euclideanDistance([0, 0], [3, 4]), 5);
      expect(patternSimilarity('X causes Y', 'x causes y'), 1.0);
      expect(patternSimilarity('a b', 'c d'), 0.0);
    });

    test('DBSCAN finds two groups and leaves noise out', () {
      final signals = [
        ...batch('a', 6),
        ...batch('b', 6, pattern: 'sales drop on holidays', domain: 'retail'),
        signal('noise',
            pattern: 'completely unrelated words here', domain: 'misc'),
      ];
      final enc = ClaimFeatureEncoder(signals);
      final v = [for (final s in signals) enc.encode(s, now: now)];
      final clusters = dbscan(v, minClusterSize: 5);
      expect(clusters, hasLength(2));
      expect(clusters.map((c) => c.length).toList()..sort(), [6, 6]);
      expect(clusters.expand((c) => c), isNot(contains(12)));
      expect(findMedoid([v[0], v[1], v[2]]), inInclusiveRange(0, 2));
    });
  });

  group('mining', () {
    test('a consistent cluster becomes a proposed pattern', () {
      final r = minePatterns('w1', [...batch('a', 10)], now: now);
      expect(r.patterns, hasLength(1));
      final p = r.patterns.single;
      expect(p.status, PatternStatus.proposed);
      expect(p.name, 'X causes Y');
      expect(p.features['domain'], 'finance');
      expect(p.features['positiveCount'], 10);
      expect(p.supportingFactIds, hasLength(10));
      expect(p.confidence, 1.0);
      expect(r.signalsUsed, 10);
    });

    test('too few signals in the window mines nothing; old ones are ignored',
        () {
      expect(minePatterns('w1', batch('a', 9), now: now).patterns, isEmpty);
      final old = [
        for (var i = 0; i < 12; i++)
          signal('o$i', age: const Duration(days: 30)),
      ];
      final r = minePatterns('w1', old, now: now);
      expect(r.patterns, isEmpty);
      expect(r.signalsUsed, 0);
    });

    test('too contradicted or too thin clusters are rejected with a reason',
        () {
      final noisy = [
        ...batch('p', 6),
        ...batch('n', 4, type: ClaimSignalType.negative),
      ];
      var r = minePatterns('w1', noisy, now: now);
      expect(r.patterns, isEmpty);
      expect(r.rejected[MiningRejection.tooContradicted], 1);

      final thin = [
        ...batch('p', 3),
        ...batch('n', 4, type: ClaimSignalType.pending),
        ...batch('q', 4, pattern: 'sales drop', domain: 'retail'),
      ];
      r = minePatterns('w1', thin,
          now: now, config: const PatternMiningConfig(minClusterSize: 3));
      expect(r.rejected[MiningRejection.tooFewObservations], greaterThan(0));
    });

    test('a pattern like an existing one is not proposed again', () {
      final existing = Pattern(
        patternId: 'old',
        workspaceId: 'w1',
        name: 'X causes Y',
        description: '',
        features: const {
          'domain': 'finance',
          'structuralPattern': 'X causes Y'
        },
        lastObservedAt: now,
        createdAt: now,
        updatedAt: now,
      );
      final r =
          minePatterns('w1', batch('a', 10), existing: [existing], now: now);
      expect(r.patterns, isEmpty);
      expect(r.rejected[MiningRejection.duplicate], 1);
      // another domain is a different pattern
      final other = minePatterns('w1', batch('a', 10, domain: 'retail'),
          existing: [existing], now: now);
      expect(other.patterns, hasLength(1));
    });
  });

  group('feedback to classifications', () {
    late InMemoryStorageContainer c;
    late PatternToClassificationFeedback fb;

    Pattern pattern({String category = 'food'}) => Pattern(
          patternId: 'p1',
          workspaceId: 'w1',
          name: 'n',
          description: 'd',
          features: {'taxonomyId': 'expense', 'categoryId': category},
          supportingFactIds: const ['f1', 'f2'],
          lastObservedAt: now,
          createdAt: now,
          updatedAt: now,
        );

    Future<void> classify(String fact, String cat, {double conf = 0.7}) =>
        c.classifications.saveClassification(Classification(
          classificationId: 'cl-$fact',
          targetType: 'fact',
          targetId: fact,
          taxonomyId: 'expense',
          categoryId: cat,
          confidence: conf,
          policyVersion: '1',
          createdAt: now,
        ));

    setUp(() {
      c = InMemoryStorageContainer();
      fb = PatternToClassificationFeedback(
          classifications: c.classifications, clock: () => now);
    });

    test('agreeing classifications are strengthened once, disagreeing flagged',
        () async {
      await classify('f1', 'food');
      await classify('f2', 'taxi');
      final out = await fb.onPatternConfirmed(pattern());
      expect(out.map((o) => (o.action, o.classificationId)), [
        (ClassificationFeedbackAction.strengthen, 'cl-f1'),
        (ClassificationFeedbackAction.flagForReview, 'cl-f2'),
      ]);
      var f1 = (await c.classifications.getClassification('cl-f1'))!;
      expect(f1.confidence, closeTo(0.75, 1e-9));
      expect(f1.evidenceRefs, ['pattern:p1']);
      // the second time adds nothing
      await fb.onPatternConfirmed(pattern());
      f1 = (await c.classifications.getClassification('cl-f1'))!;
      expect(f1.confidence, closeTo(0.75, 1e-9));
      expect((await c.classifications.getClassification('cl-f2'))!.confidence,
          0.7);
    });

    test(
        'a category nobody knows is proposed; a pattern without one does nothing',
        () async {
      final out = await fb.onPatternConfirmed(pattern(category: 'pets'),
          knownCategories: {'food', 'taxi'});
      expect(out.single.action, ClassificationFeedbackAction.proposeNew);
      expect(out.single.proposedCategoryId, 'pets');
      final bare = pattern().copyWith(features: const {});
      expect(await fb.onPatternConfirmed(bare), isEmpty);
    });

    test('systematic errors: a dimension that keeps scoring low', () {
      EvaluationRun run(int i, double acc) => EvaluationRun(
            evaluationId: 'e$i',
            workspaceId: 'w1',
            rubricId: 'r',
            rubricVersion: '1',
            policyVersion: '1',
            asOf: now,
            input: const EvaluationInput(targetType: 'skill'),
            output: EvaluationOutput(
                dimensionScores: {'accuracy': acc, 'speed': 90},
                totalScore: 70),
            idempotencyKey: 'k$i',
            createdAt: now,
          );
      final errors = detectSystematicErrors(
          [run(1, 40), run(2, 50), run(3, 30), run(4, 95)]);
      expect(errors.single.dimensionId, 'accuracy');
      expect(errors.single.occurrences, 3);
      expect(errors.single.averageScore, closeTo(40, 1e-9));
      expect(detectSystematicErrors([run(1, 40), run(2, 50)]), isEmpty);
    });
  });

  group('feedback to facts and summaries', () {
    late InMemoryStorageContainer c;
    late SkillSummaryFeedback fb;
    late SummaryRefreshService refresh;
    final insights = <NewInsight>[];

    Fact fact(String id, {Map<String, dynamic> meta = const {}}) => Fact(
          factId: id,
          workspaceId: 'w1',
          factType: 'n',
          summary: id,
          occurredAt: now,
          candidateId: 'c',
          metadata: meta,
          createdAt: now,
        );

    setUp(() {
      c = InMemoryStorageContainer();
      insights.clear();
      refresh = SummaryRefreshService(
          storage: c.context,
          context: ContextService(storage: c.context, factStorage: c.facts),
          clock: () => now);
      fb = SkillSummaryFeedback(
        facts: c.facts,
        summaries: c.context,
        refresh: refresh,
        onInsight: (i) async => insights.add(i),
        clock: () => now,
      );
    });

    test('confirmations raise confidence, capped in total', () async {
      await c.facts.saveFact(fact('f1'));
      for (var i = 0; i < 10; i++) {
        await fb.process('w1', [const FactConfirmation('f1', 1.0)]);
      }
      final f = (await c.facts.getFact('f1'))!;
      expect(f.metadata['confidence'], closeTo(0.7, 1e-9)); // 0.5 + 0.2 cap
      expect(f.metadata['confirmationBoost'], closeTo(0.2, 1e-9));
      expect(f.metadata['lastValidatedAt'], isNotNull);
      final r = await fb.process('w1', [const FactConfirmation('f1', 0.5)]);
      expect(r.factsConfirmed, 0); // below the minimum match score
      expect(r.skipped, 1);
    });

    test('a poorly scored run applies nothing', () async {
      await c.facts.saveFact(fact('f1'));
      final r = await fb.process('w1', [const FactConfirmation('f1', 1.0)],
          evaluationScore: 0.4);
      expect(r.skipped, 1);
      expect((await c.facts.getFact('f1'))!.metadata['confidence'], isNull);
    });

    test('corrections wait for a person; insights go to the host', () async {
      await c.facts.saveFact(fact('f1'));
      final r = await fb.process('w1', [
        const FactCorrection('f1', 'amount differs',
            field: 'amount', newValue: 12),
        const FactCorrection('missing', 'x'),
        const NewInsight('Lunch costs rise in June', relatedFactIds: ['f1']),
      ]);
      expect([r.correctionsProposed, r.skipped, r.insightsRecorded], [1, 1, 1]);
      final pending =
          (await c.facts.getFact('f1'))!.metadata['pendingCorrections'] as List;
      expect(pending.single['field'], 'amount');
      expect(insights.single.content, contains('June'));
    });

    test('relevance moves within 0..1 and can be reset', () async {
      await c.facts.saveFact(fact('f1'));
      await fb.process('w1',
          [const RelevanceAdjustment('f1', 1.0, RelevanceReason.highUsage)]);
      expect((await c.facts.getFact('f1'))!.metadata['relevanceScore'],
          closeTo(0.6, 1e-9));
      for (var i = 0; i < 20; i++) {
        await fb.process('w1',
            [const RelevanceAdjustment('f1', -1.0, RelevanceReason.lowUsage)]);
      }
      expect((await c.facts.getFact('f1'))!.metadata['relevanceScore'], 0.0);
      await fb.process('w1', [
        const RelevanceAdjustment('f1', 0, RelevanceReason.temporal,
            reset: true)
      ]);
      expect((await c.facts.getFact('f1'))!.metadata['relevanceScore'], 0.5);
    });

    test('drift: the action follows the score; review flags the summary',
        () async {
      expect(fb.actionFor(0.95), DriftAction.archive);
      expect(fb.actionFor(0.7), DriftAction.refresh);
      expect(fb.actionFor(0.3), DriftAction.review);
      SummaryNode node(String id) => SummaryNode(
            summaryId: id,
            workspaceId: 'w1',
            summaryText: 't',
            coversFactIds: const ['f1'],
            asOf: now,
            policyVersion: '1',
            status: SummaryStatus.active,
            scope: const SummaryScope(scopeType: 'topic'),
            createdAt: now,
            updatedAt: now,
          );
      await c.context.saveSummaryNode(node('s1'));
      await c.context.saveSummaryNode(node('s2'));
      final r = await fb.process('w1', [
        const SummaryDrift('s1', 0.7, 'now closed'),
        const SummaryDrift('s2', 0.2, 'maybe closed'),
        const SummaryDrift('gone', 0.9, 'x'),
      ]);
      expect([r.driftHandled, r.skipped], [2, 1]);
      expect(
          (await c.context.getSummaryNode('s1'))!.status, SummaryStatus.stale);
      final s2 = (await c.context.getSummaryNode('s2'))!;
      expect(s2.status, SummaryStatus.active);
      expect(s2.metadata!['needsReview']['type'], 'drift_detected');
    });
  });

  group('staleness and expiration', () {
    Pattern pat({
      PatternStatus status = PatternStatus.confirmed,
      int idleDays = 0,
      int ageDays = 100,
      double confidence = 0.8,
      int facts = 10,
      int contradictions = 0,
      String id = 'p',
    }) =>
        Pattern(
          patternId: id,
          workspaceId: 'w1',
          name: id,
          description: 'd',
          supportingFactIds: [for (var i = 0; i < facts; i++) 'f$i'],
          confidence: confidence,
          contradictionCount: contradictions,
          status: status,
          lastObservedAt: now.subtract(Duration(days: idleDays)),
          createdAt: now.subtract(Duration(days: ageDays)),
          updatedAt: now.subtract(Duration(days: ageDays)),
        );

    Set<StalenessType> kinds(Pattern p,
            {PatternHealthContext health = const PatternHealthContext()}) =>
        {
          for (final i in assessPatternStaleness(p, now, health: health)) i.type
        };

    test('each criterion', () {
      expect(kinds(pat()), isEmpty);
      expect(kinds(pat(idleDays: 100)), {StalenessType.temporalDecay});
      expect(kinds(pat(status: PatternStatus.proposed, ageDays: 40)),
          {StalenessType.unconfirmed});
      expect(
          kinds(pat(confidence: 0.1)), {StalenessType.confidenceDegradation});
      expect(kinds(pat(facts: 4, contradictions: 6)),
          {StalenessType.contradictionAccumulation});
      expect(
          kinds(pat(), health: const PatternHealthContext(orphanedRatio: 0.9)),
          {StalenessType.orphanedReferences});
      expect(kinds(pat(), health: const PatternHealthContext(successRate: 0.2)),
          {StalenessType.lowSuccessRate});
      expect(
          kinds(pat(status: PatternStatus.archived, idleDays: 999)), isEmpty);
    });

    test('the suggested action fits the cause', () {
      final orphan = assessPatternStaleness(pat(), now,
              health: const PatternHealthContext(orphanedRatio: 0.9))
          .single;
      expect(orphan.action, StalenessAction.archive);
      expect(orphan.score, closeTo(0.9, 1e-9));
      expect(assessPatternStaleness(pat(idleDays: 100), now).single.action,
          StalenessAction.markStale);
    });

    group('cleanup', () {
      late InMemoryStorageContainer c;
      late DateTime clock;
      late PatternCleanup cleanup;

      setUp(() {
        c = InMemoryStorageContainer();
        clock = now;
        cleanup = PatternCleanup(storage: c.skillOps, clock: () => clock);
      });

      Future<Pattern> get(String id) async =>
          (await c.skillOps.getPattern(id))!;

      test('an unconfirmed proposal is archived after its time plus grace',
          () async {
        await c.skillOps.savePattern(
            pat(id: 'old', status: PatternStatus.proposed, ageDays: 33));
        await c.skillOps.savePattern(
            pat(id: 'young', status: PatternStatus.proposed, ageDays: 10));
        var r = await cleanup.run('w1');
        expect(r.archived, 0); // 33d is past 30d but inside the 7d grace
        expect(r.inGrace, 1);
        expect((await get('old')).status, PatternStatus.proposed);
        clock = now.add(const Duration(days: 8));
        r = await cleanup.run('w1');
        expect(r.archived, 1);
        final old = await get('old');
        expect(old.status, PatternStatus.archived);
        expect(old.metadata['archive']['policyId'], 'proposed_timeout');
        expect(old.metadata['stateHistory'], isNotEmpty);
        expect((await get('young')).status, PatternStatus.proposed);
      });

      test('an idle confirmed pattern is deprecated; a fresh one is left',
          () async {
        await c.skillOps.savePattern(pat(id: 'idle', idleDays: 120));
        await c.skillOps.savePattern(pat(id: 'fresh', idleDays: 2));
        final r = await cleanup.run('w1');
        expect(r.demoted, 1);
        expect((await get('idle')).status, PatternStatus.deprecated);
        expect((await get('fresh')).status, PatternStatus.confirmed);
      });

      test('low confidence must hold for its duration before it counts',
          () async {
        await c.skillOps.savePattern(pat(id: 'weak', confidence: 0.1));
        var r = await cleanup.run('w1');
        expect(r.demoted, 0);
        expect((await get('weak')).metadata['expiration'], isNotEmpty);
        clock = now.add(const Duration(days: 31));
        r = await cleanup.run('w1');
        expect(r.demoted, 1);
        // recovering clears the clock
        await c.skillOps.savePattern(pat(id: 'blip', confidence: 0.1));
        await cleanup.run('w1');
        await c.skillOps
            .savePattern((await get('blip')).copyWith(confidence: 0.9));
        await cleanup.run('w1');
        expect((await get('blip')).metadata['expiration'], isEmpty);
      });

      test('a contradicted pattern is flagged once, not changed', () async {
        await c.skillOps
            .savePattern(pat(id: 'bad', facts: 4, contradictions: 6));
        await cleanup.run('w1');
        clock = now.add(const Duration(days: 15));
        var r = await cleanup.run('w1');
        expect(r.flagged, 1);
        expect((await get('bad')).status, PatternStatus.confirmed);
        expect((await get('bad')).metadata['needsReview']['policyId'],
            'contradiction_cleanup');
        r = await cleanup.run('w1');
        expect(r.flagged, 0);
      });

      test(
          'orphaned patterns are archived with their retention; purge is listed',
          () async {
        await c.skillOps.savePattern(pat(id: 'orph'));
        PatternHealthContext gone(Pattern p) =>
            const PatternHealthContext(orphanedRatio: 0.95);
        await cleanup.run('w1', health: gone);
        clock = now.add(const Duration(days: 8));
        var r = await cleanup.run('w1', health: gone);
        expect(r.archived, 1);
        expect((await get('orph')).metadata['archive']['purgeAfter'],
            clock.add(const Duration(days: 180)).toUtc().toIso8601String());
        clock = clock.add(const Duration(days: 181));
        r = await cleanup.run('w1', health: gone);
        expect(r.purgeable, ['orph']);
      });
    });
  });
}
