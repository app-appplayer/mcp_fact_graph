/// ClaimValidationQueue - the order in which claims are checked (spec 10).
///
/// The queue is not a separate store: a claim's place in it is kept in the
/// claim itself (`metadata['validation']`: priority, bucket, scores, when it
/// was queued, whether a worker holds it, why it was deferred or disputed), and
/// its state is the claim lifecycle (`pending`, `deferred`, `disputed`,
/// `validated`, `rejected`, `resolved`). So the queue survives a restart and
/// needs nothing but the claim storage.
///
/// The service orders, hands out, and records outcomes; running the checks is
/// the host's (see `selectMethods` / `aggregateResults` in `claim_priority`).
library;

import '../domain/entities/claim.dart';
import '../ports/storage_port.dart';
import 'claim_priority.dart';
import 'context_service.dart';

/// A claim handed out by [ClaimValidationQueue.dequeue].
class QueuedClaim {
  const QueuedClaim(this.claim, this.scores, this.queuedAt);

  final VerifiableClaim claim;
  final PriorityScores scores;
  final DateTime queuedAt;
}

/// Why a claim was put aside for more information.
enum DeferralReason {
  insufficientEvidence,
  awaitingExpert,
  awaitingSource,
  lowConfidence,
  other,
}

/// The state of the queue.
/// The result of recording a dispute.
class DisputeRecord {
  const DisputeRecord({
    required this.disputeId,
    required this.status,
    required this.affectedClaims,
    required this.recommendedAction,
  });
  final String disputeId, status, recommendedAction;
  final List<String> affectedClaims;
}

class ClaimQueueStats {
  const ClaimQueueStats({
    required this.queued,
    required this.inProgress,
    required this.deferred,
    required this.disputed,
    this.oldestWait,
  });

  /// Waiting claims by bucket.
  final Map<PriorityBucket, int> queued;
  final int inProgress, deferred, disputed;

  /// How long the longest-waiting queued claim has waited.
  final Duration? oldestWait;

  int get totalQueued => queued.values.fold(0, (a, b) => a + b);
}

class ClaimValidationQueue {
  /// Told when two nodes are found to contradict, and when that is settled
  /// (the `contradicts` edge, and its removal).
  final Future<void> Function(String workspaceId, String fromId, String toId)?
      onContradiction;
  final Future<void> Function(String a, String b)? onContradictionResolved;

  ClaimValidationQueue({
    this.onContradiction,
    this.onContradictionResolved,
    required ContextStoragePort storage,
    required ContextService context,
    ClaimPriorityCalculator? calculator,
    this.escalateAfter = const {
      PriorityBucket.critical: Duration(minutes: 2),
      PriorityBucket.high: Duration(minutes: 30),
      PriorityBucket.medium: Duration(hours: 12),
      PriorityBucket.low: Duration(days: 3),
    },
    DateTime Function()? clock,
  })  : _storage = storage,
        _context = context,
        calculator = calculator ?? ClaimPriorityCalculator(),
        _clock = clock ?? DateTime.now;

  final ContextStoragePort _storage;
  final ContextService _context;
  final ClaimPriorityCalculator calculator;

  /// How long a queued claim waits before [escalateOverdue] raises it.
  final Map<PriorityBucket, Duration> escalateAfter;
  final DateTime Function() _clock;

  static const _key = 'validation';

  Map<String, dynamic> _meta(VerifiableClaim c) =>
      Map<String, dynamic>.from((c.metadata[_key] as Map?) ?? const {});

  Future<VerifiableClaim> _require(String id) async {
    final c = await _storage.getClaim(id);
    if (c == null) throw ArgumentError('Claim not found: $id');
    return c;
  }

  Future<VerifiableClaim> _save(
      VerifiableClaim claim, Map<String, dynamic> meta) async {
    final updated = claim.copyWith(metadata: {...claim.metadata, _key: meta});
    await _storage.saveClaim(updated);
    return updated;
  }

  // ---- entering the queue ---------------------------------------------------------

  /// Score [claimId] and put it in the queue. An `extracted` claim is moved to
  /// `pending` first; enqueuing a claim again re-scores it and counts as
  /// another request for its urgency. [contradicted] / [contradicting] add the
  /// contradiction boosts.
  Future<QueuedClaim> enqueue(
    String claimId, {
    ClaimPriorityContext context = const ClaimPriorityContext(),
    SystemLoad? load,
    bool contradicted = false,
    bool contradicting = false,
  }) async {
    var claim = await _require(claimId);
    if (claim.verificationStatus == ClaimStatus.extracted) {
      await _context.transitionClaim(claimId, 'extraction.complete',
          guardHolds: true);
      claim = await _require(claimId);
    }
    if (claim.verificationStatus != ClaimStatus.pending) {
      throw StateError(
          'Claim $claimId is ${claim.verificationStatus.name}; only a pending claim is queued');
    }
    final meta = _meta(claim);
    final requests = ((meta['requests'] as num?)?.toInt() ?? 0) + 1;
    final scores = calculator.score(
      claim,
      context: context.withRequests(requests > context.validationRequestCount
          ? requests
          : context.validationRequestCount),
      load: load,
      contradicted: contradicted,
      contradicting: contradicting,
    );
    final now = _clock();
    final saved = await _save(claim, {
      ...meta,
      'priority': scores.total,
      'bucket': scores.bucket.name,
      'scores': scores.toJson(),
      'domain': calculator.domainOf(claim, context),
      'requests': requests,
      'queuedAt': (meta['queuedAt'] as String?) ?? now.toIso8601String(),
      'inProgress': false,
    });
    return QueuedClaim(
        saved, scores, DateTime.parse(_meta(saved)['queuedAt'] as String));
  }

  /// Set a queued claim's priority by hand (0..1); the bucket follows.
  Future<VerifiableClaim> updatePriority(
      String claimId, double priority, String reason) async {
    final claim = await _require(claimId);
    final p = priority.clamp(0.0, 1.0);
    return _save(claim, {
      ..._meta(claim),
      'priority': p,
      'bucket': calculator.thresholds.bucketOf(p).name,
      'priorityReason': reason,
    });
  }

  // ---- handing out -----------------------------------------------------------------

  List<VerifiableClaim> _queued(List<VerifiableClaim> all) => [
        for (final c in all)
          if (c.verificationStatus == ClaimStatus.pending &&
              c.metadata[_key] is Map &&
              _meta(c)['inProgress'] != true)
            c,
      ];

  /// The claims of [workspaceId] in [status], from the store's status index:
  /// a queue read never looks at the decided claims.
  Future<List<VerifiableClaim>> _inStatus(
          String workspaceId, ClaimStatus status) =>
      _storage.queryClaims(
          ClaimQuery(workspaceId: workspaceId, verificationStatus: status));

  /// Take the next claim to check: the highest priority, optionally only from
  /// [minBucket] up, [preferredDomains] first among equals. The claim is marked
  /// in progress until [complete], [defer], [dispute] or [release]. Null when
  /// nothing qualifies.
  Future<QueuedClaim?> dequeue(
    String workspaceId, {
    PriorityBucket? minBucket,
    List<String> preferredDomains = const [],
  }) async {
    final all = await _inStatus(workspaceId, ClaimStatus.pending);
    final candidates = _queued(all).where((c) {
      if (minBucket == null) return true;
      final bucket = PriorityBucket.values
          .byName((_meta(c)['bucket'] as String?) ?? 'low');
      return bucket.index >= minBucket.index;
    }).toList();
    if (candidates.isEmpty) return null;
    int rank(VerifiableClaim c) =>
        preferredDomains.contains(_meta(c)['domain']) ? 0 : 1;
    candidates.sort((a, b) {
      final byPriority = ((_meta(b)['priority'] as num?) ?? 0)
          .compareTo((_meta(a)['priority'] as num?) ?? 0);
      if (byPriority != 0) return byPriority;
      final byDomain = rank(a).compareTo(rank(b));
      if (byDomain != 0) return byDomain;
      return DateTime.parse(_meta(a)['queuedAt'] as String)
          .compareTo(DateTime.parse(_meta(b)['queuedAt'] as String));
    });
    final next = candidates.first;
    final meta = _meta(next);
    final saved = await _save(next, {
      ...meta,
      'inProgress': true,
      'startedAt': _clock().toIso8601String(),
    });
    final json = Map<String, dynamic>.from(meta['scores'] as Map);
    return QueuedClaim(
      saved,
      PriorityScores(
        risk: (json['risk'] as num).toDouble(),
        impact: (json['impact'] as num).toDouble(),
        urgency: (json['urgency'] as num).toDouble(),
        confidenceGap: (json['confidenceGap'] as num).toDouble(),
        source: (json['source'] as num).toDouble(),
        weights: PriorityWeights.standard,
        total: (json['total'] as num).toDouble(),
        bucket: PriorityBucket.values.byName(json['bucket'] as String),
      ),
      DateTime.parse(meta['queuedAt'] as String),
    );
  }

  /// The queued claims in the order they would be handed out, without handing
  /// any out: for a monitor or a planner (`claim.priority`).
  Future<List<QueuedClaim>> peek(
    String workspaceId, {
    PriorityBucket? minBucket,
    String? domain,
    int limit = 20,
  }) async {
    final all = await _inStatus(workspaceId, ClaimStatus.pending);
    final out = <QueuedClaim>[];
    for (final c in _queued(all)) {
      final meta = _meta(c);
      final bucket =
          PriorityBucket.values.byName((meta['bucket'] as String?) ?? 'low');
      if (minBucket != null && bucket.index < minBucket.index) continue;
      if (domain != null && meta['domain'] != domain) continue;
      final j = Map<String, dynamic>.from((meta['scores'] as Map?) ?? const {});
      double d(String k) => (j[k] as num?)?.toDouble() ?? 0.0;
      out.add(QueuedClaim(
        c,
        PriorityScores(
          risk: d('risk'),
          impact: d('impact'),
          urgency: d('urgency'),
          confidenceGap: d('confidenceGap'),
          source: d('source'),
          weights: PriorityWeights.standard,
          total: (meta['priority'] as num?)?.toDouble() ?? 0.0,
          bucket: bucket,
        ),
        DateTime.tryParse('${meta['queuedAt']}') ?? c.createdAt,
      ));
    }
    out.sort((a, b) => b.scores.total.compareTo(a.scores.total));
    return out.take(limit).toList();
  }

  /// Give a claim back to the queue without a verdict (the worker failed).
  Future<VerifiableClaim> release(String claimId) async {
    final claim = await _require(claimId);
    return _save(claim, {..._meta(claim), 'inProgress': false});
  }

  // ---- outcomes --------------------------------------------------------------------

  /// Record the merged verdict of the checks. The claim's confidence becomes
  /// the verdict's.
  ///
  /// - `valid` with confidence ≥ 0.7 → `validated`;
  /// - `invalid` with confidence < 0.3 → `rejected`;
  /// - `disputed` → `disputed`;
  /// - anything else (including `valid` below 0.7 and `invalid` at 0.3 or
  ///   more: not enough to decide) → `deferred`.
  Future<VerifiableClaim> complete(
    String claimId,
    AggregatedValidation verdict, {
    Duration? recheckAfter,
  }) async {
    var claim = await _require(claimId);
    final meta = {
      ..._meta(claim),
      'inProgress': false,
      'result': {
        'decision': verdict.decision.name,
        'confidence': verdict.confidence,
        'methods': [
          for (final r in verdict.methodResults)
            {
              'method': r.method.name,
              'decision': r.decision.name,
              'confidence': r.confidence,
            },
        ],
        'at': _clock().toIso8601String(),
      },
    };
    claim = claim.copyWith(
        confidence: verdict.confidence,
        verifiedAt: _clock(),
        metadata: {...claim.metadata, _key: meta});
    await _storage.saveClaim(claim);
    final c = verdict.confidence;
    switch (verdict.decision) {
      case ValidationDecision.valid when c >= 0.7:
        return _context.transitionClaim(claimId, 'validation.passed',
            guardHolds: true, reason: 'validated');
      case ValidationDecision.invalid when c < 0.3:
        return _context.transitionClaim(claimId, 'validation.failed',
            guardHolds: true, reason: 'rejected');
      case ValidationDecision.disputed:
        return _context.transitionClaim(claimId, 'contradiction.found',
            guardHolds: true, reason: 'checks disagree');
      default:
        return defer(claimId, DeferralReason.lowConfidence,
            checkAfter: recheckAfter);
    }
  }

  /// Put a claim aside until more is known. With [checkAfter], [recheckDeferred]
  /// brings it back when that time has passed.
  Future<VerifiableClaim> defer(
    String claimId,
    DeferralReason reason, {
    Duration? checkAfter,
  }) async {
    var claim = await _require(claimId);
    final now = _clock();
    await _storage.saveClaim(claim.copyWith(metadata: {
      ...claim.metadata,
      _key: {
        ..._meta(claim),
        'inProgress': false,
        'deferralReason': reason.name,
        if (checkAfter != null)
          'checkAfter': now.add(checkAfter).toIso8601String(),
      },
    }));
    return _context.transitionClaim(claimId, 'validation.needsMore',
        guardHolds: true, reason: reason.name);
  }

  /// Bring deferred claims whose check time has passed back into the queue,
  /// re-scored. Returns them.
  Future<List<QueuedClaim>> recheckDeferred(String workspaceId) async {
    final now = _clock();
    final all = await _inStatus(workspaceId, ClaimStatus.deferred);
    final back = <QueuedClaim>[];
    for (final c in all) {
      if (c.verificationStatus != ClaimStatus.deferred) continue;
      final after = _meta(c)['checkAfter'] as String?;
      if (after == null || DateTime.parse(after).isAfter(now)) continue;
      await _context.transitionClaim(c.claimId, 'evidence.available',
          guardHolds: true);
      back.add(await enqueue(c.claimId));
    }
    return back;
  }

  /// Mark a claim as disputed with [contradictingClaimId], and that claim too
  /// when it is still pending. Both are queued for resolution.
  Future<VerifiableClaim> dispute(
    String claimId,
    String contradictingClaimId, {
    String? details,
  }) async {
    final claim = await _require(claimId);
    await _storage.saveClaim(claim.copyWith(metadata: {
      ...claim.metadata,
      _key: {
        ..._meta(claim),
        'inProgress': false,
        'disputedWith': contradictingClaimId,
        if (details != null) 'disputeDetails': details,
      },
    }));
    final disputed = await _context.transitionClaim(
        claimId, 'contradiction.found',
        guardHolds: true, reason: 'contradicts $contradictingClaimId');
    final other = await _storage.getClaim(contradictingClaimId);
    if (other != null && other.verificationStatus == ClaimStatus.pending) {
      await _storage.saveClaim(other.copyWith(metadata: {
        ...other.metadata,
        _key: {
          ..._meta(other),
          'inProgress': false,
          'disputedWith': claimId,
        },
      }));
      await _context.transitionClaim(
          contradictingClaimId, 'contradiction.found',
          guardHolds: true, reason: 'contradicts $claimId');
    }
    await onContradiction?.call(
        claim.workspaceId, claimId, contradictingClaimId);
    return disputed;
  }

  /// Settle a dispute between two claims by [resolveContradiction]. A winner
  /// resolves both claims, and the loser loses the strategy's confidence
  /// penalty; an escalated dispute is left disputed for a person, and
  /// [decide] (`claimId` of the claim that stands) settles it. Returns the
  /// resolution.
  Future<ContradictionResolution> settle(
    ContradictionSide a,
    ContradictionSide b, {
    String? decide,
  }) async {
    var resolution = resolveContradiction(a, b);
    if (resolution.escalated && decide != null) {
      resolution = ContradictionResolution(
        strategy: ContradictionResolutionStrategy.escalation,
        winnerId: decide,
        loserId: decide == a.claimId ? b.claimId : a.claimId,
      );
    } else if (resolution.escalated) {
      return resolution;
    }
    for (final id in [a.claimId, b.claimId]) {
      final claim = await _require(id);
      final isLoser = id == resolution.loserId;
      await _storage.saveClaim(claim.copyWith(
        confidence: isLoser
            ? (claim.confidence - resolution.loserConfidencePenalty)
                .clamp(0.0, 1.0)
            : claim.confidence,
        metadata: {
          ...claim.metadata,
          _key: {
            ..._meta(claim),
            'resolution': {
              'strategy': resolution.strategy.name,
              'winner': resolution.winnerId,
              'loser': resolution.loserId,
              'at': _clock().toIso8601String(),
            },
          },
        },
      ));
      await _context.transitionClaim(id, 'resolution.complete',
          guardHolds: true, reason: resolution.strategy.name);
    }
    await onContradictionResolved?.call(a.claimId, b.claimId);
    return resolution;
  }

  /// Settle a dispute by a person's decision (`validation.resolve`).
  /// [contradictionId] is `<claimId>|<otherClaimId>` or one disputed claim's
  /// id (its partner is read from the dispute record). `preferFirst` /
  /// `preferSecond` make the other claim lose 0.3 confidence, `bothInvalid`
  /// lowers both, `bothValid` and `merge` change neither. Both claims are
  /// resolved and the decision and [reason] are recorded on each.
  Future<ContradictionResolution> resolveDispute(
    String contradictionId,
    String decision, {
    required String reason,
    double penalty = 0.3,
  }) async {
    if (reason.trim().isEmpty)
      throw ArgumentError('A resolution needs a reason');
    const decisions = {
      'preferFirst',
      'preferSecond',
      'bothValid',
      'bothInvalid',
      'merge'
    };
    if (!decisions.contains(decision)) {
      throw ArgumentError('Unknown resolution: $decision');
    }
    final parts = contradictionId.split('|');
    final first = parts.first;
    final second = parts.length > 1
        ? parts[1]
        : (_meta(await _require(first))['disputedWith'] as String?);
    if (second == null) {
      throw StateError('Claim $first is not in a recorded dispute');
    }
    final lost = switch (decision) {
      'preferFirst' => {second},
      'preferSecond' => {first},
      'bothInvalid' => {first, second},
      _ => <String>{},
    };
    for (final id in [first, second]) {
      final claim = await _require(id);
      await _storage.saveClaim(claim.copyWith(
        confidence: lost.contains(id)
            ? (claim.confidence - penalty).clamp(0.0, 1.0)
            : claim.confidence,
        metadata: {
          ...claim.metadata,
          _key: {
            ..._meta(claim),
            'resolution': {
              'strategy': 'manual',
              'decision': decision,
              'reason': reason,
              'at': _clock().toIso8601String(),
            },
          },
        },
      ));
      await _context.transitionClaim(id, 'resolution.complete',
          guardHolds: true, reason: decision);
    }
    await onContradictionResolved?.call(first, second);
    return ContradictionResolution(
      strategy: ContradictionResolutionStrategy.escalation,
      winnerId: decision == 'preferFirst'
          ? first
          : decision == 'preferSecond'
              ? second
              : null,
      loserId: decision == 'preferFirst'
          ? second
          : decision == 'preferSecond'
              ? first
              : null,
      loserConfidencePenalty: lost.isEmpty ? 0 : penalty,
    );
  }

  /// Record a dispute of [claimId] (`claim.dispute`) with another claim or a
  /// fact. The same pair disputed again merges into the earlier record. The
  /// disputed claim moves to `disputed`; so does the other claim when it is
  /// pending. [severity] picks the action: `critical` escalates, `moderate`
  /// goes to manual review, `minor` can be resolved automatically.
  Future<DisputeRecord> recordDispute(
    String claimId, {
    String? contradictingClaimId,
    String? contradictingFactId,
    required String disputeType,
    String? evidence,
    String severity = 'moderate',
  }) async {
    if (contradictingClaimId == null && contradictingFactId == null) {
      throw ArgumentError('A dispute needs a contradicting claim or fact');
    }
    final claim = await _require(claimId);
    final other = contradictingClaimId ?? contradictingFactId!;
    final disputeId = 'dispute:${([claimId, other]..sort()).join('|')}';
    final disputes = [
      for (final d in (claim.metadata['disputes'] as List?) ?? const [])
        (d as Map).cast<String, dynamic>(),
    ];
    final merged = disputes.any((d) => d['disputeId'] == disputeId);
    final entry = {
      'disputeId': disputeId,
      'with': other,
      'withKind': contradictingClaimId != null ? 'claim' : 'fact',
      'type': disputeType,
      'severity': severity,
      if (evidence != null) 'evidence': evidence,
      'at': _clock().toIso8601String(),
    };
    final updated = merged
        ? [
            for (final d in disputes)
              d['disputeId'] == disputeId ? {...d, ...entry} : d
          ]
        : [...disputes, entry];
    await _storage.saveClaim(claim.copyWith(metadata: {
      ...claim.metadata,
      'disputes': updated,
      if (contradictingFactId != null)
        'conflictReason': '$disputeType dispute with fact $contradictingFactId',
    }));
    if (!merged) {
      if (contradictingClaimId != null) {
        await dispute(claimId, contradictingClaimId,
            details: '$disputeType dispute');
      } else if (contradictingFactId != null) {
        await onContradiction?.call(
            claim.workspaceId, claimId, contradictingFactId);
      }
      if (contradictingClaimId == null &&
          claim.verificationStatus != ClaimStatus.conflicting) {
        await _context.transitionClaim(claimId, 'contradiction.found',
            guardHolds: true,
            reason: '$disputeType dispute with fact $contradictingFactId');
      }
    }
    return DisputeRecord(
      disputeId: disputeId,
      status: merged ? 'mergedExisting' : 'created',
      affectedClaims: [
        claimId,
        if (contradictingClaimId != null) contradictingClaimId
      ],
      recommendedAction: switch (severity) {
        'critical' => 'escalate',
        'minor' => 'autoResolve',
        _ => 'manualReview',
      },
    );
  }

  /// Where a claim stands in validation (`claim.status`): its state, the
  /// confidence, when and how it was last checked, and the claims it is
  /// disputed with.
  Future<Map<String, dynamic>> statusOf(String claimId) async {
    final claim = await _require(claimId);
    final meta = _meta(claim);
    final result = (meta['result'] as Map?)?.cast<String, dynamic>();
    final queued = claim.verificationStatus == ClaimStatus.pending &&
        meta['bucket'] != null;
    return {
      'state': meta['inProgress'] == true
          ? 'inProgress'
          : queued
              ? 'queued'
              : claim.verificationStatus.name,
      'confidence': claim.confidence,
      if (meta['priority'] != null) 'priority': meta['priority'],
      if (meta['bucket'] != null) 'bucket': meta['bucket'],
      'validatedAt': result?['at'],
      'methods': result?['methods'] ?? const [],
      'contradictions': [
        if (meta['disputedWith'] != null) meta['disputedWith']
      ],
    };
  }

  /// The validation queue in numbers (`validation.stats`): how many wait, by
  /// bucket and domain, how long they have waited, and how many were settled
  /// in the last hour.
  Future<Map<String, dynamic>> report(String workspaceId) async {
    final now = _clock();
    final all = await _inStatus(workspaceId, ClaimStatus.pending);
    final waiting = _queued(all);
    final byBucket = <String, int>{};
    final byDomain = <String, int>{};
    final waits = <String, List<int>>{};
    for (final c in waiting) {
      final m = _meta(c);
      final bucket = '${m['bucket'] ?? 'low'}';
      byBucket[bucket] = (byBucket[bucket] ?? 0) + 1;
      final domain = '${m['domain'] ?? 'general'}';
      byDomain[domain] = (byDomain[domain] ?? 0) + 1;
      final at = DateTime.tryParse('${m['queuedAt']}');
      if (at != null) (waits[bucket] ??= []).add(now.difference(at).inSeconds);
    }
    var settled = 0;
    for (final c in all) {
      final at = DateTime.tryParse('${(_meta(c)['result'] as Map?)?['at']}');
      if (at != null && now.difference(at) < const Duration(hours: 1))
        settled++;
    }
    return {
      'totalPending': waiting.length,
      'byBucket': byBucket,
      'byDomain': byDomain,
      'averageWaitTime': {
        for (final e in waits.entries)
          e.key: e.value.reduce((a, b) => a + b) ~/ e.value.length,
      },
      'processingRate': settled,
    };
  }

  /// Compare a claim with the workspace's other claims and, for each
  /// contradiction found, mark both disputed. Returns the contradictions.
  Future<List<Contradiction>> detectAndDispute(
    String claimId, {
    SemanticContradictionScorer? semantic,
  }) async {
    final claim = await _require(claimId);
    final others = [
      for (final c in await _storage
          .queryClaims(ClaimQuery(workspaceId: claim.workspaceId)))
        if (c.claimId != claimId &&
            c.verificationStatus != ClaimStatus.unsupported)
          c,
    ];
    final found = await detectContradictions(claim, others, semantic: semantic);
    for (final c in found) {
      await dispute(claimId, c.otherClaimId,
          details: '${c.type.name} contradiction (${c.confidence})');
    }
    return found;
  }

  // ---- upkeep ----------------------------------------------------------------------

  /// Raise claims that have waited past their bucket's [escalateAfter] to the
  /// floor of the next bucket up, so nothing starves. Returns the claim ids
  /// raised.
  Future<List<String>> escalateOverdue(String workspaceId) async {
    final now = _clock();
    final raised = <String>[];
    final all = await _inStatus(workspaceId, ClaimStatus.pending);
    for (final c in _queued(all)) {
      final meta = _meta(c);
      final bucket =
          PriorityBucket.values.byName((meta['bucket'] as String?) ?? 'low');
      if (bucket == PriorityBucket.critical) continue;
      final limit = escalateAfter[bucket];
      if (limit == null) continue;
      final since =
          DateTime.parse((meta['escalatedAt'] ?? meta['queuedAt']) as String);
      if (now.difference(since) < limit) continue;
      final next = PriorityBucket.values[bucket.index + 1];
      await _save(c, {
        ...meta,
        'priority': calculator.thresholds.floorOf(next),
        'bucket': next.name,
        'escalatedAt': now.toIso8601String(),
      });
      raised.add(c.claimId);
    }
    return raised;
  }

  Future<ClaimQueueStats> stats(String workspaceId) async {
    final now = _clock();
    final all =
        await _storage.queryClaims(ClaimQuery(workspaceId: workspaceId));
    final queued = {for (final b in PriorityBucket.values) b: 0};
    var inProgress = 0, deferred = 0, disputed = 0;
    Duration? oldest;
    for (final c in all) {
      final meta = _meta(c);
      switch (c.verificationStatus) {
        case ClaimStatus.pending when c.metadata[_key] is Map:
          if (meta['inProgress'] == true) {
            inProgress++;
          } else {
            final b = PriorityBucket.values
                .byName((meta['bucket'] as String?) ?? 'low');
            queued[b] = queued[b]! + 1;
            final wait =
                now.difference(DateTime.parse(meta['queuedAt'] as String));
            if (oldest == null || wait > oldest) oldest = wait;
          }
        case ClaimStatus.deferred:
          deferred++;
        case ClaimStatus.disputed:
          disputed++;
        default:
          break;
      }
    }
    return ClaimQueueStats(
      queued: queued,
      inProgress: inProgress,
      deferred: deferred,
      disputed: disputed,
      oldestWait: oldest,
    );
  }
}
