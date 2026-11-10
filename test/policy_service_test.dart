// Versioned policies and their evaluation (policy specification): the
// lifecycle of a version, the version in force at an instant, rule
// evaluation with priorities, conflict resolution, control actions, scopes,
// filters, expression errors and the audit record.

import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:test/test.dart';

void main() {
  late InMemoryPolicyStorage storage;
  late PolicyService service;
  late DateTime now;
  final audits = <PolicyAudit>[];

  FactPolicy policy(
    String id, {
    String version = '1.0.0',
    List<PolicyRule> rules = const [],
    String scope = 'global',
    String? entityType = 'expense',
    String? filter,
    PolicyConflictResolution conflict = PolicyConflictResolution.firstMatch,
    ExpressionErrorPolicy onError = ExpressionErrorPolicy.skip,
    DateTime? from,
    DateTime? to,
    PolicyType type = PolicyType.classification,
  }) =>
      FactPolicy(
        policyId: id,
        version: version,
        type: type,
        scope: scope,
        rules: rules,
        effectiveFrom: from ?? DateTime(2026, 1, 1),
        effectiveTo: to,
        createdAt: DateTime(2026, 1, 1),
        entityType: entityType,
        filter: filter,
        conflictResolution: conflict,
        onExpressionError: onError,
      );

  PolicyRule rule(
    String id,
    String when,
    String action, {
    int priority = 0,
    Map<String, dynamic>? params,
    List<PolicyAction> otherwise = const [],
    List<PolicyAction> actions = const [],
    bool enabled = true,
  }) =>
      PolicyRule(
        ruleId: id,
        condition: when,
        action: action,
        priority: priority,
        params: params,
        otherwise: otherwise,
        actions: actions,
        enabled: enabled,
      );

  setUp(() {
    storage = InMemoryPolicyStorage();
    now = DateTime(2026, 6, 1);
    audits.clear();
    service = PolicyService(
      storage: storage,
      clock: () => now,
      auditSink: (a, r) => audits.add(a),
    );
  });

  Future<FactPolicy> inForce(FactPolicy p) async {
    final r = await service.register(p);
    return service.activate(r.policyId, r.version);
  }

  group('versions and lifecycle', () {
    test('a registered policy is a draft; an id cannot be registered twice',
        () async {
      final d = await service.register(policy('p1'));
      expect(d.status, PolicyStatus.draft);
      await expectLater(service.register(policy('p1')), throwsStateError);
    });

    test('validate -> approve brings a version into force, with history',
        () async {
      await service.register(policy('p1', rules: [
        rule('r1', "entity.amount > 100", 'log'),
      ]));
      var p = await service.transition('p1', '1.0.0', 'policy.validate');
      expect(p.status, PolicyStatus.pending);
      p = await service.transition('p1', '1.0.0', 'policy.approve');
      expect(p.status, PolicyStatus.active);
      expect(readStateHistory(p.metadata).map((h) => h.trigger),
          ['policy.validate', 'policy.approve']);
    });

    test('an invalid policy cannot be validated', () async {
      await service.register(policy('p1', rules: [
        rule('r1', 'entity.amount >', 'log'),
        rule('r1', 'true', 'noSuchAction'),
      ]));
      await expectLater(
        service.transition('p1', '1.0.0', 'policy.validate'),
        throwsA(isA<PolicyInvalidError>().having(
            (e) => e.issues.join('|'),
            'issues',
            allOf(contains('duplicate rule id r1'),
                contains('unknown action type'), contains('rule r1')))),
      );
      expect((await storage.getPolicyVersion('p1', '1.0.0'))!.status,
          PolicyStatus.draft);
    });

    test(
        'validate reports an end date before the start, a bad filter, no action',
        () {
      final issues = service.validate(policy(
        'p',
        filter: 'entity.x ==',
        from: DateTime(2026, 5, 1),
        to: DateTime(2026, 4, 1),
        rules: [rule('r1', 'true', '')],
      ));
      expect(issues.join('|'), contains('effectiveTo is not after'));
      expect(issues.join('|'), contains('filter:'));
      expect(issues.join('|'), contains('rule r1: no action'));
    });

    test('a refused trigger throws and changes nothing', () async {
      await service.register(policy('p1', rules: [rule('r', 'true', 'log')]));
      await expectLater(service.transition('p1', '1.0.0', 'policy.approve'),
          throwsA(isA<InvalidTransitionError>()));
      await expectLater(service.transition('p1', '9.9.9', 'policy.validate'),
          throwsArgumentError);
    });

    test('update makes a new draft version and keeps the old ones', () async {
      await inForce(policy('p1', rules: [rule('r', 'true', 'log')]));
      final v2 = await service.update(
          'p1', policy('p1', rules: [rule('r', 'false', 'log')]));
      expect(v2.version, '1.0.1');
      expect(v2.status, PolicyStatus.draft);
      final v3 = await service.update('p1',
          policy('p1', version: '2.0.0', rules: [rule('r', 'true', 'log')]));
      expect(v3.version, '2.0.0');
      final history = await service.getHistory('p1');
      expect(history.map((p) => p.version), ['1.0.0', '1.0.1', '2.0.0']);
      expect(history.first.status, PolicyStatus.active);
    });

    test(
        'approving a new version deprecates the one in force and ends its window',
        () async {
      await inForce(policy('p1', rules: [rule('r', 'true', 'log')]));
      now = DateTime(2026, 7, 1);
      final v2 = await service.update(
          'p1', policy('p1', rules: [rule('r', 'true', 'log')], from: now));
      await service.activate('p1', v2.version);
      final history = await service.getHistory('p1');
      expect(history[0].status, PolicyStatus.deprecated);
      expect(history[0].effectiveTo, DateTime(2026, 7, 1));
      expect(history[1].status, PolicyStatus.active);
    });

    test('policyAt answers with the version in force at that instant',
        () async {
      await inForce(policy('p1',
          rules: [rule('r', 'true', 'log')], from: DateTime(2026, 1, 1)));
      now = DateTime(2026, 7, 1);
      final v2 = await service.update(
          'p1',
          policy('p1',
              rules: [rule('r', 'true', 'log')], from: DateTime(2026, 7, 1)));
      await service.activate('p1', v2.version);
      expect((await service.policyAt('p1', DateTime(2026, 3, 1)))!.version,
          '1.0.0');
      expect((await service.policyAt('p1', DateTime(2026, 9, 1)))!.version,
          '1.0.1');
      expect(await service.policyAt('p1', DateTime(2025, 1, 1)), isNull);
    });

    test('suspend takes a policy out of force and resume brings it back',
        () async {
      await inForce(policy('p1', rules: [rule('r', 'true', 'log')]));
      await expectLater(
          service.transition('p1', '1.0.0', 'policy.suspend'),
          throwsA(isA<InvalidTransitionError>().having(
              (e) => e.refusal, 'refusal', TransitionRefusal.guardNotMet)));
      final suspended = await service.suspend('p1', 'under review');
      expect(suspended.status, PolicyStatus.suspended);
      expect(await service.getPoliciesFor('expense'), isEmpty);
      await service.transition('p1', '1.0.0', 'policy.resume');
      expect(await service.getPoliciesFor('expense'), hasLength(1));
    });

    test('getPoliciesFor lists those in force for the entity type', () async {
      await inForce(policy('a',
          entityType: 'expense', rules: [rule('r', 'true', 'log')]));
      await inForce(
          policy('b', entityType: 'claim', rules: [rule('r', 'true', 'log')]));
      await inForce(
          policy('c', entityType: null, rules: [rule('r', 'true', 'log')]));
      await service.register(policy('d', rules: [rule('r', 'true', 'log')]));
      expect((await service.getPoliciesFor('expense')).map((p) => p.policyId),
          ['a', 'c']);
    });

    test('the storage keeps every version and returns the latest by default',
        () async {
      await storage.savePolicy(policy('p', version: '1.2.0'));
      await storage.savePolicy(policy('p', version: '1.10.0'));
      await storage.savePolicy(policy('p', version: '1.9.0'));
      expect((await storage.getPolicy('p'))!.version, '1.10.0');
      expect((await storage.getPolicyVersion('p', '1.9.0')), isNotNull);
      expect(compareVersions('1.10.0', '1.9.0'), greaterThan(0));
      await storage.deletePolicy('p');
      expect(await storage.getPolicy('p'), isNull);
    });
  });

  group('evaluation', () {
    Future<FactPolicyEvaluationResult> run(
      Map<String, dynamic> entity, {
      List<String>? scopes,
      bool dryRun = false,
      DateTime? asOf,
    }) =>
        service.evaluate(
          entityType: 'expense',
          entity: entity,
          scopes: scopes,
          dryRun: dryRun,
          asOf: asOf,
          event: {'type': 'created'},
          config: {'limit': 1000},
        );

    test('rules run in priority order; firstMatch stops at the first',
        () async {
      await inForce(policy('p1', rules: [
        rule('big', 'entity.amount > 100', 'setFlag',
            priority: 2, params: {'flag': 'big'}),
        rule('huge', 'entity.amount > 500', 'setFlag',
            priority: 1, params: {'flag': 'huge'}),
        rule('any', 'true', 'log', priority: 3),
      ]));
      final r = await run({'amount': 600});
      expect(r.decision, PolicyDecision.allow);
      expect(r.matchedRules.map((m) => m.ruleId), ['huge']);
      expect(r.actions.single.action.params['flag'], 'huge');
      expect(r.policies.single.rulesMatched, 1);
    });

    test('allMatch collects every matching rule\'s actions', () async {
      await inForce(
          policy('p1', conflict: PolicyConflictResolution.allMatch, rules: [
        rule('a', 'entity.amount > 100', 'setFlag',
            priority: 1, params: {'flag': 'a'}),
        rule('b', 'entity.amount > 500', 'setFlag',
            priority: 2, params: {'flag': 'b'}),
        rule('c', 'entity.amount > 5000', 'setFlag',
            priority: 3, params: {'flag': 'c'}),
      ]));
      final r = await run({'amount': 600});
      expect(r.matchedRules.map((m) => m.ruleId), ['a', 'b']);
      expect(r.actions.map((a) => a.action.params['flag']), ['a', 'b']);
    });

    test('priorityMerge keeps one rule per action type, the highest priority',
        () async {
      await inForce(policy('p1',
          conflict: PolicyConflictResolution.priorityMerge,
          rules: [
            rule('low', 'true', 'setState',
                priority: 5, params: {'state': 'review'}),
            rule('high', 'true', 'setState',
                priority: 1, params: {'state': 'approved'}),
            rule('note', 'true', 'log', priority: 9),
          ]));
      final r = await run({});
      expect(r.actions.map((a) => '${a.action.type}:${a.ruleId}'),
          ['setState:high', 'log:note']);
    });

    test('otherwise actions run when the condition does not hold', () async {
      await inForce(policy('p1', rules: [
        rule('r', 'entity.amount > 100', 'setFlag', params: {
          'flag': 'big'
        }, otherwise: [
          PolicyAction('setFlag', {'flag': 'small'})
        ]),
      ]));
      final big = await run({'amount': 200});
      expect(big.matchedRules.single.branch, 'then');
      final small = await run({'amount': 5});
      expect(small.matchedRules.single.branch, 'otherwise');
      expect(small.actions.single.action.params['flag'], 'small');
    });

    test('a rule can carry several actions, a disabled rule is skipped',
        () async {
      await inForce(
          policy('p1', conflict: PolicyConflictResolution.allMatch, rules: [
        rule('r', 'true', 'log', priority: 1, actions: [
          PolicyAction('emit', {'event': 'x'}),
        ]),
        rule('off', 'true', 'alert', priority: 2, enabled: false),
      ]));
      final r = await run({});
      expect(r.actions.map((a) => a.action.type), ['log', 'emit']);
      expect(r.matchedRules.map((m) => m.ruleId), ['r']);
    });

    test('reject stops evaluation and carries reason and code', () async {
      await inForce(
          policy('p1', conflict: PolicyConflictResolution.allMatch, rules: [
        rule('stop', 'entity.amount > 1000', 'reject',
            priority: 1,
            params: {'reason': 'over the limit', 'errorCode': 'E_LIMIT'}),
        rule('later', 'true', 'log', priority: 2),
      ]));
      final r = await run({'amount': 5000});
      expect(r.decision, PolicyDecision.reject);
      expect(r.reason, 'over the limit');
      expect(r.errorCode, 'E_LIMIT');
      expect(r.matchedRules.map((m) => m.ruleId), ['stop']);
      expect(r.actions, isEmpty);
    });

    test(
        'defer defers; skip stops further rules; control actions are not listed',
        () async {
      await inForce(
          policy('p1', conflict: PolicyConflictResolution.allMatch, rules: [
        rule('wait', 'entity.pending == true', 'defer',
            priority: 1, params: {'reason': 'waiting for approval'}),
        rule('mark', 'true', 'setFlag', priority: 2, params: {'flag': 'seen'}),
        rule('end', 'true', 'skip', priority: 3),
        rule('never', 'true', 'log', priority: 4),
      ]));
      final r = await run({'pending': true});
      expect(r.decision, PolicyDecision.defer);
      expect(r.reason, 'waiting for approval');
      expect(r.actions.map((a) => a.action.type), ['setFlag']);
      expect(r.matchedRules.map((m) => m.ruleId), ['wait', 'mark', 'end']);
    });

    test(
        'the entity is also visible under its type\'s name, with event and config',
        () async {
      await inForce(policy('p1', rules: [
        rule('r', "expense.amount > config.limit && event.type == 'created'",
            'alert'),
      ]));
      expect((await run({'amount': 5000})).actions, hasLength(1));
      expect((await run({'amount': 5})).actions, isEmpty);
    });

    test('a filter narrows which entities a policy applies to', () async {
      await inForce(policy('p1',
          filter: "entity.state == 'pending'",
          rules: [rule('r', 'true', 'log')]));
      final hit = await run({'state': 'pending'});
      expect(hit.actions, hasLength(1));
      final miss = await run({'state': 'done'});
      expect(miss.actions, isEmpty);
      expect(miss.policies.single.skippedReason, 'filter did not hold');
    });

    test('scopes select policies, earlier scopes first', () async {
      await inForce(policy('g', scope: 'global', rules: [
        rule('r', 'true', 'setFlag', params: {'flag': 'g'})
      ]));
      await inForce(policy('t', scope: 'tenant', rules: [
        rule('r', 'true', 'setFlag', params: {'flag': 't'})
      ]));
      await inForce(policy('n', scope: 'namespace', rules: [
        rule('r', 'true', 'setFlag', params: {'flag': 'n'})
      ]));
      final r = await run({}, scopes: ['global', 'tenant']);
      expect(r.actions.map((a) => a.action.params['flag']), ['g', 't']);
      final all = await run({});
      expect(all.actions, hasLength(3));
    });

    test('an expression error skips the rule and is audited', () async {
      await inForce(
          policy('p1', conflict: PolicyConflictResolution.allMatch, rules: [
        rule('broken', 'entity.missing.deeper > 1', 'log', priority: 1),
        rule('fine', 'true', 'log', priority: 2),
      ]));
      final r = await run({});
      expect(r.success, isTrue);
      expect(r.matchedRules.map((m) => m.ruleId), ['fine']);
      expect(r.audit.errors.single, startsWith('broken:'));
    });

    test('onExpressionError reject turns the error into a rejection', () async {
      await inForce(policy('p1', onError: ExpressionErrorPolicy.reject, rules: [
        rule('broken', 'entity.missing.deeper > 1', 'log'),
      ]));
      final r = await run({});
      expect(r.success, isFalse);
      expect(r.decision, PolicyDecision.reject);
      expect(r.errorCode, 'EXPRESSION_ERROR');
    });

    test('a condition that is not true or false is an error, not a match',
        () async {
      await inForce(policy('p1', rules: [rule('r', 'entity.amount', 'log')]));
      final r = await run({'amount': 5});
      expect(r.matchedRules, isEmpty);
      expect(r.audit.errors.single, contains('not true or false'));
    });

    test('the audit names the versions and the trace; a dry run tells no sink',
        () async {
      await inForce(policy('p1', rules: [rule('r', 'true', 'log')]));
      final r = await service.evaluate(
          entityType: 'expense', entity: {}, traceId: 'trace-1');
      expect(r.audit.traceId, 'trace-1');
      expect(r.audit.policyVersions, {'p1': '1.0.0'});
      expect(r.audit.dryRun, isFalse);
      expect(audits.map((a) => a.traceId), ['trace-1']);
      final dry = await run({}, dryRun: true);
      expect(dry.audit.dryRun, isTrue);
      expect(dry.actions, hasLength(1));
      expect(audits, hasLength(1));
    });

    test('evaluation as of a past instant uses the version then in force',
        () async {
      await inForce(policy('p1',
          rules: [
            rule('r', 'true', 'setFlag', params: {'flag': 'old'})
          ],
          from: DateTime(2026, 1, 1)));
      now = DateTime(2026, 7, 1);
      final v2 = await service.update(
          'p1',
          policy('p1',
              rules: [
                rule('r', 'true', 'setFlag', params: {'flag': 'new'})
              ],
              from: DateTime(2026, 7, 1)));
      await service.activate('p1', v2.version);
      final past = await run({}, asOf: DateTime(2026, 3, 1));
      expect(past.actions.single.action.params['flag'], 'old');
      expect(past.audit.policyVersions['p1'], '1.0.0');
      final current = await run({}, asOf: DateTime(2026, 9, 1));
      expect(current.actions.single.action.params['flag'], 'new');
    });

    test('policies not in force are not evaluated', () async {
      await service
          .register(policy('draft', rules: [rule('r', 'true', 'log')]));
      await inForce(policy('expired',
          rules: [rule('r', 'true', 'log')], to: DateTime(2026, 2, 1)));
      final r = await run({});
      expect(r.policies, isEmpty);
      expect(r.decision, PolicyDecision.allow);
    });

    test('Korean text and numbers work in conditions', () async {
      await inForce(policy('p1', rules: [
        rule('r', "entity.category == '식비' && entity.amount >= 10000", 'log'),
      ]));
      expect((await run({'category': '식비', 'amount': 12000})).actions,
          hasLength(1));
      expect((await run({'category': '교통', 'amount': 12000})).actions, isEmpty);
    });
  });
}
