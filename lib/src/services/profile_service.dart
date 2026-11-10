/// ProfileService - profiles as L3 entities (spec 16): created or promoted from
/// patterns, taken through validation, publishing and deprecation, applied, and
/// improved from outcomes.
///
/// A profile's metric and policy definitions are carried as data and never
/// interpreted here; scoring something against a profile and deciding is the
/// profile runtime's. This service owns the entity, its lifecycle
/// (`profileLifecycle`), where it came from, and the learning loop over its
/// recorded uses.
library;

import '../domain/entities/pattern.dart';
import '../ports/profile_storage_port.dart';
import '../graph/fact_edge.dart';
import '../state/lifecycles.dart';
import '../state/state_machine.dart';
import '../state/transitions.dart';
import 'edge_trigger_service.dart';
import 'id_generator.dart';

/// Drafts the policies of a profile promoted from a pattern (usually with a
/// model). Without one the promoted profile has metrics only.
typedef ProfilePolicyGenerator = Future<List<Map<String, dynamic>>> Function(
    Pattern pattern);

ProfileEntityScope scopeOfPattern(Pattern p) => switch (p.scope.name) {
      'person' || 'user' => ProfileEntityScope.person,
      'team' => ProfileEntityScope.team,
      'project' => ProfileEntityScope.project,
      _ => ProfileEntityScope.global,
    };

/// Metrics a pattern's features imply: `risk_indicators` (fact types) give a
/// risk metric (weight 0.4); `confidence_patterns` give an uncertainty metric
/// computed as `1 - avgConfidence` (weight 0.3).
List<Map<String, dynamic>> metricsFromPattern(Pattern pattern) => [
      if (pattern.features.containsKey('risk_indicators'))
        {
          'id': 'risk',
          'name': 'Risk Level',
          'source': {
            'type': 'factgraph',
            'factTypes': [
              for (final t in (pattern.features['risk_indicators'] as List))
                '$t',
            ],
          },
          'weight': 0.4,
        },
      if (pattern.features.containsKey('confidence_patterns'))
        {
          'id': 'uncertainty',
          'name': 'Uncertainty',
          'source': {'type': 'computed', 'expression': '1 - avgConfidence'},
          'weight': 0.3,
        },
    ];

class ProfileLearningConfig {
  const ProfileLearningConfig({
    this.accepted = 0.02,
    this.effective = 0.05,
    this.overridden = -0.03,
    this.ineffective = -0.08,
    this.deprecateBelow = 0.4,
    this.overrideWindow = 10,
    this.overrideLimit = 5,
  });

  /// Confidence change per outcome type.
  final double accepted, effective, overridden, ineffective;

  /// A profile whose confidence falls under this is deprecated.
  final double deprecateBelow;

  /// A profile overridden at least [overrideLimit] times in its last
  /// [overrideWindow] recorded outcomes is marked for policy review.
  final int overrideWindow, overrideLimit;
}

/// How a profile relates to a skill.
enum ProfileSkillRelation { appliesTo, derivedFrom, overrides }

class ProfileService {
  ProfileService({
    required ProfileStoragePort storage,
    EdgeTriggerService? edges,
    this.policyGenerator,
    this.learning = const ProfileLearningConfig(),
    DateTime Function()? clock,
  })  : _storage = storage,
        _edges = edges,
        _clock = clock ?? DateTime.now;

  final ProfileStoragePort _storage;
  final EdgeTriggerService? _edges;
  final ProfilePolicyGenerator? policyGenerator;
  final ProfileLearningConfig learning;
  final DateTime Function() _clock;

  Future<ProfileEntity> _require(String id) async {
    final p = await _storage.getProfile(id);
    if (p == null) throw ArgumentError('ProfileEntity not found: $id');
    return p;
  }

  // ---- creating ------------------------------------------------------------------------

  Future<ProfileEntity> create({
    required String workspaceId,
    required String name,
    ProfileEntityScope scope = ProfileEntityScope.global,
    List<Map<String, dynamic>> metrics = const [],
    List<Map<String, dynamic>> decisionPolicies = const [],
    List<Map<String, dynamic>> expressionPolicies = const [],
    List<String> applicableSkillIds = const [],
    String description = '',
  }) async {
    final now = _clock();
    final profile = ProfileEntity(
      profileId: generateId('profile'),
      workspaceId: workspaceId,
      name: name,
      description: description,
      scope: scope,
      metrics: metrics,
      decisionPolicies: decisionPolicies,
      expressionPolicies: expressionPolicies,
      applicableSkillIds: applicableSkillIds,
      createdAt: now,
      updatedAt: now,
    );
    await _storage.saveProfile(profile);
    await _bindSkills(profile);
    return profile;
  }

  /// Promote a confirmed or codified pattern into a draft profile
  /// (`profile:<patternId>`; promoting again returns the same profile). Metrics
  /// come from the pattern's features; policies from [policyGenerator] when
  /// given. The pattern is linked to the profile by a `promotedTo` edge.
  Future<ProfileEntity> promotePattern(
    Pattern pattern, {
    List<String> applicableSkillIds = const [],
  }) async {
    if (pattern.status != PatternStatus.confirmed &&
        pattern.status != PatternStatus.codified) {
      throw StateError(
          'Pattern ${pattern.patternId} is ${pattern.status.name}; only a confirmed or codified pattern is promoted');
    }
    final id = 'profile:${pattern.patternId}';
    final existing = await _storage.getProfile(id);
    if (existing != null) return existing;
    final now = _clock();
    final policies = await policyGenerator?.call(pattern) ?? const [];
    final profile = ProfileEntity(
      profileId: id,
      workspaceId: pattern.workspaceId,
      name: '${pattern.name} ProfileEntity',
      description: 'Auto-generated from pattern: ${pattern.description}',
      scope: scopeOfPattern(pattern),
      metrics: metricsFromPattern(pattern),
      decisionPolicies: policies,
      sourcePatternIds: [pattern.patternId],
      applicableSkillIds: applicableSkillIds,
      confidence: pattern.confidence,
      createdAt: now,
      updatedAt: now,
    );
    await _storage.saveProfile(profile);
    await _edges?.link(EdgeType.promotedTo, pattern.patternId, id,
        workspaceId: pattern.workspaceId,
        metadata: {'promotionType': 'pattern_to_profile'});
    await _bindSkills(profile);
    return profile;
  }

  Future<void> _bindSkills(ProfileEntity p) async {
    for (final s in p.applicableSkillIds) {
      await _edges?.link(EdgeType.appliedTo, p.profileId, s,
          workspaceId: p.workspaceId, metadata: {'relation': 'appliesTo'});
    }
  }

  /// Relate a profile to a skill (spec 16 §9): `appliesTo` (it is applied to the
  /// skill, and the skill joins `applicableSkillIds`), `derivedFrom` (it was
  /// learned from the skill's runs) or `overrides` (it replaces another profile
  /// for the skill).
  Future<ProfileEntity> bindSkill(
    String profileId,
    String skillId, {
    ProfileSkillRelation relation = ProfileSkillRelation.appliesTo,
  }) async {
    final p = await _require(profileId);
    switch (relation) {
      case ProfileSkillRelation.appliesTo:
        if (p.applicableSkillIds.contains(skillId)) return p;
        final updated = p.copyWith(
            applicableSkillIds: [...p.applicableSkillIds, skillId],
            updatedAt: _clock());
        await _storage.saveProfile(updated);
        await _bindSkills(updated.copyWith(applicableSkillIds: [skillId]));
        return updated;
      case ProfileSkillRelation.derivedFrom:
        await _edges?.link(EdgeType.derivedFrom, profileId, skillId,
            workspaceId: p.workspaceId, metadata: {'relation': 'derivedFrom'});
      case ProfileSkillRelation.overrides:
        await _edges?.link(EdgeType.relatesTo, profileId, skillId,
            workspaceId: p.workspaceId, metadata: {'relation': 'overrides'});
    }
    return p;
  }

  // ---- lifecycle -------------------------------------------------------------------------

  /// Move a profile along `profileLifecycle` (`validation.requested`,
  /// `validation.passed`, `validation.failed`, `fix.applied`,
  /// `publish.requested`, `issue.detected`, `issue.resolved`,
  /// `deprecation.scheduled`, `deprecation.requested`). [guardHolds] states
  /// whether the transition's guard holds; for `validation.requested` it is
  /// taken from the profile having metrics when omitted. Throws
  /// [InvalidTransitionError] when the lifecycle refuses it.
  Future<ProfileEntity> transition(
    String profileId,
    String trigger, {
    bool? guardHolds,
    String? reason,
  }) async {
    final p = await _require(profileId);
    final holds = guardHolds ??
        (trigger == 'validation.requested' ? p.metrics.isNotEmpty : null);
    final move = applyLifecycle(
      definition: profileLifecycle,
      values: ProfileEntityStatus.values,
      id: profileId,
      current: p.status,
      trigger: trigger,
      guardHolds: holds,
    );
    final updated = p.copyWith(
      status: move.status,
      updatedAt: _clock(),
      metadata: withStateChange(
          p.metadata,
          StateChange(
              from: move.from,
              to: move.to,
              trigger: trigger,
              at: _clock(),
              reason: reason)),
    );
    await _storage.saveProfile(updated);
    return updated;
  }

  // ---- reading ---------------------------------------------------------------------------

  Future<ProfileEntity?> get(String profileId) =>
      _storage.getProfile(profileId);

  Future<List<ProfileEntity>> list({
    String? workspaceId,
    ProfileEntityScope? scope,
    ProfileEntityStatus? status,
    String? skillId,
    String? patternId,
  }) =>
      _storage.queryProfiles(
          workspaceId: workspaceId,
          scope: scope,
          status: status,
          skillId: skillId,
          patternId: patternId);

  Future<List<ProfileApplicationRecord>> applications(String profileId) =>
      _storage.applicationsOf(profileId);

  // ---- use and learning -------------------------------------------------------------------

  /// Record that a profile was applied. Only an `active` or `published` profile
  /// can be. [aggregatedScore] defaults to the mean of [metrics].
  Future<ProfileApplicationRecord> recordApplication(
    String profileId, {
    required String contextId,
    required Map<String, double> metrics,
    required String decision,
    String? skillId,
    double? aggregatedScore,
  }) async {
    final p = await _require(profileId);
    if (p.status != ProfileEntityStatus.active &&
        p.status != ProfileEntityStatus.published) {
      throw StateError(
          'ProfileEntity $profileId is ${p.status.name}; only an active or published profile is applied');
    }
    final record = ProfileApplicationRecord(
      recordId: generateId('papp'),
      profileId: profileId,
      profileVersion: p.version,
      contextId: contextId,
      skillId: skillId,
      appliedAt: _clock(),
      metrics: metrics,
      aggregatedScore: aggregatedScore ??
          (metrics.isEmpty
              ? 0.0
              : metrics.values.reduce((a, b) => a + b) / metrics.length),
      decision: decision,
    );
    await _storage.saveApplication(record);
    return record;
  }

  /// Record how an application turned out and learn from it: the profile's
  /// confidence moves by the outcome (accepted +0.02, effective +0.05,
  /// overridden −0.03, ineffective −0.08, within 0..1); under 0.4 the profile is
  /// deprecated (an active one by `deprecation.requested`, a published one by
  /// `deprecation.scheduled`); one overridden in 5 of its last 10 outcomes is
  /// marked `needsPolicyReview` (changing the policies is not done here).
  Future<ProfileEntity> recordOutcome(
    String recordId,
    ProfileOutcomeType type, {
    String? feedback,
    double? effectivenessScore,
  }) async {
    final record = await _storage.getApplication(recordId);
    if (record == null) throw ArgumentError('Application not found: $recordId');
    await _storage.saveApplication(record.withOutcome(ProfileOutcome(
      type: type,
      recordedAt: _clock(),
      feedback: feedback,
      effectivenessScore: effectivenessScore,
    )));
    var p = await _require(record.profileId);
    final delta = switch (type) {
      ProfileOutcomeType.accepted => learning.accepted,
      ProfileOutcomeType.effective => learning.effective,
      ProfileOutcomeType.overridden => learning.overridden,
      ProfileOutcomeType.ineffective => learning.ineffective,
    };
    final confidence = (p.confidence + delta).clamp(0.0, 1.0);
    final recent = (await _storage.applicationsOf(p.profileId))
        .where((a) => a.outcome != null)
        .toList();
    final window = recent.length > learning.overrideWindow
        ? recent.sublist(recent.length - learning.overrideWindow)
        : recent;
    final overrides = window
        .where((a) => a.outcome!.type == ProfileOutcomeType.overridden)
        .length;
    p = p.copyWith(
      confidence: confidence,
      updatedAt: _clock(),
      metadata: overrides >= learning.overrideLimit
          ? {...p.metadata, 'needsPolicyReview': true}
          : p.metadata,
    );
    await _storage.saveProfile(p);
    if (confidence < learning.deprecateBelow) {
      if (p.status == ProfileEntityStatus.active) {
        return transition(p.profileId, 'deprecation.requested',
            guardHolds: true, reason: 'confidence $confidence');
      }
      if (p.status == ProfileEntityStatus.published) {
        return transition(p.profileId, 'deprecation.scheduled',
            guardHolds: true, reason: 'confidence $confidence');
      }
    }
    return p;
  }
}
