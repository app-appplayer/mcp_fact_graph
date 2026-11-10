// The standard-port adapters keep a limit correct when a filter runs after the
// store, and map the values the two sides name differently.

import 'package:mcp_bundle/mcp_bundle.dart' as b;
import 'package:mcp_bundle/src/ports/context_bundle_port.dart' as ctx;
import 'package:mcp_fact_graph/mcp_fact_graph.dart' as fg;
import 'package:mcp_fact_graph/src/adapters/standard/candidates_port_adapter.dart';
import 'package:mcp_fact_graph/src/adapters/standard/context_bundle_port_adapter.dart';
import 'package:mcp_fact_graph/src/ports/storage_port.dart' as sp;
import 'package:test/test.dart';

class _BrokenFacts extends fg.InMemoryFactStorage {
  @override
  Future<List<fg.Fact>> queryFacts(sp.FactQuery query) async =>
      throw StateError('store down');
}

void main() {
  final t0 = DateTime.utc(2026, 6, 1, 12);
  late fg.InMemoryStorageContainer host;
  late fg.FactGraphRuntime rt;

  setUp(() {
    host = fg.InMemoryStorageContainer();
    rt = fg.FactGraphRuntime.fromStorages(host,
        defaultWorkspaceId: 'w1', clock: fg.ManualClock(t0));
  });

  Future<void> addClaim(String id, b.ClaimType type, b.ClaimStatus st,
          {String? subject}) =>
      rt.claims.writeClaims([
        b.Claim(
            id: id,
            workspaceId: 'w1',
            text: id,
            type: type,
            subject: subject,
            status: st,
            evidenceRefs: const [],
            confidence: 0.8)
      ], evidenceRefs: const [
        'e1'
      ]);

  test('claims: a limit over several status queries, and over an entity filter',
      () async {
    await addClaim('c1', b.ClaimType.fact, b.ClaimStatus.supported);
    await addClaim('c2', b.ClaimType.fact, b.ClaimStatus.pending);
    await addClaim('c3', b.ClaimType.fact, b.ClaimStatus.pending);
    final two = await rt.claims.queryClaims(const b.ClaimQuery(
        workspaceId: 'w1',
        statuses: [b.ClaimStatus.supported, b.ClaimStatus.pending],
        limit: 2));
    expect(two, hasLength(2));
    await addClaim('c4', b.ClaimType.fact, b.ClaimStatus.pending,
        subject: 'e9');
    final byEntity = await rt.claims.queryClaims(
        const b.ClaimQuery(workspaceId: 'w1', entityId: 'e9', limit: 1));
    expect(
        byEntity.single.id, 'c4'); // found although it is not among the first
  });

  test(
      'claims: an unknown type name reads as a fact; a status only the engine has reads as pending',
      () async {
    await addClaim('c1', b.ClaimType.fact, b.ClaimStatus.pending);
    expect(
        await rt.claims.queryClaims(
            const b.ClaimQuery(workspaceId: 'w1', types: ['nonsense'])),
        hasLength(1));
    await host.context.saveClaim(fg.VerifiableClaim(
        claimId: 'd1',
        workspaceId: 'w1',
        statement: 's',
        verificationStatus: fg.ClaimStatus.disputed,
        createdAt: t0));
    final all =
        await rt.claims.queryClaims(const b.ClaimQuery(workspaceId: 'w1'));
    expect(all.firstWhere((c) => c.id == 'd1').status, b.ClaimStatus.pending);
  });

  test(
      'facts, entities, runs and patterns keep their limit across several queries or filters',
      () async {
    for (final (id, type) in [('f1', 'a'), ('f2', 'b'), ('f3', 'b')]) {
      await host.facts.saveFact(fg.Fact(
          factId: id,
          workspaceId: 'w1',
          factType: type,
          summary: 's',
          occurredAt: t0,
          candidateId: 'c',
          createdAt: t0));
    }
    expect(
        await rt.facts.queryFacts(
            const b.FactQuery(workspaceId: 'w1', types: ['a', 'b'], limit: 2)),
        hasLength(2));

    for (final (id, type) in [('e1', 'person'), ('e2', 'org'), ('e3', 'org')]) {
      await host.entities.saveEntity(fg.Entity(
          entityId: id,
          workspaceId: 'w1',
          type: type,
          canonicalName: id,
          attributes: {'k': id == 'e3' ? 'x' : 'y'},
          createdAt: t0,
          updatedAt: t0));
    }
    expect(
        await rt.entities.queryEntities(const b.EntityQuery(
            workspaceId: 'w1', types: ['person', 'org'], limit: 2)),
        hasLength(2));
    final byProperty = await rt.entities.queryEntities(const b.EntityQuery(
        workspaceId: 'w1', propertyFilters: {'k': 'x'}, limit: 1));
    expect(byProperty.single.id, 'e3');

    b.RunRecord run(String id, b.RunStatus st, String kind) => b.RunRecord(
        id: id,
        workspaceId: 'w1',
        producerId: 'job',
        producerKind: kind,
        startedAt: t0.add(Duration(seconds: int.parse(id.substring(1)))),
        status: st,
        inputs: const {});
    await rt.runs.writeRun(run('r1', b.RunStatus.running, 'skill'));
    await rt.runs.writeRun(run('r2', b.RunStatus.completed, 'rubric'));
    await rt.runs.writeRun(run('r3', b.RunStatus.completed, 'rubric'));
    expect(
        await rt.runs.queryRuns(const b.RunQuery(
            workspaceId: 'w1',
            statuses: [b.RunStatus.running, b.RunStatus.completed],
            limit: 2)),
        hasLength(2));
    final byKind = await rt.runs.queryRuns(
        const b.RunQuery(workspaceId: 'w1', producerKind: 'rubric', limit: 1));
    expect(byKind, hasLength(1));
    await host.runs.saveRun(fg.Run(
        runId: 'sk',
        jobId: 'job',
        startedAt: t0,
        status: fg.RunStatus.skipped,
        idempotencyKey: 'k',
        input: fg.RunInput(asOf: t0, policyVersion: '1')));
    expect((await rt.runs.getRun('sk'))!.status, b.RunStatus.cancelled);

    b.PatternRecord p(String id, String type) => b.PatternRecord(
        id: id,
        workspaceId: 'w1',
        type: type,
        description: 'd',
        frequency: 1,
        entityIds: const [],
        detectedAt: t0);
    await rt.patterns.storePattern(p('p1', 'a'));
    await rt.patterns.storePattern(p('p2', 'b'));
    await rt.patterns.storePattern(p('p3', 'b'));
    final typed = await rt.patterns.queryPatterns(
        const b.PatternQuery(workspaceId: 'w1', type: 'b', limit: 1));
    expect(typed, hasLength(1));
    expect(typed.single.type, 'b');
  });

  test(
      'candidates: the bundle statuses map to the engine ones; a new one gets an id',
      () async {
    final raw = CandidatesPortAdapter(
        factGraphService: rt.factGraphService,
        candidateStoragePort: host.candidates);
    for (final st in [
      b.CandidateStatus.confirmed,
      b.CandidateStatus.rejected
    ]) {
      await raw.createCandidates([
        b.CandidateRecord(
            id: 'k-${st.name}',
            workspaceId: 'w1',
            type: 'note',
            content: const {'t': 1},
            status: st,
            createdAt: t0)
      ]);
      expect((await host.candidates.getCandidate('k-${st.name}'))!.status.name,
          st.name);
    }
    final ids = await raw.createCandidates([
      b.CandidateRecord(
          id: '',
          workspaceId: 'w1',
          type: 'note',
          content: const {'t': 2},
          createdAt: t0)
    ]);
    expect(ids.single, isNotEmpty);
  });

  test(
      'context bundle: summaries become views; a failing store gives an empty bundle',
      () async {
    await host.facts.saveFact(fg.Fact(
        factId: 'f1',
        workspaceId: 'w1',
        factType: 'x',
        summary: 'lunch',
        occurredAt: t0,
        candidateId: 'c',
        createdAt: t0));
    await host.context.saveSummaryNode(fg.SummaryNode(
        summaryId: 's1',
        workspaceId: 'w1',
        summaryText: 'lunch summary',
        coversFactIds: const ['f1'],
        asOf: t0,
        policyVersion: '1',
        scope: const fg.SummaryScope(scopeType: 'topic'),
        createdAt: t0,
        updatedAt: t0));
    final ok = await rt.contextBundle.buildContextBundle(
        const ctx.ContextBundleRequest(workspaceId: 'w1', query: 'lunch'));
    expect(ok.views.single.id, 's1');

    final broken = ContextBundlePortAdapter(
        contextService: fg.ContextService(
            storage: host.context, factStorage: _BrokenFacts()),
        defaultWorkspaceId: 'w1');
    final empty = await broken.buildContextBundle(ctx.ContextBundleRequest(
        workspaceId: 'w1', query: 'q', asOf: t0, policyVersion: '9'));
    expect(empty.id, startsWith('ctx-empty-'));
    expect(empty.events, isEmpty);
    final plain = await broken.buildContextBundle(
        const ctx.ContextBundleRequest(workspaceId: 'w1', query: 'q'));
    expect(plain.events, isEmpty);
  });
}
