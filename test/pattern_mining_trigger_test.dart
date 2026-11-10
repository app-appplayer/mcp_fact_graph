import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:test/test.dart';

void main() {
  final t0 = DateTime.utc(2026, 6, 1, 12);
  test(
      'mining is due daily, after 100 new facts, or after 50 new classifications',
      () async {
    final host = InMemoryStorageContainer();
    final clock = ManualClock(t0);
    final trig = PatternMiningTrigger(
        facts: host.facts,
        classifications: host.classifications,
        clock: clock.now);
    expect(await trig.due('w1'), 'scheduled'); // never mined
    trig.markMined('w1');
    expect(await trig.due('w1'), isNull);
    clock.advance(const Duration(hours: 2));
    for (var i = 0; i < 99; i++) {
      await host.facts.saveFact(Fact(
          factId: 'f$i',
          workspaceId: 'w1',
          factType: 'n',
          summary: 's',
          occurredAt: clock.now(),
          candidateId: 'c',
          createdAt: clock.now()));
    }
    expect(await trig.due('w1'), isNull);
    await host.facts.saveFact(Fact(
        factId: 'f99',
        workspaceId: 'w1',
        factType: 'n',
        summary: 's',
        occurredAt: clock.now(),
        candidateId: 'c',
        createdAt: clock.now()));
    expect(await trig.due('w1'), 'factThreshold');
    var ran = 0;
    expect(await trig.runIfDue('w1', () async => ran++), 'factThreshold');
    expect(ran, 1);
    expect(await trig.runIfDue('w1', () async => ran++), isNull);
    clock.advance(const Duration(days: 1));
    expect(await trig.due('w1'), 'scheduled');
    trig.markMined('w1');
    for (var i = 0; i < 50; i++) {
      await host.classifications.saveClassification(Classification(
          classificationId: 'c$i',
          targetType: 'fact',
          targetId: 'f$i',
          taxonomyId: 't',
          categoryId: 'x',
          policyVersion: '1',
          createdAt: clock.now().add(const Duration(minutes: 1))));
    }
    expect(await trig.due('w1'), 'classificationThreshold');
  });
}
