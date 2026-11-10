// Reports (FR-VIEW-002): figures only from views, deterministic rendering,
// reuse by inputs, reproduction, retention.

import 'dart:convert';

import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:test/test.dart';

void main() {
  late InMemoryStorageContainer c;
  late ReportService svc;
  late DateTime now;
  final jun = ViewPeriod(
      start: DateTime.utc(2026, 6, 1), end: DateTime.utc(2026, 7, 1));

  View view(String id,
          {String type = 'expense_summary',
          String scope = 'all',
          Map<String, dynamic> metrics = const {'total': 1200, 'count': 3},
          Map<String, dynamic> dimensions = const {'food': 800, 'taxi': 400},
          DateTime? computedAt,
          ViewPeriod? period}) =>
      View(
        viewId: id,
        workspaceId: 'w1',
        viewType: type,
        title: 'June expenses',
        period: period ?? jun,
        scope: scope,
        metrics: metrics,
        dimensions: dimensions,
        computedAt: computedAt ?? DateTime.utc(2026, 6, 30),
        asOf: computedAt ?? DateTime.utc(2026, 6, 30),
      );

  Future<ReportResult> make({
    String format = 'markdown',
    DateTime? asOf,
    Map<String, dynamic> options = const {},
    Duration? retention,
    String? scope,
  }) =>
      svc.materialize(
        workspaceId: 'w1',
        requestType: 'expense_summary',
        period: jun,
        scope: scope,
        format: format,
        asOf: asOf ?? DateTime.utc(2026, 7, 2),
        policyVersion: '1.0.0',
        options: options,
        retention: retention,
      );

  setUp(() {
    c = InMemoryStorageContainer();
    now = DateTime.utc(2026, 7, 2, 9);
    svc =
        ReportService(views: c.views, artifacts: c.artifacts, clock: () => now);
  });

  group('rendering', () {
    test('markdown carries the view figures, sorted, with the inputs used',
        () async {
      await c.views.saveView(view('v1'));
      final r = await make();
      expect(r.content, contains('# expense_summary report'));
      expect(r.content, contains('- Policy: 1.0.0'));
      expect(r.content, contains('| total | 1200 |'));
      expect(r.content.indexOf('| count |'),
          lessThan(r.content.indexOf('| total |')));
      expect(r.content, contains('| food | 800 |'));
      expect(r.artifact.type, ArtifactType.report);
      expect(r.artifact.format, 'markdown');
      expect(r.artifact.sizeBytes, utf8.encode(r.content).length);
      expect(r.reproducibility['inputViewIds'], ['v1']);
      expect(r.reproducibility['policyVersion'], '1.0.0');
      expect(r.reproducibility['queryHash'], isNotEmpty);
    });

    test('json, csv and html', () async {
      await c.views
          .saveView(view('v1', dimensions: const {'a|b': 'x,"y"', 'z': '<b>'}));
      final json = jsonDecode((await make(format: 'json')).content) as Map;
      expect(json['views'][0]['metrics']['total'], 1200);
      final csv = (await make(format: 'csv')).content;
      expect(csv.split('\n').first, 'view,section,key,value');
      expect(csv, contains('v1,metric,total,1200'));
      expect(csv, contains('v1,dimension,a|b,"x,""y"""'));
      final html = (await make(format: 'html')).content;
      expect(html, contains('<td>total</td><td>1200</td>'));
      expect(html, contains('&lt;b&gt;'));
      await expectLater(make(format: 'pdf'), throwsArgumentError);
    });

    test('rendering is deterministic whatever the map order', () {
      final a = view('v', metrics: {'b': 1, 'a': 2});
      final b = view('v', metrics: {'a': 2, 'b': 1});
      String r(View v) => ReportService.render([v], 'json',
          title: 't', period: jun, asOf: DateTime.utc(2026, 7, 1));
      expect(r(a), r(b));
    });
  });

  group('view selection', () {
    test('latest view by asOf, in the period, of the type and scope', () async {
      await c.views
          .saveView(view('old', computedAt: DateTime.utc(2026, 6, 10)));
      await c.views
          .saveView(view('new', computedAt: DateTime.utc(2026, 6, 30)));
      await c.views
          .saveView(view('future', computedAt: DateTime.utc(2026, 7, 20)));
      await c.views.saveView(view('other', type: 'income_summary'));
      await c.views.saveView(view('may',
          period: ViewPeriod(
              start: DateTime.utc(2026, 5, 1), end: DateTime.utc(2026, 6, 1))));
      final r = await make();
      expect(r.artifact.context.inputViewIds, ['new']);
      final earlier = await make(asOf: DateTime.utc(2026, 6, 15));
      expect(earlier.artifact.context.inputViewIds, ['old']);
    });

    test('scope filters; no qualifying view is an error', () async {
      await c.views.saveView(view('a', scope: 'team'));
      expect((await make(scope: 'team')).artifact.context.inputViewIds, ['a']);
      await expectLater(make(scope: 'nobody'), throwsStateError);
    });
  });

  group('reuse and reproduction', () {
    test('the same request returns the same artifact', () async {
      await c.views.saveView(view('v1'));
      final first = await make();
      final second = await make();
      expect(second.reused, isTrue);
      expect(second.artifact.artifactId, first.artifact.artifactId);
      expect(second.content, first.content);
      expect(
          (await c.artifacts
                  .queryArtifacts(const ArtifactQuery(workspaceId: 'w1')))
              .length,
          1);
      // another format or other options are another artifact
      expect((await make(format: 'json')).reused, isFalse);
      expect((await make(options: {'x': 1})).reused, isFalse);
    });

    test('changed figures give a new artifact', () async {
      await c.views.saveView(view('v1'));
      final first = await make();
      await c.views.saveView(view('v1',
          metrics: const {'total': 999}, computedAt: DateTime.utc(2026, 7, 1)));
      final second = await make();
      expect(second.reused, isFalse);
      expect(second.artifact.context.queryHash,
          isNot(first.artifact.context.queryHash));
    });

    test('reproduce: identical while the sources are untouched', () async {
      await c.views.saveView(view('v1'));
      final r = await make();
      final again = await svc.reproduce(r.artifact.artifactId);
      expect(again.identical, isTrue);
      expect(again.content, r.content);
    });

    test('reproduce: a recomputed or deleted view is reported', () async {
      await c.views.saveView(view('v1'));
      final r = await make();
      await c.views.saveView(view('v1',
          metrics: const {'total': 5}, computedAt: DateTime.utc(2026, 7, 1)));
      var again = await svc.reproduce(r.artifact.artifactId);
      expect(again.identical, isFalse);
      expect(again.reason, contains('recomputed'));
      await c.views.deleteView('v1');
      again = await svc.reproduce(r.artifact.artifactId);
      expect(again.reason, contains('gone'));
      await expectLater(svc.reproduce('nope'), throwsArgumentError);
    });
  });

  group('narrative', () {
    test('a narrator adds a separate section; the figures stay the view\'s',
        () async {
      final narrated = ReportService(
        views: c.views,
        artifacts: c.artifacts,
        narrator: (views, options) async => 'Spending was mostly food.',
        clock: () => now,
      );
      await c.views.saveView(view('v1'));
      final r = await narrated.materialize(
          workspaceId: 'w1',
          requestType: 'expense_summary',
          period: jun,
          asOf: DateTime.utc(2026, 7, 2));
      expect(r.content, contains('| total | 1200 |'));
      expect(r.content, contains('## Narrative'));
      expect(r.content, contains('Spending was mostly food.'));
      expect(r.artifact.meta['narrated'], isTrue);
      // reproduction compares the figures, not the narrative
      expect(
          (await narrated.reproduce(r.artifact.artifactId)).identical, isTrue);
      final json = await narrated.materialize(
          workspaceId: 'w1',
          requestType: 'expense_summary',
          period: jun,
          format: 'json',
          asOf: DateTime.utc(2026, 7, 2));
      expect(
          jsonDecode(json.content)['narrative'], 'Spending was mostly food.');
      expect((await narrated.reproduce(json.artifact.artifactId)).identical,
          isTrue);
    });
  });

  group('retention', () {
    test('expired artifacts are deleted with their content, not reused',
        () async {
      await c.views.saveView(view('v1'));
      final r = await make(retention: const Duration(days: 1));
      expect(await svc.cleanupExpired('w1'), 0);
      now = now.add(const Duration(days: 2));
      // an expired artifact is not handed back
      final fresh = await make(retention: const Duration(days: 1));
      expect(fresh.reused, isFalse);
      expect(fresh.artifact.artifactId, isNot(r.artifact.artifactId));
      expect(await svc.cleanupExpired('w1'), 1);
      expect(await c.artifacts.getArtifact(r.artifact.artifactId), isNull);
    });
  });

  test('FactGraphRuntime exposes the service', () {
    expect(FactGraphRuntime.inMemory().reportService, isNotNull);
  });
}
