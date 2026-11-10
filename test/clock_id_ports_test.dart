// ClockPort / IdPort: the runtime's records follow the clock and ids it is given.

import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:test/test.dart';

void main() {
  test('a fixed clock and sequential ids make the same records twice',
      () async {
    Future<List<String>> run() async {
      final clock = ManualClock(DateTime.utc(2026, 6, 1, 9));
      final rt = FactGraphRuntime.inMemory(
          defaultWorkspaceId: 'w1', clock: clock, ids: SequentialIdPort());
      final ev = await rt.evidenceService.ingestEvidence(IngestionInput(
          workspaceId: 'w1',
          sourceId: 's',
          sourceType: EvidenceSourceType.text,
          content: 'hello'));
      clock.advance(const Duration(hours: 1));
      final cand = await rt.factGraphService.createCandidate(
          workspaceId: 'w1',
          objectType: 'action_item',
          fragments: [
            Fragment(
                fragmentId: 'fr',
                workspaceId: 'w1',
                evidenceId: ev.evidenceId,
                confidence: 0.9,
                fields: const {'description': 'call'},
                createdAt: clock.now())
          ]);
      clock.advance(const Duration(hours: 1));
      final done = await rt.factGraphService.confirmCandidate(cand.candidateId);
      final fact = (await rt.factGraphService.getFact(done.factId!))!;
      final skill = await rt.skillOpsService
          .registerPattern(workspaceId: 'w1', name: 'p', description: 'd');
      return [
        ev.evidenceId,
        ev.createdAt.toIso8601String(),
        cand.candidateId,
        cand.createdAt.toIso8601String(),
        fact.factId,
        fact.occurredAt.toIso8601String(),
        skill.patternId
      ];
    }

    final a = await run();
    final b = await run();
    expect(a, b);
    expect(a[0], 'ev_1');
    expect(a[1], '2026-06-01T09:00:00.000Z');
    expect(a[3], '2026-06-01T10:00:00.000Z');
    expect(a[5], '2026-06-01T11:00:00.000Z');
  });

  test('ids are distinct by default', () {
    const ids = ProcessIdPort();
    expect({for (var i = 0; i < 100; i++) ids.generate('x')}.length, 100);
  });
}
