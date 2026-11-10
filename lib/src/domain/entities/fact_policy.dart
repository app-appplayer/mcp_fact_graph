/// FactPolicy entity model.
///
/// A policy is a versioned set of rules: `when` an expression holds, `then`
/// these actions (`otherwise` those). It decides classification, evaluation,
/// settlement and alerts, and it carries its own lifecycle and the way
/// conflicting rules are resolved (policy specification).
/// Note: Named FactPolicy to avoid conflict with mcp_bundle Policy
library;

/// Type of policy.
enum PolicyType {
  /// Classification policy.
  classification,

  /// Evaluation policy.
  evaluation,

  /// Settlement policy.
  settlement,

  /// Alert policy.
  alert;

  /// Create from string.
  static PolicyType fromString(String value) {
    switch (value.toLowerCase()) {
      case 'classification':
        return PolicyType.classification;
      case 'evaluation':
        return PolicyType.evaluation;
      case 'settlement':
        return PolicyType.settlement;
      case 'alert':
        return PolicyType.alert;
      default:
        return PolicyType.classification;
    }
  }
}

/// Where a policy version is in its life.
enum PolicyStatus {
  /// Being written.
  draft,

  /// Validated, waiting for approval.
  pending,

  /// In force.
  active,

  /// Temporarily switched off.
  suspended,

  /// Replaced or retired; kept for history and for reading past decisions.
  deprecated,

  /// Past its end date.
  expired,

  /// Kept only as a record.
  archived;

  static PolicyStatus fromString(String value) {
    return PolicyStatus.values.firstWhere(
      (e) => e.name == value,
      orElse: () => PolicyStatus.active,
    );
  }
}

/// How rules that match together are combined.
enum PolicyConflictResolution {
  /// The first matching rule (lowest priority number) is the only one.
  firstMatch,

  /// Every matching rule contributes its actions.
  allMatch,

  /// Every matching rule contributes, but for each action type only the
  /// highest-priority rule's actions stand.
  priorityMerge;

  static PolicyConflictResolution fromString(String value) {
    return PolicyConflictResolution.values.firstWhere(
      (e) => e.name == value,
      orElse: () => PolicyConflictResolution.firstMatch,
    );
  }
}

/// What to do when a rule's expression cannot be evaluated.
enum ExpressionErrorPolicy {
  /// The rule counts as not matched.
  skip,

  /// The whole evaluation is rejected.
  reject;

  static ExpressionErrorPolicy fromString(String value) {
    return ExpressionErrorPolicy.values.firstWhere(
      (e) => e.name == value,
      orElse: () => ExpressionErrorPolicy.skip,
    );
  }
}

/// One thing a rule asks to be done, written `type` plus its parameters (for
/// example `setState` with `state`, `enqueue` with `queue` and `item`).
class PolicyAction {
  const PolicyAction(this.type, [this.params = const {}]);

  final String type;
  final Map<String, dynamic> params;

  factory PolicyAction.fromJson(Map<String, dynamic> json) => PolicyAction(
        json['type'] as String? ?? '',
        (json['params'] as Map?)?.cast<String, dynamic>() ?? const {},
      );

  Map<String, dynamic> toJson() => {
        'type': type,
        if (params.isNotEmpty) 'params': params,
      };

  @override
  String toString() => 'PolicyAction($type)';
}

/// Rule within a policy.
class PolicyRule {
  /// Unique rule identifier.
  final String ruleId;

  /// Condition expression (the expression language of `mcp_bundle`).
  final String condition;

  /// Type of the action to execute when the condition holds; with [params] it
  /// is the rule's first action, and [actions] adds more.
  final String action;

  /// Rule priority (lower = evaluated first).
  final int priority;

  /// Parameters of [action].
  final Map<String, dynamic>? params;

  /// Human-readable name.
  final String? name;

  /// Whether the rule is in force.
  final bool enabled;

  /// Further actions to execute when the condition holds, after [action].
  final List<PolicyAction> actions;

  /// Actions to execute when the condition does not hold.
  final List<PolicyAction> otherwise;

  const PolicyRule({
    required this.ruleId,
    required this.condition,
    required this.action,
    this.priority = 0,
    this.params,
    this.name,
    this.enabled = true,
    this.actions = const [],
    this.otherwise = const [],
  });

  /// Every action to execute when the condition holds, in order.
  List<PolicyAction> get thenActions => [
        if (action.isNotEmpty) PolicyAction(action, params ?? const {}),
        ...actions,
      ];

  /// Create from JSON.
  factory PolicyRule.fromJson(Map<String, dynamic> json) {
    return PolicyRule(
      ruleId: json['ruleId'] as String? ?? '',
      condition: json['condition'] as String? ?? '',
      action: json['action'] as String? ?? '',
      priority: json['priority'] as int? ?? 0,
      params: json['params'] as Map<String, dynamic>?,
      name: json['name'] as String?,
      enabled: json['enabled'] as bool? ?? true,
      actions: [
        for (final a in (json['actions'] as List?) ?? const [])
          PolicyAction.fromJson((a as Map).cast<String, dynamic>()),
      ],
      otherwise: [
        for (final a in (json['otherwise'] as List?) ?? const [])
          PolicyAction.fromJson((a as Map).cast<String, dynamic>()),
      ],
    );
  }

  /// Convert to JSON.
  Map<String, dynamic> toJson() {
    return {
      'ruleId': ruleId,
      'condition': condition,
      'action': action,
      'priority': priority,
      if (params != null) 'params': params,
      if (name != null) 'name': name,
      if (!enabled) 'enabled': false,
      if (actions.isNotEmpty)
        'actions': actions.map((a) => a.toJson()).toList(),
      if (otherwise.isNotEmpty)
        'otherwise': otherwise.map((a) => a.toJson()).toList(),
    };
  }

  /// Create a copy with modifications.
  PolicyRule copyWith({
    String? ruleId,
    String? condition,
    String? action,
    int? priority,
    Map<String, dynamic>? params,
    String? name,
    bool? enabled,
    List<PolicyAction>? actions,
    List<PolicyAction>? otherwise,
  }) {
    return PolicyRule(
      ruleId: ruleId ?? this.ruleId,
      condition: condition ?? this.condition,
      action: action ?? this.action,
      priority: priority ?? this.priority,
      params: params ?? this.params,
      name: name ?? this.name,
      enabled: enabled ?? this.enabled,
      actions: actions ?? this.actions,
      otherwise: otherwise ?? this.otherwise,
    );
  }
}

/// FactPolicy defines rules for classification, evaluation, and settlement.
class FactPolicy {
  /// Unique policy identifier.
  final String policyId;

  /// Semantic version.
  final String version;

  /// Policy type.
  final PolicyType type;

  /// Applicable scope.
  final String scope;

  /// Policy rules.
  final List<PolicyRule> rules;

  /// When the policy becomes effective.
  final DateTime effectiveFrom;

  /// When the policy stops being effective (null = current).
  final DateTime? effectiveTo;

  /// Human-readable description.
  final String? description;

  /// When the policy was created.
  final DateTime createdAt;

  /// Workspace ID.
  final String? workspaceId;

  /// Human-readable name.
  final String? name;

  /// The entity type the policy applies to; null = any.
  final String? entityType;

  /// Further narrowing of the entities it applies to: an expression over
  /// `entity` that must hold.
  final String? filter;

  /// Where this version is in its life. A policy stored without one is active.
  final PolicyStatus status;

  /// How rules that match together are combined.
  final PolicyConflictResolution conflictResolution;

  /// What happens when a rule's expression fails.
  final ExpressionErrorPolicy onExpressionError;

  /// Free-form data (author, tags, the state history of the policy).
  final Map<String, dynamic> metadata;

  const FactPolicy({
    required this.policyId,
    required this.version,
    required this.type,
    required this.scope,
    this.rules = const [],
    required this.effectiveFrom,
    this.effectiveTo,
    this.description,
    required this.createdAt,
    this.workspaceId,
    this.name,
    this.entityType,
    this.filter,
    this.status = PolicyStatus.active,
    this.conflictResolution = PolicyConflictResolution.firstMatch,
    this.onExpressionError = ExpressionErrorPolicy.skip,
    this.metadata = const {},
  });

  /// Create from JSON.
  factory FactPolicy.fromJson(Map<String, dynamic> json) {
    return FactPolicy(
      policyId: json['policyId'] as String? ?? '',
      version: json['version'] as String? ?? '1.0.0',
      type: PolicyType.fromString(json['type'] as String? ?? 'classification'),
      scope: json['scope'] as String? ?? '',
      rules: (json['rules'] as List<dynamic>?)
              ?.map((e) => PolicyRule.fromJson(e as Map<String, dynamic>))
              .toList() ??
          [],
      effectiveFrom: json['effectiveFrom'] != null
          ? DateTime.parse(json['effectiveFrom'] as String)
          : DateTime.now(),
      effectiveTo: json['effectiveTo'] != null
          ? DateTime.parse(json['effectiveTo'] as String)
          : null,
      description: json['description'] as String?,
      createdAt: json['createdAt'] != null
          ? DateTime.parse(json['createdAt'] as String)
          : DateTime.now(),
      workspaceId: json['workspaceId'] as String?,
      name: json['name'] as String?,
      entityType: json['entityType'] as String?,
      filter: json['filter'] as String?,
      status: PolicyStatus.fromString(json['status'] as String? ?? 'active'),
      conflictResolution: PolicyConflictResolution.fromString(
          json['conflictResolution'] as String? ?? 'firstMatch'),
      onExpressionError: ExpressionErrorPolicy.fromString(
          json['onExpressionError'] as String? ?? 'skip'),
      metadata: (json['metadata'] as Map?)?.cast<String, dynamic>() ?? {},
    );
  }

  /// Convert to JSON.
  Map<String, dynamic> toJson() {
    return {
      'policyId': policyId,
      'version': version,
      'type': type.name,
      'scope': scope,
      if (rules.isNotEmpty) 'rules': rules.map((r) => r.toJson()).toList(),
      'effectiveFrom': effectiveFrom.toIso8601String(),
      if (effectiveTo != null) 'effectiveTo': effectiveTo!.toIso8601String(),
      if (description != null) 'description': description,
      'createdAt': createdAt.toIso8601String(),
      if (workspaceId != null) 'workspaceId': workspaceId,
      if (name != null) 'name': name,
      if (entityType != null) 'entityType': entityType,
      if (filter != null) 'filter': filter,
      'status': status.name,
      if (conflictResolution != PolicyConflictResolution.firstMatch)
        'conflictResolution': conflictResolution.name,
      if (onExpressionError != ExpressionErrorPolicy.skip)
        'onExpressionError': onExpressionError.name,
      if (metadata.isNotEmpty) 'metadata': metadata,
    };
  }

  /// Create a copy with modifications.
  FactPolicy copyWith({
    String? policyId,
    String? version,
    PolicyType? type,
    String? scope,
    List<PolicyRule>? rules,
    DateTime? effectiveFrom,
    DateTime? effectiveTo,
    String? description,
    DateTime? createdAt,
    String? workspaceId,
    String? name,
    String? entityType,
    String? filter,
    PolicyStatus? status,
    PolicyConflictResolution? conflictResolution,
    ExpressionErrorPolicy? onExpressionError,
    Map<String, dynamic>? metadata,
  }) {
    return FactPolicy(
      policyId: policyId ?? this.policyId,
      version: version ?? this.version,
      type: type ?? this.type,
      scope: scope ?? this.scope,
      rules: rules ?? this.rules,
      effectiveFrom: effectiveFrom ?? this.effectiveFrom,
      effectiveTo: effectiveTo ?? this.effectiveTo,
      description: description ?? this.description,
      createdAt: createdAt ?? this.createdAt,
      workspaceId: workspaceId ?? this.workspaceId,
      name: name ?? this.name,
      entityType: entityType ?? this.entityType,
      filter: filter ?? this.filter,
      status: status ?? this.status,
      conflictResolution: conflictResolution ?? this.conflictResolution,
      onExpressionError: onExpressionError ?? this.onExpressionError,
      metadata: metadata ?? this.metadata,
    );
  }

  /// Check if the policy is currently effective: in its window and active.
  bool get isCurrentlyEffective => isEffectiveAt(DateTime.now());

  /// Whether the policy was in force at [at]: inside its effectiveness window
  /// and `active`.
  bool isEffectiveAt(DateTime at) {
    if (status != PolicyStatus.active) return false;
    if (at.isBefore(effectiveFrom)) return false;
    if (effectiveTo != null && at.isAfter(effectiveTo!)) return false;
    return true;
  }

  /// Whether this version was in force at [at], whatever it has become since.
  ///
  /// It was if [at] is inside its effectiveness window, it was ever past
  /// `draft`/`pending`, and [at] does not fall in a period it was suspended
  /// (read from `metadata['stateHistory']`). Approval time does not matter: a
  /// version that starts in January and is approved in June was in force in
  /// March.
  bool wasInForceAt(DateTime at) {
    if (status == PolicyStatus.draft || status == PolicyStatus.pending) {
      return false;
    }
    if (at.isBefore(effectiveFrom)) return false;
    if (effectiveTo != null && at.isAfter(effectiveTo!)) return false;
    final history = metadata['stateHistory'];
    if (history is List) {
      DateTime? suspendedSince;
      for (final entry in history) {
        if (entry is! Map) continue;
        final when = DateTime.tryParse('${entry['at']}');
        if (when == null) continue;
        if (entry['to'] == 'SUSPENDED') {
          suspendedSince = when;
        } else if (suspendedSince != null) {
          if (!at.isBefore(suspendedSince) && at.isBefore(when)) return false;
          suspendedSince = null;
        }
      }
      if (suspendedSince != null && !at.isBefore(suspendedSince)) return false;
    } else if (status == PolicyStatus.suspended) {
      return false;
    }
    return true;
  }

  /// Get rules sorted by priority.
  List<PolicyRule> get sortedRules {
    final sorted = List<PolicyRule>.from(rules);
    sorted.sort((a, b) => a.priority.compareTo(b.priority));
    return sorted;
  }
}
