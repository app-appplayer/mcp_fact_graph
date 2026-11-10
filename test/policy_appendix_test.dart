// Policy appendices C-G: custom functions, rollback/compatibility/migration,
// inheritance, the test framework with coverage, dynamic generation.

import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:test/test.dart';

void main() {
  final t0 = DateTime.utc(2026, 1, 1);
  late InMemoryStorageContainer host;
  late PolicyFunctionRegistry fns;
  late PolicyService svc;

  FactPolicy policy(String id, String version, List<PolicyRule> rules,
          {Map<String, dynamic> metadata = const {},
          PolicyConflictResolution conflict =
              PolicyConflictResolution.firstMatch}) =>
      FactPolicy(
          policyId: id,
          version: version,
          type: PolicyType.evaluation,
          scope: 'workspace',
          entityType: 'pattern',
          effectiveFrom: t0,
          createdAt: t0,
          rules: rules,
          conflictResolution: conflict,
          metadata: metadata);

  PolicyRule rule(String id, String cond, String action,
          {int priority = 10,
          Map<String, dynamic>? params,
          List<PolicyAction>? otherwise}) =>
      PolicyRule(
          ruleId: id,
          condition: cond,
          action: action,
          priority: priority,
          params: params,
          otherwise: otherwise ?? const []);

  setUp(() {
    host = InMemoryStorageContainer();
    fns = PolicyFunctionRegistry();
    svc = PolicyService(
        storage: host.policies,
        clock: () => t0.add(const Duration(days: 1)),
        functions: fns);
  });

  Future<FactPolicy> live(FactPolicy p) async {
    await svc.register(p);
    return svc.activate(p.policyId, p.version);
  }

  group('C. custom functions', () {
    test('a registered function is callable from a rule condition', () async {
      fns.register(PolicyFunction.fromExpression(
          name: 'isHigh',
          params: ['e'],
          body: 'e.priority == "high" or e.urgency > 0.8'));
      await live(policy('p', '1.0.0', [
        rule('r', 'isHigh(entity)', 'setState', params: {'state': 'x'})
      ]));
      var r = await svc
          .evaluate(entityType: 'pattern', entity: {'priority': 'high'});
      expect(r.actions.single.action.type, 'setState');
      r = await svc.evaluate(
          entityType: 'pattern', entity: {'priority': 'low', 'urgency': 0.1});
      expect(r.actions, isEmpty);
    });

    test('arity, unknown function, timeout, fallback and cache', () async {
      expect(() => fns.invoke('nope', []),
          throwsA(isA<UnknownPolicyFunctionException>()));
      fns.register(
          PolicyFunction(name: 'two', arity: 2, execute: (a) => a[0] + a[1]));
      expect(() => fns.invoke('two', [1]), throwsArgumentError);
      expect(await fns.invoke('two', [1, 2]), 3);
      fns.register(PolicyFunction(
          name: 'slow',
          isAsync: true,
          timeout: const Duration(milliseconds: 20),
          fallback: 0.5,
          execute: (_) =>
              Future.delayed(const Duration(seconds: 1), () => 9.0)));
      expect(await fns.invoke('slow', []), 0.5);
      var calls = 0;
      fns.register(
          PolicyFunction(name: 'c', cacheable: true, execute: (a) => ++calls));
      await fns.invoke('c', [1]);
      await fns.invoke('c', [1]);
      expect(calls, 1);
      await fns.invoke('c', [2]);
      expect(calls, 2);
    });
  });

  group('D. versions', () {
    test('rollback puts the earlier version back as a new version', () async {
      await live(policy('p', '1.0.0', [
        rule('r', 'true', 'setState', params: {'state': 'old'})
      ]));
      final v2 = await svc.update(
          'p',
          policy('p', '2.0.0', [
            rule('r', 'true', 'setState', params: {'state': 'new'})
          ]));
      await svc.activate('p', v2.version);
      var r = await svc.evaluate(entityType: 'pattern', entity: {});
      expect(r.actions.single.action.params['state'], 'new');
      final back = await svc.rollback('p');
      expect(compareVersionsForTest(back.version, '2.0.0') > 0, isTrue);
      r = await svc.evaluate(entityType: 'pattern', entity: {});
      expect(r.actions.single.action.params['state'], 'old');
      expect(back.metadata['restores'], '1.0.0');
    });

    test('no version to roll back to', () async {
      await live(policy('p', '1.0.0', [rule('r', 'true', 'log')]));
      expect(() => svc.rollback('p'), throwsStateError);
    });

    test('compatibility: engine range and required policies', () async {
      await svc.register(policy('q', '1.0.0', [
        rule('r', 'true', 'log')
      ], metadata: {
        'compatibility': {
          'minEngineVersion': '2.0.0',
        }
      }));
      await expectLater(
          svc.activate('q', '1.0.0'), throwsA(isA<PolicyInvalidError>()));
      await svc.register(policy('s', '1.0.0', [
        rule('r', 'true', 'log')
      ], metadata: {
        'compatibility': {
          'requires': [
            {'policy': 'base', 'version': '>=1.0.0'}
          ]
        }
      }));
      await expectLater(
          svc.activate('s', '1.0.0'), throwsA(isA<PolicyInvalidError>()));
      await live(policy('base', '1.2.0', [rule('r', 'true', 'log')]));
      expect((await svc.activate('s', '1.0.0')).status, PolicyStatus.active);
      expect(satisfiesVersion('2.3.1', '2.x'), isTrue);
      expect(satisfiesVersion('3.0.0', '2.x'), isFalse);
      expect(satisfiesVersion('1.0.0', '<1.0.0'), isFalse);
    });

    test('migration steps build the next version from the old one', () async {
      await live(policy('p', '2.0.0', [
        rule('keep', 'oldFunc(entity)', 'log', params: {'oldWeight': 1}),
        rule('gone', 'true', 'log'),
      ]));
      await svc.update(
          'p',
          policy('p', '2.1.0', [], metadata: {
            'migration': {
              'from': '2.0.0',
              'steps': [
                {
                  'type': 'renameField',
                  'from': 'oldWeight',
                  'to': 'stabilityWeight'
                },
                {'type': 'setDefault', 'field': 'newField', 'value': 0.1},
                {'type': 'removeRule', 'ruleId': 'gone'},
                {
                  'type': 'transformRule',
                  'ruleId': 'keep',
                  'replace': {'from': 'oldFunc', 'to': 'newFunc'}
                },
              ]
            }
          }));
      final m = await svc.migrate('p', '2.1.0');
      expect(m.rules.map((r) => r.ruleId), ['keep']);
      expect(m.rules.single.condition, 'newFunc(entity)');
      expect(m.rules.single.params, {'stabilityWeight': 1, 'newField': 0.1});
      expect(m.status, PolicyStatus.draft);
    });
  });

  group('F. inheritance', () {
    test('override with \$super, additional rules, depth and cycle limits',
        () async {
      await live(policy('base', '1.0.0', [
        rule('auto', 'entity.score >= 0.7', 'setState',
            params: {'state': 'confirmed'}, priority: 10),
        rule('other', 'true', 'log', priority: 20),
      ]));
      await live(policy(
          'strict',
          '1.0.0',
          [
            PolicyRule(
                ruleId: 'auto',
                condition: 'entity.score >= 0.85',
                action: '',
                priority: 10,
                params: const {
                  'override': true
                },
                actions: const [
                  PolicyAction(superAction),
                  PolicyAction('log', {'level': 'info'})
                ]),
          ],
          conflict: PolicyConflictResolution.allMatch,
          metadata: {
            'extends': 'base',
            'additionalRules': [
              {
                'ruleId': 'human',
                'condition': 'entity.scope == "global"',
                'action': 'enqueue',
                'priority': 0,
                'params': {'queue': 'human.review'}
              }
            ]
          }));
      // 'strict' applies on its own and the parent also applies; evaluate strict alone.
      final r = await svc.evaluate(
          entityType: 'pattern',
          entity: {'score': 0.9, 'scope': 'global'},
          only: [(await host.policies.getPolicy('strict'))!]);
      final types = r.actions.map((a) => a.action.type).toList();
      expect(types, containsAll(['setState', 'log', 'enqueue']));
      final low = await svc.evaluate(
          entityType: 'pattern',
          entity: {'score': 0.8},
          only: [(await host.policies.getPolicy('strict'))!]);
      expect(low.actions.where((a) => a.action.type == 'setState'), isEmpty);

      // repeating a parent rule without override is refused
      await svc.register(policy('bad', '1.0.0', [rule('auto', 'true', 'log')],
          metadata: {'extends': 'base'}));
      await expectLater(
          svc.evaluate(
              entityType: 'pattern',
              entity: {},
              only: [(await host.policies.getPolicy('bad'))!]),
          throwsA(isA<PolicyInheritanceError>()));
      // depth
      await live(policy('l1', '1.0.0', [], metadata: {'extends': 'base'}));
      await live(policy('l2', '1.0.0', [], metadata: {'extends': 'l1'}));
      await live(policy('l3', '1.0.0', [], metadata: {'extends': 'l2'}));
      await live(policy('l4', '1.0.0', [], metadata: {'extends': 'l3'}));
      await expectLater(
          svc.evaluate(
              entityType: 'pattern',
              entity: {},
              only: [(await host.policies.getPolicy('l4'))!]),
          throwsA(isA<PolicyInheritanceError>()));
    });
  });

  group('E. test framework', () {
    test('runs cases with fixtures, assertions and coverage', () async {
      await live(policy('conf', '1.0.0', [
        rule('auto', 'entity.state == "observed" and entity.confidence >= 0.7',
            'setState',
            params: {'state': 'confirmed'}, priority: 1),
        rule('edge', 'entity.confidence < 0.1', 'log', priority: 5, params: {
          'level': 'warn'
        }, otherwise: const [
          PolicyAction('log', {'level': 'info'})
        ]),
      ]));
      final suite = PolicyTestSuite(
        name: 's',
        policyId: 'conf',
        fixtures: {
          'high': {'state': 'observed', 'confidence': 0.9},
          'low': {'state': 'observed', 'confidence': 0.5},
        },
        tests: [
          const PolicyTestCase(name: 'high confirms', entity: {
            r'$extends': r'$fixtures.high'
          }, expect: {
            'state': 'confirmed',
            'actions': [
              {'type': 'setState', 'state': 'confirmed'}
            ],
            'metrics': {'matchedRules': '>= 1'},
          }),
          const PolicyTestCase(
              name: 'low unchanged',
              entity: {r'$extends': r'$fixtures.low'},
              expect: {'state': 'unchanged'}),
          const PolicyTestCase(
              name: 'wrong expectation',
              entity: {r'$extends': r'$fixtures.low'},
              expect: {'state': 'confirmed'}),
        ],
      );
      final res = await svc.runTests(suite);
      expect(res.passedCount, 2);
      expect(res.failedCount, 1);
      expect(res.results.last.failures.single,
          contains('Expected state confirmed'));
      expect(res.passed, isFalse);
      // 'edge' never held, so only its otherwise branch ran
      expect(res.coverage.rulesTotal, 2);
      expect(res.coverage.rulesCovered, 2);
      expect(res.coverage.branchesTotal, 3);
      expect(res.coverage.branchesCovered, 2);
      expect(res.coverage.recommendations.single, contains("'edge'"));
    });
  });

  group('G. dynamic policy', () {
    test('generated from a pattern, marked auto-generated', () {
      final p = Pattern(
          patternId: 'pt1',
          workspaceId: 'w1',
          name: 'Lunch habit',
          description: 'd',
          lastObservedAt: t0,
          confidence: 0.8,
          features: const {
            'timeRange': {'start': '11:30', 'end': '13:00'},
            'dayOfWeek': 'friday'
          },
          createdAt: t0,
          updatedAt: t0);
      final policy = generatePolicyFromPattern(p, now: t0);
      expect(policy.policyId, 'dynamic.pattern.pt1');
      expect(policy.rules.single.priority, 100);
      expect(policy.rules.single.condition,
          contains('timeOfDay(entity.occurredAt) >= "11:30"'));
      expect(policy.rules.single.condition,
          contains('dayOfWeek(entity.occurredAt) == "friday"'));
      expect(policy.metadata['autoGenerated'], true);
      expect(svc.validate(policy), isEmpty);
    });
  });
}

int compareVersionsForTest(String a, String b) {
  final x = a.split('.').map(int.parse).toList(),
      y = b.split('.').map(int.parse).toList();
  for (var i = 0; i < 3; i++) {
    if (x[i] != y[i]) return x[i].compareTo(y[i]);
  }
  return 0;
}
