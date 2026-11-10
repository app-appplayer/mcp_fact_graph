/// SkillPromotionService - the path from a pattern to a published skill
/// (spec 07): confirm the pattern, codify it into a draft skill with a rubric,
/// activate it on trial results, publish it, and feed evaluations back.
///
/// The engine decides and records. Running a skill, counting its runs and
/// scoring it against a rubric are done where skills execute (the host's
/// runtime), which passes the results in as [SkillTrialStats] /
/// [SkillPublishStats] and [EvaluationRun]s; nothing here executes a skill.
library;

import 'dart:convert';
import 'dart:math' as math;

import 'package:crypto/crypto.dart';

import '../domain/entities/evaluation_run.dart';
import '../domain/entities/pattern.dart';
import '../domain/entities/rubric.dart';
import '../domain/entities/skill.dart';
import '../domain/entities/skill_run.dart' as runs;
import '../ports/storage_port.dart';
import 'id_generator.dart';
import 'skill_ops_service.dart';

// ---- confirmation ---------------------------------------------------------------------

enum ConfirmationOutcome {
  /// Confirmed without a person.
  confirmed,

  /// Needs a person's decision (`approvePattern` / `rejectPattern`).
  needsReview,

  /// Keep observing.
  needsMoreData,
}

class PatternConfirmationResult {
  const PatternConfirmationResult({
    required this.outcome,
    required this.score,
    this.eligibleForPromotion = false,
  });

  final ConfirmationOutcome outcome;
  final double score;

  /// Confirmed and scoring high enough to become a skill.
  final bool eligibleForPromotion;
}

// ---- codification ------------------------------------------------------------------------

/// A skill as read off a pattern, before it is saved.
class SkillCodification {
  const SkillCodification({
    required this.patternId,
    required this.skillName,
    required this.skillDescription,
    required this.steps,
    required this.requiredEvidenceTypes,
    required this.qualityGates,
    required this.applicability,
  });

  final String patternId;
  final String skillName;
  final String skillDescription;
  final List<SkillStep> steps;
  final List<String> requiredEvidenceTypes;
  final List<QualityGate> qualityGates;
  final List<String> applicability;
}

List<String> _strings(Object? v) =>
    v is List ? [for (final e in v) '$e'] : (v is String ? [v] : const []);

/// Read a pattern into a skill: a step to check the time window when the
/// pattern has a `timeRange`, a step that applies its `category`, and a warning
/// gate on 80% of the pattern's confidence. Evidence types come from
/// `features['evidenceTypes']`, applicability from `features['factTypes']`
/// (else `features['factType']`).
SkillCodification codifyPattern(Pattern pattern) {
  final steps = <SkillStep>[];
  final f = pattern.features;
  if (f.containsKey('timeRange')) {
    steps.add(SkillStep(
      stepId: 'step-${steps.length + 1}',
      order: steps.length + 1,
      name: 'Check Time Window',
      description: 'Verify action is within preferred time range',
      checkpointCondition: 'isInTimeRange(${f['timeRange']})',
    ));
  }
  if (f.containsKey('category')) {
    steps.add(SkillStep(
      stepId: 'step-${steps.length + 1}',
      order: steps.length + 1,
      name: 'Apply Category',
      description: 'Classify according to learned pattern',
      outputs: {'category': f['category']},
    ));
  }
  return SkillCodification(
    patternId: pattern.patternId,
    skillName: 'Auto: ${pattern.name}',
    skillDescription: pattern.description,
    steps: steps,
    requiredEvidenceTypes: _strings(f['evidenceTypes']),
    qualityGates: [
      QualityGate(
        gateId: 'gate-confidence',
        name: 'Pattern Match Confidence',
        condition: 'matchScore >= ${pattern.confidence * 0.8}',
        onFailure: GateAction.warn,
      ),
    ],
    applicability: _strings(f['factTypes'] ?? f['factType']),
  );
}

/// The rubric for a pattern-derived skill: accuracy (0.4), evidence coverage
/// (0.3) and success rate (0.3) on a 0..100 scale; pass at 70, excellent at 90.
Rubric generateRubricFromPattern(Pattern pattern, {DateTime? now}) {
  final at = now ?? DateTime.now();
  return Rubric(
    rubricId: generateId('rub'),
    workspaceId: pattern.workspaceId,
    name: 'Auto: ${pattern.name} Evaluation',
    description: 'Auto-generated rubric for pattern-derived skill',
    version: '1.0.0',
    dimensions: const [
      RubricDimension(
        dimensionId: 'accuracy',
        name: 'Pattern Match Accuracy',
        description: 'How accurately does the skill match the original pattern',
        measurementMethod: 'pattern_similarity',
        maxScore: 100,
        levels: [
          ScoreLevel(
              label: 'Excellent',
              minScore: 90,
              maxScore: 100,
              description: 'Matches the pattern almost always'),
          ScoreLevel(
              label: 'Good',
              minScore: 70,
              maxScore: 89,
              description: 'Matches the pattern in most cases'),
          ScoreLevel(
              label: 'Fair',
              minScore: 50,
              maxScore: 69,
              description: 'Matches the pattern about half the time'),
          ScoreLevel(
              label: 'Poor',
              minScore: 0,
              maxScore: 49,
              description: 'Rarely matches the pattern'),
        ],
      ),
      RubricDimension(
        dimensionId: 'evidence_coverage',
        name: 'Evidence Coverage',
        description: 'Percentage of required evidence types provided',
        measurementMethod: 'evidence_check',
        maxScore: 100,
      ),
      RubricDimension(
        dimensionId: 'success_rate',
        name: 'Execution Success Rate',
        description: 'Percentage of runs completed without failure',
        measurementMethod: 'run_statistics',
        maxScore: 100,
      ),
    ],
    weights: const {
      'accuracy': 0.4,
      'evidence_coverage': 0.3,
      'success_rate': 0.3,
    },
    thresholds: const {'pass': 70, 'excellent': 90},
    status: RubricStatus.active,
    createdAt: at,
    updatedAt: at,
  );
}

// ---- activation and publishing ------------------------------------------------------------

/// What trial runs of a draft skill showed; counted by the host.
class SkillTrialStats {
  const SkillTrialStats({
    this.successfulDryRuns = 0,
    this.gateBlocks = 0,
    this.ownerReviewed = false,
    this.rubricScore,
  });

  final int successfulDryRuns;
  final int gateBlocks;

  /// Only required when the skill has an owner.
  final bool ownerReviewed;

  /// 0..100 on the associated rubric; only required when there is one.
  final double? rubricScore;
}

/// What the live runs of an active skill showed.
class SkillPublishStats {
  const SkillPublishStats({
    this.successfulRuns = 0,
    this.totalRuns = 0,
    this.failuresLast7Days = 0,
    this.averageRubricScore,
  });

  final int successfulRuns, totalRuns, failuresLast7Days;

  /// 0..100.
  final double? averageRubricScore;

  double get successRate => totalRuns == 0 ? 0 : successfulRuns / totalRuns;
}

/// Whether criteria are met, and which are not.
class CriteriaCheck {
  const CriteriaCheck(this.unmet);

  final List<String> unmet;
  bool get met => unmet.isEmpty;
}

/// Draft → active: at least 3 successful dry runs, no gate blocks, the owner's
/// review when there is an owner, at least 70 on the rubric when there is one.
CriteriaCheck activationCriteria(Skill skill, SkillTrialStats s) =>
    CriteriaCheck([
      if (s.successfulDryRuns < 3)
        'needs at least 3 successful dry runs (has ${s.successfulDryRuns})',
      if (s.gateBlocks > 0) 'has ${s.gateBlocks} quality gate blocks',
      if (skill.owner != null && !s.ownerReviewed) 'owner has not reviewed it',
      if (s.rubricScore != null && s.rubricScore! < 70)
        'rubric score ${s.rubricScore} is below 70',
    ]);

/// Active → published: at least 10 successful runs, 85% success rate, 75 average
/// on the rubric (when scored), no failure in the last 7 days, and a
/// description of at least 50 characters.
CriteriaCheck publishCriteria(Skill skill, SkillPublishStats s) =>
    CriteriaCheck([
      if (skill.status != SkillStatus.active)
        'skill is ${skill.status.name}, not active',
      if (s.successfulRuns < 10)
        'needs at least 10 successful runs (has ${s.successfulRuns})',
      if (s.successRate < 0.85)
        'success rate ${(s.successRate * 100).toStringAsFixed(0)}% is below 85%',
      if (s.averageRubricScore != null && s.averageRubricScore! < 75)
        'average rubric score ${s.averageRubricScore} is below 75',
      if (s.failuresLast7Days > 0)
        '${s.failuresLast7Days} failures in the last 7 days',
      if (skill.description.length < 50) 'description is under 50 characters',
    ]);

enum VersionChange { breaking, feature, fix }

/// The next semantic version: breaking raises the major, a feature the minor, a
/// fix the patch.
String nextSkillVersion(String current, VersionChange change) {
  final p = current.split('.').map((e) => int.tryParse(e) ?? 0).toList();
  while (p.length < 3) {
    p.add(0);
  }
  return switch (change) {
    VersionChange.breaking => '${p[0] + 1}.0.0',
    VersionChange.feature => '${p[0]}.${p[1] + 1}.0',
    VersionChange.fix => '${p[0]}.${p[1]}.${p[2] + 1}',
  };
}

// ---- bundle export -----------------------------------------------------------------------

/// Where a bundle came from and a hash to check it by (spec 07 §7.1).
class ExportMetadata {
  const ExportMetadata({
    required this.bundleVersion,
    required this.exportedAt,
    required this.sourceWorkspace,
    required this.integrity,
    this.dependencies = const [],
  });

  final String bundleVersion;
  final DateTime exportedAt;
  final String sourceWorkspace;

  /// `sha256:` hash of the skill, rubric and source pattern as exported.
  final String integrity;
  final List<String> dependencies;
}

/// A skill ready to be published: the skill, its rubric, the pattern it was
/// codified from and its quality gates.
class SkillBundleExport {
  const SkillBundleExport({
    required this.skill,
    this.rubric,
    this.sourcePattern,
    required this.gates,
    required this.metadata,
  });

  final Skill skill;
  final Rubric? rubric;
  final Pattern? sourcePattern;
  final List<QualityGate> gates;
  final ExportMetadata metadata;

  Map<String, dynamic> toJson() => {
        'skill': skill.toJson(),
        if (rubric != null) 'rubric': rubric!.toJson(),
        if (sourcePattern != null) 'sourcePattern': sourcePattern!.toJson(),
        'gates': [for (final g in gates) g.toJson()],
        'metadata': {
          'bundleVersion': metadata.bundleVersion,
          'exportedAt': metadata.exportedAt.toUtc().toIso8601String(),
          'sourceWorkspace': metadata.sourceWorkspace,
          'integrity': metadata.integrity,
          'dependencies': metadata.dependencies,
        },
      };

  /// Whether the hash in the metadata matches the content.
  bool get intact =>
      metadata.integrity == bundleIntegrity(skill, rubric, sourcePattern);
}

/// The integrity hash of a bundle's content.
String bundleIntegrity(Skill skill, Rubric? rubric, Pattern? pattern) {
  final body = jsonEncode({
    'skill': skill.toJson(),
    if (rubric != null) 'rubric': rubric.toJson(),
    if (pattern != null) 'sourcePattern': pattern.toJson(),
  });
  return 'sha256:${sha256.convert(utf8.encode(body))}';
}

// ---- improvement --------------------------------------------------------------------------

enum SuggestionType { stepImprovement, gateAdjustment, skillUpdate }

class ImprovementSuggestion {
  const ImprovementSuggestion({
    required this.type,
    required this.reason,
    required this.suggestedAction,
    this.targetStep,
    this.targetGate,
    this.newPatternId,
    this.confidence = 0.5,
  });

  final SuggestionType type;
  final String? targetStep, targetGate, newPatternId;
  final String reason, suggestedAction;
  final double confidence;
}

/// Read recent runs of a skill: a step that failed at least 3 times is worth
/// reviewing; a gate that blocked at least 5 runs is worth relaxing.
List<ImprovementSuggestion> analyzeSkillRuns(List<runs.SkillRun> history) {
  final out = <ImprovementSuggestion>[];
  final failedAt = <String, int>{};
  for (final r
      in history.where((r) => r.status == runs.SkillRunStatus.failed)) {
    for (final s
        in r.stepExecutions.where((s) => s.status == runs.StepStatus.failed)) {
      failedAt[s.stepName] = (failedAt[s.stepName] ?? 0) + 1;
    }
  }
  failedAt.forEach((step, n) {
    if (n >= 3) {
      out.add(ImprovementSuggestion(
        type: SuggestionType.stepImprovement,
        targetStep: step,
        reason: 'Step failed $n times',
        suggestedAction: 'Review step conditions or add retry logic',
        confidence: math.min(0.5 + n * 0.05, 0.95),
      ));
    }
  });
  final blockedBy = <String, int>{};
  for (final r
      in history.where((r) => r.status == runs.SkillRunStatus.blocked)) {
    for (final g in r.gateChecks
        .where((g) => !g.passed && g.actionTaken == runs.GateAction.block)) {
      blockedBy[g.gateName] = (blockedBy[g.gateName] ?? 0) + 1;
    }
  }
  blockedBy.forEach((gate, n) {
    if (n >= 5) {
      out.add(ImprovementSuggestion(
        type: SuggestionType.gateAdjustment,
        targetGate: gate,
        reason: 'Gate blocked $n runs',
        suggestedAction: 'Consider relaxing gate condition or changing to warn',
        confidence: math.min(0.5 + n * 0.03, 0.9),
      ));
    }
  });
  return out;
}

/// Patterns that are clearly better than the one [skill] was built from (by
/// more than 0.1 confidence) are suggested as an update.
List<ImprovementSuggestion> suggestSkillUpdates(
    Skill skill, Iterable<Pattern> candidates) {
  final base = (skill.metadata['sourcePatternConfidence'] as num?)?.toDouble();
  if (base == null) return const [];
  return [
    for (final p in candidates)
      if (p.patternId != skill.metadata['sourcePatternId'] &&
          p.confidence > base + 0.1)
        ImprovementSuggestion(
          type: SuggestionType.skillUpdate,
          newPatternId: p.patternId,
          reason: 'Found higher-confidence pattern',
          suggestedAction: 'Rebuild the skill from ${p.patternId}',
          confidence: p.confidence - base,
        ),
  ];
}

// ---- the service -----------------------------------------------------------------------------

class SkillPromotionService {
  SkillPromotionService({
    required SkillOpsService skillOps,
    required SkillOpsStoragePort storage,
    this.deprecationThreshold = 0.20,
    DateTime Function()? clock,
  })  : _ops = skillOps,
        _storage = storage,
        _clock = clock ?? DateTime.now;

  final SkillOpsService _ops;
  final SkillOpsStoragePort _storage;

  /// A codified pattern whose confidence falls below this is deprecated after
  /// a poor evaluation.
  final double deprecationThreshold;
  final DateTime Function() _clock;

  static const _key = 'promotion';

  Future<Pattern> _pattern(String id) async {
    final p = await _storage.getPattern(id);
    if (p == null) throw ArgumentError('Pattern not found: $id');
    return p;
  }

  Future<Skill> _skill(String id) async {
    final s = await _storage.getSkill(id);
    if (s == null) throw ArgumentError('Skill not found: $id');
    return s;
  }

  // ---- stage 2: confirmation -----------------------------------------------------------

  /// Score a proposed pattern and act on it: confirmed when it may be
  /// confirmed without a person; marked for review when its score is at least
  /// 0.5 but not enough; otherwise left to be observed more.
  Future<PatternConfirmationResult> confirmPattern(String patternId,
      {DateTime? asOf}) async {
    final before = await _pattern(patternId);
    if (before.status != PatternStatus.proposed) {
      throw StateError(
          'Pattern $patternId is ${before.status.name}; only a proposed pattern is confirmed');
    }
    final actions = await _ops.patternActions(patternId, asOf: asOf);
    final score = actions.result.score;
    if (actions.autoConfirm) {
      await _ops.transitionPattern(patternId, 'confirmation.received',
          guardHolds: true, reason: 'score ${score.toStringAsFixed(2)}');
      // Promotion is judged on the confirmed pattern.
      final confirmed = await _ops.patternActions(patternId, asOf: asOf);
      return PatternConfirmationResult(
        outcome: ConfirmationOutcome.confirmed,
        score: score,
        eligibleForPromotion: confirmed.promoteToSkill,
      );
    }
    final p = await _pattern(patternId);
    if (score >= 0.5) {
      await _storage.savePattern(p.copyWith(metadata: {
        ...p.metadata,
        _key: {
          'reviewRequestedAt': _clock().toIso8601String(),
          'score': score,
        },
      }));
      return PatternConfirmationResult(
          outcome: ConfirmationOutcome.needsReview, score: score);
    }
    return PatternConfirmationResult(
        outcome: ConfirmationOutcome.needsMoreData, score: score);
  }

  /// Proposed patterns waiting for a person.
  Future<List<Pattern>> pendingReviews(String workspaceId) async {
    final all = await _storage.queryPatterns(
        PatternQuery(workspaceId: workspaceId, status: PatternStatus.proposed));
    return [
      for (final p in all)
        if (p.metadata[_key] is Map &&
            (p.metadata[_key] as Map)['reviewRequestedAt'] != null)
          p,
    ];
  }

  /// A person confirms a pattern the score left to them.
  Future<Pattern> approvePattern(String patternId, {String? reason}) =>
      _ops.transitionPattern(patternId, 'confirmation.received',
          guardHolds: true, reason: reason ?? 'approved by a person');

  /// A person rejects a proposed pattern.
  Future<Pattern> rejectPattern(String patternId, {String? reason}) =>
      _ops.transitionPattern(patternId, 'rejection.received',
          reason: reason ?? 'rejected by a person');

  // ---- stage 3 and 4: skill and rubric ---------------------------------------------------

  /// Codify a confirmed pattern into a draft skill that remembers where it came
  /// from (`metadata['sourcePatternId']`, `sourcePatternConfidence`); the
  /// pattern becomes `codified`. A pattern is codified once.
  Future<Skill> createSkillFromPattern(String patternId) async {
    final pattern = await _pattern(patternId);
    if (pattern.status != PatternStatus.confirmed) {
      throw StateError(
          'Pattern $patternId is ${pattern.status.name}; only a confirmed pattern is codified');
    }
    final c = codifyPattern(pattern);
    final skill = await _ops.registerSkill(
      workspaceId: pattern.workspaceId,
      name: c.skillName,
      description: c.skillDescription,
      steps: c.steps,
      qualityGates: c.qualityGates,
    );
    final stored = skill.copyWith(
      version: '1.0.0',
      requiredEvidenceTypes: c.requiredEvidenceTypes,
      applicability: c.applicability,
      metadata: {
        ...skill.metadata,
        'sourcePatternId': pattern.patternId,
        'sourcePatternConfidence': pattern.confidence,
      },
    );
    await _storage.saveSkill(stored);
    await _ops.transitionPattern(patternId, 'skill.generated',
        guardHolds: true, reason: 'skill ${stored.skillId}');
    return stored;
  }

  /// Generate and save the rubric of a pattern-derived skill and link it
  /// (`metadata['rubricId']`).
  Future<Rubric> createRubricForSkill(String skillId) async {
    final skill = await _skill(skillId);
    final patternId = skill.metadata['sourcePatternId'] as String?;
    if (patternId == null) {
      throw StateError('Skill $skillId was not made from a pattern');
    }
    final rubric =
        generateRubricFromPattern(await _pattern(patternId), now: _clock());
    await _storage.saveRubric(rubric);
    await _storage.saveSkill(skill
        .copyWith(metadata: {...skill.metadata, 'rubricId': rubric.rubricId}));
    return rubric;
  }

  // ---- activation and publishing -----------------------------------------------------------

  /// Move a draft skill to `active` when the trial results meet
  /// [activationCriteria] (draft → testing → active). Otherwise nothing
  /// changes and the unmet criteria are returned.
  Future<CriteriaCheck> activateSkill(
      String skillId, SkillTrialStats stats) async {
    final skill = await _skill(skillId);
    final check = activationCriteria(skill, stats);
    if (!check.met) return check;
    if (skill.status == SkillStatus.draft) {
      await _ops.transitionSkill(skillId, 'validation.passed',
          guardHolds: true, reason: 'trial results accepted');
    }
    await _ops.transitionSkill(skillId, 'tests.passed',
        guardHolds: true, reason: 'activation criteria met');
    return check;
  }

  /// Publish an active skill when the live results meet [publishCriteria].
  /// Otherwise nothing changes and the unmet criteria are returned.
  Future<CriteriaCheck> publishSkill(
      String skillId, SkillPublishStats stats) async {
    final skill = await _skill(skillId);
    final check = publishCriteria(skill, stats);
    if (!check.met) return check;
    await _ops.transitionSkill(skillId, 'publish.requested',
        guardHolds: true, reason: 'publishing criteria met');
    return check;
  }

  // ---- bundle export -----------------------------------------------------------------------

  /// Export an active or published skill with its rubric and source pattern.
  /// A draft or testing skill is not exported.
  Future<SkillBundleExport> exportBundle(String skillId) async {
    final skill = await _skill(skillId);
    if (skill.status != SkillStatus.active &&
        skill.status != SkillStatus.published) {
      throw StateError(
          'Skill $skillId is ${skill.status.name}; only an active or published skill is exported');
    }
    final rubricId = skill.metadata['rubricId'] as String?;
    final patternId = skill.metadata['sourcePatternId'] as String?;
    final rubric = rubricId == null ? null : await _storage.getRubric(rubricId);
    final pattern =
        patternId == null ? null : await _storage.getPattern(patternId);
    return SkillBundleExport(
      skill: skill,
      rubric: rubric,
      sourcePattern: pattern,
      gates: skill.qualityGates,
      metadata: ExportMetadata(
        bundleVersion: skill.version,
        exportedAt: _clock(),
        sourceWorkspace: skill.workspaceId,
        integrity: bundleIntegrity(skill, rubric, pattern),
        dependencies: [if (rubricId != null) 'rubric:$rubricId'],
      ),
    );
  }

  // ---- feedback --------------------------------------------------------------------------------

  /// Feed an evaluation of a skill back to the pattern it came from: a total
  /// of 90 or more raises its confidence by 0.05 (up to 1); under 60 lowers it
  /// by 0.1 (not below 0.3) and, if that leaves it below the deprecation
  /// threshold, deprecates a codified pattern. Returns the pattern, or null
  /// when the evaluation is not of a pattern-derived skill.
  Future<Pattern?> processEvaluation(EvaluationRun evaluation) async {
    final skillId = evaluation.input.targetId;
    if (skillId == null) return null;
    final skill = await _storage.getSkill(skillId);
    final patternId = skill?.metadata['sourcePatternId'] as String?;
    if (patternId == null) return null;
    var pattern = await _pattern(patternId);
    final score = evaluation.output.totalScore;
    if (score >= 90) {
      pattern = pattern.copyWith(
          confidence: math.min(1.0, pattern.confidence + 0.05),
          updatedAt: _clock());
    } else if (score < 60) {
      pattern = pattern.copyWith(
          confidence: math.max(0.3, pattern.confidence - 0.1),
          updatedAt: _clock());
    } else {
      return pattern;
    }
    await _storage.savePattern(pattern);
    if (score < 60 &&
        pattern.confidence < deprecationThreshold &&
        pattern.status == PatternStatus.codified) {
      return _ops.transitionPattern(patternId, 'deprecation.triggered',
          guardHolds: true, reason: 'evaluation score $score');
    }
    return pattern;
  }
}
