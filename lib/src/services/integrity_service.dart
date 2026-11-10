/// IntegrityService - verification of stored data against the integrity schema
/// (FR-INTEG-001), and repair of what can be repaired.
///
/// Write-time rules are enforced where data is written (`ValidatingStorages`,
/// the services). This service checks what is already stored — after a
/// migration, an import, a restore, or on a schedule — with the same validators
/// and reference checks, so a rule has one definition. It walks one workspace,
/// reports every record that breaks a rule by rule id, and changes nothing
/// unless asked to repair.
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../domain/entities/relation.dart';
import '../graph/fact_edge.dart';
import '../integrity/entity_validators.dart';
import '../integrity/integrity_model.dart';
import '../integrity/reference_checker.dart';
import '../ports/edge_storage_port.dart';
import '../ports/storage_port.dart';
import '../storage/fact_graph_storages.dart';

export '../integrity/integrity_model.dart';

class IntegrityService {
  IntegrityService(this._s) : _refs = ReferenceChecker(_s);

  final FactGraphStorages _s;
  final ReferenceChecker _refs;

  /// Verify everything stored for [workspaceId]. [rules] limits the report to
  /// those rule ids (default: all).
  Future<IntegrityReport> verify(
    String workspaceId, {
    Set<String>? rules,
  }) async {
    final all = <IntegrityViolation>[];
    final checked = <String, int>{};
    void add(Iterable<IntegrityViolation> v) => all.addAll(v);

    // ---- evidence and fragments -------------------------------------------------
    final evidence = await _s.evidence
        .queryEvidence(EvidenceQuery(workspaceId: workspaceId));
    checked['evidence'] = evidence.length;
    var fragments = 0;
    for (final e in evidence) {
      add(validateEvidence(e));
      if (sha256.convert(utf8.encode(e.content)).toString() != e.contentHash) {
        add([
          IntegrityViolation(
              rule: 'EV-2',
              entityType: 'evidence',
              entityId: e.evidenceId,
              message: 'contentHash does not match the content'),
        ]);
      }
      final frs = await _s.evidence.getFragments(e.evidenceId);
      fragments += frs.length;
      for (final f in frs) {
        add(validateFragment(f));
        if (f.evidenceId != e.evidenceId) {
          add([
            IntegrityViolation(
                rule: 'FR-1',
                entityType: 'fragment',
                entityId: f.fragmentId,
                message:
                    'evidenceId ${f.evidenceId} is not the evidence it is stored under'),
          ]);
        }
      }
    }
    checked['fragments'] = fragments;

    // ---- candidates -----------------------------------------------------------------
    final candidates = await _s.candidates
        .queryCandidates(CandidateQuery(workspaceId: workspaceId));
    checked['candidates'] = candidates.length;
    for (final c in candidates) {
      add(validateCandidate(c));
      add(await _refs.candidate(c));
    }

    // ---- facts ----------------------------------------------------------------------
    final facts =
        await _s.facts.queryFacts(FactQuery(workspaceId: workspaceId));
    checked['facts'] = facts.length;
    for (final f in facts) {
      add(validateFact(f));
      add(await _refs.fact(f));
    }

    // ---- relations -----------------------------------------------------------------
    final relations = await _s.relations
        .queryRelations(RelationQuery(workspaceId: workspaceId));
    checked['relations'] = relations.length;
    final byKey = <String, List<Relation>>{};
    for (final r in relations) {
      add(validateRelation(r));
      add(await _refs.relation(r));
      byKey
          .putIfAbsent(
              '${r.fromEntityId}|${r.toEntityId}|${r.relationType}', () => [])
          .add(r);
    }
    for (final group in byKey.values) {
      for (var i = 0; i < group.length; i++) {
        for (var j = i + 1; j < group.length; j++) {
          if (_overlap(group[i], group[j])) {
            add([
              IntegrityViolation(
                  rule: 'RE-6',
                  entityType: 'relation',
                  entityId: group[j].relationId,
                  message:
                      'duplicates ${group[i].relationId} over an overlapping period'),
            ]);
          }
        }
      }
    }

    // ---- L2 --------------------------------------------------------------------------
    final summaries = await _s.context
        .querySummaryNodes(SummaryNodeQuery(workspaceId: workspaceId));
    checked['summaries'] = summaries.length;
    for (final s in summaries) {
      add(validateSummary(s));
      add(await _refs.summary(s));
    }
    final claims =
        await _s.context.queryClaims(ClaimQuery(workspaceId: workspaceId));
    checked['claims'] = claims.length;
    for (final c in claims) {
      add(validateClaim(c));
      add(await _refs.claim(c));
    }
    final bundles = await _s.context
        .queryContextBundles(ContextBundleQuery(workspaceId: workspaceId));
    checked['bundles'] = bundles.length;
    for (final b in bundles) {
      add(validateContextBundle(b));
    }
    final views =
        await _s.views.queryViews(ViewQuery(workspaceId: workspaceId));
    checked['views'] = views.length;
    for (final v in views) {
      add(validateView(v));
    }

    // ---- L3 --------------------------------------------------------------------------
    final patterns =
        await _s.skillOps.queryPatterns(PatternQuery(workspaceId: workspaceId));
    checked['patterns'] = patterns.length;
    for (final p in patterns) {
      add(validatePattern(p));
      add(await _refs.pattern(p));
    }
    final skills =
        await _s.skillOps.querySkills(SkillQuery(workspaceId: workspaceId));
    checked['skills'] = skills.length;
    for (final s in skills) {
      add(validateSkill(s));
      add(await _refs.skill(s));
    }
    final rubrics =
        await _s.skillOps.queryRubrics(RubricQuery(workspaceId: workspaceId));
    checked['rubrics'] = rubrics.length;
    final rubricById = {for (final r in rubrics) r.rubricId: r};
    for (final r in rubrics) {
      add(validateRubric(r));
      add(await _refs.rubric(r));
    }
    final runs = await _s.skillOps
        .queryEvaluationRuns(EvaluationRunQuery(workspaceId: workspaceId));
    checked['evaluations'] = runs.length;
    for (final e in runs) {
      final rubric =
          rubricById[e.rubricId] ?? await _s.skillOps.getRubric(e.rubricId);
      add(validateEvaluationRun(e, rubric: rubric));
      add(await _refs.evaluation(e, rubric));
    }

    // ---- graph edges (CY rules over what is stored) --------------------------------------
    final edges =
        await _s.edges.queryEdges(EdgeQuery(workspaceId: workspaceId));
    checked['edges'] = edges.length;
    add(_cycles(edges));

    // ---- derivations (DT rules) --------------------------------------------------------
    IntegrityViolation dt(
            String rule, String type, String id, String message) =>
        IntegrityViolation(
            rule: rule,
            entityType: type,
            entityId: id,
            message: message,
            severity: IntegritySeverity.warning);
    Set<String> derived(String from) => {
          for (final e in edges)
            if (e.type == EdgeType.derivedFrom && e.sourceId == from)
              e.targetId,
        };
    // DT-1 a view has `derivedFrom` edges to all its source facts.
    for (final v in views) {
      final have = derived(v.viewId);
      for (final id in v.sourceRefs) {
        if (!have.contains(id)) {
          add([
            dt('DT-1', 'view', v.viewId, 'no derivedFrom edge to source $id')
          ]);
        }
      }
    }
    // DT-2 a summary's `coversFactIds` are its `derivedFrom` sources, exactly.
    for (final s in summaries) {
      final have = derived(s.summaryId);
      if (have.isNotEmpty &&
          !(have.length == s.coversFactIds.toSet().length &&
              have.containsAll(s.coversFactIds))) {
        add([
          dt('DT-2', 'summary', s.summaryId,
              'covers ${s.coversFactIds.toSet().length} facts but is derived from ${have.length}')
        ]);
      }
    }
    // DT-3 an artifact's inputs exist.
    final artifacts = await _s.artifacts
        .queryArtifacts(ArtifactQuery(workspaceId: workspaceId));
    checked['artifacts'] = artifacts.length;
    for (final a in artifacts) {
      for (final id in a.context.inputFactIds) {
        if (await _s.facts.getFact(id) == null) {
          add([
            dt('DT-3', 'artifact', a.artifactId,
                'input fact $id does not exist')
          ]);
        }
      }
      for (final id in a.context.inputViewIds) {
        if (await _s.views.getView(id) == null) {
          add([
            dt('DT-3', 'artifact', a.artifactId,
                'input view $id does not exist')
          ]);
        }
      }
    }
    // DT-4 an evaluation's input facts exist.
    for (final e in runs) {
      for (final id in e.input.factIds) {
        if (await _s.facts.getFact(id) == null) {
          add([
            dt('DT-4', 'evaluation', e.evaluationId,
                'input fact $id does not exist')
          ]);
        }
      }
    }

    return IntegrityReport(
      violations: [
        for (final v in all)
          if (rules == null || rules.contains(v.rule)) v,
      ],
      checked: checked,
    );
  }

  /// Verify and repair what can be repaired (integrity schema §9.2): evidence
  /// whose hash no longer matches is quarantined (`metadata['quarantined']`),
  /// relations whose entity is gone are deleted; everything else is returned
  /// for a person. Without [autoRepair] it only reports.
  Future<RepairReport> audit(
    String workspaceId, {
    bool autoRepair = false,
    Set<String>? rules,
  }) async {
    final report = await verify(workspaceId, rules: rules);
    if (!autoRepair) {
      return RepairReport(report: report, unrepaired: [
        for (final v in report.violations)
          if (v.severity == IntegritySeverity.error) v,
      ]);
    }
    final quarantined = <String>[], removed = <String>[];
    final left = <IntegrityViolation>[];
    for (final v in report.violations) {
      if (v.severity != IntegritySeverity.error) continue;
      if (v.rule == 'EV-2') {
        final e = await _s.evidence.getEvidence(v.entityId);
        if (e != null) {
          await _s.evidence.saveEvidence(e.copyWith(metadata: {
            ...e.metadata,
            'quarantined': {'rule': 'EV-2', 'reason': v.message},
          }));
          quarantined.add(v.entityId);
          continue;
        }
      } else if (v.rule == 'RE-1' || v.rule == 'RE-2') {
        if (!removed.contains(v.entityId)) {
          await _s.relations.deleteRelation(v.entityId);
          removed.add(v.entityId);
        }
        continue;
      }
      left.add(v);
    }
    return RepairReport(
        report: report,
        quarantined: quarantined,
        removed: removed,
        unrepaired: left);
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

  static const _acyclic = {
    EdgeType.supersedes: 'CY-1',
    EdgeType.derivedFrom: 'CY-2',
    EdgeType.dependsOn: 'CY-3',
    EdgeType.partOf: 'CY-4',
  };

  /// CY-1..CY-4: a cycle among stored edges of a type that may not have one.
  List<IntegrityViolation> _cycles(List<FactEdge> edges) {
    final out = <IntegrityViolation>[];
    for (final entry in _acyclic.entries) {
      final next = <String, List<String>>{};
      for (final e in edges.where((e) => e.type == entry.key)) {
        next.putIfAbsent(e.sourceId, () => []).add(e.targetId);
      }
      final state = <String, int>{}; // 1 visiting, 2 done
      bool visit(String n, List<String> path) {
        if (state[n] == 2) return false;
        if (state[n] == 1) {
          out.add(IntegrityViolation(
              rule: entry.value,
              entityType: 'edge',
              entityId: n,
              message:
                  '${entry.key.name} cycle: ${[...path, n].join(' -> ')}'));
          return true;
        }
        state[n] = 1;
        for (final m in next[n] ?? const <String>[]) {
          if (visit(m, [...path, n])) {
            state[n] = 2;
            return true;
          }
        }
        state[n] = 2;
        return false;
      }

      for (final n in next.keys) {
        visit(n, const []);
      }
    }
    return out;
  }
}
