/// In-Memory Storage Adapter - Implements all storage ports for testing/development.
///
/// Provides in-memory implementations of all storage ports defined in
/// storage_port.dart for rapid prototyping and testing.
library;

import 'dart:convert' show jsonEncode;

import '../exceptions/immutability_violation_error.dart';
import '../ports/edge_storage_port.dart';
import '../ports/profile_storage_port.dart';
import '../ports/evidence_audit_port.dart';
import '../ports/response_validation_port.dart';
import '../ports/llm_reduction_ports.dart';
import '../domain/entities/evidence.dart';
import '../domain/entities/fragment.dart';
import '../domain/entities/candidate.dart';
import '../domain/entities/entity.dart';
import '../domain/entities/fact.dart';
import '../domain/entities/view.dart';
import '../domain/entities/context_bundle.dart';
import '../domain/entities/summary_node.dart';
import '../domain/entities/claim.dart';
import '../domain/entities/pattern.dart';
import '../domain/entities/skill.dart';
import '../domain/entities/rubric.dart';
import '../domain/entities/evaluation_run.dart';
import '../domain/entities/relation.dart';
import '../domain/entities/fact_cluster.dart';
import '../domain/entities/classification.dart';
import '../domain/entities/fact_policy.dart';
import '../domain/entities/automation.dart';
import '../domain/entities/run.dart';
import '../domain/entities/artifact.dart';
import '../domain/entities/extraction_rule.dart';
import '../domain/entities/extraction_validator.dart';
import '../domain/entities/classifier_memory.dart';
import '../ports/storage_port.dart';
import '../services/text_terms.dart';
import '../ports/skill_run_port.dart';
import 'fact_graph_storages.dart';

// =============================================================================
// InMemoryEvidenceStorage (L0)
// =============================================================================

/// In-memory implementation of EvidenceStoragePort.
class InMemoryEvidenceStorage implements EvidenceStoragePort, FragmentLookup {
  final Map<String, Evidence> _evidence = {};
  final Map<String, List<Fragment>> _fragments = {};

  /// Fragment id -> the evidence that holds it, so a fragment is found by id
  /// without reading the evidence of the workspace.
  final Map<String, String> _fragmentEvidence = {};

  /// Saving an existing Evidence may change its status, fragment list and
  /// metadata; its original (`content`, `contentHash`, `createdAt`, source
  /// `uri` and `capturedAt`) never changes after creation (FR-EVID-005 tier 1).
  /// A correction is new Evidence.
  @override
  Future<void> saveEvidence(Evidence evidence) async {
    final existing = _evidence[evidence.evidenceId];
    if (existing != null) {
      final violated = evidenceViolations(existing, evidence);
      if (violated.isNotEmpty) {
        throw ImmutabilityViolationError(evidence.evidenceId, violated);
      }
    }
    _evidence[evidence.evidenceId] = evidence;
  }

  @override
  Future<Evidence?> getEvidence(String evidenceId) async {
    return _evidence[evidenceId];
  }

  @override
  Future<List<Evidence>> queryEvidence(EvidenceQuery query) async {
    var results = _evidence.values.toList();

    if (query.workspaceId != null) {
      results =
          results.where((e) => e.workspaceId == query.workspaceId).toList();
    }

    if (query.sourceType != null) {
      results = results.where((e) => e.sourceType == query.sourceType).toList();
    }

    if (query.status != null) {
      results = results.where((e) => e.status == query.status).toList();
    }

    if (query.fromDate != null) {
      results =
          results.where((e) => e.ingestedAt.isAfter(query.fromDate!)).toList();
    }

    if (query.toDate != null) {
      results =
          results.where((e) => e.ingestedAt.isBefore(query.toDate!)).toList();
    }

    if (query.offset != null) {
      results = results.skip(query.offset!).toList();
    }

    if (query.limit != null) {
      results = results.take(query.limit!).toList();
    }

    return results;
  }

  @override
  Future<void> deleteEvidence(String evidenceId) async {
    _evidence.remove(evidenceId);
    final gone = _fragments.remove(evidenceId);
    for (final f in gone ?? const <Fragment>[]) {
      _fragmentEvidence.remove(f.fragmentId);
    }
  }

  @override
  Future<void> saveFragments(List<Fragment> fragments) async {
    // A fragment is stored once per id: saving it again replaces it (its status
    // changes as it is confirmed, rejected or incorporated).
    for (final fragment in fragments) {
      final previous = _fragmentEvidence[fragment.fragmentId];
      if (previous != null && previous != fragment.evidenceId) {
        _fragments[previous]
            ?.removeWhere((f) => f.fragmentId == fragment.fragmentId);
      }
      final stored = _fragments.putIfAbsent(fragment.evidenceId, () => []);
      final at = stored.indexWhere((f) => f.fragmentId == fragment.fragmentId);
      if (at >= 0) {
        stored[at] = fragment;
      } else {
        stored.add(fragment);
      }
      _fragmentEvidence[fragment.fragmentId] = fragment.evidenceId;
    }
  }

  @override
  Future<List<Fragment>> getFragments(String evidenceId) async {
    return _fragments[evidenceId] ?? [];
  }

  @override
  Future<Fragment?> getFragment(String fragmentId) async {
    final evidenceId = _fragmentEvidence[fragmentId];
    if (evidenceId == null) return null;
    return _fragments[evidenceId]
        ?.where((f) => f.fragmentId == fragmentId)
        .firstOrNull;
  }

  void clear() {
    _evidence.clear();
    _fragments.clear();
    _fragmentEvidence.clear();
  }

  int get evidenceCount => _evidence.length;
}

// =============================================================================
// InMemoryCandidateStorage (L1)
// =============================================================================

/// In-memory implementation of CandidateStoragePort.
class InMemoryCandidateStorage implements CandidateStoragePort {
  final Map<String, Candidate> _candidates = {};

  /// (workspace, status) -> candidate ids, so the open candidates of a
  /// workspace are found without reading the decided ones.
  final Map<String, Set<String>> _statusIndex = {};

  // The separator cannot occur in an id, so two keys never collide.
  String _key(String workspaceId, CandidateStatus status) =>
      '$workspaceId\u0000${status.name}';

  void _put(Candidate candidate) {
    final previous = _candidates[candidate.candidateId];
    if (previous != null &&
        (previous.status != candidate.status ||
            previous.workspaceId != candidate.workspaceId)) {
      _statusIndex[_key(previous.workspaceId, previous.status)]
          ?.remove(candidate.candidateId);
    }
    _candidates[candidate.candidateId] = candidate;
    _statusIndex
        .putIfAbsent(_key(candidate.workspaceId, candidate.status), () => {})
        .add(candidate.candidateId);
  }

  @override
  Future<void> saveCandidate(Candidate candidate) async => _put(candidate);

  @override
  Future<Candidate?> getCandidate(String candidateId) async {
    return _candidates[candidateId];
  }

  @override
  Future<List<Candidate>> queryCandidates(CandidateQuery query) async {
    final workspace = query.workspaceId;
    final wanted = <CandidateStatus>{
      if (query.status != null) query.status!,
    };
    final statuses = query.statuses;
    // The (workspace, status) index answers a query that names both.
    final Iterable<Candidate> source;
    if (workspace != null && (statuses != null || query.status != null)) {
      final allowed = statuses == null
          ? wanted
          : (wanted.isEmpty ? statuses : wanted.intersection(statuses));
      final ids = <String>{
        for (final st in allowed) ...?_statusIndex[_key(workspace, st)],
      };
      source = [
        for (final id in ids)
          if (_candidates[id] case final c?) c,
      ];
    } else {
      source = _candidates.values;
    }
    var results = source.where((c) {
      if (workspace != null && c.workspaceId != workspace) return false;
      if (query.candidateType != null && c.objectType != query.candidateType) {
        return false;
      }
      if (query.status != null && c.status != query.status) return false;
      if (statuses != null && !statuses.contains(c.status)) return false;
      if (query.minConfidence != null && c.confidence < query.minConfidence!) {
        return false;
      }
      if (query.needsReview == true &&
          !(c.status == CandidateStatus.open &&
              c.unresolvedIssues.isNotEmpty)) {
        return false;
      }
      return true;
    });
    if (query.offset != null) results = results.skip(query.offset!);
    if (query.limit != null) results = results.take(query.limit!);
    return results.toList();
  }

  @override
  Future<void> updateCandidateStatus(
      String candidateId, CandidateStatus status) async {
    final candidate = _candidates[candidateId];
    if (candidate != null) _put(candidate.copyWith(status: status));
  }

  @override
  Future<void> deleteCandidate(String candidateId) async {
    final removed = _candidates.remove(candidateId);
    if (removed != null) {
      _statusIndex[_key(removed.workspaceId, removed.status)]
          ?.remove(candidateId);
    }
  }

  void clear() {
    _candidates.clear();
    _statusIndex.clear();
  }

  int get candidateCount => _candidates.length;
}

// =============================================================================
// InMemoryEntityStorage (L1)
// =============================================================================

/// In-memory implementation of EntityStoragePort.
class InMemoryEntityStorage
    implements EntityStoragePort, EntityNameIndex, EntityMentionIndex {
  final Map<String, Entity> _entities = {};

  /// Normalised canonical name or alias -> entity ids.
  final Map<String, Set<String>> _nameIndex = {};

  /// Length of an indexed name -> how many indexed names have it, so a text is
  /// searched only for the lengths that exist.
  final Map<int, int> _nameLengths = {};

  /// Relation storage read by [getRelated]; without it no entity has
  /// neighbours.
  final RelationStoragePort? _relations;

  InMemoryEntityStorage({RelationStoragePort? relations})
      : _relations = relations;

  Iterable<String> _namesOf(Entity entity) sync* {
    yield normalizeEntityName(entity.canonicalName);
    for (final alias in entity.aliases) {
      yield normalizeEntityName(alias);
    }
  }

  void _unindex(Entity entity) {
    for (final name in _namesOf(entity)) {
      final ids = _nameIndex[name];
      if (ids == null) continue;
      ids.remove(entity.entityId);
      if (ids.isEmpty) {
        _nameIndex.remove(name);
        final left = (_nameLengths[name.length] ?? 1) - 1;
        if (left <= 0) {
          _nameLengths.remove(name.length);
        } else {
          _nameLengths[name.length] = left;
        }
      }
    }
  }

  @override
  Future<void> saveEntity(Entity entity) async {
    final previous = _entities[entity.entityId];
    if (previous != null) _unindex(previous);
    _entities[entity.entityId] = entity;
    for (final name in _namesOf(entity)) {
      if (name.isEmpty) continue;
      final ids = _nameIndex[name];
      if (ids == null) {
        _nameIndex[name] = {entity.entityId};
        _nameLengths[name.length] = (_nameLengths[name.length] ?? 0) + 1;
      } else {
        ids.add(entity.entityId);
      }
    }
  }

  bool _nameContains(Entity entity, String lowerPattern) =>
      entity.canonicalName.toLowerCase().contains(lowerPattern) ||
      entity.aliases.any((a) => a.toLowerCase().contains(lowerPattern));

  @override
  Future<Entity?> getEntity(String entityId) async {
    return _entities[entityId];
  }

  @override
  Future<List<Entity>> queryEntities(EntityQuery query) async {
    var results = _entities.values.toList();

    if (query.workspaceId != null) {
      results =
          results.where((e) => e.workspaceId == query.workspaceId).toList();
    }

    if (query.entityType != null) {
      results = results.where((e) => e.type == query.entityType).toList();
    }

    if (query.status != null) {
      results = results.where((e) => e.status == query.status).toList();
    }

    if (query.namePattern != null) {
      final pattern = query.namePattern!.toLowerCase();
      results = results.where((e) => _nameContains(e, pattern)).toList();
    }

    if (query.minConfidence != null) {
      results =
          results.where((e) => e.confidence >= query.minConfidence!).toList();
    }

    if (query.offset != null) {
      results = results.skip(query.offset!).toList();
    }

    if (query.limit != null) {
      results = results.take(query.limit!).toList();
    }

    return results;
  }

  @override
  Future<List<Entity>> findByName(String query) async {
    final lowerQuery = query.toLowerCase();
    return _entities.values.where((e) => _nameContains(e, lowerQuery)).toList();
  }

  @override
  Future<List<Entity>> findByExactName(
    String name, {
    String? workspaceId,
    String? type,
  }) async {
    final ids = _nameIndex[normalizeEntityName(name)];
    if (ids == null) return const [];
    return [
      for (final id in ids)
        if (_entities[id] case final e?)
          if ((workspaceId == null || e.workspaceId == workspaceId) &&
              (type == null || e.type == type))
            e,
    ];
  }

  @override
  Future<List<Entity>> findMentionedIn(String text,
      {String? workspaceId}) async {
    final q = normalizeEntityName(text);
    final found = <String, Entity>{};
    for (final length in _nameLengths.keys) {
      for (var i = 0; i + length <= q.length; i++) {
        final ids = _nameIndex[q.substring(i, i + length)];
        if (ids == null) continue;
        // A hit inside a longer word is not a mention (`lee` in `fleet`).
        if (!mentionBoundaryHolds(q, i, i + length)) continue;
        for (final id in ids) {
          final e = _entities[id];
          if (e != null &&
              (workspaceId == null || e.workspaceId == workspaceId) &&
              e.status != EntityStatus.merged &&
              e.status != EntityStatus.deleted) {
            found[id] = e;
          }
        }
      }
    }
    return found.values.toList();
  }

  @override
  Future<List<Entity>> getRelated(String entityId) async {
    final relations = _relations;
    if (relations == null) return const [];
    final neighbours = <String>{};
    for (final r in await relations.getRelationsForEntity(entityId)) {
      neighbours
          .add(r.fromEntityId == entityId ? r.toEntityId : r.fromEntityId);
    }
    neighbours.remove(entityId);
    return [
      for (final id in neighbours)
        if (_entities[id] case final e?) e,
    ];
  }

  @override
  Future<void> deleteEntity(String entityId) async {
    final removed = _entities.remove(entityId);
    if (removed != null) _unindex(removed);
  }

  void clear() {
    _entities.clear();
    _nameIndex.clear();
    _nameLengths.clear();
  }

  int get entityCount => _entities.length;
}

// =============================================================================
// InMemoryFactStorage (L1)
// =============================================================================

/// In-memory implementation of FactStoragePort.
class InMemoryFactStorage
    implements FactStoragePort, FactTermIndex, FactTermFrequency {
  final Map<String, Fact> _facts = {};
  final Map<String, Set<String>> _entityFactIndex = {};
  final Map<String, Set<String>> _workspaceIndex = {};
  final Map<String, Set<String>> _typeIndex = {};

  /// Evidence id -> ids of the facts that cite it ([Fact.evidenceRefs]).
  final Map<String, Set<String>> _evidenceFactIndex = {};

  /// Term ([TextTerms.of] of [factSearchText]) -> fact ids, kept up to date on
  /// every save and delete.
  final Map<String, Set<String>> _termIndex = {};

  /// The facts of a workspace as (recorded time, id), sorted by recorded time
  /// and, for equal times, by id descending, so reading it backwards gives the
  /// newest first (equal times: smaller id first), for newest-first reads.
  final Map<String, List<(DateTime, String)>> _workspaceLog = {};

  static int _logOrder((DateTime, String) a, (DateTime, String) b) {
    final byTime = a.$1.compareTo(b.$1);
    return byTime != 0 ? byTime : b.$2.compareTo(a.$2);
  }

  /// The position of [entry] in [log] (or where it would go).
  int _logIndex(List<(DateTime, String)> log, (DateTime, String) entry) {
    var lo = 0, hi = log.length;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      if (_logOrder(log[mid], entry) < 0) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    return lo;
  }

  void _logAdd(Fact fact) {
    final log = _workspaceLog.putIfAbsent(fact.workspaceId, () => []);
    final entry = (fact.createdAt, fact.factId);
    log.insert(_logIndex(log, entry), entry);
  }

  void _logRemove(Fact fact) {
    final log = _workspaceLog[fact.workspaceId];
    if (log == null) return;
    final entry = (fact.createdAt, fact.factId);
    final i = _logIndex(log, entry);
    if (i < log.length && _logOrder(log[i], entry) == 0) log.removeAt(i);
  }

  /// Newest first: recorded time descending, equal times by id ascending.
  static int _newestFirstOrder(Fact a, Fact b) {
    final byTime = b.createdAt.compareTo(a.createdAt);
    return byTime != 0 ? byTime : a.factId.compareTo(b.factId);
  }

  /// Fact id -> first-insertion sequence, so indexed results keep the order
  /// of a full scan.
  final Map<String, int> _order = {};
  int _nextOrder = 0;

  /// Ids of facts that carry `supersedes`, for point-in-time queries.
  final Set<String> _supersessions = {};

  Set<String> _termsOf(Fact fact) => TextTerms.of(factSearchText(fact));

  void _unindex(Fact fact) {
    for (final entityId in fact.entityRefs) {
      final ids = _entityFactIndex[entityId];
      ids?.remove(fact.factId);
      if (ids != null && ids.isEmpty) _entityFactIndex.remove(entityId);
    }
    for (final term in _termsOf(fact)) {
      final ids = _termIndex[term];
      ids?.remove(fact.factId);
      if (ids != null && ids.isEmpty) _termIndex.remove(term);
    }
    for (final evidenceId in fact.evidenceRefs) {
      final ids = _evidenceFactIndex[evidenceId];
      ids?.remove(fact.factId);
      if (ids != null && ids.isEmpty) _evidenceFactIndex.remove(evidenceId);
    }
    _workspaceIndex[fact.workspaceId]?.remove(fact.factId);
    _typeIndex[fact.factType]?.remove(fact.factId);
    _supersessions.remove(fact.factId);
    _logRemove(fact);
  }

  @override
  Future<void> saveFact(Fact fact) async {
    final previous = _facts[fact.factId];
    if (previous != null) {
      _unindex(previous);
    } else {
      _order[fact.factId] = _nextOrder++;
    }
    _facts[fact.factId] = fact;
    _logAdd(fact);

    for (final entityId in fact.entityRefs) {
      _entityFactIndex.putIfAbsent(entityId, () => {}).add(fact.factId);
    }
    for (final term in _termsOf(fact)) {
      _termIndex.putIfAbsent(term, () => {}).add(fact.factId);
    }
    for (final evidenceId in fact.evidenceRefs) {
      _evidenceFactIndex.putIfAbsent(evidenceId, () => {}).add(fact.factId);
    }
    _workspaceIndex.putIfAbsent(fact.workspaceId, () => {}).add(fact.factId);
    _typeIndex.putIfAbsent(fact.factType, () => {}).add(fact.factId);
    if (fact.supersedes != null) _supersessions.add(fact.factId);
  }

  /// The facts a query can match, narrowed by the smallest applicable index and
  /// kept in insertion order (newest first with [FactQuery.newestFirst]; the
  /// workspace read then walks the workspace log backwards and stops early).
  Iterable<Fact> _candidates(FactQuery query) {
    final newest = query.newestFirst;
    final sets = <Set<String>>[];
    final entityIds = query.entityIds;
    if (entityIds != null && entityIds.isNotEmpty) {
      sets.add({
        for (final id in entityIds) ...?_entityFactIndex[id],
      });
    }
    final terms = query.anyTerms;
    if (terms != null) {
      sets.add({
        for (final t in terms) ...?_termIndex[t],
      });
    }
    final evidenceIds = query.evidenceIds;
    if (evidenceIds != null && evidenceIds.isNotEmpty) {
      sets.add({
        for (final id in evidenceIds) ...?_evidenceFactIndex[id],
      });
    }
    final workspace = query.workspaceId == null
        ? null
        : (_workspaceIndex[query.workspaceId] ?? const <String>{});
    if (workspace != null) sets.add(workspace);
    if (query.factType != null) {
      sets.add(_typeIndex[query.factType] ?? const <String>{});
    }
    if (sets.isEmpty) {
      if (!newest) return _facts.values;
      return _facts.values.toList()..sort(_newestFirstOrder);
    }
    final smallest = sets.reduce((a, b) => a.length <= b.length ? a : b);
    if (newest && identical(smallest, workspace)) {
      final log = _workspaceLog[query.workspaceId] ?? const [];
      return () sync* {
        for (var i = log.length - 1; i >= 0; i--) {
          if (_facts[log[i].$2] case final f?) yield f;
        }
      }();
    }
    final found = [
      for (final id in smallest)
        if (_facts[id] case final f?) f,
    ];
    if (newest) return found..sort(_newestFirstOrder);
    return found
      ..sort(
          (a, b) => (_order[a.factId] ?? 0).compareTo(_order[b.factId] ?? 0));
  }

  @override
  Future<Fact?> getFact(String factId) async {
    return _facts[factId];
  }

  @override
  Future<List<Fact>> queryFacts(FactQuery query) async {
    final asOf = query.asOf;
    final superseded = asOf == null
        ? const <String>{}
        : {
            for (final id in _supersessions)
              if (_facts[id] case final f?)
                if (!f.createdAt.isAfter(asOf)) f.supersedes!,
          };
    final entityIds = query.entityIds;
    final evidenceIds = query.evidenceIds;
    final terms = query.anyTerms;

    bool matches(Fact f) {
      if (asOf != null) {
        if (f.createdAt.isAfter(asOf)) return false;
        final retractedAt = f.retractedAt;
        if (retractedAt != null && !retractedAt.isAfter(asOf)) return false;
        if (superseded.contains(f.factId)) return false;
      } else if (!query.includeRetracted && f.isRetracted) {
        return false;
      }
      if (query.workspaceId != null && f.workspaceId != query.workspaceId) {
        return false;
      }
      if (query.factType != null && f.factType != query.factType) return false;
      if (query.status != null && f.status != query.status) return false;
      if (query.fromDate != null && !f.occurredAt.isAfter(query.fromDate!)) {
        return false;
      }
      if (query.toDate != null && !f.occurredAt.isBefore(query.toDate!)) {
        return false;
      }
      if (entityIds != null &&
          entityIds.isNotEmpty &&
          !f.entityRefs.any(entityIds.contains)) {
        return false;
      }
      if (evidenceIds != null &&
          evidenceIds.isNotEmpty &&
          !f.evidenceRefs.any(evidenceIds.contains)) {
        return false;
      }
      if (terms != null &&
          !terms.any((t) => _termIndex[t]?.contains(f.factId) ?? false)) {
        return false;
      }
      return true;
    }

    var results = _candidates(query).where(matches);
    if (query.offset != null) results = results.skip(query.offset!);
    if (query.limit != null) results = results.take(query.limit!);
    return results.toList();
  }

  @override
  Future<Map<String, int>?> countSharedTerms(Set<String> terms,
      {String? workspaceId}) async {
    final counts = <String, int>{};
    for (final term in terms) {
      for (final id in _termIndex[term] ?? const <String>{}) {
        if (workspaceId != null && _facts[id]?.workspaceId != workspaceId) {
          continue;
        }
        counts[id] = (counts[id] ?? 0) + 1;
      }
    }
    return counts;
  }

  @override
  Future<({Map<String, int> counts, int total})?> termDocumentCounts(
      Set<String> terms,
      {String? workspaceId}) async {
    bool inScope(String id) =>
        workspaceId == null || _facts[id]?.workspaceId == workspaceId;
    final counts = <String, int>{};
    for (final term in terms) {
      final n = (_termIndex[term] ?? const <String>{}).where(inScope).length;
      if (n > 0) counts[term] = n;
    }
    final total = workspaceId == null
        ? _facts.length
        : _facts.values.where((f) => f.workspaceId == workspaceId).length;
    return (counts: counts, total: total);
  }

  @override
  Future<List<Fact>> getFactsForEntity(String entityId) async {
    final factIds = _entityFactIndex[entityId] ?? {};
    return factIds.map((id) => _facts[id]).whereType<Fact>().toList();
  }

  @override
  Future<void> deleteFact(String factId) async {
    final fact = _facts.remove(factId);
    if (fact != null) {
      _unindex(fact);
      _order.remove(factId);
    }
  }

  void clear() {
    _facts.clear();
    _entityFactIndex.clear();
    _workspaceIndex.clear();
    _typeIndex.clear();
    _termIndex.clear();
    _evidenceFactIndex.clear();
    _workspaceLog.clear();
    _order.clear();
    _supersessions.clear();
  }

  int get factCount => _facts.length;
}

/// Backward compatibility alias.
@Deprecated('Use InMemoryFactStorage instead')
typedef InMemoryEventStorage = InMemoryFactStorage;

// =============================================================================
// InMemoryViewStorage (L1)
// =============================================================================

/// In-memory implementation of ViewStoragePort.
class InMemoryViewStorage implements ViewStoragePort {
  final Map<String, View> _views = {};

  @override
  Future<void> saveView(View view) async {
    _views[view.viewId] = view;
  }

  @override
  Future<View?> getView(String viewId) async {
    return _views[viewId];
  }

  @override
  Future<List<View>> queryViews(ViewQuery query) async {
    var results = _views.values.toList();

    if (query.workspaceId != null) {
      results =
          results.where((v) => v.workspaceId == query.workspaceId).toList();
    }

    if (query.viewType != null) {
      results = results.where((v) => v.viewType == query.viewType).toList();
    }

    if (query.status != null) {
      results = results.where((v) => v.status == query.status).toList();
    }

    if (query.scope != null) {
      results = results.where((v) => v.scope == query.scope).toList();
    }

    if (query.limit != null) {
      results = results.take(query.limit!).toList();
    }

    return results;
  }

  @override
  Future<void> deleteView(String viewId) async {
    _views.remove(viewId);
  }

  void clear() {
    _views.clear();
  }

  int get viewCount => _views.length;
}

// =============================================================================
// InMemoryContextStorage (L2)
// =============================================================================

/// In-memory implementation of ContextStoragePort.
class InMemoryContextStorage implements ContextStoragePort {
  final Map<String, InternalContextBundle> _contextBundles = {};
  final Map<String, SummaryNode> _summaryNodes = {};
  final Map<String, VerifiableClaim> _claims = {};

  /// Verification status -> claim ids, so the claims in conflict are found
  /// without reading the rest.
  final Map<ClaimStatus, Set<String>> _claimStatusIndex = {};

  @override
  Future<void> saveContextBundle(InternalContextBundle bundle) async {
    _contextBundles[bundle.bundleId] = bundle;
  }

  @override
  Future<InternalContextBundle?> getContextBundle(String bundleId) async {
    return _contextBundles[bundleId];
  }

  @override
  Future<List<InternalContextBundle>> queryContextBundles(
      ContextBundleQuery query) async {
    var results = _contextBundles.values.toList();

    if (query.workspaceId != null) {
      results =
          results.where((b) => b.workspaceId == query.workspaceId).toList();
    }

    if (query.fromDate != null) {
      results =
          results.where((b) => b.createdAt.isAfter(query.fromDate!)).toList();
    }

    if (query.toDate != null) {
      results =
          results.where((b) => b.createdAt.isBefore(query.toDate!)).toList();
    }

    if (query.limit != null) {
      results = results.take(query.limit!).toList();
    }

    return results;
  }

  @override
  Future<void> saveSummaryNode(SummaryNode node) async {
    _summaryNodes[node.summaryId] = node;
  }

  @override
  Future<SummaryNode?> getSummaryNode(String nodeId) async {
    return _summaryNodes[nodeId];
  }

  @override
  Future<List<SummaryNode>> querySummaryNodes(SummaryNodeQuery query) async {
    var results = _summaryNodes.values.toList();

    if (query.workspaceId != null) {
      results =
          results.where((s) => s.workspaceId == query.workspaceId).toList();
    }

    if (query.status != null) {
      results = results.where((s) => s.status == query.status).toList();
    }

    if (query.scopeType != null) {
      results =
          results.where((s) => s.scope.scopeType == query.scopeType).toList();
    }

    if (query.limit != null) {
      results = results.take(query.limit!).toList();
    }

    return results;
  }

  @override
  Future<void> saveClaim(VerifiableClaim claim) async {
    final previous = _claims[claim.claimId];
    if (previous != null &&
        previous.verificationStatus != claim.verificationStatus) {
      _claimStatusIndex[previous.verificationStatus]?.remove(claim.claimId);
    }
    _claims[claim.claimId] = claim;
    _claimStatusIndex
        .putIfAbsent(claim.verificationStatus, () => {})
        .add(claim.claimId);
  }

  @override
  Future<VerifiableClaim?> getClaim(String claimId) async {
    return _claims[claimId];
  }

  @override
  Future<List<VerifiableClaim>> queryClaims(ClaimQuery query) async {
    final byStatus = query.verificationStatus;
    var results = byStatus == null
        ? _claims.values.toList()
        : [
            for (final id in _claimStatusIndex[byStatus] ?? const <String>{})
              if (_claims[id] case final c?) c,
          ];

    if (query.workspaceId != null) {
      results =
          results.where((c) => c.workspaceId == query.workspaceId).toList();
    }

    if (query.claimType != null) {
      results = results.where((c) => c.claimType == query.claimType).toList();
    }

    if (query.verificationStatus != null) {
      results = results
          .where((c) => c.verificationStatus == query.verificationStatus)
          .toList();
    }

    if (query.minConfidence != null) {
      results =
          results.where((c) => c.confidence >= query.minConfidence!).toList();
    }

    if (query.responseId != null) {
      results = results.where((c) => c.responseId == query.responseId).toList();
    }

    if (query.limit != null) {
      results = results.take(query.limit!).toList();
    }

    return results;
  }

  @override
  Future<List<VerifiableClaim>> getPendingClaims() async {
    return [
      for (final id
          in _claimStatusIndex[ClaimStatus.pending] ?? const <String>{})
        if (_claims[id] case final c?) c,
    ];
  }

  void clear() {
    _contextBundles.clear();
    _summaryNodes.clear();
    _claims.clear();
    _claimStatusIndex.clear();
  }

  int get contextBundleCount => _contextBundles.length;
  int get summaryNodeCount => _summaryNodes.length;
  int get claimCount => _claims.length;
}

// =============================================================================
// InMemorySkillOpsStorage (L3)
// =============================================================================

/// In-memory implementation of SkillOpsStoragePort.
class InMemorySkillOpsStorage implements SkillOpsStoragePort {
  final Map<String, Pattern> _patterns = {};
  final Map<String, Skill> _skills = {};
  final Map<String, Rubric> _rubrics = {};
  final Map<String, EvaluationRun> _evaluationRuns = {};
  final Map<String, Set<String>> _skillEvaluations = {};

  @override
  Future<void> savePattern(Pattern pattern) async {
    _patterns[pattern.patternId] = pattern;
  }

  @override
  Future<Pattern?> getPattern(String patternId) async {
    return _patterns[patternId];
  }

  @override
  Future<List<Pattern>> queryPatterns(PatternQuery query) async {
    var results = _patterns.values.toList();

    if (query.workspaceId != null) {
      results =
          results.where((p) => p.workspaceId == query.workspaceId).toList();
    }

    if (query.status != null) {
      results = results.where((p) => p.status == query.status).toList();
    }

    if (query.minConfidence != null) {
      results =
          results.where((p) => p.confidence >= query.minConfidence!).toList();
    }

    if (query.limit != null) {
      results = results.take(query.limit!).toList();
    }

    return results;
  }

  @override
  Future<List<Pattern>> getActivePatterns() async {
    return _patterns.values
        .where((p) => p.status == PatternStatus.confirmed)
        .toList();
  }

  @override
  Future<void> saveSkill(Skill skill) async {
    _skills[skill.skillId] = skill;
  }

  @override
  Future<Skill?> getSkill(String skillId) async {
    return _skills[skillId];
  }

  @override
  Future<List<Skill>> querySkills(SkillQuery query) async {
    var results = _skills.values.toList();

    if (query.workspaceId != null) {
      results =
          results.where((s) => s.workspaceId == query.workspaceId).toList();
    }

    if (query.status != null) {
      results = results.where((s) => s.status == query.status).toList();
    }

    if (query.namePattern != null) {
      final pattern = query.namePattern!.toLowerCase();
      results =
          results.where((s) => s.name.toLowerCase().contains(pattern)).toList();
    }

    if (query.limit != null) {
      results = results.take(query.limit!).toList();
    }

    return results;
  }

  @override
  Future<void> saveRubric(Rubric rubric) async {
    _rubrics[rubric.rubricId] = rubric;
  }

  @override
  Future<Rubric?> getRubric(String rubricId) async {
    return _rubrics[rubricId];
  }

  @override
  Future<List<Rubric>> queryRubrics(RubricQuery query) async {
    var results = _rubrics.values.toList();

    if (query.workspaceId != null) {
      results =
          results.where((r) => r.workspaceId == query.workspaceId).toList();
    }

    if (query.status != null) {
      results = results.where((r) => r.status == query.status).toList();
    }

    if (query.limit != null) {
      results = results.take(query.limit!).toList();
    }

    return results;
  }

  @override
  Future<void> saveEvaluationRun(EvaluationRun run) async {
    _evaluationRuns[run.evaluationId] = run;

    // Index by target ID from input for skill-based lookups
    final targetId = run.input.targetId;
    if (targetId != null) {
      _skillEvaluations.putIfAbsent(targetId, () => {}).add(run.evaluationId);
    }
  }

  @override
  Future<EvaluationRun?> getEvaluationRun(String runId) async {
    return _evaluationRuns[runId];
  }

  @override
  Future<List<EvaluationRun>> queryEvaluationRuns(
      EvaluationRunQuery query) async {
    var results = _evaluationRuns.values.toList();

    if (query.workspaceId != null) {
      results =
          results.where((r) => r.workspaceId == query.workspaceId).toList();
    }

    if (query.rubricId != null) {
      results = results.where((r) => r.rubricId == query.rubricId).toList();
    }

    if (query.status != null) {
      results = results.where((r) => r.status == query.status).toList();
    }

    if (query.fromDate != null) {
      results =
          results.where((r) => r.createdAt.isAfter(query.fromDate!)).toList();
    }

    if (query.toDate != null) {
      results =
          results.where((r) => r.createdAt.isBefore(query.toDate!)).toList();
    }

    if (query.limit != null) {
      results = results.take(query.limit!).toList();
    }

    return results;
  }

  @override
  Future<List<EvaluationRun>> getEvaluationRunsForSkill(String skillId) async {
    final runIds = _skillEvaluations[skillId] ?? {};
    return runIds
        .map((id) => _evaluationRuns[id])
        .whereType<EvaluationRun>()
        .toList();
  }

  void clear() {
    _patterns.clear();
    _skills.clear();
    _rubrics.clear();
    _evaluationRuns.clear();
    _skillEvaluations.clear();
  }

  int get patternCount => _patterns.length;
  int get skillCount => _skills.length;
  int get rubricCount => _rubrics.length;
  int get evaluationRunCount => _evaluationRuns.length;
}

// =============================================================================
// InMemoryStorageContainer
// =============================================================================

// =============================================================================
// InMemoryRelationStorage (L1) — Phase 2 extension
// =============================================================================

/// In-memory implementation of RelationStoragePort.
///
/// Relations are indexed by the entities at their ends, so the relations of
/// an entity (the k-hop walk asks for them node by node) are read without
/// scanning every relation.
class InMemoryRelationStorage implements RelationStoragePort {
  final Map<String, Relation> _relations = {};

  /// Entity id -> ids of the relations that start or end at it.
  final Map<String, Set<String>> _byEntity = {};

  void _unindex(Relation r) {
    for (final id in {r.fromEntityId, r.toEntityId}) {
      final ids = _byEntity[id];
      ids?.remove(r.relationId);
      if (ids != null && ids.isEmpty) _byEntity.remove(id);
    }
  }

  @override
  Future<void> saveRelation(Relation relation) async {
    final previous = _relations[relation.relationId];
    if (previous != null) _unindex(previous);
    _relations[relation.relationId] = relation;
    for (final id in {relation.fromEntityId, relation.toEntityId}) {
      _byEntity.putIfAbsent(id, () => {}).add(relation.relationId);
    }
  }

  @override
  Future<Relation?> getRelation(String relationId) async =>
      _relations[relationId];

  @override
  Future<List<Relation>> queryRelations(RelationQuery query) async {
    var results = _relations.values.toList();
    if (query.workspaceId != null) {
      results = results.where((r) => r.workspace == query.workspaceId).toList();
    }
    if (query.fromEntityId != null) {
      results =
          results.where((r) => r.fromEntityId == query.fromEntityId).toList();
    }
    if (query.toEntityId != null) {
      results = results.where((r) => r.toEntityId == query.toEntityId).toList();
    }
    if (query.relationType != null) {
      results =
          results.where((r) => r.relationType == query.relationType).toList();
    }
    if (query.status != null) {
      results = results.where((r) => r.status == query.status).toList();
    }
    if (query.limit != null) {
      results = results.take(query.limit!).toList();
    }
    return results;
  }

  @override
  Future<List<Relation>> getRelationsForEntity(String entityId) async {
    return [
      for (final id in _byEntity[entityId] ?? const <String>{})
        if (_relations[id] case final r?) r,
    ];
  }

  @override
  Future<void> deleteRelation(String relationId) async {
    final removed = _relations.remove(relationId);
    if (removed != null) _unindex(removed);
  }

  void clear() {
    _relations.clear();
    _byEntity.clear();
  }

  int get relationCount => _relations.length;
}

// =============================================================================
// InMemoryFactClusterStorage (L1) — Phase 2 extension
// =============================================================================

/// In-memory implementation of FactClusterStoragePort.
class InMemoryFactClusterStorage implements FactClusterStoragePort {
  final Map<String, FactCluster> _clusters = {};
  final Map<String, String> _factToCluster = {};

  @override
  Future<void> saveFactCluster(FactCluster cluster) async {
    _clusters[cluster.factClusterId] = cluster;
    // The cluster owns the facts it lists while it is active; a fact that
    // left it, or a cluster that stopped being active, stops pointing here.
    _factToCluster.removeWhere((fact, id) =>
        id == cluster.factClusterId &&
        (cluster.status != FactClusterStatus.active ||
            !cluster.memberFactIds.contains(fact)));
    if (cluster.status == FactClusterStatus.active) {
      for (final f in cluster.memberFactIds) {
        _factToCluster[f] = cluster.factClusterId;
      }
    }
  }

  @override
  Future<FactCluster?> getFactCluster(String clusterId) async =>
      _clusters[clusterId];

  @override
  Future<List<FactCluster>> queryFactClusters(FactClusterQuery query) async {
    var results = _clusters.values.toList();
    if (query.factType != null) {
      results = results.where((c) => c.factType == query.factType).toList();
    }
    if (query.status != null) {
      results = results.where((c) => c.status == query.status).toList();
    }
    if (query.minConfidence != null) {
      results =
          results.where((c) => c.confidence >= query.minConfidence!).toList();
    }
    if (query.limit != null) {
      results = results.take(query.limit!).toList();
    }
    return results;
  }

  @override
  Future<FactCluster?> getClusterForFact(String factId) async {
    final clusterId = _factToCluster[factId];
    if (clusterId == null) return null;
    return _clusters[clusterId];
  }

  @override
  Future<void> deleteFactCluster(String clusterId) async {
    _clusters.remove(clusterId);
    _factToCluster.removeWhere((_, v) => v == clusterId);
  }

  /// Manually map a fact to its cluster (used by tests wiring a cluster).
  void indexFact(String factId, String clusterId) {
    _factToCluster[factId] = clusterId;
  }

  void clear() {
    _clusters.clear();
    _factToCluster.clear();
  }

  int get factClusterCount => _clusters.length;
}

// =============================================================================
// InMemoryClassificationStorage (L1) — Phase 2 extension
// =============================================================================

/// In-memory implementation of ClassificationStoragePort.
class InMemoryClassificationStorage implements ClassificationStoragePort {
  final Map<String, Classification> _classifications = {};

  @override
  Future<void> saveClassification(Classification classification) async {
    _classifications[classification.classificationId] = classification;
  }

  @override
  Future<Classification?> getClassification(String classificationId) async =>
      _classifications[classificationId];

  @override
  Future<List<Classification>> queryClassifications(
      ClassificationQuery query) async {
    var results = _classifications.values.toList();
    if (query.targetType != null) {
      results = results.where((c) => c.targetType == query.targetType).toList();
    }
    if (query.taxonomyId != null) {
      results = results.where((c) => c.taxonomyId == query.taxonomyId).toList();
    }
    if (query.categoryId != null) {
      results = results.where((c) => c.categoryId == query.categoryId).toList();
    }
    if (query.status != null) {
      results = results.where((c) => c.status == query.status).toList();
    }
    if (query.minConfidence != null) {
      results =
          results.where((c) => c.confidence >= query.minConfidence!).toList();
    }
    if (query.limit != null) {
      results = results.take(query.limit!).toList();
    }
    return results;
  }

  @override
  Future<List<Classification>> getClassificationsForTarget(
    String targetType,
    String targetId,
  ) async {
    return _classifications.values
        .where((c) => c.targetType == targetType && c.targetId == targetId)
        .toList();
  }

  @override
  Future<void> deleteClassification(String classificationId) async {
    _classifications.remove(classificationId);
  }

  void clear() {
    _classifications.clear();
  }

  int get classificationCount => _classifications.length;
}

// =============================================================================
// InMemoryPolicyStorage (L1) — Phase 2 extension
// =============================================================================

/// In-memory implementation of PolicyStoragePort.
class InMemoryPolicyStorage implements PolicyStoragePort {
  /// Every version of every policy, keyed `policyId@version`: a new version
  /// never replaces an older one, so a decision made under version 1.0.0 can
  /// still be read against it.
  final Map<String, FactPolicy> _policies = {};

  static String _key(String policyId, String version) => '$policyId@$version';

  @override
  Future<void> savePolicy(FactPolicy policy) async {
    _policies[_key(policy.policyId, policy.version)] = policy;
  }

  /// The latest version of the policy (highest semantic version).
  @override
  Future<FactPolicy?> getPolicy(String policyId) async {
    FactPolicy? latest;
    for (final p in _policies.values) {
      if (p.policyId != policyId) continue;
      if (latest == null || compareVersions(p.version, latest.version) > 0) {
        latest = p;
      }
    }
    return latest;
  }

  @override
  Future<FactPolicy?> getPolicyVersion(String policyId, String version) async =>
      _policies[_key(policyId, version)];

  @override
  Future<List<FactPolicy>> queryPolicies(PolicyQuery query) async {
    var results = _policies.values.toList();
    if (query.policyId != null) {
      results = results.where((p) => p.policyId == query.policyId).toList();
    }
    if (query.workspaceId != null) {
      results =
          results.where((p) => p.workspaceId == query.workspaceId).toList();
    }
    if (query.policyType != null) {
      results = results.where((p) => p.type == query.policyType).toList();
    }
    if (query.scope != null) {
      results = results.where((p) => p.scope == query.scope).toList();
    }
    if (query.entityType != null) {
      results = results
          .where(
              (p) => p.entityType == null || p.entityType == query.entityType)
          .toList();
    }
    if (query.status != null) {
      results = results.where((p) => p.status == query.status).toList();
    }
    if (query.activeOnly == true) {
      final asOf = query.asOf;
      // Now: the versions that are active. As of an instant: the versions that
      // were in force then, whatever they have become since.
      results = asOf == null
          ? results.where((p) => p.isEffectiveAt(DateTime.now())).toList()
          : results.where((p) => p.wasInForceAt(asOf)).toList();
    }
    results.sort((a, b) {
      final byId = a.policyId.compareTo(b.policyId);
      return byId != 0 ? byId : compareVersions(a.version, b.version);
    });
    if (query.limit != null) {
      results = results.take(query.limit!).toList();
    }
    return results;
  }

  @override
  Future<FactPolicy?> getActivePolicyForScope(
    String scope,
    PolicyType type,
  ) async {
    final found = await queryPolicies(
      PolicyQuery(scope: scope, policyType: type, activeOnly: true),
    );
    return found.isEmpty ? null : found.last;
  }

  @override
  Future<void> deletePolicy(String policyId) async {
    _policies.removeWhere((_, p) => p.policyId == policyId);
  }

  void clear() {
    _policies.clear();
  }

  int get policyCount => _policies.length;
}

/// The metadata lists that only grow: a save may add entries, never remove or
/// rewrite one (tier 1 of the evidence policy).
const List<String> evidenceAppendOnlyLists = [
  'corrections',
  'stateHistory',
  'annotations',
];

/// What a save of [updated] over [existing] would change that the evidence
/// policy forbids: tier 0 (content, hash, capture time, source, type,
/// capturer) and tier 1 (corrections, state history and annotations only
/// grow). Empty when the save is allowed.
List<String> evidenceViolations(Evidence existing, Evidence updated) {
  final changed = <String>[
    if (existing.content != updated.content) 'content',
    if (existing.contentHash != updated.contentHash) 'contentHash',
    if (existing.createdAt != updated.createdAt) 'createdAt',
    if (existing.timestamp != updated.timestamp) 'capturedAt',
    if (existing.source.uri != updated.source.uri) 'sourceUri',
    if (existing.source.capturedAt != updated.source.capturedAt)
      'source.capturedAt',
    if (existing.sourceType != updated.sourceType) 'type',
    // The one change tier 0 allows: erasing the person (governance marks it).
    if (existing.author != updated.author &&
        !(updated.author == redactedMarker &&
            updated.metadata['anonymization'] != null))
      'capturedBy',
  ];
  for (final key in evidenceAppendOnlyLists) {
    final before = existing.metadata[key];
    final after = updated.metadata[key];
    if (before is! List || before.isEmpty) continue;
    if (after is! List || after.length < before.length) {
      changed.add(key);
      continue;
    }
    // Anonymization (newly marked) may redact the person of an entry, nothing else.
    final anonymizing = updated.metadata['anonymization'] != null &&
        existing.metadata['anonymization'] == null;
    Object? comparable(Object? entry) {
      if (anonymizing && entry is Map) {
        return {
          for (final e in entry.entries)
            e.key: (e.key == 'author' || e.key == 'correctedBy')
                ? redactedMarker
                : e.value,
        };
      }
      return entry;
    }

    for (var i = 0; i < before.length; i++) {
      if (jsonEncode(comparable(before[i])) !=
          jsonEncode(comparable(after[i]))) {
        changed.add('$key[$i]');
        break;
      }
    }
  }
  return changed;
}

/// Compares two semantic versions (`1.2.3`); a part that is not a number
/// counts as 0. Negative when [a] is older than [b].
int compareVersions(String a, String b) {
  List<int> parts(String v) => [
        for (final p in v.split('.'))
          int.tryParse(p.split(RegExp('[-+]')).first) ?? 0,
      ];
  final pa = parts(a);
  final pb = parts(b);
  for (var i = 0; i < 3; i++) {
    final x = i < pa.length ? pa[i] : 0;
    final y = i < pb.length ? pb[i] : 0;
    if (x != y) return x.compareTo(y);
  }
  return 0;
}

// =============================================================================
// InMemoryAutomationStorage (L1) — Phase 2 extension
// =============================================================================

/// In-memory implementation of AutomationStoragePort.
class InMemoryAutomationStorage implements AutomationStoragePort {
  final Map<String, Automation> _automations = {};

  @override
  Future<void> saveAutomation(Automation automation) async {
    _automations[automation.jobId] = automation;
  }

  @override
  Future<Automation?> getAutomation(String jobId) async => _automations[jobId];

  @override
  Future<List<Automation>> queryAutomations(AutomationQuery query) async {
    var results = _automations.values.toList();
    if (query.triggerType != null) {
      results = results.where((a) => a.trigger == query.triggerType).toList();
    }
    if (query.enabled != null) {
      results = results.where((a) => a.enabled == query.enabled).toList();
    }
    if (query.limit != null) {
      results = results.take(query.limit!).toList();
    }
    return results;
  }

  @override
  Future<List<Automation>> getEnabledAutomations() async {
    return _automations.values.where((a) => a.enabled).toList();
  }

  @override
  Future<void> deleteAutomation(String jobId) async {
    _automations.remove(jobId);
  }

  void clear() {
    _automations.clear();
  }

  int get automationCount => _automations.length;
}

// =============================================================================
// InMemoryRunStorage (L1) — Phase 2 extension
// =============================================================================

/// In-memory implementation of RunStoragePort.
class InMemoryRunStorage implements RunStoragePort {
  final Map<String, Run> _runs = {};

  @override
  Future<void> saveRun(Run run) async {
    _runs[run.runId] = run;
  }

  @override
  Future<Run?> getRun(String runId) async => _runs[runId];

  @override
  Future<List<Run>> queryRuns(RunQuery query) async {
    var results = _runs.values.toList();
    if (query.workspaceId != null) {
      results =
          results.where((r) => r.workspaceId == query.workspaceId).toList();
    }
    if (query.jobId != null) {
      results = results.where((r) => r.jobId == query.jobId).toList();
    }
    if (query.status != null) {
      results = results.where((r) => r.status == query.status).toList();
    }
    if (query.fromDate != null) {
      results =
          results.where((r) => r.startedAt.isAfter(query.fromDate!)).toList();
    }
    if (query.toDate != null) {
      results =
          results.where((r) => r.startedAt.isBefore(query.toDate!)).toList();
    }
    if (query.limit != null) {
      results = results.take(query.limit!).toList();
    }
    return results;
  }

  @override
  Future<List<Run>> getRunsForAutomation(String jobId) async =>
      _runs.values.where((r) => r.jobId == jobId).toList();

  @override
  Future<Run?> getRunByIdempotencyKey(String idempotencyKey) async {
    for (final run in _runs.values) {
      if (run.idempotencyKey == idempotencyKey) return run;
    }
    return null;
  }

  @override
  Future<void> deleteRun(String runId) async {
    _runs.remove(runId);
  }

  void clear() {
    _runs.clear();
  }

  int get runCount => _runs.length;
}

// =============================================================================
// InMemoryArtifactStorage — Phase 2 extension
// =============================================================================

/// In-memory implementation of ArtifactStoragePort.
class InMemoryArtifactStorage implements ArtifactStoragePort {
  final Map<String, Artifact> _artifacts = {};

  @override
  Future<void> saveArtifact(Artifact artifact) async {
    _artifacts[artifact.artifactId] = artifact;
  }

  @override
  Future<Artifact?> getArtifact(String artifactId) async =>
      _artifacts[artifactId];

  @override
  Future<List<Artifact>> queryArtifacts(ArtifactQuery query) async {
    var results = _artifacts.values.toList();
    if (query.workspaceId != null) {
      results =
          results.where((a) => a.workspaceId == query.workspaceId).toList();
    }
    if (query.runId != null) {
      results = results
          .where((a) => (a.meta['runId'] as String?) == query.runId)
          .toList();
    }
    if (query.artifactType != null) {
      results =
          results.where((a) => a.type.name == query.artifactType).toList();
    }
    if (query.fromDate != null) {
      results =
          results.where((a) => a.createdAt.isAfter(query.fromDate!)).toList();
    }
    if (query.toDate != null) {
      results =
          results.where((a) => a.createdAt.isBefore(query.toDate!)).toList();
    }
    if (query.limit != null) {
      results = results.take(query.limit!).toList();
    }
    return results;
  }

  @override
  Future<List<Artifact>> getArtifactsForRun(String runId) async {
    return _artifacts.values
        .where((a) => (a.meta['runId'] as String?) == runId)
        .toList();
  }

  @override
  Future<void> deleteArtifact(String artifactId) async {
    _artifacts.remove(artifactId);
  }

  void clear() {
    _artifacts.clear();
  }

  int get artifactCount => _artifacts.length;
}

// =============================================================================
// InMemoryExtractionRuleStorage — Phase 2 extension
// =============================================================================

/// In-memory implementation of ExtractionRuleStoragePort.
class InMemoryExtractionRuleStorage implements ExtractionRuleStoragePort {
  final Map<String, ExtractionRule> _rules = {};

  @override
  Future<void> saveExtractionRule(ExtractionRule rule) async {
    _rules[rule.ruleId] = rule;
  }

  @override
  Future<ExtractionRule?> getExtractionRule(String ruleId) async =>
      _rules[ruleId];

  @override
  Future<List<ExtractionRule>> queryExtractionRules(
      ExtractionRuleQuery query) async {
    var results = _rules.values.toList();
    if (query.sourceType != null) {
      results = results.where((r) => r.sourceType == query.sourceType).toList();
    }
    if (query.targetField != null) {
      results =
          results.where((r) => r.targetField == query.targetField).toList();
    }
    if (query.ruleType != null) {
      results = results.where((r) => r.ruleType == query.ruleType).toList();
    }
    if (query.status != null) {
      results = results.where((r) => r.status == query.status).toList();
    }
    if (query.limit != null) {
      results = results.take(query.limit!).toList();
    }
    return results;
  }

  @override
  Future<List<ExtractionRule>> getActiveRulesForSourceType(
      String sourceType) async {
    return _rules.values
        .where(
            (r) => r.sourceType == sourceType && r.status == RuleStatus.active)
        .toList();
  }

  @override
  Future<void> deleteExtractionRule(String ruleId) async {
    _rules.remove(ruleId);
  }

  void clear() {
    _rules.clear();
  }

  int get extractionRuleCount => _rules.length;
}

// =============================================================================
// InMemoryExtractionValidatorStorage — Phase 2 extension
// =============================================================================

/// In-memory implementation of ExtractionValidatorStoragePort.
class InMemoryExtractionValidatorStorage
    implements ExtractionValidatorStoragePort {
  final Map<String, ExtractionValidator> _validators = {};

  @override
  Future<void> saveExtractionValidator(ExtractionValidator validator) async {
    _validators[validator.validatorId] = validator;
  }

  @override
  Future<ExtractionValidator?> getExtractionValidator(
          String validatorId) async =>
      _validators[validatorId];

  @override
  Future<List<ExtractionValidator>> queryExtractionValidators(
      ExtractionValidatorQuery query) async {
    var results = _validators.values.toList();
    if (query.factType != null) {
      results = results.where((v) => v.factType == query.factType).toList();
    }
    if (query.severity != null) {
      results = results.where((v) => v.severity == query.severity).toList();
    }
    if (query.enabled != null) {
      results = results.where((v) => v.enabled == query.enabled).toList();
    }
    if (query.limit != null) {
      results = results.take(query.limit!).toList();
    }
    return results;
  }

  @override
  Future<List<ExtractionValidator>> getValidatorsForFactType(
      String factType) async {
    return _validators.values.where((v) => v.factType == factType).toList();
  }

  @override
  Future<void> deleteExtractionValidator(String validatorId) async {
    _validators.remove(validatorId);
  }

  void clear() {
    _validators.clear();
  }

  int get extractionValidatorCount => _validators.length;
}

// =============================================================================
// InMemoryClassifierMemoryStorage — Phase 2 extension
// =============================================================================

/// In-memory implementation of ClassifierMemoryStoragePort.
class InMemoryClassifierMemoryStorage implements ClassifierMemoryStoragePort {
  final Map<String, ClassifierMemory> _memories = {};

  @override
  Future<void> saveClassifierMemory(ClassifierMemory memory) async {
    _memories[memory.memoryId] = memory;
  }

  @override
  Future<ClassifierMemory?> getClassifierMemory(String memoryId) async =>
      _memories[memoryId];

  @override
  Future<List<ClassifierMemory>> queryClassifierMemories(
      ClassifierMemoryQuery query) async {
    var results = _memories.values.toList();
    if (query.taxonomyId != null) {
      results = results.where((m) => m.taxonomyId == query.taxonomyId).toList();
    }
    if (query.categoryId != null) {
      results = results.where((m) => m.categoryId == query.categoryId).toList();
    }
    if (query.source != null) {
      results = results.where((m) => m.source == query.source).toList();
    }
    if (query.minConfidence != null) {
      results =
          results.where((m) => m.confidence >= query.minConfidence!).toList();
    }
    if (query.limit != null) {
      results = results.take(query.limit!).toList();
    }
    return results;
  }

  @override
  Future<List<ClassifierMemory>> findSimilarMemories(
    String taxonomyId,
    Map<String, dynamic> features,
  ) async {
    // In-memory impl: return all memories for the taxonomy.
    // Real adapters should implement similarity scoring.
    return _memories.values.where((m) => m.taxonomyId == taxonomyId).toList();
  }

  @override
  Future<void> deleteClassifierMemory(String memoryId) async {
    _memories.remove(memoryId);
  }

  void clear() {
    _memories.clear();
  }

  int get classifierMemoryCount => _memories.length;
}

// =============================================================================
// InMemoryStorageContainer
// =============================================================================

/// Container for all in-memory storage implementations.
///
/// Provides a unified entry point for creating all storage ports
/// for testing and development.
class InMemoryStorageContainer
    implements
        FactGraphStorages,
        LlmReductionStorages,
        GovernanceStorages,
        ResponseValidationStorages,
        SkillRunStorages {
  final InMemoryEvidenceStorage evidence = InMemoryEvidenceStorage();
  final InMemoryCandidateStorage candidates = InMemoryCandidateStorage();
  late final InMemoryEntityStorage entities =
      InMemoryEntityStorage(relations: relations);
  final InMemoryFactStorage facts = InMemoryFactStorage();
  @override
  final InMemorySkillRunStorage skillRuns = InMemorySkillRunStorage();
  @override
  final InMemoryEdgeStorage edges = InMemoryEdgeStorage();
  @override
  final InMemoryProfileStorage profiles = InMemoryProfileStorage();
  @override
  final InMemoryEvidenceAuditStorage evidenceAudit =
      InMemoryEvidenceAuditStorage();
  @override
  final ResponseValidationStore responseValidations = ResponseValidationStore();
  @override
  final InMemoryLlmCallLogStorage llmCallLogs = InMemoryLlmCallLogStorage();
  @override
  final InMemoryDisambiguationStorage disambiguations =
      InMemoryDisambiguationStorage();
  @override
  final InMemoryIdempotencyStorage idempotency = InMemoryIdempotencyStorage();
  final InMemoryViewStorage views = InMemoryViewStorage();
  final InMemoryContextStorage context = InMemoryContextStorage();
  final InMemorySkillOpsStorage skillOps = InMemorySkillOpsStorage();

  // Phase 2 additions — cover the 10 remaining storage ports so the
  // Scenario A host can wire `FactGraphRuntime.inMemory` without
  // reaching for package-private stubs.
  final InMemoryRelationStorage relations = InMemoryRelationStorage();
  @override
  final InMemoryFactClusterStorage factClusters = InMemoryFactClusterStorage();
  final InMemoryClassificationStorage classifications =
      InMemoryClassificationStorage();
  final InMemoryPolicyStorage policies = InMemoryPolicyStorage();
  final InMemoryAutomationStorage automations = InMemoryAutomationStorage();
  final InMemoryRunStorage runs = InMemoryRunStorage();
  final InMemoryArtifactStorage artifacts = InMemoryArtifactStorage();
  @override
  final InMemoryExtractionRuleStorage extractionRules =
      InMemoryExtractionRuleStorage();
  @override
  final InMemoryExtractionValidatorStorage extractionValidators =
      InMemoryExtractionValidatorStorage();
  @override
  final InMemoryClassifierMemoryStorage classifierMemories =
      InMemoryClassifierMemoryStorage();

  /// Clear all storage.
  void clear() {
    evidence.clear();
    candidates.clear();
    entities.clear();
    facts.clear();
    views.clear();
    context.clear();
    skillOps.clear();
    relations.clear();
    factClusters.clear();
    classifications.clear();
    policies.clear();
    automations.clear();
    runs.clear();
    artifacts.clear();
    extractionRules.clear();
    extractionValidators.clear();
    classifierMemories.clear();
  }

  /// Get storage statistics.
  Map<String, int> get stats => {
        'evidence': evidence.evidenceCount,
        'candidates': candidates.candidateCount,
        'entities': entities.entityCount,
        'facts': facts.factCount,
        'views': views.viewCount,
        'contextBundles': context.contextBundleCount,
        'summaryNodes': context.summaryNodeCount,
        'claims': context.claimCount,
        'patterns': skillOps.patternCount,
        'skills': skillOps.skillCount,
        'rubrics': skillOps.rubricCount,
        'evaluationRuns': skillOps.evaluationRunCount,
        'relations': relations.relationCount,
        'factClusters': factClusters.factClusterCount,
        'classifications': classifications.classificationCount,
        'policies': policies.policyCount,
        'automations': automations.automationCount,
        'runs': runs.runCount,
        'artifacts': artifacts.artifactCount,
        'extractionRules': extractionRules.extractionRuleCount,
        'extractionValidators': extractionValidators.extractionValidatorCount,
        'classifierMemories': classifierMemories.classifierMemoryCount,
      };
}
