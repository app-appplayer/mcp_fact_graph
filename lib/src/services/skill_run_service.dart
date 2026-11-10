/// Running a skill and keeping its record (SRS FR-18: "skill execution creates
/// a SkillRun with the full execution log; quality gates are evaluated at step
/// boundaries; a failed gate blocks, warns or logs").
library;

import 'package:mcp_bundle/mcp_bundle.dart'
    show EvaluationContext, ExpressionEvaluator, Lexer, Parser;

import '../domain/entities/skill.dart' as sk;
import '../domain/entities/skill_run.dart';
import '../ports/clock_id_ports.dart';
import '../ports/skill_run_port.dart';

/// Runs one step of a skill. [context] carries `inputs`, `steps` (the outputs
/// of earlier steps by name) and `dryRun`.
typedef SkillStepDispatcher = Future<Map<String, dynamic>> Function(
  sk.Skill skill,
  sk.SkillStep step,
  Map<String, dynamic> context,
);

/// One case of a skill test.
class SkillTestCase {
  const SkillTestCase({
    required this.name,
    this.inputs = const {},
    this.expectedOutput,
    this.timeoutMs,
  });
  final String name;
  final Map<String, dynamic> inputs;
  final Map<String, dynamic>? expectedOutput;
  final int? timeoutMs;
}

class SkillTestResult {
  const SkillTestResult({
    required this.testCase,
    required this.passed,
    required this.actualOutput,
    required this.expectedOutput,
    required this.diff,
    required this.durationMs,
    this.error,
  });
  final String testCase;
  final bool passed;
  final Map<String, dynamic> actualOutput, diff;
  final Map<String, dynamic>? expectedOutput;
  final int durationMs;
  final String? error;
}

class SkillTestReport {
  const SkillTestReport(
      this.results, this.stepsExecuted, this.totalSteps, this.branchesCovered);
  final List<SkillTestResult> results;
  final int stepsExecuted, totalSteps;
  final List<String> branchesCovered;
  int get passed => results.where((r) => r.passed).length;
}

/// What a skill run did, in numbers.
class SkillRunStats {
  const SkillRunStats({
    required this.totalRuns,
    required this.completedCount,
    required this.failedCount,
    required this.blockedCount,
    required this.avgDuration,
    required this.failuresByGate,
  });

  final int totalRuns, completedCount, failedCount, blockedCount;
  final Duration avgDuration;
  final Map<String, int> failuresByGate;
}

/// The result of evaluating one gate.
class GateEvaluation {
  const GateEvaluation(this.passed, this.value, this.error);
  final bool passed;
  final Object? value;
  final String? error;
}

/// Evaluates a quality gate's condition over the run so far. A condition that
/// does not hold, is not true/false, or cannot be evaluated fails the gate.
GateEvaluation evaluateGate(
    sk.QualityGate gate, Map<String, dynamic> variables) {
  try {
    final ast = Parser(Lexer(gate.condition).tokenize()).parse();
    final r = ExpressionEvaluator(EvaluationContext(variables: variables))
        .evaluate(ast);
    if (!r.success) return GateEvaluation(false, null, r.error);
    if (r.value is! bool) {
      return GateEvaluation(
          false, r.value, 'the condition is not true or false');
    }
    return GateEvaluation(r.value == true, r.value, null);
  } catch (e) {
    return GateEvaluation(false, null, '$e');
  }
}

class SkillRunService {
  /// Told when a recorded run completes (the edge to the skill version it ran).
  final Future<void> Function(SkillRun run)? onCompleted;

  SkillRunService({
    required SkillRunStoragePort runs,
    required Future<sk.Skill?> Function(String skillId) loadSkill,
    SkillStepDispatcher? stepDispatcher,
    this.onCompleted,
    Future<Map<String, dynamic>> Function(
            sk.Skill skill, Map<String, dynamic> input)?
        wholeSkill,
    ClockPort clock = const WallClock(),
    IdPort ids = const ProcessIdPort(),
  })  : _runs = runs,
        _loadSkill = loadSkill,
        _step = stepDispatcher,
        _whole = wholeSkill,
        _clock = clock,
        _ids = ids;

  final SkillRunStoragePort _runs;
  final Future<sk.Skill?> Function(String) _loadSkill;
  final SkillStepDispatcher? _step;

  /// Runs a whole skill in one call, for a host whose runtime does not expose
  /// steps: the run then records a single step for the skill.
  final Future<Map<String, dynamic>> Function(sk.Skill, Map<String, dynamic>)?
      _whole;
  final ClockPort _clock;
  final IdPort _ids;

  /// Run [skillId]: record a `running` run, run the steps in order, evaluate
  /// every gate after each step, and finish it `completed`, `failed` or
  /// `blocked`. A step whose `checkpointCondition` does not hold has failed;
  /// its `failureHandler` says `skip` (go on), `retry` (once more) or, by
  /// default, abort. A `block` gate that fails stops the run; `warn` and `log`
  /// gates are recorded and the run goes on. With [dryRun] the dispatcher is
  /// told so, and the record is marked `dryRun`.
  Future<SkillRun> execute(
    String skillId,
    Map<String, dynamic> inputs, {
    String? workspaceId,
    String? traceId,
    bool dryRun = false,
    bool requireAvailable = true,
    bool continueOnWarning = true,
    bool persist = true,
    Map<String, dynamic> extraContext = const {},
  }) async {
    final store = persist ? _runs : InMemorySkillRunStorage();
    final skill = await _loadSkill(skillId);
    if (skill == null) throw ArgumentError('Skill not found: $skillId');
    if (requireAvailable && !skill.isAvailable) {
      throw StateError('Skill is not available: $skillId');
    }
    final whole = _whole;
    final SkillStepDispatcher? dispatch = _step ??
        (whole == null
            ? null
            : (skill, step, ctx) => whole(skill, {
                  ...(ctx['inputs'] as Map).cast<String, dynamic>(),
                  if (ctx['dryRun'] == true) 'dryRun': true
                }));
    var run = SkillRun(
      runId: _ids.generate('run'),
      workspaceId: workspaceId ?? skill.workspaceId,
      skillId: skill.skillId,
      skillVersion: skill.version,
      traceId: traceId,
      startedAt: _clock.now(),
      inputs: inputs,
      createdAt: _clock.now(),
      metadata: {if (dryRun) 'dryRun': true},
    );
    await store.saveRun(run);

    if (dispatch == null) {
      run = _with(run,
          status: SkillRunStatus.failed,
          finished: _clock.now(),
          metadata: {
            ...run.metadata,
            'failure':
                'No skill dispatcher is configured; the skill did not run',
          });
      await store.saveRun(run);
      return run;
    }
    final steps = (_step == null
        ? [
            sk.SkillStep(
                stepId: 'skill',
                order: 0,
                name: skill.name,
                description: skill.description)
          ]
        : [...skill.steps])
      ..sort((a, b) => a.order.compareTo(b.order));
    final byStep = <String, Map<String, dynamic>>{};
    Map<String, dynamic> last = const {};
    String? stopReason;
    var status = SkillRunStatus.completed;

    for (final step in steps) {
      final started = _clock.now();
      var attempts = 0;
      StepExecution? exec;
      while (true) {
        attempts++;
        try {
          final out = await dispatch(skill, step, {
            'inputs': inputs,
            'steps': byStep,
            'dryRun': dryRun,
            ...extraContext,
          });
          last = out;
          var ok = true;
          String? why;
          final cp = step.checkpointCondition;
          if (cp != null && cp.trim().isNotEmpty) {
            final g = evaluateGate(
                sk.QualityGate(
                    gateId: 'checkpoint:${step.stepId}',
                    name: 'checkpoint',
                    condition: cp),
                {
                  'inputs': inputs,
                  'steps': byStep,
                  'step': out,
                  'outputs': out
                });
            ok = g.passed;
            if (!ok)
              why =
                  'checkpoint not met${g.error == null ? '' : ': ${g.error}'}';
          }
          exec = StepExecution(
            stepId: step.stepId,
            stepName: step.name,
            order: step.order,
            startedAt: started,
            finishedAt: _clock.now(),
            status: ok ? StepStatus.completed : StepStatus.failed,
            outputs: out,
            failureReason: why,
          );
          if (ok) byStep[step.name] = out;
        } catch (e) {
          exec = StepExecution(
            stepId: step.stepId,
            stepName: step.name,
            order: step.order,
            startedAt: started,
            finishedAt: _clock.now(),
            status: StepStatus.failed,
            failureReason: '$e',
          );
        }
        if (exec.status == StepStatus.failed &&
            step.failureHandler == 'retry' &&
            attempts < 2) {
          continue;
        }
        break;
      }
      if (exec.status == StepStatus.failed && step.failureHandler == 'skip') {
        exec = StepExecution(
          stepId: exec.stepId,
          stepName: exec.stepName,
          order: exec.order,
          startedAt: exec.startedAt,
          finishedAt: exec.finishedAt,
          status: StepStatus.skipped,
          outputs: exec.outputs,
          failureReason: exec.failureReason,
        );
      }
      run = _with(run, steps: [...run.stepExecutions, exec]);
      await store.saveRun(run);
      if (exec.status == StepStatus.failed) {
        status = SkillRunStatus.failed;
        stopReason = 'step ${step.name} failed: ${exec.failureReason}';
        break;
      }

      // Gates at this step boundary.
      var blocked = false;
      for (final gate in skill.qualityGates) {
        final g = evaluateGate(gate, {
          'inputs': inputs,
          'steps': byStep,
          'step': last,
          'outputs': last,
          'stepName': step.name,
          'stepOrder': step.order,
        });
        final check = GateCheck(
          gateId: gate.gateId,
          gateName: gate.name,
          condition: gate.condition,
          checkedAt: _clock.now(),
          passed: g.passed,
          failureReason: g.passed ? null : (g.error ?? 'condition not met'),
          actionTaken: g.passed
              ? GateAction.log
              : GateAction.fromString(gate.onFailure.name),
          evaluatedValue: g.value,
        );
        run = _with(run, gates: [...run.gateChecks, check]);
        if (!g.passed &&
            (gate.onFailure == sk.GateAction.block ||
                (!continueOnWarning && gate.onFailure == sk.GateAction.warn))) {
          blocked = true;
          stopReason = 'gate ${gate.name} blocked: ${check.failureReason}';
          break;
        }
      }
      await store.saveRun(run);
      if (blocked) {
        status = SkillRunStatus.blocked;
        break;
      }
    }

    run = _with(run,
        status: status,
        finished: _clock.now(),
        outputs: status == SkillRunStatus.completed ? last : null,
        blockReason: status == SkillRunStatus.blocked ? stopReason : null,
        metadata: {
          ...run.metadata,
          if (status == SkillRunStatus.failed) 'failure': stopReason,
        });
    await store.saveRun(run);
    if (persist && status == SkillRunStatus.completed)
      await onCompleted?.call(run);
    return run;
  }

  /// Test a skill (`skill.test`) without side effects: each case is a dry run
  /// that is not recorded. A case passes when the run completes and its outputs
  /// contain every key and value of `expectedOutput`. [mockPorts] and
  /// [contextOverrides] reach the step dispatcher in its context.
  Future<SkillTestReport> test(
    String skillId, {
    String? version,
    List<SkillTestCase> cases = const [],
    Map<String, dynamic> contextOverrides = const {},
    Map<String, dynamic> mockPorts = const {},
  }) async {
    final skill = await _loadSkill(skillId);
    if (skill == null) throw ArgumentError('Skill not found: $skillId');
    if (version != null && version != skill.version) {
      throw ArgumentError(
          'Skill not found: $skillId version $version (this is ${skill.version})');
    }
    final todo = cases.isEmpty ? [const SkillTestCase(name: 'default')] : cases;
    final results = <SkillTestResult>[];
    final executed = <String>{};
    final branches = <String>{};
    for (final c in todo) {
      final started = _clock.now();
      Map<String, dynamic> actual = const {};
      String? error;
      var passed = false;
      Map<String, dynamic> diff = const {};
      try {
        var f = execute(skillId, c.inputs,
            dryRun: true,
            requireAvailable: false,
            persist: false,
            extraContext: {
              'mockPorts': mockPorts,
              'contextOverrides': contextOverrides
            });
        if (c.timeoutMs != null) {
          f = f.timeout(Duration(milliseconds: c.timeoutMs!),
              onTimeout: () =>
                  throw StateError('Test case ${c.name} timed out'));
        }
        final run = await f;
        for (final x in run.stepExecutions) {
          if (x.status == StepStatus.completed) executed.add(x.stepId);
        }
        for (final g in run.gateChecks) {
          branches.add('${g.gateId}:${g.passed ? 'pass' : 'fail'}');
        }
        actual = run.outputs ?? const {};
        if (run.status != SkillRunStatus.completed) {
          error = run.blockReason ??
              '${run.metadata['failure'] ?? run.status.name}';
        } else {
          final want = c.expectedOutput;
          if (want != null) {
            diff = {
              for (final e in want.entries)
                if ('${actual[e.key]}' != '${e.value}')
                  e.key: {'expected': e.value, 'actual': actual[e.key]},
            };
          }
          passed = diff.isEmpty;
        }
      } catch (e) {
        error = '$e';
      }
      results.add(SkillTestResult(
        testCase: c.name,
        passed: passed,
        actualOutput: actual,
        expectedOutput: c.expectedOutput,
        diff: diff,
        durationMs: _clock.now().difference(started).inMilliseconds,
        error: error,
      ));
    }
    final total = skill.steps.isEmpty ? 1 : skill.steps.length;
    return SkillTestReport(results, executed.length,
        _whole != null && _step == null ? 1 : total, branches.toList()..sort());
  }

  /// Settle a `blocked` run: [approved] lets it complete (the gate's block is
  /// overridden by a person), otherwise it fails.
  Future<SkillRun> resolveBlocked(String runId,
      {required bool approved, String? reason}) async {
    final run = await _runs.getRun(runId);
    if (run == null) throw ArgumentError('Skill run not found: $runId');
    if (run.status != SkillRunStatus.blocked) {
      throw StateError('Run $runId is ${run.status.name}, not blocked');
    }
    final settled = _with(run,
        status: approved ? SkillRunStatus.completed : SkillRunStatus.failed,
        finished: _clock.now(),
        metadata: {
          ...run.metadata,
          'resolution': {
            'approved': approved,
            if (reason != null) 'reason': reason,
            'at': _clock.now().toIso8601String()
          },
        });
    await _runs.saveRun(settled);
    return settled;
  }

  Future<SkillRun?> get(String runId) => _runs.getRun(runId);

  Future<List<SkillRun>> history(String skillId,
          {SkillRunStatus? status, int limit = 50}) =>
      _runs.queryRuns(
          SkillRunQuery(skillId: skillId, status: status, limit: limit));

  Future<List<SkillRun>> blocked({int limit = 50}) => _runs
      .queryRuns(SkillRunQuery(status: SkillRunStatus.blocked, limit: limit));

  Future<SkillRunStats> stats(String skillId,
      {DateTime? since, DateTime? until}) async {
    final runs = await _runs.queryRuns(SkillRunQuery(
        skillId: skillId, since: since, until: until, limit: 1 << 30));
    var done = 0, failed = 0, blocked = 0;
    var total = Duration.zero, timed = 0;
    final byGate = <String, int>{};
    for (final r in runs) {
      switch (r.status) {
        case SkillRunStatus.completed:
          done++;
        case SkillRunStatus.failed:
          failed++;
        case SkillRunStatus.blocked:
          blocked++;
        case SkillRunStatus.running:
          break;
      }
      if (r.finishedAt != null) {
        total += r.finishedAt!.difference(r.startedAt);
        timed++;
      }
      for (final g in r.gateChecks.where((g) => !g.passed)) {
        byGate[g.gateName] = (byGate[g.gateName] ?? 0) + 1;
      }
    }
    return SkillRunStats(
      totalRuns: runs.length,
      completedCount: done,
      failedCount: failed,
      blockedCount: blocked,
      avgDuration: timed == 0
          ? Duration.zero
          : Duration(microseconds: total.inMicroseconds ~/ timed),
      failuresByGate: byGate,
    );
  }

  SkillRun _with(
    SkillRun r, {
    List<StepExecution>? steps,
    List<GateCheck>? gates,
    SkillRunStatus? status,
    DateTime? finished,
    Map<String, dynamic>? outputs,
    String? blockReason,
    Map<String, dynamic>? metadata,
  }) =>
      SkillRun(
        runId: r.runId,
        workspaceId: r.workspaceId,
        skillId: r.skillId,
        skillVersion: r.skillVersion,
        contextId: r.contextId,
        traceId: r.traceId,
        startedAt: r.startedAt,
        finishedAt: finished ?? r.finishedAt,
        status: status ?? r.status,
        stepExecutions: steps ?? r.stepExecutions,
        gateChecks: gates ?? r.gateChecks,
        inputs: r.inputs,
        outputs: outputs ?? r.outputs,
        blockReason: blockReason ?? r.blockReason,
        artifactIds: r.artifactIds,
        totalTokensUsed: r.totalTokensUsed,
        llmCallsMade: r.llmCallsMade,
        mcpCallsMade: r.mcpCallsMade,
        createdAt: r.createdAt,
        metadata: metadata ?? r.metadata,
      );
}
