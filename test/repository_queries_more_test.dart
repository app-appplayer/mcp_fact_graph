// The remaining repository lookups of the storage contract.

import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:test/test.dart';

void main() {
  final t0 = DateTime.utc(2026, 6, 1, 12);
  late InMemoryStorageContainer h;
  setUp(() => h = InMemoryStorageContainer());

  group('evidence fragments', () {
    Future<void> seed() async {
      for (final id in ['e1', 'e2']) {
        await h.evidence.saveEvidence(Evidence(
            evidenceId: id,
            workspaceId: 'w1',
            sourceType: EvidenceSourceType.text,
            content: id,
            contentHash: id,
            source: const SourceInfo(name: 's'),
            createdAt: t0,
            ingestedAt: t0));
      }
      await h.evidence.saveFragments([
        Fragment(
            fragmentId: 'f1',
            workspaceId: 'w1',
            evidenceId: 'e1',
            confidence: 0.9,
            createdAt: t0),
        Fragment(
            fragmentId: 'f2',
            workspaceId: 'w1',
            evidenceId: 'e1',
            confidence: 0.3,
            status: FragmentStatus.rejected,
            createdAt: t0),
        Fragment(
            fragmentId: 'f3',
            workspaceId: 'w1',
            evidenceId: 'e2',
            confidence: 0.8,
            createdAt: t0),
      ]);
    }

    test('by evidence, filtered, batch, status update', () async {
      await seed();
      expect(await h.evidence.findByEvidenceId('e1'), hasLength(2));
      expect(await h.evidence.queryFragments('w1'), hasLength(3));
      expect(
          (await h.evidence.queryFragments('w1', evidenceId: 'e2'))
              .single
              .fragmentId,
          'f3');
      expect(
          await h.evidence.queryFragments('w1', evidenceId: 'nope'), isEmpty);
      expect(
          await h.evidence
              .queryFragments('w1', status: FragmentStatus.rejected),
          hasLength(1));
      expect(await h.evidence.queryFragments('w1', minConfidence: 0.85),
          hasLength(1));
      expect(
          await h.evidence.queryFragments('w1', extractor: ExtractorType.llm),
          isEmpty);
      final made = await h.evidence.createBatch([
        Fragment(
            fragmentId: 'f4',
            workspaceId: 'w1',
            evidenceId: 'e2',
            confidence: 0.5,
            createdAt: t0),
      ]);
      expect(made, hasLength(1));
      final updated = await h.evidence
          .updateFragmentStatus('e2', 'f4', FragmentStatus.rejected);
      expect(updated.status, FragmentStatus.rejected);
      await expectLater(
          h.evidence.updateFragmentStatus('e2', 'zz', FragmentStatus.rejected),
          throwsArgumentError);
    });
  });

  test('candidates', () async {
    Candidate c(String id,
            {CandidateStatus status = CandidateStatus.ready,
            List<EntityLink> links = const [],
            ResolutionState? res}) =>
        Candidate(
            candidateId: id,
            workspaceId: 'w1',
            objectType: 'expense',
            confidence: 0.5,
            status: status,
            links: links,
            createdAt: t0,
            updatedAt: t0);
    await h.candidates
        .saveCandidate(c('a', links: [EntityLink(entityId: 'e1', role: 'x')]));
    await h.candidates.saveCandidate(c('b', status: CandidateStatus.open));
    expect((await h.candidates.findByEntityLink('w1', 'e1')).single.candidateId,
        'a');
    expect((await h.candidates.findReady('w1')).single.candidateId, 'a');
    expect(await h.candidates.findReady('w1', limit: 0), isEmpty);
    expect(await h.candidates.findUnresolved('w1'), isA<List<Candidate>>());
    expect((await h.candidates.updateStatus('b', CandidateStatus.ready)).status,
        CandidateStatus.ready);
    final entry = AuditEntry(timestamp: t0, action: 'note');
    expect((await h.candidates.addAuditEntry('a', entry)).auditTrail,
        hasLength(1));
    final merged = await h.candidates.mergeFields('a', {'amount': 5}, entry);
    expect(merged.fields['amount']!.value, 5);
    for (final f in [
      () => h.candidates.updateStatus('zz', CandidateStatus.ready),
      () => h.candidates.addAuditEntry('zz', entry),
      () => h.candidates.mergeFields('zz', {}, entry),
    ]) {
      await expectLater(f(), throwsArgumentError);
    }
  });

  test('entities and relations: filters, types and missing records', () async {
    await h.entities.saveEntity(Entity(
        entityId: 'e1',
        workspaceId: 'w1',
        type: 'person',
        canonicalName: 'Kim',
        createdAt: t0,
        updatedAt: t0));
    await h.entities.saveEntity(Entity(
        entityId: 'e2',
        workspaceId: 'w1',
        type: 'organization',
        canonicalName: 'Kim Corp',
        createdAt: t0,
        updatedAt: t0));
    expect(await h.entities.searchEntities('Kim'), hasLength(2));
    expect(
        (await h.entities.searchEntities('Kim', type: 'person'))
            .single
            .entityId,
        'e1');
    expect(
        (await h.entities.findByCanonicalName('w1', 'kim', type: 'person'))!
            .entityId,
        'e1');
    expect(
        await h.entities.findByCanonicalName('w1', 'kim', type: 'organization'),
        isNull);
    expect(await h.entities.queryByType('w1', 'person', limit: 1, offset: 0),
        hasLength(1));
    expect((await h.entities.addAlias('e1', 'K')).aliases, ['K']);
    expect(
        (await h.entities.addAlias('e1', 'K')).aliases, ['K']); // already there
    await expectLater(h.entities.addAlias('zz', 'x'), throwsArgumentError);

    await h.relations.saveRelation(Relation(
        relationId: 'r',
        fromEntityId: 'e1',
        toEntityId: 'e2',
        relationType: 'worksFor',
        workspaceId: 'w1',
        createdAt: t0));
    expect(await h.relations.findFromEntity('e1', relationType: 'worksFor'),
        hasLength(1));
    expect(
        await h.relations.findFromEntity('e1', relationType: 'other'), isEmpty);
    expect(await h.relations.findToEntity('e2', relationType: 'worksFor'),
        hasLength(1));
    expect(
        await h.relations.findToEntity('e2', relationType: 'other'), isEmpty);
    await expectLater(
        h.relations.updateRelationStatus('zz', RelationStatus.confirmed),
        throwsArgumentError);
  });

  test('facts by entity reference, and every aggregate kind', () async {
    Fact f(String id, num amount, String group) => Fact(
        factId: id,
        workspaceId: 'w1',
        factType: 'expense',
        summary: id,
        payload: {'amount': amount, 'g': group},
        occurredAt: t0,
        candidateId: 'c',
        entityRefs: const ['e1'],
        createdAt: t0);
    await h.facts.saveFact(f('a', 10, 'x'));
    await h.facts.saveFact(f('b', 30, 'x'));
    await h.facts.saveFact(f('c', 2, 'y'));
    expect(await h.facts.findByEntityRef('e1'), hasLength(3));
    expect(await h.facts.findSuperseding('w1', 'zz'), isNull);
    final r = await h.facts.aggregate('w1',
        factType: 'expense',
        startDate: t0.subtract(const Duration(days: 1)),
        endDate: t0.add(const Duration(days: 1)),
        groupBy: const [
          'g'
        ],
        metrics: const [
          AggregateMetric(
              field: 'amount', type: AggregateType.avg, alias: 'avg'),
          AggregateMetric(
              field: 'amount', type: AggregateType.min, alias: 'min'),
          AggregateMetric(
              field: 'nothing', type: AggregateType.avg, alias: 'a2'),
          AggregateMetric(
              field: 'nothing', type: AggregateType.min, alias: 'm2'),
          AggregateMetric(
              field: 'nothing', type: AggregateType.max, alias: 'x2'),
        ]);
    expect(r['x']['avg'], 20.0);
    expect(r['x']['min'], 10.0);
    expect(r['x']['a2'], 0.0);
    expect(r['x']['m2'], isNull);
    expect(r['x']['x2'], isNull);
  });

  test('classifications, policies, views, automations, runs, clusters',
      () async {
    await h.classifications.saveClassification(Classification(
        classificationId: 'c1',
        targetType: 'fact',
        targetId: 'f1',
        taxonomyId: 'tax',
        categoryId: 'a',
        policyVersion: '1',
        createdAt: t0));
    expect(await h.classifications.findByTarget('fact', 'f1'), hasLength(1));
    expect(await h.classifications.findByTaxonomy('w1', 'tax'),
        isA<List<Classification>>());
    expect(
        await h.classifications.findByTaxonomy('w1', 'tax',
            status: ClassificationStatus.confirmed, limit: 5),
        isA<List<Classification>>());
    expect(
        (await h.classifications.updateClassificationStatus(
                'c1', ClassificationStatus.confirmed))
            .status,
        ClassificationStatus.confirmed);
    await expectLater(
        h.classifications
            .updateClassificationStatus('zz', ClassificationStatus.confirmed),
        throwsArgumentError);

    await h.policies.savePolicy(FactPolicy(
        policyId: 'p',
        version: '1',
        type: PolicyType.classification,
        scope: 's',
        effectiveFrom: t0,
        createdAt: t0));
    expect(await h.policies.findActive(PolicyType.classification, 's'),
        isA<FactPolicy?>());
    expect((await h.policies.findByVersion('p', '1'))!.version, '1');
    expect(await h.policies.listVersions('p'), hasLength(1));

    View view(String id, DateTime computed) => View(
        viewId: id,
        workspaceId: 'w1',
        viewType: 'daily',
        title: id,
        period: ViewPeriod(start: t0, end: t0),
        scope: 's',
        computedAt: computed,
        asOf: t0);
    final made = await h.views.findOrCreate('w1',
        viewType: 'daily',
        period: ViewPeriod(start: t0, end: t0),
        asOf: t0,
        scope: 's',
        createFn: () async => view('v1', t0));
    expect(made.viewId, 'v1');
    final again = await h.views.findOrCreate('w1',
        viewType: 'daily',
        period: ViewPeriod(start: t0, end: t0),
        asOf: t0,
        scope: 's',
        createFn: () async => view('v2', t0));
    expect(again.viewId, 'v1'); // found, not recreated
    expect(
        await h.views.find('w1',
            viewType: 'daily',
            period: ViewPeriod(start: t0, end: t0),
            asOf: t0.add(const Duration(days: 1))),
        isNull);
    expect(await h.views.deleteOlderThan('w1', t0.add(const Duration(days: 1))),
        1);
    expect(await h.views.deleteOlderThan('w1', t0), 0);

    await h.automations.saveAutomation(Automation(
        jobId: 'j',
        name: 'n',
        trigger: AutomationTriggerType.schedule,
        action: 'a',
        nextRunAt: t0,
        createdAt: t0,
        updatedAt: t0));
    await h.automations.saveAutomation(Automation(
        jobId: 'later',
        name: 'n',
        trigger: AutomationTriggerType.schedule,
        action: 'a',
        nextRunAt: t0.add(const Duration(days: 1)),
        createdAt: t0,
        updatedAt: t0));
    await h.automations.saveAutomation(Automation(
        jobId: 'never',
        name: 'n',
        trigger: AutomationTriggerType.schedule,
        action: 'a',
        createdAt: t0,
        updatedAt: t0));
    expect(await h.automations.findEnabled(), hasLength(3));
    expect((await h.automations.findDue(t0)).map((a) => a.jobId), ['j']);
    expect((await h.automations.setEnabled('j', false)).enabled, isFalse);
    await expectLater(
        h.automations.setEnabled('zz', true), throwsArgumentError);

    Run run(String id, DateTime at, RunStatus status) => Run(
        runId: id,
        jobId: 'j',
        startedAt: at,
        idempotencyKey: id,
        status: status,
        workspaceId: 'w1',
        input: RunInput(asOf: t0, policyVersion: '1'));
    await h.runs.saveRun(run('r1', t0, RunStatus.success));
    await h.runs
        .saveRun(run('r2', t0.add(const Duration(hours: 1)), RunStatus.failed));
    expect((await h.runs.findByJobId('j')).first.runId, 'r2');
    expect((await h.runs.findLatest('j'))!.runId, 'r2');
    expect(await h.runs.findLatest('none'), isNull);
    expect(
        (await h.runs.findByStatus('w1', RunStatus.failed)).single.runId, 'r2');

    await h.factClusters.saveFactCluster(FactCluster(
        factClusterId: 'fc',
        factType: 'expense',
        primaryFactId: 'f1',
        memberFactIds: const ['f1', 'f2'],
        createdAt: t0,
        updatedAt: t0));
    expect((await h.factClusters.findByMemberFact('f2'))!.factClusterId, 'fc');
    expect(await h.factClusters.findByFactType('w1', 'expense'), hasLength(1));
    expect(await h.factClusters.findByFactType('w1', 'other'), isEmpty);
    expect(
        await h.factClusters
            .findByFactType('w1', 'expense', status: FactClusterStatus.active),
        hasLength(1));
  });

  test('artifacts by type and context, bulk deletion', () async {
    Artifact a(String id, ArtifactType type, String hash) => Artifact(
        artifactId: id,
        type: type,
        format: 'json',
        contentRef: 'x',
        workspaceId: 'w1',
        createdAt: t0,
        context:
            GenerationContext(asOf: t0, policyVersion: '1', queryHash: hash));
    await h.artifacts.saveArtifact(a('a1', ArtifactType.report, 'h1'));
    await h.artifacts.saveArtifact(a('a2', ArtifactType.snapshot, 'h2'));
    expect(
        (await h.artifacts.findByType('w1', ArtifactType.report))
            .single
            .artifactId,
        'a1');
    expect(
        (await h.artifacts.findByContext('w1', asOf: t0, queryHash: 'h2'))
            .single
            .artifactId,
        'a2');
    expect(
        await h.artifacts
            .findByContext('w1', asOf: t0.add(const Duration(days: 1))),
        isEmpty);
    expect(await h.artifacts.findByContext('w1', queryHash: 'zz'), isEmpty);
    expect(await h.artifacts.deleteMany(['a1', 'a2']), 2);
  });

  test('summaries: status filters, stale, active, claims and bundles',
      () async {
    SummaryNode s(String id, SummaryStatus st, DateTime asOf) => SummaryNode(
        summaryId: id,
        workspaceId: 'w1',
        summaryText: 't',
        coversFactIds: const ['f1'],
        asOf: asOf,
        policyVersion: '1',
        status: st,
        scope: const SummaryScope(scopeType: 'entity', entityId: 'e1'),
        createdAt: t0,
        updatedAt: t0);
    await h.context.saveSummaryNode(s('old', SummaryStatus.active, t0));
    await h.context.saveSummaryNode(
        s('new', SummaryStatus.active, t0.add(const Duration(days: 1))));
    await h.context.saveSummaryNode(s('stale', SummaryStatus.stale, t0));
    expect(
        await h.context.findByScope('w1',
            scopeType: 'entity', status: SummaryStatus.stale),
        hasLength(1));
    expect((await h.context.findStale('w1')).single.summaryId, 'stale');
    expect(await h.context.findStale('w1', limit: 0), isEmpty);
    expect(
        (await h.context.findActive('w1', scopeType: 'entity', entityId: 'e1'))!
            .summaryId,
        'new');
    expect(await h.context.findActive('w1', scopeType: 'none'), isNull);
    expect(await h.context.getSupersedesChain('nope'), isEmpty);

    await h.context.saveClaim(VerifiableClaim(
        claimId: 'c1',
        workspaceId: 'w1',
        statement: 's',
        responseId: 'resp',
        verificationStatus: ClaimStatus.supported,
        createdAt: t0));
    await h.context.saveClaim(VerifiableClaim(
        claimId: 'c2', workspaceId: 'w1', statement: 's', createdAt: t0));
    expect(
        (await h.context.findClaimsByStatus('w1', ClaimStatus.supported))
            .single
            .claimId,
        'c1');
    expect(
        await h.context
            .findClaimsByStatus('w1', ClaimStatus.pending, offset: 1),
        isEmpty);
    expect((await h.context.findClaimsBySource('w1', 'resp')).single.claimId,
        'c1');

    await h.context.saveContextBundle(InternalContextBundle(
        bundleId: 'b1',
        workspaceId: 'w1',
        query: 'q',
        asOf: t0,
        policyVersion: '1',
        createdAt: t0));
    await h.context.saveContextBundle(InternalContextBundle(
        bundleId: 'b2',
        workspaceId: 'w1',
        query: 'q',
        asOf: t0,
        policyVersion: '1',
        createdAt: t0.add(const Duration(hours: 1))));
    expect((await h.context.findRecentBundles('w1')).first.bundleId, 'b2');
  });

  test('skill ops: patterns, skills, rubrics, evaluations', () async {
    Pattern p(String id, PatternScope scope, PatternStatus st, double conf,
            {List<String> facts = const [],
            Map<String, dynamic> features = const {},
            DateTime? updated}) =>
        Pattern(
            patternId: id,
            workspaceId: 'w1',
            name: id,
            description: 'd',
            scope: scope,
            status: st,
            confidence: conf,
            supportingFactIds: facts,
            features: features,
            lastObservedAt: t0,
            createdAt: t0,
            updatedAt: updated ?? t0);
    await h.skillOps.savePattern(p(
        'p1', PatternScope.person, PatternStatus.confirmed, 0.9,
        facts: ['f1'], features: {'k': 'v'}));
    await h.skillOps.savePattern(p(
        'p2', PatternScope.team, PatternStatus.deprecated, 0.4,
        updated: t0.subtract(const Duration(days: 40))));
    expect(
        await h.skillOps.findPatternsByScope('w1', PatternScope.person,
            status: PatternStatus.confirmed, minConfidence: 0.5),
        hasLength(1));
    expect(
        await h.skillOps.findPatternsByScope('w1', PatternScope.person,
            status: PatternStatus.observed),
        isEmpty);
    expect(
        await h.skillOps.findPatternsByScope('w1', PatternScope.person,
            minConfidence: 0.95),
        isEmpty);
    expect(await h.skillOps.findBySupportingFacts('w1', ['f1']), hasLength(1));
    expect(
        await h.skillOps.findMatchingFeatures('w1', {'k': 'v'}), hasLength(1));
    expect(
        await h.skillOps
            .findMatchingFeatures('w1', {'k': 'v'}, scope: PatternScope.team),
        isEmpty);
    final upd = await h.skillOps.updatePatternConfidence('p1', 0.5, t0);
    expect(upd.confidence, 0.5);
    expect((await h.skillOps.addSupportingFact('p1', 'f9')).supportingFactIds,
        contains('f9'));
    expect(
        (await h.skillOps.addSupportingFact('p1', 'f9'))
            .supportingFactIds
            .where((x) => x == 'f9'),
        hasLength(1));
    for (final f in [
      () => h.skillOps.updatePatternConfidence('zz', 0.1, t0),
      () => h.skillOps.addSupportingFact('zz', 'f'),
    ]) {
      await expectLater(f(), throwsArgumentError);
    }
    expect(
        await h.skillOps
            .findDeprecated('w1', olderThan: const Duration(days: 30), now: t0),
        hasLength(1));
    expect(
        await h.skillOps
            .findDeprecated('w1', olderThan: const Duration(days: 90), now: t0),
        isEmpty);
    expect(await h.skillOps.findDeprecated('w1'), hasLength(1));

    Skill sk(String id, String ver, SkillStatus st, DateTime updated) => Skill(
        skillId: id,
        workspaceId: 'w1',
        name: 'sum',
        description: 'd',
        version: ver,
        applicability: const ['expense'],
        status: st,
        createdAt: t0,
        updatedAt: updated);
    await h.skillOps.saveSkill(sk('s1', '1.0.0', SkillStatus.active, t0));
    await h.skillOps.saveSkill(sk(
        's2', '2.0.0', SkillStatus.published, t0.add(const Duration(days: 1))));
    expect(
        await h.skillOps.findSkillsByApplicability('w1', 'expense',
            status: SkillStatus.active),
        hasLength(1));
    expect(
        await h.skillOps.findSkillByNameAndVersion('w1', 'sum', '9'), isNull);
    expect(await h.skillOps.listSkillVersions('w1', 'sum'), hasLength(2));
    expect(
        (await h.skillOps.findLatestActiveSkill('w1', 'sum'))!.skillId, 's2');
    expect(await h.skillOps.findLatestActiveSkill('w1', 'none'), isNull);

    Rubric rb(String id, RubricStatus st, DateTime updated) => Rubric(
        rubricId: id,
        workspaceId: 'w1',
        name: 'quality',
        description: 'd',
        policyBinding: 'pol',
        status: st,
        createdAt: t0,
        updatedAt: updated);
    await h.skillOps.saveRubric(rb('r1', RubricStatus.active, t0));
    await h.skillOps.saveRubric(rb('r2', RubricStatus.draft, t0));
    await h.skillOps.saveRubric(
        rb('r3', RubricStatus.active, t0.add(const Duration(days: 1))));
    expect(
        await h.skillOps.findRubricsByPolicyBinding('w1', 'pol',
            status: RubricStatus.active),
        hasLength(2));
    expect(await h.skillOps.findRubricsByPolicyBinding('w1', 'other'), isEmpty);
    expect(await h.skillOps.listRubricVersions('w1', 'quality'), hasLength(3));
    expect((await h.skillOps.findLatestActiveRubric('w1', 'quality'))!.rubricId,
        'r3');
    expect(await h.skillOps.findLatestActiveRubric('w1', 'none'), isNull);

    EvaluationRun ev(String id, String grade, String key,
            {EvaluationStatus st = EvaluationStatus.completed}) =>
        EvaluationRun(
            evaluationId: id,
            workspaceId: 'w1',
            rubricId: 'r3',
            rubricVersion: '1',
            policyVersion: '1',
            asOf: t0,
            input: const EvaluationInput(targetType: 'entity', targetId: 'e1'),
            output: EvaluationOutput(grade: grade),
            idempotencyKey: key,
            status: st,
            createdAt: t0);
    await h.skillOps.saveEvaluationRun(ev('e1', 'A', 'k1'));
    await h.skillOps.saveEvaluationRun(ev('e2', 'A', 'k2'));
    await h.skillOps
        .saveEvaluationRun(ev('e3', 'B', 'k3', st: EvaluationStatus.failed));
    expect((await h.skillOps.findByIdempotencyKey('w1', 'k2'))!.evaluationId,
        'e2');
    expect(await h.skillOps.findByIdempotencyKey('w1', 'none'), isNull);
    expect(
        await h.skillOps
            .findByRubricId('w1', 'r3', status: EvaluationStatus.failed),
        hasLength(1));
    expect(await h.skillOps.findByTarget('w1', 'entity', 'e1'), hasLength(3));
    expect(await h.skillOps.findByTarget('w1', 'entity', 'zz'), isEmpty);
    expect(await h.skillOps.getGradeDistribution('w1', 'r3'), {'A': 2, 'B': 1});
  });
}
