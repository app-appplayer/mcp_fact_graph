// Summary refresh strategies (spec 09 §5) and the context cost targets of the
// requirements (NFR-7): at least 60% fewer tokens than the full history, a
// bundle under 500 ms, an incremental refresh of 100 new facts under 1 s.

import 'package:mcp_bundle/mcp_bundle.dart'
    show LlmPort, LlmRequest, LlmResponse;
import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:mcp_fact_graph/src/ports/storage_port.dart' show FactQuery;
import 'package:test/test.dart';

class _FakeLlm implements LlmPort {
  final prompts = <String>[];
  @override
  Future<LlmResponse> complete(LlmRequest request) async {
    prompts.add(request.prompt ?? '');
    return LlmResponse(content: 'summary #${prompts.length}');
  }

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

void main() {
  final t0 = DateTime.utc(2026, 6, 1, 12);
  late InMemoryStorageContainer host;
  late FactGraphRuntime rt;
  late _FakeLlm llm;
  late ManualClock clock;

  Future<void> fact(String id, String summary,
          {DateTime? at, String? sup, List<String> ent = const ['e1']}) =>
      host.facts.saveFact(Fact(
          factId: id,
          workspaceId: 'w1',
          factType: 'note',
          summary: summary,
          occurredAt: at ?? t0,
          candidateId: 'c',
          entityRefs: ent,
          supersedes: sup,
          createdAt: at ?? clock.now()));

  setUp(() {
    host = InMemoryStorageContainer();
    llm = _FakeLlm();
    clock = ManualClock(t0);
    rt = FactGraphRuntime.fromStorages(host,
        defaultWorkspaceId: 'w1', clock: clock, llm: llm);
  });

  Future<SummaryNode> baseline(int n) async {
    for (var i = 0; i < n; i++) {
      await fact('f$i', 'old fact number $i');
    }
    clock.advance(const Duration(hours: 1));
    return rt.contextService.createSummary(
        workspaceId: 'w1',
        factIds: [for (var i = 0; i < n; i++) 'f$i'],
        scope: const SummaryScope(scopeType: 'entity', entityId: 'e1'));
  }

  test(
      'a small change is added to the old text (incremental); only the new facts are sent',
      () async {
    final s = await baseline(20);
    clock.advance(const Duration(hours: 1));
    await fact('new1', 'a brand new fact');
    llm.prompts.clear();
    final (fresh, strategy) =
        await rt.summaryRefreshService!.refreshNow(s.summaryId);
    expect(strategy, RefreshStrategy.incremental);
    expect(fresh.status, SummaryStatus.active);
    expect(llm.prompts.single,
        allOf(contains('summary #1'), contains('a brand new fact')));
    expect(
        llm.prompts.single,
        isNot(
            contains('old fact number 3'))); // the old facts are not sent again
    expect(fresh.coversFactIds, contains('new1'));
    expect(fresh.coversFactIds, hasLength(21));
  });

  test(
      'a large change, a correction or a withdrawn fact rebuilds it (full); no change extends it',
      () async {
    var s = await baseline(10);
    clock.advance(const Duration(hours: 1));
    await fact('a', 'x1');
    await fact('b', 'x2');
    llm.prompts.clear();
    var (fresh, strategy) =
        await rt.summaryRefreshService!.refreshNow(s.summaryId);
    expect(strategy, RefreshStrategy.full); // 2 of 10 is 20%
    expect(llm.prompts.single,
        contains('old fact number 3')); // all facts are sent again

    s = fresh;
    clock.advance(const Duration(hours: 1));
    await fact('fix', 'corrected', sup: 'f0');
    llm.prompts.clear();
    (fresh, strategy) = await rt.summaryRefreshService!.refreshNow(s.summaryId);
    expect(strategy, RefreshStrategy.full); // it contradicts a covered fact

    s = fresh;
    clock.advance(const Duration(hours: 1));
    llm.prompts.clear();
    final text = s.summaryText;
    (fresh, strategy) = await rt.summaryRefreshService!.refreshNow(s.summaryId);
    expect(strategy, RefreshStrategy.extend); // nothing changed: the text stays
    expect(fresh.summaryText, text);
    expect(llm.prompts, isEmpty);
  });

  test('summary.refresh goes through the lifecycle and reports the strategy',
      () async {
    final s = await baseline(10);
    clock.advance(const Duration(hours: 1));
    await fact('n', 'one more');
    final kit =
        FactGraphToolkit(rt, defaultWorkspaceId: 'w1', clock: clock.now);
    final r = await kit.call(
        'factgraph.summary.refresh', {'summaryId': s.summaryId, 'force': true});
    expect(r['ok'], true, reason: '$r');
    expect(r['refreshed'].single['strategy'], 'incremental');
    expect(r['refreshed'].single['newStatus'], 'active');
    expect(r['refreshed'].single['summaryId'],
        s.summaryId); // the same summary, refreshed
  });

  test(
      'NFR-7: the bundle is at least 60% smaller than the history and built in under 500 ms',
      () async {
    for (var i = 0; i < 300; i++) {
      await fact(
          'h$i',
          i % 30 == 0
              ? 'quarterly budget review meeting $i'
              : 'routine note about topic ${i % 17} number $i',
          ent: ['e${i % 7}']);
    }
    final all = await host.facts.queryFacts(FactQuery(workspaceId: 'w1'));
    final full = all.fold<int>(
        0,
        (s, f) =>
            s + ContextBuilder.estimateTokens('${f.factType}: ${f.summary}'));
    final sw = Stopwatch()..start();
    final b = await rt.contextService.buildContext(
        workspaceId: 'w1', query: 'quarterly budget review', tokenBudget: 4096);
    sw.stop();
    expect(sw.elapsedMilliseconds, lessThan(500));
    expect(b.facts, isNotEmpty);
    expect(1 - b.tokenEstimate / full, greaterThanOrEqualTo(0.6),
        reason: '${b.tokenEstimate} of $full');
  });

  test('NFR-7: an incremental refresh with 100 new facts takes under a second',
      () async {
    final s = await baseline(600);
    clock.advance(const Duration(hours: 1));
    for (var i = 0; i < 100; i++) {
      await fact('n$i', 'new fact $i');
    }
    final sw = Stopwatch()..start();
    final (_, strategy) =
        await rt.summaryRefreshService!.refreshNow(s.summaryId);
    sw.stop();
    expect(strategy, RefreshStrategy.incremental); // 100 of 600 is under 20%
    expect(sw.elapsedMilliseconds, lessThan(1000));
  });
}
