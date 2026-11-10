// Edge creation triggers (spec 06): ingest-time rules, weights, invalidation,
// query-time decisions, the unresolved queue.

import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:test/test.dart';

void main() {
  late InMemoryStorageContainer c;
  late EdgeTriggerService svc;
  final t0 = DateTime(2026, 6, 1);

  Fact fact(String id,
          {List<String> evidence = const [],
          List<String> entities = const []}) =>
      Fact(
        factId: id,
        workspaceId: 'w1',
        factType: 'note',
        summary: id,
        occurredAt: t0,
        candidateId: 'c',
        evidenceRefs: evidence,
        entityRefs: entities,
        createdAt: t0,
      );

  Future<List<FactEdge>> edges([EdgeType? type]) =>
      c.edges.queryEdges(EdgeQuery(type: type));

  setUp(() {
    c = InMemoryStorageContainer();
    svc = EdgeTriggerService(edges: c.edges, clock: () => t0);
  });

  group('ingest-time rules', () {
    test('fragments are extractedFrom their evidence', () async {
      await svc.onFragmentsExtracted('w1', 'e1', ['fr1', 'fr2']);
      final e = await edges(EdgeType.extractedFrom);
      expect(e.map((x) => (x.sourceId, x.targetId)),
          [('fr1', 'e1'), ('fr2', 'e1')]);
    });

    test('a fact is supported by its evidence', () async {
      await svc.onFactCreated(fact('f1', evidence: ['e1', 'e2']));
      final e = await edges(EdgeType.supports);
      expect(
          e.map((x) => (x.sourceId, x.targetId)), [('e1', 'f1'), ('e2', 'f1')]);
      expect(e.first.confidence, EdgeConfidence.high);
      expect(EdgeConfidence.label(e.first.confidence), 'high');
    });

    test('hooks are idempotent', () async {
      final f = fact('f1', evidence: ['e1'], entities: ['a', 'b']);
      await svc.onFactCreated(f);
      final first = (await edges()).length;
      // a second call adds no supports edge; the pair gains weight instead
      await svc.onFactCreated(f);
      expect((await edges()).length, first);
    });

    test('co-occurrence: low first weight, +0.1 each time, capped at 1',
        () async {
      await svc.onFactCreated(fact('f1', entities: ['b', 'a', 'c']));
      var rel = await edges(EdgeType.relatesTo);
      expect(rel, hasLength(3)); // a-b, a-c, b-c
      expect(rel.first.weight, 0.3);
      expect(rel.first.metadata['source'], 'co-occurrence');
      expect(rel.first.confidence, EdgeConfidence.inferred);
      await svc.onFactCreated(fact('f2', entities: ['a', 'b']));
      rel = await edges(EdgeType.relatesTo);
      final ab = rel.firstWhere((e) => e.sourceId == 'a' && e.targetId == 'b');
      expect(ab.weight, closeTo(0.4, 1e-9));
      expect(ab.metadata['updatedAt'], isNotNull);
      for (var i = 0; i < 12; i++) {
        await svc.onFactCreated(fact('g$i', entities: ['a', 'b']));
      }
      final capped = (await edges(EdgeType.relatesTo))
          .firstWhere((e) => e.sourceId == 'a' && e.targetId == 'b');
      expect(capped.weight, 1.0);
      expect((await edges(EdgeType.relatesTo)), hasLength(3));
    });

    test('summaries, views, bundles, reports derive from their sources',
        () async {
      await svc.onSummaryCreated(SummaryNode(
        summaryId: 's2',
        workspaceId: 'w1',
        summaryText: 't',
        coversFactIds: const ['f1', 'f2'],
        asOf: t0,
        policyVersion: '1',
        supersedes: 's1',
        scope: const SummaryScope(scopeType: 'topic'),
        createdAt: t0,
        updatedAt: t0,
      ));
      expect((await edges(EdgeType.derivedFrom)).map((e) => e.targetId),
          ['f1', 'f2']);
      expect((await edges(EdgeType.supersedes)).single.targetId, 's1');

      await svc.onViewCreated(View(
        viewId: 'v1',
        workspaceId: 'w1',
        viewType: 't',
        title: 't',
        period: ViewPeriod(start: t0, end: t0),
        scope: 'all',
        sourceRefs: const ['f1'],
        policyVersion: '2.0.0',
        computedAt: t0,
        asOf: t0,
      ));
      expect((await edges(EdgeType.dependsOn)).map((e) => e.targetId),
          ['policy:2.0.0']);

      await svc.onContextBundleBuilt('w1', 'b1', ['f1', 'f2']);
      expect(
          (await edges(EdgeType.derivedFrom))
              .where((e) => e.sourceId == 'b1')
              .length,
          2);
    });

    test(
        'correction supersedes; classification, evaluation, skill run depend on versions',
        () async {
      await svc.onFactCorrected(fact('new'), 'old');
      expect((await edges(EdgeType.supersedes)).single.sourceId, 'new');
      await svc.onClassificationProposed(
          'w1',
          Classification(
            classificationId: 'cl1',
            targetType: 'fact',
            targetId: 'f',
            taxonomyId: 't',
            categoryId: 'c',
            policyVersion: '1.0.0',
            createdAt: t0,
          ));
      await svc.onEvaluationRun(EvaluationRun(
        evaluationId: 'ev1',
        workspaceId: 'w1',
        rubricId: 'r1',
        rubricVersion: '1',
        policyVersion: '1.0.0',
        asOf: t0,
        input: const EvaluationInput(targetType: 'skill'),
        output: const EvaluationOutput(dimensionScores: {}, totalScore: 0),
        idempotencyKey: 'k',
        createdAt: t0,
      ));
      await svc.onSkillRunCompleted('w1', 'run1', 'sk', '1.2.0');
      final deps = (await edges(EdgeType.dependsOn))
          .map((e) => '${e.sourceId}>${e.targetId}')
          .toSet();
      expect(deps, {
        'cl1>policy:1.0.0',
        'ev1>r1',
        'ev1>policy:1.0.0',
        'run1>sk@1.2.0',
      });
    });

    test('claims are supported; confirmed relations relate entities', () async {
      await svc.onClaimValidated('w1', 'cl', ['f1', 'f2']);
      expect((await edges(EdgeType.supports)).map((e) => e.sourceId),
          ['f1', 'f2']);
      final r = Relation(
          relationId: 'r',
          fromEntityId: 'a',
          toEntityId: 'b',
          relationType: 'knows',
          createdAt: t0);
      final e = await svc.onRelationConfirmed('w1', r);
      expect(e.weight, 0.8);
      expect(e.metadata['relationType'], 'knows');
      // on top of a co-occurrence edge it raises weight and confidence
      await svc.onFactCreated(fact('f', entities: ['x', 'y']));
      final up = await svc.onRelationConfirmed(
          'w1',
          Relation(
              relationId: 'r2',
              fromEntityId: 'x',
              toEntityId: 'y',
              relationType: 'works_with',
              createdAt: t0));
      expect(up.weight, 0.8);
      expect(up.confidence, EdgeConfidence.high);
    });
  });

  group('weights', () {
    test('a contradiction lowers the relatesTo weight between the two',
        () async {
      await svc.onFactCreated(fact('f', entities: ['a', 'b']));
      await svc.onContradiction('w1', 'b', 'a');
      expect((await edges(EdgeType.contradicts)), hasLength(1));
      final rel = (await edges(EdgeType.relatesTo)).single;
      expect(rel.weight, 0.0); // 0.3 - 0.3
    });

    test('a person confirming an edge makes it strong', () async {
      final e = await svc.link(EdgeType.relatesTo, 'a', 'b',
          workspaceId: 'w1', weight: 0.3, confidence: EdgeConfidence.low);
      final confirmed = await svc.confirmEdge(e.id);
      expect(confirmed.confidence, EdgeConfidence.high);
      expect(confirmed.weight, 0.8);
      await expectLater(svc.confirmEdge('nope'), throwsArgumentError);
    });
  });

  group('invalidation', () {
    test('an archived fact marks its edges stale and expands without them',
        () async {
      await svc.onFactCreated(fact('f1', evidence: ['e1']));
      await svc.onFactArchived(fact('f1'));
      expect((await edges()).every((e) => e.metadata['stale'] == true), isTrue);
      final reach = await svc.expand(['e1']);
      expect(reach.nodes, {'e1'});
      expect(
          (await svc.expand(['e1'], includeStale: true)).nodes, {'e1', 'f1'});
    });

    test('an archived fact queues the summaries that cover it', () async {
      final ctx = ContextService(storage: c.context, factStorage: c.facts);
      final refresh = SummaryRefreshService(
          storage: c.context, context: ctx, clock: () => t0);
      final withRefresh = EdgeTriggerService(
          edges: c.edges, summaryRefresh: refresh, clock: () => t0);
      await c.context.saveSummaryNode(SummaryNode(
        summaryId: 's1',
        workspaceId: 'w1',
        summaryText: 't',
        coversFactIds: const ['f1'],
        asOf: t0,
        policyVersion: '1',
        status: SummaryStatus.active,
        scope: const SummaryScope(scopeType: 'topic'),
        createdAt: t0,
        updatedAt: t0,
      ));
      expect(await withRefresh.onFactArchived(fact('f1')), ['s1']);
      expect(
          (await c.context.getSummaryNode('s1'))!.status, SummaryStatus.stale);
    });

    test(
        'a rejected claim loses its supports; a resolved contradiction its edge',
        () async {
      await svc.onClaimValidated('w1', 'cl', ['f1', 'f2']);
      expect(await svc.onClaimRejected('cl'), 2);
      expect(await edges(EdgeType.supports), isEmpty);
      await svc.onContradiction('w1', 'a', 'b');
      await svc.onContradiction('w1', 'b', 'a');
      // one edge serves both directions
      expect((await edges(EdgeType.contradicts)).single.bidirectional, isTrue);
      expect(await svc.onContradictionResolved('a', 'b'), 1);
      expect(await edges(EdgeType.contradicts), isEmpty);
    });

    test('a superseded summary keeps its edges, marked', () async {
      await svc.link(EdgeType.derivedFrom, 's1', 'f1', workspaceId: 'w1');
      await svc.onSummarySuperseded('s1', 's2');
      expect(
          (await edges(EdgeType.derivedFrom)).single.metadata['supersededBy'],
          's2');
    });

    test('merging entities redirects edges, drops loops and duplicates',
        () async {
      await svc.link(EdgeType.relatesTo, 'src', 'x',
          workspaceId: 'w1', weight: 0.9);
      await svc.link(EdgeType.relatesTo, 'tgt', 'x',
          workspaceId: 'w1', weight: 0.2);
      await svc.link(EdgeType.relatesTo, 'y', 'src', workspaceId: 'w1');
      await svc.link(EdgeType.relatesTo, 'src', 'tgt', workspaceId: 'w1');
      final moved = await svc.onEntityMerged('src', 'tgt');
      expect(moved, 1); // y -> tgt
      final all = await edges(EdgeType.relatesTo);
      expect(
          all.any((e) => e.sourceId == 'src' || e.targetId == 'src'), isFalse);
      expect(all.any((e) => e.sourceId == e.targetId), isFalse);
      final tx =
          all.firstWhere((e) => e.sourceId == 'tgt' && e.targetId == 'x');
      expect(tx.weight, 0.9); // stronger one kept
      expect(all.where((e) => e.sourceId == 'y').single.targetId, 'tgt');
    });
  });

  group('query time', () {
    PotentialEdge potential(double conf,
            {UnresolvedReason reason = UnresolvedReason.lowConfidence}) =>
        PotentialEdge(
            type: EdgeType.relatesTo,
            sourceId: 'a',
            targetId: 'b',
            confidence: conf,
            reason: reason);

    test('confident edges are created, others queue with their reason',
        () async {
      final made = await svc.considerEdge('w1', potential(0.8));
      expect(made.edge!.metadata['source'], 'query-time');
      final held = await svc.considerEdge(
          'w1',
          PotentialEdge(
              type: EdgeType.partOf,
              sourceId: 'a',
              targetId: 'z',
              confidence: 0.5,
              reason: UnresolvedReason.missingEntity));
      expect(held.edge, isNull);
      final queue = await svc.unresolved('w1');
      expect(queue.single.reason, UnresolvedReason.missingEntity);
      expect(await edges(EdgeType.partOf), isEmpty);
      expect(await svc.unresolved('w1', reason: UnresolvedReason.lowConfidence),
          isEmpty);
    });

    test('more evidence promotes a queued edge once it clears the threshold',
        () async {
      final held = (await svc.considerEdge('w1', potential(0.4))).unresolved!;
      expect(await svc.reconsider(held.id, 0.6), isNull);
      expect((await c.edges.getUnresolved(held.id))!.confidence, 0.6);
      final edge = await svc.reconsider(held.id, 0.75);
      expect(edge, isNotNull);
      expect(edge!.metadata['source'], 'resolved');
      expect(await svc.unresolved('w1'), isEmpty);
      await expectLater(svc.reconsider('nope', 1), throwsArgumentError);
    });

    test('a person accepts or drops a queued edge', () async {
      final a = (await svc.considerEdge('w1', potential(0.2))).unresolved!;
      final edge = await svc.decide(a.id, accept: true);
      expect(edge!.confidence, EdgeConfidence.high);
      expect(edge.metadata['source'], 'user');
      final b = (await svc.considerEdge(
              'w1',
              PotentialEdge(
                  type: EdgeType.relatesTo,
                  sourceId: 'p',
                  targetId: 'q',
                  confidence: 0.2,
                  reason: UnresolvedReason.needsUserInput)))
          .unresolved!;
      expect(await svc.decide(b.id, accept: false), isNull);
      expect(await svc.unresolved('w1'), isEmpty);
    });

    test('expand walks k hops either way, optionally by type', () async {
      await svc.link(EdgeType.supports, 'e', 'f', workspaceId: 'w1');
      await svc.link(EdgeType.derivedFrom, 's', 'f', workspaceId: 'w1');
      await svc.link(EdgeType.relatesTo, 's', 'far', workspaceId: 'w1');
      final one = await svc.expand(['f'], hops: 1);
      expect(one.nodes, {'f', 'e', 's'});
      final two = await svc.expand(['f'], hops: 2);
      expect(two.nodes, {'f', 'e', 's', 'far'});
      final supportsOnly =
          await svc.expand(['f'], hops: 2, types: {EdgeType.supports});
      expect(supportsOnly.nodes, {'f', 'e'});
    });
  });

  group('edge constraints', () {
    Future<void> refused(Future<Object?> call, String rule) async {
      try {
        await call;
      } on EdgeConstraintError catch (e) {
        expect(e.rule, rule);
        return;
      }
      fail('expected $rule');
    }

    test(
        'ends must be allowed for the type (GE rules), when the kinds are given',
        () async {
      await refused(
          svc.link(EdgeType.extractedFrom, 'a', 'b',
              workspaceId: 'w1',
              fromKind: EdgeNodeKind.fact,
              toKind: EdgeNodeKind.evidence),
          'GE-2');
      await refused(
          svc.link(EdgeType.relatesTo, 'a', 'b',
              workspaceId: 'w1',
              fromKind: EdgeNodeKind.entity,
              toKind: EdgeNodeKind.fact),
          'GE-7');
      await refused(
          svc.link(EdgeType.promotedTo, 'a', 'b',
              workspaceId: 'w1',
              fromKind: EdgeNodeKind.fact,
              toKind: EdgeNodeKind.skill),
          'GE-13');
      // allowed ends pass; unknown kinds are not checked
      await svc.link(EdgeType.extractedFrom, 'fr', 'ev',
          workspaceId: 'w1',
          fromKind: EdgeNodeKind.fragment,
          toKind: EdgeNodeKind.evidence);
      await svc.link(EdgeType.relatesTo, 'x', 'y', workspaceId: 'w1');
      expect(await edges(), hasLength(2));
    });

    test('supersedes, derivedFrom, dependsOn and partOf cannot form a cycle',
        () async {
      for (final (type, rule) in [
        (EdgeType.supersedes, 'CY-1'),
        (EdgeType.derivedFrom, 'CY-2'),
        (EdgeType.dependsOn, 'CY-3'),
        (EdgeType.partOf, 'CY-4'),
      ]) {
        await svc.link(type, 'a', 'b', workspaceId: 'w1');
        await svc.link(type, 'b', 'c', workspaceId: 'w1');
        await refused(svc.link(type, 'c', 'a', workspaceId: 'w1'), rule);
        await refused(svc.link(type, 'a', 'a', workspaceId: 'w1'), rule);
        // a parallel path is not a cycle
        await svc.link(type, 'a', 'c', workspaceId: 'w1');
      }
      // other types may loop
      await svc.link(EdgeType.relatesTo, 'a', 'b', workspaceId: 'w1');
      await svc.link(EdgeType.relatesTo, 'b', 'a', workspaceId: 'w1');
      expect((await edges(EdgeType.relatesTo)), hasLength(2));
    });

    test('a hook that would close a cycle is refused and adds nothing',
        () async {
      await svc.onFactCorrected(fact('f2'), 'f1');
      await expectLater(svc.onFactCorrected(fact('f1'), 'f2'),
          throwsA(isA<EdgeConstraintError>()));
      expect((await edges(EdgeType.supersedes)), hasLength(1));
    });

    test('a contradiction is one edge for both directions', () async {
      await svc.onContradiction('w1', 'a', 'b');
      await svc.onContradiction('w1', 'b', 'a');
      expect((await edges(EdgeType.contradicts)), hasLength(1));
    });
  });

  test('FactGraphRuntime exposes the service', () {
    expect(FactGraphRuntime.inMemory().edgeTriggerService, isNotNull);
  });
}
