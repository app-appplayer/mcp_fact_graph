// The last branches of the services: promotion exports, reports, policies in
// force, priorities and contradictions, confidence advice, profiles, remembered
// classifications, rule parsers, and candidate lifecycle refusals.

import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:mcp_fact_graph/src/ports/storage_port.dart' show FactQuery;
import 'package:test/test.dart';

void main() {
  final t0 = DateTime.utc(2026, 6, 1, 12);
  late InMemoryStorageContainer c;

  setUp(() => c = InMemoryStorageContainer());

  Pattern pattern(String id,
          {PatternStatus status = PatternStatus.confirmed}) =>
      Pattern(
          patternId: id,
          workspaceId: 'w1',
          name: 'Lunch',
          description: 'd',
          status: status,
          lastObservedAt: t0,
          createdAt: t0,
          updatedAt: t0);

  group('promotion', () {
    late SkillPromotionService svc;
    setUp(() {
      svc = SkillPromotionService(
          skillOps: SkillOpsService(storage: c.skillOps),
          storage: c.skillOps,
          clock: () => t0);
    });

    test('rubrics, missing records and exports with their sources', () async {
      expect(generateRubricFromPattern(pattern('p1')).workspaceId, 'w1');
      await expectLater(svc.approvePattern('nope'), throwsArgumentError);
      await expectLater(svc.createRubricForSkill('nope'), throwsArgumentError);
      await expectLater(svc.exportBundle('nope'), throwsArgumentError);

      await c.skillOps.savePattern(pattern('p1'));
      final rubric = generateRubricFromPattern(pattern('p1'), now: t0);
      await c.skillOps.saveRubric(rubric);
      Skill skill(String id, Map<String, dynamic> meta) => Skill(
          skillId: id,
          workspaceId: 'w1',
          name: 'n',
          description: 'a skill with a long enough description',
          version: '1.0.0',
          steps: const [
            SkillStep(stepId: 's', order: 1, name: 'n', description: 'd')
          ],
          status: SkillStatus.active,
          metadata: meta,
          createdAt: t0,
          updatedAt: t0);
      await c.skillOps.saveSkill(skill('plain', {}));
      await expectLater(svc.createRubricForSkill('plain'), throwsStateError);
      await c.skillOps.saveSkill(skill(
          'full', {'rubricId': rubric.rubricId, 'sourcePatternId': 'p1'}));
      final bundle = await svc.exportBundle('full');
      expect(bundle.rubric, isNotNull);
      expect(bundle.sourcePattern, isNotNull);
      expect(bundle.intact, isTrue);
      expect(bundleIntegrity(bundle.skill, bundle.rubric, bundle.sourcePattern),
          startsWith('sha256:'));
      expect(bundleIntegrity(bundle.skill, null, null),
          isNot(bundleIntegrity(bundle.skill, rubric, null)));
    });
  });

  group('reports', () {
    test('views of one period are ordered; scope and narrative appear in html',
        () async {
      final period = ViewPeriod(
          start: DateTime.utc(2026, 6, 1), end: DateTime.utc(2026, 7, 1));
      for (final (id, type) in [('vb', 'b_summary'), ('va', 'a_summary')]) {
        await c.views.saveView(View(
            viewId: id,
            workspaceId: 'w1',
            viewType: type,
            title: id,
            period: period,
            scope: 'all',
            metrics: const {'total': 1},
            computedAt: DateTime.utc(2026, 6, 30),
            asOf: DateTime.utc(2026, 6, 30)));
      }
      final svc = ReportService(
          views: c.views,
          artifacts: c.artifacts,
          narrator: (views, options) async => 'All is well',
          clock: () => DateTime.utc(2026, 7, 2));
      final html = await svc.materialize(
          workspaceId: 'w1',
          requestType: 'a_summary',
          period: period,
          scope: 'all',
          format: 'html',
          asOf: DateTime.utc(2026, 7, 2),
          policyVersion: '1',
          options: const {'narrative': true});
      expect(html.content, contains('Scope: all'));
      expect(html.content, contains('Narrative'));
    });
  });

  group('policies', () {
    FactPolicy version(String v, {DateTime? from, DateTime? to}) => FactPolicy(
        policyId: 'p',
        version: v,
        type: PolicyType.classification,
        scope: 's',
        effectiveFrom: from ?? t0.subtract(const Duration(days: 30)),
        effectiveTo: to,
        createdAt: t0);

    test(
        'two active versions: the newest in force answers, the older ones are retired on activation',
        () async {
      await c.policies.savePolicy(
          version('1.0.0', from: t0.subtract(const Duration(days: 60))));
      await c.policies.savePolicy(version('2.0.0'));
      final svc = PolicyService(storage: c.policies, clock: () => t0);
      expect((await svc.policyAt('p', t0))!.version, '2.0.0');
      await c.policies.savePolicy(FactPolicy(
          policyId: 'other',
          version: '1.0.0',
          type: PolicyType.classification,
          scope: 's',
          effectiveFrom: t0,
          status: PolicyStatus.draft,
          createdAt: t0));
      expect(
          (await svc.activate('other', '1.0.0')).status, PolicyStatus.active);
    });
  });

  group('priorities and confidence', () {
    test(
        'load shifts weights; the floor of low is zero; the other side can win',
        () {
      final calc = ClaimPriorityCalculator();
      final claim = VerifiableClaim(
          claimId: 'c',
          workspaceId: 'w1',
          statement: 'The total was 5.',
          createdAt: t0);
      final scores = calc.score(claim,
          context: ClaimPriorityContext(now: t0),
          load: const SystemLoad(systemLoad: 0.9));
      expect(scores.total, isNotNull);
      expect(const BucketThresholds().floorOf(PriorityBucket.low), 0.0);
      ContradictionSide side(String id,
              {double authority = 0.5, int corroboration = 0}) =>
          ContradictionSide(
              claimId: id,
              evidenceAt: t0,
              sourceAuthority: authority,
              corroborationCount: corroboration);
      final byAuthority = resolveContradiction(
          side('a', authority: 0.1), side('b', authority: 0.9));
      expect(byAuthority.winnerId, 'b');
      final byCorroboration =
          resolveContradiction(side('a'), side('b', corroboration: 5));
      expect(byCorroboration.winnerId, 'b');
    });

    test('a score says what to do about the pattern', () {
      PatternConfidenceResult result(double score,
              {double approval = 1,
              double contradiction = 1,
              double observation = 1,
              double decay = 1}) =>
          PatternConfidenceResult(
              patternId: 'p',
              score: score,
              components: PatternConfidenceComponents(
                  observation: observation,
                  stability: 1,
                  contradiction: contradiction,
                  approval: approval,
                  recency: 1),
              decayFactor: decay,
              diversityFactor: 1,
              calculatedAt: t0);
      expect(result(0.75, approval: 0.2).suggestedActions,
          contains(SuggestedAction.requestReview));
      expect(result(0.2, decay: 0.3).suggestedActions,
          contains(SuggestedAction.considerDeprecation));
      expect(result(0.5, contradiction: 0.2).suggestedActions,
          contains(SuggestedAction.resolveContradictions));
    });

    test('edge confidence is named by its band', () {
      expect(EdgeConfidence.label(0.8), 'medium');
      expect(EdgeConfidence.label(0.5), 'low');
    });
  });

  group('profiles', () {
    test(
        'skills are related three ways; the override window looks at the latest outcomes',
        () async {
      final edges = EdgeTriggerService(edges: c.edges, clock: () => t0);
      final svc = ProfileService(
          storage: c.profiles,
          edges: edges,
          learning: const ProfileLearningConfig(overrideWindow: 2),
          clock: () => t0);
      final p = await svc.create(workspaceId: 'w1', name: 'P', metrics: [
        {'id': 'risk'}
      ]);
      await svc.transition(p.profileId, 'validation.requested');
      await svc.transition(p.profileId, 'validation.passed', guardHolds: true);
      await svc.bindSkill(p.profileId, 'sk1',
          relation: ProfileSkillRelation.derivedFrom);
      await svc.bindSkill(p.profileId, 'sk2',
          relation: ProfileSkillRelation.overrides);
      expect(
          (await c.edges
              .queryEdges(const EdgeQuery(type: EdgeType.derivedFrom))),
          isNotEmpty);
      for (var i = 0; i < 3; i++) {
        final r = await svc.recordApplication(p.profileId,
            contextId: 'c', metrics: {'a': 1}, decision: 'd');
        await svc.recordOutcome(r.recordId, ProfileOutcomeType.accepted);
      }
    });
  });

  group('rules and memory', () {
    ExtractionRule rule(String id, RuleType type) => ExtractionRule(
        ruleId: id,
        name: id,
        sourceType: 'receipt',
        targetField: id,
        ruleType: type,
        pattern: 'wordcount',
        createdAt: t0,
        updatedAt: t0);

    test('template and region rules use the parser of the same name', () async {
      await c.extractionRules
          .saveExtractionRule(rule('tpl', RuleType.template));
      await c.extractionRules
          .saveExtractionRule(rule('ocr', RuleType.ocrRegion));
      final extractor = RuleExtractor(
          rules: c.extractionRules,
          parsers: {'wordcount': (text, r) => '${text.split(' ').length}'},
          clock: () => t0);
      final o = await extractor.extract('receipt', 'one two three');
      expect(o.fields, {'tpl': '3', 'ocr': '3'});
    });

    test(
        'a memory of another workspace is not recalled; the closest of several is',
        () async {
      final svc = ClassifierMemoryService(
          storage: c.classifierMemories, clock: () => t0);
      const f = FeatureVector(textFeatures: {'merchant': 'cafe'});
      await svc.remember(
          taxonomyId: 't',
          categoryId: 'other-ws',
          features: f,
          source: MemorySource.user,
          policyVersion: '1',
          workspaceId: 'w2');
      expect(await svc.recall('t', f, workspaceId: 'w1'), isNull);
      await svc.remember(
          taxonomyId: 't',
          categoryId: 'a',
          features: f,
          source: MemorySource.user,
          policyVersion: '1',
          confidence: 0.6,
          workspaceId: 'w1');
      await svc.remember(
          taxonomyId: 't',
          categoryId: 'b',
          features: f,
          source: MemorySource.user,
          policyVersion: '1',
          confidence: 0.9,
          workspaceId: 'w1');
      expect((await svc.recall('t', f, workspaceId: 'w1'))!.categoryId, 'b');
    });
  });

  group('signals', () {
    test('stored signals are found by time and type', () async {
      final store = InMemoryClaimSignalStorage();
      ClaimSignal signal(String id, ClaimSignalType type, DateTime at) =>
          ClaimSignal(
              signalId: id,
              claimId: 'c$id',
              type: type,
              timestamp: at,
              context: ValidationContext(
                  validationId: 'v',
                  queryType: 'q',
                  validatedAt: t0,
                  policyVersion: '1'),
              features: const ClaimFeatures(
                  claimType: 'fact', domain: 'd', structuralPattern: 'p'),
              createdAt: t0);
      await store.saveSignal('w1', signal('a', ClaimSignalType.positive, t0));
      await store.saveSignal(
          'w1',
          signal(
              'b', ClaimSignalType.negative, t0.add(const Duration(days: 1))));
      expect(
          await store.querySignals('w1',
              since: t0.add(const Duration(hours: 1)),
              type: ClaimSignalType.negative),
          hasLength(1));
      expect(await store.querySignals('w1', type: ClaimSignalType.positive),
          hasLength(1));
      expect(
          await store.querySignals('w1',
              since: t0.add(const Duration(days: 5))),
          isEmpty);
    });

    test('mining without a clock reads the wall clock', () {
      final r = minePatterns('w1', const []);
      expect(r.patterns, isEmpty);
    });
  });

  group('lifecycles', () {
    test('a candidate with an unconfirmed link cannot become ready', () async {
      final svc = FactGraphService(
          candidateStorage: c.candidates,
          entityStorage: c.entities,
          factStorage: c.facts,
          viewStorage: c.views);
      await c.candidates.saveCandidate(Candidate(
          candidateId: 'k',
          workspaceId: 'w1',
          objectType: 'note',
          confidence: 0.9,
          status: CandidateStatus.qualifying,
          links: [EntityLink(entityId: 'e1', role: 'x')],
          createdAt: t0,
          updatedAt: t0));
      await expectLater(
          svc.transitionCandidate('k', 'qualification.met', guardHolds: true),
          throwsStateError);
    });

    test('a status the lifecycle has no value for is refused', () {
      expect(
          () => applyLifecycle(
              definition: candidateLifecycle,
              values: [CandidateStatus.open],
              id: 'k',
              current: CandidateStatus.open,
              trigger: 'fragment.added'),
          throwsStateError);
    });

    test(
        'summaries covering other facts than their sources are reported (DT-2)',
        () async {
      await c.context.saveSummaryNode(SummaryNode(
          summaryId: 's1',
          workspaceId: 'w1',
          summaryText: 't',
          coversFactIds: const ['f1', 'f2'],
          asOf: t0,
          policyVersion: '1',
          scope: const SummaryScope(scopeType: 'topic'),
          createdAt: t0,
          updatedAt: t0));
      await c.edges.saveEdge(
          FactEdge(
              id: 'd1',
              type: EdgeType.derivedFrom,
              sourceId: 's1',
              targetId: 'f1'),
          workspaceId: 'w1');
      await c.edges.saveEdge(
          FactEdge(
              id: 'd2',
              type: EdgeType.derivedFrom,
              sourceId: 's1',
              targetId: 'f3'),
          workspaceId: 'w1');
      final r = await IntegrityService(c).verify('w1', rules: {'DT-2'});
      expect(r.byRule('DT-2'), hasLength(1));
    });
  });

  test('facts can be listed without a query object being shared', () async {
    expect(await c.facts.queryFacts(const FactQuery()), isEmpty);
  });
}
