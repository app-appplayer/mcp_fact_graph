// Pattern confidence per the scoring specification (FR-SKILL-001): the five
// components, the decay and diversity factors, the action thresholds and the
// effect of claim signals. The expected numbers are the specification's tables.

import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:test/test.dart';

void main() {
  final asOf = DateTime(2026, 6, 1);
  const calc = PatternConfidenceCalculator();

  Pattern pattern({
    int facts = 0,
    int contradictions = 0,
    int reviews = 0,
    int approvals = 0,
    int daysSinceChange = 30,
    int daysSinceObserved = 0,
    List<String> evidence = const [],
    PatternStatus status = PatternStatus.proposed,
  }) =>
      Pattern(
        patternId: 'p1',
        workspaceId: 'w1',
        name: 'n',
        description: 'd',
        supportingFactIds: [for (var i = 0; i < facts; i++) 'f$i'],
        evidenceRefs: evidence,
        contradictionCount: contradictions,
        reviewCount: reviews,
        approvalCount: approvals,
        lastObservedAt: asOf.subtract(Duration(days: daysSinceObserved)),
        createdAt: asOf.subtract(const Duration(days: 400)),
        updatedAt: asOf.subtract(Duration(days: daysSinceChange)),
        status: status,
      );

  PatternConfidenceComponents parts(Pattern p) =>
      calc.calculate(p, asOf).components;

  group('components (the specification\'s tables)', () {
    test('observation: 0, 1, 3, 5, 10, 20, 25 facts', () {
      const expected = {
        0: 0.0,
        1: 0.22,
        3: 0.43,
        5: 0.56,
        10: 0.74,
        20: 0.94,
        25: 1.0
      };
      expected.forEach((n, score) {
        expect(parts(pattern(facts: n)).observation, closeTo(score, 0.01),
            reason: '$n facts');
      });
    });

    test('stability: 0..1, 2, 4, 7+ days since a change', () {
      const expected = {0: 0.3, 1: 0.3, 2: 0.5, 4: 0.7, 7: 1.0, 30: 1.0};
      expected.forEach((days, score) {
        expect(parts(pattern(daysSinceChange: days)).stability,
            closeTo(score, 0.01),
            reason: '$days days');
      });
    });

    test('contradiction: 0..5+ contradictions', () {
      const expected = {0: 1.0, 1: 0.8, 2: 0.6, 3: 0.4, 4: 0.2, 5: 0.0, 9: 0.0};
      expected.forEach((n, score) {
        expect(parts(pattern(contradictions: n)).contradiction,
            closeTo(score, 0.001),
            reason: '$n contradictions');
      });
    });

    test('approval: reviews and approvals', () {
      expect(parts(pattern()).approval, 0.5);
      // The specification's formula: ratio × w + 0.5 × (1 − w), w = min(reviews / 10, 1).
      // (Its own table prints 0.60 and 0.70 for these two rows; the formula
      // gives 0.55 and 0.65, and the formula is what defines the score.)
      expect(parts(pattern(reviews: 1, approvals: 1)).approval,
          closeTo(0.55, 0.001));
      expect(parts(pattern(reviews: 5, approvals: 4)).approval,
          closeTo(0.65, 0.001));
      expect(parts(pattern(reviews: 10, approvals: 10)).approval, 1.0);
      expect(parts(pattern(reviews: 10, approvals: 5)).approval, 0.5);
      expect(parts(pattern(reviews: 10, approvals: 0)).approval, 0.0);
    });

    test('recency: half-life of 30 days', () {
      const expected = {0: 1.0, 7: 0.85, 14: 0.72, 30: 0.5, 60: 0.25, 90: 0.13};
      expected.forEach((days, score) {
        expect(parts(pattern(daysSinceObserved: days)).recency,
            closeTo(score, 0.01),
            reason: '$days days');
      });
    });
  });

  group('adjustment factors', () {
    test('decay: none for 30 days, linear to 0.5 at 180 days', () {
      double decay(int days) =>
          calc.calculate(pattern(daysSinceObserved: days), asOf).decayFactor;
      expect(decay(0), 1.0);
      expect(decay(30), 1.0);
      expect(decay(105), closeTo(0.75, 0.001));
      expect(decay(180), 0.5);
      expect(decay(400), 0.5);
    });

    test('diversity: 1 kind 0.90, 2 0.967, 4+ 1.10', () {
      double diversity(List<String> ev) =>
          calc.calculate(pattern(evidence: ev), asOf).diversityFactor;
      expect(diversity(const []), 0.9);
      expect(diversity(['a:text', 'b:text']), 0.9);
      expect(diversity(['a:text', 'b:image']), closeTo(0.967, 0.001));
      expect(diversity(['a:text', 'b:image', 'c:api', 'd:file']), 1.1);
      expect(
          diversity(['a:text', 'b:image', 'c:api', 'd:file', 'e:audio']), 1.1);
    });
  });

  group('score', () {
    test('is the weighted sum times the two factors, clamped, deterministic',
        () {
      final p = pattern(
        facts: 25,
        daysSinceChange: 10,
        reviews: 10,
        approvals: 10,
        evidence: ['a:text', 'b:image', 'c:api', 'd:file'],
      );
      final r = calc.calculate(p, asOf);
      // 1*.30 + 1*.25 + 1*.20 + 1*.15 + 1*.10 = 1.0; decay 1.0; diversity 1.1.
      expect(r.score, 1.0);
      expect(calc.calculate(p, asOf).score, r.score);

      final weak = calc.calculate(pattern(facts: 1), asOf);
      // 0.22*.3 + 1*.25 + 1*.2 + .5*.15 + 1*.1 = 0.691; times 0.9.
      expect(weak.score, closeTo(0.622, 0.005));
      expect(weak.score, inInclusiveRange(0.0, 1.0));
    });

    test('a pattern not seen for a year is held down by decay and recency', () {
      final stale = calc.calculate(
          pattern(
              facts: 25, reviews: 10, approvals: 10, daysSinceObserved: 365),
          asOf);
      final fresh =
          calc.calculate(pattern(facts: 25, reviews: 10, approvals: 10), asOf);
      expect(stale.score, lessThan(fresh.score * 0.7));
      expect(stale.decayFactor, 0.5);
    });

    test('weights and thresholds are configurable', () {
      const strict = PatternConfidenceCalculator(
        config: PatternConfidenceConfig(
          thresholds: PatternThresholds(maxContradictions: 2),
        ),
      );
      expect(
          strict
              .calculate(pattern(contradictions: 1), asOf)
              .components
              .contradiction,
          0.5);
    });
  });

  group('what a score allows', () {
    PatternConfidenceResult result(Pattern p) => calc.calculate(p, asOf);

    test('auto-confirm needs score, few contradictions, observations, proposed',
        () {
      final good = pattern(
          facts: 25,
          reviews: 10,
          approvals: 10,
          evidence: ['a:text', 'b:image', 'c:api', 'd:file']);
      expect(calc.canAutoConfirm(result(good), good), isTrue);
      final contradicted = good.copyWith(contradictionCount: 2);
      expect(calc.canAutoConfirm(result(contradicted), contradicted), isFalse);
      final few = good.copyWith(supportingFactIds: ['f1', 'f2']);
      expect(calc.canAutoConfirm(result(few), few), isFalse);
      final confirmed = good.copyWith(status: PatternStatus.confirmed);
      expect(calc.canAutoConfirm(result(confirmed), confirmed), isFalse);
    });

    test('deprecation: a confirmed pattern at the end of its decay', () {
      final faded = pattern(
        facts: 1,
        contradictions: 5,
        reviews: 10,
        approvals: 0,
        daysSinceObserved: 400,
        status: PatternStatus.confirmed,
      );
      expect(calc.shouldDeprecate(result(faded), faded), isTrue);
      final proposed = faded.copyWith(status: PatternStatus.proposed);
      expect(calc.shouldDeprecate(result(proposed), proposed), isFalse);
    });

    test('skill promotion: confirmed, stable, approved, high score', () {
      final ready = pattern(
        facts: 25,
        reviews: 10,
        approvals: 10,
        evidence: ['a:text', 'b:image', 'c:api', 'd:file'],
        status: PatternStatus.confirmed,
      );
      expect(calc.isReadyForSkillPromotion(result(ready), ready), isTrue);
      final unreviewed = ready.copyWith(reviewCount: 0, approvalCount: 0);
      expect(calc.isReadyForSkillPromotion(result(unreviewed), unreviewed),
          isFalse);
    });
  });

  group('claim signals', () {
    ClaimSignal signal(ClaimSignalType type) => ClaimSignal(
          signalId: 's',
          claimId: 'c',
          type: type,
          timestamp: asOf,
          context: ValidationContext(
            validationId: 'v',
            queryType: 'q',
            validatedAt: asOf,
            policyVersion: 'v1',
          ),
          features: const ClaimFeatures(
            claimType: 't',
            domain: 'd',
            structuralPattern: 's',
            factTypes: [],
          ),
          createdAt: asOf,
        );

    test('positive adds the fact once and renews the observation', () {
      final p = pattern(facts: 2, daysSinceObserved: 20);
      final after = calc.applySignal(p, signal(ClaimSignalType.positive), asOf,
          factId: 'new');
      expect(after.supportingFactIds, ['f0', 'f1', 'new']);
      expect(after.lastObservedAt, asOf);
      expect(after.confidence, greaterThan(0));
      final again = calc.applySignal(
          after, signal(ClaimSignalType.positive), asOf,
          factId: 'new');
      expect(again.supportingFactIds, hasLength(3));
    });

    test('negative and conflict add a contradiction; pending changes nothing',
        () {
      final p = pattern(facts: 5);
      expect(
          calc
              .applySignal(p, signal(ClaimSignalType.negative), asOf)
              .contradictionCount,
          1);
      expect(
          calc
              .applySignal(p, signal(ClaimSignalType.conflict), asOf)
              .contradictionCount,
          1);
      final pending =
          calc.applySignal(p, signal(ClaimSignalType.pending), asOf);
      expect(pending.contradictionCount, 0);
      expect(identical(pending, p), isTrue);
    });
  });

  group('through the service', () {
    test('recalculatePattern stores the score; actions follow it', () async {
      final storage = InMemorySkillOpsStorage();
      final service = SkillOpsService(storage: storage);
      final registered = await service.registerPattern(
          workspaceId: 'w1', name: 'n', description: 'd');
      await storage.savePattern(registered.copyWith(
        supportingFactIds: [for (var i = 0; i < 25; i++) 'f$i'],
        reviewCount: 10,
        approvalCount: 10,
        evidenceRefs: ['a:text', 'b:image', 'c:api', 'd:file'],
        updatedAt: DateTime.now().subtract(const Duration(days: 10)),
      ));
      final (updated, result) =
          await service.recalculatePattern(registered.patternId);
      expect(updated.confidence, result.score);
      expect((await service.getPattern(registered.patternId))!.confidence,
          result.score);
      final actions = await service.patternActions(registered.patternId);
      expect(actions.autoConfirm, isTrue);
      expect(actions.promoteToSkill, isFalse); // still proposed
      await expectLater(
          service.recalculatePattern('nope'), throwsArgumentError);
    });
  });
}
