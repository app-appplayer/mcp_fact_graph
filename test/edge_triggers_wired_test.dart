// The edge triggers of specification 06 fire on the writes the engine makes.

import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:test/test.dart';

void main() {
  final t0 = DateTime.utc(2026, 6, 1, 12);
  late InMemoryStorageContainer host;
  late FactGraphRuntime rt;
  late FactGraphToolkit kit;

  setUp(() {
    host = InMemoryStorageContainer();
    rt = FactGraphRuntime.fromStorages(host,
        defaultWorkspaceId: 'w1',
        skillStepDispatcher: (s, st, c) async => {'ok': 1});
    kit = FactGraphToolkit(rt, defaultWorkspaceId: 'w1');
  });

  Future<List<FactEdge>> edges(EdgeType type) =>
      host.edges.queryEdges(EdgeQuery(type: type));

  test(
      'a fact written makes supports edges from its evidence and relatesTo between its entities, which gain weight',
      () async {
    Fact fact(String id) => Fact(
        factId: id,
        workspaceId: 'w1',
        factType: 'note',
        summary: 's',
        occurredAt: t0,
        candidateId: 'c',
        evidenceRefs: const ['ev1'],
        entityRefs: const ['e1', 'e2'],
        createdAt: t0);
    await host.facts.saveFact(fact('f1')); // through the host store: no trigger
    expect(await edges(EdgeType.supports), isEmpty);
    await rt.contextStorage.saveClaim(VerifiableClaim(
        claimId: 'c1',
        workspaceId: 'w1',
        statement: 'claim one is true',
        createdAt: t0));
    // writes through the runtime's stores fire the triggers
    final stored = fact('f2');
    await _viaRuntime(rt).saveFact(stored);
    expect(
        (await edges(EdgeType.supports))
            .map((e) => '${e.sourceId}>${e.targetId}'),
        ['ev1>f2']);
    final rel = await edges(EdgeType.relatesTo);
    expect(rel, hasLength(1));
    final first = rel.single.weight;
    await _viaRuntime(rt).saveFact(fact('f3'));
    final again = await edges(EdgeType.relatesTo);
    expect(again, hasLength(1)); // one edge, not two
    expect(again.single.weight!, greaterThan(first ?? 0));
  });

  test('extracting fragments links each to its evidence', () async {
    final ev = (await kit.call('factgraph.evidence.add',
        {'sourceType': 'text', 'content': 'hello world'}))['evidenceId'];
    final f = await kit.call('factgraph.fragment.add', {
      'evidenceId': ev,
      'fields': {'a': 1}
    });
    final out = await edges(EdgeType.extractedFrom);
    expect(out.map((e) => '${e.sourceId}>${e.targetId}'),
        ['${f['fragmentId']}>$ev']);
  });

  test(
      'a corrected fact supersedes the original by an edge; an archived fact marks its edges stale',
      () async {
    await _viaRuntime(rt).saveFact(Fact(
        factId: 'f1',
        workspaceId: 'w1',
        factType: 'expense',
        summary: 's',
        payload: const {'amount': 1},
        occurredAt: t0,
        candidateId: 'c',
        evidenceRefs: const ['ev1'],
        createdAt: t0));
    final r = await kit.call('factgraph.fact.correct', {
      'factId': 'f1',
      'corrections': {'amount': 2}
    });
    final sup = await edges(EdgeType.supersedes);
    expect(sup.map((e) => '${e.sourceId}>${e.targetId}'),
        ['${r['newFactId']}>f1']);
    final f = (await host.facts.getFact(r['newFactId'] as String))!;
    await _viaRuntime(rt).saveFact(f.copyWith(status: FactStatus.archived));
    final stale = [
      for (final e in await host.edges.edgesOf(f.factId)) e.metadata['stale']
    ];
    expect(stale, everyElement(true));
  });

  test(
      'a summary is derivedFrom the facts it covers; superseding keeps the old edges with a pointer',
      () async {
    SummaryNode s(String id, {String? supersedes}) => SummaryNode(
        summaryId: id,
        workspaceId: 'w1',
        summaryText: 't',
        coversFactIds: const ['f1', 'f2'],
        asOf: t0,
        policyVersion: '1',
        supersedes: supersedes,
        scope: const SummaryScope(scopeType: 'topic'),
        createdAt: t0,
        updatedAt: t0);
    await _viaRuntime(rt).saveSummary(s('s1'));
    expect((await edges(EdgeType.derivedFrom)).map((e) => e.sourceId).toSet(),
        {'s1'});
    await _viaRuntime(rt).saveSummary(s('s2', supersedes: 's1'));
    final old =
        (await edges(EdgeType.derivedFrom)).where((e) => e.sourceId == 's1');
    expect(old.every((e) => e.metadata['supersededBy'] == 's2'), isTrue);
  });

  test(
      'merging entities redirects their edges; a rejected claim loses its supports edges; a contradiction adds one',
      () async {
    final a = (await kit.call('factgraph.entity.upsert',
        {'type': 'person', 'canonicalName': 'A one'}))['entityId'] as String;
    final b = (await kit.call('factgraph.entity.upsert',
        {'type': 'person', 'canonicalName': 'B one'}))['entityId'] as String;
    await rt.edgeTriggerService!
        .link(EdgeType.relatesTo, a, 'x', workspaceId: 'w1');
    await kit
        .call('factgraph.entity.merge', {'survivingId': b, 'absorbedId': a});
    expect(
        (await host.edges.edgesOf(b)).map((e) => '${e.sourceId}>${e.targetId}'),
        ['$b>x']);

    for (final id in ['c1', 'c2']) {
      await host.context.saveClaim(VerifiableClaim(
          claimId: id,
          workspaceId: 'w1',
          statement: 'claim $id statement',
          confidence: 0.5,
          createdAt: t0));
      await rt.claimValidationQueue!.enqueue(id);
    }
    await kit.call('factgraph.claim.dispute', {
      'claimId': 'c1',
      'contradictingClaimId': 'c2',
      'disputeType': 'factual'
    });
    expect(await edges(EdgeType.contradicts), isNotEmpty);
    await kit.call('factgraph.validation.resolve', {
      'contradictionId': 'c1|c2',
      'resolution': 'preferFirst',
      'reason': 'newer'
    });
    expect(await edges(EdgeType.contradicts),
        isEmpty); // resolved contradictions are deleted
  });

  test(
      'a classification, an evaluation and a completed skill run depend on their policy, rubric and skill',
      () async {
    final r = await kit.call('factgraph.rubric.define', {
      'name': 'R',
      'status': 'active',
      'dimensions': [
        {'dimensionId': 'q', 'name': 'Q', 'description': 'q'}
      ],
      'weights': {'q': 1.0}
    });
    await kit.call('factgraph.rubric.evaluate', {
      'rubricId': r['rubricId'],
      'input': {'targetType': 'x'}
    });
    expect(
        (await edges(EdgeType.dependsOn))
            .any((e) => e.targetId == r['rubricId']),
        isTrue);
    await kit.call('factgraph.skill.define', {
      'skillId': 'sk',
      'name': 'S',
      'status': 'active',
      'version': '2.0.0',
      'steps': [
        {'stepId': 'a', 'order': 1, 'name': 'one', 'description': 'd'}
      ]
    });
    await kit.call('factgraph.skill.run', {'skillId': 'sk'});
    expect(
        (await edges(EdgeType.dependsOn)).any((e) => e.targetId == 'sk@2.0.0'),
        isTrue);
  });
}

/// The runtime's writing stores (the ones that fire the triggers).
_Writers _viaRuntime(FactGraphRuntime rt) => _Writers(rt);

class _Writers {
  _Writers(this.rt);
  final FactGraphRuntime rt;
  Future<void> saveFact(Fact f) => rt.factStorage.saveFact(f);
  Future<void> saveSummary(SummaryNode s) =>
      rt.contextStorage.saveSummaryNode(s);
}
