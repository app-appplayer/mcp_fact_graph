// The timeouts of the state machines are applied by a sweep.

import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:mcp_fact_graph/src/ports/storage_port.dart' show FactQuery;
import 'package:test/test.dart';

void main() {
  late InMemoryStorageContainer c;
  late FactGraphRuntime rt;
  late StateTimeoutSweeper sweeper;
  final t0 = DateTime.utc(2026, 6, 1);
  DateTime later(int days, [int hours = 0]) =>
      t0.add(Duration(days: days, hours: hours));

  setUp(() {
    c = InMemoryStorageContainer();
    rt = FactGraphRuntime.fromStorages(c, defaultWorkspaceId: 'w1');
    sweeper = rt.stateTimeoutSweeper!;
  });

  Future<TimeoutSweepResult> sweep(DateTime at) => sweeper.sweep('w1', now: at);

  test('a proposed fragment is rejected after 30 days, not before', () async {
    await c.evidence.saveEvidence(Evidence(
        evidenceId: 'e',
        workspaceId: 'w1',
        sourceType: EvidenceSourceType.text,
        content: 'x',
        contentHash: 'h',
        source: const SourceInfo(name: 's'),
        createdAt: t0,
        ingestedAt: t0));
    await c.evidence.saveFragments([
      Fragment(
          fragmentId: 'f',
          workspaceId: 'w1',
          evidenceId: 'e',
          confidence: 0.8,
          status: FragmentStatus.proposed,
          createdAt: t0)
    ]);
    expect((await sweep(later(29))).applied, isEmpty);
    final r = await sweep(later(31));
    expect(r.moved.single.toString(),
        'fragment/f PROPOSED -> REJECTED (autoReject)');
    final f = (await c.evidence.getFragments('e')).single;
    expect(f.status, FragmentStatus.rejected);
    expect(readStateHistory(f.metadata).single.trigger, 'timeout.autoReject');
    expect(
        (await sweep(later(60))).applied, isEmpty); // rejected is out of scope
  });

  test(
      'candidates: a thin qualifying one is rejected, a confident ready one is confirmed',
      () async {
    Candidate cand(String id, CandidateStatus st, int frags, double conf) =>
        Candidate(
            candidateId: id,
            workspaceId: 'w1',
            objectType: 'action_item',
            confidence: conf,
            status: st,
            resolutionState: st == CandidateStatus.ready
                ? ResolutionState.resolved
                : ResolutionState.unresolved,
            fragmentIds: [for (var i = 0; i < frags; i++) 'fr$i'],
            fields: {
              'description': CandidateField(value: 'call Bo', confidence: conf)
            },
            createdAt: t0,
            updatedAt: t0);
    await c.candidates
        .saveCandidate(cand('thin', CandidateStatus.qualifying, 1, 0.5));
    await c.candidates
        .saveCandidate(cand('fat', CandidateStatus.qualifying, 3, 0.5));
    await c.candidates
        .saveCandidate(cand('sure', CandidateStatus.ready, 2, 0.95));
    await c.candidates
        .saveCandidate(cand('unsure', CandidateStatus.ready, 2, 0.6));
    expect((await sweep(later(6))).applied, isEmpty);
    final r = await sweep(later(8)); // qualifying: 7 days
    expect(r.moved.map((a) => a.entityId), ['thin']);
    expect((await c.candidates.getCandidate('thin'))!.status,
        CandidateStatus.rejected);
    expect((await c.candidates.getCandidate('fat'))!.status,
        CandidateStatus.qualifying);
    final r2 = await sweep(later(15)); // ready: 14 days
    expect(r2.moved.map((a) => a.entityId), ['sure']);
    expect((await c.candidates.getCandidate('sure'))!.status,
        CandidateStatus.confirmed);
    expect((await c.facts.queryFacts(FactQuery(workspaceId: 'w1'))).length, 1);
    expect((await c.candidates.getCandidate('unsure'))!.status,
        CandidateStatus.ready);
  });

  test(
      'a stale summary is escalated once per period; a failed refresh is archived after 7 days',
      () async {
    SummaryNode sum(String id, SummaryStatus st) => SummaryNode(
        summaryId: id,
        workspaceId: 'w1',
        summaryText: 't',
        coversFactIds: const [],
        asOf: t0,
        policyVersion: '1',
        status: st,
        scope: const SummaryScope(scopeType: 'topic'),
        createdAt: t0,
        updatedAt: t0);
    await c.context.saveSummaryNode(sum('stale', SummaryStatus.stale));
    await c.context.saveSummaryNode(sum('fail', SummaryStatus.refreshFail));
    expect((await sweep(t0.add(const Duration(minutes: 30)))).applied, isEmpty);
    var r = await sweep(t0.add(const Duration(hours: 2)));
    expect(r.escalated.single.entityId, 'stale');
    expect(
        (await c.context.getSummaryNode('stale'))!.metadata!['refresh']
            ['priority'],
        isNotNull);
    // not again within the hour
    expect((await sweep(t0.add(const Duration(hours: 2, minutes: 30)))).applied,
        isEmpty);
    expect(
        (await sweep(t0.add(const Duration(hours: 3, minutes: 5))))
            .escalated
            .single
            .entityId,
        'stale');
    r = await sweep(later(8));
    expect(r.moved.single.entityId, 'fail');
    expect((await c.context.getSummaryNode('fail'))!.status,
        SummaryStatus.archived);
  });

  test('claims, patterns, evaluations and profiles', () async {
    await c.context.saveClaim(VerifiableClaim(
        claimId: 'cl',
        workspaceId: 'w1',
        statement: 'x',
        verificationStatus: ClaimStatus.deferred,
        createdAt: t0));
    Pattern pat(String id, double conf) => Pattern(
        patternId: id,
        workspaceId: 'w1',
        name: id,
        description: 'd',
        confidence: conf,
        lastObservedAt: t0,
        createdAt: t0,
        updatedAt: t0);
    await c.skillOps.savePattern(pat('weak', 0.3));
    await c.skillOps.savePattern(pat('strong', 0.8));
    await c.skillOps.saveEvaluationRun(EvaluationRun(
        evaluationId: 'ev',
        workspaceId: 'w1',
        rubricId: 'r',
        rubricVersion: '1',
        policyVersion: '1',
        asOf: t0,
        input: const EvaluationInput(targetType: 'x'),
        status: EvaluationStatus.running,
        createdAt: t0));
    ProfileEntity prof(String id, ProfileEntityStatus st,
            {Map<String, dynamic> meta = const {}}) =>
        ProfileEntity(
            profileId: id,
            workspaceId: 'w1',
            name: id,
            status: st,
            metadata: meta,
            createdAt: t0,
            updatedAt: t0);
    await c.profiles.saveProfile(prof('val', ProfileEntityStatus.validating));
    await c.profiles
        .saveProfile(prof('failNoFix', ProfileEntityStatus.validationFail));
    await c.profiles.saveProfile(prof(
        'failTried', ProfileEntityStatus.validationFail,
        meta: {'fixAttempts': 2}));
    final r = await sweep(later(31));
    final moved = {
      for (final a in r.moved) '${a.entityType}/${a.entityId}': a.target
    };
    expect(moved, {
      'claim/cl': 'REJECTED',
      'pattern/weak': 'REJECTED',
      'evaluation_run/ev': 'TIMEOUT',
      'profile/val': 'VALIDATION_FAIL',
      'profile/failNoFix': 'DEPRECATED',
    });
    expect((await c.skillOps.getPattern('strong'))!.status,
        PatternStatus.proposed);
    expect((await c.profiles.getProfile('failTried'))!.status,
        ProfileEntityStatus.validationFail);
    expect((await c.skillOps.getEvaluationRun('ev'))!.status,
        EvaluationStatus.timeout);
  });

  test('a quarantined evidence is flagged for review once per period',
      () async {
    await c.evidence.saveEvidence(Evidence(
        evidenceId: 'q',
        workspaceId: 'w1',
        sourceType: EvidenceSourceType.text,
        content: 'x',
        contentHash: 'h',
        status: EvidenceStatus.quarantine,
        source: const SourceInfo(name: 's'),
        createdAt: t0,
        ingestedAt: t0));
    expect((await sweep(later(6))).applied, isEmpty);
    expect((await sweep(later(8))).escalated.single.entityId, 'q');
    expect((await c.evidence.getEvidence('q'))!.metadata['needsReview'],
        isNotNull);
    expect((await sweep(later(9))).applied, isEmpty);
  });
}
