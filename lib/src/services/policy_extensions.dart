/// Policy appendices C-G: custom functions, version compatibility and
/// migration, inheritance, a test framework with coverage, and policies
/// generated from patterns.
library;

import 'dart:async';

import 'package:mcp_bundle/mcp_bundle.dart'
    show
        EvaluationContext,
        ExpressionEvaluator,
        ExpressionFunctions,
        Lexer,
        Parser;

import '../domain/entities/fact_policy.dart';
import '../domain/entities/pattern.dart';
import '../storage/in_memory_storage.dart' show compareVersions;

/// The version of the policy engine, checked against a policy's
/// `compatibility.minEngineVersion` / `maxEngineVersion`.
const String policyEngineVersion = '1.0.0';

// ---- C. custom functions ---------------------------------------------------

class UnknownPolicyFunctionException implements Exception {
  UnknownPolicyFunctionException(this.name);
  final String name;
  @override
  String toString() => 'UnknownPolicyFunctionException: $name';
}

/// A function a policy expression can call. Pure by default; a function that
/// may fail gives a [fallback] to stand in for its value.
class PolicyFunction {
  PolicyFunction({
    required this.name,
    required this.execute,
    this.arity,
    this.isAsync = false,
    this.timeout,
    this.fallback,
    this.cacheable = false,
    this.cacheTtl = const Duration(minutes: 5),
    this.pure = true,
  });

  /// A function whose body is one expression over its named [params].
  factory PolicyFunction.fromExpression({
    required String name,
    required List<String> params,
    required String body,
    Object? fallback,
    bool cacheable = false,
    Duration cacheTtl = const Duration(minutes: 5),
    ExpressionFunctions? functions,
  }) {
    final ast = Parser(Lexer(body).tokenize()).parse();
    return PolicyFunction(
      name: name,
      arity: params.length,
      fallback: fallback,
      cacheable: cacheable,
      cacheTtl: cacheTtl,
      execute: (args) {
        final vars = <String, dynamic>{
          for (var i = 0; i < params.length; i++) params[i]: args[i],
        };
        final r = ExpressionEvaluator(
                EvaluationContext(variables: vars, functions: functions))
            .evaluate(ast);
        if (!r.success) throw StateError(r.error ?? 'function $name failed');
        return r.value;
      },
    );
  }

  final String name;
  final FutureOr<dynamic> Function(List<dynamic> args) execute;
  final int? arity;
  final bool isAsync;
  final Duration? timeout;
  final Object? fallback;
  final bool cacheable;
  final Duration cacheTtl;
  final bool pure;

  void validateArgs(List<dynamic> args) {
    if (arity != null && args.length != arity) {
      throw ArgumentError('$name takes $arity arguments, got ${args.length}');
    }
  }
}

/// The custom functions policies may call.
class PolicyFunctionRegistry {
  PolicyFunctionRegistry({DateTime Function()? clock})
      : _clock = clock ?? DateTime.now;

  final DateTime Function() _clock;
  final Map<String, PolicyFunction> _functions = {};
  final Map<String, ({Object? value, DateTime at})> _cache = {};

  void register(PolicyFunction function) =>
      _functions[function.name] = function;
  bool has(String name) => _functions.containsKey(name);
  List<String> get names => _functions.keys.toList()..sort();

  /// Call [name]; an async function runs under its timeout (30 seconds when it
  /// has none) and a failing function with a fallback gives the fallback.
  Future<dynamic> invoke(String name, List<dynamic> args) async {
    final f = _functions[name];
    if (f == null) throw UnknownPolicyFunctionException(name);
    f.validateArgs(args);
    final key = f.cacheable ? '$name|${args.map((a) => '$a').join('|')}' : null;
    if (key != null) {
      final hit = _cache[key];
      if (hit != null && _clock().difference(hit.at) < f.cacheTtl)
        return hit.value;
    }
    try {
      var out = f.execute(args);
      if (f.isAsync) {
        out = await Future.value(out)
            .timeout(f.timeout ?? const Duration(seconds: 30));
      }
      if (key != null) _cache[key] = (value: out, at: _clock());
      return await out;
    } catch (_) {
      if (f.fallback != null) return f.fallback;
      rethrow;
    }
  }

  /// The functions an expression can call: the built-ins plus every
  /// synchronous function here. An asynchronous function is not callable from
  /// an expression; resolve it with [invoke] and pass the value in `config`.
  ExpressionFunctions expressionFunctions() {
    final out = ExpressionFunctions();
    for (final f in _functions.values) {
      if (f.isAsync) continue;
      out.register(f.name, (args) {
        f.validateArgs(args);
        final key =
            f.cacheable ? '${f.name}|${args.map((a) => '$a').join('|')}' : null;
        if (key != null) {
          final hit = _cache[key];
          if (hit != null && _clock().difference(hit.at) < f.cacheTtl)
            return hit.value;
        }
        try {
          final v = f.execute(args);
          if (key != null) _cache[key] = (value: v, at: _clock());
          return v;
        } catch (_) {
          if (f.fallback != null) return f.fallback;
          rethrow;
        }
      });
    }
    return out;
  }
}

// ---- D. compatibility and migration -------------------------------------------

/// Whether [version] satisfies a constraint such as `>=1.0.0`, `<2.0.0`,
/// `==1.2.0`, `1.2.0` (equal) or `2.x` (any 2.*).
bool satisfiesVersion(String version, String constraint) {
  final c = constraint.trim();
  if (c.endsWith('.x')) {
    return version.split('.').first == c.split('.').first;
  }
  final m = RegExp(r'^(>=|<=|==|>|<)?\s*(.+)$').firstMatch(c)!;
  final op = m.group(1) ?? '==';
  final cmp = compareVersions(version, m.group(2)!);
  return switch (op) {
    '>=' => cmp >= 0,
    '<=' => cmp <= 0,
    '>' => cmp > 0,
    '<' => cmp < 0,
    _ => cmp == 0,
  };
}

/// The reasons a policy cannot come into force on this engine, given the
/// versions of the other policies in force (`policyId` -> version).
/// `metadata['compatibility']`: `minEngineVersion`, `maxEngineVersion`,
/// `requires: [{policy, version}]`.
List<String> compatibilityProblems(
  FactPolicy policy,
  Map<String, String> inForce, {
  String engineVersion = policyEngineVersion,
}) {
  final out = <String>[];
  final c = (policy.metadata['compatibility'] as Map?)?.cast<String, dynamic>();
  if (c == null) return out;
  final min = c['minEngineVersion'] as String?;
  final max = c['maxEngineVersion'] as String?;
  if (min != null && !satisfiesVersion(engineVersion, '>=$min')) {
    out.add('needs engine >= $min, this is $engineVersion');
  }
  if (max != null &&
      !satisfiesVersion(engineVersion, max.endsWith('.x') ? max : '<=$max')) {
    out.add('needs engine <= $max, this is $engineVersion');
  }
  for (final r in (c['requires'] as List?) ?? const []) {
    final req = (r as Map).cast<String, dynamic>();
    final id = req['policy'] as String;
    final have = inForce[id];
    if (have == null) {
      out.add('requires policy $id, which is not in force');
    } else if (req['version'] != null &&
        !satisfiesVersion(have, '${req['version']}')) {
      out.add('requires $id ${req['version']}, in force is $have');
    }
  }
  return out;
}

/// Apply a migration's steps (`metadata['migration']['steps']`) to a policy's
/// rules: `renameField` and `setDefault` act on rule params, `removeRule`
/// drops a rule, `transformRule` replaces text in a rule's condition
/// (`{ruleId, replace: {from, to}}`).
FactPolicy applyMigration(FactPolicy policy, List<Map<String, dynamic>> steps) {
  var rules = [...policy.rules];
  for (final s in steps) {
    switch (s['type']) {
      case 'renameField':
        rules = [
          for (final r in rules)
            if (r.params != null && r.params!.containsKey(s['from']))
              r.copyWith(params: {
                for (final e in r.params!.entries)
                  (e.key == s['from'] ? s['to'] as String : e.key): e.value,
              })
            else
              r,
        ];
      case 'setDefault':
        rules = [
          for (final r in rules)
            r.copyWith(params: {
              ...?r.params,
              if (!(r.params?.containsKey(s['field']) ?? false))
                s['field'] as String: s['value'],
            }),
        ];
      case 'removeRule':
        rules = [
          for (final r in rules)
            if (r.ruleId != s['ruleId']) r
        ];
      case 'transformRule':
        final rep = (s['replace'] as Map).cast<String, dynamic>();
        rules = [
          for (final r in rules)
            if (r.ruleId == s['ruleId'])
              r.copyWith(
                  condition:
                      r.condition.replaceAll('${rep['from']}', '${rep['to']}'))
            else
              r,
        ];
      default:
        throw ArgumentError('Unknown migration step: ${s['type']}');
    }
  }
  return policy.copyWith(rules: rules);
}

// ---- F. inheritance ---------------------------------------------------------------

class PolicyInheritanceError extends StateError {
  PolicyInheritanceError(super.message);
}

/// The marker action type for "the parent's actions".
const String superAction = r'$super';

/// Maximum depth of an `extends` chain.
const int maxInheritanceDepth = 3;

/// Resolve [policy]'s `metadata['extends']` chain: the parent's rules, a child
/// rule with a parent's id replacing it (only with `params['override'] == true`),
/// other child rules and `metadata['additionalRules']` appended. A `$super`
/// action stands for the parent rule's `then` actions. [lookup] finds the
/// parent by policy id.
Future<FactPolicy> resolveInheritance(
  FactPolicy policy,
  Future<FactPolicy?> Function(String policyId) lookup, {
  int depth = 0,
}) async {
  final parentId = policy.metadata['extends'] as String?;
  if (parentId == null) return policy;
  if (depth >= maxInheritanceDepth) {
    throw PolicyInheritanceError(
        'Policy ${policy.policyId} extends more than $maxInheritanceDepth levels deep');
  }
  if (parentId == policy.policyId) {
    throw PolicyInheritanceError('Policy ${policy.policyId} extends itself');
  }
  final parentDef = await lookup(parentId);
  if (parentDef == null) {
    throw PolicyInheritanceError(
        'Policy ${policy.policyId} extends unknown policy $parentId');
  }
  final parent = await resolveInheritance(parentDef, lookup, depth: depth + 1);
  final byId = {for (final r in parent.rules) r.ruleId: r};
  final merged = [...parent.rules];
  final extra = [
    for (final r in (policy.metadata['additionalRules'] as List?) ?? const [])
      PolicyRule.fromJson((r as Map).cast<String, dynamic>()),
  ];
  for (final r in [...policy.rules, ...extra]) {
    final inherited = byId[r.ruleId];
    if (inherited == null) {
      merged.add(r);
      continue;
    }
    if (r.params?['override'] != true) {
      throw PolicyInheritanceError(
          'Rule ${r.ruleId} of ${policy.policyId} repeats a parent rule without override: true');
    }
    List<PolicyAction> expand(List<PolicyAction> a) => [
          for (final x in a)
            if (x.type == superAction) ...inherited.thenActions else x,
        ];
    final i = merged.indexWhere((m) => m.ruleId == r.ruleId);
    merged[i] = r.copyWith(
      actions: expand(r.actions),
      action: r.action == superAction ? '' : r.action,
    );
  }
  return policy.copyWith(rules: merged);
}

// ---- E. testing ----------------------------------------------------------------------

class PolicyTestCase {
  const PolicyTestCase({
    required this.name,
    required this.entity,
    this.entityType,
    this.event,
    this.config = const {},
    this.expect = const {},
  });

  final String name;

  /// The entity, or `{r'$extends': r'$fixtures.name', ...overrides}`.
  final Map<String, dynamic> entity;
  final String? entityType;
  final Map<String, dynamic>? event;
  final Map<String, dynamic> config;

  /// `decision`, `state`, `actions`, `reason`, `noActions`, `metrics`, `logs`.
  final Map<String, dynamic> expect;
}

class PolicyTestSuite {
  const PolicyTestSuite({
    required this.name,
    required this.policyId,
    this.version,
    this.fixtures = const {},
    required this.tests,
  });

  final String name;
  final String policyId;
  final String? version;
  final Map<String, Map<String, dynamic>> fixtures;
  final List<PolicyTestCase> tests;
}

class PolicyTestCaseResult {
  const PolicyTestCaseResult(this.name, this.failures, this.matchedRuleIds);
  final String name;
  final List<String> failures;
  final Set<String> matchedRuleIds;
  bool get passed => failures.isEmpty;
}

class PolicyCoverage {
  const PolicyCoverage({
    required this.rulesTotal,
    required this.rulesCovered,
    required this.branchesTotal,
    required this.branchesCovered,
    required this.uncoveredRules,
    required this.recommendations,
  });

  final int rulesTotal, rulesCovered, branchesTotal, branchesCovered;
  final List<String> uncoveredRules;
  final List<String> recommendations;

  double get ruleCoverage => rulesTotal == 0 ? 1 : rulesCovered / rulesTotal;
  double get branchCoverage =>
      branchesTotal == 0 ? 1 : branchesCovered / branchesTotal;
}

class PolicyTestSuiteResult {
  const PolicyTestSuiteResult(this.suite, this.results, this.coverage);
  final PolicyTestSuite suite;
  final List<PolicyTestCaseResult> results;
  final PolicyCoverage coverage;
  bool get passed => results.every((r) => r.passed);
  int get passedCount => results.where((r) => r.passed).length;
  int get failedCount => results.length - passedCount;
}

/// Runs a [PolicyTestSuite] against a policy by evaluating it as a dry run.
/// [evaluate] is `PolicyService.evaluate` narrowed to one policy; [load] finds
/// the policy under test.
class PolicyTestRunner {
  PolicyTestRunner({required this.load, required this.evaluate});

  final Future<FactPolicy?> Function(String policyId, String? version) load;
  final Future<PolicyRunOutcome> Function(
    FactPolicy policy,
    String entityType,
    Map<String, dynamic> entity,
    Map<String, dynamic>? event,
    Map<String, dynamic> config,
  ) evaluate;

  Future<PolicyTestSuiteResult> run(PolicyTestSuite suite) async {
    final policy = await load(suite.policyId, suite.version);
    if (policy == null) {
      throw ArgumentError(
          'Policy not found: ${suite.policyId} ${suite.version ?? ''}');
    }
    final results = <PolicyTestCaseResult>[];
    final coveredThen = <String>{}, coveredElse = <String>{};
    for (final t in suite.tests) {
      final entity = _resolve(t.entity, suite.fixtures);
      final out = await evaluate(
          policy,
          t.entityType ?? policy.entityType ?? 'entity',
          entity,
          t.event,
          t.config);
      for (final m in out.matched) {
        (m.branch == 'then' ? coveredThen : coveredElse).add(m.ruleId);
      }
      results.add(PolicyTestCaseResult(t.name, _check(t.expect, out, entity),
          {for (final m in out.matched) m.ruleId}));
    }
    final rules = policy.rules.where((r) => r.enabled).toList();
    final covered = {...coveredThen, ...coveredElse};
    final uncovered = [
      for (final r in rules)
        if (!covered.contains(r.ruleId)) r.ruleId
    ];
    var branches = 0, branchesCovered = 0;
    for (final r in rules) {
      branches++;
      if (coveredThen.contains(r.ruleId)) branchesCovered++;
      if (r.otherwise.isNotEmpty) {
        branches++;
        if (coveredElse.contains(r.ruleId)) branchesCovered++;
      }
    }
    return PolicyTestSuiteResult(
      suite,
      results,
      PolicyCoverage(
        rulesTotal: rules.length,
        rulesCovered: rules.length - uncovered.length,
        branchesTotal: branches,
        branchesCovered: branchesCovered,
        uncoveredRules: uncovered,
        recommendations: [
          for (final id in uncovered)
            "Add a test whose entity satisfies the condition of rule '$id'",
          for (final r in rules)
            if (r.otherwise.isNotEmpty && !coveredElse.contains(r.ruleId))
              "Add a test where the condition of rule '${r.ruleId}' does not hold",
          for (final r in rules)
            if (coveredElse.contains(r.ruleId) &&
                !coveredThen.contains(r.ruleId))
              "Add a test where the condition of rule '${r.ruleId}' holds",
        ],
      ),
    );
  }

  Map<String, dynamic> _resolve(
      Map<String, dynamic> e, Map<String, Map<String, dynamic>> fixtures) {
    final ext = e[r'$extends'] as String?;
    if (ext == null) return e;
    final base = fixtures[ext.replaceFirst(r'$fixtures.', '')];
    if (base == null) throw ArgumentError('Unknown fixture: $ext');
    return {...base, ...e}..remove(r'$extends');
  }

  List<String> _check(Map<String, dynamic> expect, PolicyRunOutcome out,
      Map<String, dynamic> entity) {
    final f = <String>[];
    if (expect['decision'] != null && out.decision != expect['decision']) {
      f.add('Expected decision ${expect['decision']}, got ${out.decision}');
    }
    if (expect['state'] != null) {
      final set = out.actions.where((a) => a.type == 'setState');
      final actual = set.isEmpty ? null : set.first.params['state'];
      if (expect['state'] == 'unchanged') {
        if (actual != null) f.add('Expected no state change, got $actual');
      } else if (actual != expect['state']) {
        f.add('Expected state ${expect['state']}, got $actual');
      }
    }
    for (final e in (expect['actions'] as List?) ?? const []) {
      final want = (e as Map).cast<String, dynamic>();
      final has = out.actions.any((a) =>
          a.type == want['type'] &&
          want.entries
              .where((x) => x.key != 'type')
              .every((x) => '${a.params[x.key]}' == '${x.value}'));
      if (!has) f.add('Missing expected action: $want');
    }
    if (expect['noActions'] == true && out.actions.isNotEmpty) {
      f.add(
          'Expected no actions, got ${out.actions.map((a) => a.type).toList()}');
    }
    if (expect['reason'] != null && out.reason != expect['reason']) {
      f.add('Expected reason ${expect['reason']}, got ${out.reason}');
    }
    final metrics = (expect['metrics'] as Map?)?.cast<String, dynamic>();
    if (metrics != null) {
      final have = {
        'actions': out.actions.length,
        'matchedRules': out.matched.length
      };
      for (final e in metrics.entries) {
        final v = have[e.key];
        if (v == null) {
          f.add('Unknown metric ${e.key}');
          continue;
        }
        final m =
            RegExp(r'^(>=|<=|==|>|<)?\s*([\d.]+)$').firstMatch('${e.value}');
        final n = m == null ? null : num.parse(m.group(2)!);
        final op = m?.group(1) ?? '==';
        final ok = n != null &&
            switch (op) {
              '>=' => v >= n,
              '<=' => v <= n,
              '>' => v > n,
              '<' => v < n,
              _ => v == n
            };
        if (!ok) f.add('Metric ${e.key} is $v, expected ${e.value}');
      }
    }
    final logs = (expect['logs'] as List?) ?? const [];
    for (final l in logs) {
      final want = (l as Map).cast<String, dynamic>();
      final has = out.actions.any((a) =>
          a.type == 'log' && '${a.params['level']}' == '${want['level']}');
      if (!has) f.add('Missing expected log: $want');
    }
    return f;
  }
}

/// What one policy evaluation produced, in the shape the test runner checks.
class PolicyRunOutcome {
  const PolicyRunOutcome({
    required this.decision,
    required this.actions,
    required this.matched,
    this.reason,
  });

  final String decision;
  final List<PolicyAction> actions;
  final List<({String ruleId, String branch})> matched;
  final String? reason;
}

// ---- G. dynamic generation ----------------------------------------------------------

/// A policy generated from a pattern's features (`timeRange {start, end}`,
/// `dayOfWeek`): one low-priority rule that logs when the pattern's condition
/// holds. Marked `autoGenerated` with the pattern it came from.
FactPolicy generatePolicyFromPattern(Pattern pattern, {required DateTime now}) {
  final f = pattern.features;
  final conditions = <String>[];
  final range = f['timeRange'];
  if (range is Map) {
    conditions.add('timeOfDay(entity.occurredAt) >= "${range['start']}" and '
        'timeOfDay(entity.occurredAt) <= "${range['end']}"');
  }
  if (f['dayOfWeek'] != null) {
    conditions.add('dayOfWeek(entity.occurredAt) == "${f['dayOfWeek']}"');
  }
  return FactPolicy(
    policyId: 'dynamic.pattern.${pattern.patternId}',
    version: '1.0.0',
    type: PolicyType.alert,
    scope: 'workspace',
    name: 'Dynamic: ${pattern.name}',
    workspaceId: pattern.workspaceId,
    effectiveFrom: now,
    createdAt: now,
    rules: [
      PolicyRule(
        ruleId: 'auto-${pattern.patternId}',
        name: 'Auto-generated from ${pattern.name}',
        priority: 100,
        condition: conditions.isEmpty ? 'true' : conditions.join(' and '),
        action: 'log',
        params: {
          'level': 'info',
          'message': 'Pattern ${pattern.name} detected'
        },
      ),
    ],
    metadata: {
      'generatedFrom': pattern.patternId,
      'confidence': pattern.confidence,
      'autoGenerated': true,
    },
  );
}
