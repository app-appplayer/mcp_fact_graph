// Skill runs, tests and rubrics: gate conditions that are not true/false,
// timeouts, statuses, and trying a skill without recording it.

import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:mcp_fact_graph/src/domain/entities/skill_run.dart' as sr;
import 'package:test/test.dart';

void main() {
  final t0 = DateTime.utc(2026, 6, 1, 12);
  late InMemoryStorageContainer host;

  Skill skill({SkillStatus status = SkillStatus.active}) => Skill(
        skillId: 'sk1',
        workspaceId: 'w1',
        name: 'sum',
        description: 'A skill that sums two numbers and checks the result',
        version: '1.0.0',
        steps: const [
          SkillStep(stepId: 's1', order: 1, name: 'add', description: 'add'),
        ],
        status: status,
        createdAt: t0,
        updatedAt: t0,
      );

  FactGraphRuntime runtime(
          {SkillStepDispatcher? steps, SkillDispatcher? whole}) =>
      FactGraphRuntime.fromStorages(host,
          defaultWorkspaceId: 'w1',
          clock: ManualClock(t0),
          skillStepDispatcher: steps,
          skillDispatcher: whole);

  setUp(() => host = InMemoryStorageContainer());

  test('a gate condition must evaluate to true or false', () {
    const gate = QualityGate(gateId: 'g', name: 'n', condition: '1 + 1');
    final notBool = evaluateGate(gate, {});
    expect(notBool.passed, isFalse);
    expect(notBool.error, contains('true or false'));
    const broken = QualityGate(gateId: 'g', name: 'n', condition: '(((');
    expect(evaluateGate(broken, {}).passed, isFalse);
    expect(evaluateGate(broken, {}).error, isNotNull);
  });

  test('unknown skills and runs are refused', () async {
    final svc = runtime().skillRunService!;
    await expectLater(svc.execute('nope', {}), throwsArgumentError);
    await expectLater(svc.test('nope'), throwsArgumentError);
    await expectLater(
        svc.resolveBlocked('nope', approved: true), throwsArgumentError);
    expect(await svc.get('nope'), isNull);
  });

  test('a test case that takes too long is reported as failed', () async {
    await host.skillOps.saveSkill(skill());
    final svc = runtime(steps: (s, step, ctx) async {
      await Future<void>.delayed(const Duration(milliseconds: 200));
      return {'x': 1};
    }).skillRunService!;
    final report = await svc
        .test('sk1', cases: const [SkillTestCase(name: 'slow', timeoutMs: 5)]);
    expect(report.results.single.passed, isFalse);
    expect(report.results.single.error, contains('timed out'));
  });

  test('stats count failed and running runs', () async {
    final svc = runtime().skillRunService!;
    for (final e in {
      'a': sr.SkillRunStatus.failed,
      'b': sr.SkillRunStatus.running,
      'c': sr.SkillRunStatus.completed,
    }.entries) {
      await host.skillRuns.saveRun(sr.SkillRun(
          runId: e.key,
          workspaceId: 'w1',
          skillId: 'sk1',
          skillVersion: '1',
          status: e.value,
          startedAt: t0,
          createdAt: t0));
    }
    final stats = await svc.stats('sk1');
    expect(stats.failedCount, 1);
    expect(stats.completedCount, 1);
  });

  test(
      'a skill that fails when run says why; one that is tried is not recorded',
      () async {
    await host.skillOps.saveSkill(skill());
    final failing =
        runtime(steps: (s, step, ctx) async => throw StateError('boom'));
    final result =
        await failing.skillOpsService.executeSkill(skillId: 'sk1', input: {});
    expect(result.success, isFalse);
    expect(result.error, isNotNull);

    final tried =
        await runtime(whole: (s, input) async => {'dry': input['dryRun']})
            .skillOpsService
            .testSkill(skillId: 'sk1', input: {'a': 1});
    expect(tried.success, isTrue);
    expect(tried.output['dry'], true);
    final throwing =
        await runtime(whole: (s, input) async => throw StateError('no'))
            .skillOpsService
            .testSkill(skillId: 'sk1', input: {});
    expect(throwing.success, isFalse);
    expect(throwing.error, contains('no'));
  });

  test('a rubric defined again is updated in place', () async {
    final ops = runtime().skillOpsService;
    final (first, created) = await ops.defineRubric(
        rubricId: 'rb1',
        workspaceId: 'w1',
        name: 'one',
        description: 'first',
        dimensions: const [],
        weights: const {});
    expect(created, isTrue);
    final (second, createdAgain) = await ops.defineRubric(
        rubricId: first.rubricId,
        workspaceId: 'w1',
        name: 'two',
        dimensions: const [],
        weights: const {});
    expect(createdAgain, isFalse);
    expect(second.name, 'two');
    expect(
        second.description, 'first'); // an empty description keeps the old one
  });
}
