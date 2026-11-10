// The last uncovered branches: workflow outputs and parallel failures, archive
// rollback, policy migration and test metrics, timeout history, governance of
// missing evidence, ports without a name index, conformance failures, runtime
// wiring and evidence immutability.

import 'package:mcp_bundle/mcp_bundle.dart' as b;
import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:mcp_fact_graph/src/ports/storage_port.dart' show EntityQuery;
import 'package:test/test.dart';

class _NoIndexEntities implements EntityStoragePort {
  _NoIndexEntities(this._inner);
  final InMemoryEntityStorage _inner;
  @override
  Future<void> saveEntity(Entity e) => _inner.saveEntity(e);
  @override
  Future<Entity?> getEntity(String id) => _inner.getEntity(id);
  @override
  Future<List<Entity>> queryEntities(EntityQuery q) => _inner.queryEntities(q);
  @override
  Future<List<Entity>> findByName(String q) => _inner.findByName(q);
  @override
  Future<List<Entity>> getRelated(String id) => _inner.getRelated(id);
  @override
  Future<void> deleteEntity(String id) => _inner.deleteEntity(id);
}

class _DroppingEvidence extends InMemoryEvidenceStorage {
  @override
  Future<void> saveEvidence(Evidence e) async {}
}

class _Host implements FactGraphStorages {
  _Host(this._h, {EvidenceStoragePort? evidence}) : _evidence = evidence;
  final InMemoryStorageContainer _h;
  final EvidenceStoragePort? _evidence;
  @override
  EvidenceStoragePort get evidence => _evidence ?? _h.evidence;
  @override
  CandidateStoragePort get candidates => _h.candidates;
  @override
  EntityStoragePort get entities => _h.entities;
  @override
  FactStoragePort get facts => _h.facts;
  @override
  ViewStoragePort get views => _h.views;
  @override
  ContextStoragePort get context => _h.context;
  @override
  SkillOpsStoragePort get skillOps => _h.skillOps;
  @override
  RelationStoragePort get relations => _h.relations;
  @override
  RunStoragePort get runs => _h.runs;
  @override
  ArtifactStoragePort get artifacts => _h.artifacts;
  @override
  PolicyStoragePort get policies => _h.policies;
  @override
  ClassificationStoragePort get classifications => _h.classifications;
  @override
  AutomationStoragePort get automations => _h.automations;
  @override
  EdgeStoragePort get edges => _h.edges;
  @override
  FactClusterStoragePort get factClusters => _h.factClusters;
  @override
  ProfileStoragePort get profiles => _h.profiles;
}

class _FixedIds implements IdPort {
  @override
  String generate(String prefix) => '$prefix-fixed';
}

void main() {
  final t0 = DateTime.utc(2026, 6, 1, 12);
  late InMemoryStorageContainer c;

  setUp(() => c = InMemoryStorageContainer());

  group('workflows', () {
    late ToolWorkflowExecutor ex;
    setUp(() {
      ex = ToolWorkflowExecutor(
        registry: WorkflowRegistry(),
        sleep: (_) async {},
        clock: () => t0,
        knownTools: {'echo'},
        call: (name, args) async => {'ok': true, 'value': 1},
      );
    });

    ToolWorkflow wf(Map<String, dynamic> j) =>
        ToolWorkflow.fromJson({'id': 'w', 'version': '1', ...j});

    test('an output mapping without fields keeps the whole body', () async {
      final r = await ex.execute(
          wf({
            'steps': [
              {
                'id': 's',
                'type': 'tool',
                'tool': {
                  'toolName': 'echo',
                  'inputs': <String, dynamic>{},
                  'outputMapping': <String, dynamic>{}
                }
              }
            ],
            'outputs': [
              {'name': 'out', 'source': r'${steps.s.output}'}
            ]
          }),
          {});
      expect(r.outputs!['out'], {'value': 1});
    });

    test(
        'a parallel step that reaches too few successes without an error fails',
        () async {
      Map<String, dynamic> branch(String id) => {
            'id': id,
            'type': 'tool',
            'tool': {'toolName': 'echo', 'inputs': <String, dynamic>{}}
          };
      final r = await ex.execute(
          wf({
            'steps': [
              {
                'id': 'p',
                'type': 'parallel',
                'parallel': {
                  'branches': [branch('a'), branch('b')],
                  'waitStrategy': 'n_of_m',
                  'minSuccess': 3,
                }
              }
            ]
          }),
          {});
      expect(r.status, 'failed');
      expect(r.error!['code'], 'PARALLEL_FAILED');
    });
  });

  test('a failed archive batch removes what it archived', () async {
    final arch = InMemoryArchiveRepository(clock: () => t0);
    await expectLater(
        arch.archiveBatch([
          ArchiveRequest(
              entityType: 'fact',
              entityId: '1',
              data: const {'v': 1},
              archivedBy: 'u',
              reason: ArchiveReason.userRequest),
          ArchiveRequest(
              entityType: 'fact',
              entityId: '2',
              data: {'bad': Object()},
              archivedBy: 'u',
              reason: ArchiveReason.userRequest),
        ], config: BatchConfig.transactional),
        throwsA(isA<BatchRollbackException>()));
    expect(await arch.query(entityType: 'fact'), isEmpty);
  });

  group('policies', () {
    test(
        'a migration leaves other rules alone; plain metrics are compared for equality',
        () async {
      final svc = PolicyService(storage: c.policies, clock: () => t0);
      PolicyRule rule(String id) =>
          PolicyRule(ruleId: id, condition: 'true', action: 'log');
      FactPolicy policy(String v, List<PolicyRule> rules,
              {Map<String, dynamic> meta = const {}}) =>
          FactPolicy(
              policyId: 'p',
              version: v,
              type: PolicyType.classification,
              scope: 's',
              effectiveFrom: t0,
              rules: rules,
              metadata: meta,
              createdAt: t0);
      final migrated =
          applyMigration(policy('1.0.0', [rule('keep'), rule('other')]), [
        {
          'type': 'transformRule',
          'ruleId': 'keep',
          'replace': {'from': 'true', 'to': 'false'}
        },
      ]);
      expect(migrated.rules.firstWhere((r) => r.ruleId == 'keep').condition,
          'false');
      expect(migrated.rules.firstWhere((r) => r.ruleId == 'other').condition,
          'true');

      await svc.register(policy('1.0.0', [rule('r')]));
      final suite = PolicyTestSuite(name: 's', policyId: 'p', tests: const [
        PolicyTestCase(name: 'exact', entity: {
          'n': 1
        }, expect: {
          'metrics': {'matchedRules': '1'}
        }),
      ]);
      expect((await svc.runTests(suite)).results.single.failures, isEmpty);
    });
  });

  test('a timeout counts from when the entity entered its state', () async {
    final rt = FactGraphRuntime.fromStorages(c,
        defaultWorkspaceId: 'w1',
        clock: ManualClock(t0.add(const Duration(days: 40))));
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
          metadata: withStateChange(
              null,
              StateChange(
                  from: 'EXTRACTED',
                  to: 'PROPOSED',
                  trigger: 'x',
                  at: t0.add(const Duration(days: 35)))),
          createdAt: t0)
    ]);
    // entered five days ago: not due yet, although it was created 40 days ago
    expect((await rt.stateTimeoutSweeper!.sweep('w1')).applied, isEmpty);
  });

  test('evidence governance refuses evidence that is not there', () async {
    final rt = FactGraphRuntime.fromStorages(c,
        defaultWorkspaceId: 'w1', clock: ManualClock(t0));
    await expectLater(
        rt.evidenceGovernance!.anonymize('nope'), throwsArgumentError);
  });

  test(
      'stores report entity changes and look names up with or without an index',
      () async {
    final seen = <String>[];
    final plain = _NoIndexEntities(InMemoryEntityStorage());
    final capturing = ChangeCapturingEntityStorage(
        plain, (type, id, before, after) async => seen.add(id));
    await capturing.saveEntity(Entity(
        entityId: 'e',
        workspaceId: 'w1',
        type: 'person',
        canonicalName: 'Kim',
        createdAt: t0,
        updatedAt: t0));
    expect(await capturing.findByExactName('kim'), hasLength(1));
    expect(seen, ['e']);
    expect(ValidatingStorages(c).entities,
        same(c.entities)); // no hook: the store itself
  });

  test('relations that share a period with unbounded and bounded ends',
      () async {
    final day = const Duration(days: 1);
    Relation rel(String id, DateTime? from, DateTime? to) => Relation(
        relationId: id,
        fromEntityId: 'a',
        toEntityId: 'b',
        relationType: 'knows',
        validFrom: from,
        validTo: to,
        attributes: const {'workspaceId': 'w1'},
        createdAt: t0);
    final refs = ReferenceChecker(c);
    await c.relations.saveRelation(rel('x', t0, t0.add(day)));
    expect(
        await refs
            .relationDuplicates(rel('y', t0.add(day * 2), t0.add(day * 3))),
        isEmpty);
    expect(await refs.relationDuplicates(rel('z', t0, t0.add(day * 3))),
        isNotEmpty);
    expect(await refs.relationDuplicates(rel('w', t0.add(day * 5), null)),
        isEmpty);
    expect(await refs.relationDuplicates(rel('v', null, t0.subtract(day))),
        isEmpty);
  });

  test('a store that loses what it is given fails conformance with a reason',
      () async {
    final report =
        await checkStorageConformance(_Host(c, evidence: _DroppingEvidence()));
    expect(report.passed, isFalse);
    expect(
        report.failed
            .any((f) => f.error != null && f.error!.contains('not returned')),
        isTrue);
  });

  test(
      'the runtime: a cycle the edges refuse does not undo the write; candidates are classified',
      () async {
    final rt = FactGraphRuntime.fromStorages(c,
        defaultWorkspaceId: 'w1', clock: ManualClock(t0), ids: _FixedIds());
    await c.facts.saveFact(Fact(
        factId: 'old',
        workspaceId: 'w1',
        factType: 'x',
        summary: 's',
        occurredAt: t0,
        candidateId: 'c',
        createdAt: t0));
    await c.edges.saveEdge(
        FactEdge(
            id: 'pre',
            type: EdgeType.supersedes,
            sourceId: 'old',
            targetId: 'fact-fixed'),
        workspaceId: 'w1');
    final r =
        await rt.factGraphService.applyFactCorrection('old', {'amount': 5});
    expect(
        r.newFact.factId, 'fact-fixed'); // saved although the edge was refused

    await c.candidates.saveCandidate(Candidate(
        candidateId: 'k1',
        workspaceId: 'w1',
        objectType: 'note',
        confidence: 0.5,
        createdAt: t0,
        updatedAt: t0));
    await c.policies.savePolicy(FactPolicy(
        policyId: 'cl',
        version: '1',
        type: PolicyType.classification,
        scope: 's',
        effectiveFrom: t0,
        createdAt: t0));
    rt.classificationService!
        .registerTaxonomy(const Taxonomy(taxonomyId: 'tax', categories: {'a'}));
    await rt.classificationService!.propose(
        targetType: 'candidate',
        targetId: 'k1',
        taxonomyId: 'tax',
        categoryId: 'a',
        policyVersion: '1');
    expect(await rt.mineAllPatterns(), isA<List<b.PatternRecord>>());
  });

  test('evidence whose capture time is changed is refused', () {
    Evidence evidence(DateTime at) => Evidence(
        evidenceId: 'e',
        workspaceId: 'w1',
        sourceType: EvidenceSourceType.text,
        content: 'x',
        contentHash: 'h',
        source: SourceInfo(name: 's', capturedAt: at),
        createdAt: t0,
        ingestedAt: t0);
    expect(
        evidenceViolations(
            evidence(t0), evidence(t0.add(const Duration(days: 1)))),
        contains('source.capturedAt'));
  });

  test('summaries whose facts were withdrawn need a model to be regenerated',
      () async {
    final svc = ContextService(storage: c.context, factStorage: c.facts);
    await c.facts.saveFact(Fact(
        factId: 'f1',
        workspaceId: 'w1',
        factType: 'x',
        summary: 's',
        occurredAt: t0,
        candidateId: 'c',
        status: FactStatus.archived,
        createdAt: t0));
    final node = SummaryNode(
        summaryId: 's1',
        workspaceId: 'w1',
        summaryText: 't',
        coversFactIds: const ['f1'],
        asOf: t0,
        policyVersion: '1',
        scope: const SummaryScope(scopeType: 'topic'),
        createdAt: t0,
        updatedAt: t0);
    await expectLater(svc.regenerate(node), throwsStateError);
  });

  test(
      'deprecating a pattern needs its replacement to exist; a corroboration can win',
      () async {
    final ops = SkillOpsService(storage: c.skillOps);
    final p = await ops.registerPattern(
        workspaceId: 'w1', name: 'n', description: 'd');
    await expectLater(
        ops.deprecatePattern(p.patternId,
            reason: 'r', replacementPatternId: 'nope'),
        throwsArgumentError);
    ContradictionSide side(String id, int corroboration) => ContradictionSide(
        claimId: id, evidenceAt: t0, corroborationCount: corroboration);
    expect(resolveContradiction(side('a', 5), side('b', 0)).winnerId, 'a');
  });

  test('mining can look at a trailing period only', () async {
    final rt = FactGraphRuntime.fromStorages(c,
        defaultWorkspaceId: 'w1', clock: ManualClock(t0));
    expect(
        await rt.patternMiner!
            .mineFrequency('w1', withinPeriod: const Duration(days: 7)),
        isEmpty);
  });

  test('a skill made from a pattern that is gone cannot get a rubric',
      () async {
    final svc = SkillPromotionService(
        skillOps: SkillOpsService(storage: c.skillOps),
        storage: c.skillOps,
        clock: () => t0);
    await c.skillOps.saveSkill(Skill(
        skillId: 'orphan',
        workspaceId: 'w1',
        name: 'n',
        description: 'a skill with a long enough description',
        version: '1.0.0',
        steps: const [
          SkillStep(stepId: 's', order: 1, name: 'n', description: 'd')
        ],
        metadata: const {'sourcePatternId': 'ghost'},
        createdAt: t0,
        updatedAt: t0));
    await expectLater(svc.createRubricForSkill('orphan'), throwsArgumentError);
  });

  test('reports list their views in period order, then by id', () async {
    final june = ViewPeriod(
        start: DateTime.utc(2026, 6, 1), end: DateTime.utc(2026, 7, 1));
    for (final (id, scope) in [('vb', 'north'), ('va', 'south')]) {
      await c.views.saveView(View(
          viewId: id,
          workspaceId: 'w1',
          viewType: 'sales',
          title: id,
          period: june,
          scope: scope,
          metrics: const {'total': 1},
          computedAt: DateTime.utc(2026, 6, 30),
          asOf: DateTime.utc(2026, 6, 30)));
    }
    final r = await ReportService(
            views: c.views,
            artifacts: c.artifacts,
            clock: () => DateTime.utc(2026, 7, 2))
        .materialize(
            workspaceId: 'w1',
            requestType: 'sales',
            period: june,
            asOf: DateTime.utc(2026, 7, 2),
            policyVersion: '1');
    expect(r.reproducibility['inputViewIds'], ['va', 'vb']);
  });
}
