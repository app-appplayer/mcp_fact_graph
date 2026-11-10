// The repository lookups of the storage contract, over the in-memory ports.

import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:test/test.dart';

void main() {
  final t0 = DateTime.utc(2026, 6, 1, 12);
  late InMemoryStorageContainer h;
  setUp(() => h = InMemoryStorageContainer());

  Fact fact(String id,
          {String type = 'expense',
          Map<String, dynamic> p = const {},
          List<String> ev = const [],
          String? sup}) =>
      Fact(
          factId: id,
          workspaceId: 'w1',
          factType: type,
          summary: id,
          payload: p,
          occurredAt: t0,
          candidateId: 'c',
          evidenceRefs: ev,
          supersedes: sup,
          createdAt: t0);

  test('evidence: by hash, search, count', () async {
    Evidence e(String id, String c, String hash) => Evidence(
        evidenceId: id,
        workspaceId: 'w1',
        sourceType: EvidenceSourceType.text,
        content: c,
        contentHash: hash,
        source: const SourceInfo(name: 's'),
        createdAt: t0,
        ingestedAt: t0);
    await h.evidence.saveEvidence(e('e1', 'lunch with Kim at the cafe', 'h1'));
    await h.evidence.saveEvidence(e('e2', 'invoice from Acme', 'h2'));
    expect((await h.evidence.findByContentHash('w1', 'h2'))!.evidenceId, 'e2');
    expect(await h.evidence.findByContentHash('w1', 'zz'), isNull);
    expect(
        (await h.evidence.search('w1', 'cafe lunch')).map((x) => x.evidenceId),
        ['e1']);
    expect(await h.evidence.countByFilter('w1'), 2);
  });

  test('facts: by evidence, superseding, aggregate', () async {
    await h.facts
        .saveFact(fact('a', p: {'amount': 10, 'cat': 'food'}, ev: ['e1']));
    await h.facts.saveFact(fact('b', p: {'amount': 30, 'cat': 'food'}));
    await h.facts
        .saveFact(fact('c', p: {'amount': 5, 'cat': 'taxi'}, sup: 'a'));
    expect((await h.facts.findByEvidenceRef('w1', 'e1')).map((f) => f.factId),
        ['a']);
    expect((await h.facts.findSuperseding('w1', 'a'))!.factId, 'c');
    final r = await h.facts.aggregate('w1',
        factType: 'expense',
        startDate: t0.subtract(const Duration(days: 1)),
        endDate: t0.add(const Duration(days: 1)),
        groupBy: [
          'cat'
        ],
        metrics: const [
          AggregateMetric(
              field: 'amount', type: AggregateType.sum, alias: 'total'),
          AggregateMetric(
              field: 'amount', type: AggregateType.count, alias: 'n'),
          AggregateMetric(
              field: 'amount', type: AggregateType.max, alias: 'top'),
        ]);
    expect(r['food'], {'total': 40.0, 'n': 2, 'top': 30.0});
    expect(r['taxi']['n'], 1);
  });

  test('entities and relations', () async {
    await h.entities.saveEntity(Entity(
        entityId: 'e1',
        workspaceId: 'w1',
        type: 'person',
        canonicalName: 'Kim Minsu',
        aliases: const ['Minsu'],
        createdAt: t0,
        updatedAt: t0));
    expect((await h.entities.findByCanonicalName('w1', 'kim  minsu'))!.entityId,
        'e1');
    expect((await h.entities.findByAlias('w1', 'MINSU')).single.entityId, 'e1');
    expect(await h.entities.queryByType('w1', 'organization'), isEmpty);
    expect((await h.entities.addAlias('e1', 'KM')).aliases, contains('KM'));
    await h.relations.saveRelation(Relation(
        relationId: 'r',
        fromEntityId: 'e1',
        toEntityId: 'e2',
        relationType: 'worksFor',
        workspaceId: 'w1',
        createdAt: t0));
    expect(await h.relations.findFromEntity('e1'), hasLength(1));
    expect(await h.relations.findToEntity('e1'), isEmpty);
    expect(await h.relations.findBetween('e1', 'e2'), hasLength(1));
    expect(
        (await h.relations.updateRelationStatus('r', RelationStatus.confirmed))
            .status,
        RelationStatus.confirmed);
  });

  test(
      'summaries: scope, covering, supersedes chain; skills and rubrics by name',
      () async {
    SummaryNode s(String id,
            {String? sup, List<String> covers = const ['f1']}) =>
        SummaryNode(
            summaryId: id,
            workspaceId: 'w1',
            summaryText: 't',
            coversFactIds: covers,
            asOf: t0,
            policyVersion: '1',
            supersedes: sup,
            scope: const SummaryScope(scopeType: 'entity', entityId: 'e1'),
            createdAt: t0,
            updatedAt: t0);
    await h.context.saveSummaryNode(s('s1'));
    await h.context.saveSummaryNode(s('s2', sup: 's1'));
    expect((await h.context.getSupersedesChain('s2')).map((x) => x.summaryId),
        ['s2', 's1']);
    expect(await h.context.findCoveringFacts('w1', ['f1']), hasLength(2));
    expect(
        await h.context.findByScope('w1', scopeType: 'entity', entityId: 'e1'),
        hasLength(2));
    expect(
        await h.context.findByScope('w1', scopeType: 'entity', entityId: 'x'),
        isEmpty);
    await h.skillOps.saveSkill(Skill(
        skillId: 'k1',
        workspaceId: 'w1',
        name: 'sum',
        description: 'd',
        version: '1.0.0',
        applicability: const ['expense'],
        status: SkillStatus.active,
        createdAt: t0,
        updatedAt: t0));
    expect(
        (await h.skillOps.findSkillByNameAndVersion('w1', 'sum', '1.0.0'))!
            .skillId,
        'k1');
    expect(
        (await h.skillOps.findLatestActiveSkill('w1', 'sum'))!.skillId, 'k1');
    expect(await h.skillOps.findSkillsByApplicability('w1', 'expense'),
        hasLength(1));
  });

  test('edges and artifacts', () async {
    final edges = h.edges;
    await edges.saveEdge(
        FactEdge(
            id: 'x', type: EdgeType.supports, sourceId: 'a', targetId: 'b'),
        workspaceId: 'w1');
    await edges.saveEdge(
        FactEdge(
            id: 'y', type: EdgeType.relatesTo, sourceId: 'a', targetId: 'c'),
        workspaceId: 'w1');
    expect(await edges.findByNode('a'), hasLength(2));
    expect(
        await edges.findByNode('a', edgeType: EdgeType.supports), hasLength(1));
    expect(await edges.findBetween('a', 'b'), hasLength(1));
    await edges.deleteByNode('a');
    expect(await edges.findByNode('a'), isEmpty);
    Artifact a(String id, DateTime? exp, int size) => Artifact(
        artifactId: id,
        type: ArtifactType.report,
        format: 'json',
        contentRef: 'x',
        sizeBytes: size,
        meta: const {},
        workspaceId: 'w1',
        createdAt: t0,
        expiresAt: exp,
        context: GenerationContext(
            asOf: t0,
            policyVersion: '2',
            inputViewIds: const [],
            inputFactIds: const [],
            params: const {},
            queryHash: 'h'));
    await h.artifacts
        .saveArtifact(a('a1', t0.subtract(const Duration(days: 1)), 10));
    await h.artifacts.saveArtifact(a('a2', null, 20));
    expect((await h.artifacts.findExpired('w1', t0)).map((x) => x.artifactId),
        ['a1']);
    expect(await h.artifacts.findByContext('w1', policyVersion: '2'),
        hasLength(2));
    expect((await h.artifacts.getStorageSizeByType('w1'))[ArtifactType.report],
        30);
    expect(await h.artifacts.deleteExpired('w1', t0), 1);
  });
}
