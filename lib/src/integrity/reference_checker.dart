/// Reference rules (integrity schema §2..§4, §6): the rules that need another
/// record to exist or to agree with this one.
///
/// Used on write by `ValidatingStorages` (mode `references`) and over stored
/// data by `IntegrityService.verify`, so a rule has one definition.
library;

import '../domain/entities/candidate.dart';
import '../domain/entities/claim.dart';
import '../domain/entities/skill.dart';
import '../domain/entities/evaluation_run.dart';
import '../domain/entities/fact.dart';
import '../domain/entities/fragment.dart';
import '../domain/entities/pattern.dart';
import '../domain/entities/relation.dart';
import '../domain/entities/rubric.dart';
import '../domain/entities/summary_node.dart';
import '../ports/storage_port.dart';
import 'integrity_model.dart';
import '../storage/fact_graph_storages.dart';

class ReferenceChecker {
  ReferenceChecker(this._s);

  final FactGraphStorages _s;

  IntegrityViolation _v(String rule, String type, String id, String message,
          [IntegritySeverity severity = IntegritySeverity.error]) =>
      IntegrityViolation(
          rule: rule,
          entityType: type,
          entityId: id,
          message: message,
          severity: severity);

  Future<bool> _evidence(String id) async =>
      await _s.evidence.getEvidence(id) != null;
  Future<bool> _entity(String id) async =>
      await _s.entities.getEntity(id) != null;

  /// FR-1 the evidence of a fragment exists.
  Future<List<IntegrityViolation>> fragments(List<Fragment> fragments) async =>
      [
        for (final f in fragments)
          if (!await _evidence(f.evidenceId))
            _v('FR-1', 'fragment', f.fragmentId,
                'evidence ${f.evidenceId} does not exist'),
      ];

  /// CA-3 linked entities exist.
  Future<List<IntegrityViolation>> candidate(Candidate c) async => [
        for (final l in c.links)
          if (!await _entity(l.entityId))
            _v('CA-3', 'candidate', c.candidateId,
                'link to missing entity ${l.entityId}'),
      ];

  /// FT-1 evidence, FT-2 entities, FT-3 the fact it supersedes (which is
  /// `reclassified`), FT-4 the cluster, XL-2 the candidate it came from is
  /// confirmed or promoted.
  Future<List<IntegrityViolation>> fact(Fact f) async {
    final out = <IntegrityViolation>[];
    for (final id in f.evidenceRefs) {
      if (!await _evidence(id)) {
        out.add(_v('FT-1', 'fact', f.factId, 'evidenceRef $id does not exist'));
      }
    }
    for (final id in f.entityRefs) {
      if (!await _entity(id)) {
        out.add(_v('FT-2', 'fact', f.factId, 'entityRef $id does not exist'));
      }
    }
    final old = f.supersedes;
    if (old != null) {
      final target = await _s.facts.getFact(old);
      if (target == null) {
        out.add(_v('FT-3', 'fact', f.factId, 'supersedes missing fact $old'));
      } else if (target.status != FactStatus.reclassified) {
        out.add(_v('FT-3', 'fact', f.factId,
            'superseded fact $old is ${target.status.name}, not reclassified'));
      }
    }
    final cluster = f.factClusterId;
    if (cluster != null &&
        await _s.factClusters.getFactCluster(cluster) == null) {
      out.add(_v('FT-4', 'fact', f.factId, 'cluster $cluster does not exist'));
    }
    final cand = await _s.candidates.getCandidate(f.candidateId);
    if (cand != null &&
        cand.status != CandidateStatus.confirmed &&
        cand.status != CandidateStatus.promoted) {
      out.add(_v('XL-2', 'fact', f.factId,
          'candidate ${cand.candidateId} is ${cand.status.name}, not confirmed'));
    }
    return out;
  }

  /// RE-1 / RE-2 the entities exist.
  Future<List<IntegrityViolation>> relation(Relation r) async => [
        if (!await _entity(r.fromEntityId))
          _v('RE-1', 'relation', r.relationId,
              'from entity ${r.fromEntityId} does not exist'),
        if (!await _entity(r.toEntityId))
          _v('RE-2', 'relation', r.relationId,
              'to entity ${r.toEntityId} does not exist'),
      ];

  /// RE-6 no other relation joins the same entities by the same type over an
  /// overlapping period.
  Future<List<IntegrityViolation>> relationDuplicates(Relation r) async {
    final others = await _s.relations.queryRelations(RelationQuery(
        fromEntityId: r.fromEntityId,
        toEntityId: r.toEntityId,
        relationType: r.relationType));
    return [
      for (final o in others)
        if (o.relationId != r.relationId && _overlap(o, r))
          _v('RE-6', 'relation', r.relationId,
              'duplicates ${o.relationId} over an overlapping period'),
    ];
  }

  bool _overlap(Relation a, Relation b) {
    final startsBefore = a.validFrom == null ||
        b.validTo == null ||
        a.validFrom!.isBefore(b.validTo!);
    final otherStartsBefore = b.validFrom == null ||
        a.validTo == null ||
        b.validFrom!.isBefore(a.validTo!);
    return startsBefore && otherStartsBefore;
  }

  /// SN-1 covered facts exist, SN-2 the superseded summary exists, SN-4 `asOf`
  /// is not before a covered fact occurred.
  Future<List<IntegrityViolation>> summary(SummaryNode s) async {
    final out = <IntegrityViolation>[];
    for (final id in s.coversFactIds) {
      final f = await _s.facts.getFact(id);
      if (f == null) {
        out.add(_v('SN-1', 'summary', s.summaryId, 'covers missing fact $id'));
      } else if (s.asOf.isBefore(f.occurredAt)) {
        out.add(_v('SN-4', 'summary', s.summaryId,
            'asOf is before covered fact $id occurred'));
      }
    }
    if (!await _policyVersion(s.policyVersion)) {
      out.add(_v('SN-3', 'summary', s.summaryId,
          'policy version ${s.policyVersion} does not exist'));
    }
    final prev = s.supersedes;
    if (prev != null && await _s.context.getSummaryNode(prev) == null) {
      out.add(_v(
          'SN-2', 'summary', s.summaryId, 'supersedes missing summary $prev'));
    }
    return out;
  }

  /// PT-1 supporting facts exist, XL-3 and are of the pattern's workspace,
  /// PT-2 evidence refs exist.
  Future<List<IntegrityViolation>> pattern(Pattern p) async {
    final out = <IntegrityViolation>[];
    for (final id in p.supportingFactIds) {
      final f = await _s.facts.getFact(id);
      if (f == null) {
        out.add(_v('PT-1', 'pattern', p.patternId,
            'supporting fact $id does not exist'));
      } else if (f.workspaceId != p.workspaceId) {
        out.add(_v('XL-3', 'pattern', p.patternId,
            'fact $id belongs to workspace ${f.workspaceId}'));
      }
    }
    for (final id in p.evidenceRefs) {
      if (!await _evidence(id)) {
        out.add(_v(
            'PT-2', 'pattern', p.patternId, 'evidenceRef $id does not exist'));
      }
    }
    return out;
  }

  Future<bool> _policyVersion(String version) async {
    for (final p in await _s.policies.queryPolicies(const PolicyQuery())) {
      if (p.version == version) return true;
    }
    return false;
  }

  /// CL-V2 the evidence a claim cites exists (as evidence or as a fact).
  Future<List<IntegrityViolation>> claim(VerifiableClaim c) async => [
        for (final id in [
          ...c.supportingEvidenceIds,
          ...c.contradictingEvidenceIds
        ])
          if (!await _evidence(id) && await _s.facts.getFact(id) == null)
            _v('CL-V2', 'claim', c.claimId,
                'cites $id, which is neither evidence nor a fact'),
      ];

  /// SK-3 the owner exists, XL-4 the pattern a skill came from exists.
  Future<List<IntegrityViolation>> skill(Skill s) async => [
        if (s.owner != null && !await _entity(s.owner!))
          _v('SK-3', 'skill', s.skillId, 'owner ${s.owner} is not an entity'),
        if (s.metadata['sourcePatternId'] is String &&
            await _s.skillOps
                    .getPattern(s.metadata['sourcePatternId'] as String) ==
                null)
          _v('XL-4', 'skill', s.skillId,
              'its pattern ${s.metadata['sourcePatternId']} does not exist'),
      ];

  /// RB-5 the policy a rubric is bound to exists.
  Future<List<IntegrityViolation>> rubric(Rubric r) async => [
        if (r.policyBinding != null &&
            (await _s.policies
                    .queryPolicies(PolicyQuery(policyId: r.policyBinding)))
                .isEmpty)
          _v('RB-5', 'rubric', r.rubricId,
              'policy ${r.policyBinding} does not exist'),
      ];

  /// ER-1 the rubric (and its version) exists.
  Future<List<IntegrityViolation>> evaluation(
          EvaluationRun e, Rubric? rubric) async =>
      [
        if (!await _policyVersion(e.policyVersion))
          _v('ER-2', 'evaluation', e.evaluationId,
              'policy version ${e.policyVersion} does not exist'),
        for (final other in await _s.skillOps.queryEvaluationRuns(
            EvaluationRunQuery(workspaceId: e.workspaceId)))
          if (other.evaluationId != e.evaluationId &&
              other.idempotencyKey == e.idempotencyKey &&
              other.status == EvaluationStatus.completed)
            _v('ER-3', 'evaluation', e.evaluationId,
                'idempotency key ${e.idempotencyKey} is already used by ${other.evaluationId}'),
        if (rubric == null)
          _v('ER-1', 'evaluation', e.evaluationId,
              'rubric ${e.rubricId} does not exist')
        else if (rubric.version != e.rubricVersion)
          _v(
              'ER-1',
              'evaluation',
              e.evaluationId,
              'rubric ${e.rubricId} has version ${rubric.version}, not ${e.rubricVersion}',
              IntegritySeverity.warning),
      ];
}
