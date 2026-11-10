/// Claim validation priority (spec 10): which claim to check first, which
/// checks to run, how to merge their results, and how two contradicting claims
/// are settled.
///
/// Everything here is a pure function of a claim and the context the host
/// supplies; running the checks (rules, corroboration, a model, an expert, an
/// outside API) belongs to the host.
library;

import 'dart:math' as math;

import '../domain/entities/claim.dart';

// ---- context ---------------------------------------------------------------------

/// What the engine cannot read off a claim: where it is used and how urgent it
/// is. Every field has a neutral default, so a bare claim can be scored.
class ClaimPriorityContext {
  const ClaimPriorityContext({
    this.domain,
    this.impliesAction = false,
    this.userFacing = false,
    this.dependentCount = 0,
    this.pendingDecisionCount = 0,
    this.propagationDepth = 0,
    this.sla,
    this.isBlocking = false,
    this.validationRequestCount = 0,
    this.potentialContradictions,
    this.corroborationCount,
    this.sourceAuthority,
    this.sourceCapturedAt,
    this.now,
  });

  /// `medical`, `legal`, `financial`, `safety`, `technical`, `general`, or any
  /// other name. Default: the claim's `metadata['domain']`, else `general`.
  final String? domain;

  /// Whether an action will be taken on the strength of the claim.
  final bool impliesAction;
  final bool userFacing;

  /// Summaries and other records built on the claim.
  final int dependentCount;

  /// Pending decisions that cite the claim.
  final int pendingDecisionCount;

  /// How many steps downstream the claim propagates.
  final int propagationDepth;

  /// Time within which the claim must be checked.
  final Duration? sla;
  final bool isBlocking;

  /// How many times a check has been asked for.
  final int validationRequestCount;

  /// Default: the claim's contradicting evidence count.
  final int? potentialContradictions;

  /// Default: the claim's supporting evidence count.
  final int? corroborationCount;

  /// 0..1; default 0.5.
  final double? sourceAuthority;

  /// When the source was captured; default: the claim's creation time.
  final DateTime? sourceCapturedAt;

  /// The clock for scoring; default: now.
  final DateTime? now;

  /// The same context with another request count.
  ClaimPriorityContext withRequests(int count) => ClaimPriorityContext(
        domain: domain,
        impliesAction: impliesAction,
        userFacing: userFacing,
        dependentCount: dependentCount,
        pendingDecisionCount: pendingDecisionCount,
        propagationDepth: propagationDepth,
        sla: sla,
        isBlocking: isBlocking,
        validationRequestCount: count,
        potentialContradictions: potentialContradictions,
        corroborationCount: corroborationCount,
        sourceAuthority: sourceAuthority,
        sourceCapturedAt: sourceCapturedAt,
        now: now,
      );
}

// ---- weights ----------------------------------------------------------------------

/// How much each dimension counts toward the total.
class PriorityWeights {
  const PriorityWeights({
    this.risk = 0.30,
    this.impact = 0.25,
    this.urgency = 0.20,
    this.confidenceGap = 0.15,
    this.source = 0.10,
  });

  final double risk, impact, urgency, confidenceGap, source;

  PriorityWeights copyWith({
    double? risk,
    double? impact,
    double? urgency,
    double? confidenceGap,
    double? source,
  }) =>
      PriorityWeights(
        risk: risk ?? this.risk,
        impact: impact ?? this.impact,
        urgency: urgency ?? this.urgency,
        confidenceGap: confidenceGap ?? this.confidenceGap,
        source: source ?? this.source,
      );

  double get sum => risk + impact + urgency + confidenceGap + source;

  /// Scaled so the five add up to 1.
  PriorityWeights normalize() {
    final s = sum;
    if (s <= 0) return const PriorityWeights();
    return PriorityWeights(
      risk: risk / s,
      impact: impact / s,
      urgency: urgency / s,
      confidenceGap: confidenceGap / s,
      source: source / s,
    );
  }

  /// The default weights and the per-domain sets of the spec. A host adds its
  /// own by passing a map to [ClaimPriorityCalculator].
  static const PriorityWeights standard = PriorityWeights();
  static const Map<String, PriorityWeights> byDomain = {
    'medical': PriorityWeights(
        risk: 0.40,
        impact: 0.20,
        urgency: 0.20,
        confidenceGap: 0.15,
        source: 0.05),
    'legal': PriorityWeights(
        risk: 0.35,
        impact: 0.25,
        urgency: 0.15,
        confidenceGap: 0.15,
        source: 0.10),
    'realtime': PriorityWeights(
        risk: 0.20,
        impact: 0.20,
        urgency: 0.40,
        confidenceGap: 0.10,
        source: 0.10),
  };
}

/// The state of the system, for [adjustWeights].
class SystemLoad {
  const SystemLoad({
    this.systemLoad = 0,
    this.queueDepth = 0,
    this.recentErrorRate = 0,
  });

  /// 0..1.
  final double systemLoad;
  final int queueDepth;

  /// 0..1.
  final double recentErrorRate;
}

/// Shift the weights to the state of the system: under high load urgency
/// counts more and risk less; with a deep backlog impact counts more and source
/// less; after many errors risk counts less and the confidence gap more. The
/// result is normalised.
PriorityWeights adjustWeights(PriorityWeights base, SystemLoad load) {
  var w = base;
  if (load.systemLoad > 0.8) {
    w = w.copyWith(urgency: w.urgency * 1.2, risk: w.risk * 0.9);
  }
  if (load.queueDepth > 1000) {
    w = w.copyWith(impact: w.impact * 1.3, source: w.source * 0.8);
  }
  if (load.recentErrorRate > 0.1) {
    w = w.copyWith(risk: w.risk * 0.7, confidenceGap: w.confidenceGap * 1.2);
  }
  return w.normalize();
}

// ---- buckets ----------------------------------------------------------------------

enum PriorityBucket { low, medium, high, critical }

/// Lower bounds of the buckets.
class BucketThresholds {
  const BucketThresholds({
    this.critical = 0.9,
    this.high = 0.7,
    this.medium = 0.4,
  });

  final double critical, high, medium;

  PriorityBucket bucketOf(double score) {
    if (score >= critical) return PriorityBucket.critical;
    if (score >= high) return PriorityBucket.high;
    if (score >= medium) return PriorityBucket.medium;
    return PriorityBucket.low;
  }

  /// The lowest score of [bucket].
  double floorOf(PriorityBucket bucket) => switch (bucket) {
        PriorityBucket.critical => critical,
        PriorityBucket.high => high,
        PriorityBucket.medium => medium,
        PriorityBucket.low => 0.0,
      };
}

// ---- scores -----------------------------------------------------------------------

/// The five dimensions, each 0..1, and the weighted total.
class PriorityScores {
  const PriorityScores({
    required this.risk,
    required this.impact,
    required this.urgency,
    required this.confidenceGap,
    required this.source,
    required this.weights,
    required this.total,
    required this.bucket,
  });

  final double risk, impact, urgency, confidenceGap, source;
  final PriorityWeights weights;

  /// 0..1.
  final double total;
  final PriorityBucket bucket;

  Map<String, dynamic> toJson() => {
        'risk': risk,
        'impact': impact,
        'urgency': urgency,
        'confidenceGap': confidenceGap,
        'source': source,
        'total': total,
        'bucket': bucket.name,
      };
}

/// Words that make a statement definite or tentative, for the risk score. A
/// host with other languages passes its own lists.
const List<String> definiteWords = [
  'definitely', 'always', 'never', 'must', 'certainly', 'guaranteed',
  'absolutely', 'undoubtedly', 'proven', //
  '반드시', '항상', '절대', '확실', '무조건', '틀림없', '100%', //
  '必ず', '絶対', '確実', '常に', //
  '必须', '一定', '绝对', '肯定', '总是',
];
const List<String> tentativeWords = [
  'might', 'possibly', 'could', 'perhaps', 'maybe', 'probably', 'seems',
  'likely', 'may ', //
  '아마', '수도 있', '가능', '듯', '것 같', '추정', //
  'かもしれ', 'おそらく', '可能性', '思われ', //
  '也许', '可能', '大概', '似乎',
];

class ClaimPriorityCalculator {
  ClaimPriorityCalculator({
    Map<String, PriorityWeights>? weightsByDomain,
    this.baseWeights = PriorityWeights.standard,
    this.thresholds = const BucketThresholds(),
    this.contradictedBoost = 0.3,
    this.contradictingBoost = 0.2,
    this.definite = definiteWords,
    this.tentative = tentativeWords,
  }) : weightsByDomain = weightsByDomain ?? PriorityWeights.byDomain;

  final PriorityWeights baseWeights;
  final Map<String, PriorityWeights> weightsByDomain;
  final BucketThresholds thresholds;

  /// Added to the total of a claim that others contradict, and of one that
  /// contradicts others.
  final double contradictedBoost;
  final double contradictingBoost;
  final List<String> definite;
  final List<String> tentative;

  /// Score [claim]. [load] shifts the weights; [contradicted] / [contradicting]
  /// add the boosts for a claim in a contradiction.
  PriorityScores score(
    VerifiableClaim claim, {
    ClaimPriorityContext context = const ClaimPriorityContext(),
    SystemLoad? load,
    bool contradicted = false,
    bool contradicting = false,
  }) {
    final now = context.now ?? DateTime.now();
    final domain = domainOf(claim, context);
    var weights = weightsByDomain[domain] ?? baseWeights;
    if (load != null) weights = adjustWeights(weights, load);
    weights = weights.normalize();

    final r = riskScore(claim, context);
    final i = impactScore(context);
    final u = urgencyScore(claim, context, now);
    final g = confidenceGap(claim, domain);
    final s = sourceScore(claim, context, now);
    var total = r * weights.risk +
        i * weights.impact +
        u * weights.urgency +
        g * weights.confidenceGap +
        s * weights.source;
    if (contradicted) total += contradictedBoost;
    if (contradicting) total += contradictingBoost;
    total = total.clamp(0.0, 1.0);
    return PriorityScores(
      risk: r,
      impact: i,
      urgency: u,
      confidenceGap: g,
      source: s,
      weights: weights,
      total: total,
      bucket: thresholds.bucketOf(total),
    );
  }

  String domainOf(VerifiableClaim claim, ClaimPriorityContext context) =>
      context.domain ?? (claim.metadata['domain'] as String?) ?? 'general';

  /// How much harm a wrong claim does: domain sensitivity .30, assertion
  /// strength .25, contradiction potential .25, reversibility .20.
  double riskScore(VerifiableClaim claim, ClaimPriorityContext context) {
    final domainRisk = switch (domainOf(claim, context)) {
      'medical' => 0.95,
      'legal' => 0.90,
      'financial' => 0.85,
      'safety' => 0.90,
      'technical' => 0.60,
      'general' => 0.40,
      _ => 0.50,
    };
    final contradictions = context.potentialContradictions ??
        claim.contradictingEvidenceIds.length;
    final contradictionRisk =
        contradictions > 0 ? math.min(0.3 + contradictions * 0.1, 1.0) : 0.0;
    final reversibility = context.impliesAction ? 0.8 : 0.3;
    return domainRisk * 0.30 +
        assertionStrength(claim.statement) * 0.25 +
        contradictionRisk * 0.25 +
        reversibility * 0.20;
  }

  /// 0.9 for definite language, 0.2 for tentative, else 0.5. Definite wins
  /// when both appear ("must possibly" is read as a claim to be careful with).
  double assertionStrength(String statement) {
    final text = statement.toLowerCase();
    if (definite.any(text.contains)) return 0.9;
    if (tentative.any(text.contains)) return 0.2;
    return 0.5;
  }

  /// How much depends on the claim: dependents .30, visibility .25, decisions
  /// .30, propagation .15.
  double impactScore(ClaimPriorityContext c) =>
      math.min(c.dependentCount / 10, 1.0) * 0.30 +
      (c.userFacing ? 1.0 : 0.5) * 0.25 +
      math.min(c.pendingDecisionCount / 5, 1.0) * 0.30 +
      math.min(c.propagationDepth / 3, 1.0) * 0.15;

  /// How soon: age .25, SLA .30, requests .20, blocking .25.
  double urgencyScore(
      VerifiableClaim claim, ClaimPriorityContext c, DateTime now) {
    final age = now.difference(claim.createdAt);
    final ageScore = age < const Duration(hours: 1)
        ? 1.0
        : age < const Duration(hours: 24)
            ? 0.8
            : age < const Duration(days: 7)
                ? 0.5
                : 0.2;
    final sla = c.sla;
    // The share of the SLA already used: the nearer the deadline, the more
    // urgent. (The reference formula, 1 - used share, ranks a claim about to
    // miss its SLA lowest.)
    final slaScore = sla == null || sla.inSeconds == 0
        ? 0.5
        : (age.inSeconds / sla.inSeconds).clamp(0.0, 1.0);
    return ageScore * 0.25 +
        slaScore * 0.30 +
        math.min(c.validationRequestCount / 3, 1.0) * 0.20 +
        (c.isBlocking ? 1.0 : 0.3) * 0.25;
  }

  /// Confidence the domain needs.
  double requiredConfidence(String domain) => switch (domain) {
        'medical' => 0.95,
        'legal' => 0.90,
        'financial' => 0.85,
        'safety' => 0.90,
        _ => 0.70,
      };

  /// The shortfall against the confidence the domain needs (×0.7), plus 0.3
  /// for a claim near the 0.5 toss-up.
  double confidenceGap(VerifiableClaim claim, String domain) {
    final gap = requiredConfidence(domain) - claim.confidence;
    final near = (claim.confidence - 0.5).abs() < 0.15 ? 0.3 : 0.0;
    return gap.clamp(0.0, 1.0) * 0.7 + near;
  }

  /// The less reliable the source, the higher: authority .4, corroboration
  /// .35, recency .25, inverted.
  double sourceScore(
      VerifiableClaim claim, ClaimPriorityContext c, DateTime now) {
    final authority = c.sourceAuthority ?? 0.5;
    final corroboration = math.min(
        (c.corroborationCount ?? claim.supportingEvidenceIds.length) / 3, 1.0);
    final age = now.difference(c.sourceCapturedAt ?? claim.createdAt);
    final recency = age < const Duration(days: 1)
        ? 1.0
        : age < const Duration(days: 7)
            ? 0.8
            : age < const Duration(days: 30)
                ? 0.6
                : 0.4;
    return 1.0 - (authority * 0.4 + corroboration * 0.35 + recency * 0.25);
  }
}

// ---- methods and results ------------------------------------------------------------

enum ValidationMethodKind { rule, corroboration, llm, expert, external }

enum ValidationDecision { valid, invalid, uncertain, disputed }

/// What the host knows about a claim when choosing checks.
class MethodSelectionInput {
  const MethodSelectionInput({
    this.corroborationCandidates = 0,
    this.complexity = 0.0,
    this.requiresReasoning = false,
    this.expertDomains = const {'medical', 'legal', 'financial', 'safety'},
    this.isFactuallyVerifiable = false,
    this.externalApiAvailable = false,
  });

  final int corroborationCandidates;
  final double complexity;
  final bool requiresReasoning;

  /// Domains that call for an expert when the confidence gap is large.
  final Set<String> expertDomains;
  final bool isFactuallyVerifiable;
  final bool externalApiAvailable;
}

/// The checks to run for [claim], cheapest first: the rule check always;
/// corroboration when there are candidates; a model for complex claims; an
/// expert for a high-stakes domain with a gap over 0.2; an outside API for
/// verifiable facts that have one.
List<ValidationMethodKind> selectMethods(
  VerifiableClaim claim,
  MethodSelectionInput input, {
  String domain = 'general',
  double? gap,
}) {
  final g = gap ?? math.max(0.0, 0.70 - claim.confidence);
  return [
    ValidationMethodKind.rule,
    if (input.corroborationCandidates > 0) ValidationMethodKind.corroboration,
    if (input.complexity > 0.5 || input.requiresReasoning)
      ValidationMethodKind.llm,
    if (input.expertDomains.contains(domain) && g > 0.2)
      ValidationMethodKind.expert,
    if (input.isFactuallyVerifiable && input.externalApiAvailable)
      ValidationMethodKind.external,
  ];
}

/// What one check concluded.
class MethodResult {
  const MethodResult({
    required this.method,
    required this.confidence,
    required this.decision,
  });

  final ValidationMethodKind method;
  final double confidence;
  final ValidationDecision decision;
}

/// The merged verdict.
class AggregatedValidation {
  const AggregatedValidation({
    required this.confidence,
    required this.decision,
    required this.methodResults,
    required this.contradictionDetected,
  });

  final double confidence;
  final ValidationDecision decision;
  final List<MethodResult> methodResults;
  final bool contradictionDetected;
}

/// How far each kind of check is trusted. A host can pass its own.
const Map<ValidationMethodKind, double> defaultMethodWeights = {
  ValidationMethodKind.rule: 0.6,
  ValidationMethodKind.corroboration: 0.8,
  ValidationMethodKind.llm: 0.7,
  ValidationMethodKind.expert: 1.0,
  ValidationMethodKind.external: 0.9,
};

/// Merge the checks: confidence is the trust-weighted mean; the decision is the
/// side with more weight (valid or invalid; uncertain on a tie or when only
/// uncertain results exist); a check saying valid and another saying invalid
/// makes it `disputed`.
AggregatedValidation aggregateResults(
  List<MethodResult> results, {
  Map<ValidationMethodKind, double> weights = defaultMethodWeights,
}) {
  if (results.isEmpty) {
    return const AggregatedValidation(
      confidence: 0.0,
      decision: ValidationDecision.uncertain,
      methodResults: [],
      contradictionDetected: false,
    );
  }
  double w(MethodResult r) => weights[r.method] ?? 0.5;
  final total = results.fold<double>(0, (s, r) => s + w(r));
  final confidence =
      results.fold<double>(0, (s, r) => s + r.confidence * w(r)) / total;
  final valid = results
      .where((r) => r.decision == ValidationDecision.valid)
      .fold<double>(0, (s, r) => s + w(r));
  final invalid = results
      .where((r) => r.decision == ValidationDecision.invalid)
      .fold<double>(0, (s, r) => s + w(r));
  final contradiction = valid > 0 && invalid > 0;
  final decision = contradiction
      ? ValidationDecision.disputed
      : valid > invalid
          ? ValidationDecision.valid
          : invalid > valid
              ? ValidationDecision.invalid
              : ValidationDecision.uncertain;
  return AggregatedValidation(
    confidence: confidence.clamp(0.0, 1.0),
    decision: decision,
    methodResults: results,
    contradictionDetected: contradiction,
  );
}

// ---- contradictions ------------------------------------------------------------------

enum ContradictionType { semantic, logical, temporal }

class Contradiction {
  const Contradiction({
    required this.claimId,
    required this.otherClaimId,
    required this.type,
    required this.confidence,
  });

  final String claimId, otherClaimId;
  final ContradictionType type;
  final double confidence;
}

/// Scores how much two statements contradict (0..1); supplied by the host
/// (a model or an embedding comparison).
typedef SemanticContradictionScorer = Future<double> Function(
    String a, String b);

/// Find the claims in [existing] that [claim] contradicts. A structured claim
/// contradicts another with the same subject and predicate and a different
/// object (`logical`, 0.9). When [semantic] is given, any other pair scoring
/// over [semanticThreshold] (0.7) is a `semantic` contradiction.
Future<List<Contradiction>> detectContradictions(
  VerifiableClaim claim,
  Iterable<VerifiableClaim> existing, {
  SemanticContradictionScorer? semantic,
  double semanticThreshold = 0.7,
}) async {
  final found = <Contradiction>[];
  for (final other in existing) {
    if (other.claimId == claim.claimId) continue;
    final sameSubject = claim.subject != null &&
        claim.subject!.toLowerCase() == other.subject?.toLowerCase();
    final samePredicate = claim.predicate != null &&
        claim.predicate!.toLowerCase() == other.predicate?.toLowerCase();
    if (sameSubject &&
        samePredicate &&
        claim.object != null &&
        other.object != null &&
        claim.object!.toLowerCase() != other.object!.toLowerCase()) {
      found.add(Contradiction(
        claimId: claim.claimId,
        otherClaimId: other.claimId,
        type: ContradictionType.logical,
        confidence: 0.9,
      ));
      continue;
    }
    if (semantic != null) {
      final score = await semantic(claim.statement, other.statement);
      if (score > semanticThreshold) {
        found.add(Contradiction(
          claimId: claim.claimId,
          otherClaimId: other.claimId,
          type: ContradictionType.semantic,
          confidence: score,
        ));
      }
    }
  }
  return found;
}

/// What one side of a contradiction stands on.
class ContradictionSide {
  const ContradictionSide({
    required this.claimId,
    required this.evidenceAt,
    this.sourceAuthority = 0.5,
    this.corroborationCount = 0,
    this.domain = 'general',
  });

  final String claimId;
  final DateTime evidenceAt;
  final double sourceAuthority;
  final int corroborationCount;
  final String domain;
}

enum ContradictionResolutionStrategy {
  temporalPrecedence,
  authorityPrecedence,
  corroborationPrecedence,
  escalation,
}

/// How a contradiction is settled.
class ContradictionResolution {
  const ContradictionResolution({
    required this.strategy,
    this.winnerId,
    this.loserId,
    this.loserConfidencePenalty = 0.0,
  });

  final ContradictionResolutionStrategy strategy;
  final String? winnerId, loserId;

  /// Taken off the loser's confidence (temporal precedence: 0.3).
  final double loserConfidencePenalty;

  /// Nobody wins: both go to a person.
  bool get escalated => strategy == ContradictionResolutionStrategy.escalation;
}

/// Settle a contradiction by the first strategy that applies: a high-stakes
/// domain escalates; else evidence more than 7 days newer wins (the older loses
/// 0.3 confidence); else a source more than 0.3 more authoritative wins; else a
/// claim with at least 2 more corroborations wins; otherwise both are
/// escalated.
ContradictionResolution resolveContradiction(
  ContradictionSide a,
  ContradictionSide b, {
  Set<String> highStakesDomains = const {'medical', 'legal', 'safety'},
}) {
  const escalate = ContradictionResolution(
      strategy: ContradictionResolutionStrategy.escalation);
  if (highStakesDomains.contains(a.domain) ||
      highStakesDomains.contains(b.domain)) {
    return escalate;
  }
  ContradictionResolution win(ContradictionSide w, ContradictionSide l,
          ContradictionResolutionStrategy s,
          [double penalty = 0.0]) =>
      ContradictionResolution(
        strategy: s,
        winnerId: w.claimId,
        loserId: l.claimId,
        loserConfidencePenalty: penalty,
      );
  final gapDays = a.evidenceAt.difference(b.evidenceAt).inDays;
  if (gapDays.abs() > 7) {
    return gapDays > 0
        ? win(a, b, ContradictionResolutionStrategy.temporalPrecedence, 0.3)
        : win(b, a, ContradictionResolutionStrategy.temporalPrecedence, 0.3);
  }
  final authority = a.sourceAuthority - b.sourceAuthority;
  if (authority.abs() > 0.3) {
    return authority > 0
        ? win(a, b, ContradictionResolutionStrategy.authorityPrecedence)
        : win(b, a, ContradictionResolutionStrategy.authorityPrecedence);
  }
  final corroboration = a.corroborationCount - b.corroborationCount;
  if (corroboration.abs() >= 2) {
    return corroboration > 0
        ? win(a, b, ContradictionResolutionStrategy.corroborationPrecedence)
        : win(b, a, ContradictionResolutionStrategy.corroborationPrecedence);
  }
  return escalate;
}
