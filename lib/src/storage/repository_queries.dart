/// The lookups of the storage contract's repositories (spec 05 §3) as
/// extensions on the engine's storage ports, so a caller can ask in the
/// specification's words whatever adapter is behind the port.
///
/// Each is built from the port's own `get` / `query` methods and a filter
/// here, so an adapter implements the small port and gets all of them. An
/// adapter with an index for one of them can still answer it faster by
/// offering its own method. Methods that scan take the [workspaceId] to scan.
library;

import '../domain/entities/artifact.dart';
import '../domain/entities/candidate.dart';
import '../domain/entities/claim.dart';
import '../domain/entities/classification.dart';
import '../domain/entities/entity.dart';
import '../domain/entities/evaluation_run.dart';
import '../domain/entities/evidence.dart';
import '../domain/entities/fact.dart';
import '../domain/entities/automation.dart';
import '../domain/entities/context_bundle.dart';
import '../domain/entities/fact_cluster.dart';
import '../domain/entities/fragment.dart';
import '../domain/entities/run.dart';
import '../domain/entities/view.dart';
import '../domain/entities/fact_policy.dart';
import '../domain/entities/pattern.dart';
import '../domain/entities/relation.dart';
import '../domain/entities/rubric.dart';
import '../domain/entities/skill.dart';
import '../domain/entities/summary_node.dart';
import '../graph/fact_edge.dart';
import '../ports/edge_storage_port.dart';
import '../ports/storage_port.dart';
import '../services/text_terms.dart';

/// `AggregateFunction` of the contract: a metric over a payload field.
enum AggregateType { sum, count, avg, min, max }

class AggregateMetric {
  const AggregateMetric(
      {required this.field, required this.type, required this.alias});
  final String field, alias;
  final AggregateType type;
}

extension EvidenceRepositoryQueries on EvidenceStoragePort {
  Future<Evidence?> findByContentHash(
      String workspaceId, String contentHash) async {
    for (final e
        in await queryEvidence(EvidenceQuery(workspaceId: workspaceId))) {
      if (e.contentHash == contentHash) return e;
    }
    return null;
  }

  /// Evidence whose content shares terms with [query] (best match first).
  Future<List<Evidence>> search(String workspaceId, String query,
      {EvidenceSourceType? sourceType, int limit = 20}) async {
    final terms = TextTerms.of(query);
    final scored = <(Evidence, double)>[];
    for (final e in await queryEvidence(
        EvidenceQuery(workspaceId: workspaceId, sourceType: sourceType))) {
      final s = TextTerms.overlap(terms, TextTerms.of(e.content));
      if (s > 0) scored.add((e, s));
    }
    scored.sort((a, b) => b.$2.compareTo(a.$2));
    return [for (final x in scored.take(limit)) x.$1];
  }

  Future<int> countByFilter(String workspaceId,
          {EvidenceSourceType? sourceType,
          DateTime? startDate,
          DateTime? endDate}) async =>
      (await queryEvidence(EvidenceQuery(
              workspaceId: workspaceId,
              sourceType: sourceType,
              fromDate: startDate,
              toDate: endDate)))
          .length;
}

extension FragmentRepositoryQueries on EvidenceStoragePort {
  Future<List<Fragment>> findByEvidenceId(String evidenceId) =>
      getFragments(evidenceId);

  Future<List<Fragment>> queryFragments(String workspaceId,
      {String? evidenceId,
      FragmentStatus? status,
      ExtractorType? extractor,
      double? minConfidence}) async {
    final out = <Fragment>[];
    final evidence = evidenceId != null
        ? [
            if (await getEvidence(evidenceId) != null)
              (await getEvidence(evidenceId))!
          ]
        : await queryEvidence(EvidenceQuery(workspaceId: workspaceId));
    for (final e in evidence) {
      for (final f in await getFragments(e.evidenceId)) {
        if ((status == null || f.status == status) &&
            (extractor == null || f.extractor == extractor) &&
            (minConfidence == null || f.confidence >= minConfidence)) {
          out.add(f);
        }
      }
    }
    return out;
  }

  Future<List<Fragment>> createBatch(List<Fragment> fragments) async {
    await saveFragments(fragments);
    return fragments;
  }

  Future<Fragment> updateFragmentStatus(
      String evidenceId, String fragmentId, FragmentStatus status) async {
    final all = await getFragments(evidenceId);
    final f = all.firstWhere((x) => x.fragmentId == fragmentId,
        orElse: () => throw ArgumentError('Fragment not found: $fragmentId'));
    final updated = f.copyWith(status: status);
    await saveFragments([updated]);
    return updated;
  }
}

extension CandidateRepositoryQueries on CandidateStoragePort {
  Future<List<Candidate>> findByEntityLink(
          String workspaceId, String entityId) async =>
      [
        for (final c
            in await queryCandidates(CandidateQuery(workspaceId: workspaceId)))
          if (c.links.any((l) => l.entityId == entityId)) c,
      ];

  Future<List<Candidate>> findReady(String workspaceId,
          {int limit = 50}) async =>
      (await queryCandidates(CandidateQuery(
              workspaceId: workspaceId, status: CandidateStatus.ready)))
          .take(limit)
          .toList();

  Future<List<Candidate>> findUnresolved(String workspaceId,
          {int limit = 50}) async =>
      [
        for (final c
            in await queryCandidates(CandidateQuery(workspaceId: workspaceId)))
          if (c.resolutionState == ResolutionState.unresolved) c,
      ].take(limit).toList();

  Future<Candidate> updateStatus(
      String candidateId, CandidateStatus status) async {
    final c = await getCandidate(candidateId);
    if (c == null) throw ArgumentError('Candidate not found: $candidateId');
    final u = c.copyWith(status: status);
    await saveCandidate(u);
    return u;
  }

  Future<Candidate> addAuditEntry(String candidateId, AuditEntry entry) async {
    final c = await getCandidate(candidateId);
    if (c == null) throw ArgumentError('Candidate not found: $candidateId');
    final u = c.copyWith(auditTrail: [...c.auditTrail, entry]);
    await saveCandidate(u);
    return u;
  }

  Future<Candidate> mergeFields(
      String candidateId, Map<String, dynamic> fields, AuditEntry entry) async {
    final c = await getCandidate(candidateId);
    if (c == null) throw ArgumentError('Candidate not found: $candidateId');
    final merged = {
      ...c.fields,
      for (final e in fields.entries)
        e.key: CandidateField(
            value: e.value, confidence: 1.0, sourceFragmentId: 'manual'),
    };
    final u = c.copyWith(
        fields: merged,
        auditTrail: [...c.auditTrail, entry],
        updatedAt: entry.timestamp);
    await saveCandidate(u);
    return u;
  }
}

extension EntityRepositoryQueries on EntityStoragePort {
  Future<List<Entity>> searchEntities(String query,
          {String? type, int limit = 10}) async =>
      [
        for (final e in await findByName(query))
          if (type == null || e.type == type) e,
      ].take(limit).toList();

  Future<Entity?> findByCanonicalName(String workspaceId, String name,
      {String? type}) async {
    final n = normalizeEntityName(name);
    for (final e
        in await queryEntities(EntityQuery(workspaceId: workspaceId))) {
      if (normalizeEntityName(e.canonicalName) == n &&
          (type == null || e.type == type)) return e;
    }
    return null;
  }

  Future<List<Entity>> findByAlias(String workspaceId, String alias) async {
    final n = normalizeEntityName(alias);
    return [
      for (final e
          in await queryEntities(EntityQuery(workspaceId: workspaceId)))
        if (e.aliases.any((a) => normalizeEntityName(a) == n)) e,
    ];
  }

  Future<List<Entity>> queryByType(String workspaceId, String type,
          {int limit = 50, int offset = 0}) async =>
      [
        for (final e
            in await queryEntities(EntityQuery(workspaceId: workspaceId)))
          if (e.type == type) e,
      ].skip(offset).take(limit).toList();

  Future<Entity> addAlias(String entityId, String alias) async {
    final e = await getEntity(entityId);
    if (e == null) throw ArgumentError('Entity not found: $entityId');
    if (e.aliases.contains(alias)) return e;
    final u =
        e.copyWith(aliases: [...e.aliases, alias], updatedAt: DateTime.now());
    await saveEntity(u);
    return u;
  }
}

extension RelationRepositoryQueries on RelationStoragePort {
  Future<List<Relation>> findFromEntity(String entityId,
          {String? relationType}) async =>
      [
        for (final r in await getRelationsForEntity(entityId))
          if (r.fromEntityId == entityId &&
              (relationType == null || r.relationType == relationType))
            r,
      ];

  Future<List<Relation>> findToEntity(String entityId,
          {String? relationType}) async =>
      [
        for (final r in await getRelationsForEntity(entityId))
          if (r.toEntityId == entityId &&
              (relationType == null || r.relationType == relationType))
            r,
      ];

  Future<List<Relation>> findBetween(String fromId, String toId) async => [
        for (final r in await getRelationsForEntity(fromId))
          if (r.fromEntityId == fromId && r.toEntityId == toId) r,
      ];

  Future<Relation> updateRelationStatus(
      String relationId, RelationStatus status) async {
    final r = await getRelation(relationId);
    if (r == null) throw ArgumentError('Relation not found: $relationId');
    final u = r.copyWith(status: status, updatedAt: DateTime.now());
    await saveRelation(u);
    return u;
  }
}

extension FactRepositoryQueries on FactStoragePort {
  Future<List<Fact>> findByEntityRef(String entityId) =>
      getFactsForEntity(entityId);

  Future<List<Fact>> findByEvidenceRef(
          String workspaceId, String evidenceId) async =>
      [
        for (final f in await queryFacts(FactQuery(workspaceId: workspaceId)))
          if (f.evidenceRefs.contains(evidenceId)) f,
      ];

  Future<Fact?> findSuperseding(String workspaceId, String factId) async {
    for (final f in await queryFacts(FactQuery(workspaceId: workspaceId))) {
      if (f.supersedes == factId) return f;
    }
    return null;
  }

  /// Facts of a type in a period grouped by payload fields, with metrics over
  /// payload fields. Keys of the result are the group values joined by `|`.
  Future<Map<String, dynamic>> aggregate(
    String workspaceId, {
    required String factType,
    required DateTime startDate,
    required DateTime endDate,
    required List<String> groupBy,
    required List<AggregateMetric> metrics,
  }) async {
    final groups = <String, List<Fact>>{};
    for (final f in await queryFacts(FactQuery(
        workspaceId: workspaceId,
        factType: factType,
        fromDate: startDate,
        toDate: endDate))) {
      final key = [for (final g in groupBy) '${f.payload[g]}'].join('|');
      (groups[key] ??= []).add(f);
    }
    return {
      for (final e in groups.entries)
        e.key: {
          for (final m in metrics)
            m.alias: () {
              final vals = [
                for (final f in e.value)
                  if (f.payload[m.field] is num)
                    (f.payload[m.field] as num).toDouble(),
              ];
              switch (m.type) {
                case AggregateType.count:
                  return e.value.length;
                case AggregateType.sum:
                  return vals.fold<double>(0, (a, b) => a + b);
                case AggregateType.avg:
                  return vals.isEmpty
                      ? 0.0
                      : vals.reduce((a, b) => a + b) / vals.length;
                case AggregateType.min:
                  return vals.isEmpty
                      ? null
                      : vals.reduce((a, b) => a < b ? a : b);
                case AggregateType.max:
                  return vals.isEmpty
                      ? null
                      : vals.reduce((a, b) => a > b ? a : b);
              }
            }(),
        },
    };
  }
}

extension ClassificationRepositoryQueries on ClassificationStoragePort {
  Future<List<Classification>> findByTarget(
          String targetType, String targetId) =>
      getClassificationsForTarget(targetType, targetId);

  Future<List<Classification>> findByTaxonomy(
          String workspaceId, String taxonomyId,
          {ClassificationStatus? status, int limit = 50}) async =>
      [
        for (final c in await queryClassifications(
            ClassificationQuery(workspaceId: workspaceId)))
          if (c.taxonomyId == taxonomyId &&
              (status == null || c.status == status))
            c,
      ].take(limit).toList();

  Future<Classification> updateClassificationStatus(
      String id, ClassificationStatus status) async {
    final c = await getClassification(id);
    if (c == null) throw ArgumentError('Classification not found: $id');
    final u = c.copyWith(status: status, updatedAt: DateTime.now());
    await saveClassification(u);
    return u;
  }
}

extension PolicyRepositoryQueries on PolicyStoragePort {
  Future<FactPolicy?> findActive(PolicyType type, String scope) =>
      getActivePolicyForScope(scope, type);
  Future<FactPolicy?> findByVersion(String policyId, String version) =>
      getPolicyVersion(policyId, version);
  Future<List<FactPolicy>> listVersions(String policyId) =>
      queryPolicies(PolicyQuery(policyId: policyId));
}

extension ViewRepositoryQueries on ViewStoragePort {
  Future<View?> find(String workspaceId,
      {required String viewType,
      required ViewPeriod period,
      required DateTime asOf,
      String? scope}) async {
    for (final v in await queryViews(ViewQuery(
        workspaceId: workspaceId, viewType: viewType, scope: scope))) {
      if (v.period.start == period.start &&
          v.period.end == period.end &&
          v.asOf == asOf) return v;
    }
    return null;
  }

  Future<View> findOrCreate(String workspaceId,
      {required String viewType,
      required ViewPeriod period,
      required DateTime asOf,
      String? scope,
      required Future<View> Function() createFn}) async {
    final found = await find(workspaceId,
        viewType: viewType, period: period, asOf: asOf, scope: scope);
    if (found != null) return found;
    final made = await createFn();
    await saveView(made);
    return made;
  }

  Future<int> deleteOlderThan(String workspaceId, DateTime threshold) async {
    var n = 0;
    for (final v in await queryViews(ViewQuery(workspaceId: workspaceId))) {
      if (v.computedAt.isBefore(threshold)) {
        await deleteView(v.viewId);
        n++;
      }
    }
    return n;
  }
}

extension AutomationRepositoryQueries on AutomationStoragePort {
  Future<List<Automation>> findEnabled() => getEnabledAutomations();

  Future<List<Automation>> findDue(DateTime asOf) async => [
        for (final a in await getEnabledAutomations())
          if (a.nextRunAt != null && !a.nextRunAt!.isAfter(asOf)) a,
      ];

  Future<Automation> setEnabled(String jobId, bool enabled) async {
    final a = await getAutomation(jobId);
    if (a == null) throw ArgumentError('Automation not found: $jobId');
    final u = a.copyWith(enabled: enabled, updatedAt: DateTime.now());
    await saveAutomation(u);
    return u;
  }
}

extension RunRepositoryQueries on RunStoragePort {
  Future<List<Run>> findByJobId(String jobId, {int limit = 20}) async =>
      ((await getRunsForAutomation(jobId))
            ..sort((a, b) => b.startedAt.compareTo(a.startedAt)))
          .take(limit)
          .toList();

  Future<Run?> findLatest(String jobId) async {
    final runs = await findByJobId(jobId, limit: 1);
    return runs.isEmpty ? null : runs.first;
  }

  Future<List<Run>> findByStatus(String workspaceId, RunStatus status,
          {int limit = 50}) async =>
      [
        for (final r in await queryRuns(RunQuery(workspaceId: workspaceId)))
          if (r.status == status) r,
      ].take(limit).toList();
}

extension FactClusterRepositoryQueries on FactClusterStoragePort {
  Future<FactCluster?> findByMemberFact(String factId) =>
      getClusterForFact(factId);

  Future<List<FactCluster>> findByFactType(String workspaceId, String factType,
          {FactClusterStatus? status, int limit = 50}) async =>
      [
        for (final c in await queryFactClusters(
            FactClusterQuery(workspaceId: workspaceId)))
          if (c.factType == factType && (status == null || c.status == status))
            c,
      ].take(limit).toList();
}

extension ArtifactRepositoryQueries on ArtifactStoragePort {
  Future<List<Artifact>> findByType(String workspaceId, ArtifactType type,
          {int limit = 50}) async =>
      [
        for (final a
            in await queryArtifacts(ArtifactQuery(workspaceId: workspaceId)))
          if (a.type == type) a,
      ].take(limit).toList();

  Future<List<Artifact>> findByContext(String workspaceId,
          {String? policyVersion,
          DateTime? asOf,
          String? queryHash,
          int limit = 50}) async =>
      [
        for (final a
            in await queryArtifacts(ArtifactQuery(workspaceId: workspaceId)))
          if ((policyVersion == null ||
                  a.context.policyVersion == policyVersion) &&
              (asOf == null || a.context.asOf == asOf) &&
              (queryHash == null || a.context.queryHash == queryHash))
            a,
      ].take(limit).toList();

  Future<List<Artifact>> findExpired(String workspaceId, DateTime now) async =>
      [
        for (final a
            in await queryArtifacts(ArtifactQuery(workspaceId: workspaceId)))
          if (a.expiresAt != null && !a.expiresAt!.isAfter(now)) a,
      ];

  Future<int> deleteMany(List<String> artifactIds) async {
    for (final id in artifactIds) {
      await deleteArtifact(id);
    }
    return artifactIds.length;
  }

  Future<int> deleteExpired(String workspaceId, DateTime now) async =>
      deleteMany(
          [for (final a in await findExpired(workspaceId, now)) a.artifactId]);

  Future<Map<ArtifactType, int>> getStorageSizeByType(
      String workspaceId) async {
    final out = <ArtifactType, int>{};
    for (final a
        in await queryArtifacts(ArtifactQuery(workspaceId: workspaceId))) {
      out[a.type] = (out[a.type] ?? 0) + a.sizeBytes;
    }
    return out;
  }
}

extension ContextRepositoryQueries on ContextStoragePort {
  Future<List<SummaryNode>> findByScope(String workspaceId,
          {required String scopeType,
          String? entityId,
          SummaryStatus? status,
          int limit = 50}) async =>
      [
        for (final n in await querySummaryNodes(
            SummaryNodeQuery(workspaceId: workspaceId, scopeType: scopeType)))
          if ((entityId == null || n.scope.entityId == entityId) &&
              (status == null || n.status == status))
            n,
      ].take(limit).toList();

  Future<List<SummaryNode>> findCoveringFacts(
          String workspaceId, List<String> factIds) async =>
      [
        for (final n in await querySummaryNodes(
            SummaryNodeQuery(workspaceId: workspaceId)))
          if (n.coversFactIds.any(factIds.contains)) n,
      ];

  Future<List<SummaryNode>> findStale(String workspaceId,
          {int limit = 100}) async =>
      (await querySummaryNodes(SummaryNodeQuery(
              workspaceId: workspaceId, status: SummaryStatus.stale)))
          .take(limit)
          .toList();

  Future<SummaryNode?> findActive(String workspaceId,
      {required String scopeType, String? entityId}) async {
    final list = await findByScope(workspaceId,
        scopeType: scopeType, entityId: entityId, status: SummaryStatus.active);
    list.sort((a, b) => b.asOf.compareTo(a.asOf));
    return list.isEmpty ? null : list.first;
  }

  Future<List<SummaryNode>> getSupersedesChain(String summaryId) async {
    final out = <SummaryNode>[];
    var cur = await getSummaryNode(summaryId);
    final seen = <String>{};
    while (cur != null && seen.add(cur.summaryId)) {
      out.add(cur);
      final prev = cur.supersedes;
      cur = prev == null ? null : await getSummaryNode(prev);
    }
    return out;
  }

  Future<List<VerifiableClaim>> findClaimsByStatus(
          String workspaceId, ClaimStatus status,
          {int limit = 50, int offset = 0}) async =>
      [
        for (final c in await queryClaims(ClaimQuery(workspaceId: workspaceId)))
          if (c.verificationStatus == status) c,
      ].skip(offset).take(limit).toList();

  Future<List<VerifiableClaim>> findClaimsBySource(
          String workspaceId, String sourceId,
          {int limit = 50}) async =>
      [
        for (final c in await queryClaims(ClaimQuery(workspaceId: workspaceId)))
          if (c.responseId == sourceId) c,
      ].take(limit).toList();

  Future<List<InternalContextBundle>> findRecentBundles(String workspaceId,
          {int limit = 20}) async =>
      ((await queryContextBundles(ContextBundleQuery(workspaceId: workspaceId)))
            ..sort((a, b) => b.createdAt.compareTo(a.createdAt)))
          .take(limit)
          .toList();
}

extension SkillOpsRepositoryQueries on SkillOpsStoragePort {
  Future<List<Pattern>> findPatternsByScope(
          String workspaceId, PatternScope scope,
          {PatternStatus? status,
          double? minConfidence,
          int limit = 50}) async =>
      [
        for (final p
            in await queryPatterns(PatternQuery(workspaceId: workspaceId)))
          if (p.scope == scope &&
              (status == null || p.status == status) &&
              (minConfidence == null || p.confidence >= minConfidence))
            p,
      ].take(limit).toList();

  Future<List<Pattern>> findBySupportingFacts(
          String workspaceId, List<String> factIds) async =>
      [
        for (final p
            in await queryPatterns(PatternQuery(workspaceId: workspaceId)))
          if (p.supportingFactIds.any(factIds.contains)) p,
      ];

  Future<List<Pattern>> findMatchingFeatures(
          String workspaceId, Map<String, dynamic> features,
          {PatternScope? scope, int limit = 10}) async =>
      [
        for (final p
            in await queryPatterns(PatternQuery(workspaceId: workspaceId)))
          if ((scope == null || p.scope == scope) &&
              features.entries
                  .every((e) => '${p.features[e.key]}' == '${e.value}'))
            p,
      ].take(limit).toList();

  Future<Pattern> updatePatternConfidence(
      String patternId, double confidence, DateTime observedAt) async {
    final p = await getPattern(patternId);
    if (p == null) throw ArgumentError('Pattern not found: $patternId');
    final u = p.copyWith(
        confidence: confidence,
        lastObservedAt: observedAt,
        updatedAt: observedAt);
    await savePattern(u);
    return u;
  }

  Future<Pattern> addSupportingFact(String patternId, String factId) async {
    final p = await getPattern(patternId);
    if (p == null) throw ArgumentError('Pattern not found: $patternId');
    if (p.supportingFactIds.contains(factId)) return p;
    final u = p.copyWith(supportingFactIds: [...p.supportingFactIds, factId]);
    await savePattern(u);
    return u;
  }

  Future<List<Pattern>> findDeprecated(String workspaceId,
      {Duration? olderThan, DateTime? now, int limit = 100}) async {
    final at = now ?? DateTime.now();
    return [
      for (final p
          in await queryPatterns(PatternQuery(workspaceId: workspaceId)))
        if (p.status == PatternStatus.deprecated &&
            (olderThan == null || at.difference(p.updatedAt) >= olderThan))
          p,
    ].take(limit).toList();
  }

  Future<List<Skill>> findSkillsByApplicability(
          String workspaceId, String context,
          {SkillStatus? status, int limit = 20}) async =>
      [
        for (final s in await querySkills(SkillQuery(workspaceId: workspaceId)))
          if (s.applicability.contains(context) &&
              (status == null || s.status == status))
            s,
      ].take(limit).toList();

  Future<Skill?> findSkillByNameAndVersion(
      String workspaceId, String name, String version) async {
    for (final s in await querySkills(SkillQuery(workspaceId: workspaceId))) {
      if (s.name == name && s.version == version) return s;
    }
    return null;
  }

  Future<List<Skill>> listSkillVersions(
          String workspaceId, String name) async =>
      [
        for (final s in await querySkills(SkillQuery(workspaceId: workspaceId)))
          if (s.name == name) s,
      ];

  Future<Skill?> findLatestActiveSkill(String workspaceId, String name) async {
    final list = [
      for (final s in await listSkillVersions(workspaceId, name))
        if (s.status == SkillStatus.active || s.status == SkillStatus.published)
          s,
    ]..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    return list.isEmpty ? null : list.first;
  }

  Future<List<Rubric>> findRubricsByPolicyBinding(
          String workspaceId, String policyId,
          {RubricStatus? status, int limit = 20}) async =>
      [
        for (final r
            in await queryRubrics(RubricQuery(workspaceId: workspaceId)))
          if (r.policyBinding == policyId &&
              (status == null || r.status == status))
            r,
      ].take(limit).toList();

  Future<List<Rubric>> listRubricVersions(
          String workspaceId, String name) async =>
      [
        for (final r
            in await queryRubrics(RubricQuery(workspaceId: workspaceId)))
          if (r.name == name) r,
      ];

  Future<Rubric?> findLatestActiveRubric(
      String workspaceId, String name) async {
    final list = [
      for (final r in await listRubricVersions(workspaceId, name))
        if (r.status == RubricStatus.active) r,
    ]..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    return list.isEmpty ? null : list.first;
  }

  Future<EvaluationRun?> findByIdempotencyKey(
      String workspaceId, String key) async {
    for (final e in await queryEvaluationRuns(
        EvaluationRunQuery(workspaceId: workspaceId))) {
      if (e.idempotencyKey == key) return e;
    }
    return null;
  }

  Future<List<EvaluationRun>> findByRubricId(
          String workspaceId, String rubricId,
          {EvaluationStatus? status, int limit = 50}) async =>
      [
        for (final e in await queryEvaluationRuns(
            EvaluationRunQuery(workspaceId: workspaceId)))
          if (e.rubricId == rubricId && (status == null || e.status == status))
            e,
      ].take(limit).toList();

  Future<List<EvaluationRun>> findByTarget(
          String workspaceId, String targetType, String targetId,
          {int limit = 20}) async =>
      [
        for (final e in await queryEvaluationRuns(
            EvaluationRunQuery(workspaceId: workspaceId)))
          if (e.input.targetType == targetType && e.input.targetId == targetId)
            e,
      ].take(limit).toList();

  Future<Map<String, int>> getGradeDistribution(
      String workspaceId, String rubricId) async {
    final out = <String, int>{};
    for (final e
        in await findByRubricId(workspaceId, rubricId, limit: 1 << 30)) {
      out[e.output.grade] = (out[e.output.grade] ?? 0) + 1;
    }
    return out;
  }
}

extension EdgeRepositoryQueries on EdgeStoragePort {
  Future<List<FactEdge>> findByNode(String nodeId,
          {EdgeType? edgeType, int limit = 50}) async =>
      [
        for (final e in await edgesOf(nodeId))
          if (edgeType == null || e.type == edgeType) e,
      ].take(limit).toList();

  Future<List<FactEdge>> findBetween(String fromId, String toId) async => [
        for (final e in await edgesOf(fromId))
          if ((e.sourceId == fromId && e.targetId == toId) ||
              (e.bidirectional && e.sourceId == toId && e.targetId == fromId))
            e,
      ];

  Future<void> deleteByNode(String nodeId) async {
    for (final e in await edgesOf(nodeId)) {
      await deleteEdge(e.id);
    }
  }
}
