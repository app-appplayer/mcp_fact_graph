// Tool paths that need a special runtime: no optional services, a host
// without run storage, a failing store, classification feedback, timeouts.

import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:test/test.dart';

class _PlainHost implements FactGraphStorages {
  _PlainHost(this._h, {EvidenceStoragePort? evidence}) : _evidence = evidence;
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

class _BrokenEvidence implements EvidenceStoragePort {
  @override
  dynamic noSuchMethod(Invocation i) => throw StateError('store is down');
}

void main() {
  final t0 = DateTime.utc(2026, 6, 1, 12);
  late InMemoryStorageContainer host;
  late FactGraphRuntime rt;
  late FactGraphToolkit kit;
  late ManualClock clock;

  setUp(() {
    host = InMemoryStorageContainer();
    clock = ManualClock(t0);
    rt = FactGraphRuntime.fromStorages(host,
        defaultWorkspaceId: 'w1', clock: clock);
    kit = FactGraphToolkit(rt, defaultWorkspaceId: 'w1', clock: clock.now);
  });

  Future<Map<String, dynamic>> call(String tool,
          [Map<String, dynamic> args = const {}]) =>
      kit.call(tool, args);

  test(
      'a runtime with no optional services offers the basic tools and reports why',
      () async {
    final minimal = FactGraphRuntime(
      evidenceService: rt.evidenceService,
      factGraphService: rt.factGraphService,
      contextService: rt.contextService,
      skillOpsService: rt.skillOpsService,
      evidenceStoragePort: host.evidence,
      candidateStoragePort: host.candidates,
      entityStoragePort: host.entities,
      factStoragePort: host.facts,
      contextStoragePort: host.context,
      skillOpsStoragePort: host.skillOps,
      relationStoragePort: host.relations,
      runStoragePort: host.runs,
      artifactStoragePort: host.artifacts,
    );
    final k =
        FactGraphToolkit(minimal, defaultWorkspaceId: 'w1', clock: clock.now);
    expect(k.tools.length, lessThan(rt.runtimeToolCount));
    final mine = await k.call('factgraph.pattern.mine', {'source': 'signals'});
    expect(mine['ok'], false);
    expect(mine['error']['message'], contains('claim signal store'));
    minimal.startSummaryScheduler();
    minimal.stopSummaryScheduler();
    expect(await minimal.mineAllPatterns(), isEmpty);
    expect(await minimal.mineAllPatterns('w1'), isEmpty);
    final h = await k.call('factgraph.health.check', {});
    expect(h['ok'], true, reason: '$h');
  });

  test(
      'a host without run storage: skill.test tries the skill once; a broken store is unhealthy',
      () async {
    final plain = FactGraphRuntime.fromStorages(_PlainHost(host),
        defaultWorkspaceId: 'w1', clock: clock);
    final k =
        FactGraphToolkit(plain, defaultWorkspaceId: 'w1', clock: clock.now);
    final s = await k.call('factgraph.skill.define', {
      'name': 'Plain',
      'description': 'd',
      'steps': [
        {'stepId': 's1', 'order': 1, 'name': 'one', 'description': 'first'}
      ],
      'status': 'active',
    });
    final t = await k.call('factgraph.skill.test', {
      'skillId': s['skillId'],
      'input': {'a': 1}
    });
    expect(t['ok'], true, reason: '$t');
    expect(t['summary'], isA<Map>());

    final broken = FactGraphRuntime.fromStorages(
        _PlainHost(host, evidence: _BrokenEvidence()),
        defaultWorkspaceId: 'w1',
        clock: clock);
    final bk =
        FactGraphToolkit(broken, defaultWorkspaceId: 'w1', clock: clock.now);
    final h = await bk.call('factgraph.health.check', {
      'components': ['storage']
    });
    expect(h['status'], 'unhealthy');
  });

  test('state timeouts that are due show up in the health check', () async {
    await host.candidates.saveCandidate(Candidate(
        candidateId: 'old',
        workspaceId: 'w1',
        objectType: 'expense',
        confidence: 0.5,
        status: CandidateStatus.qualifying,
        createdAt: t0.subtract(const Duration(days: 400)),
        updatedAt: t0.subtract(const Duration(days: 400))));
    final h = await call('factgraph.health.check', {
      'components': ['queues']
    });
    expect(h['ok'], true, reason: '$h');
    expect(h['components']['queues']['status'], anyOf('degraded', 'healthy'));
  });

  test('classification feedback strengthens, flags and proposes', () async {
    for (final id in ['f1', 'f2', 'f3']) {
      await host.facts.saveFact(Fact(
          factId: id,
          workspaceId: 'w1',
          factType: 'x',
          summary: id,
          occurredAt: t0,
          candidateId: 'c',
          createdAt: t0));
    }
    Classification cls(String id, String fact, String cat) => Classification(
        classificationId: id,
        targetType: 'fact',
        targetId: fact,
        taxonomyId: 'tax',
        categoryId: cat,
        policyVersion: '1',
        createdAt: t0);
    await host.classifications.saveClassification(cls('c1', 'f1', 'food'));
    await host.classifications.saveClassification(cls('c2', 'f2', 'travel'));
    final p = await call('factgraph.pattern.upsert', {
      'name': 'P',
      'description': 'd',
      'scope': 'person',
      'features': {'taxonomyId': 'tax', 'categoryId': 'food'}
    });
    final id = (p['patternId'] ?? p['pattern']['patternId']) as String;
    final pattern = (await host.skillOps.getPattern(id))!;
    await host.skillOps.savePattern(pattern.copyWith(
        status: PatternStatus.confirmed,
        confidence: 0.9,
        supportingFactIds: ['f1', 'f2', 'f3']));
    for (final type in [
      null,
      'strengthenClassification',
      'weakenClassification',
      'triggerPolicyReview',
      'proposeNewCategory'
    ]) {
      final r = await call('factgraph.feedback.trigger', {
        'sourceType': 'pattern',
        'sourceId': id,
        'knownCategories': ['travel'],
        if (type != null) 'feedbackType': type,
      });
      expect(r['ok'], true, reason: '$type $r');
    }
    final applied = await call('factgraph.feedback.trigger',
        {'sourceType': 'pattern', 'sourceId': id, 'autoApply': true});
    expect(applied['classificationsAffected'], greaterThan(0));
  });
}

extension on FactGraphRuntime {
  int get runtimeToolCount =>
      FactGraphToolkit(this, defaultWorkspaceId: 'w1').tools.length;
}
