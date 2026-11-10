// Every filter of every in-memory store query, clearing, counts and stats.

import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:mcp_fact_graph/src/ports/storage_port.dart';
import 'package:test/test.dart';

void main() {
  final t0 = DateTime.utc(2026, 6, 1, 12);
  final later = t0.add(const Duration(days: 1));
  late InMemoryStorageContainer h;
  setUp(() => h = InMemoryStorageContainer());

  Set<String> ids<T>(Iterable<T> items, String Function(T) id) =>
      items.map(id).toSet();

  test('evidence', () async {
    Evidence e(String id, EvidenceSourceType type, EvidenceStatus st,
            DateTime at) =>
        Evidence(
            evidenceId: id,
            workspaceId: 'w1',
            sourceType: type,
            content: id,
            contentHash: id,
            status: st,
            source: const SourceInfo(name: 's'),
            createdAt: at,
            ingestedAt: at);
    await h.evidence.saveEvidence(
        e('a', EvidenceSourceType.text, EvidenceStatus.pending, t0));
    await h.evidence.saveEvidence(
        e('b', EvidenceSourceType.image, EvidenceStatus.extracted, later));
    Future<Set<String>> q(EvidenceQuery query) async =>
        ids(await h.evidence.queryEvidence(query), (x) => x.evidenceId);
    expect(
        await q(const EvidenceQuery(
            workspaceId: 'w1', status: EvidenceStatus.extracted)),
        {'b'});
    expect(
        await q(EvidenceQuery(
            workspaceId: 'w1', toDate: t0.add(const Duration(hours: 1)))),
        {'a'});
    expect(
        await q(EvidenceQuery(
            workspaceId: 'w1', fromDate: t0.add(const Duration(hours: 1)))),
        {'b'});
    expect(
        await q(const EvidenceQuery(
            workspaceId: 'w1', sourceType: EvidenceSourceType.image)),
        {'b'});
    expect(await q(const EvidenceQuery(workspaceId: 'w1', offset: 1)),
        hasLength(1));
    expect(await q(const EvidenceQuery(workspaceId: 'w1', limit: 1)),
        hasLength(1));
    expect(h.evidence.evidenceCount, 2);
    h.evidence.clear();
    expect(h.evidence.evidenceCount, 0);
  });

  test('candidates', () async {
    Candidate c(String id, CandidateStatus st, double conf,
            {bool issue = false}) =>
        Candidate(
            candidateId: id,
            workspaceId: 'w1',
            objectType: 'expense',
            confidence: conf,
            status: st,
            unresolvedIssues: issue
                ? [
                    UnresolvedIssue(
                        code: 'c',
                        type: IssueType.missingField,
                        description: 'd')
                  ]
                : const [],
            createdAt: t0,
            updatedAt: t0);
    await h.candidates
        .saveCandidate(c('a', CandidateStatus.open, 0.9, issue: true));
    await h.candidates.saveCandidate(c('b', CandidateStatus.ready, 0.2));
    Future<Set<String>> q(CandidateQuery query) async =>
        ids(await h.candidates.queryCandidates(query), (x) => x.candidateId);
    expect(await q(const CandidateQuery(workspaceId: 'w1', minConfidence: 0.5)),
        {'a'});
    expect(await q(const CandidateQuery(workspaceId: 'w1', needsReview: true)),
        {'a'});
    expect(await q(const CandidateQuery(workspaceId: 'w1', offset: 1)),
        hasLength(1));
    expect(await q(const CandidateQuery(workspaceId: 'w1', limit: 1)),
        hasLength(1));
    await h.candidates.updateCandidateStatus('a', CandidateStatus.ready);
    await h.candidates.updateCandidateStatus('missing', CandidateStatus.ready);
    expect(
        (await h.candidates.getCandidate('a'))!.status, CandidateStatus.ready);
    expect(h.candidates.candidateCount, 2);
    h.candidates.clear();
    expect(h.candidates.candidateCount, 0);
  });

  test('entities', () async {
    Entity e(String id, EntityStatus st, double conf) => Entity(
        entityId: id,
        workspaceId: 'w1',
        type: 'person',
        canonicalName: id,
        status: st,
        confidence: conf,
        createdAt: t0,
        updatedAt: t0);
    await h.entities.saveEntity(e('a', EntityStatus.active, 0.9));
    await h.entities.saveEntity(e('b', EntityStatus.archived, 0.2));
    Future<Set<String>> q(EntityQuery query) async =>
        ids(await h.entities.queryEntities(query), (x) => x.entityId);
    expect(
        await q(const EntityQuery(
            workspaceId: 'w1', status: EntityStatus.archived)),
        {'b'});
    expect(await q(const EntityQuery(workspaceId: 'w1', minConfidence: 0.5)),
        {'a'});
    expect(
        await q(const EntityQuery(workspaceId: 'w1', offset: 1)), hasLength(1));
    expect(h.entities.entityCount, 2);
    h.entities.clear();
    expect(h.entities.entityCount, 0);
  });

  test('facts', () async {
    for (final id in ['a', 'b', 'c']) {
      await h.facts.saveFact(Fact(
          factId: id,
          workspaceId: 'w1',
          factType: 'x',
          summary: id,
          occurredAt: t0,
          candidateId: 'c',
          createdAt: t0));
    }
    expect(
        await h.facts.queryFacts(const FactQuery(workspaceId: 'w1', offset: 2)),
        hasLength(1));
    expect(h.facts.factCount, 3);
    h.facts.clear();
    expect(h.facts.factCount, 0);
  });

  test('views', () async {
    View v(String id, ViewStatus st) => View(
        viewId: id,
        workspaceId: 'w1',
        viewType: 'daily',
        title: id,
        period: ViewPeriod(start: t0, end: t0),
        scope: 's',
        status: st,
        computedAt: t0,
        asOf: t0);
    await h.views.saveView(v('a', ViewStatus.current));
    await h.views.saveView(v('b', ViewStatus.stale));
    expect(
        ids(
            await h.views.queryViews(
                const ViewQuery(workspaceId: 'w1', status: ViewStatus.stale)),
            (x) => x.viewId),
        {'b'});
    expect(
        await h.views.queryViews(const ViewQuery(workspaceId: 'w1', limit: 1)),
        hasLength(1));
    expect(h.views.viewCount, 2);
    h.views.clear();
    expect(h.views.viewCount, 0);
  });

  test('context: bundles, claims, summaries', () async {
    InternalContextBundle b(String id, DateTime at) => InternalContextBundle(
        bundleId: id,
        workspaceId: 'w1',
        query: 'q',
        asOf: t0,
        policyVersion: '1',
        createdAt: at);
    await h.context.saveContextBundle(b('a', t0));
    await h.context.saveContextBundle(b('b', later));
    expect(
        ids(
            await h.context.queryContextBundles(ContextBundleQuery(
                workspaceId: 'w1', fromDate: t0.add(const Duration(hours: 1)))),
            (x) => x.bundleId),
        {'b'});
    expect(
        ids(
            await h.context.queryContextBundles(ContextBundleQuery(
                workspaceId: 'w1', toDate: t0.add(const Duration(hours: 1)))),
            (x) => x.bundleId),
        {'a'});
    expect(
        await h.context.queryContextBundles(
            const ContextBundleQuery(workspaceId: 'w1', limit: 1)),
        hasLength(1));

    SummaryNode s(String id) => SummaryNode(
        summaryId: id,
        workspaceId: 'w1',
        summaryText: 't',
        asOf: t0,
        policyVersion: '1',
        scope: const SummaryScope(scopeType: 'entity'),
        createdAt: t0,
        updatedAt: t0);
    await h.context.saveSummaryNode(s('s1'));
    await h.context.saveSummaryNode(s('s2'));
    expect(
        await h.context.querySummaryNodes(
            const SummaryNodeQuery(workspaceId: 'w1', limit: 1)),
        hasLength(1));

    VerifiableClaim c(String id, ClaimType type, ClaimStatus st, double conf,
            String? resp) =>
        VerifiableClaim(
            claimId: id,
            workspaceId: 'w1',
            statement: 's',
            claimType: type,
            verificationStatus: st,
            confidence: conf,
            responseId: resp,
            createdAt: t0);
    await h.context
        .saveClaim(c('a', ClaimType.date, ClaimStatus.supported, 0.9, 'r1'));
    await h.context
        .saveClaim(c('b', ClaimType.amount, ClaimStatus.pending, 0.1, 'r2'));
    Future<Set<String>> q(ClaimQuery query) async =>
        ids(await h.context.queryClaims(query), (x) => x.claimId);
    expect(
        await q(const ClaimQuery(workspaceId: 'w1', claimType: ClaimType.date)),
        {'a'});
    expect(
        await q(const ClaimQuery(
            workspaceId: 'w1', verificationStatus: ClaimStatus.pending)),
        {'b'});
    expect(await q(const ClaimQuery(workspaceId: 'w1', minConfidence: 0.5)),
        {'a'});
    expect(
        await q(const ClaimQuery(workspaceId: 'w1', responseId: 'r2')), {'b'});
    expect(
        await q(const ClaimQuery(workspaceId: 'w1', limit: 1)), hasLength(1));
    expect(h.context.contextBundleCount, 2);
    expect(h.context.summaryNodeCount, 2);
    expect(h.context.claimCount, 2);
    h.context.clear();
    expect(h.context.claimCount, 0);
  });

  test('skill ops', () async {
    Pattern p(String id, PatternStatus st, double conf) => Pattern(
        patternId: id,
        workspaceId: 'w1',
        name: id,
        description: 'd',
        status: st,
        confidence: conf,
        lastObservedAt: t0,
        createdAt: t0,
        updatedAt: t0);
    await h.skillOps.savePattern(p('a', PatternStatus.confirmed, 0.9));
    await h.skillOps.savePattern(p('b', PatternStatus.observed, 0.1));
    expect(
        ids(
            await h.skillOps.queryPatterns(
                const PatternQuery(workspaceId: 'w1', minConfidence: 0.5)),
            (x) => x.patternId),
        {'a'});
    expect(
        await h.skillOps
            .queryPatterns(const PatternQuery(workspaceId: 'w1', limit: 1)),
        hasLength(1));
    expect(
        ids(await h.skillOps.getActivePatterns(), (x) => x.patternId), {'a'});

    Skill s(String id, String name, SkillStatus st) => Skill(
        skillId: id,
        workspaceId: 'w1',
        name: name,
        description: 'd',
        status: st,
        createdAt: t0,
        updatedAt: t0);
    await h.skillOps.saveSkill(s('k1', 'Summarize', SkillStatus.active));
    await h.skillOps.saveSkill(s('k2', 'Translate', SkillStatus.draft));
    expect(
        ids(
            await h.skillOps.querySkills(
                const SkillQuery(workspaceId: 'w1', status: SkillStatus.draft)),
            (x) => x.skillId),
        {'k2'});
    expect(
        ids(
            await h.skillOps.querySkills(
                const SkillQuery(workspaceId: 'w1', namePattern: 'summ')),
            (x) => x.skillId),
        {'k1'});
    expect(
        await h.skillOps
            .querySkills(const SkillQuery(workspaceId: 'w1', limit: 1)),
        hasLength(1));

    Rubric r(String id, RubricStatus st) => Rubric(
        rubricId: id,
        workspaceId: 'w1',
        name: id,
        description: 'd',
        status: st,
        createdAt: t0,
        updatedAt: t0);
    await h.skillOps.saveRubric(r('r1', RubricStatus.active));
    await h.skillOps.saveRubric(r('r2', RubricStatus.draft));
    expect(
        ids(
            await h.skillOps.queryRubrics(const RubricQuery(
                workspaceId: 'w1', status: RubricStatus.draft)),
            (x) => x.rubricId),
        {'r2'});
    expect(
        await h.skillOps
            .queryRubrics(const RubricQuery(workspaceId: 'w1', limit: 1)),
        hasLength(1));

    EvaluationRun e(
            String id, String rubric, EvaluationStatus st, DateTime at) =>
        EvaluationRun(
            evaluationId: id,
            workspaceId: 'w1',
            rubricId: rubric,
            rubricVersion: '1',
            policyVersion: '1',
            asOf: t0,
            idempotencyKey: id,
            status: st,
            createdAt: at,
            metadata: const {'skillId': 'k1'});
    await h.skillOps
        .saveEvaluationRun(e('e1', 'r1', EvaluationStatus.completed, t0));
    await h.skillOps
        .saveEvaluationRun(e('e2', 'r2', EvaluationStatus.failed, later));
    Future<Set<String>> q(EvaluationRunQuery query) async =>
        ids(await h.skillOps.queryEvaluationRuns(query), (x) => x.evaluationId);
    expect(await q(const EvaluationRunQuery(workspaceId: 'w1', rubricId: 'r2')),
        {'e2'});
    expect(
        await q(const EvaluationRunQuery(
            workspaceId: 'w1', status: EvaluationStatus.failed)),
        {'e2'});
    expect(
        await q(EvaluationRunQuery(
            workspaceId: 'w1', fromDate: t0.add(const Duration(hours: 1)))),
        {'e2'});
    expect(
        await q(EvaluationRunQuery(
            workspaceId: 'w1', toDate: t0.add(const Duration(hours: 1)))),
        {'e1'});
    expect(await q(const EvaluationRunQuery(workspaceId: 'w1', limit: 1)),
        hasLength(1));
    expect(await h.skillOps.getEvaluationRunsForSkill('k1'),
        isA<List<EvaluationRun>>());
    expect(h.skillOps.patternCount, 2);
    expect(h.skillOps.skillCount, 2);
    expect(h.skillOps.rubricCount, 2);
    expect(h.skillOps.evaluationRunCount, 2);
    h.skillOps.clear();
    expect(h.skillOps.patternCount, 0);
  });

  test('relations, clusters, classifications', () async {
    Relation r(String id, RelationStatus st) => Relation(
        relationId: id,
        fromEntityId: 'a',
        toEntityId: 'b',
        relationType: 'x',
        status: st,
        workspaceId: 'w1',
        createdAt: t0);
    await h.relations.saveRelation(r('r1', RelationStatus.proposed));
    await h.relations.saveRelation(r('r2', RelationStatus.confirmed));
    expect(
        ids(
            await h.relations.queryRelations(
                const RelationQuery(status: RelationStatus.confirmed)),
            (x) => x.relationId),
        {'r2'});
    expect(await h.relations.queryRelations(const RelationQuery(limit: 1)),
        hasLength(1));
    expect(h.relations.relationCount, 2);
    h.relations.clear();
    expect(h.relations.relationCount, 0);

    FactCluster c(String id, String type, double conf) => FactCluster(
        factClusterId: id,
        factType: type,
        primaryFactId: 'f',
        memberFactIds: const ['f'],
        confidence: conf,
        createdAt: t0,
        updatedAt: t0);
    await h.factClusters.saveFactCluster(c('c1', 'x', 0.9));
    await h.factClusters.saveFactCluster(c('c2', 'y', 0.1));
    Future<Set<String>> q(FactClusterQuery query) async => ids(
        await h.factClusters.queryFactClusters(query), (x) => x.factClusterId);
    expect(await q(const FactClusterQuery(workspaceId: 'w1', factType: 'y')),
        {'c2'});
    expect(
        await q(const FactClusterQuery(workspaceId: 'w1', minConfidence: 0.5)),
        {'c1'});
    expect(await q(const FactClusterQuery(workspaceId: 'w1', limit: 1)),
        hasLength(1));
    h.factClusters.indexFact('f9', 'c1');
    expect((await h.factClusters.getClusterForFact('f9'))!.factClusterId, 'c1');
    await h.factClusters.deleteFactCluster('c1');
    expect(await h.factClusters.getClusterForFact('f9'), isNull);
    expect(h.factClusters.factClusterCount, 1);
    h.factClusters.clear();
    expect(h.factClusters.factClusterCount, 0);

    Classification k(String id, String type, String tax, String cat,
            ClassificationStatus st, double conf) =>
        Classification(
            classificationId: id,
            targetType: type,
            targetId: 't',
            taxonomyId: tax,
            categoryId: cat,
            status: st,
            confidence: conf,
            policyVersion: '1',
            createdAt: t0);
    await h.classifications.saveClassification(
        k('k1', 'fact', 'tax1', 'a', ClassificationStatus.proposed, 0.9));
    await h.classifications.saveClassification(
        k('k2', 'candidate', 'tax2', 'b', ClassificationStatus.confirmed, 0.1));
    Future<Set<String>> qc(ClassificationQuery query) async => ids(
        await h.classifications.queryClassifications(query),
        (x) => x.classificationId);
    expect(
        await qc(const ClassificationQuery(
            workspaceId: 'w1', targetType: 'candidate')),
        {'k2'});
    expect(
        await qc(
            const ClassificationQuery(workspaceId: 'w1', taxonomyId: 'tax1')),
        {'k1'});
    expect(
        await qc(const ClassificationQuery(workspaceId: 'w1', categoryId: 'b')),
        {'k2'});
    expect(
        await qc(const ClassificationQuery(
            workspaceId: 'w1', status: ClassificationStatus.confirmed)),
        {'k2'});
    expect(
        await qc(
            const ClassificationQuery(workspaceId: 'w1', minConfidence: 0.5)),
        {'k1'});
    expect(await qc(const ClassificationQuery(workspaceId: 'w1', limit: 1)),
        hasLength(1));
    await h.classifications.deleteClassification('k1');
    expect(h.classifications.classificationCount, 1);
    h.classifications.clear();
    expect(h.classifications.classificationCount, 0);
  });

  test('policies, automations, runs, artifacts', () async {
    FactPolicy p(String id, PolicyType type, String scope, PolicyStatus st,
            {String? ws}) =>
        FactPolicy(
            policyId: id,
            version: '1',
            type: type,
            scope: scope,
            status: st,
            workspaceId: ws,
            effectiveFrom: t0,
            createdAt: t0);
    await h.policies.savePolicy(p(
        'p1', PolicyType.classification, 's1', PolicyStatus.active,
        ws: 'w1'));
    await h.policies.savePolicy(
        p('p2', PolicyType.evaluation, 's2', PolicyStatus.draft, ws: 'w2'));
    Future<Set<String>> q(PolicyQuery query) async =>
        ids(await h.policies.queryPolicies(query), (x) => x.policyId);
    expect(await q(const PolicyQuery(workspaceId: 'w2')), {'p2'});
    expect(await q(const PolicyQuery(status: PolicyStatus.draft)), {'p2'});
    expect(await q(const PolicyQuery(limit: 1)), hasLength(1));
    expect(h.policies.policyCount, 2);
    h.policies.clear();
    expect(h.policies.policyCount, 0);

    Automation a(String id, AutomationTriggerType t, bool on) => Automation(
        jobId: id,
        name: id,
        trigger: t,
        action: 'a',
        enabled: on,
        createdAt: t0,
        updatedAt: t0);
    await h.automations
        .saveAutomation(a('j1', AutomationTriggerType.schedule, true));
    await h.automations
        .saveAutomation(a('j2', AutomationTriggerType.condition, false));
    Future<Set<String>> qa(AutomationQuery query) async =>
        ids(await h.automations.queryAutomations(query), (x) => x.jobId);
    expect(
        await qa(const AutomationQuery(
            triggerType: AutomationTriggerType.condition)),
        {'j2'});
    expect(await qa(const AutomationQuery(enabled: true)), {'j1'});
    expect(await qa(const AutomationQuery(limit: 1)), hasLength(1));
    await h.automations.deleteAutomation('j1');
    expect(h.automations.automationCount, 1);
    h.automations.clear();
    expect(h.automations.automationCount, 0);

    Run r(String id, String job, RunStatus st, DateTime at) => Run(
        runId: id,
        jobId: job,
        startedAt: at,
        idempotencyKey: id,
        status: st,
        input: RunInput(asOf: t0, policyVersion: '1'));
    await h.runs.saveRun(r('r1', 'j1', RunStatus.success, t0));
    await h.runs.saveRun(r('r2', 'j2', RunStatus.failed, later));
    Future<Set<String>> qr(RunQuery query) async =>
        ids(await h.runs.queryRuns(query), (x) => x.runId);
    expect(await qr(const RunQuery(jobId: 'j2')), {'r2'});
    expect(await qr(const RunQuery(status: RunStatus.failed)), {'r2'});
    expect(
        await qr(RunQuery(fromDate: t0.add(const Duration(hours: 1)))), {'r2'});
    expect(
        await qr(RunQuery(toDate: t0.add(const Duration(hours: 1)))), {'r1'});
    expect(await qr(const RunQuery(limit: 1)), hasLength(1));
    await h.runs.deleteRun('r1');
    expect(h.runs.runCount, 1);
    h.runs.clear();
    expect(h.runs.runCount, 0);

    Artifact art(
            String id, ArtifactType type, String run, DateTime at) =>
        Artifact(
            artifactId: id,
            type: type,
            format: 'json',
            contentRef: 'x',
            meta: {'runId': run},
            workspaceId: 'w1',
            createdAt: at,
            context: GenerationContext(
                asOf: t0, policyVersion: '1', queryHash: 'h'));
    await h.artifacts.saveArtifact(art('a1', ArtifactType.report, 'r1', t0));
    await h.artifacts.saveArtifact(art('a2', ArtifactType.export, 'r2', later));
    Future<Set<String>> qt(ArtifactQuery query) async =>
        ids(await h.artifacts.queryArtifacts(query), (x) => x.artifactId);
    expect(
        await qt(const ArtifactQuery(workspaceId: 'w1', runId: 'r2')), {'a2'});
    expect(
        await qt(
            const ArtifactQuery(workspaceId: 'w1', artifactType: 'export')),
        {'a2'});
    expect(
        await qt(ArtifactQuery(
            workspaceId: 'w1', fromDate: t0.add(const Duration(hours: 1)))),
        {'a2'});
    expect(
        await qt(ArtifactQuery(
            workspaceId: 'w1', toDate: t0.add(const Duration(hours: 1)))),
        {'a1'});
    expect(await qt(const ArtifactQuery(workspaceId: 'w1', limit: 1)),
        hasLength(1));
    expect(ids(await h.artifacts.getArtifactsForRun('r1'), (x) => x.artifactId),
        {'a1'});
    expect(h.artifacts.artifactCount, 2);
    h.artifacts.clear();
    expect(h.artifacts.artifactCount, 0);
  });

  test('extraction rules and validators, classifier memories', () async {
    ExtractionRule r(String id, String field, RuleType type) => ExtractionRule(
        ruleId: id,
        name: id,
        sourceType: 'text',
        targetField: field,
        ruleType: type,
        pattern: 'p',
        createdAt: t0,
        updatedAt: t0);
    await h.extractionRules
        .saveExtractionRule(r('r1', 'amount', RuleType.regex));
    await h.extractionRules
        .saveExtractionRule(r('r2', 'date', RuleType.parser));
    Future<Set<String>> q(ExtractionRuleQuery query) async => ids(
        await h.extractionRules.queryExtractionRules(query), (x) => x.ruleId);
    expect(await q(const ExtractionRuleQuery(targetField: 'date')), {'r2'});
    expect(
        await q(const ExtractionRuleQuery(ruleType: RuleType.regex)), {'r1'});
    expect(await q(const ExtractionRuleQuery(limit: 1)), hasLength(1));
    await h.extractionRules.deleteExtractionRule('r1');
    expect(h.extractionRules.extractionRuleCount, 1);
    h.extractionRules.clear();

    ExtractionValidator v(
            String id, String type, ValidatorSeverity sev, bool on) =>
        ExtractionValidator(
            validatorId: id,
            workspaceId: 'w1',
            factType: type,
            rules: const [],
            severity: sev,
            enabled: on,
            createdAt: t0,
            updatedAt: t0);
    await h.extractionValidators
        .saveExtractionValidator(v('v1', 'x', ValidatorSeverity.error, true));
    await h.extractionValidators.saveExtractionValidator(
        v('v2', 'y', ValidatorSeverity.warning, false));
    Future<Set<String>> qv(ExtractionValidatorQuery query) async => ids(
        await h.extractionValidators.queryExtractionValidators(query),
        (x) => x.validatorId);
    expect(await qv(const ExtractionValidatorQuery(factType: 'y')), {'v2'});
    expect(
        await qv(const ExtractionValidatorQuery(
            severity: ValidatorSeverity.warning)),
        {'v2'});
    expect(await qv(const ExtractionValidatorQuery(enabled: true)), {'v1'});
    expect(await qv(const ExtractionValidatorQuery(limit: 1)), hasLength(1));
    expect(
        (await h.extractionValidators.getExtractionValidator('v1'))!
            .validatorId,
        'v1');
    await h.extractionValidators.deleteExtractionValidator('v1');
    expect(h.extractionValidators.extractionValidatorCount, 1);
    h.extractionValidators.clear();

    ClassifierMemory m(
            String id, String tax, String cat, MemorySource src, double conf) =>
        ClassifierMemory(
            memoryId: id,
            taxonomyId: tax,
            categoryId: cat,
            features: const FeatureVector(),
            source: src,
            confidence: conf,
            policyVersion: '1',
            createdAt: t0,
            lastMatchedAt: t0);
    await h.classifierMemories
        .saveClassifierMemory(m('m1', 'tax1', 'a', MemorySource.llm, 0.9));
    await h.classifierMemories
        .saveClassifierMemory(m('m2', 'tax2', 'b', MemorySource.user, 0.1));
    Future<Set<String>> qm(ClassifierMemoryQuery query) async => ids(
        await h.classifierMemories.queryClassifierMemories(query),
        (x) => x.memoryId);
    expect(await qm(const ClassifierMemoryQuery(taxonomyId: 'tax2')), {'m2'});
    expect(await qm(const ClassifierMemoryQuery(categoryId: 'a')), {'m1'});
    expect(await qm(const ClassifierMemoryQuery(source: MemorySource.user)),
        {'m2'});
    expect(await qm(const ClassifierMemoryQuery(minConfidence: 0.5)), {'m1'});
    expect(await qm(const ClassifierMemoryQuery(limit: 1)), hasLength(1));
    await h.classifierMemories.deleteClassifierMemory('m1');
    expect(h.classifierMemories.classifierMemoryCount, 1);
  });

  test('the container reports counts for everything and clears all', () async {
    await h.facts.saveFact(Fact(
        factId: 'f',
        workspaceId: 'w1',
        factType: 'x',
        summary: 's',
        occurredAt: t0,
        candidateId: 'c',
        createdAt: t0));
    expect(h.stats['facts'], 1);
    expect(
        h.stats.keys,
        containsAll(
            ['evidence', 'classifierMemories', 'extractionValidators']));
    h.clear();
    expect(h.stats['facts'], 0);
  });
}
