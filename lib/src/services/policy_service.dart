/// PolicyService - versioned policies and their evaluation.
///
/// A policy is a versioned set of rules (`when` an expression holds, `then`
/// these actions, `otherwise` those). The service keeps every version, moves
/// each through its lifecycle, picks the version that was in force at an
/// instant (so a decision can be re-read under the policy it was made under),
/// and evaluates the applicable policies for an entity: it collects them, sorts
/// their rules, evaluates the expressions, resolves conflicts and returns the
/// decision with the actions to carry out and an audit record. It carries out
/// no action itself.
library;

import 'package:mcp_bundle/mcp_bundle.dart'
    show EvaluationContext, ExpressionEvaluator, Lexer, Parser;

import '../domain/entities/fact_policy.dart';
import '../ports/storage_port.dart';
import '../state/lifecycles.dart';
import '../state/state_machine.dart';
import '../state/transitions.dart';
import '../storage/in_memory_storage.dart' show compareVersions;
import 'id_generator.dart';
import 'policy_extensions.dart';

/// What a policy evaluation decided.
enum PolicyDecision {
  /// Nothing stands in the way; carry out the actions.
  allow,

  /// A rule said no (`reject` action).
  reject,

  /// A rule asked for the matter to wait (`defer` action).
  defer,
}

/// The action types the service understands: state, relation, queue and
/// notification actions of the specification, and the control actions that
/// shape the decision itself.
const Set<String> policyActionTypes = {
  'setState',
  'updateFields',
  'setFlag',
  'createEdge',
  'removeEdge',
  'propagate',
  'enqueue',
  'emit',
  'log',
  'alert',
  // control
  'allow',
  'reject',
  'defer',
  'skip',
};

/// A policy was refused entry into force because it is not valid.
class PolicyInvalidError extends StateError {
  PolicyInvalidError(this.policyId, this.version, this.issues)
      : super('Policy $policyId $version is not valid: ${issues.join('; ')}');

  final String policyId;
  final String version;
  final List<String> issues;
}

/// A rule that matched, and which branch it took.
class MatchedRule {
  const MatchedRule({
    required this.policyId,
    required this.version,
    required this.ruleId,
    required this.priority,
    required this.branch,
  });

  final String policyId;
  final String version;
  final String ruleId;
  final int priority;

  /// `then` when the condition held, `otherwise` when it did not.
  final String branch;
}

/// An action to carry out, with the rule that asked for it.
class PendingAction {
  const PendingAction({
    required this.action,
    required this.policyId,
    required this.version,
    required this.ruleId,
  });

  final PolicyAction action;
  final String policyId;
  final String version;
  final String ruleId;
}

/// A policy considered in an evaluation.
class EvaluatedPolicy {
  const EvaluatedPolicy({
    required this.policyId,
    required this.version,
    required this.rulesMatched,
    this.skippedReason,
  });

  final String policyId;
  final String version;
  final int rulesMatched;

  /// Why the policy did not apply (filter did not hold, ...), or null.
  final String? skippedReason;
}

/// The record of an evaluation, for audit and for reproducing it.
class PolicyAudit {
  const PolicyAudit({
    required this.traceId,
    required this.evaluatedAt,
    required this.asOf,
    required this.policyVersions,
    required this.errors,
    required this.dryRun,
  });

  final String traceId;
  final DateTime evaluatedAt;

  /// The instant the policy versions were chosen for.
  final DateTime asOf;

  /// `policyId` -> the version evaluated.
  final Map<String, String> policyVersions;

  /// Expression errors met while evaluating (rule id and message).
  final List<String> errors;

  /// Whether the evaluation was a dry run (no audit sink was told).
  final bool dryRun;
}

/// The result of evaluating policies for an entity.
class FactPolicyEvaluationResult {
  const FactPolicyEvaluationResult({
    required this.success,
    required this.decision,
    required this.policies,
    required this.matchedRules,
    required this.actions,
    required this.evaluationTime,
    required this.audit,
    this.reason,
    this.errorCode,
  });

  /// False when an expression error rejected the evaluation.
  final bool success;
  final PolicyDecision decision;
  final List<EvaluatedPolicy> policies;
  final List<MatchedRule> matchedRules;

  /// The actions to carry out, in order, without the control actions
  /// (`allow`, `reject`, `defer`, `skip`) that shaped the decision.
  final List<PendingAction> actions;
  final String? reason;
  final String? errorCode;
  final Duration evaluationTime;
  final PolicyAudit audit;
}

/// Receives the audit record of every evaluation that is not a dry run.
typedef PolicyAuditSink = void Function(
    PolicyAudit audit, FactPolicyEvaluationResult result);

/// Versioned policies: register, validate, move through the lifecycle, select
/// as of an instant, evaluate.
class PolicyService {
  PolicyService({
    required PolicyStoragePort storage,
    PolicyAuditSink? auditSink,
    DateTime Function()? clock,
    PolicyFunctionRegistry? functions,
  })  : _storage = storage,
        _auditSink = auditSink,
        _functions = functions,
        _clock = clock ?? DateTime.now;

  final PolicyFunctionRegistry? _functions;

  final PolicyStoragePort _storage;
  final PolicyAuditSink? _auditSink;
  final DateTime Function() _clock;

  // ---- management --------------------------------------------------------

  /// Register a new policy as a `draft`. The definition's `policyId` must not
  /// exist yet.
  Future<FactPolicy> register(FactPolicy definition) async {
    if (await _storage.getPolicy(definition.policyId) != null) {
      throw StateError('Policy ${definition.policyId} already exists');
    }
    final draft = definition.copyWith(
      status: PolicyStatus.draft,
      createdAt: _clock(),
    );
    await _storage.savePolicy(draft);
    return draft;
  }

  /// Create a new version of an existing policy as a `draft`. The version is
  /// the definition's when it is newer than the latest, else the latest with
  /// its patch number raised. Earlier versions are left as they are.
  Future<FactPolicy> update(String policyId, FactPolicy definition) async {
    final latest = await _storage.getPolicy(policyId);
    if (latest == null) throw ArgumentError('Policy not found: $policyId');
    final version = compareVersions(definition.version, latest.version) > 0
        ? definition.version
        : _nextPatch(latest.version);
    final draft = definition.copyWith(
      policyId: policyId,
      version: version,
      status: PolicyStatus.draft,
      createdAt: _clock(),
    );
    await _storage.savePolicy(draft);
    return draft;
  }

  /// The problems with a policy that stop it from coming into force: an
  /// expression that does not parse, a duplicate rule id, an unknown action
  /// type, an effectiveness window that ends before it starts.
  List<String> validate(FactPolicy policy) {
    final issues = <String>[];
    if (policy.effectiveTo != null &&
        !policy.effectiveTo!.isAfter(policy.effectiveFrom)) {
      issues.add('effectiveTo is not after effectiveFrom');
    }
    final filter = policy.filter;
    if (filter != null && filter.trim().isNotEmpty) {
      final problem = _parseProblem(filter);
      if (problem != null) issues.add('filter: $problem');
    }
    final seen = <String>{};
    for (final rule in policy.rules) {
      if (!seen.add(rule.ruleId))
        issues.add('duplicate rule id ${rule.ruleId}');
      if (rule.condition.trim().isEmpty) {
        issues.add('rule ${rule.ruleId}: empty condition');
      } else {
        final problem = _parseProblem(rule.condition);
        if (problem != null) issues.add('rule ${rule.ruleId}: $problem');
      }
      for (final a in [...rule.thenActions, ...rule.otherwise]) {
        if (!policyActionTypes.contains(a.type) && a.type != superAction) {
          issues.add('rule ${rule.ruleId}: unknown action type "${a.type}"');
        }
      }
      if (rule.thenActions.isEmpty && rule.otherwise.isEmpty) {
        issues.add('rule ${rule.ruleId}: no action');
      }
    }
    return issues;
  }

  /// Apply a lifecycle trigger (`policy.validate`, `policy.approve`,
  /// `policy.suspend`, `policy.resume`, `policy.deprecate`, `policy.expire`,
  /// `policy.archive`) to one version. `policy.validate` is refused with
  /// [PolicyInvalidError] while [validate] finds problems. Approving a version
  /// deprecates the version that was in force and ends its window where the new
  /// one begins. The change is appended to the policy's `stateHistory`.
  Future<FactPolicy> transition(
    String policyId,
    String version,
    String trigger, {
    String? reason,
  }) async {
    final policy = await _storage.getPolicyVersion(policyId, version);
    if (policy == null) {
      throw ArgumentError('Policy not found: $policyId $version');
    }
    if (trigger == 'policy.validate') {
      final issues = validate(policy);
      if (issues.isNotEmpty)
        throw PolicyInvalidError(policyId, version, issues);
    }
    final move = applyLifecycle(
      definition: policyLifecycle,
      values: PolicyStatus.values,
      id: '$policyId@$version',
      current: policy.status,
      trigger: trigger,
      guardHolds: trigger == 'policy.suspend' ? reason != null : null,
    );
    final now = _clock();
    if (trigger == 'policy.approve') {
      await _retirePreviousVersions(policy, now);
    }
    final updated = policy.copyWith(
      status: move.status,
      metadata: withStateChange(
        policy.metadata,
        StateChange(
          from: move.from,
          to: move.to,
          trigger: trigger,
          at: now,
          reason: reason,
        ),
      ),
    );
    await _storage.savePolicy(updated);
    return updated;
  }

  /// Bring a version into force: validate it, approve it. A version already
  /// past `draft` continues from where it is.
  Future<FactPolicy> activate(String policyId, String version) async {
    var policy = await _storage.getPolicyVersion(policyId, version);
    if (policy == null) {
      throw ArgumentError('Policy not found: $policyId $version');
    }
    if (policy.status == PolicyStatus.draft) {
      policy = await transition(policyId, version, 'policy.validate');
    }
    if (policy.status == PolicyStatus.pending) {
      final problems = compatibilityProblems(policy, await _versionsInForce());
      if (problems.isNotEmpty)
        throw PolicyInvalidError(policyId, version, problems);
      policy = await transition(policyId, version, 'policy.approve');
    }
    return policy;
  }

  /// Put the version before the one in force back in force (policy
  /// versioning, rollback): the highest earlier version that is not archived.
  /// The version in force is deprecated by the approval of the earlier one.
  Future<FactPolicy> rollback(String policyId) async {
    final current = await _inForce(policyId, _clock());
    if (current == null) {
      throw StateError('Policy $policyId has no version in force');
    }
    final earlier = [
      for (final p in await getHistory(policyId))
        if (compareVersions(p.version, current.version) < 0 &&
            p.status != PolicyStatus.archived)
          p,
    ]..sort((a, b) => compareVersions(b.version, a.version));
    if (earlier.isEmpty) {
      throw StateError('Policy $policyId has no version to roll back to');
    }
    final target = earlier.first;
    // A retired version is brought back as a new draft of the same rules
    // under the next version number, so history stays intact.
    final revived = await update(
        policyId,
        FactPolicy(
          policyId: policyId,
          version: target.version,
          type: target.type,
          scope: target.scope,
          rules: target.rules,
          effectiveFrom: _clock(),
          description: target.description,
          createdAt: _clock(),
          workspaceId: target.workspaceId,
          name: target.name,
          entityType: target.entityType,
          filter: target.filter,
          conflictResolution: target.conflictResolution,
          onExpressionError: target.onExpressionError,
          metadata: {
            ...target.metadata,
            'rolledBackFrom': current.version,
            'restores': target.version,
          },
        ));
    return activate(policyId, revived.version);
  }

  /// Create the version [toVersion] as a draft from the version its
  /// `metadata['migration']['from']` names, applying the migration steps
  /// (policy versioning, migration).
  Future<FactPolicy> migrate(String policyId, String toVersion) async {
    final target = await _storage.getPolicyVersion(policyId, toVersion);
    if (target == null)
      throw ArgumentError('Policy not found: $policyId $toVersion');
    final m = (target.metadata['migration'] as Map?)?.cast<String, dynamic>();
    if (m == null)
      throw StateError('Policy $policyId $toVersion has no migration');
    final from = await _storage.getPolicyVersion(policyId, '${m['from']}');
    if (from == null)
      throw ArgumentError('Policy not found: $policyId ${m['from']}');
    final steps = [
      for (final s in (m['steps'] as List?) ?? const [])
        (s as Map).cast<String, dynamic>(),
    ];
    final migrated = applyMigration(from, steps).copyWith(
      version: toVersion,
      status: PolicyStatus.draft,
      metadata: target.metadata,
      createdAt: _clock(),
    );
    await _storage.savePolicy(migrated);
    return migrated;
  }

  Future<Map<String, String>> _versionsInForce() async {
    final now = _clock();
    final out = <String, String>{};
    for (final p
        in await _storage.queryPolicies(PolicyQuery(activeOnly: true))) {
      if (!p.isEffectiveAt(now)) continue;
      final held = out[p.policyId];
      if (held == null || compareVersions(p.version, held) > 0)
        out[p.policyId] = p.version;
    }
    return out;
  }

  /// Run a test suite against its policy (a dry run per test case), with rule
  /// and branch coverage.
  Future<PolicyTestSuiteResult> runTests(PolicyTestSuite suite) =>
      PolicyTestRunner(
        load: (id, version) async => version == null
            ? await _storage.getPolicy(id)
            : await _storage.getPolicyVersion(id, version),
        evaluate: (policy, type, entity, event, config) async {
          final r = await evaluate(
            entityType: type,
            entity: entity,
            event: event,
            config: config,
            only: [await _resolve(policy)],
            dryRun: true,
          );
          return PolicyRunOutcome(
            decision: r.decision.name,
            actions: [for (final a in r.actions) a.action],
            matched: [
              for (final m in r.matchedRules)
                (ruleId: m.ruleId, branch: m.branch)
            ],
            reason: r.reason,
          );
        },
      ).run(suite);

  Future<FactPolicy> _resolve(FactPolicy p) => resolveInheritance(
      p,
      (id) async =>
          await _inForce(id, _clock()) ?? await _storage.getPolicy(id));

  /// Switch the policy's version in force off, giving [reason].
  Future<FactPolicy> suspend(String policyId, String reason) async {
    final active = await _inForce(policyId, _clock());
    if (active == null) {
      throw StateError('Policy $policyId has no version in force');
    }
    return transition(policyId, active.version, 'policy.suspend',
        reason: reason);
  }

  /// The version of [policyId] that was in force at [asOf]: inside its
  /// effectiveness window, whatever it has become since (a deprecated version
  /// still answers for the time it was in force). Drafts and pending versions
  /// were never in force.
  Future<FactPolicy?> policyAt(String policyId, DateTime asOf) async {
    FactPolicy? best;
    for (final p in await getHistory(policyId)) {
      if (!p.wasInForceAt(asOf)) continue;
      if (best == null || p.effectiveFrom.isAfter(best.effectiveFrom)) best = p;
    }
    return best;
  }

  /// The policies that apply to [entityType] and are in force at [asOf]
  /// (default: now), optionally of one [type] and workspace.
  Future<List<FactPolicy>> getPoliciesFor(
    String entityType, {
    PolicyType? type,
    String? workspaceId,
    DateTime? asOf,
  }) {
    return _storage.queryPolicies(PolicyQuery(
      entityType: entityType,
      policyType: type,
      workspaceId: workspaceId,
      activeOnly: true,
      asOf: asOf,
    ));
  }

  /// Policies matching [query] (any version unless it asks for the active
  /// ones).
  Future<List<FactPolicy>> list(PolicyQuery query) =>
      _storage.queryPolicies(query);

  /// Every version of a policy, oldest first.
  Future<List<FactPolicy>> getHistory(String policyId) =>
      _storage.queryPolicies(PolicyQuery(policyId: policyId));

  // ---- evaluation ---------------------------------------------------------

  /// Evaluate the policies in force at [asOf] (default: now) for an entity of
  /// [entityType] whose data is [entity].
  ///
  /// The applicable policies are those of the entity type and, when [scopes]
  /// is given, of one of those scopes (earlier scopes first), whose `filter`
  /// holds. Their rules are taken in priority order and each rule's `when` is
  /// evaluated with `entity` (also under the entity type's name), `event`,
  /// `config` and `tenant` in scope. A policy's conflict resolution decides how
  /// matching rules combine. A `reject` action rejects and stops; `skip` stops;
  /// `defer` defers. The service carries out no action: [actions] is what the
  /// caller should do, and a [dryRun] evaluation also leaves the audit sink
  /// untouched.
  Future<FactPolicyEvaluationResult> evaluate({
    required String entityType,
    required Map<String, dynamic> entity,
    Map<String, dynamic>? event,
    Map<String, dynamic> config = const {},
    Map<String, dynamic> tenant = const {},
    String? workspaceId,
    PolicyType? type,
    List<String>? scopes,
    DateTime? asOf,
    String? traceId,
    bool dryRun = false,
    List<FactPolicy>? only,
  }) async {
    final started = _clock();
    final evaluatedAt = _clock();
    final at = asOf ?? evaluatedAt;
    final policies = <EvaluatedPolicy>[];
    final matched = <MatchedRule>[];
    final pending = <PendingAction>[];
    final errors = <String>[];
    final versions = <String, String>{};
    var decision = PolicyDecision.allow;
    String? reason;
    String? errorCode;
    var success = true;
    var stop = false;

    final candidates = only ??
        await _storage.queryPolicies(PolicyQuery(
          entityType: entityType,
          policyType: type,
          workspaceId: workspaceId,
          activeOnly: true,
          // Now: the active versions. A given instant: the versions in force then.
          asOf: asOf,
        ));
    // One version per policy id: the latest of those in force.
    final byId = <String, FactPolicy>{};
    for (final p in candidates) {
      final held = byId[p.policyId];
      if (held == null || compareVersions(p.version, held.version) > 0) {
        byId[p.policyId] = p;
      }
    }
    final applicable = <FactPolicy>[
      for (final p in byId.values)
        if (scopes == null || scopes.contains(p.scope)) await _resolve(p),
    ]..sort((a, b) {
        final sa = scopes == null ? 0 : scopes.indexOf(a.scope);
        final sb = scopes == null ? 0 : scopes.indexOf(b.scope);
        return sa != sb ? sa.compareTo(sb) : a.policyId.compareTo(b.policyId);
      });

    final variables = <String, dynamic>{
      'entity': entity,
      if (_isIdentifier(entityType)) entityType: entity,
      'event': event,
      'config': config,
      'tenant': tenant,
      'evaluatedAt': at.toIso8601String(),
    };
    final context = EvaluationContext(
        variables: variables, functions: _functions?.expressionFunctions());

    for (final policy in applicable) {
      if (stop) break;
      versions[policy.policyId] = policy.version;
      final filter = policy.filter;
      if (filter != null && filter.trim().isNotEmpty) {
        final r = _evaluate(filter, context);
        if (r.error != null) {
          errors.add('${policy.policyId} filter: ${r.error}');
          if (policy.onExpressionError == ExpressionErrorPolicy.reject) {
            success = false;
            decision = PolicyDecision.reject;
            errorCode = 'EXPRESSION_ERROR';
            reason = 'filter of ${policy.policyId} failed: ${r.error}';
            stop = true;
          }
          policies.add(EvaluatedPolicy(
            policyId: policy.policyId,
            version: policy.version,
            rulesMatched: 0,
            skippedReason: 'filter failed',
          ));
          continue;
        }
        if (r.value != true) {
          policies.add(EvaluatedPolicy(
            policyId: policy.policyId,
            version: policy.version,
            rulesMatched: 0,
            skippedReason: 'filter did not hold',
          ));
          continue;
        }
      }

      var matchedHere = 0;
      // For priorityMerge: action type -> the priority that owns it.
      final owners = <String, int>{};
      final keep = <PendingAction>[];
      for (final rule in policy.sortedRules) {
        if (stop) break;
        if (!rule.enabled) continue;
        final r = _evaluate(rule.condition, context);
        if (r.error != null) {
          errors.add('${rule.ruleId}: ${r.error}');
          if (policy.onExpressionError == ExpressionErrorPolicy.reject) {
            success = false;
            decision = PolicyDecision.reject;
            errorCode = 'EXPRESSION_ERROR';
            reason = 'rule ${rule.ruleId} failed: ${r.error}';
            stop = true;
          }
          continue;
        }
        final holds = r.value == true;
        final branch = holds ? 'then' : 'otherwise';
        final actions = holds ? rule.thenActions : rule.otherwise;
        if (actions.isEmpty) continue;
        matchedHere++;
        matched.add(MatchedRule(
          policyId: policy.policyId,
          version: policy.version,
          ruleId: rule.ruleId,
          priority: rule.priority,
          branch: branch,
        ));
        for (final action in actions) {
          switch (action.type) {
            case 'reject':
              decision = PolicyDecision.reject;
              reason = action.params['reason']?.toString() ?? reason;
              errorCode = action.params['errorCode']?.toString() ?? errorCode;
              stop = true;
            case 'defer':
              if (decision != PolicyDecision.reject) {
                decision = PolicyDecision.defer;
              }
              reason = action.params['reason']?.toString() ?? reason;
            case 'skip':
              stop = true;
            case 'allow':
              break;
            default:
              final p = PendingAction(
                action: action,
                policyId: policy.policyId,
                version: policy.version,
                ruleId: rule.ruleId,
              );
              if (policy.conflictResolution ==
                  PolicyConflictResolution.priorityMerge) {
                final owner = owners[action.type];
                if (owner != null && owner != rule.priority) continue;
                owners[action.type] = rule.priority;
              }
              keep.add(p);
          }
          if (stop) break;
        }
        if (policy.conflictResolution == PolicyConflictResolution.firstMatch)
          break;
      }
      pending.addAll(keep);
      policies.add(EvaluatedPolicy(
        policyId: policy.policyId,
        version: policy.version,
        rulesMatched: matchedHere,
      ));
    }

    final audit = PolicyAudit(
      traceId: traceId ?? generateId('trace'),
      evaluatedAt: evaluatedAt,
      asOf: at,
      policyVersions: versions,
      errors: errors,
      dryRun: dryRun,
    );
    final result = FactPolicyEvaluationResult(
      success: success,
      decision: decision,
      policies: policies,
      matchedRules: matched,
      actions: pending,
      reason: reason,
      errorCode: errorCode,
      evaluationTime: _clock().difference(started),
      audit: audit,
    );
    if (!dryRun) _auditSink?.call(audit, result);
    return result;
  }

  // ---- internals ------------------------------------------------------------

  Future<FactPolicy?> _inForce(String policyId, DateTime at) async {
    for (final p in (await getHistory(policyId)).reversed) {
      if (p.isEffectiveAt(at)) return p;
    }
    return null;
  }

  /// Deprecate the versions of the same policy that are still in force when
  /// [approved] comes in, and end their window where the new one starts.
  Future<void> _retirePreviousVersions(
    FactPolicy approved,
    DateTime now,
  ) async {
    for (final other in await getHistory(approved.policyId)) {
      if (other.version == approved.version) continue;
      if (other.status != PolicyStatus.active) continue;
      final ends = other.effectiveTo ?? approved.effectiveFrom;
      await _storage.savePolicy(other.copyWith(
        status: PolicyStatus.deprecated,
        effectiveTo: ends,
        metadata: withStateChange(
          other.metadata,
          StateChange(
            from: 'ACTIVE',
            to: 'DEPRECATED',
            trigger: 'policy.approve',
            at: now,
            reason: 'replaced by ${approved.version}',
          ),
        ),
      ));
    }
  }

  ({Object? value, String? error}) _evaluate(
    String expression,
    EvaluationContext context,
  ) {
    try {
      final ast = Parser(Lexer(expression).tokenize()).parse();
      final result = ExpressionEvaluator(context).evaluate(ast);
      if (!result.success) return (value: null, error: result.error);
      if (result.value is! bool) {
        return (
          value: null,
          error: 'the condition is not true or false: ${result.value}',
        );
      }
      return (value: result.value, error: null);
    } catch (e) {
      return (value: null, error: e.toString());
    }
  }

  String? _parseProblem(String expression) {
    try {
      Parser(Lexer(expression).tokenize()).parse();
      return null;
    } catch (e) {
      return e.toString();
    }
  }

  static String _nextPatch(String version) {
    final parts = version.split('.');
    final major = int.tryParse(parts.isNotEmpty ? parts[0] : '') ?? 1;
    final minor = int.tryParse(parts.length > 1 ? parts[1] : '') ?? 0;
    final patch = int.tryParse(parts.length > 2 ? parts[2] : '') ?? 0;
    return '$major.$minor.${patch + 1}';
  }

  static bool _isIdentifier(String s) => RegExp(r'^[A-Za-z_]\w*$').hasMatch(s);
}
