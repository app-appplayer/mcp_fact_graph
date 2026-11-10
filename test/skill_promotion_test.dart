// Skill promotion workflow (spec 07): confirm, codify, rubric, activate,
// publish, feed evaluations back, improve.

import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:mcp_fact_graph/src/domain/entities/skill_run.dart' as runs;
import 'package:test/test.dart';

void main() {
  late InMemorySkillOpsStorage storage;
  late SkillOpsService ops;
  late SkillPromotionService svc;

  Future<Pattern> addPattern({
    int facts = 25,
    int reviews = 10,
    int approvals = 10,
    int contradictions = 0,
    List<String> evidence = const ['a:text', 'b:image', 'c:api', 'd:file'],
    PatternStatus status = PatternStatus.proposed,
    Map<String, dynamic> features = const {
      'timeRange': '09:00-12:00',
      'category': 'food',
      'evidenceTypes': ['receipt'],
      'factTypes': ['expense'],
    },
  }) async {
    final p = (await ops.registerPattern(
            workspaceId: 'w1',
            name: 'Lunch spend',
            description: 'Lunch at noon'))
        .copyWith(
      features: features,
      supportingFactIds: [for (var i = 0; i < facts; i++) 'f$i'],
      reviewCount: reviews,
      approvalCount: approvals,
      contradictionCount: contradictions,
      evidenceRefs: evidence,
      status: status,
      lastObservedAt: DateTime.now(),
      updatedAt: DateTime.now().subtract(const Duration(days: 10)),
    );
    await storage.savePattern(p);
    return p;
  }

  setUp(() {
    storage = InMemorySkillOpsStorage();
    ops = SkillOpsService(storage: storage);
    svc = SkillPromotionService(skillOps: ops, storage: storage);
  });

  group('confirmation', () {
    test('a strong pattern is confirmed without a person', () async {
      final p = await addPattern();
      final r = await svc.confirmPattern(p.patternId);
      expect(r.outcome, ConfirmationOutcome.confirmed);
      expect((await storage.getPattern(p.patternId))!.status,
          PatternStatus.confirmed);
    });

    test('a middling pattern waits for a person, who confirms or rejects it',
        () async {
      final p = await addPattern(
          facts: 3, reviews: 0, approvals: 0, evidence: const ['a:text']);
      final r = await svc.confirmPattern(p.patternId);
      expect(r.outcome, ConfirmationOutcome.needsReview,
          reason: 'score ${r.score}');
      expect(r.score, inInclusiveRange(0.5, 0.7));
      expect((await svc.pendingReviews('w1')).map((x) => x.patternId),
          [p.patternId]);
      expect((await svc.approvePattern(p.patternId)).status,
          PatternStatus.confirmed);
      expect(await svc.pendingReviews('w1'), isEmpty);

      final q = await addPattern(
          facts: 3, reviews: 0, approvals: 0, evidence: const ['a:text']);
      await svc.confirmPattern(q.patternId);
      expect((await svc.rejectPattern(q.patternId)).status,
          PatternStatus.rejected);
    });

    test('a thin pattern keeps being observed; only proposed ones are judged',
        () async {
      final p = await addPattern(
          facts: 1,
          reviews: 0,
          approvals: 0,
          contradictions: 5,
          evidence: const []);
      final r = await svc.confirmPattern(p.patternId);
      expect(r.outcome, ConfirmationOutcome.needsMoreData);
      expect((await svc.pendingReviews('w1')), isEmpty);
      final done = await addPattern(status: PatternStatus.confirmed);
      await expectLater(svc.confirmPattern(done.patternId), throwsStateError);
    });
  });

  group('codification', () {
    test('steps and gate come from the pattern\'s features', () async {
      final p = await addPattern();
      final c = codifyPattern(p);
      expect(c.skillName, 'Auto: Lunch spend');
      expect(
          c.steps.map((s) => s.name), ['Check Time Window', 'Apply Category']);
      expect(c.steps.map((s) => s.order), [1, 2]);
      expect(c.steps.first.checkpointCondition, contains('09:00-12:00'));
      expect(c.steps.last.outputs, {'category': 'food'});
      expect(c.requiredEvidenceTypes, ['receipt']);
      expect(c.applicability, ['expense']);
      expect(c.qualityGates.single.onFailure, GateAction.warn);
      expect(c.qualityGates.single.condition, startsWith('matchScore >= '));
      expect(
          codifyPattern(await addPattern(features: const {})).steps, isEmpty);
    });

    test('a confirmed pattern becomes a draft skill and is codified', () async {
      final p = await addPattern();
      await svc.confirmPattern(p.patternId);
      final skill = await svc.createSkillFromPattern(p.patternId);
      expect(skill.status, SkillStatus.draft);
      expect(skill.version, '1.0.0');
      expect(skill.steps, hasLength(2));
      expect(skill.applicability, ['expense']);
      expect(skill.metadata['sourcePatternId'], p.patternId);
      expect(
          (await storage.getSkill(skill.skillId))!.name, 'Auto: Lunch spend');
      expect((await storage.getPattern(p.patternId))!.status,
          PatternStatus.codified);
      // once only
      await expectLater(
          svc.createSkillFromPattern(p.patternId), throwsStateError);
    });

    test('an unconfirmed pattern is not codified', () async {
      final p = await addPattern();
      await expectLater(
          svc.createSkillFromPattern(p.patternId), throwsStateError);
    });

    test('the rubric: three weighted dimensions, saved and linked', () async {
      final p = await addPattern();
      await svc.confirmPattern(p.patternId);
      final skill = await svc.createSkillFromPattern(p.patternId);
      final rubric = await svc.createRubricForSkill(skill.skillId);
      expect(rubric.dimensions.map((d) => d.dimensionId),
          ['accuracy', 'evidence_coverage', 'success_rate']);
      expect(rubric.weights.values.reduce((a, b) => a + b), closeTo(1.0, 1e-9));
      expect(rubric.thresholds, {'pass': 70, 'excellent': 90});
      expect(rubric.status, RubricStatus.active);
      expect((await storage.getRubric(rubric.rubricId)), isNotNull);
      expect((await storage.getSkill(skill.skillId))!.metadata['rubricId'],
          rubric.rubricId);
    });
  });

  group('activation and publishing', () {
    Future<Skill> draft({String? owner}) async {
      final p = await addPattern();
      await svc.confirmPattern(p.patternId);
      final s = await svc.createSkillFromPattern(p.patternId);
      if (owner == null) return s;
      final owned = s.copyWith(owner: owner);
      await storage.saveSkill(owned);
      return owned;
    }

    test('activation criteria name what is missing', () async {
      final skill = await draft(owner: 'e1');
      final c = activationCriteria(
          skill,
          const SkillTrialStats(
              successfulDryRuns: 2, gateBlocks: 1, rubricScore: 60));
      expect(c.unmet, hasLength(4));
      expect(c.met, isFalse);
      expect(
          activationCriteria(
                  skill,
                  const SkillTrialStats(
                      successfulDryRuns: 3,
                      ownerReviewed: true,
                      rubricScore: 70))
              .met,
          isTrue);
      // no owner, no rubric: neither is required
      expect(
          activationCriteria(
                  (await draft()), const SkillTrialStats(successfulDryRuns: 3))
              .met,
          isTrue);
    });

    test('a draft is activated when the trials pass, left alone otherwise',
        () async {
      final skill = await draft();
      final no = await svc.activateSkill(
          skill.skillId, const SkillTrialStats(successfulDryRuns: 1));
      expect(no.met, isFalse);
      expect(
          (await storage.getSkill(skill.skillId))!.status, SkillStatus.draft);
      final yes = await svc.activateSkill(
          skill.skillId, const SkillTrialStats(successfulDryRuns: 3));
      expect(yes.met, isTrue);
      expect(
          (await storage.getSkill(skill.skillId))!.status, SkillStatus.active);
    });

    test('publishing needs runs, success rate, scores, quiet week, description',
        () async {
      final skill = (await draft()).copyWith(status: SkillStatus.active);
      final weak = publishCriteria(
          skill,
          const SkillPublishStats(
              successfulRuns: 9,
              totalRuns: 12,
              failuresLast7Days: 2,
              averageRubricScore: 70));
      expect(
          weak.unmet, hasLength(5)); // runs, rate, score, failures, description
      final strong = skill.copyWith(
          description:
              'Classifies lunch expenses taken between nine and noon.');
      expect(
          publishCriteria(
                  strong,
                  const SkillPublishStats(
                      successfulRuns: 40,
                      totalRuns: 44,
                      averageRubricScore: 80))
              .met,
          isTrue);
      expect(
          publishCriteria(strong.copyWith(status: SkillStatus.draft),
                  const SkillPublishStats(successfulRuns: 40, totalRuns: 40))
              .unmet,
          ['skill is draft, not active']);
    });

    test('publish moves an active skill to published', () async {
      final skill = await draft();
      await svc.activateSkill(
          skill.skillId, const SkillTrialStats(successfulDryRuns: 3));
      final active = (await storage.getSkill(skill.skillId))!;
      await storage.saveSkill(active.copyWith(
          description:
              'Classifies lunch expenses taken between nine and noon.'));
      final no = await svc.publishSkill(skill.skillId,
          const SkillPublishStats(successfulRuns: 3, totalRuns: 3));
      expect(no.met, isFalse);
      expect(
          (await storage.getSkill(skill.skillId))!.status, SkillStatus.active);
      final yes = await svc.publishSkill(skill.skillId,
          const SkillPublishStats(successfulRuns: 12, totalRuns: 12));
      expect(yes.met, isTrue);
      expect((await storage.getSkill(skill.skillId))!.status,
          SkillStatus.published);
    });

    test('version increments', () {
      expect(nextSkillVersion('1.2.3', VersionChange.breaking), '2.0.0');
      expect(nextSkillVersion('1.2.3', VersionChange.feature), '1.3.0');
      expect(nextSkillVersion('1.2.3', VersionChange.fix), '1.2.4');
      expect(nextSkillVersion('1', VersionChange.fix), '1.0.1');
    });
  });

  group('feedback', () {
    EvaluationRun evaluation(String skillId, double total) => EvaluationRun(
          evaluationId: 'ev',
          workspaceId: 'w1',
          rubricId: 'r',
          rubricVersion: '1.0.0',
          policyVersion: '1.0.0',
          asOf: DateTime(2026),
          input: EvaluationInput(targetType: 'skill', targetId: skillId),
          output:
              EvaluationOutput(dimensionScores: const {}, totalScore: total),
          idempotencyKey: 'k$total',
          createdAt: DateTime(2026),
        );

    Future<(Pattern, Skill)> codified() async {
      final p = await addPattern();
      await svc.confirmPattern(p.patternId);
      final skill = await svc.createSkillFromPattern(p.patternId);
      final stored = (await storage.getPattern(p.patternId))!;
      return (stored, skill);
    }

    test('a high score raises the pattern\'s confidence, a low one lowers it',
        () async {
      final (p, skill) = await codified();
      await storage.savePattern(p.copyWith(confidence: 0.8));
      var out = await svc.processEvaluation(evaluation(skill.skillId, 95));
      expect(out!.confidence, closeTo(0.85, 1e-9));
      await storage.savePattern(out.copyWith(confidence: 0.98));
      out = await svc.processEvaluation(evaluation(skill.skillId, 95));
      expect(out!.confidence, 1.0);
      await storage.savePattern(out.copyWith(confidence: 0.8));
      out = await svc.processEvaluation(evaluation(skill.skillId, 40));
      expect(out!.confidence, closeTo(0.7, 1e-9));
      // in between: unchanged
      out = await svc.processEvaluation(evaluation(skill.skillId, 75));
      expect(out!.confidence, closeTo(0.7, 1e-9));
    });

    test(
        'the floor is 0.3, and a pattern that falls below the threshold is deprecated',
        () async {
      final (p, skill) = await codified();
      await storage.savePattern(p.copyWith(confidence: 0.35));
      var out = await svc.processEvaluation(evaluation(skill.skillId, 10));
      expect(out!.confidence, closeTo(0.3, 1e-9));
      expect(out.status, PatternStatus.codified); // 0.3 is above 0.2

      final strict = SkillPromotionService(
          skillOps: ops, storage: storage, deprecationThreshold: 0.5);
      out = await strict.processEvaluation(evaluation(skill.skillId, 10));
      expect(out!.status, PatternStatus.deprecated);
    });

    test('an evaluation of something else changes nothing', () async {
      expect(await svc.processEvaluation(evaluation('nope', 95)), isNull);
    });
  });

  group('improvement', () {
    runs.SkillRun run(String id, runs.SkillRunStatus s,
            {List<runs.StepExecution> steps = const [],
            List<runs.GateCheck> gates = const []}) =>
        runs.SkillRun(
          runId: id,
          workspaceId: 'w1',
          skillId: 's',
          skillVersion: '1.0.0',
          startedAt: DateTime(2026),
          createdAt: DateTime(2026),
          status: s,
          stepExecutions: steps,
          gateChecks: gates,
        );

    runs.StepExecution failedStep(String name) => runs.StepExecution(
          stepId: name,
          stepName: name,
          order: 1,
          startedAt: DateTime(2026),
          status: runs.StepStatus.failed,
        );

    runs.GateCheck blockingGate(String name) => runs.GateCheck(
          gateId: name,
          gateName: name,
          condition: 'x',
          checkedAt: DateTime(2026),
          passed: false,
          actionTaken: runs.GateAction.block,
        );

    test('steps that fail 3 times and gates that block 5 are reported', () {
      final history = [
        for (var i = 0; i < 3; i++)
          run('f$i', runs.SkillRunStatus.failed, steps: [failedStep('parse')]),
        run('few', runs.SkillRunStatus.failed, steps: [failedStep('rare')]),
        for (var i = 0; i < 5; i++)
          run('b$i', runs.SkillRunStatus.blocked,
              gates: [blockingGate('limit')]),
        run('fewer', runs.SkillRunStatus.blocked,
            gates: [blockingGate('once')]),
      ];
      final s = analyzeSkillRuns(history);
      expect(s.map((x) => (x.type, x.targetStep ?? x.targetGate)), [
        (SuggestionType.stepImprovement, 'parse'),
        (SuggestionType.gateAdjustment, 'limit'),
      ]);
    });

    test('a clearly better pattern suggests a skill update', () async {
      final p = await addPattern();
      await svc.confirmPattern(p.patternId);
      final skill = await svc.createSkillFromPattern(p.patternId);
      final better = (await addPattern()).copyWith(
          patternId: 'better',
          confidence: skill.metadata['sourcePatternConfidence'] + 0.2);
      final same = (await addPattern()).copyWith(
          patternId: 'same',
          confidence: skill.metadata['sourcePatternConfidence'] + 0.05);
      final out = suggestSkillUpdates(skill, [better, same]);
      expect(out.single.newPatternId, 'better');
      expect(
          suggestSkillUpdates(skill.copyWith(metadata: {}), [better]), isEmpty);
    });
  });

  test('FactGraphRuntime exposes the service', () {
    expect(FactGraphRuntime.inMemory().skillPromotionService, isNotNull);
  });
}
