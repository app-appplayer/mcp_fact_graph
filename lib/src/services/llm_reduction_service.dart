/// Keeping model calls down (FR-LLMRD): rules and validators that extract
/// without a model, remembered classifications and decisions, a log of every
/// call that is made, and idempotency so a repeated operation is not run twice.
///
/// Nothing here calls a model. Each service answers "do I need to?" from what
/// it knows and records what was done, so the host calls a model only for what
/// is left and logs it.
library;

import 'dart:async';

import 'package:mcp_bundle/mcp_bundle.dart'
    show EvaluationContext, ExpressionEvaluator, Lexer, Parser;

import '../domain/entities/classifier_memory.dart';
import '../domain/entities/disambiguation_decision.dart';
import '../domain/entities/extraction_rule.dart';
import '../domain/entities/extraction_validator.dart';
import '../domain/entities/idempotency_record.dart';
import '../domain/entities/llm_call_log.dart';
import '../ports/llm_reduction_ports.dart';
import '../ports/storage_port.dart';
import 'id_generator.dart';

// ---- extraction without a model ---------------------------------------------------------

/// Reads one field out of text for a `parser` or `template` rule; the rule's
/// `pattern` names it. Supplied by the host.
typedef FieldParser = String? Function(String text, ExtractionRule rule);

/// What a rule-first extraction found.
class ExtractionOutcome {
  const ExtractionOutcome({
    required this.fields,
    required this.ruleIds,
    required this.validations,
    required this.missingFields,
  });

  /// Field name → extracted value.
  final Map<String, dynamic> fields;

  /// The rules that produced a value.
  final Map<String, String> ruleIds;

  /// Validator results for the extracted fields.
  final List<ValidationResult> validations;

  /// Required fields no rule found.
  final List<String> missingFields;

  bool get validationFailed => validations
      .any((v) => !v.passed && v.severity == ValidatorSeverity.error);

  /// Whether a model is still needed: a field is missing or a validation with
  /// error severity failed.
  bool get needsModel => missingFields.isNotEmpty || validationFailed;
}

class RuleExtractor {
  RuleExtractor({
    required ExtractionRuleStoragePort rules,
    ExtractionValidatorStoragePort? validators,
    this.parsers = const {},
    DateTime Function()? clock,
  })  : _rules = rules,
        _validators = validators,
        _clock = clock ?? DateTime.now;

  final ExtractionRuleStoragePort _rules;
  final ExtractionValidatorStoragePort? _validators;

  /// `parser` / `template` rule implementations, by the rule's `pattern`.
  final Map<String, FieldParser> parsers;
  final DateTime Function() _clock;

  String? _apply(ExtractionRule r, String text) {
    switch (r.ruleType) {
      case RuleType.regex:
        final m = RegExp(r.pattern, caseSensitive: false).firstMatch(text);
        if (m == null) return null;
        return m.groupCount >= 1 ? m.group(1) : m.group(0);
      case RuleType.dictionary:
        final entries = (r.config?['entries'] as Map?) ?? const {};
        final lower = text.toLowerCase();
        for (final e in entries.entries) {
          if (lower.contains('${e.key}'.toLowerCase())) return '${e.value}';
        }
        return null;
      case RuleType.parser:
      case RuleType.template:
      case RuleType.ocrRegion:
        return parsers[r.pattern]?.call(text, r);
    }
  }

  bool _holds(String rule, Map<String, dynamic> fields) {
    try {
      final ast = Parser(Lexer(rule).tokenize()).parse();
      final result = ExpressionEvaluator(EvaluationContext(variables: fields))
          .evaluate(ast);
      return result.success && result.value == true;
    } catch (_) {
      return false;
    }
  }

  /// Extract fields from [text] with the active rules for [sourceType] (the
  /// most accurate rule per field wins), then check them against the
  /// validators of [factType]. Rule statistics are updated: a rule that
  /// produced a value used by a passing result counts a success, one whose
  /// result failed an error validator counts a failure. [requiredFields] are
  /// the fields the caller needs.
  Future<ExtractionOutcome> extract(
    String sourceType,
    String text, {
    String? factType,
    String? workspaceId,
    List<String> requiredFields = const [],
  }) async {
    final rules = [...await _rules.getActiveRulesForSourceType(sourceType)]
        .where((r) =>
            r.workspaceId == null ||
            workspaceId == null ||
            r.workspaceId == workspaceId)
        .toList()
      ..sort((a, b) => b.accuracy.compareTo(a.accuracy));
    final fields = <String, dynamic>{};
    final used = <String, ExtractionRule>{};
    for (final r in rules) {
      if (fields.containsKey(r.targetField)) continue;
      final v = _apply(r, text);
      if (v != null && v.isNotEmpty) {
        fields[r.targetField] = v;
        used[r.targetField] = r;
      }
    }
    final results = <ValidationResult>[];
    final validators = _validators;
    if (validators != null && factType != null) {
      for (final v in await validators.getValidatorsForFactType(factType)) {
        if (!v.enabled) continue;
        String? failed;
        for (final rule in v.rules) {
          if (!_holds(rule, fields)) {
            failed = rule;
            break;
          }
        }
        results.add(ValidationResult(
          validatorId: v.validatorId,
          passed: failed == null,
          severity: v.severity,
          message:
              failed == null ? null : (v.message ?? 'rule failed: $failed'),
          failedRule: failed,
          validatedAt: _clock(),
        ));
      }
    }
    final outcome = ExtractionOutcome(
      fields: fields,
      ruleIds: {for (final e in used.entries) e.key: e.value.ruleId},
      validations: results,
      missingFields: [
        for (final f in requiredFields)
          if (!fields.containsKey(f)) f,
      ],
    );
    final failed = outcome.validationFailed;
    for (final r in used.values) {
      await _rules
          .saveExtractionRule(failed ? r.recordFailure() : r.recordSuccess());
    }
    return outcome;
  }
}

// ---- memory of classifications and decisions ------------------------------------------------

class ClassifierMemoryService {
  ClassifierMemoryService({
    required ClassifierMemoryStoragePort storage,
    this.threshold = 0.8,
    DateTime Function()? clock,
  })  : _storage = storage,
        _clock = clock ?? DateTime.now;

  final ClassifierMemoryStoragePort _storage;

  /// Feature similarity at which a remembered classification is reused.
  final double threshold;
  final DateTime Function() _clock;

  /// The remembered classification closest to [features] in [taxonomyId], when
  /// it is similar enough (and, among equals, the most confident); its match
  /// count is raised. Null: ask the model.
  Future<ClassifierMemory?> recall(
    String taxonomyId,
    FeatureVector features, {
    String? workspaceId,
  }) async {
    final candidates = await _storage.findSimilarMemories(taxonomyId, {
      'textFeatures': features.textFeatures,
      'numericFeatures': features.numericFeatures,
      'entityFeatures': features.entityFeatures,
      'contextFeatures': features.contextFeatures,
    });
    ClassifierMemory? best;
    var bestScore = 0.0;
    for (final m in candidates) {
      if (workspaceId != null &&
          m.workspaceId != null &&
          m.workspaceId != workspaceId) {
        continue;
      }
      final s = m.matchSimilarity(features);
      if (s < threshold) continue;
      final score = s * 1000 + m.confidence;
      if (best == null || score > bestScore) {
        best = m;
        bestScore = score;
      }
    }
    if (best == null) return null;
    final hit = best.recordMatch();
    await _storage.saveClassifierMemory(hit);
    return hit;
  }

  /// Remember a classification that was confirmed (by a person, a rule, or a
  /// model's answer a person accepted).
  Future<ClassifierMemory> remember({
    required String taxonomyId,
    required String categoryId,
    required FeatureVector features,
    required MemorySource source,
    required String policyVersion,
    double confidence = 1.0,
    String? rationale,
    List<String> evidenceRefs = const [],
    String? workspaceId,
  }) async {
    final now = _clock();
    final memory = ClassifierMemory(
      memoryId: generateId('cmem'),
      taxonomyId: taxonomyId,
      categoryId: categoryId,
      features: features,
      confidence: confidence,
      rationale: rationale,
      source: source,
      policyVersion: policyVersion,
      evidenceRefs: evidenceRefs,
      workspaceId: workspaceId,
      createdAt: now,
      lastMatchedAt: now,
    );
    await _storage.saveClassifierMemory(memory);
    return memory;
  }
}

class DisambiguationService {
  DisambiguationService({
    required DisambiguationStoragePort storage,
    this.threshold = 0.9,
    DateTime Function()? clock,
  })  : _storage = storage,
        _clock = clock ?? DateTime.now;

  final DisambiguationStoragePort _storage;

  /// Context similarity at which a past decision of the same kind applies when
  /// the context is not identical.
  final double threshold;
  final DateTime Function() _clock;

  /// A past decision that answers this question: the same kind of decision for
  /// the identical context, else the most similar context at or above the
  /// threshold. Its application count is raised. Null: ask.
  Future<DisambiguationDecision?> recall(
    DecisionType type,
    Map<String, dynamic> context, {
    String? workspaceId,
  }) async {
    final all =
        await _storage.queryDecisions(workspaceId: workspaceId, type: type);
    final hash = ContextHasher.hash(context);
    DisambiguationDecision? best;
    var bestScore = 0.0;
    for (final d in all) {
      final s =
          d.contextHash == hash ? 1.0 : d.calculateContextSimilarity(context);
      if (s >= threshold && s > bestScore) {
        best = d;
        bestScore = s;
      }
    }
    if (best == null) return null;
    final applied = best.recordApplication();
    await _storage.saveDecision(applied);
    return applied;
  }

  /// Record a decision so the same ambiguity is not asked again.
  Future<DisambiguationDecision> record(
    DecisionType type,
    Map<String, dynamic> context,
    Map<String, dynamic> choice, {
    String? rationale,
    String? workspaceId,
  }) async {
    final now = _clock();
    final d = DisambiguationDecision(
      decisionId: generateId('dis'),
      decisionType: type,
      contextHash: ContextHasher.hash(context),
      context: context,
      choice: choice,
      rationale: rationale,
      workspaceId: workspaceId,
      createdAt: now,
      lastAppliedAt: now,
    );
    await _storage.saveDecision(d);
    return d;
  }
}

// ---- the call log -----------------------------------------------------------------------------

/// What a model call used and produced; the host fills it in from the
/// provider's response.
class LlmCallResult<T> {
  const LlmCallResult(this.value,
      {this.inputTokens = 0, this.outputTokens = 0, this.cost = 0.0});

  final T value;
  final int inputTokens, outputTokens;
  final double cost;
}

class LlmCallLogger {
  LlmCallLogger({
    required LlmCallLogStoragePort storage,
    DateTime Function()? clock,
  })  : _storage = storage,
        _clock = clock ?? DateTime.now;

  final LlmCallLogStoragePort _storage;
  final DateTime Function() _clock;

  Future<LLMCallLog> log({
    required String purpose,
    required String model,
    int inputTokens = 0,
    int outputTokens = 0,
    double cost = 0.0,
    bool wasNecessary = true,
    String? alternativeRuleId,
    Map<String, dynamic> request = const {},
    Map<String, dynamic> response = const {},
    int? latencyMs,
    bool success = true,
    String? errorMessage,
    String? workspaceId,
  }) async {
    final l = LLMCallLog(
      callId: generateId('llm'),
      purpose: purpose,
      model: model,
      inputTokens: inputTokens,
      outputTokens: outputTokens,
      cost: cost,
      wasNecessary: wasNecessary,
      alternativeRuleId: alternativeRuleId,
      request: request,
      response: response,
      latencyMs: latencyMs,
      success: success,
      errorMessage: errorMessage,
      workspaceId: workspaceId,
      createdAt: _clock(),
    );
    await _storage.saveCallLog(l);
    return l;
  }

  /// Run [call], time it, and log it, whether it succeeds or throws (a thrown
  /// error is logged as a failure and rethrown). [alternativeRuleId] names a
  /// rule that could have done the work, which marks the call unnecessary.
  Future<T> track<T>({
    required String purpose,
    required String model,
    required Future<LlmCallResult<T>> Function() call,
    String? alternativeRuleId,
    String? workspaceId,
    Map<String, dynamic> request = const {},
  }) async {
    final started = _clock();
    try {
      final r = await call();
      await log(
        purpose: purpose,
        model: model,
        inputTokens: r.inputTokens,
        outputTokens: r.outputTokens,
        cost: r.cost,
        wasNecessary: alternativeRuleId == null,
        alternativeRuleId: alternativeRuleId,
        request: request,
        latencyMs: _clock().difference(started).inMilliseconds,
        workspaceId: workspaceId,
      );
      return r.value;
    } catch (e) {
      await log(
        purpose: purpose,
        model: model,
        wasNecessary: alternativeRuleId == null,
        alternativeRuleId: alternativeRuleId,
        request: request,
        latencyMs: _clock().difference(started).inMilliseconds,
        success: false,
        errorMessage: '$e',
        workspaceId: workspaceId,
      );
      rethrow;
    }
  }

  /// The numbers over the logs of a period.
  Future<LlmCallUsage> usage({
    String? workspaceId,
    String? purpose,
    DateTime? from,
    DateTime? to,
  }) async {
    final logs = await _storage.queryCallLogs(
        workspaceId: workspaceId, purpose: purpose, from: from, to: to);
    return LlmCallUsage(
      calls: logs.length,
      inputTokens: logs.fold(0, (s, l) => s + l.inputTokens),
      outputTokens: logs.fold(0, (s, l) => s + l.outputTokens),
      totalCost: LLMCostAnalytics.totalCost(logs),
      costByPurpose: LLMCostAnalytics.costByPurpose(logs),
      unnecessaryCalls: LLMCostAnalytics.unnecessaryCallCount(logs),
      unnecessaryCost: LLMCostAnalytics.unnecessaryCallCost(logs),
      averageLatencyMs: LLMCostAnalytics.averageLatency(logs),
      successRate: LLMCostAnalytics.successRate(logs),
    );
  }
}

class LlmCallUsage {
  const LlmCallUsage({
    required this.calls,
    required this.inputTokens,
    required this.outputTokens,
    required this.totalCost,
    required this.costByPurpose,
    required this.unnecessaryCalls,
    required this.unnecessaryCost,
    required this.averageLatencyMs,
    required this.successRate,
  });

  final int calls, inputTokens, outputTokens, unnecessaryCalls;
  final double totalCost, unnecessaryCost, averageLatencyMs, successRate;
  final Map<String, double> costByPurpose;
}

// ---- idempotency --------------------------------------------------------------------------------

/// An operation with this key is still running.
class OperationInProgress extends StateError {
  OperationInProgress(String key)
      : super('Operation "$key" is already running');
}

/// What [IdempotencyService.execute] returned.
class IdempotentResult {
  const IdempotentResult(this.response, {required this.replayed});

  /// The operation's response (the stored one when [replayed]).
  final Map<String, dynamic> response;

  /// True when the key had already completed and nothing was run.
  final bool replayed;
}

class IdempotencyService {
  IdempotencyService({
    required IdempotencyStoragePort storage,
    this.defaultTtl = const Duration(hours: 24),
    DateTime Function()? clock,
  })  : _storage = storage,
        _clock = clock ?? DateTime.now;

  final IdempotencyStoragePort _storage;
  final Duration defaultTtl;
  final DateTime Function() _clock;
  final Map<String, Future<void>> _locks = {};

  /// Run [body] once for [key]. The first call claims the key (`pending`), runs
  /// the body and stores its response (`completed`); a later call returns the
  /// stored response without running it. A call while the first still runs
  /// throws [OperationInProgress]. A failed run frees the key for another try
  /// (the record is kept as `failed`). A key past its time to live starts over.
  Future<IdempotentResult> execute(
    String key,
    String operationType,
    Future<Map<String, dynamic>> Function() body, {
    Duration? ttl,
  }) async {
    final claim = await _claim(key, operationType, ttl ?? defaultTtl);
    if (claim != null) return claim;
    try {
      final response = await body();
      final r = (await _storage.getRecord(key))!;
      await _storage.saveRecord(r
          .complete()
          .copyWith(metadata: {...?r.metadata, 'response': response}));
      return IdempotentResult(response, replayed: false);
    } catch (_) {
      final r = await _storage.getRecord(key);
      if (r != null) await _storage.saveRecord(r.fail());
      rethrow;
    }
  }

  /// Claim the key, or return the stored result when it already completed.
  Future<IdempotentResult?> _claim(
      String key, String operationType, Duration ttl) async {
    while (_locks.containsKey(key)) {
      await _locks[key];
    }
    final done = Completer<void>();
    _locks[key] = done.future;
    try {
      final now = _clock();
      final existing = await _storage.getRecord(key);
      if (existing != null &&
          (existing.expiresAt == null || existing.expiresAt!.isAfter(now))) {
        if (existing.status == IdempotencyStatus.completed) {
          return IdempotentResult(
              Map<String, dynamic>.from(
                  (existing.metadata?['response'] as Map?) ?? const {}),
              replayed: true);
        }
        if (existing.status == IdempotencyStatus.pending) {
          throw OperationInProgress(key);
        }
      }
      await _storage.saveRecord(IdempotencyRecord(
        key: key,
        createdAt: now,
        expiresAt: now.add(ttl),
        operationType: operationType,
      ));
      return null;
    } finally {
      _locks.remove(key);
      done.complete();
    }
  }

  /// Delete records past their time to live. Returns how many.
  Future<int> purgeExpired() async {
    final keys = await _storage.expiredKeys(_clock());
    for (final k in keys) {
      await _storage.deleteRecord(k);
    }
    return keys.length;
  }
}
