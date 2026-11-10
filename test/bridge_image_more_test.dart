// Feedback on facts that do not exist, pattern staleness by use and by thin
// support, and images that are read from base64.

import 'dart:convert';

import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:test/test.dart';

void main() {
  final t0 = DateTime.utc(2026, 6, 1, 12);

  test('feedback about facts that are gone is skipped', () async {
    final c = InMemoryStorageContainer();
    final fb = SkillSummaryFeedback(
      facts: c.facts,
      summaries: c.context,
      refresh: SummaryRefreshService(
          storage: c.context,
          context: ContextService(storage: c.context, factStorage: c.facts),
          clock: () => t0),
      clock: () => t0,
    );
    final r = await fb.process('w1', [
      const FactConfirmation('gone', 1.0),
      const RelevanceAdjustment('gone', 0.5, RelevanceReason.highUsage),
    ]);
    expect(r.skipped, 2);
  });

  test('a pattern unused for long, or with few supporting facts, is flagged',
      () {
    final p = Pattern(
        patternId: 'p',
        workspaceId: 'w1',
        name: 'n',
        description: 'd',
        status: PatternStatus.confirmed,
        confidence: 0.9,
        supportingFactIds: const ['f1'],
        lastObservedAt: t0,
        createdAt: t0,
        updatedAt: t0);
    final out = assessPatternStaleness(p, t0.add(const Duration(days: 1)),
        health: PatternHealthContext(
            lastUsedAt: t0.subtract(const Duration(days: 100))));
    expect(out.map((i) => i.detail),
        containsAll([contains('not used'), contains('only 1 supporting')]));
  });

  test('images: gif, data URIs, and jpegs with odd segments', () {
    final gif =
        base64.encode([0x47, 0x49, 0x46, 0x38, 0x39, 0x61, 3, 0, 4, 0, 0, 0]);
    final g = imageFactsOf(gif)!;
    expect([g.format, g.width, g.height], ['gif', 3, 4]);
    expect(imageFactsOf('data:image/gif;base64,$gif')!.format, 'gif');
    expect(imageFactsOf('not an image at all!!'), isNull);
    // A jpeg that never reaches a frame header: junk byte, restart marker, then padding.
    final noFrame = base64.encode([
      0xFF,
      0xD8,
      0x00,
      0xFF,
      0xD0,
      0xFF,
      0xD8,
      0xFF,
      0x01,
      0,
      0,
      0,
      0,
      0,
      0,
      0,
      0,
      0
    ]);
    final j = imageFactsOf(noFrame)!;
    expect(j.format, 'jpeg');
    expect(j.width, isNull);
  });
}
