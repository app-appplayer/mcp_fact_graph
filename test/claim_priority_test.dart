// Claim validation priority (spec 10): the five scores, weights and buckets,
// choosing and merging checks, contradictions, and the persisted queue.

import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:test/test.dart';

void main() {
  final t0 = DateTime(2026, 6, 1, 12);

  VerifiableClaim claim(
    String id, {
    String statement = 'The report is ready',
    double confidence = 0.5,
    ClaimStatus status = ClaimStatus.pending,
    String? subject,
    String? predicate,
    String? object,
    Map<String, dynamic> metadata = const {},
    List<String> supporting = const [],
    List<String> contradicting = const [],
    DateTime? createdAt,
  }) =>
      VerifiableClaim(
        claimId: id,
        workspaceId: 'w1',
        statement: statement,
        confidence: confidence,
        verificationStatus: status,
        subject: subject,
        predicate: predicate,
        object: object,
        metadata: metadata,
        supportingEvidenceIds: supporting,
        contradictingEvidenceIds: contradicting,
        createdAt: createdAt ?? t0,
      );

  final calc = ClaimPriorityCalculator();
  ClaimPriorityContext ctx({String? domain, bool blocking = false}) =>
      ClaimPriorityContext(domain: domain, isBlocking: blocking, now: t0);

  group('scores', () {
    test('risk follows domain, language, contradictions and reversibility', () {
      double risk(VerifiableClaim c, [ClaimPriorityContext? x]) =>
          calc.riskScore(c, x ?? ctx());
      final plain = risk(claim('a'));
      expect(risk(claim('a'), ctx(domain: 'medical')), greaterThan(plain));
      expect(risk(claim('a'), ctx(domain: 'medical')),
          greaterThan(risk(claim('a'), ctx(domain: 'legal'))));
      expect(risk(claim('a', statement: 'It must always happen')),
          greaterThan(plain));
      expect(risk(claim('a', statement: 'It might possibly happen')),
          lessThan(plain));
      expect(risk(claim('a', statement: '이건 반드시 일어난다')), greaterThan(plain));
      expect(risk(claim('a', statement: '아마 일어날 수도 있다')), lessThan(plain));
      expect(risk(claim('a', contradicting: ['e1', 'e2'])), greaterThan(plain));
      expect(risk(claim('a'), const ClaimPriorityContext(impliesAction: true)),
          greaterThan(plain));
      // exact value: general .40*.30 + plain .5*.25 + 0 + reversible .3*.20
      expect(plain, closeTo(0.12 + 0.125 + 0 + 0.06, 1e-9));
    });

    test('impact grows with dependents, decisions, visibility and depth', () {
      expect(
          calc.impactScore(const ClaimPriorityContext()), closeTo(0.125, 1e-9));
      expect(
          calc.impactScore(const ClaimPriorityContext(
              dependentCount: 10,
              userFacing: true,
              pendingDecisionCount: 5,
              propagationDepth: 3)),
          closeTo(1.0, 1e-9));
    });

    test('urgency falls with age and rises with SLA pressure and blocking', () {
      final fresh =
          calc.urgencyScore(claim('a'), const ClaimPriorityContext(), t0);
      final old = calc.urgencyScore(claim('a'), const ClaimPriorityContext(),
          t0.add(const Duration(days: 30)));
      expect(fresh, greaterThan(old));
      expect(
          calc.urgencyScore(
              claim('a'), const ClaimPriorityContext(isBlocking: true), t0),
          greaterThan(fresh));
      final nearSla = calc.urgencyScore(
          claim('a'),
          const ClaimPriorityContext(sla: Duration(minutes: 10)),
          t0.add(const Duration(minutes: 9)));
      final farSla = calc.urgencyScore(
          claim('a'),
          const ClaimPriorityContext(sla: Duration(hours: 10)),
          t0.add(const Duration(minutes: 9)));
      // the nearer the deadline, the more urgent
      expect(nearSla, greaterThan(farSla));
    });

    test('confidence gap: against the domain bar, plus the toss-up bonus', () {
      expect(calc.confidenceGap(claim('a', confidence: 0.95), 'general'), 0.0);
      expect(calc.confidenceGap(claim('a', confidence: 0.1), 'general'),
          closeTo(0.6 * 0.7, 1e-9));
      // 0.5 is within 0.15 of the toss-up: +0.3
      expect(calc.confidenceGap(claim('a', confidence: 0.5), 'general'),
          closeTo(0.2 * 0.7 + 0.3, 1e-9));
      expect(
          calc.confidenceGap(claim('a', confidence: 0.5), 'medical'),
          greaterThan(
              calc.confidenceGap(claim('a', confidence: 0.5), 'general')));
    });

    test('source: weak, uncorroborated, old sources score higher', () {
      double src(ClaimPriorityContext c) =>
          calc.sourceScore(claim('a'), c, t0.add(const Duration(days: 60)));
      expect(src(const ClaimPriorityContext(sourceAuthority: 0.1)),
          greaterThan(src(const ClaimPriorityContext(sourceAuthority: 0.9))));
      expect(src(const ClaimPriorityContext(corroborationCount: 0)),
          greaterThan(src(const ClaimPriorityContext(corroborationCount: 3))));
      expect(
          calc.sourceScore(
              claim('a'), ClaimPriorityContext(sourceCapturedAt: t0), t0),
          lessThan(src(const ClaimPriorityContext())));
    });

    test('total is the weighted sum, clamped, with a bucket', () {
      final s = calc.score(claim('a'), context: ctx());
      final w = s.weights;
      expect(
          s.total,
          closeTo(
              s.risk * w.risk +
                  s.impact * w.impact +
                  s.urgency * w.urgency +
                  s.confidenceGap * w.confidenceGap +
                  s.source * w.source,
              1e-9));
      expect(w.sum, closeTo(1.0, 1e-9));
      expect(s.bucket, calc.thresholds.bucketOf(s.total));
    });

    test('contradiction boosts raise the total, and it never exceeds 1', () {
      final base = calc.score(claim('a'), context: ctx());
      final boosted =
          calc.score(claim('a'), context: ctx(), contradicted: true);
      expect(boosted.total, closeTo((base.total + 0.3).clamp(0.0, 1.0), 1e-9));
      final both = calc.score(claim('a', statement: 'must always'),
          context: const ClaimPriorityContext(
              domain: 'medical',
              dependentCount: 10,
              userFacing: true,
              isBlocking: true,
              impliesAction: true),
          contradicted: true,
          contradicting: true);
      expect(both.total, lessThanOrEqualTo(1.0));
    });

    test('a domain with its own weights uses them; a host can add domains', () {
      expect(
          calc.score(claim('a'), context: ctx(domain: 'medical')).weights.risk,
          closeTo(0.40, 1e-9));
      expect(
          calc
              .score(claim('a'), context: ctx(domain: 'realtime'))
              .weights
              .urgency,
          closeTo(0.40, 1e-9));
      final custom = ClaimPriorityCalculator(weightsByDomain: {
        'ops': const PriorityWeights(
            risk: 1, impact: 0, urgency: 0, confidenceGap: 0, source: 0),
      });
      expect(custom.score(claim('a'), context: ctx(domain: 'ops')).weights.risk,
          closeTo(1.0, 1e-9));
      // the domain can also come from the claim itself
      expect(
          calc
              .score(claim('a', metadata: {'domain': 'legal'}),
                  context: ClaimPriorityContext(now: t0))
              .weights
              .risk,
          closeTo(0.35, 1e-9));
    });

    test('dynamic weights follow the load and stay normalised', () {
      const base = PriorityWeights.standard;
      final busy = adjustWeights(base, const SystemLoad(systemLoad: 0.9));
      expect(busy.urgency, greaterThan(base.urgency));
      expect(busy.risk, lessThan(base.risk));
      final backlog = adjustWeights(base, const SystemLoad(queueDepth: 5000));
      expect(backlog.impact, greaterThan(base.impact));
      final errors =
          adjustWeights(base, const SystemLoad(recentErrorRate: 0.3));
      expect(errors.confidenceGap, greaterThan(base.confidenceGap));
      for (final w in [busy, backlog, errors]) {
        expect(w.sum, closeTo(1.0, 1e-9));
      }
      expect(adjustWeights(base, const SystemLoad()).risk,
          closeTo(base.risk, 1e-9));
    });

    test('buckets split at 0.9 / 0.7 / 0.4', () {
      const t = BucketThresholds();
      expect([0.95, 0.9, 0.8, 0.7, 0.5, 0.4, 0.1].map(t.bucketOf), [
        PriorityBucket.critical,
        PriorityBucket.critical,
        PriorityBucket.high,
        PriorityBucket.high,
        PriorityBucket.medium,
        PriorityBucket.medium,
        PriorityBucket.low,
      ]);
    });
  });

  group('methods and results', () {
    test('rule check always; others by need', () {
      final c = claim('a', confidence: 0.2);
      expect(selectMethods(c, const MethodSelectionInput()),
          [ValidationMethodKind.rule]);
      expect(
          selectMethods(
              c,
              const MethodSelectionInput(
                  corroborationCandidates: 2,
                  complexity: 0.8,
                  isFactuallyVerifiable: true,
                  externalApiAvailable: true),
              domain: 'medical'),
          [
            ValidationMethodKind.rule,
            ValidationMethodKind.corroboration,
            ValidationMethodKind.llm,
            ValidationMethodKind.expert,
            ValidationMethodKind.external,
          ]);
      // no expert when the gap is small
      expect(
          selectMethods(
              claim('a', confidence: 0.69), const MethodSelectionInput(),
              domain: 'legal'),
          [ValidationMethodKind.rule]);
    });

    MethodResult r(ValidationMethodKind m, double c, ValidationDecision d) =>
        MethodResult(method: m, confidence: c, decision: d);

    test('aggregate: weighted confidence and decision', () {
      final a = aggregateResults([
        r(ValidationMethodKind.rule, 0.6, ValidationDecision.valid),
        r(ValidationMethodKind.expert, 1.0, ValidationDecision.valid),
      ]);
      expect(a.decision, ValidationDecision.valid);
      expect(a.confidence, closeTo((0.6 * 0.6 + 1.0 * 1.0) / 1.6, 1e-9));
      expect(a.contradictionDetected, isFalse);
      expect(
          aggregateResults([
            r(ValidationMethodKind.rule, 0.2, ValidationDecision.invalid)
          ]).decision,
          ValidationDecision.invalid);
      expect(aggregateResults(const []).decision, ValidationDecision.uncertain);
      expect(
          aggregateResults([
            r(ValidationMethodKind.rule, 0.5, ValidationDecision.uncertain)
          ]).decision,
          ValidationDecision.uncertain);
    });

    test('a valid and an invalid check make it disputed, whatever the weights',
        () {
      final a = aggregateResults([
        r(ValidationMethodKind.expert, 0.9, ValidationDecision.valid),
        r(ValidationMethodKind.rule, 0.2, ValidationDecision.invalid),
      ]);
      expect(a.decision, ValidationDecision.disputed);
      expect(a.contradictionDetected, isTrue);
    });
  });

  group('contradictions', () {
    test('same subject and predicate, different object: logical', () async {
      final found = await detectContradictions(
        claim('new', subject: 'Seoul', predicate: 'population', object: '9M'),
        [
          claim('same',
              subject: 'seoul', predicate: 'Population', object: '9m'),
          claim('diff',
              subject: 'Seoul', predicate: 'population', object: '5M'),
          claim('other',
              subject: 'Busan', predicate: 'population', object: '3M'),
        ],
      );
      expect(found.map((c) => c.otherClaimId), ['diff']);
      expect(found.single.type, ContradictionType.logical);
    });

    test('a semantic scorer finds the rest, above the threshold', () async {
      final found = await detectContradictions(
        claim('new', statement: 'It is open'),
        [
          claim('a', statement: 'It is closed'),
          claim('b', statement: 'It is blue'),
        ],
        semantic: (x, y) async => y.contains('closed') ? 0.85 : 0.2,
      );
      expect(found.single.otherClaimId, 'a');
      expect(found.single.type, ContradictionType.semantic);
      expect(await detectContradictions(claim('new'), [claim('a')]), isEmpty);
    });

    ContradictionSide side(String id,
            {int days = 0,
            double authority = 0.5,
            int corroboration = 0,
            String domain = 'general'}) =>
        ContradictionSide(
          claimId: id,
          evidenceAt: t0.add(Duration(days: days)),
          sourceAuthority: authority,
          corroborationCount: corroboration,
          domain: domain,
        );

    test('resolution strategies in order', () {
      var x = resolveContradiction(side('a', days: 10), side('b'));
      expect([
        x.strategy,
        x.winnerId,
        x.loserId,
        x.loserConfidencePenalty
      ], [
        ContradictionResolutionStrategy.temporalPrecedence,
        'a',
        'b',
        0.3,
      ]);
      expect(resolveContradiction(side('a'), side('b', days: 8)).winnerId, 'b');
      // 7 days exactly is not enough
      x = resolveContradiction(side('a', days: 7), side('b', authority: 0.1));
      expect(x.strategy, ContradictionResolutionStrategy.authorityPrecedence);
      expect(x.winnerId, 'a');
      x = resolveContradiction(
          side('a', corroboration: 1), side('b', corroboration: 3));
      expect([x.strategy, x.winnerId],
          [ContradictionResolutionStrategy.corroborationPrecedence, 'b']);
      x = resolveContradiction(side('a'), side('b'));
      expect(x.escalated, isTrue);
      expect(x.winnerId, isNull);
    });

    test('a high-stakes domain always escalates', () {
      final x = resolveContradiction(
          side('a', days: 30, domain: 'medical'), side('b'));
      expect(x.escalated, isTrue);
    });
  });

  group('the queue', () {
    late InMemoryStorageContainer c;
    late ClaimValidationQueue queue;
    late DateTime now;

    Future<void> add(VerifiableClaim cl) => c.context.saveClaim(cl);

    setUp(() {
      c = InMemoryStorageContainer();
      now = t0;
      queue = ClaimValidationQueue(
        storage: c.context,
        context: ContextService(storage: c.context, factStorage: c.facts),
        clock: () => now,
      );
    });

    test('claims come out highest priority first and are held until settled',
        () async {
      await add(claim('low', statement: 'might be so', confidence: 0.9));
      await add(claim('high', statement: 'must always be so', confidence: 0.1));
      await queue.enqueue('low', context: ctx());
      await queue.enqueue('high',
          context: ctx(domain: 'medical', blocking: true));
      final first = (await queue.dequeue('w1'))!;
      expect(first.claim.claimId, 'high');
      expect(first.scores.total, greaterThan(0.4));
      final second = (await queue.dequeue('w1'))!;
      expect(second.claim.claimId, 'low');
      expect(await queue.dequeue('w1'), isNull);
      // a released claim is available again
      await queue.release('high');
      expect((await queue.dequeue('w1'))!.claim.claimId, 'high');
    });

    test('minBucket and preferred domains', () async {
      await add(claim('a', confidence: 0.9));
      await add(claim('b', confidence: 0.9));
      await queue.enqueue('a', context: ctx(domain: 'general'));
      await queue.enqueue('b', context: ctx(domain: 'general'));
      expect(await queue.dequeue('w1', minBucket: PriorityBucket.critical),
          isNull);
      // equal scores: the preferred domain wins the tie
      await queue.updatePriority('a', 0.5, 'manual');
      await queue.updatePriority('b', 0.5, 'manual');
      await queue.enqueue('b', context: ctx(domain: 'legal'));
      await queue.updatePriority('b', 0.5, 'manual');
      expect(
          (await queue.dequeue('w1', preferredDomains: ['legal']))!
              .claim
              .claimId,
          'b');
    });

    test('enqueuing again re-scores and counts a request', () async {
      await add(claim('a'));
      await queue.enqueue('a', context: ctx());
      await queue.enqueue('a', context: ctx());
      final stored = (await c.context.getClaim('a'))!;
      expect((stored.metadata['validation'] as Map)['requests'], 2);
    });

    test('an extracted claim is moved to pending; a settled one is refused',
        () async {
      await add(claim('x', status: ClaimStatus.extracted));
      await queue.enqueue('x', context: ctx());
      expect((await c.context.getClaim('x'))!.verificationStatus,
          ClaimStatus.pending);
      await add(claim('done', status: ClaimStatus.validated));
      await expectLater(queue.enqueue('done'), throwsStateError);
    });

    ValidationDecision v(bool ok) =>
        ok ? ValidationDecision.valid : ValidationDecision.invalid;

    AggregatedValidation verdict(ValidationDecision d, double conf) =>
        AggregatedValidation(
            confidence: conf,
            decision: d,
            methodResults: [
              MethodResult(
                  method: ValidationMethodKind.rule,
                  confidence: conf,
                  decision: d)
            ],
            contradictionDetected: d == ValidationDecision.disputed);

    test('verdicts move the claim along its lifecycle', () async {
      for (final id in ['ok', 'bad', 'unsure', 'weak', 'split']) {
        await add(claim(id));
        await queue.enqueue(id, context: ctx());
      }
      Future<ClaimStatus> run(String id, AggregatedValidation a) async =>
          (await queue.complete(id, a)).verificationStatus;
      expect(await run('ok', verdict(v(true), 0.9)), ClaimStatus.validated);
      expect(await run('bad', verdict(v(false), 0.1)), ClaimStatus.rejected);
      expect(await run('unsure', verdict(ValidationDecision.uncertain, 0.5)),
          ClaimStatus.deferred);
      // valid but not confident enough, invalid but not clearly: deferred
      expect(await run('weak', verdict(v(true), 0.6)), ClaimStatus.deferred);
      expect(await run('split', verdict(ValidationDecision.disputed, 0.5)),
          ClaimStatus.disputed);
      final ok = (await c.context.getClaim('ok'))!;
      expect(ok.confidence, 0.9);
      expect((ok.metadata['validation'] as Map)['result']['decision'], 'valid');
      // the validated claim is no longer queued
      expect(await queue.dequeue('w1'), isNull);
    });

    test('deferred claims come back when their time is up', () async {
      await add(claim('a'));
      await queue.enqueue('a', context: ctx());
      await queue.defer('a', DeferralReason.awaitingSource,
          checkAfter: const Duration(hours: 2));
      expect((await queue.stats('w1')).deferred, 1);
      expect(await queue.recheckDeferred('w1'), isEmpty);
      now = now.add(const Duration(hours: 3));
      final back = await queue.recheckDeferred('w1');
      expect(back.single.claim.claimId, 'a');
      expect((await c.context.getClaim('a'))!.verificationStatus,
          ClaimStatus.pending);
      expect((await queue.stats('w1')).deferred, 0);
    });

    test('disputing a claim disputes the pending one it contradicts', () async {
      await add(claim('a'));
      await add(claim('b'));
      await queue.enqueue('a', context: ctx());
      await queue.enqueue('b', context: ctx());
      await queue.dispute('a', 'b', details: 'opposite statements');
      expect((await c.context.getClaim('a'))!.verificationStatus,
          ClaimStatus.disputed);
      expect((await c.context.getClaim('b'))!.verificationStatus,
          ClaimStatus.disputed);
      expect((await queue.stats('w1')).disputed, 2);
    });

    test('settling a dispute resolves both and penalises the loser', () async {
      await add(claim('a', confidence: 0.8));
      await add(claim('b', confidence: 0.8));
      await queue.enqueue('a', context: ctx());
      await queue.enqueue('b', context: ctx());
      await queue.dispute('a', 'b');
      final res = await queue.settle(
        ContradictionSide(
            claimId: 'a', evidenceAt: t0.add(const Duration(days: 20))),
        ContradictionSide(claimId: 'b', evidenceAt: t0),
      );
      expect(res.winnerId, 'a');
      final a = (await c.context.getClaim('a'))!;
      final b = (await c.context.getClaim('b'))!;
      expect([a.verificationStatus, b.verificationStatus],
          [ClaimStatus.resolved, ClaimStatus.resolved]);
      expect(a.confidence, 0.8);
      expect(b.confidence, closeTo(0.5, 1e-9));
    });

    test('an escalated dispute waits for a person, who decides', () async {
      await add(claim('a'));
      await add(claim('b'));
      await queue.enqueue('a', context: ctx());
      await queue.enqueue('b', context: ctx());
      await queue.dispute('a', 'b');
      final sideA = ContradictionSide(claimId: 'a', evidenceAt: t0);
      final sideB = ContradictionSide(claimId: 'b', evidenceAt: t0);
      final open = await queue.settle(sideA, sideB);
      expect(open.escalated, isTrue);
      expect((await c.context.getClaim('a'))!.verificationStatus,
          ClaimStatus.disputed);
      final decided = await queue.settle(sideA, sideB, decide: 'b');
      expect(decided.winnerId, 'b');
      expect((await c.context.getClaim('a'))!.verificationStatus,
          ClaimStatus.resolved);
    });

    test('overdue claims are raised one bucket, so nothing starves', () async {
      await add(claim('a', confidence: 0.99, statement: 'might be'));
      await queue.enqueue('a', context: ctx());
      final before = (await queue.stats('w1'));
      final bucket = before.queued.entries.firstWhere((e) => e.value == 1).key;
      expect(await queue.escalateOverdue('w1'), isEmpty);
      now = now.add(const Duration(days: 4));
      expect(await queue.escalateOverdue('w1'), ['a']);
      final after = (await queue.stats('w1'));
      final raised = after.queued.entries.firstWhere((e) => e.value == 1).key;
      expect(raised.index, bucket.index + 1);
    });

    test('stats count the queue', () async {
      await add(claim('a'));
      await add(claim('b'));
      await queue.enqueue('a', context: ctx());
      await queue.enqueue('b', context: ctx());
      now = now.add(const Duration(minutes: 5));
      await queue.dequeue('w1');
      final s = await queue.stats('w1');
      expect(s.totalQueued, 1);
      expect(s.inProgress, 1);
      expect(s.oldestWait, const Duration(minutes: 5));
    });
  });

  test('FactGraphRuntime exposes the queue', () {
    expect(FactGraphRuntime.inMemory().claimValidationQueue, isNotNull);
  });
}
