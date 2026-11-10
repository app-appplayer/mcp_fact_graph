/// Storage of graph edges and of edges that could not be decided yet.
library;

import '../graph/fact_edge.dart';

/// Why an edge was not created.
enum UnresolvedReason {
  lowConfidence,
  ambiguousType,
  missingEntity,
  conflictingEvidence,
  needsUserInput,
}

/// An edge someone proposed that waits for more evidence or a decision.
class UnresolvedEdge {
  const UnresolvedEdge({
    required this.id,
    required this.workspaceId,
    required this.type,
    required this.sourceId,
    required this.targetId,
    required this.confidence,
    required this.reason,
    required this.createdAt,
    this.detail,
    this.metadata = const {},
  });

  final String id;
  final String workspaceId;
  final EdgeType type;
  final String sourceId, targetId;
  final double confidence;
  final UnresolvedReason reason;
  final DateTime createdAt;
  final String? detail;
  final Map<String, dynamic> metadata;

  Map<String, dynamic> toJson() => {
        'id': id,
        'workspaceId': workspaceId,
        'type': type.name,
        'sourceId': sourceId,
        'targetId': targetId,
        'confidence': confidence,
        'reason': reason.name,
        'createdAt': createdAt.toUtc().toIso8601String(),
        if (detail != null) 'detail': detail,
        if (metadata.isNotEmpty) 'metadata': metadata,
      };

  factory UnresolvedEdge.fromJson(Map<String, dynamic> j) => UnresolvedEdge(
        id: j['id'] as String,
        workspaceId: j['workspaceId'] as String,
        type: EdgeType.fromString(j['type'] as String? ?? 'relatesTo'),
        sourceId: j['sourceId'] as String,
        targetId: j['targetId'] as String,
        confidence: (j['confidence'] as num).toDouble(),
        reason: UnresolvedReason.values.byName(j['reason'] as String),
        createdAt: DateTime.parse(j['createdAt'] as String),
        detail: j['detail'] as String?,
        metadata: Map<String, dynamic>.from(j['metadata'] as Map? ?? const {}),
      );

  UnresolvedEdge copyWith({double? confidence, UnresolvedReason? reason}) =>
      UnresolvedEdge(
        id: id,
        workspaceId: workspaceId,
        type: type,
        sourceId: sourceId,
        targetId: targetId,
        confidence: confidence ?? this.confidence,
        reason: reason ?? this.reason,
        createdAt: createdAt,
        detail: detail,
        metadata: metadata,
      );
}

/// Filters for [EdgeStoragePort.queryEdges]; all that are given must match.
class EdgeQuery {
  const EdgeQuery({this.workspaceId, this.type, this.sourceId, this.targetId});

  final String? workspaceId;
  final EdgeType? type;
  final String? sourceId, targetId;
}

abstract class EdgeStoragePort {
  Future<void> saveEdge(FactEdge edge, {String? workspaceId});
  Future<FactEdge?> getEdge(String edgeId);

  /// Edges matching [query], oldest first.
  Future<List<FactEdge>> queryEdges(EdgeQuery query);

  /// Edges that start or end at [nodeId].
  Future<List<FactEdge>> edgesOf(String nodeId);
  Future<void> deleteEdge(String edgeId);

  Future<void> saveUnresolved(UnresolvedEdge edge);
  Future<UnresolvedEdge?> getUnresolved(String id);
  Future<List<UnresolvedEdge>> queryUnresolved(String workspaceId,
      {UnresolvedReason? reason});
  Future<void> deleteUnresolved(String id);
}

/// In-memory edge storage, also the base to subclass for persistence.
///
/// Edges are indexed by source node, by target node and by workspace, so a
/// query that names a node or a workspace reads the edges of that node or
/// workspace, not every edge; the edge triggers ask for edges by node on every
/// write.
class InMemoryEdgeStorage implements EdgeStoragePort {
  final Map<String, FactEdge> _edges = {};
  final Map<String, String?> _workspaces = {};
  final Map<String, UnresolvedEdge> _unresolved = {};
  int _seq = 0;
  final Map<String, int> _order = {};

  /// Node id -> ids of the edges that start there / end there.
  final Map<String, Set<String>> _bySource = {};
  final Map<String, Set<String>> _byTarget = {};

  /// Workspace id -> edge ids (edges saved without a workspace are under
  /// null).
  final Map<String?, Set<String>> _byWorkspace = {};

  void _unindex(FactEdge e) {
    _bySource[e.sourceId]?.remove(e.id);
    _byTarget[e.targetId]?.remove(e.id);
    _byWorkspace[_workspaces[e.id]]?.remove(e.id);
  }

  @override
  Future<void> saveEdge(FactEdge edge, {String? workspaceId}) async {
    final previous = _edges[edge.id];
    if (previous != null) _unindex(previous);
    _edges[edge.id] = edge;
    _workspaces[edge.id] = workspaceId ?? _workspaces[edge.id];
    _order.putIfAbsent(edge.id, () => _seq++);
    _bySource.putIfAbsent(edge.sourceId, () => {}).add(edge.id);
    _byTarget.putIfAbsent(edge.targetId, () => {}).add(edge.id);
    _byWorkspace.putIfAbsent(_workspaces[edge.id], () => {}).add(edge.id);
  }

  @override
  Future<FactEdge?> getEdge(String edgeId) async => _edges[edgeId];

  @override
  Future<List<FactEdge>> queryEdges(EdgeQuery q) async {
    // Start from the smallest index the query names; a query naming none
    // reads every edge.
    final sets = <Set<String>>[
      if (q.sourceId != null) _bySource[q.sourceId] ?? const {},
      if (q.targetId != null) _byTarget[q.targetId] ?? const {},
      if (q.workspaceId != null) _byWorkspace[q.workspaceId] ?? const {},
    ];
    final Iterable<FactEdge> source = sets.isEmpty
        ? _edges.values
        : [
            for (final id
                in sets.reduce((a, b) => a.length <= b.length ? a : b))
              if (_edges[id] case final e?) e,
          ];
    final out = source.where((e) =>
        (q.type == null || e.type == q.type) &&
        (q.sourceId == null || e.sourceId == q.sourceId) &&
        (q.targetId == null || e.targetId == q.targetId) &&
        (q.workspaceId == null || _workspaces[e.id] == q.workspaceId));
    return out.toList()..sort((a, b) => _order[a.id]!.compareTo(_order[b.id]!));
  }

  @override
  Future<List<FactEdge>> edgesOf(String nodeId) async {
    final ids = {...?_bySource[nodeId], ...?_byTarget[nodeId]};
    return [
      for (final id in ids)
        if (_edges[id] case final e?) e,
    ]..sort((a, b) => _order[a.id]!.compareTo(_order[b.id]!));
  }

  @override
  Future<void> deleteEdge(String edgeId) async {
    final removed = _edges.remove(edgeId);
    if (removed != null) _unindex(removed);
    _workspaces.remove(edgeId);
    _order.remove(edgeId);
  }

  @override
  Future<void> saveUnresolved(UnresolvedEdge edge) async =>
      _unresolved[edge.id] = edge;

  @override
  Future<UnresolvedEdge?> getUnresolved(String id) async => _unresolved[id];

  @override
  Future<List<UnresolvedEdge>> queryUnresolved(String workspaceId,
          {UnresolvedReason? reason}) async =>
      [
        for (final u in _unresolved.values)
          if (u.workspaceId == workspaceId &&
              (reason == null || u.reason == reason))
            u,
      ]..sort((a, b) => a.createdAt.compareTo(b.createdAt));

  @override
  Future<void> deleteUnresolved(String id) async => _unresolved.remove(id);
}
