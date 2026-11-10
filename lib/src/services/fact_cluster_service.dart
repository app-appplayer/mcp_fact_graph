/// FactClusterService - facts that describe the same real-world occurrence
/// (FR-GRAPH-004).
///
/// Clustering is deduplication: the same meeting reported by an email, a
/// calendar entry and a chat are three facts from three sources and one
/// cluster. It is not correction (`supersedes`: one source, a value put right).
/// A cluster names a primary fact, lists its members, carries a payload merged
/// from them and an audit trail; each member fact points back at its cluster
/// (`Fact.factClusterId`). Views and reports read the cluster's primary rather
/// than counting an occurrence once per source.
library;

import '../domain/entities/fact.dart';
import '../domain/entities/fact_cluster.dart';
import '../ports/storage_port.dart';
import 'id_generator.dart';

class FactClusterService {
  FactClusterService({
    required FactClusterStoragePort clusters,
    required FactStoragePort facts,
    DateTime Function()? clock,
  })  : _clusters = clusters,
        _facts = facts,
        _clock = clock ?? DateTime.now;

  final FactClusterStoragePort _clusters;
  final FactStoragePort _facts;
  final DateTime Function() _clock;

  Future<Fact> _fact(String id) async {
    final f = await _facts.getFact(id);
    if (f == null) throw ArgumentError('Fact not found: $id');
    return f;
  }

  Future<FactCluster> _cluster(String id) async {
    final c = await _clusters.getFactCluster(id);
    if (c == null) throw ArgumentError('Fact cluster not found: $id');
    return c;
  }

  FactClusterAuditEntry _audit(String action,
          {String? factId, String? reason, String? actor}) =>
      FactClusterAuditEntry(
        timestamp: _clock(),
        action: action,
        factId: factId,
        reason: reason,
        actor: actor,
      );

  /// The payload of a cluster: the primary's payload, with any key the primary
  /// lacks filled from the other members, most recent first.
  static Map<String, dynamic> mergePayloads(Fact primary, List<Fact> others) {
    final merged = Map<String, dynamic>.from(primary.payload);
    final ordered = [...others]
      ..sort((a, b) => b.occurredAt.compareTo(a.occurredAt));
    for (final f in ordered) {
      f.payload.forEach((k, v) => merged.putIfAbsent(k, () => v));
    }
    return merged;
  }

  /// Put [factIds] (at least two) in one cluster. They must exist, be of one
  /// fact type and one workspace. [primaryFactId] is the representative (default:
  /// the most recently occurred). Facts already in a cluster bring their cluster
  /// with them: that cluster becomes `merged` (`mergedInto` the new one) and its
  /// members join. Returns the new cluster.
  Future<FactCluster> merge(
    List<String> factIds, {
    String? primaryFactId,
    String? reason,
    String? actor,
  }) async {
    final ids = factIds.toSet().toList();
    if (ids.length < 2) {
      throw ArgumentError('A cluster needs at least two distinct facts');
    }
    final facts = [for (final id in ids) await _fact(id)];
    if (facts.map((f) => f.factType).toSet().length > 1) {
      throw ArgumentError('Facts of different types cannot form a cluster');
    }
    if (facts.map((f) => f.workspaceId).toSet().length > 1) {
      throw ArgumentError(
          'Facts of different workspaces cannot form a cluster');
    }
    final absorbed = <FactCluster>[];
    final members = {...ids};
    for (final f in facts) {
      final cid = f.factClusterId;
      if (cid == null || absorbed.any((c) => c.factClusterId == cid)) continue;
      final existing = await _clusters.getFactCluster(cid);
      if (existing != null && existing.status == FactClusterStatus.active) {
        absorbed.add(existing);
        members.addAll(existing.memberFactIds);
      }
    }
    final all = [for (final id in members) await _fact(id)];
    final byRecency = [...all]
      ..sort((a, b) => b.occurredAt.compareTo(a.occurredAt));
    final primary = primaryFactId == null
        ? byRecency.first
        : all.firstWhere((f) => f.factId == primaryFactId,
            orElse: () => throw ArgumentError(
                'The primary fact $primaryFactId is not among the facts'));
    final now = _clock();
    final cluster = FactCluster(
      factClusterId: generateId('fcl'),
      factType: primary.factType,
      primaryFactId: primary.factId,
      memberFactIds: members.toList(),
      mergedPayload: mergePayloads(
          primary, all.where((f) => f.factId != primary.factId).toList()),
      auditTrail: [
        _audit('created', reason: reason, actor: actor),
        for (final id in ids)
          _audit('added', factId: id, reason: reason, actor: actor),
      ],
      createdAt: now,
      updatedAt: now,
    );
    await _clusters.saveFactCluster(cluster);
    for (final old in absorbed) {
      await _clusters.saveFactCluster(old.copyWith(
        status: FactClusterStatus.merged,
        mergedInto: cluster.factClusterId,
        auditTrail: [
          ...old.auditTrail,
          _audit('merged', reason: reason, actor: actor),
        ],
        updatedAt: now,
      ));
    }
    for (final f in all) {
      await _facts.saveFact(f.copyWith(factClusterId: cluster.factClusterId));
    }
    return cluster;
  }

  /// Take [factId] out of its cluster into a cluster of its own. The original
  /// keeps the rest (a new primary when the split fact was the primary; archived
  /// when nothing is left); both audit trails say so. Returns the original
  /// cluster as it is now and the new one.
  Future<({FactCluster original, FactCluster created})> split(
    String clusterId,
    String factId, {
    String? reason,
    String? actor,
  }) async {
    final cluster = await _cluster(clusterId);
    if (!cluster.memberFactIds.contains(factId)) {
      throw ArgumentError('Fact $factId is not in cluster $clusterId');
    }
    final fact = await _fact(factId);
    final rest = [
      for (final id in cluster.memberFactIds)
        if (id != factId) id,
    ];
    final now = _clock();
    var original = cluster;
    if (rest.isEmpty) {
      original = cluster.copyWith(
        memberFactIds: const [],
        status: FactClusterStatus.archived,
        auditTrail: [
          ...cluster.auditTrail,
          _audit('removed', factId: factId, reason: reason, actor: actor),
          _audit('archived', reason: 'no members left', actor: actor),
        ],
        updatedAt: now,
      );
    } else {
      final restFacts = [for (final id in rest) await _fact(id)];
      final byRecency = [...restFacts]
        ..sort((a, b) => b.occurredAt.compareTo(a.occurredAt));
      final primary = cluster.primaryFactId == factId
          ? byRecency.first
          : restFacts.firstWhere((f) => f.factId == cluster.primaryFactId);
      original = cluster.copyWith(
        memberFactIds: rest,
        primaryFactId: primary.factId,
        mergedPayload: mergePayloads(primary,
            restFacts.where((f) => f.factId != primary.factId).toList()),
        auditTrail: [
          ...cluster.auditTrail,
          _audit('removed', factId: factId, reason: reason, actor: actor),
        ],
        updatedAt: now,
      );
    }
    final created = FactCluster(
      factClusterId: generateId('fcl'),
      factType: fact.factType,
      primaryFactId: factId,
      memberFactIds: [factId],
      mergedPayload: Map<String, dynamic>.from(fact.payload),
      auditTrail: [
        _audit('created',
            reason: 'split from $clusterId${reason == null ? '' : ': $reason'}',
            actor: actor),
      ],
      createdAt: now,
      updatedAt: now,
    );
    await _clusters.saveFactCluster(original);
    await _clusters.saveFactCluster(created);
    await _facts.saveFact(fact.copyWith(factClusterId: created.factClusterId));
    return (original: original, created: created);
  }

  /// Archive a cluster; its facts keep pointing at it as history.
  Future<FactCluster> archive(String clusterId,
      {String? reason, String? actor}) async {
    final c = await _cluster(clusterId);
    final archived = c.copyWith(
      status: FactClusterStatus.archived,
      auditTrail: [
        ...c.auditTrail,
        _audit('archived', reason: reason, actor: actor)
      ],
      updatedAt: _clock(),
    );
    await _clusters.saveFactCluster(archived);
    return archived;
  }

  Future<FactCluster?> get(String clusterId) =>
      _clusters.getFactCluster(clusterId);

  /// The active cluster a fact belongs to, if any.
  Future<FactCluster?> forFact(String factId) async {
    final c = await _clusters.getClusterForFact(factId);
    return c != null && c.status == FactClusterStatus.active ? c : null;
  }

  /// Active clusters, newest first.
  Future<List<FactCluster>> list(
      {String? workspaceId, String? factType}) async {
    final all = await _clusters.queryFactClusters(
        FactClusterQuery(factType: factType, status: FactClusterStatus.active));
    // A cluster has no workspace of its own: it is its primary fact's.
    final kept = <FactCluster>[];
    for (final c in all) {
      if (workspaceId != null &&
          (await _facts.getFact(c.primaryFactId))?.workspaceId != workspaceId) {
        continue;
      }
      kept.add(c);
    }
    return kept..sort((a, b) => b.createdAt.compareTo(a.createdAt));
  }

  /// The facts a report should count: every fact, but one per cluster (its
  /// primary).
  Future<List<Fact>> representatives(List<Fact> facts) async {
    final seen = <String>{};
    final out = <Fact>[];
    for (final f in facts) {
      final cid = f.factClusterId;
      if (cid == null) {
        out.add(f);
        continue;
      }
      final c = await _clusters.getFactCluster(cid);
      if (c == null || c.status != FactClusterStatus.active) {
        out.add(f);
      } else if (c.primaryFactId == f.factId && seen.add(cid)) {
        out.add(f);
      }
    }
    return out;
  }
}
