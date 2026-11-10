/// PatternConfidence - the deterministic confidence of a [Pattern]
/// (FR-SKILL-001).
///
/// ```
/// score = Σ(component × weight) × decayFactor × diversityFactor   (clamped to 0..1)
/// ```
/// with five components in `[0, 1]` — observation (how many facts support it),
/// stability (time since it last changed), contradiction (few contradictions),
/// approval (human reviews) and recency (when it was last observed) — and two
/// adjustment factors: decay (a pattern not observed for months loses up to
/// half) and diversity (evidence of several kinds is worth more). The same
/// inputs always give the same score, and every component is reported, so a
/// score can be explained.
library;

import 'dart:math' as math;

import '../domain/entities/claim_signal.dart';
import '../domain/entities/pattern.dart';

/// Weights of the five components; they sum to 1.
class PatternWeights {
  const PatternWeights({
    this.observation = 0.30,
    this.stability = 0.25,
    this.contradiction = 0.20,
    this.approval = 0.15,
    this.recency = 0.10,
  });

  final double observation;
  final double stability;
  final double contradiction;
  final double approval;
  final double recency;
}

/// The two adjustment factors applied to a score.
class PatternConfidenceFactors {
  const PatternConfidenceFactors(
      {required this.decay, required this.diversity});

  final double decay;
  final double diversity;
}

enum ConfidenceLevel { low, moderate, good, high, veryHigh }

enum SuggestedAction {
  promoteToSkill,
  requestReview,
  considerDeprecation,
  resolveContradictions,
  gatherMoreObservations,
}

/// Limits the component calculations scale against.
class PatternThresholds {
  const PatternThresholds({
    this.minObservations = 5,
    this.stableDays = 7,
    this.maxContradictions = 5,
    this.recencyHalfLifeDays = 30,
  });

  /// Observations that make a pattern viable; the observation score reaches 1
  /// at five times this.
  final int minObservations;

  /// Days without a change that give full stability.
  final int stableDays;

  /// Contradictions that bring the contradiction score to 0.
  final int maxContradictions;

  /// Days after which the recency score halves.
  final int recencyHalfLifeDays;
}

/// The decay factor: 1 until [startDays] without an observation, [minFactor]
/// from [endDays], linear in between.
class PatternDecay {
  const PatternDecay({
    this.startDays = 30,
    this.endDays = 180,
    this.minFactor = 0.5,
  });

  final int startDays;
  final int endDays;
  final double minFactor;
}

/// Scores at which a pattern may be acted on.
class PatternActionThresholds {
  const PatternActionThresholds({
    this.autoConfirm = 0.70,
    this.deprecation = 0.20,
    this.skillPromotion = 0.85,
    this.reviewSuggestion = 0.50,
  });

  final double autoConfirm;
  final double deprecation;
  final double skillPromotion;
  final double reviewSuggestion;
}

/// Everything tunable about the score; a host sets it per workspace or domain.
class PatternConfidenceConfig {
  const PatternConfidenceConfig({
    this.weights = const PatternWeights(),
    this.thresholds = const PatternThresholds(),
    this.decay = const PatternDecay(),
    this.actions = const PatternActionThresholds(),
  });

  final PatternWeights weights;
  final PatternThresholds thresholds;
  final PatternDecay decay;
  final PatternActionThresholds actions;
}

/// The five components of a score.
class PatternConfidenceComponents {
  const PatternConfidenceComponents({
    required this.observation,
    required this.stability,
    required this.contradiction,
    required this.approval,
    required this.recency,
  });

  final double observation;
  final double stability;
  final double contradiction;
  final double approval;
  final double recency;

  /// The name of the lowest component.
  String get weakestComponent {
    final all = {
      'observation': observation,
      'stability': stability,
      'contradiction': contradiction,
      'approval': approval,
      'recency': recency,
    };
    return all.entries.reduce((a, b) => a.value <= b.value ? a : b).key;
  }
}

/// A score with the parts it was made of.
class PatternConfidenceResult {
  const PatternConfidenceResult({
    required this.patternId,
    required this.score,
    required this.components,
    required this.decayFactor,
    required this.diversityFactor,
    required this.calculatedAt,
  });

  final String patternId;

  /// 0.0 .. 1.0.
  final double score;
  final PatternConfidenceComponents components;
  final double decayFactor;
  final double diversityFactor;
  final DateTime calculatedAt;

  PatternConfidenceFactors get factors =>
      PatternConfidenceFactors(decay: decayFactor, diversity: diversityFactor);

  /// How to read the score.
  ConfidenceLevel get level {
    if (score >= 0.85) return ConfidenceLevel.veryHigh;
    if (score >= 0.70) return ConfidenceLevel.high;
    if (score >= 0.50) return ConfidenceLevel.good;
    if (score >= 0.30) return ConfidenceLevel.moderate;
    return ConfidenceLevel.low;
  }

  /// What the score suggests doing.
  List<SuggestedAction> get suggestedActions => [
        if (score >= 0.85) SuggestedAction.promoteToSkill,
        if (score >= 0.70 && components.approval < 0.5)
          SuggestedAction.requestReview,
        if (score < 0.30 && decayFactor < 0.6)
          SuggestedAction.considerDeprecation,
        if (components.contradiction < 0.6)
          SuggestedAction.resolveContradictions,
        if (components.observation < 0.3)
          SuggestedAction.gatherMoreObservations,
      ];
}

/// Calculates [PatternConfidenceResult]s and answers what a score allows.
class PatternConfidenceCalculator {
  const PatternConfidenceCalculator({
    this.config = const PatternConfidenceConfig(),
  });

  final PatternConfidenceConfig config;

  PatternConfidenceResult calculate(Pattern pattern, DateTime asOf) {
    final components = PatternConfidenceComponents(
      observation: _observation(pattern),
      stability: _stability(pattern, asOf),
      contradiction: _contradiction(pattern),
      approval: _approval(pattern),
      recency: _recency(pattern, asOf),
    );
    final w = config.weights;
    final base = components.observation * w.observation +
        components.stability * w.stability +
        components.contradiction * w.contradiction +
        components.approval * w.approval +
        components.recency * w.recency;
    final decay = _decay(pattern, asOf);
    final diversity = _diversity(pattern);
    return PatternConfidenceResult(
      patternId: pattern.patternId,
      score: (base * decay * diversity).clamp(0.0, 1.0),
      components: components,
      decayFactor: decay,
      diversityFactor: diversity,
      calculatedAt: asOf,
    );
  }

  /// Whether the pattern may be confirmed without a person: a high score, at
  /// most one contradiction, enough observations, and still `proposed`.
  bool canAutoConfirm(PatternConfidenceResult result, Pattern pattern) =>
      result.score >= config.actions.autoConfirm &&
      result.components.contradiction >= 0.8 &&
      pattern.supportingFactIds.length >= config.thresholds.minObservations &&
      pattern.status == PatternStatus.proposed;

  /// Whether a confirmed pattern has faded enough to deprecate.
  bool shouldDeprecate(PatternConfidenceResult result, Pattern pattern) =>
      result.score <= config.actions.deprecation &&
      result.decayFactor <= config.decay.minFactor * 1.1 &&
      pattern.status == PatternStatus.confirmed;

  /// Whether a confirmed pattern is ready to become a skill.
  bool isReadyForSkillPromotion(
    PatternConfidenceResult result,
    Pattern pattern,
  ) =>
      result.score >= config.actions.skillPromotion &&
      result.components.stability >= 0.8 &&
      result.components.approval >= 0.7 &&
      pattern.status == PatternStatus.confirmed;

  /// The pattern after a claim signal from validation (FR-CTX-005): a positive
  /// signal adds [factId] (the fact the validated claim concerns) to the
  /// supporting facts and renews the last observation; a negative or
  /// conflicting signal adds a contradiction; a pending signal changes nothing
  /// yet. The confidence is recalculated.
  Pattern applySignal(
    Pattern pattern,
    ClaimSignal signal,
    DateTime now, {
    String? factId,
  }) {
    var updated = pattern;
    switch (signal.type) {
      case ClaimSignalType.positive:
        updated = pattern.copyWith(
          supportingFactIds:
              factId == null || pattern.supportingFactIds.contains(factId)
                  ? pattern.supportingFactIds
                  : [...pattern.supportingFactIds, factId],
          lastObservedAt: signal.timestamp,
        );
      case ClaimSignalType.negative:
      case ClaimSignalType.conflict:
        updated = pattern.copyWith(
          contradictionCount: pattern.contradictionCount + 1,
        );
      case ClaimSignalType.pending:
        return pattern;
    }
    updated = updated.copyWith(updatedAt: now);
    return updated.copyWith(confidence: calculate(updated, now).score);
  }

  double _observation(Pattern p) {
    final count = p.supportingFactIds.length;
    final full = config.thresholds.minObservations * 5;
    return math.min(math.log(count + 1) / math.log(full), 1.0);
  }

  double _stability(Pattern p, DateTime asOf) {
    final days = asOf.difference(p.updatedAt).inDays;
    final stable = config.thresholds.stableDays;
    if (days >= stable) return 1.0;
    if (days <= 1) return 0.3;
    return 0.3 + (days / stable) * 0.7;
  }

  double _contradiction(Pattern p) {
    final max = config.thresholds.maxContradictions;
    if (p.contradictionCount == 0) return 1.0;
    if (p.contradictionCount >= max) return 0.0;
    return 1.0 - p.contradictionCount / max;
  }

  double _approval(Pattern p) {
    if (p.reviewCount == 0) return 0.5;
    final ratio = p.approvalCount / p.reviewCount;
    final reviewWeight = math.min(p.reviewCount / 10, 1.0);
    return ratio * reviewWeight + 0.5 * (1 - reviewWeight);
  }

  double _recency(Pattern p, DateTime asOf) {
    final days = asOf.difference(p.lastObservedAt).inDays;
    return math.exp(-0.693 * days / config.thresholds.recencyHalfLifeDays);
  }

  double _decay(Pattern p, DateTime asOf) {
    final days = asOf.difference(p.lastObservedAt).inDays;
    final d = config.decay;
    if (days <= d.startDays) return 1.0;
    if (days >= d.endDays) return d.minFactor;
    final range = d.endDays - d.startDays;
    return 1.0 - (1.0 - d.minFactor) * ((days - d.startDays) / range);
  }

  /// Evidence references written `<id>:<kind>` count by kind; a reference
  /// without a kind counts as one unknown kind.
  double _diversity(Pattern p) {
    final kinds = {
      for (final ref in p.evidenceRefs)
        ref.contains(':') ? ref.split(':')[1] : 'unknown',
    };
    if (kinds.length <= 1) return 0.9;
    if (kinds.length >= 4) return 1.1;
    return 0.9 + (kinds.length - 1) * 0.067;
  }
}
