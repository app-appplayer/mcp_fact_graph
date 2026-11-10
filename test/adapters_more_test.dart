// The standard-port adapters: the query filters, conversions and fallbacks
// that the per-adapter tests leave out.

import 'package:mcp_bundle/mcp_bundle.dart' as b;
import 'package:mcp_bundle/src/ports/context_bundle_port.dart' as ctx;
import 'package:mcp_fact_graph/mcp_fact_graph.dart' as fg;
import 'package:mcp_fact_graph/src/adapters/standard/asset_port_adapter.dart';
import 'package:test/test.dart';

void main() {
  final t0 = DateTime.utc(2026, 6, 1, 12);
  late fg.InMemoryStorageContainer host;
  late fg.FactGraphRuntime rt;

  setUp(() {
    host = fg.InMemoryStorageContainer();
    rt = fg.FactGraphRuntime.fromStorages(host,
        defaultWorkspaceId: 'w1', clock: fg.ManualClock(t0));
  });

  test('facts: a period and a type list with a limit', () async {
    for (var i = 0; i < 3; i++) {
      await host.facts.saveFact(fg.Fact(
          factId: 'f$i',
          workspaceId: 'w1',
          factType: i.isEven ? 'a' : 'b',
          summary: 's',
          occurredAt: t0,
          candidateId: 'c',
          createdAt: t0));
    }
    final period = b.Period.absolute(
        start: t0.subtract(const Duration(days: 1)),
        end: t0.add(const Duration(days: 1)));
    expect(
        await rt.facts
            .queryFacts(b.FactQuery(workspaceId: 'w1', period: period)),
        hasLength(3));
    expect(
        await rt.facts.queryFacts(b.FactQuery(
            workspaceId: 'w1',
            types: const ['a', 'b'],
            period: period,
            limit: 2)),
        hasLength(2));
    expect(
        await rt.facts.queryFacts(
            b.FactQuery(workspaceId: 'w1', types: const ['a', 'b'], limit: 1)),
        hasLength(1));
  });

  test('claims: filters by status and type lists, entity and limit', () async {
    Future<void> add(String id, b.ClaimType type, b.ClaimStatus st,
            {String? subject, String? object}) =>
        rt.claims.writeClaims([
          b.Claim(
              id: id,
              workspaceId: 'w1',
              text: id,
              type: type,
              subject: subject,
              object: object,
              status: st,
              evidenceRefs: const [],
              confidence: 0.8)
        ], evidenceRefs: const [
          'e1'
        ]);
    await add('c1', b.ClaimType.date, b.ClaimStatus.supported, subject: 'e1');
    await add('c2', b.ClaimType.amount, b.ClaimStatus.pending, object: 'e1');
    await add('c3', b.ClaimType.fact, b.ClaimStatus.unsupported);
    Future<Set<String>> q(b.ClaimQuery query) async =>
        (await rt.claims.queryClaims(query)).map((c) => c.id).toSet();
    expect(await q(const b.ClaimQuery(workspaceId: 'w1')), {'c1', 'c2', 'c3'});
    expect(
        await q(const b.ClaimQuery(
            workspaceId: 'w1',
            statuses: [b.ClaimStatus.supported, b.ClaimStatus.pending])),
        {'c1', 'c2'});
    expect(
        await q(
            const b.ClaimQuery(workspaceId: 'w1', types: ['date', 'amount'])),
        {'c1', 'c2'});
    expect(
        await q(const b.ClaimQuery(
            workspaceId: 'w1',
            statuses: [b.ClaimStatus.supported],
            types: ['date'])),
        {'c1'});
    expect(
        await q(const b.ClaimQuery(
            workspaceId: 'w1', types: ['date', 'amount'], entityId: 'e1')),
        {'c1', 'c2'});
    expect(
        await q(const b.ClaimQuery(
            workspaceId: 'w1',
            statuses: [
              b.ClaimStatus.supported,
              b.ClaimStatus.pending,
              b.ClaimStatus.unsupported
            ],
            limit: 2)),
        hasLength(2));
    expect(
        await q(const b.ClaimQuery(
            workspaceId: 'w1', types: ['date', 'amount', 'fact'], limit: 1)),
        hasLength(1));
    expect(
        await q(const b.ClaimQuery(workspaceId: 'w1', limit: 1)), hasLength(1));
  });

  test('entities: types, property filters, limit, merge', () async {
    fg.Entity e(String id, String type, Map<String, dynamic> attrs) =>
        fg.Entity(
            entityId: id,
            workspaceId: 'w1',
            type: type,
            canonicalName: 'Name $id',
            attributes: attrs,
            createdAt: t0,
            updatedAt: t0);
    await host.entities.saveEntity(e('a', 'person', {'city': 'Seoul'}));
    await host.entities.saveEntity(e('b', 'person', {'city': 'Busan'}));
    await host.entities.saveEntity(e('c', 'organization', {'city': 'Seoul'}));
    Future<Set<String>> q(b.EntityQuery query) async =>
        (await rt.entities.queryEntities(query)).map((x) => x.id).toSet();
    expect(
        await q(const b.EntityQuery(
            workspaceId: 'w1', propertyFilters: {'city': 'Seoul'})),
        {'a', 'c'});
    expect(
        await q(const b.EntityQuery(
            workspaceId: 'w1',
            types: ['person'],
            propertyFilters: {'city': 'Seoul'})),
        {'a'});
    expect(await q(const b.EntityQuery(workspaceId: 'w1', limit: 1)),
        hasLength(1));
    expect(
        await q(const b.EntityQuery(
            workspaceId: 'w1', types: ['person', 'organization'], limit: 2)),
        hasLength(2));
    expect(
        await q(const b.EntityQuery(
            workspaceId: 'w1', types: ['person'], propertyFilters: {})),
        {'a', 'b'});
    expect((await rt.entities.mergeEntities('a', 'a')).id, 'a');
    await expectLater(rt.entities.mergeEntities('zz', 'zz'), throwsStateError);
    expect((await rt.entities.mergeEntities('a', 'b')).id, 'a');
  });

  test('candidates: confirm with a reviewer, status mapping, pending',
      () async {
    final c = await rt.factGraphService.createCandidate(
        workspaceId: 'w1',
        objectType: 'expense',
        fragments: const [],
        fields: {'amount': 5, 'date': '2026-05-30'});
    await rt.candidates.confirmCandidate(c.candidateId, reviewerId: 'rev');
    final after = (await host.candidates.getCandidate(c.candidateId))!;
    expect(after.auditTrail.any((a) => a.action == 'confirmed'), isTrue);
    final c2 = await rt.factGraphService.createCandidate(
        workspaceId: 'w1',
        objectType: 'expense',
        fragments: const [],
        fields: {'amount': 5, 'date': '2026-05-30'});
    await rt.candidates.confirmCandidate(c2.candidateId);
    expect(await rt.candidates.getPendingCandidates('w1', limit: 5), isEmpty);
    for (final st in [
      fg.CandidateStatus.promoted,
      fg.CandidateStatus.rejected,
      fg.CandidateStatus.orphaned,
      fg.CandidateStatus.qualifying
    ]) {
      await host.candidates.saveCandidate(
          after.copyWith(candidateId: 'x-${st.name}', status: st));
    }
    await rt.candidates.rejectCandidate('x-qualifying', 'no', reviewerId: 'r');
  });

  test('patterns: filters on the bundle metadata and limit', () async {
    b.PatternRecord p(String id, String type, int freq, List<String> entities,
            String description) =>
        b.PatternRecord(
            id: id,
            workspaceId: 'w1',
            type: type,
            description: description,
            frequency: freq,
            entityIds: entities,
            detectedAt: t0);
    await rt.patterns.storePattern(p('p1', 'temporal', 5, ['e1'], 'x' * 80));
    await rt.patterns.storePattern(p('p2', 'spatial', 1, [], 'short'));
    Future<Set<String>> q(b.PatternQuery query) async =>
        (await rt.patterns.queryPatterns(query)).map((x) => x.id).toSet();
    expect(await q(const b.PatternQuery(workspaceId: 'w1', type: 'spatial')),
        {'p2'});
    expect(await q(const b.PatternQuery(workspaceId: 'w1', entityId: 'e1')),
        {'p1'});
    expect(await q(const b.PatternQuery(workspaceId: 'w1', minFrequency: 3)),
        {'p1'});
    expect(await q(const b.PatternQuery(workspaceId: 'w1', limit: 1)),
        hasLength(1));
    expect((await host.skillOps.getPattern('p1'))!.name.length, 60);
  });

  test('summaries: found by scope entity, refreshed again', () async {
    await host.context.saveSummaryNode(fg.SummaryNode(
        summaryId: 'own-id',
        workspaceId: 'w1',
        summaryText: 't',
        asOf: t0,
        policyVersion: '1',
        scope: const fg.SummaryScope(scopeType: 'overview', entityId: 'e1'),
        createdAt: t0,
        updatedAt: t0));
    expect((await rt.summaries.getSummary('e1', 'overview'))!.id, 'own-id');
    expect(await rt.summaries.getSummary('zz', 'overview'), isNull);
    final first = await rt.summaries.refreshSummary('e2', 'overview');
    final second = await rt.summaries.refreshSummary('e2', 'overview');
    expect(second.id, first.id);
  });

  test(
      'context bundle: a failing build falls back to an empty bundle; views from summaries',
      () async {
    await host.context.saveSummaryNode(fg.SummaryNode(
        summaryId: 's1',
        workspaceId: 'w1',
        summaryText: 'lunch summary',
        coversFactIds: const [],
        asOf: t0,
        policyVersion: '1',
        scope: const fg.SummaryScope(scopeType: 'topic'),
        status: fg.SummaryStatus.active,
        createdAt: t0,
        updatedAt: t0));
    await host.facts.saveFact(fg.Fact(
        factId: 'f1',
        workspaceId: 'w1',
        factType: 'x',
        summary: 'lunch',
        occurredAt: t0,
        candidateId: 'c',
        createdAt: t0));
    final ok = await rt.contextBundle.buildContextBundle(
        const ctx.ContextBundleRequest(workspaceId: 'w1', query: 'lunch'));
    expect(ok.id, isNotEmpty);
    final bad = await rt.contextBundle.buildContextBundle(
        ctx.ContextBundleRequest(
            workspaceId: 'w1',
            query: 'q',
            asOf: t0,
            policyVersion: '9',
            budget: const ctx.ContextBudget(maxTokens: -1)));
    expect(bad.events, isA<List>());
  });

  test('assets: every format, bytes and a stream', () async {
    final adapter = AssetPortAdapter(artifactStoragePort: host.artifacts);
    for (final fmt in [
      'json',
      'md',
      'markdown',
      'html',
      'pdf',
      'csv',
      'other'
    ]) {
      await host.artifacts.saveArtifact(fg.Artifact(
          artifactId: 'a-$fmt',
          type: fg.ArtifactType.report,
          format: fmt,
          contentRef: 'ref-$fmt',
          workspaceId: 'w1',
          createdAt: t0,
          context: fg.GenerationContext(
              asOf: t0, policyVersion: '1', queryHash: 'h')));
      final a = await adapter.getAsset('a-$fmt');
      expect(a.mimeType, isNotEmpty);
    }
    expect((await adapter.getAsset('a-md')).mimeType, 'text/markdown');
    expect((await adapter.getAsset('a-html')).mimeType, 'text/html');
    expect((await adapter.getAsset('a-pdf')).mimeType, 'application/pdf');
    expect((await adapter.getAsset('a-csv')).mimeType, 'text/csv');
    expect((await adapter.getAsset('a-other')).mimeType,
        'application/octet-stream');
    final chunks = await adapter.streamAsset('a-json').toList();
    expect(chunks.single, isNotEmpty);
    await expectLater(adapter.getAsset('nope'), throwsA(anything));
    final strAdapter = AssetPortAdapter(
        artifactStoragePort: host.artifacts,
        bytesResolver: (a) async => <int>[1, 2]);
    expect((await strAdapter.streamAsset('a-json').toList()).single, [1, 2]);
  });

  test('runs: queries by status, kind, time, limit; conversions', () async {
    b.RunRecord run(String id, b.RunStatus st, String kind,
            {Map<String, dynamic>? outputs}) =>
        b.RunRecord(
            id: id,
            workspaceId: 'w1',
            producerId: 'job',
            producerKind: kind,
            startedAt: t0.add(Duration(seconds: int.parse(id.substring(1)))),
            status: st,
            inputs: {'a': id},
            outputs: outputs);
    for (final r in [
      run('r1', b.RunStatus.running, 'skill'),
      run('r2', b.RunStatus.completed, 'skill', outputs: {'score': 1}),
      run('r3', b.RunStatus.failed, 'rubric'),
      run('r4', b.RunStatus.blocked, 'skill'),
      run('r5', b.RunStatus.cancelled, 'skill'),
    ]) {
      await rt.runs.writeRun(r);
    }
    Future<Set<String>> q(b.RunQuery query) async =>
        (await rt.runs.queryRuns(query)).map((x) => x.id).toSet();
    expect(await q(const b.RunQuery(workspaceId: 'w1')), hasLength(5));
    expect(
        await q(const b.RunQuery(
            workspaceId: 'w1', producerId: 'job', startedAfter: null)),
        hasLength(5));
    expect(
        await q(b.RunQuery(
            workspaceId: 'w1',
            startedAfter: t0.subtract(const Duration(days: 1)),
            startedBefore: t0.add(const Duration(days: 1)))),
        hasLength(5));
    expect(
        await q(const b.RunQuery(
            workspaceId: 'w1',
            statuses: [b.RunStatus.failed, b.RunStatus.completed])),
        {'r2', 'r3', 'r5'});
    expect(await q(const b.RunQuery(workspaceId: 'w1', producerKind: 'rubric')),
        {'r3'});
    expect(
        await q(const b.RunQuery(
            workspaceId: 'w1',
            statuses: [b.RunStatus.running, b.RunStatus.failed],
            limit: 1)),
        hasLength(1));
    expect(
        await q(const b.RunQuery(workspaceId: 'w1', limit: 2)), hasLength(2));
    expect((await rt.runs.getRun('r2'))!.outputs, {'score': 1});
    expect((await rt.runs.getRun('r4'))!.status, b.RunStatus.blocked);
    expect((await rt.runs.getRun('r5'))!.status, b.RunStatus.cancelled);
    expect(await rt.runs.getRun('zz'), isNull);
  });
}
