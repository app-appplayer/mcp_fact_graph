// Operations on records that do not exist refuse with an argument error.

import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:test/test.dart';

void main() {
  final t0 = DateTime.utc(2026, 6, 1, 12);
  late FactGraphRuntime rt;

  setUp(() {
    rt = FactGraphRuntime.fromStorages(InMemoryStorageContainer(),
        defaultWorkspaceId: 'w1', clock: ManualClock(t0));
  });

  Future<void> missing(Future<Object?> Function() call) =>
      expectLater(call(), throwsArgumentError);

  test('skill operations', () async {
    final ops = rt.skillOpsService;
    await missing(() => ops.deprecatePattern('nope', reason: 'r'));
    final signal = ClaimSignal(
        signalId: 's',
        claimId: 'c',
        type: ClaimSignalType.positive,
        timestamp: t0,
        context: ValidationContext(
            validationId: 'v',
            queryType: 'q',
            validatedAt: t0,
            policyVersion: '1'),
        features: const ClaimFeatures(
            claimType: 'fact', domain: 'd', structuralPattern: 'p'),
        createdAt: t0);
    await missing(() => ops.applyClaimSignal('nope', signal));
    await missing(() => ops.transitionPattern('nope', 'x'));
    await missing(() => ops.transitionSkill('nope', 'x'));
    await missing(() => ops.transitionEvaluationRun('nope', 'x'));
    await missing(() => ops.testSkill(skillId: 'nope', input: {}));
    await missing(() => ops.executeSkill(skillId: 'nope', input: {}));
  });

  test('context, clusters, runs, evidence, edges', () async {
    await missing(() => rt.contextService.transitionClaim('nope', 'x'));
    await missing(() => rt.factClusterService!.split('nope', 'f'));
    await missing(() => rt.automationService!.complete('nope'));
    await missing(() => rt.evidenceService.addFragment('nope', {}));
    await missing(() => rt.evidenceService.transitionEvidence('nope', 'x'));
    await missing(() => rt.edgeTriggerService!.decide('nope', accept: true));
  });
}
