/// The profile entity (L3) and its storage.
///
/// A profile bundles how something is appraised and how to decide and speak on
/// it. The fact graph keeps the profile as an entity with a lifecycle, its
/// sources and its usage; the definitions of metrics and policies are data it
/// carries but does not interpret (they belong to the profile runtime), so they
/// are held as plain maps.
library;

enum ProfileEntityScope { person, team, project, global }

enum ProfileEntityStatus {
  draft,
  validating,
  validationFail,
  active,
  published,
  suspended,
  deprecated,
}

class ProfileEntity {
  const ProfileEntity({
    required this.profileId,
    required this.workspaceId,
    required this.name,
    required this.createdAt,
    required this.updatedAt,
    this.description = '',
    this.version = '1.0.0',
    this.scope = ProfileEntityScope.global,
    this.metrics = const [],
    this.decisionPolicies = const [],
    this.expressionPolicies = const [],
    this.sourcePatternIds = const [],
    this.applicableSkillIds = const [],
    this.status = ProfileEntityStatus.draft,
    this.confidence = 0.5,
    this.metadata = const {},
  });

  final String profileId, workspaceId, name, description, version;
  final ProfileEntityScope scope;

  /// Appraisal metric definitions, as the profile runtime defines them.
  final List<Map<String, dynamic>> metrics;
  final List<Map<String, dynamic>> decisionPolicies, expressionPolicies;

  /// The patterns this profile was learned from.
  final List<String> sourcePatternIds;

  /// The skills it applies to.
  final List<String> applicableSkillIds;
  final ProfileEntityStatus status;
  final double confidence;
  final DateTime createdAt, updatedAt;
  final Map<String, dynamic> metadata;

  Map<String, dynamic> toJson() => {
        'profileId': profileId,
        'workspaceId': workspaceId,
        'name': name,
        'description': description,
        'version': version,
        'scope': scope.name,
        'metrics': metrics,
        'decisionPolicies': decisionPolicies,
        'expressionPolicies': expressionPolicies,
        'sourcePatternIds': sourcePatternIds,
        'applicableSkillIds': applicableSkillIds,
        'status': status.name,
        'confidence': confidence,
        'createdAt': createdAt.toUtc().toIso8601String(),
        'updatedAt': updatedAt.toUtc().toIso8601String(),
        'metadata': metadata,
      };

  factory ProfileEntity.fromJson(Map<String, dynamic> j) => ProfileEntity(
        profileId: j['profileId'] as String,
        workspaceId: j['workspaceId'] as String,
        name: j['name'] as String,
        description: (j['description'] as String?) ?? '',
        version: (j['version'] as String?) ?? '1.0.0',
        scope: ProfileEntityScope.values
            .byName((j['scope'] as String?) ?? 'global'),
        metrics: [
          for (final m in (j['metrics'] as List?) ?? const [])
            (m as Map).cast<String, dynamic>()
        ],
        decisionPolicies: [
          for (final m in (j['decisionPolicies'] as List?) ?? const [])
            (m as Map).cast<String, dynamic>()
        ],
        expressionPolicies: [
          for (final m in (j['expressionPolicies'] as List?) ?? const [])
            (m as Map).cast<String, dynamic>()
        ],
        sourcePatternIds:
            ((j['sourcePatternIds'] as List?) ?? const []).cast<String>(),
        applicableSkillIds:
            ((j['applicableSkillIds'] as List?) ?? const []).cast<String>(),
        status: ProfileEntityStatus.values
            .byName((j['status'] as String?) ?? 'draft'),
        confidence: ((j['confidence'] as num?) ?? 0.5).toDouble(),
        createdAt: DateTime.parse(j['createdAt'] as String),
        updatedAt: DateTime.parse(j['updatedAt'] as String),
        metadata: ((j['metadata'] as Map?) ?? const {}).cast<String, dynamic>(),
      );

  ProfileEntity copyWith({
    String? name,
    String? description,
    String? version,
    ProfileEntityScope? scope,
    List<Map<String, dynamic>>? metrics,
    List<Map<String, dynamic>>? decisionPolicies,
    List<Map<String, dynamic>>? expressionPolicies,
    List<String>? sourcePatternIds,
    List<String>? applicableSkillIds,
    ProfileEntityStatus? status,
    double? confidence,
    DateTime? updatedAt,
    Map<String, dynamic>? metadata,
  }) =>
      ProfileEntity(
        profileId: profileId,
        workspaceId: workspaceId,
        name: name ?? this.name,
        description: description ?? this.description,
        version: version ?? this.version,
        scope: scope ?? this.scope,
        metrics: metrics ?? this.metrics,
        decisionPolicies: decisionPolicies ?? this.decisionPolicies,
        expressionPolicies: expressionPolicies ?? this.expressionPolicies,
        sourcePatternIds: sourcePatternIds ?? this.sourcePatternIds,
        applicableSkillIds: applicableSkillIds ?? this.applicableSkillIds,
        status: status ?? this.status,
        confidence: confidence ?? this.confidence,
        createdAt: createdAt,
        updatedAt: updatedAt ?? this.updatedAt,
        metadata: metadata ?? this.metadata,
      );
}

enum ProfileOutcomeType { accepted, overridden, effective, ineffective }

class ProfileOutcome {
  const ProfileOutcome({
    required this.type,
    required this.recordedAt,
    this.feedback,
    this.effectivenessScore,
  });

  final ProfileOutcomeType type;
  final String? feedback;
  final double? effectivenessScore;
  final DateTime recordedAt;

  Map<String, dynamic> toJson() => {
        'type': type.name,
        if (feedback != null) 'feedback': feedback,
        if (effectivenessScore != null)
          'effectivenessScore': effectivenessScore,
        'recordedAt': recordedAt.toUtc().toIso8601String(),
      };

  factory ProfileOutcome.fromJson(Map<String, dynamic> j) => ProfileOutcome(
        type: ProfileOutcomeType.values.byName(j['type'] as String),
        feedback: j['feedback'] as String?,
        effectivenessScore: (j['effectivenessScore'] as num?)?.toDouble(),
        recordedAt: DateTime.parse(j['recordedAt'] as String),
      );
}

/// One use of a profile, with what it said and, later, how it turned out.
class ProfileApplicationRecord {
  const ProfileApplicationRecord({
    required this.recordId,
    required this.profileId,
    required this.profileVersion,
    required this.contextId,
    required this.appliedAt,
    required this.decision,
    this.skillId,
    this.metrics = const {},
    this.aggregatedScore = 0.0,
    this.outcome,
  });

  final String recordId, profileId, profileVersion, contextId, decision;
  final String? skillId;
  final DateTime appliedAt;
  final Map<String, double> metrics;
  final double aggregatedScore;
  final ProfileOutcome? outcome;

  Map<String, dynamic> toJson() => {
        'recordId': recordId,
        'profileId': profileId,
        'profileVersion': profileVersion,
        'contextId': contextId,
        'appliedAt': appliedAt.toUtc().toIso8601String(),
        'decision': decision,
        if (skillId != null) 'skillId': skillId,
        'metrics': metrics,
        'aggregatedScore': aggregatedScore,
        if (outcome != null) 'outcome': outcome!.toJson(),
      };

  factory ProfileApplicationRecord.fromJson(Map<String, dynamic> j) =>
      ProfileApplicationRecord(
        recordId: j['recordId'] as String,
        profileId: j['profileId'] as String,
        profileVersion: j['profileVersion'] as String,
        contextId: j['contextId'] as String,
        appliedAt: DateTime.parse(j['appliedAt'] as String),
        decision: j['decision'] as String,
        skillId: j['skillId'] as String?,
        metrics: {
          for (final e in (j['metrics'] as Map? ?? const {}).entries)
            '${e.key}': (e.value as num).toDouble(),
        },
        aggregatedScore: (j['aggregatedScore'] as num? ?? 0).toDouble(),
        outcome: j['outcome'] == null
            ? null
            : ProfileOutcome.fromJson(
                Map<String, dynamic>.from(j['outcome'] as Map)),
      );

  ProfileApplicationRecord withOutcome(ProfileOutcome o) =>
      ProfileApplicationRecord(
        recordId: recordId,
        profileId: profileId,
        profileVersion: profileVersion,
        contextId: contextId,
        appliedAt: appliedAt,
        decision: decision,
        skillId: skillId,
        metrics: metrics,
        aggregatedScore: aggregatedScore,
        outcome: o,
      );
}

abstract class ProfileStoragePort {
  Future<void> saveProfile(ProfileEntity profile);
  Future<ProfileEntity?> getProfile(String profileId);

  /// Profiles matching every given filter, oldest first.
  Future<List<ProfileEntity>> queryProfiles({
    String? workspaceId,
    ProfileEntityScope? scope,
    ProfileEntityStatus? status,
    String? skillId,
    String? patternId,
  });
  Future<void> deleteProfile(String profileId);

  Future<void> saveApplication(ProfileApplicationRecord record);
  Future<ProfileApplicationRecord?> getApplication(String recordId);

  /// A profile's applications, oldest first.
  Future<List<ProfileApplicationRecord>> applicationsOf(String profileId);
}

class InMemoryProfileStorage implements ProfileStoragePort {
  final Map<String, ProfileEntity> _profiles = {};
  final Map<String, ProfileApplicationRecord> _applications = {};

  @override
  Future<void> saveProfile(ProfileEntity profile) async =>
      _profiles[profile.profileId] = profile;

  @override
  Future<ProfileEntity?> getProfile(String profileId) async =>
      _profiles[profileId];

  @override
  Future<List<ProfileEntity>> queryProfiles({
    String? workspaceId,
    ProfileEntityScope? scope,
    ProfileEntityStatus? status,
    String? skillId,
    String? patternId,
  }) async =>
      [
        for (final p in _profiles.values)
          if ((workspaceId == null || p.workspaceId == workspaceId) &&
              (scope == null || p.scope == scope) &&
              (status == null || p.status == status) &&
              (skillId == null || p.applicableSkillIds.contains(skillId)) &&
              (patternId == null || p.sourcePatternIds.contains(patternId)))
            p,
      ]..sort((a, b) => a.createdAt.compareTo(b.createdAt));

  @override
  Future<void> deleteProfile(String profileId) async {
    _profiles.remove(profileId);
  }

  @override
  Future<void> saveApplication(ProfileApplicationRecord record) async =>
      _applications[record.recordId] = record;

  @override
  Future<ProfileApplicationRecord?> getApplication(String recordId) async =>
      _applications[recordId];

  @override
  Future<List<ProfileApplicationRecord>> applicationsOf(
          String profileId) async =>
      [
        for (final a in _applications.values)
          if (a.profileId == profileId) a,
      ]..sort((a, b) => a.appliedAt.compareTo(b.appliedAt));
}
