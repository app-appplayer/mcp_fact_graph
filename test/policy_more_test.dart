// The remaining branches of policy functions, versions, inheritance, the test
// framework and evaluation.

import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:test/test.dart';

void main() {
  final t0 = DateTime.utc(2026, 1, 1);
  late DateTime now;
  late InMemoryStorageContainer host;
  late PolicyFunctionRegistry fns;
  late PolicyService svc;

  FactPolicy policy(String id, String version, List<PolicyRule> rules,
          {Map<String, dynamic> metadata = const {},
          String? filter,
          ExpressionErrorPolicy onError = ExpressionErrorPolicy.skip,
          PolicyConflictResolution conflict =
              PolicyConflictResolution.firstMatch,
          String scope = 'workspace'}) =>
      FactPolicy(
          policyId: id,
          version: version,
          type: PolicyType.evaluation,
          scope: scope,
          entityType: 'pattern',
          effectiveFrom: t0,
          createdAt: t0,
          rules: rules,
          filter: filter,
          onExpressionError: onError,
          conflictResolution: conflict,
          metadata: metadata);

  PolicyRule rule(String id, String cond, String action,
          {int priority = 10,
          Map<String, dynamic>? params,
          List<PolicyAction>? otherwise,
          bool enabled = true}) =>
      PolicyRule(
          ruleId: id,
          condition: cond,
          action: action,
          priority: priority,
          params: params,
          enabled: enabled,
          otherwise: otherwise ?? const []);

  setUp(() {
    now = t0.add(const Duration(days: 1));
    host = InMemoryStorageContainer();
    fns = PolicyFunctionRegistry(clock: () => now);
    svc =
        PolicyService(storage: host.policies, clock: () => now, functions: fns);
  });

  Future<FactPolicy> live(FactPolicy p) async {
    await svc.register(p);
    return svc.activate(p.policyId, p.version);
  }

  group('functions', () {
    test('names, caching with expiry, fallbacks and skipped async functions',
        () async {
      expect(UnknownPolicyFunctionException('f').toString(),
          'UnknownPolicyFunctionException: f');
      var calls = 0;
      fns.register(PolicyFunction(
          name: 'cached',
          cacheable: true,
          cacheTtl: const Duration(minutes: 1),
          execute: (a) => ++calls));
      fns.register(PolicyFunction(
          name: 'broken', fallback: 7, execute: (a) => throw StateError('x')));
      fns.register(PolicyFunction(
          name: 'brokenNoFallback', execute: (a) => throw StateError('x')));
      fns.register(PolicyFunction(
          name: 'later', isAsync: true, execute: (a) async => 1));
      expect(fns.has('cached'), isTrue);
      expect(fns.names, ['broken', 'brokenNoFallback', 'cached', 'later']);
      await fns.invoke('cached', [1]);
      await fns.invoke('cached', [1]); // cache hit
      expect(calls, 1);
      now = now.add(const Duration(minutes: 5));
      await fns.invoke('cached', [1]); // expired
      expect(calls, 2);
      expect(await fns.invoke('broken', []), 7);
      expect(await fns.invoke('later', []), 1);
      await expectLater(fns.invoke('brokenNoFallback', []), throwsStateError);

      final ef = fns.expressionFunctions();
      expect(ef, isNotNull);
      await live(policy(
          'p',
          '1.0.0',
          [
            rule('a', 'cached(1) > 0', 'log'),
            rule('b', 'broken() == 7', 'enqueue', params: {'queue': 'q'}),
          ],
          conflict: PolicyConflictResolution.allMatch));
      for (var i = 0; i < 2; i++) {
        final r = await svc.evaluate(entityType: 'pattern', entity: {});
        expect(r.matchedRules, hasLength(2));
      }
      now = now.add(const Duration(minutes: 5));
      await svc.evaluate(entityType: 'pattern', entity: {});
      final bad = await svc.evaluate(entityType: 'pattern', entity: {}, only: [
        policy('e', '1.0.0', [rule('c', 'brokenNoFallback() == 1', 'log')])
      ]);
      expect(bad.audit.errors, isNotEmpty);
    });

    test('from an expression: a failing body is reported', () async {
      final f = PolicyFunction.fromExpression(
          name: 'bad', params: ['x'], body: 'x.y.z.w()');
      fns.register(f);
      await expectLater(fns.invoke('bad', [1]), throwsA(anything));
    });
  });

  group('versions and migration', () {
    test('constraints and compatibility messages', () async {
      expect(satisfiesVersion('1.0.0', '1.0.0'), isTrue);
      expect(satisfiesVersion('1.0.0', '>0.9.0'), isTrue);
      expect(satisfiesVersion('1.0.0', '<=1.0.0'), isTrue);
      expect(satisfiesVersion('1.0.0', '==1.0.1'), isFalse);
      final p = policy('p', '1.0.0', [], metadata: {
        'compatibility': {
          'maxEngineVersion': '0.5.0',
          'requires': [
            {'policy': 'base', 'version': '>=2.0.0'},
            {'policy': 'absent'},
          ],
        }
      });
      final problems = compatibilityProblems(p, {'base': '1.0.0'});
      expect(
          problems.join('|'),
          allOf(contains('needs engine <= 0.5.0'), contains('requires base'),
              contains('requires policy absent')));
      final dotX = policy('p', '1.0.0', [], metadata: {
        'compatibility': {'maxEngineVersion': '2.x'}
      });
      expect(compatibilityProblems(dotX, {}), hasLength(1));
    });

    test(
        'unknown migration step; migrate failures; rollback and suspend without a version in force',
        () async {
      expect(
          () => applyMigration(policy('p', '1.0.0', []), [
                {'type': 'nope'}
              ]),
          throwsArgumentError);
      // a rename that leaves other rules alone
      final out = applyMigration(
          policy('p', '1.0.0', [
            rule('a', 'true', 'log', params: {'old': 1}),
            rule('b', 'true', 'log'),
          ]),
          [
            {'type': 'renameField', 'from': 'old', 'to': 'neu'}
          ]);
      expect(out.rules.first.params, {'neu': 1});
      expect(out.rules.last.params, isNull);

      await expectLater(svc.migrate('none', '1'), throwsArgumentError);
      await svc.register(policy('m', '1.0.0', []));
      await expectLater(
          svc.migrate('m', '1.0.0'), throwsStateError); // no migration
      await svc.update(
          'm',
          policy('m', '2.0.0', [], metadata: {
            'migration': {'from': '0.1.0', 'steps': []}
          }));
      await expectLater(
          svc.migrate('m', '2.0.0'), throwsArgumentError); // from missing
      await expectLater(svc.rollback('m'), throwsStateError);
      await expectLater(svc.suspend('m', 'r'), throwsStateError);
      await expectLater(
          svc.update('none', policy('none', '1.0.0', [])), throwsArgumentError);
      await expectLater(svc.activate('none', '1.0.0'), throwsArgumentError);
    });

    test('validation finds empty conditions, a bad window and unknown actions',
        () async {
      final issues = svc.validate(FactPolicy(
          policyId: 'v',
          version: '1.0.0',
          type: PolicyType.evaluation,
          scope: 's',
          effectiveFrom: t0,
          effectiveTo: t0,
          createdAt: t0,
          filter: 'entity.x ==',
          rules: [
            rule('a', ' ', 'log'),
            rule('a', 'true', 'launch-missiles'),
            rule('c', 'true', ''),
          ]));
      expect(
          issues.join('|'),
          allOf(
              contains('effectiveTo'),
              contains('filter:'),
              contains('empty condition'),
              contains('duplicate rule id a'),
              contains('unknown action type'),
              contains('no action')));
    });

    test('policies are found as they stood at a time', () async {
      await live(policy('p', '1.0.0', [rule('a', 'true', 'log')]));
      final v2 = await svc.update(
          'p', policy('p', '2.0.0', [rule('a', 'true', 'log')]));
      await svc.activate('p', v2.version);
      final before = await svc.policyAt('p', t0.add(const Duration(hours: 1)));
      expect(before, isNotNull);
      expect((await svc.policyAt('p', t0.subtract(const Duration(days: 1)))),
          isNull);
      expect(
          await svc.getPoliciesFor('pattern',
              type: PolicyType.evaluation, workspaceId: null),
          isNotEmpty);
    });
  });

  group('inheritance', () {
    test('a parent that does not exist, and a policy that extends itself',
        () async {
      Future<void> run(FactPolicy p) =>
          resolveInheritance(p, (id) async => id == 'self' ? p : null);
      await expectLater(
          run(policy('x', '1.0.0', [], metadata: {'extends': 'ghost'})),
          throwsA(isA<PolicyInheritanceError>()));
      await expectLater(
          run(policy('self', '1.0.0', [], metadata: {'extends': 'self'})),
          throwsA(isA<PolicyInheritanceError>()));
      final plain = policy('plain', '1.0.0', []);
      expect(await resolveInheritance(plain, (id) async => null), same(plain));
    });
  });

  group('test framework', () {
    test('every kind of failed expectation, and the coverage recommendations',
        () async {
      await live(policy(
          'conf',
          '1.0.0',
          [
            rule('both', 'entity.n > 5', 'log', params: {
              'level': 'warn'
            }, otherwise: const [
              PolicyAction('enqueue', {'queue': 'q'})
            ]),
            rule('never', 'entity.n > 100', 'setState', params: {'state': 'x'}),
            rule('else-only', 'entity.n > 100', 'log', otherwise: const [
              PolicyAction('log', {'level': 'debug'})
            ]),
            rule('off', 'true', 'log', enabled: false),
            rule('unreached', 'entity.n > 100000', 'log'),
            rule('else-covered', 'entity.n > 50000', 'log', otherwise: const [
              PolicyAction('log', {'level': 'x'})
            ]),
            rule('always', 'true', 'log', otherwise: const [
              PolicyAction('enqueue', {'queue': 'q'})
            ]),
          ],
          conflict: PolicyConflictResolution.allMatch));
      final suite = PolicyTestSuite(name: 's', policyId: 'conf', tests: [
        const PolicyTestCase(name: 'checks', entity: {
          'n': 1
        }, expect: {
          'decision': 'reject',
          'state': 'confirmed',
          'actions': [
            {'type': 'nothing'}
          ],
          'noActions': true,
          'reason': 'nope',
          'metrics': {
            'actions': '>= 99',
            'matchedRules': '< 0',
            'ghost': 1,
            'bad': 'x'
          },
          'logs': [
            {'level': 'error'}
          ],
        }),
        const PolicyTestCase(
            name: 'state change when none expected',
            entity: {'n': 1000},
            expect: {'state': 'unchanged'}),
        const PolicyTestCase(name: 'metric ops', entity: {
          'n': 1000
        }, expect: {
          'metrics': {'actions': '<= 99', 'matchedRules': '> 0'}
        }),
      ]);
      final res = await svc.runTests(suite);
      final failures = res.results.first.failures.join('|');
      for (final part in [
        'Expected decision',
        'Expected state confirmed',
        'Missing expected action',
        'Expected no actions',
        'Expected reason',
        'Metric actions',
        'Metric matchedRules',
        'Unknown metric ghost',
        'Missing expected log'
      ]) {
        expect(failures, contains(part));
      }
      expect(
          res.results[1].failures.single, contains('Expected no state change'));
      expect(res.results.last.passed, isTrue);
      expect(res.coverage.recommendations.join('|'),
          contains('satisfies the condition'));
      expect(res.coverage.recommendations.join('|'), contains('does not hold'));
      expect(res.coverage.recommendations.join('|'),
          contains('rule \'else-covered\' holds'));
      expect(
          const PolicyCoverage(
              rulesTotal: 0,
              rulesCovered: 0,
              branchesTotal: 0,
              branchesCovered: 0,
              uncoveredRules: [],
              recommendations: []).ruleCoverage,
          1);
      expect(
          const PolicyCoverage(
              rulesTotal: 0,
              rulesCovered: 0,
              branchesTotal: 0,
              branchesCovered: 0,
              uncoveredRules: [],
              recommendations: []).branchCoverage,
          1);
      expect(
          const PolicyCoverage(
              rulesTotal: 2,
              rulesCovered: 1,
              branchesTotal: 4,
              branchesCovered: 1,
              uncoveredRules: [],
              recommendations: []).ruleCoverage,
          0.5);
      expect(
          const PolicyCoverage(
              rulesTotal: 2,
              rulesCovered: 1,
              branchesTotal: 4,
              branchesCovered: 1,
              uncoveredRules: [],
              recommendations: []).branchCoverage,
          0.25);
    });

    test('a missing policy and an unknown fixture', () async {
      await expectLater(
          svc.runTests(PolicyTestSuite(
              name: 's', policyId: 'none', version: '1', tests: const [])),
          throwsArgumentError);
      await live(policy('conf', '1.0.0', [rule('a', 'true', 'log')]));
      await expectLater(
          svc.runTests(PolicyTestSuite(
              name: 's',
              policyId: 'conf',
              version: '1.0.0',
              tests: const [
                PolicyTestCase(
                    name: 't', entity: {r'$extends': r'$fixtures.ghost'})
              ])),
          throwsArgumentError);
    });
  });

  group('evaluation', () {
    test('a filter that fails, errors under reject, and expression errors',
        () async {
      final rejecting =
          await svc.evaluate(entityType: 'pattern', entity: {}, only: [
        policy('f', '1.0.0', [rule('a', 'true', 'log')],
            filter: 'entity.x.y == (', onError: ExpressionErrorPolicy.reject)
      ]);
      expect(rejecting.decision, PolicyDecision.reject);
      expect(rejecting.errorCode, 'EXPRESSION_ERROR');
      final skipping =
          await svc.evaluate(entityType: 'pattern', entity: {}, only: [
        policy('f', '1.0.0', [rule('a', 'true', 'log')],
            filter: 'entity.x.y == (')
      ]);
      expect(skipping.audit.errors, isNotEmpty);
      final notBool =
          await svc.evaluate(entityType: 'pattern', entity: {}, only: [
        policy('g', '1.0.0', [rule('a', '1 + 1', 'log')],
            onError: ExpressionErrorPolicy.reject)
      ]);
      expect(notBool.reason, contains('rule a failed'));
      final notHolding =
          await svc.evaluate(entityType: 'pattern', entity: {}, only: [
        policy('h', '1.0.0', [rule('a', 'true', 'log')], filter: 'false')
      ]);
      expect(notHolding.policies.single.skippedReason, 'filter did not hold');
    });

    test(
        'scopes order the policies; the latest version of a policy is used; priority merge',
        () async {
      await live(policy(
          'a',
          '1.0.0',
          [
            rule('r', 'true', 'log', params: {'level': 'a'})
          ],
          scope: 'team'));
      await live(policy(
          'b',
          '1.0.0',
          [
            rule('r', 'true', 'log', params: {'level': 'b'})
          ],
          scope: 'global'));
      final r = await svc.evaluate(
          entityType: 'pattern', entity: {}, scopes: ['global', 'team']);
      expect(r.policies.map((p) => p.policyId), ['b', 'a']);
      final merged =
          await svc.evaluate(entityType: 'pattern', entity: {}, only: [
        policy(
            'm',
            '1.0.0',
            [
              rule('hi', 'true', 'log', priority: 1, params: {'level': 'hi'}),
              rule('lo', 'true', 'log', priority: 9, params: {'level': 'lo'}),
              rule('same', 'true', 'log',
                  priority: 1, params: {'level': 'same'}),
            ],
            conflict: PolicyConflictResolution.priorityMerge),
        policy(
            'm',
            '2.0.0',
            [
              rule('hi', 'true', 'log', priority: 1, params: {'level': 'hi'}),
              rule('lo', 'true', 'log', priority: 9, params: {'level': 'lo'}),
            ],
            conflict: PolicyConflictResolution.priorityMerge),
      ]);
      expect(
          merged.actions, hasLength(1)); // only the highest-priority log stands
      final defer =
          await svc.evaluate(entityType: 'pattern', entity: {}, only: [
        policy(
            'd',
            '1.0.0',
            [
              rule('x', 'true', 'defer', params: {'reason': 'later'}),
              rule('y', 'true', 'allow', priority: 11),
              rule('z', 'true', 'skip', priority: 12),
              rule('w', 'true', 'log', priority: 13),
            ],
            conflict: PolicyConflictResolution.allMatch)
      ]);
      expect(defer.decision, PolicyDecision.defer);
      expect(defer.actions, isEmpty);
    });

    test('policy entity json and the effectiveness window with a suspension',
        () {
      expect(PolicyStatus.fromString('weird'), PolicyStatus.active);
      expect(PolicyConflictResolution.fromString('weird'),
          PolicyConflictResolution.firstMatch);
      expect(ExpressionErrorPolicy.fromString('weird'),
          ExpressionErrorPolicy.skip);
      final a = PolicyAction.fromJson({
        'type': 'log',
        'params': {'k': 1}
      });
      expect(a.toJson(), {
        'type': 'log',
        'params': {'k': 1}
      });
      expect(PolicyAction.fromJson(const {}).type, '');
      expect(PolicyAction('x').toJson().containsKey('params'), isFalse);
      expect(a.toString(), 'PolicyAction(log)');
      final p = policy('p', '1.0.0', [
        rule('a', 'true', 'log', otherwise: const [PolicyAction('enqueue')])
      ]).copyWith(status: PolicyStatus.active);
      expect(p.toJson().containsKey('conflictResolution'),
          isFalse); // the default is left out
      final custom = policy(
          'p',
          '1.0.0',
          [
            rule('a', 'true', 'log', otherwise: const [PolicyAction('enqueue')])
          ],
          conflict: PolicyConflictResolution.allMatch,
          onError: ExpressionErrorPolicy.reject);
      final json = custom.toJson();
      expect(json['conflictResolution'], 'allMatch');
      expect(json['onExpressionError'], 'reject');
      expect(FactPolicy.fromJson(json).rules.single.otherwise, hasLength(1));

      FactPolicy suspendedBetween(List<Map<String, String>> history) =>
          p.copyWith(
              status: PolicyStatus.deprecated,
              metadata: {'stateHistory': history});
      final h = suspendedBetween([
        {
          'to': 'SUSPENDED',
          'at': t0.add(const Duration(days: 1)).toIso8601String()
        },
        {
          'to': 'ACTIVE',
          'at': t0.add(const Duration(days: 3)).toIso8601String()
        },
      ]);
      expect(h.wasInForceAt(t0.add(const Duration(days: 2))), isFalse);
      expect(h.wasInForceAt(t0.add(const Duration(days: 5))), isTrue);
      final stillSuspended = suspendedBetween([
        {
          'to': 'SUSPENDED',
          'at': t0.add(const Duration(days: 1)).toIso8601String()
        },
      ]);
      expect(stillSuspended.wasInForceAt(t0.add(const Duration(days: 9))),
          isFalse);
      expect(stillSuspended.wasInForceAt(t0), isTrue);
      expect(
          p
              .copyWith(status: PolicyStatus.suspended)
              .wasInForceAt(t0.add(const Duration(days: 1))),
          isFalse);
    });
  });
}
