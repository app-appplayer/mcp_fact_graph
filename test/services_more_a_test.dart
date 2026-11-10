// Summary refresh cascades and queue, the validating storage decorators,
// profile persistence, context reproduction.

import 'dart:convert';

import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:test/test.dart';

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

  SummaryNode node(String id,
          {List<String> dependsOn = const [],
          List<String> covers = const [],
          SummaryStatus status = SummaryStatus.active,
          Map<String, dynamic> meta = const {}}) =>
      SummaryNode(
          summaryId: id,
          workspaceId: 'w1',
          summaryText: id,
          coversFactIds: covers,
          asOf: t0,
          policyVersion: '1',
          status: status,
          scope: const SummaryScope(scopeType: 'topic'),
          metadata: {'dependsOn': dependsOn, ...meta},
          createdAt: t0,
          updatedAt: t0);

  group('summary refresh', () {
    test('cascades through dependents by source kind, with a dry run',
        () async {
      await host.context.saveSummaryNode(node('root', covers: ['f1']));
      await host.context.saveSummaryNode(node('mid', dependsOn: ['root']));
      await host.context.saveSummaryNode(node('leaf', dependsOn: ['mid']));
      await host.context.saveSummaryNode(node('archived',
          dependsOn: ['root'], status: SummaryStatus.archived));
      await host.facts.saveFact(Fact(
          factId: 'f1',
          workspaceId: 'w1',
          factType: 'x',
          summary: 's',
          occurredAt: t0,
          candidateId: 'c',
          evidenceRefs: const ['ev1'],
          createdAt: t0));
      Future<Map<String, dynamic>> cascade(String type, String id,
              {bool dry = false}) =>
          kit.call('factgraph.summary.cascade',
              {'sourceType': type, 'sourceId': id, 'dryRun': dry});
      expect((await cascade('summary', 'root', dry: true))['ok'], true);
      expect((await cascade('summary', 'nope'))['ok'], true);
      expect((await cascade('fact', 'f1'))['ok'], true);
      expect((await cascade('evidence', 'ev1'))['ok'], true);
      expect((await cascade('weird', 'x'))['ok'], false);

      final svc = rt.summaryRefreshService!;
      await host.context.saveSummaryNode(node('r2', covers: ['f1']));
      await host.context.saveSummaryNode(node('m2', dependsOn: ['r2']));
      await host.context.saveSummaryNode(node('l2', dependsOn: ['m2']));
      final marked = await svc.cascadeStale('w1', ['r2', 'ghost'], maxDepth: 5);
      expect(marked, ['r2', 'm2', 'l2']);
      expect(await svc.cascadeStale('w1', ['archived']), isEmpty);
      await svc.enqueueBatch('w1', ['r2', 'm2'],
          modifier: RefreshModifier.high, triggerEvent: 'x');
      expect(await svc.position('w1', 'm2'), isNotNull);
      expect(await svc.position('w1', 'ghost'), isNull);
      final stats = await svc.stats('w1');
      expect(stats.pending, greaterThan(0));
      expect(stats.oldestWait, isNotNull);
      await expectLater(svc.enqueue('ghost'), throwsArgumentError);
    });

    test('priority reflects how recently a summary was read', () async {
      final svc = rt.summaryRefreshService!;
      int p(Duration ago) => svc.refreshPriority(
          node('x', meta: {
            'lastAccessedAt': t0.subtract(ago).toIso8601String(),
            'userFacing': true
          }),
          staleAt: t0.subtract(const Duration(hours: 3)),
          dependentCount: 2,
          attempts: 1);
      final recent = p(const Duration(minutes: 5));
      final day = p(const Duration(hours: 5));
      final week = p(const Duration(days: 3));
      final old = p(const Duration(days: 30));
      expect(recent <= day && day <= week && week <= old, isTrue);
      expect(
          svc.ttlOf(node('x', meta: {
            'importance': 0.9,
            'userFacing': true,
            'lowActivity': true
          })),
          isA<Duration>());
    });

    test(
        'a dependent that is not active or stale is left alone after a major change',
        () async {
      final svc = rt.summaryRefreshService!;
      await host.context
          .saveSummaryNode(node('src', status: SummaryStatus.stale, meta: {
        'refresh': {
          'enqueuedAt': t0.toIso8601String(),
          'priority': 5,
          'inProgress': true,
          'staleAt': t0.toIso8601String()
        }
      }));
      await host.context.saveSummaryNode(
          node('dep', dependsOn: ['src'], status: SummaryStatus.archived));
      await host.context.saveSummaryNode(node('dep2', dependsOn: ['src']));
      final queued = await svc.complete(
          'src',
          const RefreshOutcome(
              summaryText: 'new', changeType: ChangeType.major));
      expect(queued, ['dep2']);
    });
  });

  group('storage decorators', () {
    test(
        'deletes pass through and report the removed record to the change hook',
        () async {
      final recorder = ChangeRecorder();
      final recorded = FactGraphRuntime.fromStorages(host,
          defaultWorkspaceId: 'w1', clock: clock, changeRecorder: recorder);
      final ev = Evidence(
          evidenceId: 'e1',
          workspaceId: 'w1',
          sourceType: EvidenceSourceType.text,
          content: 'x',
          contentHash: 'h',
          source: const SourceInfo(name: 's'),
          createdAt: t0,
          ingestedAt: t0);
      await recorded.evidenceStorage.saveEvidence(ev);
      await recorded.evidenceStorage.deleteEvidence('e1');
      await recorded.relationStorage.saveRelation(Relation(
          relationId: 'r1',
          fromEntityId: 'a',
          toEntityId: 'b',
          relationType: 'x',
          workspaceId: 'w1',
          createdAt: t0));
      await recorded.relationStorage.deleteRelation('r1');
      await recorded.entityStorage.saveEntity(Entity(
          entityId: 'en',
          workspaceId: 'w1',
          type: 'person',
          canonicalName: 'N',
          createdAt: t0,
          updatedAt: t0));
      expect(await recorded.entityStorage.getRelated('en'), isEmpty);
      await recorded.entityStorage.deleteEntity('en');
      await recorded.entityStorage.deleteEntity('missing');
      expect(await recorded.candidateStorage.getCandidate('none'), isNull);
      expect(await recorded.contextStorage.getPendingClaims(), isEmpty);
      expect(await recorded.skillOpsStorage.getActivePatterns(), isEmpty);
      expect(await recorded.skillOpsStorage.getEvaluationRunsForSkill('s'),
          isEmpty);
      await host.candidates.saveCandidate(Candidate(
          candidateId: 'c1',
          workspaceId: 'w1',
          objectType: 'note',
          confidence: 0.5,
          createdAt: t0,
          updatedAt: t0));
      await recorded.candidateStorage
          .updateCandidateStatus('c1', CandidateStatus.ready);
      await recorded.contextStorage.saveContextBundle(InternalContextBundle(
          bundleId: 'b1',
          workspaceId: 'w1',
          query: 'q',
          asOf: t0,
          policyVersion: '1',
          createdAt: t0));
      await host.views.saveView(View(
          viewId: 'v1',
          workspaceId: 'w1',
          viewType: 'daily',
          title: 't',
          period: ViewPeriod(start: t0, end: t0),
          scope: 's',
          computedAt: t0,
          asOf: t0));
      final seen = [
        for (final e in recorder.log.events)
          '${e.entityType}:${e.operation.name}'
      ];
      expect(seen,
          containsAll(['evidence:delete', 'relation:delete', 'entity:delete']));
    });
  });

  group('profiles and context', () {
    test('a profile and its applications survive the JSON they are stored as',
        () async {
      final prof = rt.profileService!;
      final p = await prof.create(
          workspaceId: 'w1',
          name: 'P',
          scope: ProfileEntityScope.team,
          metrics: [
            {'id': 'risk', 'name': 'Risk', 'weight': 1.0}
          ],
          decisionPolicies: [
            {'id': 'd'}
          ],
          expressionPolicies: [
            {'id': 'e'}
          ],
          applicableSkillIds: ['s1'],
          description: 'd');
      final back = ProfileEntity.fromJson(
          jsonDecode(jsonEncode(p.toJson())) as Map<String, dynamic>);
      expect(back.name, 'P');
      expect(back.scope, ProfileEntityScope.team);
      expect(back.metrics, hasLength(1));
      expect(back.decisionPolicies, hasLength(1));
      expect(back.expressionPolicies, hasLength(1));
      expect(back.applicableSkillIds, ['s1']);
      final bare = ProfileEntity.fromJson({
        'profileId': 'x',
        'workspaceId': 'w',
        'name': 'n',
        'createdAt': t0.toIso8601String(),
        'updatedAt': t0.toIso8601String(),
      });
      expect(bare.scope, ProfileEntityScope.global);
      expect(bare.status, ProfileEntityStatus.draft);
      expect(bare.confidence, 0.5);
      expect(bare.version, '1.0.0');
      await host.profiles.deleteProfile(p.profileId);
      expect(await host.profiles.getProfile(p.profileId), isNull);
    });

    test('a context bundle can be rebuilt and compared', () async {
      await host.facts.saveFact(Fact(
          factId: 'f1',
          workspaceId: 'w1',
          factType: 'x',
          summary: 'lunch',
          occurredAt: t0,
          candidateId: 'c',
          createdAt: t0));
      final b = await rt.contextService
          .buildContext(workspaceId: 'w1', query: 'lunch');
      final again = await rt.contextService.reproduceContext(b.bundleId);
      expect(again.identical, isTrue);
      await expectLater(
          rt.contextService.reproduceContext('nope'), throwsArgumentError);
      final tool = await kit.call('factgraph.context.reproduce', {
        'query': {
          'text': 'lunch',
          'entityIds': ['e'],
          'factTypes': ['x']
        },
        'budget': {'maxTokens': 500, 'maxNodes': 5, 'maxSentences': 5}
      });
      expect(tool['ok'], true, reason: '$tool');
      await expectLater(
          rt.contextService.transitionSummary('nope', 'refresh.complete'),
          throwsArgumentError);
      await host.context.saveSummaryNode(node('s1'));
      await expectLater(
          rt.contextService.transitionSummary('s1', 'no.such.trigger'),
          throwsA(anything));
      await expectLater(
          rt.contextService
              .getClaim('nope')
              .then((c) => c ?? (throw ArgumentError('Claim not found'))),
          throwsArgumentError);
    });
  });
}
