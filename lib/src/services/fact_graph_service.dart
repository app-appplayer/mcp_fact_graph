/// FactGraph Service - L1 Layer operations.
///
/// Handles candidates, entities, facts, and views.
library;

import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../domain/entities/candidate.dart';
import '../domain/entities/entity.dart';
import '../domain/entities/fact.dart';
import '../domain/entities/relation.dart';
import '../domain/entities/view.dart';
import '../domain/entities/fragment.dart';
import '../ports/storage_port.dart';
import '../ports/llm_port.dart';
import '../ports/clock_id_ports.dart';
import '../state/lifecycles.dart';
import '../state/state_machine.dart';
import '../state/transitions.dart';
import 'alias_entity_resolver.dart' show AliasLearning, AliasSource;
import 'candidate_matcher.dart';
import 'text_terms.dart';
import 'view_computers.dart';

/// Service for L1 FactGraph Layer operations.
class FactGraphService {
  /// Candidate storage port.
  final CandidateStoragePort _candidateStorage;

  /// Entity storage port.
  final EntityStoragePort _entityStorage;

  /// Fact storage port.
  final FactStoragePort _factStorage;

  /// View storage port.
  final ViewStoragePort _viewStorage;

  /// Entity resolution port.
  final EntityResolutionPort? _entityResolver;

  /// Adds the surface form a confirmed candidate used as an alias of the
  /// entity it resolved to.
  final AliasLearning? _aliasLearning;

  /// Told when an entity is merged into another (its edges move).
  final Future<void> Function(String sourceId, String targetId)?
      _onEntitiesMerged;

  /// Relation storage; needed for related-entity lookups, relation
  /// confirmation and the relation part of an entity merge.
  final RelationStoragePort? _relationStorage;

  /// Fields a candidate of an object type must hold before it can be
  /// confirmed (FR-GRAPH-003). A type that is not listed has no requirement.
  /// The package requires nothing by itself: the host names its object types
  /// and their fields (`FactGraphService(minimumFields: ...)`);
  /// [starterMinimumFields] is a set for a personal ledger and schedule a
  /// host opts into.
  final Map<String, List<String>> _minimumFields;

  /// Minimum fields for the object types of a personal ledger and schedule
  /// (`appointment`, `expense`, `shipment`, `action_item`, `decision`). A
  /// host that uses these types passes it; the default requires nothing.
  static const Map<String, List<String>> starterMinimumFields = {
    'appointment': ['startAt'],
    'expense': ['date', 'amount'],
    'shipment': ['partner', 'sku', 'qty'],
    'action_item': ['description'],
    // A statement (`decision`, one of the knowledge statement kinds) carries its
    // words in `text`; a recorded decision object carries `summary`.
    'decision': ['summary|text'],
  };

  /// The old name of [starterMinimumFields]. It is no longer the default:
  /// pass it to keep the earlier behaviour.
  @Deprecated('Use starterMinimumFields and pass it explicitly')
  static const Map<String, List<String>> defaultMinimumFields =
      starterMinimumFields;

  /// Computes the metrics of a view; one per view type.
  final Map<String, ViewComputer> _viewComputers;

  /// The host's expansion of search terms (plurals, inflections), applied by
  /// [searchFacts]; null matches the words as written.
  final Set<String> Function(Set<String> terms)? _queryTermExpander;

  /// Judges how alike two candidates are (FR-GRAPH-001).
  final CandidateMatcher _candidateMatcher;

  /// Runs a multi-step change in the host's own transaction, when its storage
  /// has one. Confirmation, merge and split call it around all their writes; the
  /// service also undoes its own writes when a step fails, for storages that
  /// have no transaction.
  final AtomicRunner? _atomicRunner;

  /// Records being changed right now by an atomic operation (candidates,
  /// entities and facts, keyed `<kind>:<id>` for entities and facts); calls on
  /// the same record wait.
  final Map<String, Future<void>> _candidateLocks = {};
  final ClockPort _clock;
  final IdPort _ids;

  FactGraphService({
    required CandidateStoragePort candidateStorage,
    required EntityStoragePort entityStorage,
    required FactStoragePort factStorage,
    required ViewStoragePort viewStorage,
    EntityResolutionPort? entityResolver,
    RelationStoragePort? relationStorage,
    Map<String, List<String>> minimumFields = const {},
    Map<String, ViewComputer> viewComputers = const {},
    CandidateMatcher candidateMatcher = const LexicalCandidateMatcher(),
    Set<String> Function(Set<String> terms)? queryTermExpander,
    AtomicRunner? atomicRunner,
    AliasLearning? aliasLearning,
    Future<void> Function(String sourceId, String targetId)? onEntitiesMerged,
    ClockPort clock = const WallClock(),
    IdPort ids = const ProcessIdPort(),
  })  : _candidateMatcher = candidateMatcher,
        _queryTermExpander = queryTermExpander,
        _aliasLearning = aliasLearning,
        _onEntitiesMerged = onEntitiesMerged,
        _atomicRunner = atomicRunner,
        _clock = clock,
        _ids = ids,
        _candidateStorage = candidateStorage,
        _entityStorage = entityStorage,
        _factStorage = factStorage,
        _viewStorage = viewStorage,
        _entityResolver = entityResolver,
        _relationStorage = relationStorage,
        _minimumFields = minimumFields,
        _viewComputers = {...basicViewComputers, ...viewComputers};

  // =========================================================================
  // Candidate Operations
  // =========================================================================

  /// Create candidate from fragments.
  Future<Candidate> createCandidate({
    required String workspaceId,
    required String objectType,
    required List<Fragment> fragments,
    Map<String, dynamic>? additionalData,
    Map<String, dynamic>? fields,
  }) async {
    for (final fragment in fragments) {
      if (fragment.workspaceId != workspaceId) {
        throw StateError(
            'XL-1: fragment ${fragment.fragmentId} belongs to workspace '
            '${fragment.workspaceId}, the candidate to $workspaceId');
      }
    }
    final candidateId = _generateId('cand');
    final now = _clock.now();

    // Build fields map from fragments
    final candidateFieldsFrom = <String, CandidateField>{};
    for (final fragment in fragments) {
      // Each fragment has a fields map; merge them
      for (final entry in fragment.fields.entries) {
        candidateFieldsFrom[entry.key] = CandidateField(
          value: entry.value,
          confidence: fragment.confidence,
          sourceFragmentId: fragment.fragmentId,
        );
      }
    }

    // Values given by a person (not read from a fragment) are fields too.
    final given = fields;
    final candidateFields = {
      ...candidateFieldsFrom,
      if (given != null)
        for (final e in given.entries)
          e.key: CandidateField(
              value: e.value, confidence: 1.0, sourceFragmentId: 'manual'),
    };

    final candidate = Candidate(
      candidateId: candidateId,
      workspaceId: workspaceId,
      objectType: objectType,
      status: CandidateStatus.open,
      fragmentIds: fragments.map((f) => f.fragmentId).toList(),
      evidenceIds: _evidenceIdsOf(fragments),
      fields: candidateFields,
      auditTrail: [
        AuditEntry(
          timestamp: now,
          action: 'create',
          changes: {'fragmentIds': fragments.map((f) => f.fragmentId).toList()},
        ),
      ],
      confidence: _calculateConfidence(candidateFields),
      createdAt: now,
      updatedAt: now,
      metadata: additionalData ?? const {},
    );

    await _candidateStorage.saveCandidate(candidate);
    return candidate;
  }

  /// The object type a fragment's fields point to, or null: a start time is
  /// an `appointment`, a date with an amount an `expense`, a SKU with a
  /// quantity a `shipment`, a `description` an `action_item`, a `summary` a
  /// `decision`.
  static String? inferObjectType(Map<String, dynamic> fields) {
    if (fields['startAt'] != null) return 'appointment';
    if (fields['sku'] != null && fields['qty'] != null) return 'shipment';
    if (fields['date'] != null && fields['amount'] != null) return 'expense';
    if (fields['description'] != null) return 'action_item';
    if (fields['summary'] != null) return 'decision';
    return null;
  }

  /// Candidates from fragments (FR-4): a fragment that carries the minimum
  /// fields of the type its fields point to becomes a candidate, or joins an
  /// open candidate of the same type that is [mergeSimilarity] alike (default
  /// 0.8). Different types are never joined. A fragment that does not reach
  /// the minimum is left to accumulate. Returns the candidates made or joined.
  Future<List<Candidate>> proposeCandidates(
    String workspaceId,
    List<Fragment> fragments, {
    double mergeSimilarity = 0.8,
  }) async {
    final out = <Candidate>[];
    for (final f in fragments) {
      final type = inferObjectType(f.fields);
      if (type == null) continue;
      final required = _minimumFields[type] ?? const <String>[];
      final has = required
          .every((k) => k.split('|').any((alt) => f.fields[alt] != null));
      if (!has) continue;
      final fresh = await createCandidate(
          workspaceId: workspaceId, objectType: type, fragments: [f]);
      final similar =
          await findSimilarCandidates(fresh, minimum: mergeSimilarity);
      if (similar.isEmpty) {
        out.add(fresh);
        continue;
      }
      // Join the closest earlier candidate and drop the new one.
      final target = similar.first.candidate;
      await _candidateStorage.deleteCandidate(fresh.candidateId);
      out.add(await addToCandidate(target.candidateId,
          fragments: [f],
          reason:
              'similar fragment (${similar.first.similarity.toStringAsFixed(2)})'));
    }
    return out;
  }

  /// Get candidate by ID.
  Future<Candidate?> getCandidate(String candidateId) {
    return _candidateStorage.getCandidate(candidateId);
  }

  /// Query candidates.
  Future<List<Candidate>> queryCandidates(CandidateQuery query) {
    return _candidateStorage.queryCandidates(query);
  }

  /// Confirm a candidate and create fact/entity.
  Future<ConfirmationResult> confirmCandidate(
    String candidateId, {
    String? policyVersion,
    String? actor,
  }) =>
      _atomic([candidateId],
          (undo) => _confirm(candidateId, policyVersion, actor, undo));

  Future<ConfirmationResult> _confirm(
    String candidateId,
    String? policyVersion,
    String? actor,
    _Undo undo,
  ) async {
    final candidate = await _candidateStorage.getCandidate(candidateId);
    if (candidate == null) {
      throw ArgumentError('Candidate not found: $candidateId');
    }
    // Confirming again returns what the first confirmation made.
    final made = candidate.resultingIds;
    if ((candidate.status == CandidateStatus.confirmed ||
            candidate.status == CandidateStatus.promoted) &&
        made != null &&
        made.isNotEmpty) {
      // The candidate may have been confirmed by a call that died before it
      // wrote the fact: write it now, under the id the candidate recorded.
      if (await _factStorage.getFact(made.first) == null) {
        await _createFactFromCandidate(
          candidate,
          policyVersion,
          actor,
          [
            for (final link in candidate.links) link.entityId,
            if (made.length > 1) made[1],
          ].toSet().toList(),
          made.first,
        );
      }
      return ConfirmationResult(
        candidateId: candidateId,
        factId: made.first,
        entityId: made.length > 1 ? made[1] : null,
      );
    }
    if (candidate.status == CandidateStatus.rejected ||
        candidate.status == CandidateStatus.merged ||
        candidate.status == CandidateStatus.orphaned) {
      throw StateError(
          'Candidate $candidateId is ${candidate.status.name} and cannot be confirmed');
    }
    _requireMinimumFields(candidate);

    final now = _clock.now();
    String? entityId;

    // Settle the entities first so the fact is written once, already linked.
    if (_entityResolver != null) {
      entityId = await _resolveEntity(candidate);
    }
    final entityRefs = <String>[
      for (final link in candidate.links) link.entityId,
      if (entityId != null) entityId,
    ].toSet().toList();

    final factId = _generateId('fact');

    // The candidate is confirmed first and the fact written after it (XL-2: a
    // fact comes from a confirmed candidate). The candidate records the fact's
    // id, so a crash between the two writes is repaired by the next call.
    final confirmedCandidate = candidate.copyWith(
      status: CandidateStatus.confirmed,
      confirmedAt: now,
      updatedAt: now,
      links: [
        for (final link in candidate.links)
          EntityLink(
            entityId: link.entityId,
            role: link.role,
            status: LinkStatus.confirmed,
          ),
      ],
      resultingIds: [factId, if (entityId != null) entityId],
      // Confirming confirms every link, so nothing is left to resolve.
      resolutionState: ResolutionState.resolved,
      auditTrail: [
        ...candidate.auditTrail,
        AuditEntry(
          timestamp: now,
          action: 'confirm',
          sourceId: factId,
          changes: {'entityRefs': entityRefs},
          reason: actor,
        ),
      ],
    );
    undo.add(() => _candidateStorage.saveCandidate(candidate));
    await _candidateStorage.saveCandidate(confirmedCandidate);

    await _createFactFromCandidate(
      confirmedCandidate,
      policyVersion,
      actor,
      entityRefs,
      factId,
    );
    undo.add(() => _factStorage.deleteFact(factId));

    return ConfirmationResult(
      candidateId: candidateId,
      factId: factId,
      entityId: entityId,
    );
  }

  /// Reject a candidate.
  Future<Candidate> rejectCandidate(
    String candidateId, {
    String? reason,
  }) async {
    final candidate = await _candidateStorage.getCandidate(candidateId);
    if (candidate == null) {
      throw ArgumentError('Candidate not found: $candidateId');
    }

    final now = _clock.now();
    final rejectedCandidate = candidate.copyWith(
      status: CandidateStatus.rejected,
      updatedAt: now,
      auditTrail: [
        ...candidate.auditTrail,
        AuditEntry(timestamp: now, action: 'reject', reason: reason),
      ],
    );

    await _candidateStorage.saveCandidate(rejectedCandidate);
    return rejectedCandidate;
  }

  /// Add the fields of [fragments] to an open candidate: the candidate builds
  /// up over time from later inputs (FR-GRAPH-001).
  ///
  /// For a field the candidate already holds, the value with the higher
  /// confidence stays (the earlier one on a tie). The merge is recorded in the
  /// audit trail with the fields it changed.
  Future<Candidate> appendFragments(
    String candidateId,
    List<Fragment> fragments, {
    String? reason,
  }) async {
    final candidate = await _requireOpenCandidate(candidateId);
    for (final fragment in fragments) {
      if (fragment.workspaceId != candidate.workspaceId) {
        throw StateError(
            'XL-1: fragment ${fragment.fragmentId} belongs to workspace '
            '${fragment.workspaceId}, the candidate to ${candidate.workspaceId}');
      }
    }
    final fields = Map<String, CandidateField>.from(candidate.fields);
    final changed = <String>[];
    for (final fragment in fragments) {
      for (final entry in fragment.fields.entries) {
        final incoming = CandidateField(
          value: entry.value,
          confidence: fragment.confidence,
          sourceFragmentId: fragment.fragmentId,
        );
        final held = fields[entry.key];
        if (_supersedesField(held, incoming)) {
          fields[entry.key] = incoming;
          changed.add(entry.key);
        }
      }
    }
    final now = _clock.now();
    final updated = candidate.copyWith(
      fields: fields,
      fragmentIds: {
        ...candidate.fragmentIds,
        ...fragments.map((f) => f.fragmentId),
      }.toList(),
      evidenceIds: {
        ...candidate.evidenceIds,
        ..._evidenceIdsOf(fragments),
      }.toList(),
      confidence: _calculateConfidence(fields),
      updatedAt: now,
      auditTrail: [
        ...candidate.auditTrail,
        AuditEntry(
          timestamp: now,
          action: 'merge',
          sourceId: fragments.isEmpty ? null : fragments.first.fragmentId,
          changes: {
            'fragmentIds': fragments.map((f) => f.fragmentId).toList(),
            'fields': changed,
          },
          reason: reason,
        ),
      ],
    );
    await _candidateStorage.saveCandidate(updated);
    return updated;
  }

  /// Merge candidate [absorbedId] into [survivingId]. Candidates of different
  /// object types never merge. The absorbed candidate is rejected with a
  /// pointer to the survivor; both audit trails record the merge.
  Future<Candidate> mergeCandidates(
    String survivingId,
    String absorbedId, {
    String? reason,
  }) =>
      _atomic([survivingId, absorbedId],
          (undo) => _merge(survivingId, absorbedId, reason, undo));

  Future<Candidate> _merge(
    String survivingId,
    String absorbedId,
    String? reason,
    _Undo undo,
  ) async {
    final surviving = await _requireOpenCandidate(survivingId);
    final absorbed = await _requireOpenCandidate(absorbedId);
    if (survivingId == absorbedId) return surviving;
    if (surviving.workspaceId != absorbed.workspaceId) {
      throw StateError('Candidates of different workspaces cannot merge');
    }
    if (surviving.objectType != absorbed.objectType) {
      throw StateError(
        'Candidates of different object types cannot merge: '
        '${surviving.objectType} / ${absorbed.objectType}',
      );
    }

    final fields = Map<String, CandidateField>.from(surviving.fields);
    final changed = <String>[];
    for (final entry in absorbed.fields.entries) {
      if (_supersedesField(fields[entry.key], entry.value)) {
        fields[entry.key] = entry.value;
        changed.add(entry.key);
      }
    }
    final linked = {for (final l in surviving.links) l.entityId: l};
    for (final l in absorbed.links) {
      linked.putIfAbsent(l.entityId, () => l);
    }
    final now = _clock.now();
    final merged = surviving.copyWith(
      fields: fields,
      fragmentIds: {...surviving.fragmentIds, ...absorbed.fragmentIds}.toList(),
      evidenceIds: {...surviving.evidenceIds, ...absorbed.evidenceIds}.toList(),
      links: linked.values.toList(),
      resolutionState: _resolutionOf(linked.values.toList()),
      confidence: _calculateConfidence(fields),
      updatedAt: now,
      auditTrail: [
        ...surviving.auditTrail,
        AuditEntry(
          timestamp: now,
          action: 'merge',
          sourceId: absorbedId,
          changes: {'fields': changed},
          reason: reason,
        ),
      ],
    );
    undo.add(() => _candidateStorage.saveCandidate(surviving));
    await _candidateStorage.saveCandidate(merged);
    undo.add(() => _candidateStorage.saveCandidate(absorbed));
    await _candidateStorage.saveCandidate(absorbed.copyWith(
      status: CandidateStatus.rejected,
      updatedAt: now,
      auditTrail: [
        ...absorbed.auditTrail,
        AuditEntry(
          timestamp: now,
          action: 'merge',
          sourceId: survivingId,
          reason: 'merged into $survivingId',
        ),
      ],
    ));
    return merged;
  }

  /// Split fields off a candidate into new candidates of the same type, one per
  /// group of field names. The original keeps the fields no group took; every
  /// new candidate keeps the fragment and evidence references, and the split
  /// is recorded in the audit trails of all of them.
  Future<List<Candidate>> splitCandidate(
    String candidateId, {
    required List<List<String>> fieldGroups,
    String? reason,
  }) =>
      _atomic([candidateId],
          (undo) => _split(candidateId, fieldGroups, reason, undo));

  Future<List<Candidate>> _split(
    String candidateId,
    List<List<String>> fieldGroups,
    String? reason,
    _Undo undo,
  ) async {
    final candidate = await _requireOpenCandidate(candidateId);
    final taken = <String>{};
    for (final group in fieldGroups) {
      if (group.isEmpty) {
        throw ArgumentError('A field group must not be empty');
      }
      for (final key in group) {
        if (!candidate.fields.containsKey(key)) {
          throw ArgumentError('Candidate has no field "$key"');
        }
        if (!taken.add(key)) {
          throw ArgumentError('Field "$key" is in more than one group');
        }
      }
    }
    final now = _clock.now();
    final created = <Candidate>[];
    for (final group in fieldGroups) {
      final fields = {for (final k in group) k: candidate.fields[k]!};
      final child = Candidate(
        candidateId: _generateId('cand'),
        workspaceId: candidate.workspaceId,
        objectType: candidate.objectType,
        status: CandidateStatus.open,
        fragmentIds: candidate.fragmentIds,
        evidenceIds: candidate.evidenceIds,
        fields: fields,
        confidence: _calculateConfidence(fields),
        createdAt: now,
        updatedAt: now,
        metadata: candidate.metadata,
        auditTrail: [
          AuditEntry(
            timestamp: now,
            action: 'split',
            sourceId: candidateId,
            changes: {'fields': group},
            reason: reason,
          ),
        ],
      );
      undo.add(() => _candidateStorage.deleteCandidate(child.candidateId));
      await _candidateStorage.saveCandidate(child);
      created.add(child);
    }
    final remaining = {
      for (final e in candidate.fields.entries)
        if (!taken.contains(e.key)) e.key: e.value,
    };
    undo.add(() => _candidateStorage.saveCandidate(candidate));
    await _candidateStorage.saveCandidate(candidate.copyWith(
      fields: remaining,
      confidence: _calculateConfidence(remaining),
      updatedAt: now,
      auditTrail: [
        ...candidate.auditTrail,
        AuditEntry(
          timestamp: now,
          action: 'split',
          changes: {
            'candidateIds': created.map((c) => c.candidateId).toList(),
            'fields': taken.toList(),
          },
          reason: reason,
        ),
      ],
    ));
    return created;
  }

  /// Move a candidate along its lifecycle (`candidateLifecycle`): apply
  /// [trigger] in the candidate's current state. [guardHolds] states whether
  /// the transition's guard holds (omitted: taken to hold). The change is
  /// written to the candidate's audit trail with the transition's actions.
  /// Throws [InvalidTransitionError] when the lifecycle refuses it.
  ///
  /// This is the strict path. `confirmCandidate` is the one-call route for a
  /// caller that has already decided and records only its own `confirm` entry.
  Future<Candidate> transitionCandidate(
    String candidateId,
    String trigger, {
    bool? guardHolds,
    String? reason,
  }) async {
    final candidate = await _candidateStorage.getCandidate(candidateId);
    if (candidate == null) {
      throw ArgumentError('Candidate not found: $candidateId');
    }
    final from = stateName(candidate.status);
    final result =
        candidateLifecycle.transition(from, trigger, guardHolds: guardHolds);
    if (!result.moved) {
      throw InvalidTransitionError(
        entity: 'candidate',
        id: candidateId,
        from: from,
        trigger: trigger,
        refusal: result.refusal!,
      );
    }
    final to = result.next!;
    // Every state of the candidate lifecycle is a CandidateStatus.
    final status = statusFromState(CandidateStatus.values, to)!;
    // A candidate that is ready, confirmed or promoted has nothing left to
    // resolve (CA-1): its entity links are all confirmed, or it has none.
    final needsResolved = status == CandidateStatus.ready ||
        status == CandidateStatus.confirmed ||
        status == CandidateStatus.promoted;
    if (needsResolved &&
        candidate.links.any((l) => l.status != LinkStatus.confirmed)) {
      throw StateError(
          'Candidate $candidateId has entity links that are not confirmed; '
          'it cannot become ${status.name}');
    }
    final now = _clock.now();
    final updated = candidate.copyWith(
      status: status,
      updatedAt: now,
      resolutionState:
          needsResolved ? ResolutionState.resolved : candidate.resolutionState,
      auditTrail: [
        ...candidate.auditTrail,
        AuditEntry(
          timestamp: now,
          action: 'transition',
          changes: {
            'from': from,
            'to': to,
            'trigger': trigger,
            'actions': result.transition!.actions,
          },
          reason: reason,
        ),
      ],
    );
    await _candidateStorage.saveCandidate(updated);
    return updated;
  }

  Future<Candidate> _requireOpenCandidate(String candidateId) async {
    final candidate = await _candidateStorage.getCandidate(candidateId);
    if (candidate == null) {
      throw ArgumentError('Candidate not found: $candidateId');
    }
    if (candidate.status == CandidateStatus.confirmed ||
        candidate.status == CandidateStatus.rejected) {
      throw StateError(
        'Candidate $candidateId is ${candidate.status.name} and cannot change',
      );
    }
    return candidate;
  }

  // =========================================================================
  // Entity Operations
  // =========================================================================

  /// Get entity by ID.
  Future<Entity?> getEntity(String entityId) {
    return _entityStorage.getEntity(entityId);
  }

  /// Find entities by name.
  Future<List<Entity>> findEntitiesByName(String query) {
    return _entityStorage.findByName(query);
  }

  /// Entities at the other end of [entityId]'s relations, each once. With
  /// [confirmedOnly] only confirmed relations count. Without relation storage
  /// the entity storage answers.
  Future<List<Entity>> getRelatedEntities(
    String entityId, {
    bool confirmedOnly = false,
  }) async {
    final relations = _relationStorage;
    if (relations == null) return _entityStorage.getRelated(entityId);
    final ids = <String>{};
    for (final r in await relations.getRelationsForEntity(entityId)) {
      if (confirmedOnly && r.status != RelationStatus.confirmed) continue;
      ids.add(r.fromEntityId == entityId ? r.toEntityId : r.fromEntityId);
    }
    ids.remove(entityId);
    final found = <Entity>[];
    for (final id in ids) {
      final entity = await _entityStorage.getEntity(id);
      if (entity != null) found.add(entity);
    }
    return found;
  }

  /// The workspace entity named [name] (exact match on the normalised
  /// canonical name or an alias), created once when absent. New [aliases] join
  /// an existing entity.
  Future<Entity> resolveOrCreateEntity({
    required String workspaceId,
    required String name,
    String type = 'entity',
    List<String> aliases = const [],
    String? sourceCandidateId,
  }) async {
    if (name.trim().isEmpty) {
      throw ArgumentError.value(name, 'name', 'Entity name must not be blank');
    }
    final matches = (await findEntitiesByExactName(
      _entityStorage,
      name,
      workspaceId: workspaceId,
    ))
        .where((e) => e.status == EntityStatus.active)
        .toList();
    final now = _clock.now();
    if (matches.isEmpty) {
      final entity = Entity(
        entityId: _generateId('ent'),
        workspaceId: workspaceId,
        type: type,
        canonicalName: name.trim(),
        aliases: aliases,
        sourceCandidateIds: [
          if (sourceCandidateId != null) sourceCandidateId,
        ],
        createdAt: now,
        updatedAt: now,
      );
      await _entityStorage.saveEntity(entity);
      return entity;
    }
    final existing = matches.firstWhere(
      (e) => e.type == type,
      orElse: () => matches.first,
    );
    final known = {
      normalizeEntityName(existing.canonicalName),
      for (final a in existing.aliases) normalizeEntityName(a),
    };
    final added = [
      for (final a in aliases)
        if (known.add(normalizeEntityName(a))) a,
    ];
    if (added.isEmpty) return existing;
    final updated = existing.copyWith(
      aliases: [...existing.aliases, ...added],
      updatedAt: now,
    );
    await _entityStorage.saveEntity(updated);
    return updated;
  }

  /// Merge [absorbedId] into [survivingId]: its aliases, attributes and source
  /// candidates join the surviving entity, the absorbed entity becomes
  /// `merged`, and its facts and relations are re-pointed to the survivor.
  /// The change is atomic (NFR-REL-001): a second merge on either entity
  /// waits, a step that fails undoes the writes already made (entities, facts
  /// and relations restored), and with an `atomicRunner` it all runs in the
  /// host's transaction.
  Future<Entity> mergeEntities({
    required String survivingId,
    required String absorbedId,
  }) =>
      _atomic(['entity:$survivingId', 'entity:$absorbedId'],
          (undo) => _mergeEntities(survivingId, absorbedId, undo));

  Future<Entity> _mergeEntities(
    String survivingId,
    String absorbedId,
    _Undo undo,
  ) async {
    final surviving = await _entityStorage.getEntity(survivingId);
    final absorbed = await _entityStorage.getEntity(absorbedId);
    if (surviving == null) {
      throw StateError('Surviving entity not found: $survivingId');
    }
    if (absorbed == null) {
      throw StateError('Absorbed entity not found: $absorbedId');
    }
    if (survivingId == absorbedId) return surviving;

    final now = _clock.now();
    final aliases = <String>{
      ...surviving.aliases,
      absorbed.canonicalName,
      ...absorbed.aliases,
    }.toList();
    final updatedSurviving = surviving.copyWith(
      aliases: aliases,
      attributes: {...surviving.attributes, ...absorbed.attributes},
      sourceCandidateIds: [
        ...surviving.sourceCandidateIds,
        ...absorbed.sourceCandidateIds,
      ],
      updatedAt: now,
    );
    undo.add(() => _entityStorage.saveEntity(surviving));
    await _entityStorage.saveEntity(updatedSurviving);
    undo.add(() => _entityStorage.saveEntity(absorbed));
    await _entityStorage.saveEntity(
      absorbed.copyWith(status: EntityStatus.merged, updatedAt: now),
    );

    for (final fact in await _factStorage.getFactsForEntity(absorbedId)) {
      final refs = <String>[
        for (final id in fact.entityRefs) id == absorbedId ? survivingId : id,
      ].toSet().toList();
      undo.add(() => _factStorage.saveFact(fact));
      await _factStorage.saveFact(fact.copyWith(entityRefs: refs));
    }

    final relations = _relationStorage;
    if (relations != null) {
      for (final r in await relations.getRelationsForEntity(absorbedId)) {
        undo.add(() => relations.saveRelation(r));
        await relations.saveRelation(r.copyWith(
          fromEntityId:
              r.fromEntityId == absorbedId ? survivingId : r.fromEntityId,
          toEntityId: r.toEntityId == absorbedId ? survivingId : r.toEntityId,
          updatedAt: now,
        ));
      }
    }
    await _onEntitiesMerged?.call(absorbedId, survivingId);
    return updatedSurviving;
  }

  /// Confirm a proposed relation, recording who confirmed it and when in the
  /// relation attributes.
  Future<Relation> confirmRelation(
    String relationId, {
    String? confirmedBy,
  }) async {
    final relations = _relationStorage;
    if (relations == null) {
      throw StateError('Relation storage is not configured');
    }
    final relation = await relations.getRelation(relationId);
    if (relation == null) {
      throw StateError('Relation not found: $relationId');
    }
    final now = _clock.now();
    final confirmed = relation.copyWith(
      status: RelationStatus.confirmed,
      attributes: {
        ...relation.attributes,
        if (confirmedBy != null) 'confirmedBy': confirmedBy,
        'confirmedAt': now.toIso8601String(),
      },
      updatedAt: now,
    );
    await relations.saveRelation(confirmed);
    return confirmed;
  }

  // =========================================================================
  // Fact Operations
  // =========================================================================

  /// Get fact by ID.
  Future<Fact?> getFact(String factId) {
    return _factStorage.getFact(factId);
  }

  /// Query facts.
  Future<List<Fact>> queryFacts(FactQuery query) {
    return _factStorage.queryFacts(query);
  }

  /// How many of [terms] each fact of [workspaceId] has, from the fact store's
  /// term index ([FactTermIndex]); null when the store has none, in which
  /// case the caller analyses the facts itself.
  Future<Map<String, int>?> countSharedTerms(Set<String> terms,
      {String? workspaceId}) {
    final store = _factStorage;
    return store is FactTermIndex
        ? (store as FactTermIndex)
            .countSharedTerms(terms, workspaceId: workspaceId)
        : Future.value(null);
  }

  /// Ranked, read-only search of a workspace's facts: those whose search text
  /// shares at least one term with [query], best first (most shared terms,
  /// then newest recorded, then fact id), at most [limit]. Nothing is stored.
  /// [asOf] and retraction follow [queryFacts].
  Future<List<Fact>> searchFacts({
    required String workspaceId,
    required String query,
    int limit = 10,
    DateTime? asOf,
  }) async {
    final expander = _queryTermExpander;
    final raw = TextTerms.of(query);
    final terms = expander == null ? raw : expander(raw);
    if (terms.isEmpty || limit <= 0) return const [];
    final found = await _factStorage.queryFacts(
        FactQuery(workspaceId: workspaceId, anyTerms: terms, asOf: asOf));
    // The number of shared terms comes from the term index when the store has
    // one; otherwise the text of the facts the query returned is analysed.
    final counts = await countSharedTerms(terms, workspaceId: workspaceId);
    final scored = <(Fact, int)>[];
    for (final f in found) {
      final shared = counts != null
          ? (counts[f.factId] ?? 0)
          : terms.where(TextTerms.of(factSearchText(f)).contains).length;
      if (shared > 0) scored.add((f, shared));
    }
    scored.sort((a, b) {
      final byShared = b.$2.compareTo(a.$2);
      if (byShared != 0) return byShared;
      final byTime = b.$1.createdAt.compareTo(a.$1.createdAt);
      if (byTime != 0) return byTime;
      return a.$1.factId.compareTo(b.$1.factId);
    });
    return [for (final (f, _) in scored.take(limit)) f];
  }

  /// Move a fact along its lifecycle (`factLifecycle`). A fact stored as
  /// `confirmed` is read as `ACTIVE` and one stored as `reclassified` as
  /// `CORRECTED`. The change is appended to the fact's `stateHistory`. Throws
  /// [InvalidTransitionError] when the lifecycle refuses it.
  Future<Fact> transitionFact(
    String factId,
    String trigger, {
    bool? guardHolds,
    String? reason,
  }) async {
    final fact = await _factStorage.getFact(factId);
    if (fact == null) throw ArgumentError('Fact not found: $factId');
    final move = applyLifecycle(
      definition: factLifecycle,
      values: FactStatus.values,
      id: factId,
      current: fact.status,
      trigger: trigger,
      guardHolds: guardHolds,
    );
    final updated = fact.copyWith(
      status: move.status,
      metadata: withStateChange(
        fact.metadata,
        StateChange(
          from: move.from,
          to: move.to,
          trigger: trigger,
          at: _clock.now(),
          reason: reason,
        ),
      ),
    );
    await _factStorage.saveFact(updated);
    return updated;
  }

  /// Withdraw a fact without deleting it.
  ///
  /// The fact keeps its evidence and candidate links and stays visible to
  /// point-in-time queries before [at] (default: now). Retracting a fact that
  /// is already retracted returns it unchanged.
  Future<Fact> retractFact(
    String factId, {
    String? retractedBy,
    DateTime? at,
  }) async {
    final fact = await _factStorage.getFact(factId);
    if (fact == null) {
      throw ArgumentError('Fact not found: $factId');
    }
    if (fact.isRetracted) return fact;

    final retracted = fact.copyWith(
      retractedAt: at ?? _clock.now(),
      retractedBy: retractedBy,
    );
    await _factStorage.saveFact(retracted);
    return retracted;
  }

  /// Get facts for entity.
  Future<List<Fact>> getFactsForEntity(String entityId) {
    return _factStorage.getFactsForEntity(entityId);
  }

  // =========================================================================
  // Same statements, support and corrections
  // =========================================================================

  /// The open candidates of [candidate]'s workspace and object type that look
  /// like it (FR-GRAPH-001), most similar first, with their similarity. The
  /// judgement is the service's [CandidateMatcher]; [minimum] defaults to the
  /// 0.8 of the requirements. Finding is all this does: whether to merge them
  /// is for the caller (`mergeCandidates`).
  Future<List<SimilarCandidate>> findSimilarCandidates(
    Candidate candidate, {
    double minimum = 0.8,
  }) async {
    final found = <SimilarCandidate>[];
    for (final other in await _candidateStorage.queryCandidates(
      CandidateQuery(
        workspaceId: candidate.workspaceId,
        status: CandidateStatus.open,
      ),
    )) {
      if (other.candidateId == candidate.candidateId) continue;
      if (other.objectType != candidate.objectType) continue;
      final similarity = _candidateMatcher.similarity(candidate, other);
      if (similarity >= minimum) found.add(SimilarCandidate(other, similarity));
    }
    found.sort((a, b) => b.similarity.compareTo(a.similarity));
    return found;
  }

  /// Record that [evidenceId] supports the fact [factId] as well: a fact keeps
  /// every piece of evidence behind it, and this is the one way to add to that
  /// list after the fact exists. Nothing changes when it is already there.
  Future<Fact> addFactSupport(String factId, String evidenceId) async {
    final fact = await _factStorage.getFact(factId);
    if (fact == null) throw ArgumentError('Fact not found: $factId');
    if (fact.evidenceRefs.contains(evidenceId)) return fact;
    final supported =
        fact.copyWith(evidenceRefs: [...fact.evidenceRefs, evidenceId]);
    await _factStorage.saveFact(supported);
    return supported;
  }

  /// Record that [evidenceId] supports the open candidate [candidateId] as
  /// well, in its audit trail. Nothing changes when it is already there.
  Future<Candidate> addCandidateSupport(
    String candidateId,
    String evidenceId,
  ) async {
    final candidate = await _requireOpenCandidate(candidateId);
    if (candidate.evidenceIds.contains(evidenceId)) return candidate;
    final now = _clock.now();
    final supported = candidate.copyWith(
      evidenceIds: [...candidate.evidenceIds, evidenceId],
      updatedAt: now,
      auditTrail: [
        ...candidate.auditTrail,
        AuditEntry(
          timestamp: now,
          action: 'update',
          changes: {'evidenceId': evidenceId},
          reason: 'support added',
        ),
      ],
    );
    await _candidateStorage.saveCandidate(supported);
    return supported;
  }

  /// A new fact puts a current fact right: [newFactId] says it differently and
  /// points at [factId] (`supersedes`), which is withdrawn but stays in the
  /// history. Returns the new fact.
  Future<Fact> correctFact({
    required String factId,
    required String newFactId,
    String? correctedBy,
  }) =>
      _atomic(['fact:$factId', 'fact:$newFactId'], (undo) async {
        final old = await _factStorage.getFact(factId);
        if (old == null || old.isRetracted) {
          throw ArgumentError('No current fact $factId');
        }
        final fresh = await _factStorage.getFact(newFactId);
        if (fresh == null) {
          throw ArgumentError('Fact not found: $newFactId');
        }
        if (factId == newFactId) {
          throw ArgumentError('A fact cannot correct itself');
        }
        final corrected = fresh.copyWith(supersedes: factId);
        undo.add(() => _factStorage.saveFact(fresh));
        await _factStorage.saveFact(corrected);
        undo.add(() => _factStorage.saveFact(old));
        await retractFact(factId, retractedBy: correctedBy);
        return corrected;
      });

  /// Merge fragments and fields into an existing open candidate
  /// (`candidate.merge`): the fragments join its fragment and evidence
  /// references, [fields] set or replace fields (as a person's values), and the
  /// change is in its audit trail.
  Future<Candidate> addToCandidate(
    String candidateId, {
    List<Fragment> fragments = const [],
    Map<String, dynamic> fields = const {},
    String? reason,
  }) async {
    final candidate = await _requireOpenCandidate(candidateId);
    for (final f in fragments) {
      if (f.workspaceId != candidate.workspaceId) {
        throw StateError('XL-1: fragment ${f.fragmentId} belongs to workspace '
            '${f.workspaceId}, the candidate to ${candidate.workspaceId}');
      }
    }
    final merged = {...candidate.fields};
    for (final f in fragments) {
      f.fields.forEach((k, v) {
        merged.putIfAbsent(
            k,
            () => CandidateField(
                value: v,
                confidence: f.confidence,
                sourceFragmentId: f.fragmentId));
      });
    }
    fields.forEach((k, v) {
      merged[k] =
          CandidateField(value: v, confidence: 1.0, sourceFragmentId: 'manual');
    });
    final now = _clock.now();
    final updated = candidate.copyWith(
      fields: merged,
      fragmentIds: {
        ...candidate.fragmentIds,
        for (final f in fragments) f.fragmentId
      }.toList(),
      evidenceIds: {
        ...candidate.evidenceIds,
        for (final f in fragments) f.evidenceId
      }.toList(),
      confidence: _calculateConfidence(merged),
      updatedAt: now,
      auditTrail: [
        ...candidate.auditTrail,
        AuditEntry(
          timestamp: now,
          action: 'merge',
          sourceId: candidateId,
          changes: {
            'fragments': [for (final f in fragments) f.fragmentId],
            'fields': fields.keys.toList(),
            if (reason != null) 'reason': reason,
          },
        ),
      ],
    );
    await _candidateStorage.saveCandidate(updated);
    return updated;
  }

  /// Correct a fact by writing the corrected version (`fact.correct`): a new
  /// fact that is the old one with [corrections] applied to its payload (a
  /// `summary` correction replaces the summary), pointing at the old one with
  /// `supersedes`. The old fact becomes `reclassified` and is withdrawn; both
  /// share one `factClusterId`, the same real-world occurrence, so views use
  /// the latest of the cluster. Refuses a fact that does not exist, one that is
  /// archived ([ArchivedFactError]) and one that was already corrected
  /// ([FactAlreadySupersededError]).
  Future<({Fact newFact, Fact supersededFact})> applyFactCorrection(
    String factId,
    Map<String, dynamic> corrections, {
    String? reason,
    String? correctedBy,
  }) =>
      _atomic(
          ['fact:$factId'],
          (undo) => _applyFactCorrection(
              factId, corrections, reason, correctedBy, undo));

  Future<({Fact newFact, Fact supersededFact})> _applyFactCorrection(
    String factId,
    Map<String, dynamic> corrections,
    String? reason,
    String? correctedBy,
    _Undo undo,
  ) async {
    final old = await _factStorage.getFact(factId);
    if (old == null) throw ArgumentError('Fact not found: $factId');
    if (old.status == FactStatus.archived) throw ArchivedFactError(factId);
    if (old.status == FactStatus.reclassified || old.isRetracted) {
      throw FactAlreadySupersededError(factId);
    }
    final now = _clock.now();
    final cluster = old.factClusterId ?? _generateId('fc');
    final newId = _generateId('fact');
    final payload = {...old.payload};
    String? summary;
    corrections.forEach((k, v) {
      if (k == 'summary') {
        summary = '$v';
      } else {
        payload[k] = v;
      }
    });
    final fresh = Fact(
      factId: newId,
      workspaceId: old.workspaceId,
      factType: old.factType,
      summary: summary ?? old.summary,
      payload: payload,
      occurredAt: old.occurredAt,
      status: FactStatus.confirmed,
      candidateId: old.candidateId,
      evidenceRefs: old.evidenceRefs,
      entityRefs: old.entityRefs,
      createdAt: now,
      policyVersion: old.policyVersion,
      supersedes: factId,
      factClusterId: cluster,
      metadata: {
        ...old.metadata,
        'correction': {
          'of': factId,
          'fields': corrections.keys.toList(),
          if (reason != null) 'reason': reason,
          if (correctedBy != null) 'by': correctedBy,
        },
      },
      actor: correctedBy ?? old.actor,
    );
    undo.add(() => _factStorage.deleteFact(newId));
    await _factStorage.saveFact(fresh);
    final withdrawn = old.copyWith(
      status: FactStatus.reclassified,
      factClusterId: cluster,
      retractedAt: now,
      retractedBy: correctedBy,
    );
    undo.add(() => _factStorage.saveFact(old));
    await _factStorage.saveFact(withdrawn);
    return (newFact: fresh, supersededFact: withdrawn);
  }

  /// Add [newLinks] to an open candidate's entity links (FR-GRAPH-002), with
  /// the change in its audit trail. A link to an entity the candidate already
  /// has is skipped. Confirming the candidate then writes the fact with these
  /// entities in its `entityRefs`. How an entity was found (for example by
  /// `resolveOrCreateEntity`) is the caller's business.
  Future<Candidate> linkEntities(
    String candidateId,
    List<EntityLink> newLinks,
  ) async {
    final candidate = await _requireOpenCandidate(candidateId);
    final links = [...candidate.links];
    final linked = {for (final l in links) l.entityId};
    for (final link in newLinks) {
      if (linked.add(link.entityId)) links.add(link);
    }
    final now = _clock.now();
    final updated = candidate.copyWith(
      links: links,
      resolutionState: _resolutionOf(links),
      updatedAt: now,
      auditTrail: [
        ...candidate.auditTrail,
        AuditEntry(
          timestamp: now,
          action: 'update',
          changes: {'linkedEntityIds': links.map((l) => l.entityId).toList()},
          reason: 'entities linked',
        ),
      ],
    );
    await _candidateStorage.saveCandidate(updated);
    return updated;
  }

  // =========================================================================
  // View Operations
  // =========================================================================

  /// Compute a view.
  Future<View> computeView({
    required String workspaceId,
    required String viewType,
    required String title,
    required ViewPeriod period,
    required String scope,
    required String policyVersion,
    DateTime? asOf,
  }) async {
    final viewId = _generateId('view');
    final now = _clock.now();
    final at = asOf ?? now;

    // The workspace's facts for the period
    final facts = await _factStorage.queryFacts(FactQuery(
      workspaceId: workspaceId,
      fromDate: period.start,
      toDate: period.end,
      asOf: at,
    ));

    // The view type's own computer; any other type gets the basic counts.
    // The specification's view types (`expenseDaily`, `scheduleWeekly`, ...)
    // use the computer of their family.
    final computerKey = _computerKeyFor(viewType);
    final data = _viewComputers[computerKey]!(facts, scope);

    final view = View(
      viewId: viewId,
      workspaceId: workspaceId,
      viewType: viewType,
      title: title,
      period: period,
      scope: scope,
      metrics: data,
      sourceRefs: facts.map((f) => f.factId).toList(),
      policyVersion: policyVersion,
      computedAt: now,
      asOf: at,
      status: ViewStatus.current,
      computationMeta: ComputationMeta(
        durationMs: 0,
        eventsProcessed: facts.length,
        algorithm: computerKey,
      ),
    );

    await _viewStorage.saveView(view);
    return view;
  }

  /// Compute the view of [viewId] again as of its own `asOf` (what the system
  /// knew then) and compare its metrics: a view is reproducible when nothing
  /// changed the facts it was computed from since. Nothing is saved.
  Future<ViewReproduction> reproduceView(
    String viewId, {
    DateTime? asOf,
    String? policyVersion,
  }) async {
    final view = await _viewStorage.getView(viewId);
    if (view == null) throw ArgumentError('View not found: $viewId');
    final at = asOf ?? view.asOf;
    final facts = await _factStorage.queryFacts(FactQuery(
      workspaceId: view.workspaceId,
      fromDate: view.period.start,
      toDate: view.period.end,
      asOf: at,
    ));
    final ids = [for (final f in facts) f.factId]..sort();
    final inputHash = sha256
        .convert(utf8.encode(jsonEncode([ids, at.toUtc().toIso8601String()])))
        .toString();
    final key = _computerKeyFor(view.viewType);
    final metrics = _viewComputers[key]!(facts, view.scope);
    String enc(Object? v) => jsonEncode(v, toEncodable: (o) => o.toString());
    final same =
        enc(_canonicalMap(metrics)) == enc(_canonicalMap(view.metrics)) &&
            facts.length == view.sourceRefs.length;
    return ViewReproduction(
      identical: same,
      view: view,
      recomputed: metrics,
      factCount: facts.length,
      asOf: at,
      policyVersion: policyVersion ?? view.policyVersion ?? '1.0.0',
      inputHash: inputHash,
    );
  }

  /// The view computer for a view type: its own, else the one of its family
  /// (`expenseDaily` uses `expense`), else the basic counts.
  String _computerKeyFor(String viewType) => _viewComputers
          .containsKey(viewType)
      ? viewType
      : viewType.startsWith('expense') && _viewComputers.containsKey('expense')
          ? 'expense'
          : viewType.startsWith('schedule') &&
                  _viewComputers.containsKey('schedule')
              ? 'schedule'
              : 'basic';

  static Object? _canonicalMap(Object? v) {
    if (v is Map) {
      final keys = v.keys.map((k) => '$k').toList()..sort();
      return {for (final k in keys) k: _canonicalMap(v[k])};
    }
    if (v is List) return [for (final e in v) _canonicalMap(e)];
    return v;
  }

  /// Get view by ID.
  Future<View?> getView(String viewId) {
    return _viewStorage.getView(viewId);
  }

  /// Query views.
  Future<List<View>> queryViews(ViewQuery query) {
    return _viewStorage.queryViews(query);
  }

  // =========================================================================
  // Private Methods
  // =========================================================================

  /// Run [body] alone on [candidateIds] (calls on the same candidate wait), inside
  /// the host's transaction when there is one. If it throws, the writes it
  /// registered with `undo` are reverted, newest first, and the error is
  /// rethrown.
  Future<T> _atomic<T>(
    List<String> candidateIds,
    Future<T> Function(_Undo undo) body,
  ) async {
    final keys = candidateIds.toSet().toList()..sort();
    final held = <String, Completer<void>>{};
    for (final key in keys) {
      while (_candidateLocks.containsKey(key)) {
        await _candidateLocks[key];
      }
      final done = Completer<void>();
      _candidateLocks[key] = done.future;
      held[key] = done;
    }
    try {
      final undo = _Undo();
      Future<T> run() async {
        try {
          return await body(undo);
        } catch (_) {
          await undo.revert();
          rethrow;
        }
      }

      final runner = _atomicRunner;
      return runner == null ? await run() : await runner<T>(run);
    } finally {
      for (final key in keys) {
        _candidateLocks.remove(key);
        held[key]!.complete();
      }
    }
  }

  Future<String> _createFactFromCandidate(
    Candidate candidate,
    String? policyVersion,
    String? actor,
    List<String> entityRefs,
    String factId,
  ) async {
    final now = _clock.now();

    // Build summary from fields
    final summary =
        _buildSummaryFromFields(candidate.objectType, candidate.fields);

    final fact = Fact(
      factId: factId,
      workspaceId: candidate.workspaceId,
      factType: candidate.objectType,
      summary: summary,
      payload: _fieldsToData(candidate.fields),
      occurredAt: now,
      status: FactStatus.confirmed,
      candidateId: candidate.candidateId,
      evidenceRefs: candidate.evidenceIds,
      entityRefs: entityRefs,
      createdAt: now,
      policyVersion: policyVersion,
      actor: actor,
    );

    await _factStorage.saveFact(fact);
    return factId;
  }

  Future<String?> _resolveEntity(Candidate candidate) async {
    if (_entityResolver == null) return null;

    // Try to find entity reference in fields
    final nameField = candidate.fields['name'] ?? candidate.fields['entity'];
    if (nameField == null) return null;

    final input = EntityResolutionInput(
      name: nameField.value.toString(),
      typeHint: candidate.objectType,
      workspaceId: candidate.workspaceId,
    );

    final result = await _entityResolver!.resolve(input);

    if (result.entityId != null) {
      // The candidate was confirmed with this name for this entity, so the name
      // is an alias of it (a no-op when the entity already answers to it).
      await _aliasLearning?.learn(
          result.entityId!, input.name, AliasSource.userConfirmed);
      return result.entityId;
    }

    if (result.shouldCreate) {
      return await _createEntity(candidate);
    }

    return null;
  }

  Future<String> _createEntity(Candidate candidate) async {
    final entityId = _generateId('ent');
    final now = _clock.now();

    final nameField = candidate.fields['name'] ?? candidate.fields['entity'];
    final name = nameField?.value?.toString() ?? 'Unknown';

    final entity = Entity(
      entityId: entityId,
      workspaceId: candidate.workspaceId,
      type: candidate.objectType,
      canonicalName: name,
      sourceCandidateIds: [candidate.candidateId],
      createdAt: now,
      updatedAt: now,
    );

    await _entityStorage.saveEntity(entity);
    return entityId;
  }

  String _buildSummaryFromFields(
      String objectType, Map<String, CandidateField> fields) {
    final parts = <String>[objectType];
    if (fields.containsKey('name')) {
      parts.add(fields['name']!.value.toString());
    }
    if (fields.containsKey('amount')) {
      parts.add(fields['amount']!.value.toString());
    }
    return parts.join(': ');
  }

  Map<String, dynamic> _fieldsToData(Map<String, CandidateField> fields) {
    return fields.map((key, field) => MapEntry(key, field.value));
  }

  List<String> _evidenceIdsOf(List<Fragment> fragments) => [
        for (final id in {for (final f in fragments) f.evidenceId}) id,
      ];

  /// `unresolved` without links, `resolved` when every link is confirmed,
  /// else `partial`.
  ResolutionState _resolutionOf(List<EntityLink> links) {
    if (links.isEmpty) return ResolutionState.unresolved;
    return links.every((l) => l.status == LinkStatus.confirmed)
        ? ResolutionState.resolved
        : ResolutionState.partial;
  }

  void _requireMinimumFields(Candidate candidate) {
    // An object type may be written camelCase (`actionItem`) or snake_case.
    final snake = candidate.objectType.replaceAllMapped(
        RegExp(r'[A-Z]'), (m) => '_${m.group(0)!.toLowerCase()}');
    final required =
        _minimumFields[candidate.objectType] ?? _minimumFields[snake];
    if (required == null) return;
    // A requirement `a|b` is met by either field.
    final missing = [
      for (final key in required)
        if (!key.split('|').any((k) => _hasValue(candidate.fields[k]?.value)))
          key,
    ];
    if (missing.isNotEmpty) {
      throw CandidateIncompleteError(
        candidate.candidateId,
        candidate.objectType,
        missing,
      );
    }
  }

  bool _hasValue(Object? v) => v != null && !(v is String && v.trim().isEmpty);

  /// An incoming field replaces the held one when none is held, the held value
  /// is blank, or the incoming confidence is higher (the earlier value stays on
  /// a tie).
  bool _supersedesField(CandidateField? held, CandidateField incoming) =>
      held == null ||
      !_hasValue(held.value) ||
      incoming.confidence > held.confidence;

  double _calculateConfidence(Map<String, CandidateField> fields) {
    if (fields.isEmpty) return 0.0;
    return fields.values.fold(0.0, (sum, f) => sum + f.confidence) /
        fields.length;
  }

  String _generateId(String prefix) => _ids.generate(prefix);
}

/// An open candidate that looks like another, and how much.
class SimilarCandidate {
  const SimilarCandidate(this.candidate, this.similarity);

  final Candidate candidate;

  /// 0.0 .. 1.0.
  final double similarity;
}

/// A candidate cannot be confirmed because it lacks fields its object type
/// requires (FR-GRAPH-003).
/// The fact was already corrected by another fact.
class FactAlreadySupersededError extends StateError {
  FactAlreadySupersededError(this.factId)
      : super('Fact $factId was already corrected');
  final String factId;
}

/// An archived fact cannot be corrected.
class ArchivedFactError extends StateError {
  ArchivedFactError(this.factId)
      : super('Fact $factId is archived and cannot be corrected');
  final String factId;
}

class CandidateIncompleteError extends StateError {
  CandidateIncompleteError(this.candidateId, this.objectType, this.missing)
      : super(
          'Candidate $candidateId ($objectType) lacks required fields: '
          '${missing.join(', ')}',
        );

  final String candidateId;
  final String objectType;
  final List<String> missing;
}

/// Result of confirming a candidate.
class ConfirmationResult {
  /// Candidate ID.
  final String candidateId;

  /// Created fact ID.
  final String? factId;

  /// Resolved/created entity ID.
  final String? entityId;

  const ConfirmationResult({
    required this.candidateId,
    this.factId,
    this.entityId,
  });
}

/// Runs [body] inside a transaction of the host's storage: everything it writes
/// commits together or not at all. Supplied by a host whose storage has
/// transactions (a SQL or Firestore adapter).
typedef AtomicRunner = Future<T> Function<T>(Future<T> Function() body);

/// The undo steps of a multi-step change, reverted newest first.
class _Undo {
  final List<Future<void> Function()> _steps = [];

  void add(Future<void> Function() step) => _steps.add(step);

  Future<void> revert() async {
    for (final step in _steps.reversed) {
      try {
        await step();
      } catch (_) {
        // A step that cannot be undone must not hide the error that caused it.
      }
    }
  }
}

/// The outcome of [FactGraphService.reproduceView].
class ViewReproduction {
  const ViewReproduction({
    required this.identical,
    required this.view,
    required this.recomputed,
    required this.factCount,
    required this.asOf,
    required this.policyVersion,
    required this.inputHash,
  });

  final bool identical;
  final View view;
  final Map<String, dynamic> recomputed;
  final int factCount;
  final DateTime asOf;
  final String policyVersion;

  /// Hash of the fact ids the view was computed from and the instant.
  final String inputHash;
}
