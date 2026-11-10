// The types a host persists in its own edge and profile stores read back what
// they wrote.

import 'dart:convert';

import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:test/test.dart';

void main() {
  final t0 = DateTime.utc(2026, 6, 1, 12);

  test('an unresolved edge survives JSON', () {
    final e = UnresolvedEdge(
        id: 'u1',
        workspaceId: 'w',
        type: EdgeType.supports,
        sourceId: 'a',
        targetId: 'b',
        confidence: 0.4,
        reason: UnresolvedReason.needsUserInput,
        createdAt: t0,
        detail: 'why',
        metadata: const {'k': 1});
    final back = UnresolvedEdge.fromJson(
        jsonDecode(jsonEncode(e.toJson())) as Map<String, dynamic>);
    expect(back.id, 'u1');
    expect(back.type, EdgeType.supports);
    expect(back.reason, UnresolvedReason.needsUserInput);
    expect(back.confidence, 0.4);
    expect(back.createdAt, t0);
    expect(back.detail, 'why');
    expect(back.metadata, {'k': 1});
    final bare = UnresolvedEdge(
        id: 'u2',
        workspaceId: 'w',
        type: EdgeType.relatesTo,
        sourceId: 'a',
        targetId: 'b',
        confidence: 1,
        reason: UnresolvedReason.lowConfidence,
        createdAt: t0);
    final json = bare.toJson();
    expect(json.containsKey('detail'), isFalse);
    expect(json.containsKey('metadata'), isFalse);
    expect(UnresolvedEdge.fromJson(json).metadata, isEmpty);
  });

  test(
      'a profile application record survives JSON, with and without an outcome',
      () {
    final r = ProfileApplicationRecord(
        recordId: 'r1',
        profileId: 'p',
        profileVersion: '1',
        contextId: 'c',
        appliedAt: t0,
        decision: 'go',
        skillId: 's',
        metrics: const {'risk': 0.5},
        aggregatedScore: 0.7);
    final plain = ProfileApplicationRecord.fromJson(
        jsonDecode(jsonEncode(r.toJson())) as Map<String, dynamic>);
    expect(plain.metrics, {'risk': 0.5});
    expect(plain.skillId, 's');
    expect(plain.outcome, isNull);
    final done = r.withOutcome(ProfileOutcome(
        type: ProfileOutcomeType.effective,
        recordedAt: t0,
        feedback: 'good',
        effectivenessScore: 0.9));
    final back = ProfileApplicationRecord.fromJson(
        jsonDecode(jsonEncode(done.toJson())) as Map<String, dynamic>);
    expect(back.outcome!.type, ProfileOutcomeType.effective);
    expect(back.outcome!.feedback, 'good');
    expect(back.outcome!.effectivenessScore, 0.9);
    expect(back.outcome!.recordedAt, t0);
    final bareOutcome = ProfileOutcome.fromJson(
        ProfileOutcome(type: ProfileOutcomeType.accepted, recordedAt: t0)
            .toJson());
    expect(bareOutcome.feedback, isNull);
    expect(
        ProfileApplicationRecord.fromJson({
          'recordId': 'x',
          'profileId': 'p',
          'profileVersion': '1',
          'contextId': 'c',
          'appliedAt': t0.toIso8601String(),
          'decision': 'd',
        }).aggregatedScore,
        0);
  });
}
