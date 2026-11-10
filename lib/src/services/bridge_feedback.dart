/// The feedback half of the L2/L3 bridge (spec 13): what learning sends back
/// down (patterns and evaluations to classifications, skill runs to facts and
/// summaries) and how patterns age out.
///
/// Deciding that a skill's output confirms a fact, or drifts from a summary, is
/// the host's analysis (it needs a model or matching rules); these services take
/// those findings and apply them to the stores.
library;

import 'dart:math' as math;

import '../domain/entities/classification.dart';
import '../domain/entities/evaluation_run.dart';
import '../domain/entities/pattern.dart';
import '../ports/storage_port.dart';
import '../state/state_machine.dart';
import '../state/transitions.dart';
import 'summary_refresh_service.dart';

// ---- L3 -> L1 --------------------------------------------------------------------------

enum ClassificationFeedbackAction { strengthen, flagForReview, proposeNew }

class ClassificationFeedback {
  const ClassificationFeedback({
    required this.action,
    required this.reason,
    this.classificationId,
    this.proposedCategoryId,
    this.before,
    this.after,
    this.applied = false,
  });

  final ClassificationFeedbackAction action;
  final String reason;
  final String? classificationId;
  final String? proposedCategoryId;

  /// The classification's confidence before and after (for a strengthening).
  final Map<String, dynamic>? before, after;

  /// Whether the change was made (false when only proposed).
  final bool applied;
}

/// A dimension that keeps scoring badly across evaluations.
class SystematicError {
  const SystematicError(this.dimensionId, this.occurrences, this.averageScore);

  final String dimensionId;
  final int occurrences;
  final double averageScore;
}

/// Dimensions scored under [belowScore] in at least [minOccurrences] of the
/// evaluations, which points at the policy rather than a single run.
List<SystematicError> detectSystematicErrors(
  Iterable<EvaluationRun> evaluations, {
  double belowScore = 60,
  int minOccurrences = 3,
}) {
  final scores = <String, List<double>>{};
  for (final e in evaluations) {
    e.output.dimensionScores.forEach((d, s) {
      if (s < belowScore) scores.putIfAbsent(d, () => []).add(s);
    });
  }
  return [
    for (final entry in scores.entries)
      if (entry.value.length >= minOccurrences)
        SystematicError(entry.key, entry.value.length,
            entry.value.reduce((a, b) => a + b) / entry.value.length),
  ]..sort((a, b) => b.occurrences.compareTo(a.occurrences));
}

class PatternToClassificationFeedback {
  PatternToClassificationFeedback({
    required ClassificationStoragePort classifications,
    this.strengthenBy = 0.05,
    DateTime Function()? clock,
  })  : _classifications = classifications,
        _clock = clock ?? DateTime.now;

  final ClassificationStoragePort _classifications;
  final double strengthenBy;
  final DateTime Function() _clock;

  /// A pattern was confirmed. When it records a `taxonomyId` and `categoryId`
  /// in its features, the classifications of its supporting facts in that
  /// taxonomy are checked: those with the same category are strengthened
  /// (confidence +0.05, the pattern added to their evidence); those with
  /// another are flagged for review (returned, nothing changed). When the
  /// pattern's category is not [knownCategories], a new classification is
  /// proposed.
  Future<List<ClassificationFeedback>> onPatternConfirmed(
    Pattern pattern, {
    Set<String>? knownCategories,
    bool apply = true,
  }) async {
    final taxonomy = pattern.features['taxonomyId'] as String?;
    final category = pattern.features['categoryId'] as String?;
    if (taxonomy == null || category == null) return const [];
    final out = <ClassificationFeedback>[];
    for (final factId in pattern.supportingFactIds) {
      for (final c in await _classifications.getClassificationsForTarget(
          'fact', factId)) {
        if (c.taxonomyId != taxonomy ||
            c.status == ClassificationStatus.reclassified) {
          continue;
        }
        if (c.categoryId == category) {
          final ref = 'pattern:${pattern.patternId}';
          final raised = math.min(c.confidence + strengthenBy, 1.0);
          final already = c.evidenceRefs.contains(ref);
          if (apply && !already) {
            await _classifications.saveClassification(c.copyWith(
              confidence: raised,
              evidenceRefs: [...c.evidenceRefs, ref],
              updatedAt: _clock(),
            ));
          }
          out.add(ClassificationFeedback(
            action: ClassificationFeedbackAction.strengthen,
            classificationId: c.classificationId,
            reason: 'pattern ${pattern.patternId} agrees',
            before: {'confidence': c.confidence},
            after: {'confidence': already ? c.confidence : raised},
            applied: apply && !already,
          ));
        } else {
          out.add(ClassificationFeedback(
            action: ClassificationFeedbackAction.flagForReview,
            classificationId: c.classificationId,
            reason: 'pattern ${pattern.patternId} says $category, '
                'classification says ${c.categoryId}',
          ));
        }
      }
    }
    if (knownCategories != null && !knownCategories.contains(category)) {
      out.add(ClassificationFeedback(
        action: ClassificationFeedbackAction.proposeNew,
        proposedCategoryId: category,
        reason: 'pattern ${pattern.patternId} suggests a new category',
      ));
    }
    return out;
  }
}

// ---- L3 -> L2 --------------------------------------------------------------------------

/// One finding from a skill run about the facts and summaries it used.
sealed class SummaryFeedbackEntry {
  const SummaryFeedbackEntry();
}

class FactConfirmation extends SummaryFeedbackEntry {
  const FactConfirmation(this.factId, this.strength, {this.contextHash});
  final String factId;

  /// 0..1; under the minimum match score it is ignored.
  final double strength;
  final String? contextHash;
}

class FactCorrection extends SummaryFeedbackEntry {
  const FactCorrection(this.factId, this.reason,
      {this.correctionType = 'valueChange',
      this.field,
      this.newValue,
      this.confidence = 0.5});
  final String factId, reason, correctionType;
  final String? field;
  final Object? newValue;
  final double confidence;
}

class NewInsight extends SummaryFeedbackEntry {
  const NewInsight(this.content,
      {this.relatedFactIds = const [], this.confidence = 0.5});
  final String content;
  final List<String> relatedFactIds;
  final double confidence;
}

enum DriftAction { refresh, archive, review }

class SummaryDrift extends SummaryFeedbackEntry {
  const SummaryDrift(this.summaryId, this.conflictScore, this.conflictingClaim,
      {this.action});
  final String summaryId, conflictingClaim;
  final double conflictScore;

  /// Null: chosen from the score ([SkillFeedbackConfig]).
  final DriftAction? action;
}

enum RelevanceReason { highUsage, lowUsage, queryMatch, temporal }

class RelevanceAdjustment extends SummaryFeedbackEntry {
  const RelevanceAdjustment(this.factId, this.magnitude, this.reason,
      {this.reset = false});
  final String factId;

  /// −1..1.
  final double magnitude;
  final RelevanceReason reason;
  final bool reset;
}

class SkillFeedbackConfig {
  const SkillFeedbackConfig({
    this.minEvaluationScore = 0.6,
    this.minMatchScore = 0.7,
    this.confidenceBoost = 0.05,
    this.maxConfidenceBoost = 0.2,
    this.conflictThreshold = 0.6,
    this.autoArchiveThreshold = 0.9,
    this.relevanceAdjustmentScale = 0.1,
  });

  /// Runs scored lower than this (0..1) send no feedback.
  final double minEvaluationScore;
  final double minMatchScore, confidenceBoost, maxConfidenceBoost;

  /// A drift scoring at least this refreshes the summary; at least
  /// [autoArchiveThreshold] marks it stale; less asks for review.
  final double conflictThreshold, autoArchiveThreshold;
  final double relevanceAdjustmentScale;
}

class FeedbackResult {
  int factsConfirmed = 0,
      correctionsProposed = 0,
      insightsRecorded = 0,
      driftHandled = 0,
      relevanceAdjusted = 0,
      skipped = 0;
}

/// Applies the findings of a skill run to facts and summaries.
///
/// Facts keep what feedback gives them in their `metadata`: `confidence`
/// (default 0.5), `confirmationBoost` (the total added by confirmations, capped
/// at `maxConfidenceBoost`), `lastValidatedAt`, `relevanceScore` (default 0.5)
/// and a list of `pendingCorrections` for a person to settle. Summaries that
/// drifted are queued for refresh, marked stale, or flagged for review.
class SkillSummaryFeedback {
  SkillSummaryFeedback({
    required FactStoragePort facts,
    ContextStoragePort? summaries,
    SummaryRefreshService? refresh,
    this.config = const SkillFeedbackConfig(),
    this.onInsight,
    DateTime Function()? clock,
  })  : _facts = facts,
        _summaries = summaries,
        _refresh = refresh,
        _clock = clock ?? DateTime.now;

  final FactStoragePort _facts;
  final ContextStoragePort? _summaries;
  final SummaryRefreshService? _refresh;
  final SkillFeedbackConfig config;

  /// Receives new insights; the engine does not turn them into facts itself.
  final Future<void> Function(NewInsight insight)? onInsight;
  final DateTime Function() _clock;

  /// Choose what to do about a drift from its score.
  DriftAction actionFor(double conflictScore) =>
      conflictScore >= config.autoArchiveThreshold
          ? DriftAction.archive
          : conflictScore >= config.conflictThreshold
              ? DriftAction.refresh
              : DriftAction.review;

  /// Apply [entries] from a run of a skill whose evaluation scored
  /// [evaluationScore] (0..1, omitted: not evaluated). A run under the minimum
  /// evaluation score applies nothing.
  Future<FeedbackResult> process(
    String workspaceId,
    List<SummaryFeedbackEntry> entries, {
    double? evaluationScore,
  }) async {
    final result = FeedbackResult();
    if (evaluationScore != null &&
        evaluationScore < config.minEvaluationScore) {
      result.skipped = entries.length;
      return result;
    }
    for (final entry in entries) {
      switch (entry) {
        case FactConfirmation e:
          if (e.strength < config.minMatchScore) {
            result.skipped++;
          } else if (await _confirm(e)) {
            result.factsConfirmed++;
          } else {
            result.skipped++;
          }
        case FactCorrection e:
          if (await _propose(e)) {
            result.correctionsProposed++;
          } else {
            result.skipped++;
          }
        case NewInsight e:
          await onInsight?.call(e);
          result.insightsRecorded++;
        case SummaryDrift e:
          if (await _drift(workspaceId, e)) {
            result.driftHandled++;
          } else {
            result.skipped++;
          }
        case RelevanceAdjustment e:
          if (await _relevance(e)) {
            result.relevanceAdjusted++;
          } else {
            result.skipped++;
          }
      }
    }
    return result;
  }

  Future<bool> _confirm(FactConfirmation e) async {
    final f = await _facts.getFact(e.factId);
    if (f == null) return false;
    final given = (f.metadata['confirmationBoost'] as num?)?.toDouble() ?? 0.0;
    final room = config.maxConfidenceBoost - given;
    final add =
        math.min(e.strength * config.confidenceBoost, math.max(room, 0.0));
    final confidence =
        ((f.metadata['confidence'] as num?)?.toDouble() ?? 0.5) + add;
    await _facts.saveFact(f.copyWith(metadata: {
      ...f.metadata,
      'confidence': math.min(confidence, 1.0),
      'confirmationBoost': given + add,
      'lastValidatedAt': _clock().toUtc().toIso8601String(),
    }));
    return true;
  }

  Future<bool> _propose(FactCorrection e) async {
    final f = await _facts.getFact(e.factId);
    if (f == null) return false;
    await _facts.saveFact(f.copyWith(metadata: {
      ...f.metadata,
      'pendingCorrections': [
        ...((f.metadata['pendingCorrections'] as List?) ?? const []),
        {
          'type': e.correctionType,
          if (e.field != null) 'field': e.field,
          if (e.newValue != null) 'newValue': e.newValue,
          'reason': e.reason,
          'confidence': e.confidence,
          'proposedAt': _clock().toUtc().toIso8601String(),
        },
      ],
    }));
    return true;
  }

  Future<bool> _drift(String workspaceId, SummaryDrift e) async {
    final storage = _summaries;
    if (storage == null) return false;
    final node = await storage.getSummaryNode(e.summaryId);
    if (node == null) return false;
    switch (e.action ?? actionFor(e.conflictScore)) {
      case DriftAction.refresh:
      case DriftAction.archive:
        final refresh = _refresh;
        if (refresh == null) return false;
        await refresh.markStale(e.summaryId,
            trigger: 'source.changed',
            event: 'drift',
            modifier: RefreshModifier.high);
      case DriftAction.review:
        await storage.saveSummaryNode(node.copyWith(metadata: {
          ...?node.metadata,
          'needsReview': {
            'type': 'drift_detected',
            'conflictingClaim': e.conflictingClaim,
            'conflictScore': e.conflictScore,
          },
        }));
    }
    return true;
  }

  Future<bool> _relevance(RelevanceAdjustment e) async {
    final f = await _facts.getFact(e.factId);
    if (f == null) return false;
    final current = (f.metadata['relevanceScore'] as num?)?.toDouble() ?? 0.5;
    final next = e.reset
        ? 0.5
        : (current + e.magnitude * config.relevanceAdjustmentScale)
            .clamp(0.0, 1.0);
    await _facts.saveFact(f.copyWith(metadata: {
      ...f.metadata,
      'relevanceScore': next,
      'relevanceReason': e.reason.name,
    }));
    return true;
  }
}

// ---- pattern staleness and expiration -------------------------------------------------------

enum StalenessType {
  temporalDecay,
  confidenceDegradation,
  contradictionAccumulation,
  orphanedReferences,
  unconfirmed,
  lowSuccessRate,
}

enum StalenessAction { markStale, archive, review }

class StalenessIndicator {
  const StalenessIndicator({
    required this.patternId,
    required this.type,
    required this.score,
    required this.action,
    required this.detail,
  });

  final String patternId;
  final StalenessType type;

  /// 0 fresh .. 1 fully stale.
  final double score;
  final StalenessAction action;
  final String detail;
}

class PatternStalenessConfig {
  const PatternStalenessConfig({
    this.noActivity = const Duration(days: 90),
    this.lastUsed = const Duration(days: 60),
    this.unconfirmedTimeout = const Duration(days: 30),
    this.minObservationCount = 3,
    this.minConfidence = 0.3,
    this.maxContradictionRate = 0.5,
    this.minSuccessRate = 0.4,
    this.orphanedFactThreshold = 0.8,
  });

  final Duration noActivity, lastUsed, unconfirmedTimeout;
  final int minObservationCount;
  final double minConfidence,
      maxContradictionRate,
      minSuccessRate,
      orphanedFactThreshold;
}

/// What the engine cannot read off a pattern.
class PatternHealthContext {
  const PatternHealthContext({
    this.orphanedRatio = 0.0,
    this.successRate,
    this.lastUsedAt,
  });

  /// Share of the pattern's supporting facts that are gone or archived.
  final double orphanedRatio;

  /// Success rate of the skill made from a promoted pattern.
  final double? successRate;
  final DateTime? lastUsedAt;
}

/// Why a pattern looks stale, and what to do about it. Terminal and archived
/// patterns are not assessed.
List<StalenessIndicator> assessPatternStaleness(
  Pattern p,
  DateTime now, {
  PatternStalenessConfig config = const PatternStalenessConfig(),
  PatternHealthContext health = const PatternHealthContext(),
}) {
  if (p.status == PatternStatus.archived ||
      p.status == PatternStatus.merged ||
      p.status == PatternStatus.rejected) {
    return const [];
  }
  final out = <StalenessIndicator>[];
  void add(StalenessType t, double score, StalenessAction a, String d) =>
      out.add(StalenessIndicator(
          patternId: p.patternId,
          type: t,
          score: score.clamp(0.0, 1.0),
          action: a,
          detail: d));
  final idle = now.difference(p.lastObservedAt);
  if (idle > config.noActivity) {
    add(
        StalenessType.temporalDecay,
        idle.inDays / (config.noActivity.inDays * 2),
        StalenessAction.markStale,
        'no observation for ${idle.inDays} days');
  }
  final usedAt = health.lastUsedAt;
  if (usedAt != null && now.difference(usedAt) > config.lastUsed) {
    add(StalenessType.temporalDecay, 0.5, StalenessAction.markStale,
        'not used for ${now.difference(usedAt).inDays} days');
  }
  if (p.status == PatternStatus.proposed &&
      now.difference(p.createdAt) > config.unconfirmedTimeout) {
    add(StalenessType.unconfirmed, 0.7, StalenessAction.archive,
        'unconfirmed for ${now.difference(p.createdAt).inDays} days');
  }
  if (p.confidence < config.minConfidence) {
    add(
        StalenessType.confidenceDegradation,
        1 - p.confidence / config.minConfidence,
        StalenessAction.review,
        'confidence ${p.confidence.toStringAsFixed(2)}');
  }
  final observations = p.supportingFactIds.length;
  final total = observations + p.contradictionCount;
  if (total > 0 && p.contradictionCount / total > config.maxContradictionRate) {
    add(
        StalenessType.contradictionAccumulation,
        p.contradictionCount / total,
        StalenessAction.review,
        '${p.contradictionCount} of $total observations contradict');
  }
  if (observations < config.minObservationCount &&
      p.status == PatternStatus.confirmed) {
    add(StalenessType.confidenceDegradation, 0.4, StalenessAction.review,
        'only $observations supporting facts');
  }
  if (health.orphanedRatio >= config.orphanedFactThreshold) {
    add(
        StalenessType.orphanedReferences,
        health.orphanedRatio,
        StalenessAction.archive,
        '${(health.orphanedRatio * 100).round()}% of supporting facts are gone');
  }
  final sr = health.successRate;
  if (sr != null && sr < config.minSuccessRate) {
    add(StalenessType.lowSuccessRate, 1 - sr / config.minSuccessRate,
        StalenessAction.review, 'success rate ${(sr * 100).round()}%');
  }
  return out;
}

enum ExpirationActionType { archive, demote, flagForReview }

/// One condition of an expiration policy; [duration] is how long it must have
/// held (for the kinds that last), counted from when cleanup first saw it.
class ExpirationRule {
  const ExpirationRule({
    required this.ruleId,
    required this.kind,
    this.duration = Duration.zero,
    this.threshold = 0.0,
    this.state,
    this.grace = Duration.zero,
  });

  final String ruleId;

  /// `noObservations`, `confidenceBelow`, `contradictionRateAbove`, `stateIs`,
  /// `orphanedRatioAbove`.
  final String kind;
  final Duration duration, grace;
  final double threshold;
  final PatternStatus? state;
}

class ExpirationPolicy {
  const ExpirationPolicy({
    required this.policyId,
    required this.states,
    required this.rules,
    required this.primary,
    this.retentionDays = 90,
  });

  final String policyId;
  final Set<PatternStatus> states;
  final List<ExpirationRule> rules;
  final ExpirationActionType primary;

  /// For archiving: how long the archived pattern is kept before it may be
  /// purged.
  final int retentionDays;
}

/// The default policies: unconfirmed proposals expire at 30 days (7 days
/// grace); confirmed patterns with no observation for 90 days (14 grace) or
/// confidence under 0.2 for 30 days are deprecated; patterns that more than
/// half contradict are flagged; patterns whose supporting facts are 80% gone
/// are archived after 7 days.
const List<ExpirationPolicy> defaultExpirationPolicies = [
  ExpirationPolicy(
    policyId: 'proposed_timeout',
    states: {PatternStatus.proposed},
    rules: [
      ExpirationRule(
          ruleId: 'unconfirmed_30d',
          kind: 'stateIs',
          state: PatternStatus.proposed,
          duration: Duration(days: 30),
          grace: Duration(days: 7)),
    ],
    primary: ExpirationActionType.archive,
    retentionDays: 90,
  ),
  ExpirationPolicy(
    policyId: 'inactive_pattern',
    states: {PatternStatus.confirmed},
    rules: [
      ExpirationRule(
          ruleId: 'no_observations_90d',
          kind: 'noObservations',
          duration: Duration(days: 90),
          grace: Duration(days: 14)),
      ExpirationRule(
          ruleId: 'low_confidence_degraded',
          kind: 'confidenceBelow',
          threshold: 0.2,
          duration: Duration(days: 30)),
    ],
    primary: ExpirationActionType.demote,
  ),
  ExpirationPolicy(
    policyId: 'contradiction_cleanup',
    states: {PatternStatus.proposed, PatternStatus.confirmed},
    rules: [
      ExpirationRule(
          ruleId: 'contradiction_50pct',
          kind: 'contradictionRateAbove',
          threshold: 0.5,
          duration: Duration(days: 14)),
    ],
    primary: ExpirationActionType.flagForReview,
  ),
  ExpirationPolicy(
    policyId: 'orphaned_cleanup',
    states: {PatternStatus.proposed, PatternStatus.confirmed},
    rules: [
      ExpirationRule(
          ruleId: 'orphaned_80pct',
          kind: 'orphanedRatioAbove',
          threshold: 0.8,
          duration: Duration(days: 7)),
    ],
    primary: ExpirationActionType.archive,
    retentionDays: 180,
  ),
];

class PatternCleanupResult {
  int staleDetected = 0, archived = 0, demoted = 0, flagged = 0, inGrace = 0;
  final List<String> purgeable = [];
}

/// Ages patterns out. A pattern that meets an expiration rule is remembered as
/// such (`metadata['expiration']`); once the rule has held for its duration
/// plus grace the policy's action is taken: archive (kept for the policy's
/// retention days, then listed as [PatternCleanupResult.purgeable]; deleting is the
/// host's), demote to deprecated, or flag for review.
class PatternCleanup {
  PatternCleanup({
    required SkillOpsStoragePort storage,
    this.policies = defaultExpirationPolicies,
    this.stalenessConfig = const PatternStalenessConfig(),
    DateTime Function()? clock,
  })  : _storage = storage,
        _clock = clock ?? DateTime.now;

  final SkillOpsStoragePort _storage;
  final List<ExpirationPolicy> policies;
  final PatternStalenessConfig stalenessConfig;
  final DateTime Function() _clock;

  bool _holds(
      ExpirationRule r, Pattern p, DateTime now, PatternHealthContext health) {
    switch (r.kind) {
      case 'noObservations':
        return now.difference(p.lastObservedAt) >= r.duration;
      case 'confidenceBelow':
        return p.confidence < r.threshold;
      case 'contradictionRateAbove':
        final total = p.supportingFactIds.length + p.contradictionCount;
        return total > 0 && p.contradictionCount / total > r.threshold;
      case 'stateIs':
        return p.status == r.state;
      case 'orphanedRatioAbove':
        return health.orphanedRatio > r.threshold;
    }
    return false;
  }

  /// One cleanup pass over [workspaceId]. [health] gives the context per
  /// pattern (orphaned share, success rate); default is neutral.
  Future<PatternCleanupResult> run(
    String workspaceId, {
    PatternHealthContext Function(Pattern)? health,
  }) async {
    final now = _clock();
    final result = PatternCleanupResult();
    final all =
        await _storage.queryPatterns(PatternQuery(workspaceId: workspaceId));
    for (final p0 in all) {
      var p = p0;
      final ctx = health?.call(p) ?? const PatternHealthContext();
      if (p.status == PatternStatus.archived) {
        final purgeAfter = DateTime.tryParse(
            '${(p.metadata['archive'] as Map?)?['purgeAfter']}');
        if (purgeAfter != null && !purgeAfter.isAfter(now)) {
          result.purgeable.add(p.patternId);
        }
        continue;
      }
      result.staleDetected +=
          assessPatternStaleness(p, now, config: stalenessConfig, health: ctx)
                  .isEmpty
              ? 0
              : 1;
      final seen =
          Map<String, dynamic>.from((p.metadata['expiration'] as Map?) ?? {});
      var changed = false;
      ExpirationPolicy? due;
      for (final policy in policies) {
        if (!policy.states.contains(p.status)) continue;
        for (final rule in policy.rules) {
          final key = '${policy.policyId}/${rule.ruleId}';
          if (!_holds(rule, p, now, ctx)) {
            if (seen.remove(key) != null) changed = true;
            continue;
          }
          final since = DateTime.tryParse('${seen[key]}') ?? now;
          if (seen[key] == null) {
            seen[key] = since.toUtc().toIso8601String();
            changed = true;
          }
          // The pattern's own idleness / age already counts for the rules that
          // are about elapsed time.
          final waited =
              (rule.kind == 'noObservations' || rule.kind == 'stateIs')
                  ? now.difference(rule.kind == 'noObservations'
                          ? p.lastObservedAt
                          : p.createdAt) -
                      rule.duration
                  : now.difference(since) - rule.duration;
          if (waited >= rule.grace) {
            due ??= policy;
          } else if (!waited.isNegative) {
            // The rule's time is up and only the grace period remains.
            result.inGrace++;
          }
        }
      }
      if (changed) {
        p = p.copyWith(metadata: {...p.metadata, 'expiration': seen});
        await _storage.savePattern(p);
      }
      if (due == null) continue;
      switch (due.primary) {
        case ExpirationActionType.archive:
          await _storage.savePattern(_moved(
              p, PatternStatus.archived, now, 'expired by ${due.policyId}',
              extra: {
                'archive': {
                  'archivedAt': now.toUtc().toIso8601String(),
                  'purgeAfter': now
                      .add(Duration(days: due.retentionDays))
                      .toUtc()
                      .toIso8601String(),
                  'policyId': due.policyId,
                },
              }));
          result.archived++;
        case ExpirationActionType.demote:
          await _storage.savePattern(_moved(
              p, PatternStatus.deprecated, now, 'expired by ${due.policyId}'));
          result.demoted++;
        case ExpirationActionType.flagForReview:
          if (p.metadata['needsReview'] == null) {
            await _storage.savePattern(p.copyWith(metadata: {
              ...p.metadata,
              'needsReview': {
                'policyId': due.policyId,
                'flaggedAt': now.toUtc().toIso8601String(),
              },
            }));
            result.flagged++;
          }
      }
    }
    return result;
  }

  Pattern _moved(Pattern p, PatternStatus to, DateTime now, String reason,
          {Map<String, dynamic> extra = const {}}) =>
      p.copyWith(
        status: to,
        updatedAt: now,
        metadata: {
          ...withStateChange(
              p.metadata,
              StateChange(
                  from: p.status.name.toUpperCase(),
                  to: to.name.toUpperCase(),
                  trigger: 'expiration',
                  at: now,
                  reason: reason)),
          ...extra,
        },
      );
}
