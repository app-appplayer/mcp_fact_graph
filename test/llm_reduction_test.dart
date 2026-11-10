// Keeping model calls down (FR-LLMRD): rule-first extraction, remembered
// classifications and decisions, the call log, idempotency.

import 'dart:async';

import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:test/test.dart';

void main() {
  late InMemoryStorageContainer c;
  final t0 = DateTime(2026, 6, 1, 12);

  ExtractionRule rule(String id, String field, String pattern,
          {RuleType type = RuleType.regex,
          double accuracy = 0.5,
          RuleStatus status = RuleStatus.active,
          Map<String, dynamic>? config,
          String source = 'receipt'}) =>
      ExtractionRule(
        ruleId: id,
        name: id,
        sourceType: source,
        targetField: field,
        ruleType: type,
        pattern: pattern,
        config: config,
        accuracy: accuracy,
        status: status,
        createdAt: t0,
        updatedAt: t0,
      );

  setUp(() => c = InMemoryStorageContainer());

  group('rule-first extraction', () {
    late RuleExtractor extractor;
    setUp(() {
      extractor = RuleExtractor(
        rules: c.extractionRules,
        validators: c.extractionValidators,
        parsers: {'last_word': (text, r) => text.trim().split(' ').last},
        clock: () => t0,
      );
    });

    test('regex, dictionary and parser rules fill fields; the best rule wins',
        () async {
      await c.extractionRules
          .saveExtractionRule(rule('amt', 'amount', r'total[: ]+\$?([0-9.]+)'));
      await c.extractionRules
          .saveExtractionRule(rule('amt2', 'amount', r'(\d+)', accuracy: 0.2));
      await c.extractionRules.saveExtractionRule(
          rule('cat', 'category', '', type: RuleType.dictionary, config: {
        'entries': {'taxi': 'transport', 'lunch': 'food'}
      }));
      await c.extractionRules.saveExtractionRule(
          rule('who', 'merchant', 'last_word', type: RuleType.parser));
      await c.extractionRules.saveExtractionRule(
          rule('off', 'ignored', r'(x)', status: RuleStatus.disabled));
      await c.extractionRules.saveExtractionRule(
          rule('other', 'ignored2', r'(.+)', source: 'email'));
      final o = await extractor.extract(
          'receipt', 'Lunch at Cafe. Total: 12.50 Moonbeam');
      expect(o.fields,
          {'amount': '12.50', 'category': 'food', 'merchant': 'Moonbeam'});
      expect(o.ruleIds['amount'], 'amt'); // the more accurate rule
      expect(o.needsModel, isFalse);
    });

    test('missing required fields mean a model is needed', () async {
      await c.extractionRules
          .saveExtractionRule(rule('amt', 'amount', r'total[: ]+([0-9.]+)'));
      final o = await extractor
          .extract('receipt', 'no numbers here', requiredFields: ['amount']);
      expect(o.fields, isEmpty);
      expect(o.missingFields, ['amount']);
      expect(o.needsModel, isTrue);
    });

    test('validators judge the result; a failing one counts against the rules',
        () async {
      await c.extractionRules
          .saveExtractionRule(rule('amt', 'amount', r'total[: ]+([0-9.]+)'));
      await c.extractionValidators.saveExtractionValidator(ExtractionValidator(
        validatorId: 'v1',
        workspaceId: 'w1',
        factType: 'expense',
        rules: const ['amount != null'],
        message: 'amount is required',
        createdAt: t0,
        updatedAt: t0,
      ));
      await c.extractionValidators.saveExtractionValidator(ExtractionValidator(
        validatorId: 'v2',
        workspaceId: 'w1',
        factType: 'expense',
        rules: const ['amount == "999"'],
        severity: ValidatorSeverity.warning,
        createdAt: t0,
        updatedAt: t0,
      ));
      var o = await extractor.extract('receipt', 'Total: 12.5',
          factType: 'expense');
      expect(o.validations.map((v) => (v.validatorId, v.passed)),
          [('v1', true), ('v2', false)]);
      expect(o.validationFailed, isFalse); // the failure is only a warning
      var r = (await c.extractionRules.getExtractionRule('amt'))!;
      expect([r.usageCount, r.failureCount], [1, 0]);

      // nothing extracted: v1 fails with error severity
      await c.extractionRules
          .saveExtractionRule(rule('amt', 'amount', r'never-matches-([0-9]+)'));
      o = await extractor.extract('receipt', 'Total: 12.5',
          factType: 'expense');
      expect(o.validations.firstWhere((v) => v.validatorId == 'v1').failedRule,
          'amount != null');
      expect(o.needsModel, isTrue);
    });

    test('a rule behind a failed validation records the failure', () async {
      await c.extractionRules
          .saveExtractionRule(rule('amt', 'amount', r'total[: ]+([0-9.]+)'));
      await c.extractionValidators.saveExtractionValidator(ExtractionValidator(
        validatorId: 'v',
        workspaceId: 'w1',
        factType: 'expense',
        rules: const ['amount == "1"'],
        createdAt: t0,
        updatedAt: t0,
      ));
      final o = await extractor.extract('receipt', 'Total: 12.5',
          factType: 'expense');
      expect(o.validationFailed, isTrue);
      final r = (await c.extractionRules.getExtractionRule('amt'))!;
      expect(r.failureCount, 1);
    });
  });

  group('remembered classifications and decisions', () {
    test('a confirmed classification is recalled for similar features',
        () async {
      final svc = ClassifierMemoryService(storage: c.classifierMemories);
      const f = FeatureVector(
          textFeatures: {'merchant': 'cafe'}, numericFeatures: {'amount': 10});
      await svc.remember(
          taxonomyId: 'expense',
          categoryId: 'food',
          features: f,
          source: MemorySource.user,
          policyVersion: '1');
      final hit = await svc.recall(
          'expense',
          const FeatureVector(
              textFeatures: {'merchant': 'cafe'},
              numericFeatures: {'amount': 10.5}));
      expect(hit!.categoryId, 'food');
      expect(hit.matchCount, 1);
      expect(
          await svc.recall('expense',
              const FeatureVector(textFeatures: {'merchant': 'garage'})),
          isNull);
      expect(await svc.recall('other_taxonomy', f), isNull);
      // the count is stored
      expect(
          (await c.classifierMemories.getClassifierMemory(hit.memoryId))!
              .matchCount,
          1);
    });

    test('a decision answers the same question again', () async {
      final svc = DisambiguationService(storage: c.disambiguations);
      final ctx = {'field': 'merchant', 'value': 'ACME', 'other': 'Acme Inc'};
      await svc.record(DecisionType.merge, ctx, {'merge': true},
          rationale: 'same company');
      final again = await svc.recall(DecisionType.merge, ctx);
      expect(again!.choice, {'merge': true});
      expect(again.applicationCount, 1);
      expect(await svc.recall(DecisionType.split, ctx), isNull);
      expect(
          await svc.recall(
              DecisionType.merge, {'field': 'merchant', 'value': 'Other'}),
          isNull);
    });
  });

  group('call log', () {
    late LlmCallLogger logger;
    late DateTime clock;
    setUp(() {
      clock = t0;
      logger = LlmCallLogger(storage: c.llmCallLogs, clock: () => clock);
    });

    test('track logs a call with tokens, cost and latency', () async {
      final v = await logger.track<String>(
        purpose: LLMCallPurpose.extraction,
        model: 'm1',
        workspaceId: 'w1',
        call: () async {
          clock = clock.add(const Duration(milliseconds: 250));
          return const LlmCallResult('answer',
              inputTokens: 100, outputTokens: 20, cost: 0.002);
        },
      );
      expect(v, 'answer');
      final log = (await c.llmCallLogs.queryCallLogs()).single;
      expect([log.inputTokens, log.outputTokens, log.cost], [100, 20, 0.002]);
      expect(log.latencyMs, 250);
      expect(log.success, isTrue);
      expect(log.wasNecessary, isTrue);
    });

    test('a failing call is logged and rethrown', () async {
      await expectLater(
          logger.track<String>(
              purpose: LLMCallPurpose.classification,
              model: 'm1',
              call: () async => throw StateError('rate limited')),
          throwsStateError);
      final log = (await c.llmCallLogs.queryCallLogs()).single;
      expect(log.success, isFalse);
      expect(log.errorMessage, contains('rate limited'));
    });

    test('usage totals, and calls a rule could have done are unnecessary',
        () async {
      for (final (p, cost, rule) in [
        (LLMCallPurpose.extraction, 0.01, 'r1'),
        (LLMCallPurpose.extraction, 0.02, null),
        (LLMCallPurpose.classification, 0.03, null),
      ]) {
        await logger.track<int>(
            purpose: p,
            model: 'm',
            alternativeRuleId: rule,
            workspaceId: 'w1',
            call: () async =>
                LlmCallResult(1, inputTokens: 10, outputTokens: 5, cost: cost));
      }
      final u = await logger.usage(workspaceId: 'w1');
      expect(u.calls, 3);
      expect(u.inputTokens, 30);
      expect(u.totalCost, closeTo(0.06, 1e-9));
      expect(u.costByPurpose[LLMCallPurpose.extraction], closeTo(0.03, 1e-9));
      expect(u.unnecessaryCalls, 1);
      expect(u.unnecessaryCost, closeTo(0.01, 1e-9));
      expect(u.successRate, 1.0);
      expect((await logger.usage(purpose: LLMCallPurpose.classification)).calls,
          1);
      expect((await logger.usage(workspaceId: 'other')).calls, 0);
    });
  });

  group('idempotency', () {
    late IdempotencyService svc;
    late DateTime clock;
    setUp(() {
      clock = t0;
      svc = IdempotencyService(storage: c.idempotency, clock: () => clock);
    });

    test('the second call replays the first response without running',
        () async {
      var runs = 0;
      Future<Map<String, dynamic>> body() async {
        runs++;
        return {'id': 'cand-1'};
      }

      final a = await svc.execute('k1', 'candidate.create', body);
      final b = await svc.execute('k1', 'candidate.create', body);
      expect(a.replayed, isFalse);
      expect(b.replayed, isTrue);
      expect(b.response, {'id': 'cand-1'});
      expect(runs, 1);
      final r = (await c.idempotency.getRecord('k1'))!;
      expect(r.status, IdempotencyStatus.completed);
      expect(r.operationType, 'candidate.create');
      expect(r.expiresAt, t0.add(const Duration(hours: 24)));
      // another key runs again
      await svc.execute('k2', 'candidate.create', body);
      expect(runs, 2);
    });

    test('concurrent callers: one runs, the others are refused', () async {
      var runs = 0;
      final gate = Completer0();
      Future<Map<String, dynamic>> slow() async {
        runs++;
        await gate.future;
        return {'ok': true};
      }

      final first = svc.execute('k', 'op', slow);
      await Future<void>.delayed(Duration.zero);
      await expectLater(
          svc.execute('k', 'op', slow), throwsA(isA<OperationInProgress>()));
      gate.complete();
      await first;
      expect(runs, 1);
    });

    test('a failed run frees the key for another try', () async {
      var attempt = 0;
      Future<Map<String, dynamic>> flaky() async {
        attempt++;
        if (attempt == 1) throw StateError('boom');
        return {'attempt': attempt};
      }

      await expectLater(svc.execute('k', 'op', flaky), throwsStateError);
      expect((await c.idempotency.getRecord('k'))!.status,
          IdempotencyStatus.failed);
      final r = await svc.execute('k', 'op', flaky);
      expect(r.replayed, isFalse);
      expect(r.response, {'attempt': 2});
    });

    test('an expired key starts over; purge removes expired records', () async {
      var runs = 0;
      Future<Map<String, dynamic>> body() async {
        runs++;
        return {'n': runs};
      }

      await svc.execute('k', 'op', body, ttl: const Duration(hours: 1));
      clock = t0.add(const Duration(hours: 2));
      final again = await svc.execute('k', 'op', body);
      expect(again.replayed, isFalse);
      expect(again.response, {'n': 2});
      await svc.execute('old', 'op', body, ttl: const Duration(minutes: 1));
      clock = clock.add(const Duration(hours: 5));
      expect(await svc.purgeExpired(), 1); // 'old'; 'k' is valid for 24h
      expect(await c.idempotency.getRecord('old'), isNull);
    });
  });

  test('the context hash is stable', () {
    expect(ContextHasher.hash({'a': 1, 'b': 2}),
        ContextHasher.hash({'b': 2, 'a': 1}));
    expect(ContextHasher.hash({'a': 1}).length, 64);
  });

  test('FactGraphRuntime exposes the services', () {
    final rt = FactGraphRuntime.inMemory();
    expect(rt.ruleExtractor, isNotNull);
    expect(rt.llmCallLogger, isNotNull);
    expect(rt.idempotencyService, isNotNull);
    expect(rt.classifierMemoryService, isNotNull);
    expect(rt.disambiguationService, isNotNull);
  });
}

/// A future to release by hand.
class Completer0 {
  final _c = Completer<void>();
  Future<void> get future => _c.future;
  void complete() => _c.complete();
}
