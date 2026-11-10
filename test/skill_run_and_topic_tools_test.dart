// Skill runs (SRS FR-18) and the tools the topic specifications define.

import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:mcp_fact_graph/src/domain/entities/skill_run.dart' as sr;
import 'package:test/test.dart';

void main() {
  final t0 = DateTime.utc(2026, 6, 1, 12);
  late InMemoryStorageContainer host;
  late ManualClock clock;

  Skill skill({
    List<SkillStep>? steps,
    List<QualityGate> gates = const [],
    SkillStatus status = SkillStatus.active,
    String description =
        'A skill that sums two numbers and checks the result is not negative',
  }) =>
      Skill(
        skillId: 'sk1',
        workspaceId: 'w1',
        name: 'sum',
        description: description,
        version: '1.0.0',
        steps: steps ??
            [
              const SkillStep(
                  stepId: 's1', order: 1, name: 'add', description: 'add'),
              const SkillStep(
                  stepId: 's2', order: 2, name: 'check', description: 'check'),
            ],
        qualityGates: gates,
        status: status,
        createdAt: t0,
        updatedAt: t0,
      );

  FactGraphRuntime runtime(
          {SkillStepDispatcher? steps, SkillDispatcher? whole}) =>
      FactGraphRuntime.fromStorages(host,
          defaultWorkspaceId: 'w1',
          clock: clock,
          skillStepDispatcher: steps,
          skillDispatcher: whole);

  setUp(() {
    host = InMemoryStorageContainer();
    clock = ManualClock(t0);
  });

  group('skill runs', () {
    test('steps run in order and every step is recorded', () async {
      await host.skillOps.saveSkill(skill());
      final rt = runtime(steps: (s, step, ctx) async {
        if (step.name == 'add')
          return {
            'sum': (ctx['inputs']['a'] as int) + (ctx['inputs']['b'] as int)
          };
        return {'ok': (ctx['steps']['add']['sum'] as int) >= 0};
      });
      final run = await rt.skillRunService!.execute('sk1', {'a': 2, 'b': 3});
      expect(run.status, sr.SkillRunStatus.completed);
      expect(run.stepExecutions.map((e) => e.stepName), ['add', 'check']);
      expect(
          run.stepExecutions.every((e) => e.status == sr.StepStatus.completed),
          isTrue);
      expect(run.outputs, {'ok': true});
      expect((await host.skillRuns.getRun(run.runId))!.status,
          sr.SkillRunStatus.completed);
    });

    test('a block gate stops the run, a warn gate does not', () async {
      await host.skillOps.saveSkill(skill(gates: [
        const QualityGate(
            gateId: 'g1',
            name: 'non-negative',
            condition: 'step.sum >= 0 or stepName == "check"',
            onFailure: GateAction.warn),
        const QualityGate(
            gateId: 'g2',
            name: 'small',
            condition: 'step.sum < 10 or stepName == "check"',
            onFailure: GateAction.block),
      ]));
      final rt = runtime(
          steps: (s, step, ctx) async =>
              step.name == 'add' ? {'sum': 50} : {'ok': true});
      final run = await rt.skillRunService!.execute('sk1', {});
      expect(run.status, sr.SkillRunStatus.blocked);
      expect(run.blockReason, contains('small'));
      expect(run.stepExecutions.length, 1); // 'check' never ran
      expect(run.gateChecks.where((g) => !g.passed).map((g) => g.gateName),
          ['small']);
      expect(
          run.gateChecks.firstWhere((g) => g.gateName == 'non-negative').passed,
          isTrue);
    });

    test('a failing warn gate is recorded and the run completes', () async {
      await host.skillOps.saveSkill(skill(gates: [
        const QualityGate(
            gateId: 'g1',
            name: 'small',
            condition: 'step.sum < 10 or stepName == "check"',
            onFailure: GateAction.warn),
      ]));
      final rt = runtime(
          steps: (s, step, ctx) async =>
              step.name == 'add' ? {'sum': 50} : {'ok': true});
      final run = await rt.skillRunService!.execute('sk1', {});
      expect(run.status, sr.SkillRunStatus.completed);
      final failed = run.gateChecks.where((g) => !g.passed);
      expect(failed, isNotEmpty);
      expect(failed.every((g) => g.actionTaken == sr.GateAction.warn), isTrue);
    });

    test('a blocked run is settled by a person', () async {
      await host.skillOps.saveSkill(skill(gates: [
        const QualityGate(
            gateId: 'g',
            name: 'never',
            condition: 'false',
            onFailure: GateAction.block),
      ]));
      final rt = runtime(steps: (s, step, ctx) async => {'x': 1});
      final svc = rt.skillRunService!;
      final blocked = await svc.execute('sk1', {});
      expect(blocked.status, sr.SkillRunStatus.blocked);
      expect((await svc.blocked()).length, 1);
      final done = await svc.resolveBlocked(blocked.runId,
          approved: true, reason: 'checked by hand');
      expect(done.status, sr.SkillRunStatus.completed);
      expect(() => svc.resolveBlocked(blocked.runId, approved: false),
          throwsStateError);
    });

    test('checkpoint, skip and retry handlers', () async {
      await host.skillOps.saveSkill(skill(steps: [
        const SkillStep(
            stepId: 's1',
            order: 1,
            name: 'flaky',
            description: 'd',
            failureHandler: 'retry'),
        const SkillStep(
            stepId: 's2',
            order: 2,
            name: 'optional',
            description: 'd',
            failureHandler: 'skip',
            checkpointCondition: 'outputs.ok == true'),
        const SkillStep(stepId: 's3', order: 3, name: 'last', description: 'd'),
      ]));
      var flakyCalls = 0;
      final rt = runtime(steps: (s, step, ctx) async {
        if (step.name == 'flaky') {
          if (++flakyCalls == 1) throw StateError('transient');
          return {'v': 1};
        }
        if (step.name == 'optional') return {'ok': false};
        return {'done': true};
      });
      final run = await rt.skillRunService!.execute('sk1', {});
      expect(flakyCalls, 2);
      expect(run.status, sr.SkillRunStatus.completed);
      expect(run.stepExecutions.map((e) => e.status), [
        sr.StepStatus.completed,
        sr.StepStatus.skipped,
        sr.StepStatus.completed
      ]);
    });

    test(
        'a failing step fails the run; an unavailable skill is refused; no dispatcher is a recorded failure',
        () async {
      await host.skillOps.saveSkill(skill());
      final failing =
          runtime(steps: (s, step, ctx) async => throw StateError('boom'));
      final run = await failing.skillRunService!.execute('sk1', {});
      expect(run.status, sr.SkillRunStatus.failed);
      expect(run.metadata['failure'], contains('boom'));
      await host.skillOps.saveSkill(skill(status: SkillStatus.draft));
      expect(
          () => failing.skillRunService!.execute('sk1', {}), throwsStateError);
      await host.skillOps.saveSkill(skill());
      final none = await runtime().skillRunService!.execute('sk1', {});
      expect(none.status, sr.SkillRunStatus.failed);
      expect(none.metadata['failure'], contains('dispatcher'));
    });

    test(
        'a whole-skill dispatcher is recorded as one step; executeSkill goes through the recorder',
        () async {
      await host.skillOps.saveSkill(skill());
      final rt = runtime(whole: (s, input) async => {'echo': input['x']});
      final res = await rt.skillOpsService
          .executeSkill(skillId: 'sk1', input: {'x': 7});
      expect(res.success, isTrue);
      expect(res.output, {'echo': 7});
      expect(res.runId, isNotNull);
      final run = (await host.skillRuns.getRun(res.runId!))!;
      expect(run.stepExecutions.length, 1);
    });

    test('stats count by status and by failed gate; history is newest first',
        () async {
      await host.skillOps.saveSkill(skill(gates: [
        const QualityGate(
            gateId: 'g',
            name: 'g',
            condition: 'step.v == 1',
            onFailure: GateAction.block),
      ], steps: [
        const SkillStep(stepId: 's', order: 1, name: 'one', description: 'd')
      ]));
      var v = 1;
      final rt = runtime(steps: (s, step, ctx) async => {'v': v});
      final svc = rt.skillRunService!;
      await svc.execute('sk1', {});
      clock.advance(const Duration(minutes: 1));
      v = 2;
      await svc.execute('sk1', {});
      final st = await svc.stats('sk1');
      expect(st.totalRuns, 2);
      expect(st.completedCount, 1);
      expect(st.blockedCount, 1);
      expect(st.failuresByGate, {'g': 1});
      final h = await svc.history('sk1');
      expect(h.first.status, sr.SkillRunStatus.blocked);
    });
  });

  group('topic tools', () {
    late FactGraphRuntime rt;
    late FactGraphToolkit kit;
    setUp(() {
      rt = FactGraphRuntime.fromStorages(host,
          defaultWorkspaceId: 'w1', clock: clock);
      kit = FactGraphToolkit(rt, defaultWorkspaceId: 'w1', clock: clock.now);
    });

    test('fragment.add and learning.rules', () async {
      final ev = await kit.call('factgraph.evidence.add',
          {'sourceType': 'text', 'sourceId': 's', 'content': 'lunch 12000'});
      final id = ev['evidence']['evidenceId'];
      final f = await kit.call('factgraph.fragment.add', {
        'evidenceId': id,
        'fields': {'amount': 12000},
        'confidence': 0.9
      });
      expect(f['ok'], true, reason: '$f');
      expect(f['status'], 'proposed');
      final list =
          await kit.call('factgraph.fragment.list', {'evidenceId': id});
      expect(list['count'], 1);
      final rules =
          await kit.call('factgraph.learning.rules', {'sourceType': 'text'});
      expect(rules['total'], 0);
    });

    test('evidence.correct, supersede, verify, audit, delete', () async {
      final ev = await kit.call('factgraph.evidence.add', {
        'sourceType': 'text',
        'sourceId': 's',
        'content': 'Meeting on Tuesday with Kim'
      });
      final id = ev['evidence']['evidenceId'] as String;
      var v = await kit.call('factgraph.evidence.verify', {'evidenceId': id});
      expect(v['valid'], true, reason: '$v');
      expect(v['contentHashValid'], true);
      expect(v['auditChainValid'], true);
      final c = await kit.call('factgraph.evidence.correct', {
        'evidenceId': id,
        'field': 'tags',
        'newValue': ['meeting'],
        'reason': 'tag it'
      });
      expect(c['ok'], true, reason: '$c');
      final bad = await kit.call('factgraph.evidence.correct', {
        'evidenceId': id,
        'field': 'content',
        'newValue': 'x',
        'reason': 'no'
      });
      expect(bad['ok'], false);
      final audit =
          await kit.call('factgraph.evidence.audit', {'evidenceId': id});
      expect(audit['chainValid'], true);
      expect((audit['records'] as List).length, greaterThanOrEqualTo(2));
      final del = await kit.call(
          'factgraph.evidence.delete', {'evidenceId': id, 'reason': 'invalid'});
      // an unverified item is rejected by the lifecycle rather than erased
      expect(del['ok'] == true || del['error'] != null, isTrue);
      expect(
          (await kit.call('factgraph.evidence.get', {'evidenceId': id}))['ok'],
          true);
    });

    test('claim.validate, claim.status, validation.stats, validation.resolve',
        () async {
      for (final id in ['c1', 'c2']) {
        await host.context.saveClaim(VerifiableClaim(
            claimId: id,
            workspaceId: 'w1',
            statement: 'claim $id statement',
            confidence: 0.6,
            createdAt: t0));
      }
      final v = await kit.call('factgraph.claim.validate', {
        'claimId': 'c1',
        'priority': 'critical',
        'methods': ['rule']
      });
      expect(v['ok'], true, reason: '$v');
      expect(v['status']['state'], 'queued');
      expect(v['status']['bucket'], 'critical');
      expect(
          (await kit
              .call('factgraph.claim.status', {'claimId': 'c1'}))['state'],
          'queued');
      var s = await kit.call('factgraph.validation.stats', {});
      expect(s['totalPending'], 1);
      expect(s['byBucket'], {'critical': 1});
      await kit.call('factgraph.claim.validate', {'claimId': 'c2'});
      await kit.call('factgraph.claim.dispute', {
        'claimId': 'c1',
        'contradictingClaimId': 'c2',
        'disputeType': 'factual'
      });
      final r = await kit.call('factgraph.validation.resolve', {
        'contradictionId': 'c1|c2',
        'resolution': 'preferFirst',
        'reason': 'c1 is newer'
      });
      expect(r['winnerId'], 'c1');
      expect(r['loserId'], 'c2');
      expect(
          (await host.context.getClaim('c2'))!.confidence, closeTo(0.3, 1e-9));
      final bad = await kit.call('factgraph.validation.resolve',
          {'contradictionId': 'c1|c2', 'resolution': 'nope', 'reason': 'x'});
      expect(bad['ok'], false);
    });

    test('pattern.score and claim.link', () async {
      final p = await rt.skillOpsService
          .registerPattern(workspaceId: 'w1', name: 'p', description: 'd');
      final sc =
          await kit.call('factgraph.pattern.score', {'patternId': p.patternId});
      expect(sc['ok'], true, reason: '$sc');
      expect(
          sc['level'], isIn(['low', 'moderate', 'good', 'high', 'veryHigh']));
      expect(
          (sc['components'] as Map).keys,
          containsAll([
            'observation',
            'stability',
            'contradiction',
            'approval',
            'recency'
          ]));
      expect(sc['factors'].keys, containsAll(['decay', 'diversity']));
      expect(sc['suggestedActions'], isA<List>());
      await host.context.saveClaim(VerifiableClaim(
          claimId: 'cl',
          workspaceId: 'w1',
          statement: 'x y z',
          confidence: 0.9,
          createdAt: t0));
      final l = await kit.call('factgraph.claim.link', {
        'claimId': 'cl',
        'patternId': p.patternId,
        'linkType': 'contradicts'
      });
      expect(l['ok'], true, reason: '$l');
      expect(l['pattern']['contradictionCount'], 1);
    });

    test('summary.expire and summary.status', () async {
      await host.context.saveSummaryNode(SummaryNode(
          summaryId: 's1',
          workspaceId: 'w1',
          summaryText: 't',
          coversFactIds: const [],
          asOf: t0,
          policyVersion: '1',
          scope: const SummaryScope(scopeType: 'topic'),
          createdAt: t0,
          updatedAt: t0));
      final e = await kit.call('factgraph.summary.expire',
          {'summaryId': 's1', 'reason': 'by hand', 'priority': 'HIGH'});
      expect(e['ok'], true, reason: '$e');
      final st =
          await kit.call('factgraph.summary.status', {'summaryId': 's1'});
      expect(st['state'], 'stale');
      expect(st['queuePosition'], 1);
    });

    test('profile tools: create, promote, get, list, apply, outcome', () async {
      final c = await kit.call('factgraph.profile.create', {
        'name': 'Careful',
        'scope': 'person',
        'metrics': [
          {'name': 'risk'}
        ]
      });
      expect(c['ok'], true, reason: '$c');
      final id = c['profile']['profileId'] as String;
      final g = await kit.call('factgraph.profile.get',
          {'profileId': id, 'includeApplicationHistory': true});
      expect(g['applications'], isEmpty);
      final l = await kit.call('factgraph.profile.list', {'scope': 'person'});
      expect(l['total'], 1);
      // a draft profile is not applied
      final early = await kit.call('factgraph.profile.apply', {
        'profileId': id,
        'contextId': 'x',
        'metrics': {'risk': 0.5},
        'decision': 'go'
      });
      expect(early['ok'], false);
      final pattern = (await rt.skillOpsService.registerPattern(
              workspaceId: 'w1', name: 'hab', description: 'd'))
          .copyWith(status: PatternStatus.confirmed);
      await host.skillOps.savePattern(pattern);
      final pr = await kit
          .call('factgraph.profile.promote', {'patternId': pattern.patternId});
      expect(pr['profile']['profileId'], 'profile:${pattern.patternId}');
    });

    test('skill.export gives an intact bundle of an active skill only',
        () async {
      await host.skillOps.saveSkill(skill());
      final ok = await kit.call('factgraph.skill.export', {'skillId': 'sk1'});
      expect(ok['ok'], true, reason: '$ok');
      expect(ok['intact'], true);
      expect(ok['bundle']['metadata']['integrity'], startsWith('sha256:'));
      await host.skillOps.saveSkill(skill(status: SkillStatus.draft));
      final no = await kit.call('factgraph.skill.export', {'skillId': 'sk1'});
      expect(no['ok'], false);
    });

    test('pattern confidence reading: level, actions, weakest component', () {
      const calc = PatternConfidenceCalculator();
      final p = Pattern(
          patternId: 'p',
          workspaceId: 'w1',
          name: 'n',
          description: 'd',
          lastObservedAt: t0,
          createdAt: t0,
          updatedAt: t0,
          confidence: 0.1);
      final res = calc.calculate(p, t0);
      expect(res.level, isIn([ConfidenceLevel.low, ConfidenceLevel.moderate]));
      expect(res.suggestedActions,
          contains(SuggestedAction.gatherMoreObservations));
      expect(res.components.weakestComponent, isNotEmpty);
    });
  });
}
