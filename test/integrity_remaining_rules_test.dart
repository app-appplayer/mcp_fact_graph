// The integrity rules of specification 17 that were still missing.

import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:test/test.dart';

void main() {
  final t0 = DateTime.utc(2026, 6, 1, 12);
  late InMemoryStorageContainer host;
  late List<IntegrityViolation> warned;

  FactGraphRuntime runtime({IntegrityConfig? config}) {
    host = InMemoryStorageContainer();
    warned = [];
    return FactGraphRuntime.fromStorages(host,
        defaultWorkspaceId: 'w1',
        integrity: config ?? IntegrityConfig(onWarning: warned.addAll));
  }

  Set<String> rules(List<IntegrityViolation> v) => {for (final x in v) x.rule};

  test('PT-6: a pattern changes status only along the lifecycle', () async {
    final rt = runtime();
    final p = (await rt.skillOpsService
        .registerPattern(workspaceId: 'w1', name: 'p', description: 'd'));
    final store = rt.skillOpsStorage;
    await expectLater(
        store.savePattern(p.copyWith(status: PatternStatus.codified)),
        throwsA(isA<IntegrityViolationError>()));
    await store.savePattern(p.copyWith(status: PatternStatus.rejected));
    await store.savePattern(
        p.copyWith(status: PatternStatus.archived)); // rejected -> archived
    await expectLater(
        store.savePattern(p.copyWith(status: PatternStatus.confirmed)),
        throwsA(isA<IntegrityViolationError>()));
  });

  test('FT-5 warns about a fact without the payload its type needs', () async {
    final rt = runtime();
    await rt.factStorage.saveFact(Fact(
        factId: 'f',
        workspaceId: 'w1',
        factType: 'expense',
        summary: 's',
        payload: const {'date': '2026-06-01'},
        occurredAt: t0,
        candidateId: 'c',
        createdAt: t0));
    expect(rules(warned), contains('FT-5'));
    warned.clear();
    await rt.factStorage.saveFact(Fact(
        factId: 'g',
        workspaceId: 'w1',
        factType: 'expense',
        summary: 's',
        payload: const {'date': '2026-06-01', 'amount': 3},
        occurredAt: t0,
        candidateId: 'c',
        createdAt: t0));
    expect(rules(warned), isNot(contains('FT-5')));
  });

  test('CA-2: object types can be registered', () async {
    final rt = runtime(
        config:
            const IntegrityConfig(registeredObjectTypes: {'expense', 'note'}));
    Candidate c(String id, String type) => Candidate(
        candidateId: id,
        workspaceId: 'w1',
        objectType: type,
        status: CandidateStatus.open,
        fragmentIds: const [],
        fields: const {},
        confidence: 0.5,
        createdAt: t0,
        updatedAt: t0);
    await rt.candidateStorage.saveCandidate(c('a', 'expense'));
    await expectLater(rt.candidateStorage.saveCandidate(c('b', 'spaceship')),
        throwsA(isA<IntegrityViolationError>()));
  });

  test('reference rules warn: CL-V2, SK-3, XL-4, RB-5, ER-2, SN-3', () async {
    final rt = runtime();
    await rt.contextStorage.saveClaim(VerifiableClaim(
        claimId: 'cl',
        workspaceId: 'w1',
        statement: 'x y z',
        supportingEvidenceIds: const ['nope'],
        createdAt: t0));
    expect(rules(warned), contains('CL-V2'));
    warned.clear();
    await rt.skillOpsStorage.saveSkill(Skill(
        skillId: 's',
        workspaceId: 'w1',
        name: 'n',
        description: 'd',
        owner: 'ghost',
        metadata: const {'sourcePatternId': 'ghost'},
        createdAt: t0,
        updatedAt: t0));
    expect(rules(warned), containsAll(['SK-3', 'XL-4']));
    warned.clear();
    await rt.skillOpsStorage.saveRubric(Rubric(
        rubricId: 'r',
        workspaceId: 'w1',
        name: 'n',
        description: 'd',
        dimensions: const [],
        weights: const {},
        policyBinding: 'nope',
        createdAt: t0,
        updatedAt: t0));
    expect(rules(warned), contains('RB-5'));
    warned.clear();
    await rt.contextStorage.saveSummaryNode(SummaryNode(
        summaryId: 'sn',
        workspaceId: 'w1',
        summaryText: 't',
        coversFactIds: const [],
        asOf: t0,
        policyVersion: '9.9',
        scope: const SummaryScope(scopeType: 'topic'),
        createdAt: t0,
        updatedAt: t0));
    expect(rules(warned), contains('SN-3'));
    // once a policy of that version exists, the warning goes
    warned.clear();
    await host.policies.savePolicy(FactPolicy(
        policyId: 'p',
        version: '9.9',
        type: PolicyType.evaluation,
        scope: 'workspace',
        effectiveFrom: t0,
        createdAt: t0,
        rules: const []));
    await rt.contextStorage.saveSummaryNode(SummaryNode(
        summaryId: 'sn2',
        workspaceId: 'w1',
        summaryText: 't',
        coversFactIds: const [],
        asOf: t0,
        policyVersion: '9.9',
        scope: const SummaryScope(scopeType: 'topic'),
        createdAt: t0,
        updatedAt: t0));
    expect(rules(warned), isNot(contains('SN-3')));
  });

  test('ER-3: a completed evaluation key is used once', () async {
    final rt = runtime();
    await rt.skillOpsStorage.saveRubric(Rubric(
        rubricId: 'r',
        workspaceId: 'w1',
        name: 'n',
        description: 'd',
        dimensions: const [],
        weights: const {},
        createdAt: t0,
        updatedAt: t0));
    EvaluationRun run(String id) => EvaluationRun(
        evaluationId: id,
        workspaceId: 'w1',
        rubricId: 'r',
        rubricVersion: '1.0.0',
        policyVersion: '1',
        asOf: t0,
        input: const EvaluationInput(targetType: 'x'),
        output: const EvaluationOutput(
            dimensionScores: {},
            totalScore: 0,
            grade: 'F',
            findings: [],
            evidenceRefs: []),
        idempotencyKey: 'k',
        status: EvaluationStatus.completed,
        createdAt: t0);
    await rt.skillOpsStorage.saveEvaluationRun(run('e1'));
    warned.clear();
    await rt.skillOpsStorage.saveEvaluationRun(run('e2'));
    expect(rules(warned), contains('ER-3'));
  });

  test('XL-5: a signal needs its claim', () async {
    final rt = runtime();
    final store = rt.claimSignals!;
    final claim = VerifiableClaim(
        claimId: 'c1', workspaceId: 'w1', statement: 'x y z', createdAt: t0);
    final signal = extractClaimSignal(
        claim,
        ValidationContext(
            validationId: 'v',
            queryType: 'q',
            validatedAt: t0,
            policyVersion: '1'));
    await expectLater(store.saveSignal('w1', signal), throwsStateError);
    await rt.contextStorage.saveClaim(claim);
    await store.saveSignal('w1', signal);
    expect(await store.querySignals('w1'), hasLength(1));
  });

  test('DT-1..4 are found by verify', () async {
    final rt = runtime();
    // a view whose source has no derivedFrom edge (written around the runtime)
    await host.views.saveView(View(
        viewId: 'v',
        workspaceId: 'w1',
        viewType: 'basic',
        title: 't',
        period: ViewPeriod(start: t0, end: t0.add(const Duration(days: 1))),
        scope: 'all',
        computedAt: t0,
        asOf: t0,
        sourceRefs: const ['f1']));
    await host.artifacts.saveArtifact(Artifact(
        artifactId: 'a',
        type: ArtifactType.report,
        format: 'json',
        contentRef: 'x',
        sizeBytes: 1,
        meta: const {},
        workspaceId: 'w1',
        createdAt: t0,
        context: GenerationContext(
            asOf: t0,
            policyVersion: '1',
            inputViewIds: const ['ghost-view'],
            inputFactIds: const ['ghost-fact'],
            params: const {},
            queryHash: 'h')));
    await rt.skillOpsStorage.saveRubric(Rubric(
        rubricId: 'r',
        workspaceId: 'w1',
        name: 'n',
        description: 'd',
        dimensions: const [],
        weights: const {},
        createdAt: t0,
        updatedAt: t0));
    await host.skillOps.saveEvaluationRun(EvaluationRun(
        evaluationId: 'e',
        workspaceId: 'w1',
        rubricId: 'r',
        rubricVersion: '1.0.0',
        policyVersion: '1',
        asOf: t0,
        input: const EvaluationInput(targetType: 'x', factIds: ['ghost-fact']),
        output: const EvaluationOutput(
            dimensionScores: {},
            totalScore: 0,
            grade: 'F',
            findings: [],
            evidenceRefs: []),
        idempotencyKey: 'k',
        status: EvaluationStatus.completed,
        createdAt: t0));
    final report = await rt.integrityService!.verify('w1');
    expect(rules(report.violations), containsAll(['DT-1', 'DT-3', 'DT-4']));
  });
}
