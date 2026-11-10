/// EdgeTriggerService - which edges the graph gets, when (spec 06).
///
/// Edges are created in two tracks. At ingest time, cheap rules create
/// foundation edges the moment a record is made (`onFactCreated`,
/// `onSummaryCreated`, ...). At query time, edges found while building a
/// context are created when they are confident enough and otherwise wait in an
/// unresolved queue for evidence or a decision (`considerEdge`). Weights move
/// by rule (co-occurrence, confirmation, contradiction), and edges are
/// invalidated or redirected when what they connect changes.
///
/// The hooks are called by whoever creates the record (a host, or a service
/// composed with this one); each is idempotent, so calling a hook twice for the
/// same record leaves one edge.
library;

import '../graph/fact_edge.dart';
import '../domain/entities/artifact.dart';
import '../domain/entities/classification.dart';
import '../domain/entities/evaluation_run.dart';
import '../domain/entities/fact.dart';
import '../domain/entities/relation.dart';
import '../domain/entities/summary_node.dart';
import '../domain/entities/view.dart';
import '../ports/edge_storage_port.dart';
import 'id_generator.dart';
import 'summary_refresh_service.dart';

/// How sure an edge is. The numbers are what `FactEdge.confidence` holds.
abstract final class EdgeConfidence {
  static const double high = 0.95;
  static const double medium = 0.7;
  static const double low = 0.4;
  static const double inferred = 0.3;

  /// `high`, `medium`, `low` or `inferred` for a confidence value.
  static String label(double? c) {
    if (c == null) return 'inferred';
    if (c >= 0.9) return 'high';
    if (c >= 0.7) return 'medium';
    if (c >= 0.4) return 'low';
    return 'inferred';
  }
}

/// An edge found at query time, before it is decided.
class PotentialEdge {
  const PotentialEdge({
    required this.type,
    required this.sourceId,
    required this.targetId,
    required this.confidence,
    this.reason = UnresolvedReason.lowConfidence,
    this.detail,
    this.metadata = const {},
  });

  final EdgeType type;
  final String sourceId, targetId;
  final double confidence;

  /// Why it is held back when its confidence is under the threshold.
  final UnresolvedReason reason;
  final String? detail;
  final Map<String, dynamic> metadata;
}

/// What [EdgeTriggerService.considerEdge] did.
class EdgeDecision {
  const EdgeDecision({this.edge, this.unresolved});

  /// Created (or already existing).
  final FactEdge? edge;

  /// Queued for later.
  final UnresolvedEdge? unresolved;
}

/// What an edge end is, for the type constraints (GE rules).
enum EdgeNodeKind {
  evidence,
  fragment,
  candidate,
  fact,
  claim,
  entity,
  summary,
  view,
  artifact,
  bundle,
  policy,
  rubric,
  classification,
  evaluationRun,
  skillRun,
  skill,
  pattern,
  profile,
}

/// An edge was refused: its ends are not allowed for its type (`GE-n`) or it
/// would close a cycle (`CY-n`).
class EdgeConstraintError extends StateError {
  EdgeConstraintError(this.rule, String message) : super(message);
  final String rule;
}

class _EdgeRule {
  const _EdgeRule(this.rule, this.from, this.to);
  final String rule;
  final Set<EdgeNodeKind> from, to;
}

/// The allowed ends of each edge type. Follows the integrity schema's GE table
/// with the ends the creation rules themselves produce: `supports` may end at a
/// fact (evidence supports the fact built on it), `derivedFrom` may end at a
/// view, fact, summary or pattern, and `dependsOn` may start at any record built
/// under a policy, rubric or skill version.
const Map<EdgeType, _EdgeRule> _edgeRules = {
  EdgeType.supports: _EdgeRule(
      'GE-1',
      {EdgeNodeKind.evidence, EdgeNodeKind.fact},
      {EdgeNodeKind.claim, EdgeNodeKind.fact}),
  EdgeType.extractedFrom:
      _EdgeRule('GE-2', {EdgeNodeKind.fragment}, {EdgeNodeKind.evidence}),
  EdgeType.derivedFrom: _EdgeRule('GE-3', {
    EdgeNodeKind.summary,
    EdgeNodeKind.view,
    EdgeNodeKind.artifact,
    EdgeNodeKind.bundle,
    EdgeNodeKind.skill,
    EdgeNodeKind.profile,
  }, {
    EdgeNodeKind.fact,
    EdgeNodeKind.view,
    EdgeNodeKind.summary,
    EdgeNodeKind.pattern,
  }),
  EdgeType.dependsOn: _EdgeRule('GE-4', {
    EdgeNodeKind.evaluationRun,
    EdgeNodeKind.view,
    EdgeNodeKind.artifact,
    EdgeNodeKind.classification,
    EdgeNodeKind.skillRun,
  }, {
    EdgeNodeKind.policy,
    EdgeNodeKind.rubric,
    EdgeNodeKind.skill
  }),
  EdgeType.supersedes: _EdgeRule(
      'GE-5',
      {EdgeNodeKind.fact, EdgeNodeKind.summary},
      {EdgeNodeKind.fact, EdgeNodeKind.summary}),
  EdgeType.contradicts: _EdgeRule(
      'GE-6',
      {EdgeNodeKind.claim, EdgeNodeKind.fact},
      {EdgeNodeKind.claim, EdgeNodeKind.fact}),
  EdgeType.relatesTo:
      _EdgeRule('GE-7', {EdgeNodeKind.entity}, {EdgeNodeKind.entity}),
  EdgeType.partOf:
      _EdgeRule('GE-8', {EdgeNodeKind.entity}, {EdgeNodeKind.entity}),
  EdgeType.ownedBy:
      _EdgeRule('GE-9', {EdgeNodeKind.entity}, {EdgeNodeKind.entity}),
  EdgeType.appliedTo: _EdgeRule('GE-10', {
    EdgeNodeKind.skill,
    EdgeNodeKind.profile
  }, {
    EdgeNodeKind.skill,
    EdgeNodeKind.candidate,
    EdgeNodeKind.fact,
    EdgeNodeKind.entity,
  }),
  EdgeType.producedBy: _EdgeRule(
      'GE-11',
      {EdgeNodeKind.artifact, EdgeNodeKind.view},
      {EdgeNodeKind.skillRun, EdgeNodeKind.evaluationRun}),
  EdgeType.observedFrom:
      _EdgeRule('GE-12', {EdgeNodeKind.pattern}, {EdgeNodeKind.claim}),
  EdgeType.promotedTo: _EdgeRule('GE-13', {EdgeNodeKind.pattern},
      {EdgeNodeKind.skill, EdgeNodeKind.profile}),
};

/// Edge types that may not form a cycle, with the rule (CY-1 .. CY-4).
const Map<EdgeType, String> _acyclic = {
  EdgeType.supersedes: 'CY-1',
  EdgeType.derivedFrom: 'CY-2',
  EdgeType.dependsOn: 'CY-3',
  EdgeType.partOf: 'CY-4',
};

class EdgeTriggerService {
  EdgeTriggerService({
    required EdgeStoragePort edges,
    SummaryRefreshService? summaryRefresh,
    this.createThreshold = 0.7,
    this.coOccurrenceWeight = 0.3,
    this.coOccurrenceStep = 0.1,
    DateTime Function()? clock,
  })  : _edges = edges,
        _refresh = summaryRefresh,
        _clock = clock ?? DateTime.now;

  final EdgeStoragePort _edges;
  final SummaryRefreshService? _refresh;
  final DateTime Function() _clock;

  /// Confidence at which a query-time edge is created rather than queued.
  final double createThreshold;

  /// First weight of a co-occurrence edge, and what each further co-occurrence
  /// adds.
  final double coOccurrenceWeight, coOccurrenceStep;

  // ---- the primitive ------------------------------------------------------------------

  Future<FactEdge?> _find(EdgeType type, String from, String to) async {
    final found = await _edges
        .queryEdges(EdgeQuery(type: type, sourceId: from, targetId: to));
    return found.isEmpty ? null : found.first;
  }

  /// Create the edge unless one of that type already joins the two nodes
  /// (which is returned unchanged).
  Future<FactEdge> link(
    EdgeType type,
    String from,
    String to, {
    required String workspaceId,
    double? weight,
    double confidence = EdgeConfidence.high,
    Map<String, dynamic> metadata = const {},
    EdgeNodeKind? fromKind,
    EdgeNodeKind? toKind,
    bool bidirectional = false,
  }) async {
    final existing = await _find(type, from, to) ??
        (bidirectional ? await _find(type, to, from) : null);
    if (existing != null) return existing;
    final rule = _edgeRules[type];
    if (rule != null && fromKind != null && !rule.from.contains(fromKind)) {
      throw EdgeConstraintError(
          rule.rule, '${type.name} cannot start at a ${fromKind.name}');
    }
    if (rule != null && toKind != null && !rule.to.contains(toKind)) {
      throw EdgeConstraintError(
          rule.rule, '${type.name} cannot end at a ${toKind.name}');
    }
    final cycleRule = _acyclic[type];
    if (cycleRule != null && await wouldCreateCycle(type, from, to)) {
      throw EdgeConstraintError(
          cycleRule, '${type.name} from $from to $to would close a cycle');
    }
    final edge = FactEdge(
      id: generateId('edge'),
      type: type,
      sourceId: from,
      targetId: to,
      bidirectional: bidirectional,
      weight: weight,
      confidence: confidence,
      metadata: {...metadata, 'createdAt': _clock().toUtc().toIso8601String()},
    );
    await _edges.saveEdge(edge, workspaceId: workspaceId);
    return edge;
  }

  /// Whether an edge of [type] from [from] to [to] would close a cycle: the
  /// walk from [to] along edges of that type reaches [from]. An edge from a node
  /// to itself is a cycle.
  Future<bool> wouldCreateCycle(EdgeType type, String from, String to) async {
    if (from == to) return true;
    final seen = <String>{};
    final queue = [to];
    while (queue.isNotEmpty) {
      final current = queue.removeLast();
      if (current == from) return true;
      if (!seen.add(current)) continue;
      for (final e in await _edges
          .queryEdges(EdgeQuery(type: type, sourceId: current))) {
        queue.add(e.targetId);
      }
    }
    return false;
  }

  Future<FactEdge> _touch(FactEdge e,
      {double? weight, double? confidence}) async {
    final updated = e.copyWith(
      weight: weight,
      confidence: confidence,
      metadata: {
        ...e.metadata,
        'updatedAt': _clock().toUtc().toIso8601String()
      },
    );
    await _edges.saveEdge(updated);
    return updated;
  }

  // ---- ingest-time hooks --------------------------------------------------------------

  /// Fragments were extracted from evidence: each fragment is `extractedFrom`
  /// its evidence.
  Future<List<FactEdge>> onFragmentsExtracted(
    String workspaceId,
    String evidenceId,
    Iterable<String> fragmentIds,
  ) async =>
      [
        for (final f in fragmentIds)
          await link(EdgeType.extractedFrom, f, evidenceId,
              workspaceId: workspaceId,
              fromKind: EdgeNodeKind.fragment,
              toKind: EdgeNodeKind.evidence),
      ];

  /// A fact was created: its evidence `supports` it, and entities that occur
  /// together in it are `relatesTo` each other. A pair seen again gains weight
  /// (+0.1 up to 1.0) instead of a second edge.
  Future<List<FactEdge>> onFactCreated(Fact fact) async {
    final out = <FactEdge>[];
    for (final e in fact.evidenceRefs) {
      out.add(await link(EdgeType.supports, e, fact.factId,
          workspaceId: fact.workspaceId,
          fromKind: EdgeNodeKind.evidence,
          toKind: EdgeNodeKind.fact));
    }
    final refs = fact.entityRefs.toSet().toList()..sort();
    for (var i = 0; i < refs.length; i++) {
      for (var j = i + 1; j < refs.length; j++) {
        final forward = await _find(EdgeType.relatesTo, refs[i], refs[j]);
        final backward = await _find(EdgeType.relatesTo, refs[j], refs[i]);
        final existing = forward ?? backward;
        if (existing == null) {
          out.add(await link(EdgeType.relatesTo, refs[i], refs[j],
              workspaceId: fact.workspaceId,
              weight: coOccurrenceWeight,
              confidence: EdgeConfidence.inferred,
              fromKind: EdgeNodeKind.entity,
              toKind: EdgeNodeKind.entity,
              metadata: {'source': 'co-occurrence'}));
        } else if (existing.metadata['source'] == 'co-occurrence') {
          out.add(await _touch(existing,
              weight:
                  ((existing.weight ?? 0) + coOccurrenceStep).clamp(0.0, 1.0)));
        }
      }
    }
    return out;
  }

  /// A fact corrects another: the new one `supersedes` the original.
  Future<FactEdge> onFactCorrected(Fact corrected, String originalFactId) =>
      link(EdgeType.supersedes, corrected.factId, originalFactId,
          workspaceId: corrected.workspaceId,
          fromKind: EdgeNodeKind.fact,
          toKind: EdgeNodeKind.fact);

  /// A summary was created: it is `derivedFrom` every fact it covers, and
  /// `supersedes` the summary it replaces.
  Future<List<FactEdge>> onSummaryCreated(SummaryNode s) async => [
        for (final f in s.coversFactIds)
          await link(EdgeType.derivedFrom, s.summaryId, f,
              workspaceId: s.workspaceId,
              fromKind: EdgeNodeKind.summary,
              toKind: EdgeNodeKind.fact),
        if (s.supersedes != null)
          await link(EdgeType.supersedes, s.summaryId, s.supersedes!,
              workspaceId: s.workspaceId,
              fromKind: EdgeNodeKind.summary,
              toKind: EdgeNodeKind.summary),
      ];

  /// A view was computed: `derivedFrom` its sources, `dependsOn` its policy.
  Future<List<FactEdge>> onViewCreated(View v) async => [
        for (final s in v.sourceRefs)
          await link(EdgeType.derivedFrom, v.viewId, s,
              workspaceId: v.workspaceId),
        if (v.policyVersion != null)
          await link(EdgeType.dependsOn, v.viewId, 'policy:${v.policyVersion}',
              workspaceId: v.workspaceId),
      ];

  /// A context bundle was built from facts.
  Future<List<FactEdge>> onContextBundleBuilt(
    String workspaceId,
    String bundleId,
    Iterable<String> factIds,
  ) async =>
      [
        for (final f in factIds)
          await link(EdgeType.derivedFrom, bundleId, f,
              workspaceId: workspaceId),
      ];

  /// A report was materialized: `derivedFrom` its input views, `dependsOn` its
  /// policy version.
  Future<List<FactEdge>> onArtifactCreated(Artifact a) async => [
        for (final v in a.context.inputViewIds)
          await link(EdgeType.derivedFrom, a.artifactId, v,
              workspaceId: a.workspaceId ?? ''),
        if (a.context.policyVersion.isNotEmpty)
          await link(EdgeType.dependsOn, a.artifactId,
              'policy:${a.context.policyVersion}',
              workspaceId: a.workspaceId ?? ''),
      ];

  /// A classification was proposed: it `dependsOn` its policy version.
  Future<FactEdge> onClassificationProposed(
          String workspaceId, Classification c) =>
      link(EdgeType.dependsOn, c.classificationId, 'policy:${c.policyVersion}',
          workspaceId: workspaceId);

  /// An evaluation ran: it `dependsOn` its rubric and policy version.
  Future<List<FactEdge>> onEvaluationRun(EvaluationRun r) async => [
        await link(EdgeType.dependsOn, r.evaluationId, r.rubricId,
            workspaceId: r.workspaceId),
        await link(
            EdgeType.dependsOn, r.evaluationId, 'policy:${r.policyVersion}',
            workspaceId: r.workspaceId),
      ];

  /// A skill run completed: it `dependsOn` the skill version it ran.
  Future<FactEdge> onSkillRunCompleted(
          String workspaceId, String runId, String skillId, String version) =>
      link(EdgeType.dependsOn, runId, '$skillId@$version',
          workspaceId: workspaceId);

  /// A claim was validated: the facts that back it `support` it.
  Future<List<FactEdge>> onClaimValidated(
    String workspaceId,
    String claimId,
    Iterable<String> supportingFactIds,
  ) async =>
      [
        for (final f in supportingFactIds)
          await link(EdgeType.supports, f, claimId,
              workspaceId: workspaceId,
              fromKind: EdgeNodeKind.fact,
              toKind: EdgeNodeKind.claim),
      ];

  /// A relation was confirmed between entities.
  Future<FactEdge> onRelationConfirmed(String workspaceId, Relation r) async {
    final existing =
        await _find(EdgeType.relatesTo, r.fromEntityId, r.toEntityId);
    if (existing != null) {
      return _touch(existing,
          confidence: EdgeConfidence.high,
          weight: ((existing.weight ?? 0) < 0.8) ? 0.8 : existing.weight);
    }
    return link(EdgeType.relatesTo, r.fromEntityId, r.toEntityId,
        workspaceId: workspaceId,
        weight: 0.8,
        metadata: {'relationType': r.relationType});
  }

  // ---- contradiction and weights ------------------------------------------------------

  /// `from` contradicts `to` (a claim against a fact or claim). A `relatesTo`
  /// edge between the two loses 0.3 weight.
  Future<FactEdge> onContradiction(
      String workspaceId, String fromId, String toId) async {
    final edge = await link(EdgeType.contradicts, fromId, toId,
        workspaceId: workspaceId, bidirectional: true);
    for (final rel in [
      await _find(EdgeType.relatesTo, fromId, toId),
      await _find(EdgeType.relatesTo, toId, fromId),
    ]) {
      if (rel != null) {
        await _touch(rel, weight: ((rel.weight ?? 0) - 0.3).clamp(0.0, 1.0));
      }
    }
    return edge;
  }

  /// A person confirms an edge: confidence high, weight at least 0.8.
  Future<FactEdge> confirmEdge(String edgeId) async {
    final e = await _edges.getEdge(edgeId);
    if (e == null) throw ArgumentError('Edge not found: $edgeId');
    final w = e.weight ?? 0;
    return _touch(e,
        confidence: EdgeConfidence.high, weight: w < 0.8 ? 0.8 : w);
  }

  // ---- invalidation -------------------------------------------------------------------

  /// A fact was archived: every edge from or to it is marked stale (kept for
  /// history), and the summaries that cover it are queued for refresh when a
  /// refresh service was given. Returns the summaries marked stale.
  Future<List<String>> onFactArchived(Fact fact) async {
    for (final e in await _edges.edgesOf(fact.factId)) {
      await _edges
          .saveEdge(e.copyWith(metadata: {...e.metadata, 'stale': true}));
    }
    return await _refresh?.onSourceChanged(fact.workspaceId, [fact.factId],
            event: 'fact.archived') ??
        const [];
  }

  /// A claim was rejected: the `supports` edges into it are deleted.
  Future<int> onClaimRejected(String claimId) async {
    final edges = await _edges
        .queryEdges(EdgeQuery(type: EdgeType.supports, targetId: claimId));
    for (final e in edges) {
      await _edges.deleteEdge(e.id);
    }
    return edges.length;
  }

  /// A contradiction between two nodes was resolved: the `contradicts` edges
  /// between them, either way, are deleted.
  Future<int> onContradictionResolved(String a, String b) async {
    var n = 0;
    for (final (from, to) in [(a, b), (b, a)]) {
      for (final e in await _edges.queryEdges(EdgeQuery(
          type: EdgeType.contradicts, sourceId: from, targetId: to))) {
        await _edges.deleteEdge(e.id);
        n++;
      }
    }
    return n;
  }

  /// A summary was superseded: the edges of the old one are kept for audit and
  /// say what replaced them (`supersededBy`).
  Future<void> onSummarySuperseded(String oldId, String newId) async {
    for (final e in await _edges.edgesOf(oldId)) {
      if (e.sourceId == oldId && e.type == EdgeType.derivedFrom) {
        await _edges.saveEdge(
            e.copyWith(metadata: {...e.metadata, 'supersededBy': newId}));
      }
    }
  }

  /// Entities were merged: edges of [sourceId] are redirected to [targetId].
  /// An edge that would join the target to itself is deleted, and one that
  /// duplicates an existing edge is dropped (keeping the stronger weight).
  /// Returns the number of edges redirected.
  Future<int> onEntityMerged(String sourceId, String targetId) async {
    var n = 0;
    for (final e in await _edges.edgesOf(sourceId)) {
      final from = e.sourceId == sourceId ? targetId : e.sourceId;
      final to = e.targetId == sourceId ? targetId : e.targetId;
      if (from == to) {
        await _edges.deleteEdge(e.id);
        continue;
      }
      final twin = await _find(e.type, from, to);
      if (twin != null && twin.id != e.id) {
        final w =
            [twin.weight ?? 0, e.weight ?? 0].reduce((a, b) => a > b ? a : b);
        await _edges.saveEdge(twin.copyWith(weight: w));
        await _edges.deleteEdge(e.id);
        continue;
      }
      await _edges.saveEdge(FactEdge(
        id: e.id,
        type: e.type,
        sourceId: from,
        targetId: to,
        label: e.label,
        weight: e.weight,
        confidence: e.confidence,
        bidirectional: e.bidirectional,
        properties: e.properties,
        metadata: {...e.metadata, 'redirectedFrom': sourceId},
      ));
      n++;
    }
    return n;
  }

  // ---- query time ---------------------------------------------------------------------

  /// Decide a potential edge: created when its confidence reaches
  /// [createThreshold], otherwise queued as unresolved with its reason.
  Future<EdgeDecision> considerEdge(String workspaceId, PotentialEdge p) async {
    if (p.confidence >= createThreshold) {
      return EdgeDecision(
          edge: await link(p.type, p.sourceId, p.targetId,
              workspaceId: workspaceId,
              confidence: p.confidence,
              metadata: {...p.metadata, 'source': 'query-time'}));
    }
    final queued = UnresolvedEdge(
      id: generateId('unres'),
      workspaceId: workspaceId,
      type: p.type,
      sourceId: p.sourceId,
      targetId: p.targetId,
      confidence: p.confidence,
      reason: p.reason,
      createdAt: _clock(),
      detail: p.detail,
      metadata: p.metadata,
    );
    await _edges.saveUnresolved(queued);
    return EdgeDecision(unresolved: queued);
  }

  Future<List<UnresolvedEdge>> unresolved(String workspaceId,
          {UnresolvedReason? reason}) =>
      _edges.queryUnresolved(workspaceId, reason: reason);

  /// More evidence for a queued edge: its confidence becomes [confidence]; when
  /// that reaches the threshold the edge is created and leaves the queue.
  /// Returns the edge, or null if it is still waiting.
  Future<FactEdge?> reconsider(String unresolvedId, double confidence) async {
    final u = await _edges.getUnresolved(unresolvedId);
    if (u == null)
      throw ArgumentError('Unresolved edge not found: $unresolvedId');
    if (confidence < createThreshold) {
      await _edges.saveUnresolved(u.copyWith(confidence: confidence));
      return null;
    }
    final edge = await link(u.type, u.sourceId, u.targetId,
        workspaceId: u.workspaceId,
        confidence: confidence,
        metadata: {...u.metadata, 'source': 'resolved'});
    await _edges.deleteUnresolved(unresolvedId);
    return edge;
  }

  /// A person decides a queued edge: [accept] creates it with high confidence,
  /// otherwise it is dropped. Either way it leaves the queue.
  Future<FactEdge?> decide(String unresolvedId, {required bool accept}) async {
    final u = await _edges.getUnresolved(unresolvedId);
    if (u == null)
      throw ArgumentError('Unresolved edge not found: $unresolvedId');
    await _edges.deleteUnresolved(unresolvedId);
    if (!accept) return null;
    return link(u.type, u.sourceId, u.targetId,
        workspaceId: u.workspaceId,
        confidence: EdgeConfidence.high,
        metadata: {...u.metadata, 'source': 'user'});
  }

  /// The nodes within [hops] edges of [seeds], following edges in either
  /// direction (optionally only of [types], skipping stale ones), with the edges
  /// walked.
  Future<({Set<String> nodes, List<FactEdge> edges})> expand(
    Iterable<String> seeds, {
    int hops = 2,
    Set<EdgeType>? types,
    bool includeStale = false,
  }) async {
    final nodes = seeds.toSet();
    var frontier = {...nodes};
    final walked = <String, FactEdge>{};
    for (var h = 0; h < hops && frontier.isNotEmpty; h++) {
      final next = <String>{};
      for (final n in frontier) {
        for (final e in await _edges.edgesOf(n)) {
          if (types != null && !types.contains(e.type)) continue;
          if (!includeStale && e.metadata['stale'] == true) continue;
          walked[e.id] = e;
          final other = e.sourceId == n ? e.targetId : e.sourceId;
          if (nodes.add(other)) next.add(other);
        }
      }
      frontier = next;
    }
    return (nodes: nodes, edges: walked.values.toList());
  }
}
