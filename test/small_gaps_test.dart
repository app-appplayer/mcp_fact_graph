// Small branches across the package: JSON of policy rules, deprecated names,
// resolvers, learning storage, state machines, migrations, conformance.

import 'dart:convert';

import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:mcp_fact_graph/src/ports/storage_port.dart' show EntityQuery;
import 'package:test/test.dart';

/// An entity store without a name index.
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

class _LyingFacts extends InMemoryFactStorage {
  @override
  Future<Fact?> getFact(String id) async => null;
}

class _Host implements FactGraphStorages {
  _Host(this._h, {FactStoragePort? facts}) : _facts = facts;
  final InMemoryStorageContainer _h;
  final FactStoragePort? _facts;
  @override
  EvidenceStoragePort get evidence => _h.evidence;
  @override
  CandidateStoragePort get candidates => _h.candidates;
  @override
  EntityStoragePort get entities => _h.entities;
  @override
  FactStoragePort get facts => _facts ?? _h.facts;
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

void main() {
  final t0 = DateTime.utc(2026, 6, 1, 12);
  late InMemoryStorageContainer host;

  setUp(() => host = InMemoryStorageContainer());

  test('a rule with several actions keeps them through JSON', () {
    final rule = PolicyRule(
        ruleId: 'r',
        condition: 'true',
        action: 'log',
        actions: const [
          PolicyAction('enqueue', {'queue': 'q'})
        ],
        otherwise: const [
          PolicyAction('log')
        ]);
    final back = PolicyRule.fromJson(
        jsonDecode(jsonEncode(rule.toJson())) as Map<String, dynamic>);
    expect(back.actions.single.type, 'enqueue');
    expect(back.otherwise.single.type, 'log');
  });

  test('old names still answer', () {
    const out = RunOutput(modifiedFactIds: ['f']);
    // ignore: deprecated_member_use_from_same_package
    expect(out.modifiedEventIds, ['f']);
    final ctx = GenerationContext(
        asOf: t0,
        policyVersion: '1',
        queryHash: 'h',
        inputFactIds: const ['f']);
    // ignore: deprecated_member_use_from_same_package
    expect(ctx.inputEventIds, ['f']);
    final a = Artifact(
        artifactId: 'a',
        type: ArtifactType.report,
        format: 'json',
        contentRef: 'x',
        meta: const {'k': 1},
        context: ctx,
        createdAt: t0);
    expect(a.metadata, {'k': 1});
    final e = FactEdge(
        id: 'e',
        type: EdgeType.supports,
        sourceId: 'a',
        targetId: 'b',
        metadata: {
          'createdAt': t0.toIso8601String(),
          'updatedAt': t0.toIso8601String()
        });
    expect(e.createdAt, t0);
    expect(e.updatedAt, t0);
  });

  test('clocks, classification lookups, unresolved edges', () async {
    final clock = ManualClock(t0);
    clock.set(t0.add(const Duration(days: 1)));
    expect(clock.now(), t0.add(const Duration(days: 1)));
    final svc =
        ClassificationService(storage: host.classifications, taxonomies: [
      const Taxonomy(taxonomyId: 'tax', categories: {'a'})
    ]);
    expect(svc.taxonomy('tax')!.categories, {'a'});
    expect(svc.taxonomy('none'), isNull);
    expect(await svc.isUnclassified('fact', 'f1', 'tax'), isTrue);
    await expectLater(svc.confirm('nope'), throwsArgumentError);
    final u = UnresolvedEdge(
        id: 'u',
        workspaceId: 'w',
        type: EdgeType.supports,
        sourceId: 'a',
        targetId: 'b',
        confidence: 0.4,
        reason: UnresolvedReason.lowConfidence,
        createdAt: t0);
    expect(u.copyWith(confidence: 0.1).confidence, 0.1);
    expect(u.copyWith(reason: UnresolvedReason.needsUserInput).reason,
        UnresolvedReason.needsUserInput);
    expect(
        IntegrityViolation(
                rule: 'R', entityType: 't', entityId: 'i', message: 'm')
            .toString(),
        'R t/i: m');
    expect(const FactConflictException('f', 'why').toString(),
        'FactConflictException(f): why');
    expect(TextTerms.of('Hello world'), isNotEmpty);
    final trig = PatternMiningTrigger(facts: host.facts);
    expect(trig.lastMinedAt('w'), isNull);
    trig.restore('w', t0);
    expect(trig.lastMinedAt('w'), t0);
  });

  test('alias matches grade their confidence; sources have fixed weights', () {
    final entity = Entity(
        entityId: 'e',
        workspaceId: 'w',
        type: 'person',
        canonicalName: 'N',
        createdAt: t0,
        updatedAt: t0);
    AliasMatch m(double c) => AliasMatch(
        entity: entity,
        matchType: AliasMatchType.exactCanonical,
        confidence: c,
        matchedValue: 'N');
    expect(m(0.9).isHighConfidence, isTrue);
    expect(m(0.6).needsConfirmation, isTrue);
    expect(m(0.2).isLowConfidence, isTrue);
    expect(AliasLearning.confidenceOf(AliasSource.systemInferred), 0.5);
  });

  test('exact-name resolver: type hints and filtering by type', () async {
    for (final e in [
      Entity(
          entityId: 'p',
          workspaceId: 'w',
          type: 'person',
          canonicalName: 'Kim',
          createdAt: t0,
          updatedAt: t0),
      Entity(
          entityId: 'o',
          workspaceId: 'w',
          type: 'organization',
          canonicalName: 'Kim',
          createdAt: t0,
          updatedAt: t0),
      Entity(
          entityId: 'm',
          workspaceId: 'w',
          type: 'person',
          canonicalName: 'Kim',
          status: EntityStatus.merged,
          createdAt: t0,
          updatedAt: t0),
    ]) {
      await host.entities.saveEntity(e);
    }
    final resolver = ExactNameEntityResolver(entities: host.entities);
    final withHint = await resolver.resolve(const EntityResolutionInput(
        name: 'Kim', typeHint: 'organization', workspaceId: 'w'));
    expect(withHint.entityId, 'o');
    final noHint = await resolver
        .resolve(const EntityResolutionInput(name: 'Kim', workspaceId: 'w'));
    expect(noHint.entityId, isNotNull);
    expect(noHint.alternatives, isNotEmpty);
    expect(await resolver.findMatches('Kim', 'person'), hasLength(1));
    expect(await resolver.findMatches('Kim', ''), hasLength(2));
  });

  test('name lookups on a store without an index filter by workspace and type',
      () async {
    final inner = InMemoryEntityStorage();
    final plain = _NoIndexEntities(inner);
    await inner.saveEntity(Entity(
        entityId: 'a',
        workspaceId: 'w1',
        type: 'person',
        canonicalName: 'Kim',
        createdAt: t0,
        updatedAt: t0));
    await inner.saveEntity(Entity(
        entityId: 'b',
        workspaceId: 'w2',
        type: 'person',
        canonicalName: 'Kim',
        createdAt: t0,
        updatedAt: t0));
    await inner.saveEntity(Entity(
        entityId: 'c',
        workspaceId: 'w1',
        type: 'organization',
        canonicalName: 'Kim',
        createdAt: t0,
        updatedAt: t0));
    expect(
        await findEntitiesByExactName(plain, 'kim',
            workspaceId: 'w1', type: 'person'),
        hasLength(1));
    expect(await findEntitiesByExactName(plain, 'kim'), hasLength(3));
  });

  test('learning storage: call logs, decisions and filters', () async {
    final calls = InMemoryLlmCallLogStorage();
    await calls.saveCallLog(
        LLMCallLog(callId: 'c1', purpose: 'p', model: 'm', createdAt: t0));
    expect((await calls.getCallLog('c1'))!.callId, 'c1');
    expect(await calls.getCallLog('none'), isNull);
    final d = InMemoryDisambiguationStorage();
    await d.saveDecision(DisambiguationDecision(
        decisionId: 'd1',
        decisionType: DecisionType.merge,
        contextHash: 'h',
        workspaceId: 'w',
        createdAt: t0,
        lastAppliedAt: t0));
    expect((await d.getDecision('d1'))!.decisionId, 'd1');
    expect(
        await d.queryDecisions(
            workspaceId: 'w', type: DecisionType.merge, contextHash: 'h'),
        hasLength(1));
    expect(await d.queryDecisions(type: DecisionType.classification), isEmpty);
    expect(await d.queryDecisions(contextHash: 'other'), isEmpty);
  });

  test('profiles are found by their source pattern; scopes follow patterns',
      () async {
    await host.profiles.saveProfile(ProfileEntity(
        profileId: 'p1',
        workspaceId: 'w',
        name: 'n',
        sourcePatternIds: const ['pat'],
        createdAt: t0,
        updatedAt: t0));
    expect(await host.profiles.queryProfiles(patternId: 'pat'), hasLength(1));
    expect(await host.profiles.queryProfiles(patternId: 'other'), isEmpty);
    Pattern p(PatternScope s) => Pattern(
        patternId: 'x',
        workspaceId: 'w',
        name: 'n',
        description: 'd',
        scope: s,
        lastObservedAt: t0,
        createdAt: t0,
        updatedAt: t0);
    expect(scopeOfPattern(p(PatternScope.team)), ProfileEntityScope.team);
    expect(scopeOfPattern(p(PatternScope.project)), ProfileEntityScope.project);
    expect(scopeOfPattern(p(PatternScope.person)), ProfileEntityScope.person);
    expect(scopeOfPattern(p(PatternScope.global)), ProfileEntityScope.global);
  });

  test('a state machine says what can fire where', () {
    final m = candidateLifecycle;
    expect(m.triggersIn('OPEN'), contains('fragment.added'));
    expect(m.canTransition('OPEN', 'fragment.added'), isTrue);
    expect(m.canTransition('OPEN', 'nonsense'), isFalse);
    expect(m.canTransition('NOWHERE', 'fragment.added'), isFalse);
    expect(m.canTransition('REJECTED', 'fragment.added'), isFalse); // terminal
    expect(m.edges, contains(('OPEN', 'QUALIFYING')));
    expect(StateTimeout(state: 's', after: Duration.zero, action: 'a').action,
        'a');
  });

  test('migrations must be of the right kind and numbered once', () async {
    var version = 0;
    final runner = MigrationRunner<List<int>>(
      db: <int>[],
      readVersion: () async => version,
      writeVersion: (v) async => version = v,
    );
    expect(runner.latestVersion, 0);
    expect(() => runner.registerMigration(1, 'nope'), throwsArgumentError);
    expect(
        () => runner.registerMigration(
            0, FunctionMigration<List<int>>((db) async {})),
        throwsArgumentError);
    runner.registerMigration(
        2, FunctionMigration<List<int>>((db) async => db.add(2)));
    expect(runner.latestVersion, 2);
    expect(
        () => runner.registerMigration(
            2, FunctionMigration<List<int>>((db) async {})),
        throwsA(isA<DuplicateException>()));
  });

  test(
      'a storage that loses facts fails the conformance check, with its reason',
      () async {
    final good = await checkStorageConformance(_Host(host));
    expect(good.failed, isEmpty);
    final bad = await checkStorageConformance(
        _Host(InMemoryStorageContainer(), facts: _LyingFacts()));
    expect(bad.passed, isFalse);
    expect(bad.failed.first.error, isNotNull);
    expect(bad.toString(), contains('fact'));
  });
}
