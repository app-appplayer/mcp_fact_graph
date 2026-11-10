// Profiles as L3 entities (spec 16): creation, promotion, lifecycle, use,
// learning from outcomes.

import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:test/test.dart';

void main() {
  late InMemoryStorageContainer c;
  late ProfileService svc;
  late EdgeTriggerService edges;
  final t0 = DateTime(2026, 6, 1);

  Pattern pattern({
    PatternStatus status = PatternStatus.confirmed,
    Map<String, dynamic> features = const {
      'risk_indicators': ['late_payment', 'dispute'],
      'confidence_patterns': true,
    },
  }) =>
      Pattern(
        patternId: 'p1',
        workspaceId: 'w1',
        name: 'Careful buyer',
        description: 'Checks twice',
        features: features,
        confidence: 0.8,
        status: status,
        lastObservedAt: t0,
        createdAt: t0,
        updatedAt: t0,
      );

  setUp(() {
    c = InMemoryStorageContainer();
    edges = EdgeTriggerService(edges: c.edges, clock: () => t0);
    svc = ProfileService(storage: c.profiles, edges: edges, clock: () => t0);
  });

  Future<ProfileEntity> activeProfile() async {
    final p = await svc.create(workspaceId: 'w1', name: 'P', metrics: [
      {'id': 'risk'}
    ]);
    await svc.transition(p.profileId, 'validation.requested');
    return svc.transition(p.profileId, 'validation.passed', guardHolds: true);
  }

  group('promotion', () {
    test('metrics come from the pattern; the profile is a linked draft',
        () async {
      final p =
          await svc.promotePattern(pattern(), applicableSkillIds: ['sk1']);
      expect(p.profileId, 'profile:p1');
      expect(p.status, ProfileEntityStatus.draft);
      expect(p.name, 'Careful buyer ProfileEntity');
      expect(p.metrics.map((m) => m['id']), ['risk', 'uncertainty']);
      expect(p.metrics.first['weight'], 0.4);
      expect(
          p.metrics.first['source']['factTypes'], ['late_payment', 'dispute']);
      expect(p.sourcePatternIds, ['p1']);
      expect(p.confidence, 0.8);
      final promoted =
          await c.edges.queryEdges(const EdgeQuery(type: EdgeType.promotedTo));
      expect((promoted.single.sourceId, promoted.single.targetId),
          ('p1', 'profile:p1'));
      expect(promoted.single.metadata['promotionType'], 'pattern_to_profile');
      final applies =
          await c.edges.queryEdges(const EdgeQuery(type: EdgeType.appliedTo));
      expect((applies.single.sourceId, applies.single.targetId),
          ('profile:p1', 'sk1'));
    });

    test(
        'promoting again returns the same profile; only confirmed patterns promote',
        () async {
      final a = await svc.promotePattern(pattern());
      final b = await svc.promotePattern(pattern());
      expect(b.createdAt, a.createdAt);
      expect((await svc.list(workspaceId: 'w1')).length, 1);
      await expectLater(
          svc.promotePattern(pattern(status: PatternStatus.proposed)),
          throwsStateError);
    });

    test('a policy generator drafts decision policies', () async {
      final gen = ProfileService(
        storage: c.profiles,
        policyGenerator: (p) async => [
          {'when': 'risk > 0.7', 'action': 'escalate'}
        ],
      );
      final p = await gen.promotePattern(pattern());
      expect(p.decisionPolicies.single['action'], 'escalate');
    });

    test(
        'a pattern with no metric features gives a profile that cannot validate',
        () async {
      final p = await svc.promotePattern(pattern(features: const {}));
      expect(p.metrics, isEmpty);
      await expectLater(svc.transition(p.profileId, 'validation.requested'),
          throwsA(isA<InvalidTransitionError>()));
    });
  });

  group('lifecycle', () {
    test('draft to active to published, with history', () async {
      final active = await activeProfile();
      expect(active.status, ProfileEntityStatus.active);
      final published = await svc
          .transition(active.profileId, 'publish.requested', guardHolds: true);
      expect(published.status, ProfileEntityStatus.published);
      expect((published.metadata['stateHistory'] as List).length, 3);
      final suspended = await svc.transition(active.profileId, 'issue.detected',
          guardHolds: true);
      expect(suspended.status, ProfileEntityStatus.suspended);
      final resumed = await svc.transition(active.profileId, 'issue.resolved',
          guardHolds: true);
      expect(resumed.status, ProfileEntityStatus.published);
    });

    test('failed validation can be fixed and retried; deprecated is final',
        () async {
      final p = await svc.create(workspaceId: 'w1', name: 'P', metrics: [
        {'id': 'm'}
      ]);
      await svc.transition(p.profileId, 'validation.requested');
      final failed = await svc.transition(p.profileId, 'validation.failed',
          guardHolds: true);
      expect(failed.status, ProfileEntityStatus.validationFail);
      expect(
          (await svc.transition(p.profileId, 'fix.applied', guardHolds: true))
              .status,
          ProfileEntityStatus.validating);
      await svc.transition(p.profileId, 'validation.passed', guardHolds: true);
      final dep = await svc.transition(p.profileId, 'deprecation.requested',
          guardHolds: true, reason: 'obsolete');
      expect(dep.status, ProfileEntityStatus.deprecated);
      await expectLater(svc.transition(p.profileId, 'validation.requested'),
          throwsA(isA<InvalidTransitionError>()));
    });

    test('binding a skill records an edge once', () async {
      final p = await svc.create(workspaceId: 'w1', name: 'P');
      await svc.bindSkill(p.profileId, 'sk1');
      await svc.bindSkill(p.profileId, 'sk1');
      expect((await svc.get(p.profileId))!.applicableSkillIds, ['sk1']);
      expect(
          (await c.edges.queryEdges(const EdgeQuery(type: EdgeType.appliedTo)))
              .length,
          1);
      expect((await svc.list(skillId: 'sk1')).length, 1);
    });
  });

  group('use and learning', () {
    test(
        'only an active or published profile is applied; score defaults to the mean',
        () async {
      final draft = await svc.create(workspaceId: 'w1', name: 'D');
      await expectLater(
          svc.recordApplication(draft.profileId,
              contextId: 'ctx', metrics: {'a': 1}, decision: 'go'),
          throwsStateError);
      final p = await activeProfile();
      final r = await svc.recordApplication(p.profileId,
          contextId: 'ctx', metrics: {'a': 0.2, 'b': 0.6}, decision: 'warn');
      expect(r.aggregatedScore, closeTo(0.4, 1e-9));
      expect(r.profileVersion, '1.0.0');
      expect((await svc.applications(p.profileId)).single.decision, 'warn');
    });

    test('outcomes move confidence', () async {
      final p = await activeProfile(); // confidence 0.5
      Future<ProfileEntity> outcome(ProfileOutcomeType t) async {
        final r = await svc.recordApplication(p.profileId,
            contextId: 'c', metrics: {'a': 1}, decision: 'd');
        return svc.recordOutcome(r.recordId, t, feedback: 'fb');
      }

      expect((await outcome(ProfileOutcomeType.effective)).confidence,
          closeTo(0.55, 1e-9));
      expect((await outcome(ProfileOutcomeType.accepted)).confidence,
          closeTo(0.57, 1e-9));
      expect((await outcome(ProfileOutcomeType.overridden)).confidence,
          closeTo(0.54, 1e-9));
      expect((await outcome(ProfileOutcomeType.ineffective)).confidence,
          closeTo(0.46, 1e-9));
      final last = (await svc.applications(p.profileId)).last;
      expect(last.outcome!.type, ProfileOutcomeType.ineffective);
      expect(last.outcome!.feedback, 'fb');
    });

    test('confidence under 0.4 deprecates an active profile', () async {
      final p = await activeProfile();
      ProfileEntity? out;
      for (var i = 0; i < 3; i++) {
        final r = await svc.recordApplication(p.profileId,
            contextId: 'c', metrics: {'a': 1}, decision: 'd');
        out =
            await svc.recordOutcome(r.recordId, ProfileOutcomeType.ineffective);
        if (out.status == ProfileEntityStatus.deprecated) break;
      }
      expect(out!.status, ProfileEntityStatus.deprecated);
      expect(out.confidence, lessThan(0.4));
    });

    test('a published profile is deprecated by its own trigger', () async {
      final p = await activeProfile();
      await svc.transition(p.profileId, 'publish.requested', guardHolds: true);
      ProfileEntity? out;
      for (var i = 0; i < 3; i++) {
        final r = await svc.recordApplication(p.profileId,
            contextId: 'c', metrics: {'a': 1}, decision: 'd');
        out =
            await svc.recordOutcome(r.recordId, ProfileOutcomeType.ineffective);
        if (out.status == ProfileEntityStatus.deprecated) break;
      }
      expect(out!.status, ProfileEntityStatus.deprecated);
    });

    test('frequent overrides mark the profile for policy review', () async {
      final p = await activeProfile();
      await c.profiles.saveProfile((await c.profiles.getProfile(p.profileId))!
          .copyWith(confidence: 0.9));
      ProfileEntity? out;
      for (var i = 0; i < 5; i++) {
        final r = await svc.recordApplication(p.profileId,
            contextId: 'c', metrics: {'a': 1}, decision: 'd');
        out =
            await svc.recordOutcome(r.recordId, ProfileOutcomeType.overridden);
      }
      expect(out!.metadata['needsPolicyReview'], isTrue);
      expect(out.status, ProfileEntityStatus.active);
    });

    test('unknown ids are errors', () async {
      await expectLater(svc.recordOutcome('nope', ProfileOutcomeType.accepted),
          throwsArgumentError);
      await expectLater(svc.transition('nope', 'x'), throwsArgumentError);
    });
  });

  test('FactGraphRuntime exposes the service', () {
    expect(FactGraphRuntime.inMemory().profileService, isNotNull);
  });
}
