/// Storage for the records that keep model calls down: the call log,
/// remembered disambiguation decisions and idempotency records.
library;

import '../domain/entities/disambiguation_decision.dart';
import '../domain/entities/idempotency_record.dart';
import '../domain/entities/llm_call_log.dart';

abstract class LlmCallLogStoragePort {
  Future<void> saveCallLog(LLMCallLog log);
  Future<LLMCallLog?> getCallLog(String callId);

  /// Logs matching every given filter, oldest first.
  Future<List<LLMCallLog>> queryCallLogs({
    String? workspaceId,
    String? purpose,
    DateTime? from,
    DateTime? to,
  });
}

abstract class DisambiguationStoragePort {
  Future<void> saveDecision(DisambiguationDecision decision);
  Future<DisambiguationDecision?> getDecision(String decisionId);
  Future<List<DisambiguationDecision>> queryDecisions({
    String? workspaceId,
    DecisionType? type,
    String? contextHash,
  });
}

abstract class IdempotencyStoragePort {
  Future<void> saveRecord(IdempotencyRecord record);
  Future<IdempotencyRecord?> getRecord(String key);
  Future<void> deleteRecord(String key);

  /// Keys of records whose `expiresAt` is at or before [now].
  Future<List<String>> expiredKeys(DateTime now);
}

class InMemoryLlmCallLogStorage implements LlmCallLogStoragePort {
  final Map<String, LLMCallLog> _logs = {};

  @override
  Future<void> saveCallLog(LLMCallLog log) async => _logs[log.callId] = log;

  @override
  Future<LLMCallLog?> getCallLog(String callId) async => _logs[callId];

  @override
  Future<List<LLMCallLog>> queryCallLogs({
    String? workspaceId,
    String? purpose,
    DateTime? from,
    DateTime? to,
  }) async =>
      [
        for (final l in _logs.values)
          if ((workspaceId == null || l.workspaceId == workspaceId) &&
              (purpose == null || l.purpose == purpose) &&
              (from == null || !l.createdAt.isBefore(from)) &&
              (to == null || l.createdAt.isBefore(to)))
            l,
      ]..sort((a, b) => a.createdAt.compareTo(b.createdAt));
}

class InMemoryDisambiguationStorage implements DisambiguationStoragePort {
  final Map<String, DisambiguationDecision> _decisions = {};

  @override
  Future<void> saveDecision(DisambiguationDecision decision) async =>
      _decisions[decision.decisionId] = decision;

  @override
  Future<DisambiguationDecision?> getDecision(String decisionId) async =>
      _decisions[decisionId];

  @override
  Future<List<DisambiguationDecision>> queryDecisions({
    String? workspaceId,
    DecisionType? type,
    String? contextHash,
  }) async =>
      [
        for (final d in _decisions.values)
          if ((workspaceId == null || d.workspaceId == workspaceId) &&
              (type == null || d.decisionType == type) &&
              (contextHash == null || d.contextHash == contextHash))
            d,
      ]..sort((a, b) => a.createdAt.compareTo(b.createdAt));
}

class InMemoryIdempotencyStorage implements IdempotencyStoragePort {
  final Map<String, IdempotencyRecord> _records = {};

  @override
  Future<void> saveRecord(IdempotencyRecord record) async =>
      _records[record.key] = record;

  @override
  Future<IdempotencyRecord?> getRecord(String key) async => _records[key];

  @override
  Future<void> deleteRecord(String key) async {
    _records.remove(key);
  }

  @override
  Future<List<String>> expiredKeys(DateTime now) async => [
        for (final r in _records.values)
          if (r.expiresAt != null && !r.expiresAt!.isAfter(now)) r.key,
      ];
}
