// Integrity verification: fragments stored under the wrong evidence, bundles,
// derivations, cycles and repairs that need a person.

import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:test/test.dart';

/// An evidence store that hands back a fragment of some other evidence.
class _MixedUpEvidence extends InMemoryEvidenceStorage {
  @override
  Future<List<Fragment>> getFragments(String evidenceId) async {
    final real = await super.getFragments(evidenceId);
    return [for (final f in real) f.copyWith(evidenceId: 'someone-else')];
  }
}

class _Host implements FactGraphStorages {
  _Host(this._h, this._evidence);
  final InMemoryStorageContainer _h;
  final EvidenceStoragePort _evidence;
  @override
  EvidenceStoragePort get evidence => _evidence;
  @override
  CandidateStoragePort get candidates => _h.candidates;
  @override
  EntityStoragePort get entities => _h.entities;
  @override
  FactStoragePort get facts => _h.facts;
  @override
  ViewStoragePort get views => _h.views;
  @override
  ContextStoragePort get context => _h.context;
  @override
  SkillOpsStoragePort get skillOps => _h.skillOps;
  @override
  RelationStoragePort get relations => _h.relations;
  @override
  RunStoragePort get runs => _h.runs;
  @override
  ArtifactStoragePort get artifacts => _h.artifacts;
  @override
  PolicyStoragePort get policies => _h.policies;
  @override
  ClassificationStoragePort get classifications => _h.classifications;
  @override
  AutomationStoragePort get automations => _h.automations;
  @override
  EdgeStoragePort get edges => _h.edges;
  @override
  FactClusterStoragePort get factClusters => _h.factClusters;
  @override
  ProfileStoragePort get profiles => _h.profiles;
}

void main() {
  final t0 = DateTime.utc(2026, 6, 1, 12);
  late InMemoryStorageContainer h;
  late IntegrityService service;

  setUp(() {
    h = InMemoryStorageContainer();
    service = IntegrityService(h);
  });

  FactEdge edge(String id, EdgeType type, String from, String to) =>
      FactEdge(id: id, type: type, sourceId: from, targetId: to);

  test('a fragment found under other evidence is reported', () async {
    final mixed = _MixedUpEvidence();
    await mixed.saveEvidence(Evidence(
        evidenceId: 'e1',
        workspaceId: 'w1',
        sourceType: EvidenceSourceType.text,
        content: 'x',
        contentHash: 'h',
        source: const SourceInfo(name: 's'),
        createdAt: t0,
        ingestedAt: t0));
    await mixed.saveFragments([
      Fragment(
          fragmentId: 'f1',
          workspaceId: 'w1',
          evidenceId: 'e1',
          confidence: 0.5,
          createdAt: t0)
    ]);
    final r =
        await IntegrityService(_Host(h, mixed)).verify('w1', rules: {'FR-1'});
    expect(
        r.violations
            .any((v) => v.rule == 'FR-1' && v.message.contains('someone-else')),
        isTrue);
  });

  test('bundles, derivations and cycles', () async {
    await h.context.saveContextBundle(InternalContextBundle(
        bundleId: 'b1',
        workspaceId: 'w1',
        query: 'q',
        asOf: t0,
        policyVersion: '1',
        createdAt: t0));
    await h.views.saveView(View(
        viewId: 'v1',
        workspaceId: 'w1',
        viewType: 'daily',
        title: 't',
        period: ViewPeriod(start: t0, end: t0),
        scope: 's',
        sourceRefs: const ['f1', 'f2'],
        computedAt: t0,
        asOf: t0));
    await h.edges.saveEdge(edge('d1', EdgeType.derivedFrom, 'v1', 'f1'),
        workspaceId: 'w1'); // f2 is missing
    await h.context.saveSummaryNode(SummaryNode(
        summaryId: 's1',
        workspaceId: 'w1',
        summaryText: 't',
        coversFactIds: const ['f1', 'f2'],
        asOf: t0,
        policyVersion: '1',
        scope: const SummaryScope(scopeType: 'topic'),
        createdAt: t0,
        updatedAt: t0));
    await h.edges.saveEdge(edge('d2', EdgeType.derivedFrom, 's1', 'f1'),
        workspaceId: 'w1'); // covers two, derived from one
    for (final e in [
      edge('c1', EdgeType.supersedes, 'a', 'b'),
      edge('c2', EdgeType.supersedes, 'b', 'c'),
      edge('c3', EdgeType.supersedes, 'c', 'a'),
      edge('c4', EdgeType.supersedes, 'x', 'a'),
    ]) {
      await h.edges.saveEdge(e, workspaceId: 'w1');
    }
    final r = await service.verify('w1');
    final rules = r.violations.map((v) => v.rule).toSet();
    expect(rules, containsAll(['DT-1', 'DT-2']));
    expect(r.violations.any((v) => v.entityType == 'edge'), isTrue); // a cycle
    expect(r.checked['bundles'], 1);
  });

  test('repair removes what it can and returns the rest', () async {
    await h.relations.saveRelation(Relation(
        relationId: 'r1',
        fromEntityId: 'gone',
        toEntityId: 'gone2',
        relationType: 'x',
        workspaceId: 'w1',
        createdAt: t0));
    await h.facts.saveFact(Fact(
        factId: 'f1',
        workspaceId: 'w1',
        factType: 'x',
        summary: 's',
        occurredAt: t0,
        candidateId: 'c',
        evidenceRefs: const ['missing-evidence'],
        createdAt: t0));
    final plain = await service.audit('w1');
    expect(plain.unrepaired, isNotEmpty);
    final fixed = await service.audit('w1', autoRepair: true);
    expect(fixed.removed, ['r1']);
    expect(fixed.unrepaired, isNotEmpty);
  });
}
