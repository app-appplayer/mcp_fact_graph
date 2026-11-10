/// Claim signals and the pattern mining pipeline of the L2/L3 bridge (spec 13).
///
/// Validated claims leave signals (positive, negative, conflict, pending). Over
/// a window of signals the miner turns each into a feature vector, clusters
/// them with DBSCAN under a weighted distance, and proposes a pattern for each
/// cluster that is large, consistent and new enough.
///
/// Everything here is pure: signals go in, pattern candidates come out. Reading
/// the signal store, running this on a schedule and saving the patterns are
/// the host's.
library;

import 'dart:math' as math;

import '../domain/entities/claim.dart';
import '../domain/entities/claim_signal.dart';
import '../domain/entities/pattern.dart';
import 'id_generator.dart';

// ---- signals --------------------------------------------------------------------------

/// How strong a signal is: clear outcomes count most, a pending claim least.
double signalStrengthOf(ClaimStatus status, double confidence) =>
    switch (status) {
      ClaimStatus.supported => confidence > 0.9 ? 1.0 : 0.8,
      ClaimStatus.unsupported => confidence > 0.9 ? 1.0 : 0.7,
      ClaimStatus.conflicting || ClaimStatus.disputed => 0.9,
      _ => 0.3,
    };

ClaimSignalType signalTypeOf(ClaimStatus status) => switch (status) {
      ClaimStatus.supported ||
      ClaimStatus.validated ||
      ClaimStatus.resolved =>
        ClaimSignalType.positive,
      ClaimStatus.unsupported ||
      ClaimStatus.rejected =>
        ClaimSignalType.negative,
      ClaimStatus.conflicting ||
      ClaimStatus.disputed =>
        ClaimSignalType.conflict,
      _ => ClaimSignalType.pending,
    };

/// A claim's structural pattern: its words with the subject and object replaced
/// by `X` and `Y` when the claim is structured (`X causes Y`), else its first
/// words lower-cased. Hosts with a better extractor pass `structuralPattern`.
String structuralPatternOf(VerifiableClaim c) {
  if (c.predicate != null && c.subject != null) {
    return 'X ${c.predicate!.toLowerCase()} ${c.object != null ? 'Y' : ''}'
        .trim();
  }
  final words = c.statement
      .toLowerCase()
      .split(RegExp(r'\s+'))
      .where((w) => w.isNotEmpty)
      .take(6);
  return words.join(' ');
}

/// The signal a validated claim leaves.
ClaimSignal extractClaimSignal(
  VerifiableClaim claim,
  ValidationContext context, {
  String? domain,
  String? structuralPattern,
  List<String> factTypes = const [],
  ValidationOutcome? outcome,
  DateTime? now,
}) {
  final at = now ?? DateTime.now();
  return ClaimSignal(
    signalId: generateId('sig'),
    claimId: claim.claimId,
    type: signalTypeOf(claim.verificationStatus),
    timestamp: at,
    context: context,
    features: ClaimFeatures(
      claimType: claim.claimType.name,
      domain: domain ?? (claim.metadata['domain'] as String?) ?? 'general',
      structuralPattern: structuralPattern ?? structuralPatternOf(claim),
      factTypes: factTypes,
      outcome: outcome ??
          ValidationOutcome(
            isValid: signalTypeOf(claim.verificationStatus) ==
                ClaimSignalType.positive,
            supportingFactIds: claim.supportingEvidenceIds,
            evidenceStrength: claim.confidence,
          ),
    ),
    signalStrength:
        signalStrengthOf(claim.verificationStatus, claim.confidence),
    createdAt: at,
  );
}

// ---- features -----------------------------------------------------------------------------

const int structuralDimensions = 64;
const double _eps = 1e-9;

/// A signal as numbers. [toVector] concatenates the parts.
class ClaimFeatureVector {
  const ClaimFeatureVector({
    required this.signalId,
    required this.structural,
    required this.domain,
    required this.claimType,
    required this.factType,
    required this.outcome,
    required this.confidence,
    required this.temporal,
  });

  final String signalId;
  final List<double> structural, domain, claimType, factType, outcome, temporal;
  final double confidence;

  List<double> toVector() => [
        ...structural,
        ...domain,
        ...claimType,
        ...factType,
        ...outcome,
        confidence,
        ...temporal
      ];
}

/// Encodes signals against the vocabularies of the batch (domains, claim types,
/// fact types), so the same encoder must be used for all signals compared.
class ClaimFeatureEncoder {
  ClaimFeatureEncoder(Iterable<ClaimSignal> signals)
      : domains = _sortedSet(signals.map((s) => s.features.domain)),
        claimTypes = _sortedSet(signals.map((s) => s.features.claimType)),
        factTypes = _sortedSet(signals.expand((s) => s.features.factTypes));

  final List<String> domains, claimTypes, factTypes;
  static const outcomes = ['validated', 'rejected', 'disputed', 'pending'];

  static List<String> _sortedSet(Iterable<String> v) =>
      v.toSet().toList()..sort();

  List<double> _oneHot(List<String> vocab, String v) =>
      [for (final x in vocab) x == v ? 1.0 : 0.0];

  /// Structural pattern as a 64-dimensional hashed bag of words, length
  /// normalised (no model needed; a host with embeddings can supply its own
  /// vectors to [claimFeatureDistance]).
  static List<double> structuralEmbedding(String pattern) {
    final v = List<double>.filled(structuralDimensions, 0.0);
    for (final w in pattern
        .toLowerCase()
        .split(RegExp(r'[^\p{L}\p{N}]+', unicode: true))
        .where((w) => w.isNotEmpty)) {
      var h = 5381;
      for (final r in w.runes) {
        h = ((h * 33) ^ r) & 0x7fffffff;
      }
      v[h % structuralDimensions] += 1.0;
    }
    final n = math.sqrt(v.fold<double>(0, (s, x) => s + x * x));
    return n == 0 ? v : [for (final x in v) x / n];
  }

  ClaimFeatureVector encode(ClaimSignal s, {DateTime? now}) {
    final f = s.features;
    final at = s.timestamp.toUtc();
    final age = (now ?? DateTime.now()).difference(s.timestamp).inDays;
    final outcome = switch (s.type) {
      ClaimSignalType.positive => 'validated',
      ClaimSignalType.negative => 'rejected',
      ClaimSignalType.conflict => 'disputed',
      ClaimSignalType.pending => 'pending',
    };
    return ClaimFeatureVector(
      signalId: s.signalId,
      structural: structuralEmbedding(f.structuralPattern),
      domain: _oneHot(domains, f.domain),
      claimType: _oneHot(claimTypes, f.claimType),
      factType: [
        for (final t in factTypes)
          f.factTypes.contains(t) ? 1.0 / f.factTypes.length : 0.0,
      ],
      outcome: _oneHot(outcomes, outcome),
      confidence: f.outcome.evidenceStrength,
      temporal: [at.hour / 24.0, at.weekday / 7.0, 1.0 / (1.0 + age / 30.0)],
    );
  }
}

double _dot(List<double> a, List<double> b) {
  var s = 0.0;
  for (var i = 0; i < a.length && i < b.length; i++) {
    s += a[i] * b[i];
  }
  return s;
}

double _norm(List<double> a) => math.sqrt(_dot(a, a));

double cosineDistance(List<double> a, List<double> b) =>
    1.0 - _dot(a, b) / (_norm(a) * _norm(b) + _eps);

/// Share of positions that differ, 0..1.
double hammingDistance(List<double> a, List<double> b) {
  if (a.isEmpty) return 0.0;
  var diff = 0;
  for (var i = 0; i < a.length; i++) {
    if ((a[i] - b[i]).abs() > _eps) diff++;
  }
  return diff / a.length;
}

double jaccardDistance(List<double> a, List<double> b) {
  var inter = 0.0, union = 0.0;
  for (var i = 0; i < a.length; i++) {
    inter += math.min(a[i], b[i]);
    union += math.max(a[i], b[i]);
  }
  return union == 0 ? 0.0 : 1.0 - inter / (union + _eps);
}

double euclideanDistance(List<double> a, List<double> b) {
  var s = 0.0;
  for (var i = 0; i < a.length; i++) {
    s += (a[i] - b[i]) * (a[i] - b[i]);
  }
  return math.sqrt(s);
}

/// How far apart two signals are, 0..about 1: structural 0.40, domain 0.20,
/// claim type 0.15, fact types 0.10, outcome 0.10, temporal 0.05.
double claimFeatureDistance(ClaimFeatureVector a, ClaimFeatureVector b) =>
    0.40 * cosineDistance(a.structural, b.structural) +
    0.20 * hammingDistance(a.domain, b.domain) +
    0.15 * hammingDistance(a.claimType, b.claimType) +
    0.10 * jaccardDistance(a.factType, b.factType) +
    0.10 * hammingDistance(a.outcome, b.outcome) +
    0.05 * euclideanDistance(a.temporal, b.temporal);

/// Density-based clustering. Returns clusters as lists of indexes into
/// [vectors]; noise belongs to no cluster.
List<List<int>> dbscan(
  List<ClaimFeatureVector> vectors, {
  double epsilon = 0.3,
  int minClusterSize = 5,
}) {
  final n = vectors.length;
  final label = List<int>.filled(n, -2); // -2 unvisited, -1 noise
  List<int> near(int i) => [
        for (var j = 0; j < n; j++)
          if (claimFeatureDistance(vectors[i], vectors[j]) <= epsilon) j,
      ];
  var cluster = 0;
  for (var i = 0; i < n; i++) {
    if (label[i] != -2) continue;
    final seeds = near(i);
    if (seeds.length < minClusterSize) {
      label[i] = -1;
      continue;
    }
    label[i] = cluster;
    final queue = [...seeds];
    for (var q = 0; q < queue.length; q++) {
      final j = queue[q];
      if (label[j] == -1) label[j] = cluster;
      if (label[j] != -2) continue;
      label[j] = cluster;
      final more = near(j);
      if (more.length >= minClusterSize) queue.addAll(more);
    }
    cluster++;
  }
  return [
    for (var c = 0; c < cluster; c++)
      [
        for (var i = 0; i < n; i++)
          if (label[i] == c) i
      ],
  ];
}

/// The member with the least total distance to the others.
int findMedoid(List<ClaimFeatureVector> members) {
  var best = 0;
  var bestTotal = double.infinity;
  for (var i = 0; i < members.length; i++) {
    var total = 0.0;
    for (var j = 0; j < members.length; j++) {
      total += claimFeatureDistance(members[i], members[j]);
    }
    if (total < bestTotal) {
      bestTotal = total;
      best = i;
    }
  }
  return best;
}

// ---- mining -----------------------------------------------------------------------------------

class PatternMiningConfig {
  const PatternMiningConfig({
    this.windowDays = 7,
    this.minSignalsForMining = 10,
    this.minClusterSize = 5,
    this.epsilon = 0.3,
    this.minObservations = 5,
    this.maxContradictionRate = 0.2,
    this.deduplicationThreshold = 0.85,
  });

  final int windowDays, minSignalsForMining, minClusterSize, minObservations;
  final double epsilon, maxContradictionRate, deduplicationThreshold;
}

/// Why a cluster did not become a pattern.
enum MiningRejection { tooFewObservations, tooContradicted, duplicate }

class MiningResult {
  const MiningResult({
    required this.patterns,
    required this.rejected,
    required this.signalsUsed,
  });

  /// New proposed patterns, one per accepted cluster.
  final List<Pattern> patterns;

  /// Clusters left out, by reason.
  final Map<MiningRejection, int> rejected;
  final int signalsUsed;
}

/// Similarity of the structural words of two patterns, 0..1 (Jaccard of their
/// word sets), used to find duplicates.
double patternSimilarity(String a, String b) {
  Set<String> words(String s) => s
      .toLowerCase()
      .split(RegExp(r'[^\p{L}\p{N}]+', unicode: true))
      .where((w) => w.isNotEmpty)
      .toSet();
  final x = words(a), y = words(b);
  if (x.isEmpty && y.isEmpty) return 1.0;
  return x.intersection(y).length / x.union(y).length;
}

/// Mine patterns from [signals] of one workspace.
///
/// Signals older than the window are ignored; fewer than `minSignalsForMining`
/// in the window mines nothing. Each cluster of at least `minClusterSize`
/// becomes a proposed pattern when it has `minObservations` positive signals, a
/// contradiction rate (negative + conflict) at most `maxContradictionRate`, and
/// is not a duplicate (`deduplicationThreshold`) of [existing] patterns of the
/// same domain. The pattern's name is the cluster's most central structural
/// pattern; its features record domain, claim type, fact types and the signals.
MiningResult minePatterns(
  String workspaceId,
  List<ClaimSignal> signals, {
  List<Pattern> existing = const [],
  PatternMiningConfig config = const PatternMiningConfig(),
  DateTime? now,
}) {
  final at = now ?? DateTime.now();
  final window = signals
      .where((s) =>
          at.difference(s.timestamp) <= Duration(days: config.windowDays))
      .toList();
  final rejected = {for (final r in MiningRejection.values) r: 0};
  if (window.length < config.minSignalsForMining) {
    return MiningResult(patterns: const [], rejected: rejected, signalsUsed: 0);
  }
  final encoder = ClaimFeatureEncoder(window);
  final vectors = [for (final s in window) encoder.encode(s, now: at)];
  final clusters = dbscan(vectors,
      epsilon: config.epsilon, minClusterSize: config.minClusterSize);
  final out = <Pattern>[];
  for (final idx in clusters) {
    final members = [for (final i in idx) window[i]];
    final positives =
        members.where((s) => s.type == ClaimSignalType.positive).toList();
    final contradictions = members
        .where((s) =>
            s.type == ClaimSignalType.negative ||
            s.type == ClaimSignalType.conflict)
        .length;
    if (positives.length < config.minObservations) {
      rejected[MiningRejection.tooFewObservations] =
          rejected[MiningRejection.tooFewObservations]! + 1;
      continue;
    }
    if (contradictions / members.length > config.maxContradictionRate) {
      rejected[MiningRejection.tooContradicted] =
          rejected[MiningRejection.tooContradicted]! + 1;
      continue;
    }
    final medoid = members[findMedoid([for (final i in idx) vectors[i]])];
    final domain = medoid.features.domain;
    final structural = medoid.features.structuralPattern;
    final duplicate = [...existing, ...out].any((p) =>
        (p.features['domain'] ?? domain) == domain &&
        patternSimilarity(
                '${p.features['structuralPattern'] ?? p.name}', structural) >=
            config.deduplicationThreshold);
    if (duplicate) {
      rejected[MiningRejection.duplicate] =
          rejected[MiningRejection.duplicate]! + 1;
      continue;
    }
    final factTypes =
        {for (final s in members) ...s.features.factTypes}.toList()..sort();
    final supporting = {
      for (final s in positives) ...s.features.outcome.supportingFactIds,
    }.toList();
    final last =
        members.map((s) => s.timestamp).reduce((a, b) => a.isAfter(b) ? a : b);
    out.add(Pattern(
      patternId: generateId('pat'),
      workspaceId: workspaceId,
      name: structural,
      description: 'Recurring $structural in $domain '
          '(${positives.length} validated of ${members.length} claims)',
      features: {
        'domain': domain,
        'structuralPattern': structural,
        'claimType': medoid.features.claimType,
        'factTypes': factTypes,
        'signalCount': members.length,
        'positiveCount': positives.length,
        'sourceSignalIds': [for (final s in members) s.signalId],
      },
      supportingFactIds: supporting,
      confidence: positives.length / members.length,
      contradictionCount: contradictions,
      status: PatternStatus.proposed,
      lastObservedAt: last,
      createdAt: at,
      updatedAt: at,
    ));
  }
  return MiningResult(
      patterns: out, rejected: rejected, signalsUsed: window.length);
}
