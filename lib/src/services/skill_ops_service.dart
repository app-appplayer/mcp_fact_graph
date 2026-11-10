/// SkillOps Service - L3 Layer operations.
///
/// Handles patterns, skills, rubrics, and evaluation.
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../domain/entities/claim_signal.dart';
import '../domain/entities/pattern.dart';
import '../domain/entities/skill.dart';
import '../domain/entities/rubric.dart';
import '../domain/entities/evaluation_run.dart';
import '../domain/entities/skill_run.dart' show SkillRunStatus;
import 'skill_run_service.dart';
import '../domain/entities/fact.dart';
import '../ports/storage_port.dart';
import '../ports/llm_port.dart';
import '../state/lifecycles.dart';
import '../state/state_machine.dart';
import '../state/transitions.dart';
import '../ports/clock_id_ports.dart';
import 'pattern_confidence.dart';

/// What a pattern's score allows (see [PatternConfidenceCalculator]).
class PatternActions {
  const PatternActions({
    required this.result,
    required this.autoConfirm,
    required this.deprecate,
    required this.promoteToSkill,
  });

  final PatternConfidenceResult result;
  final bool autoConfirm;
  final bool deprecate;
  final bool promoteToSkill;
}

/// Runs [skill] on [input] and returns its output; throws when it fails.
typedef SkillDispatcher = Future<Map<String, dynamic>> Function(
  Skill skill,
  Map<String, dynamic> input,
);

/// Measures one rubric dimension of an evaluation input, deterministically:
/// returns a value in the dimension's `minScore..maxScore`, or null when it
/// cannot be measured. Supplied by the host, by `measurementMethod` name.
typedef DimensionMeter = Future<double?> Function(
  RubricDimension dimension,
  EvaluationInput input,
);

/// Service for L3 SkillOps Layer operations.
class SkillOpsService {
  /// SkillOps storage port.
  final SkillOpsStoragePort _storage;

  /// Runs a skill; supplied by the host that knows how skills execute (for
  /// example `mcp_skill`'s runtime). Without one, [executeSkill] reports that
  /// nothing ran instead of reporting success.
  final SkillDispatcher? _dispatcher;

  /// Scores patterns (FR-SKILL-001).
  final PatternConfidenceCalculator _confidence;

  SkillOpsService({
    required SkillOpsStoragePort storage,
    @Deprecated('Evaluation scoring does not use a model; pass `meters`.')
    LlmPort? llm,
    SkillDispatcher? dispatcher,
    PatternConfidenceCalculator confidence =
        const PatternConfidenceCalculator(),
    Map<String, DimensionMeter> meters = const {},
    ClockPort clock = const WallClock(),
    IdPort ids = const ProcessIdPort(),
  })  : _clock = clock,
        _ids = ids,
        _storage = storage,
        _dispatcher = dispatcher,
        _confidence = confidence,
        _meters = meters;

  /// Records each execution as a [SkillRun] with step and gate records, when
  /// the host provides run storage (attached by the runtime).
  SkillRunService? runService;

  /// Dimension meters by `measurementMethod`.
  final Map<String, DimensionMeter> _meters;
  final ClockPort _clock;
  final IdPort _ids;

  // =========================================================================
  // Pattern Operations
  // =========================================================================

  /// Create a pattern, or update the one named by [patternId] (`pattern.upsert`).
  /// An update keeps what it is not given. Returns the pattern and whether it
  /// was created.
  Future<(Pattern, bool)> upsertPattern({
    String? patternId,
    required String workspaceId,
    required String name,
    String description = '',
    PatternScope scope = PatternScope.person,
    required Map<String, dynamic> features,
    List<String>? supportingFactIds,
    double? confidence,
    PatternStatus? status,
  }) async {
    final now = _clock.now();
    final existing =
        patternId == null ? null : await _storage.getPattern(patternId);
    if (existing != null) {
      final updated = existing.copyWith(
        name: name,
        description: description.isEmpty ? existing.description : description,
        scope: scope,
        features: features,
        supportingFactIds: supportingFactIds,
        confidence: confidence,
        status: status,
        updatedAt: now,
      );
      await _storage.savePattern(updated);
      return (updated, false);
    }
    final pattern = Pattern(
      patternId: patternId ?? _generateId('pat'),
      workspaceId: workspaceId,
      name: name,
      description: description,
      scope: scope,
      features: features,
      supportingFactIds: supportingFactIds ?? const [],
      confidence: confidence ?? 0.0,
      lastObservedAt: now,
      status: status ?? PatternStatus.proposed,
      createdAt: now,
      updatedAt: now,
    );
    await _storage.savePattern(pattern);
    return (pattern, true);
  }

  /// Register a new pattern.
  Future<Pattern> registerPattern({
    required String workspaceId,
    required String name,
    required String description,
    Map<String, dynamic> features = const {},
    double confidence = 0.0,
  }) async {
    final patternId = _generateId('pat');
    final now = _clock.now();

    final pattern = Pattern(
      patternId: patternId,
      workspaceId: workspaceId,
      name: name,
      description: description,
      features: features,
      confidence: confidence,
      lastObservedAt: now,
      status: PatternStatus.proposed,
      createdAt: now,
      updatedAt: now,
    );

    await _storage.savePattern(pattern);
    return pattern;
  }

  /// Recalculate the confidence of a pattern with the calculator (FR-SKILL-001)
  /// and store it. Returns the pattern and the parts of the score.
  Future<(Pattern, PatternConfidenceResult)> recalculatePattern(
    String patternId, {
    DateTime? asOf,
  }) async {
    final pattern = await _storage.getPattern(patternId);
    if (pattern == null) throw ArgumentError('Pattern not found: $patternId');
    final now = asOf ?? _clock.now();
    final result = _confidence.calculate(pattern, now);
    final updated = pattern.copyWith(confidence: result.score, updatedAt: now);
    await _storage.savePattern(updated);
    return (updated, result);
  }

  /// Deprecate a pattern (`pattern.deprecate`) and deal with the skills built
  /// on it. With [migrateSkills] a skill follows [replacementPatternId] when
  /// there is one, and is flagged otherwise; without it the skill is left
  /// alone. A future [effectiveDate] only records the deprecation: the pattern
  /// is deprecated when [applyScheduled] finds it due.
  Future<PatternDeprecation> deprecatePattern(
    String patternId, {
    required String reason,
    String? replacementPatternId,
    DateTime? effectiveDate,
    bool migrateSkills = true,
  }) async {
    final pattern = await _storage.getPattern(patternId);
    if (pattern == null) throw ArgumentError('Pattern not found: $patternId');
    if (replacementPatternId != null &&
        await _storage.getPattern(replacementPatternId) == null) {
      throw ArgumentError('Pattern not found: $replacementPatternId');
    }
    final now = _clock.now();
    final due = effectiveDate == null || !effectiveDate.isAfter(now);
    final record = {
      'deprecationId': _generateId('depr'),
      'timestamp': now.toUtc().toIso8601String(),
      'reason': reason,
      if (replacementPatternId != null)
        'replacementPatternId': replacementPatternId,
      if (effectiveDate != null)
        'effectiveDate': effectiveDate.toUtc().toIso8601String(),
    };
    if (due) {
      await transitionPattern(patternId, 'deprecation.triggered',
          guardHolds: true, reason: reason);
    }
    final current = (await _storage.getPattern(patternId))!;
    await _storage.savePattern(current.copyWith(
      metadata: {
        ...current.metadata,
        'deprecation': record,
        if (!due) 'deprecationScheduled': true
      },
      updatedAt: now,
    ));
    final affected =
        <({String skillId, String action, String? newPatternId})>[];
    for (final skill in await _storage
        .querySkills(SkillQuery(workspaceId: pattern.workspaceId))) {
      if (skill.metadata['sourcePatternId'] != patternId) continue;
      if (!migrateSkills) {
        affected.add(
            (skillId: skill.skillId, action: 'unchanged', newPatternId: null));
        continue;
      }
      if (replacementPatternId != null) {
        await _storage.saveSkill(skill.copyWith(
          metadata: {
            ...skill.metadata,
            'sourcePatternId': replacementPatternId,
            'previousSourcePatternId': patternId,
          },
          updatedAt: now,
        ));
        affected.add((
          skillId: skill.skillId,
          action: 'migrated',
          newPatternId: replacementPatternId
        ));
      } else {
        await _storage.saveSkill(skill.copyWith(
          metadata: {...skill.metadata, 'sourcePatternDeprecated': true},
          updatedAt: now,
        ));
        affected.add(
            (skillId: skill.skillId, action: 'flagged', newPatternId: null));
      }
    }
    return PatternDeprecation(record, affected);
  }

  /// Apply a claim signal from validation to a pattern (positive: one more
  /// supporting fact, [factId]; negative or conflicting: one more
  /// contradiction) and store the pattern with its recalculated confidence.
  Future<Pattern> applyClaimSignal(
    String patternId,
    ClaimSignal signal, {
    String? factId,
  }) async {
    final pattern = await _storage.getPattern(patternId);
    if (pattern == null) throw ArgumentError('Pattern not found: $patternId');
    final updated = _confidence.applySignal(
      pattern,
      signal,
      _clock.now(),
      factId: factId,
    );
    await _storage.savePattern(updated);
    return updated;
  }

  /// Whether a stored pattern may be confirmed without a person, should be
  /// deprecated, or is ready to become a skill, by the calculator's rules.
  Future<PatternActions> patternActions(String patternId,
      {DateTime? asOf}) async {
    final (pattern, result) = await recalculatePattern(patternId, asOf: asOf);
    return PatternActions(
      result: result,
      autoConfirm: _confidence.canAutoConfirm(result, pattern),
      deprecate: _confidence.shouldDeprecate(result, pattern),
      promoteToSkill: _confidence.isReadyForSkillPromotion(result, pattern),
    );
  }

  /// Move a pattern along its lifecycle (`patternLifecycle`). [guardHolds]
  /// states whether the transition's guard holds (omitted: taken to hold). The
  /// change is appended to the pattern's `stateHistory`. Throws
  /// [InvalidTransitionError] when the lifecycle refuses it.
  Future<Pattern> transitionPattern(
    String patternId,
    String trigger, {
    bool? guardHolds,
    String? reason,
  }) async {
    final pattern = await _storage.getPattern(patternId);
    if (pattern == null) throw ArgumentError('Pattern not found: $patternId');
    final from = stateName(pattern.status);
    final result =
        patternLifecycle.transition(from, trigger, guardHolds: guardHolds);
    if (!result.moved) {
      throw InvalidTransitionError(
        entity: 'pattern',
        id: patternId,
        from: from,
        trigger: trigger,
        refusal: result.refusal!,
      );
    }
    final to = result.next!;
    final now = _clock.now();
    final updated = pattern.copyWith(
      status: statusFromState(PatternStatus.values, to),
      updatedAt: now,
      metadata: withStateChange(
        pattern.metadata,
        StateChange(
          from: from,
          to: to,
          trigger: trigger,
          at: now,
          reason: reason,
        ),
      ),
    );
    await _storage.savePattern(updated);
    return updated;
  }

  /// Move a skill along its lifecycle (`skillLifecycle`), recording the change
  /// in the skill's `stateHistory`. Throws [InvalidTransitionError] when the
  /// lifecycle refuses it. A skill is executable while `active` or `published`
  /// and not while `suspended`.
  Future<Skill> transitionSkill(
    String skillId,
    String trigger, {
    bool? guardHolds,
    String? reason,
  }) async {
    final skill = await _storage.getSkill(skillId);
    if (skill == null) throw ArgumentError('Skill not found: $skillId');
    final from = stateName(skill.status);
    final result =
        skillLifecycle.transition(from, trigger, guardHolds: guardHolds);
    if (!result.moved) {
      throw InvalidTransitionError(
        entity: 'skill',
        id: skillId,
        from: from,
        trigger: trigger,
        refusal: result.refusal!,
      );
    }
    final to = result.next!;
    final now = _clock.now();
    final updated = skill.copyWith(
      status: statusFromState(SkillStatus.values, to),
      updatedAt: now,
      metadata: withStateChange(
        skill.metadata,
        StateChange(
          from: from,
          to: to,
          trigger: trigger,
          at: now,
          reason: reason,
        ),
      ),
    );
    await _storage.saveSkill(updated);
    return updated;
  }

  /// Move an evaluation run along its lifecycle (`evaluationRunLifecycle`),
  /// recording the change in its `stateHistory`. A run stored as `completed` is
  /// read as `COMPLETE`. Throws [InvalidTransitionError] when the lifecycle
  /// refuses it.
  Future<EvaluationRun> transitionEvaluationRun(
    String runId,
    String trigger, {
    bool? guardHolds,
    String? reason,
  }) async {
    final run = await _storage.getEvaluationRun(runId);
    if (run == null) throw ArgumentError('Evaluation run not found: $runId');
    final move = applyLifecycle(
      definition: evaluationRunLifecycle,
      values: EvaluationStatus.values,
      id: runId,
      current: run.status,
      trigger: trigger,
      guardHolds: guardHolds,
    );
    final updated = run.copyWith(
      status: move.status,
      metadata: withStateChange(
        run.metadata,
        StateChange(
          from: move.from,
          to: move.to,
          trigger: trigger,
          at: _clock.now(),
          reason: reason,
        ),
      ),
    );
    await _storage.saveEvaluationRun(updated);
    return updated;
  }

  /// Get pattern by ID.
  Future<Pattern?> getPattern(String patternId) {
    return _storage.getPattern(patternId);
  }

  /// Get all active patterns.
  Future<List<Pattern>> getActivePatterns() {
    return _storage.getActivePatterns();
  }

  /// Detect pattern matches in facts.
  Future<List<PatternMatch>> detectPatterns(List<Fact> facts) async {
    final patterns = await _storage.getActivePatterns();
    final matches = <PatternMatch>[];

    for (final pattern in patterns) {
      final matchingFacts = _matchPattern(pattern, facts);
      if (matchingFacts.isNotEmpty) {
        matches.add(PatternMatch(
          pattern: pattern,
          matchingFactIds: matchingFacts.map((f) => f.factId).toList(),
          matchedAt: _clock.now(),
        ));

        // Update last observed time
        final updatedPattern = pattern.copyWith(
          lastObservedAt: _clock.now(),
          updatedAt: _clock.now(),
        );
        await _storage.savePattern(updatedPattern);
      }
    }

    return matches;
  }

  // =========================================================================
  // Skill Operations
  // =========================================================================

  /// Register a new skill.
  Future<Skill> registerSkill({
    required String workspaceId,
    required String name,
    required String description,
    List<SkillStep> steps = const [],
    List<QualityGate> qualityGates = const [],
    SkillStatus status = SkillStatus.draft,
  }) async {
    final skillId = _generateId('skill');
    final now = _clock.now();

    // A new skill is a draft; it becomes executable by passing validation and
    // its tests (`transitionSkill`). A host that registers an already vetted
    // skill passes the status it has.
    final skill = Skill(
      skillId: skillId,
      workspaceId: workspaceId,
      name: name,
      description: description,
      steps: steps,
      qualityGates: qualityGates,
      status: status,
      createdAt: now,
      updatedAt: now,
    );

    await _storage.saveSkill(skill);
    return skill;
  }

  /// Create a skill, or update the one named by [skillId] (`skill.define`).
  /// Returns the skill and whether it was created.
  Future<(Skill, bool)> defineSkill({
    String? skillId,
    required String workspaceId,
    required String name,
    String description = '',
    String? version,
    required List<SkillStep> steps,
    List<String>? requiredEvidenceTypes,
    List<QualityGate>? qualityGates,
    List<String>? applicability,
    SkillStatus status = SkillStatus.draft,
  }) async {
    final now = _clock.now();
    final existing = skillId == null ? null : await _storage.getSkill(skillId);
    if (existing != null) {
      final updated = existing.copyWith(
        name: name,
        description: description.isEmpty ? existing.description : description,
        version: version,
        steps: steps,
        requiredEvidenceTypes: requiredEvidenceTypes,
        qualityGates: qualityGates,
        applicability: applicability,
        status: status,
        updatedAt: now,
      );
      await _storage.saveSkill(updated);
      return (updated, false);
    }
    final skill = Skill(
      skillId: skillId ?? _generateId('skill'),
      workspaceId: workspaceId,
      name: name,
      description: description,
      version: version ?? '1.0.0',
      steps: steps,
      requiredEvidenceTypes: requiredEvidenceTypes ?? const [],
      qualityGates: qualityGates ?? const [],
      applicability: applicability ?? const [],
      status: status,
      createdAt: now,
      updatedAt: now,
    );
    await _storage.saveSkill(skill);
    return (skill, true);
  }

  /// Get skill by ID.
  Future<Skill?> getSkill(String skillId) {
    return _storage.getSkill(skillId);
  }

  /// Execute a skill through the configured [SkillDispatcher].
  ///
  /// The result's `success` is true only when the dispatcher ran and returned
  /// its output. Without a dispatcher, or when it throws, `success` is false
  /// and `error` says why; nothing is reported as executed that did not run.
  Future<SkillExecutionResult> executeSkill({
    required String skillId,
    required Map<String, dynamic> input,
  }) async {
    final skill = await _storage.getSkill(skillId);
    if (skill == null) {
      throw ArgumentError('Skill not found: $skillId');
    }

    if (!skill.isAvailable) {
      throw StateError('Skill is not available: $skillId');
    }

    final recorder = runService;
    if (recorder != null) {
      final run = await recorder.execute(skillId, input);
      final failure = run.blockReason ?? run.metadata['failure'] as String?;
      return SkillExecutionResult(
        executionId: run.runId,
        skillId: skillId,
        input: input,
        output: run.outputs ?? const {},
        durationMs: (run.finishedAt ?? run.startedAt)
            .difference(run.startedAt)
            .inMilliseconds,
        success: run.status == SkillRunStatus.completed,
        error: run.status == SkillRunStatus.completed ? null : '$failure',
        runId: run.runId,
        status: run.status.name,
      );
    }

    final executionId = _generateId('exec');
    final startTime = _clock.now();

    Map<String, dynamic> output = const {};
    String? error;
    final dispatcher = _dispatcher;
    if (dispatcher == null) {
      error = 'No skill dispatcher is configured; the skill did not run';
    } else {
      try {
        output = await dispatcher(skill, input);
      } catch (e) {
        error = e.toString();
      }
    }

    final duration = _clock.now().difference(startTime);

    return SkillExecutionResult(
      executionId: executionId,
      skillId: skillId,
      input: input,
      output: output,
      durationMs: duration.inMilliseconds,
      success: error == null,
      error: error,
    );
  }

  /// Run a skill to see what it does, without it being available: a draft or
  /// testing skill can be tried, nothing is recorded, and the dispatcher is told
  /// it is a test (`input['dryRun'] == true`) so it can skip side effects. The
  /// result says whether it ran and what it produced.
  Future<SkillExecutionResult> testSkill({
    required String skillId,
    required Map<String, dynamic> input,
  }) async {
    final skill = await _storage.getSkill(skillId);
    if (skill == null) throw ArgumentError('Skill not found: $skillId');
    final executionId = _generateId('exec');
    final started = _clock.now();
    final testInput = {...input, 'dryRun': true};
    Map<String, dynamic> output = const {};
    String? error;
    final dispatcher = _dispatcher;
    if (dispatcher == null) {
      error = 'No skill dispatcher is configured; the skill did not run';
    } else {
      try {
        output = await dispatcher(skill, testInput);
      } catch (e) {
        error = e.toString();
      }
    }
    return SkillExecutionResult(
      executionId: executionId,
      skillId: skillId,
      input: testInput,
      output: output,
      durationMs: _clock.now().difference(started).inMilliseconds,
      success: error == null,
      error: error,
    );
  }

  // =========================================================================
  // Rubric Operations
  // =========================================================================

  /// Create a rubric.
  Future<Rubric> createRubric({
    required String workspaceId,
    required String name,
    required String description,
    required List<RubricDimension> dimensions,
    Map<String, double> weights = const {},
    Map<String, dynamic> thresholds = const {},
  }) async {
    final rubricId = _generateId('rub');
    final now = _clock.now();

    final rubric = Rubric(
      rubricId: rubricId,
      workspaceId: workspaceId,
      name: name,
      description: description,
      dimensions: dimensions,
      weights: weights,
      thresholds: thresholds,
      status: RubricStatus.active,
      createdAt: now,
      updatedAt: now,
    );

    await _storage.saveRubric(rubric);
    return rubric;
  }

  /// Create a rubric, or update the one named by [rubricId]
  /// (`rubric.define`). Returns the rubric and whether it was created.
  Future<(Rubric, bool)> defineRubric({
    String? rubricId,
    required String workspaceId,
    required String name,
    String description = '',
    String? version,
    required List<RubricDimension> dimensions,
    required Map<String, double> weights,
    Map<String, dynamic>? thresholds,
    String? policyBinding,
    RubricStatus status = RubricStatus.draft,
  }) async {
    final now = _clock.now();
    final existing =
        rubricId == null ? null : await _storage.getRubric(rubricId);
    if (existing != null) {
      final updated = existing.copyWith(
        name: name,
        description: description.isEmpty ? existing.description : description,
        version: version,
        dimensions: dimensions,
        weights: weights,
        thresholds: thresholds,
        policyBinding: policyBinding,
        status: status,
        updatedAt: now,
      );
      await _storage.saveRubric(updated);
      return (updated, false);
    }
    final rubric = Rubric(
      rubricId: rubricId ?? _generateId('rub'),
      workspaceId: workspaceId,
      name: name,
      description: description,
      version: version ?? '1.0.0',
      dimensions: dimensions,
      weights: weights,
      thresholds: thresholds ?? const {},
      policyBinding: policyBinding,
      status: status,
      createdAt: now,
      updatedAt: now,
    );
    await _storage.saveRubric(rubric);
    return (rubric, true);
  }

  /// Get rubric by ID.
  Future<Rubric?> getRubric(String rubricId) {
    return _storage.getRubric(rubricId);
  }

  // =========================================================================
  // Evaluation Operations
  // =========================================================================

  /// Evaluate [input] against a rubric. The evaluation is deterministic and
  /// reproducible: no model is consulted and nothing random or time-dependent
  /// enters the score. The same rubric version, [asOf], [policyVersion] and
  /// input give the same run: the run's idempotency key is a SHA-256 of them
  /// and an evaluation with that key that already completed is returned
  /// instead of a new one.
  ///
  /// A dimension is scored from, in order: a boolean dimension (1 when the
  /// input has a target); `input.params['measurements'][dimensionId]` (a value
  /// the caller measured, in the dimension's range); the meter registered for
  /// its `measurementMethod`; otherwise it cannot be measured and scores 0
  /// with an observation saying so. Scores are 0..1 (a value in the
  /// dimension's `minScore..maxScore` is scaled), the total is their weighted
  /// mean, and each finding cites the input facts and views as its references.
  Future<EvaluationRun> evaluate({
    required String workspaceId,
    required String rubricId,
    required EvaluationInput input,
    String evaluator = 'automated',
    DateTime? asOf,
    Period? period,
    String? rubricVersion,
    String? idempotencyKey,
    String policyVersion = '1.0.0',
  }) async {
    final rubric = await _storage.getRubric(rubricId);
    if (rubric == null) {
      throw ArgumentError('Rubric not found: $rubricId');
    }
    if (rubricVersion != null && rubricVersion != rubric.version) {
      throw ArgumentError(
          'Rubric not found: $rubricId version $rubricVersion (this is ${rubric.version})');
    }
    final at = (asOf ?? _clock.now()).toUtc();
    final key = idempotencyKey ??
        sha256
            .convert(utf8.encode(jsonEncode([
              rubric.rubricId,
              rubric.version,
              at.toIso8601String(),
              if (period != null)
                [period.start.toIso8601String(), period.end.toIso8601String()],
              policyVersion,
              _canonical(input.toJson()),
            ])))
            .toString();
    for (final prior in await _storage
        .queryEvaluationRuns(EvaluationRunQuery(workspaceId: workspaceId))) {
      if (prior.idempotencyKey == key &&
          prior.status == EvaluationStatus.completed) {
        return prior;
      }
    }

    final dimensionScores = <String, double>{};
    final findings = <Finding>[];
    final refs = [...input.factIds, ...input.viewIds];
    for (final dimension in rubric.dimensions) {
      final score = await _evaluateDimension(dimension, input);
      dimensionScores[dimension.dimensionId] = score ?? 0.0;
      findings.add(Finding(
        findingId: '${dimension.dimensionId}:${findings.length + 1}',
        findingType: score == null
            ? FindingType.observation
            : score >= 0.8
                ? FindingType.strength
                : score < 0.5
                    ? FindingType.weakness
                    : FindingType.observation,
        dimensionId: dimension.dimensionId,
        description: score == null
            ? '${dimension.name} could not be measured'
            : '${dimension.name} scored ${score.toStringAsFixed(2)}',
        supportingRefs: refs,
      ));
    }

    final totalScore = _calculateTotalScore(dimensionScores, rubric.weights);
    final grade = _determineGrade(totalScore, rubric.thresholds);
    final run = EvaluationRun(
      evaluationId: _generateId('eval'),
      workspaceId: workspaceId,
      rubricId: rubric.rubricId,
      rubricVersion: rubric.version,
      policyVersion: policyVersion,
      asOf: at,
      input: input,
      output: EvaluationOutput(
        dimensionScores: dimensionScores,
        totalScore: totalScore,
        grade: grade,
        findings: findings,
        evidenceRefs: refs,
      ),
      period: period,
      idempotencyKey: key,
      status: EvaluationStatus.completed,
      createdAt: at,
      completedAt: at,
    );

    await _storage.saveEvaluationRun(run);
    return run;
  }

  /// Maps with sorted keys, recursively, so equal input encodes equally.
  static Object? _canonical(Object? v) {
    if (v is Map) {
      final keys = v.keys.map((k) => '$k').toList()..sort();
      return {for (final k in keys) k: _canonical(v[k])};
    }
    if (v is List) return [for (final e in v) _canonical(e)];
    return v;
  }

  /// Get evaluation run by ID.
  Future<EvaluationRun?> getEvaluationRun(String runId) {
    return _storage.getEvaluationRun(runId);
  }

  /// Get evaluation runs for skill.
  Future<List<EvaluationRun>> getEvaluationRunsForSkill(String skillId) {
    return _storage.getEvaluationRunsForSkill(skillId);
  }

  // =========================================================================
  // Private Methods
  // =========================================================================

  List<Fact> _matchPattern(Pattern pattern, List<Fact> facts) {
    // Simple pattern matching based on features
    if (pattern.features.isEmpty) return [];

    return facts.where((fact) {
      // Match by fact type if specified in features
      final targetTypes = pattern.features['factTypes'];
      if (targetTypes is List && targetTypes.isNotEmpty) {
        if (!targetTypes.contains(fact.factType)) return false;
      }

      return true;
    }).toList();
  }

  /// The dimension's score in 0..1, or null when it cannot be measured.
  Future<double?> _evaluateDimension(
    RubricDimension dimension,
    EvaluationInput input,
  ) async {
    if (dimension.measurementType == MeasurementType.boolean) {
      return input.targetId != null ? 1.0 : 0.0;
    }
    double? raw;
    final given =
        (input.params['measurements'] as Map?)?[dimension.dimensionId];
    if (given is num) {
      raw = given.toDouble();
    } else {
      raw = await _meters[dimension.measurementMethod]?.call(dimension, input);
    }
    if (raw == null) return null;
    final span = dimension.maxScore - dimension.minScore;
    final scaled = span <= 0 ? raw : (raw - dimension.minScore) / span;
    return scaled.clamp(0.0, 1.0);
  }

  double _calculateTotalScore(
    Map<String, double> dimensionScores,
    Map<String, double> weights,
  ) {
    if (dimensionScores.isEmpty) return 0.0;

    if (weights.isEmpty) {
      // Equal weighting
      return dimensionScores.values.fold(0.0, (sum, s) => sum + s) /
          dimensionScores.length;
    }

    // Weighted score
    var totalWeight = 0.0;
    var weightedSum = 0.0;
    for (final entry in dimensionScores.entries) {
      final weight = weights[entry.key] ?? 1.0;
      weightedSum += entry.value * weight;
      totalWeight += weight;
    }
    return totalWeight > 0 ? weightedSum / totalWeight : 0.0;
  }

  String _determineGrade(double totalScore, Map<String, dynamic> thresholds) {
    final passingThreshold = thresholds['pass'] as num? ?? 0.7;
    if (totalScore >= 0.9) return 'A';
    if (totalScore >= 0.8) return 'B';
    if (totalScore >= passingThreshold) return 'C';
    if (totalScore >= 0.5) return 'D';
    return 'F';
  }

  String _generateId(String prefix) => _ids.generate(prefix);
}

/// Pattern match result.
class PatternMatch {
  /// Matched pattern.
  final Pattern pattern;

  /// Matching fact IDs.
  final List<String> matchingFactIds;

  /// When pattern was matched.
  final DateTime matchedAt;

  const PatternMatch({
    required this.pattern,
    required this.matchingFactIds,
    required this.matchedAt,
  });
}

/// Skill execution result.
/// What deprecating a pattern did.
class PatternDeprecation {
  const PatternDeprecation(this.record, this.affectedSkills);
  final Map<String, dynamic> record;
  final List<({String skillId, String action, String? newPatternId})>
      affectedSkills;
}

class SkillExecutionResult {
  /// Execution ID.
  final String executionId;

  /// Skill ID.
  final String skillId;

  /// Input data.
  final Map<String, dynamic> input;

  /// Output data.
  final Map<String, dynamic> output;

  /// Duration in milliseconds.
  final int durationMs;

  /// Whether execution succeeded.
  final bool success;

  /// Error message if failed.
  final String? error;

  const SkillExecutionResult({
    required this.executionId,
    required this.skillId,
    required this.input,
    required this.output,
    required this.durationMs,
    required this.success,
    this.error,
    this.runId,
    this.status,
  });

  /// The recorded run, when run storage is configured.
  final String? runId;

  /// `completed`, `failed` or `blocked` when the execution was recorded.
  final String? status;
}
