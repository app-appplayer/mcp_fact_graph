// Fragment extraction by rules, without a model (FR-3), and candidates from
// the fragments (FR-4).

import 'dart:convert';

import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:test/test.dart';

void main() {
  main2();
  final t0 = DateTime.utc(2026, 6, 1, 12);
  Evidence ev(String content) => Evidence(
      evidenceId: 'e1',
      workspaceId: 'w1',
      sourceType: EvidenceSourceType.text,
      content: content,
      contentHash: 'h',
      source: const SourceInfo(name: 's'),
      createdAt: t0,
      ingestedAt: t0);
  final ex = RuleFragmentExtractor(ids: SequentialIdPort());

  Future<List<Fragment>> run(String c) =>
      ex.extract(ev(c), const ExtractionConfig());

  test('ISO date, currency amount and vendor', () async {
    final f = (await run('Lunch ₩12,000 at Cafe Nero on 2026-05-30.')).single;
    expect(f.fields['date'], '2026-05-30');
    expect(f.fields['amount'], 12000);
    expect(f.fields['currency'], 'KRW');
    expect(f.fields['merchant'], 'Cafe Nero');
    expect(f.extractor, ExtractorType.rule);
    expect(f.status, FragmentStatus.confirmed);
    expect(f.confidence, inInclusiveRange(0.5, 0.9));
    expect(f.metadata['fieldConfidence']['date'], 0.9);
  });

  test(
      'written dates in English and Korean, times, and the start of an appointment',
      () async {
    var f = (await run('Meeting on May 30, 2026 at 3:30 pm.')).single;
    expect(f.fields['date'], '2026-05-30');
    expect(f.fields['time'], '15:30');
    expect(f.fields['startAt'], '2026-05-30T15:30:00');
    f = (await run('6월 3일 오후 2시 회의')).single;
    expect(f.fields['date'], '2026-06-03'); // the year of the evidence
    expect(f.fields['time'], '14:00');
    f = (await run('2026년 12월 25일 오전 9시 30분')).single;
    expect(f.fields['startAt'], '2026-12-25T09:30:00');
    expect(
        f.confidence, lessThan(0.9)); // a written date is less certain than ISO
  });

  test('amounts: Korean won, dollars; quantities with and without a label',
      () async {
    expect((await run('커피 4,500원')).single.fields['amount'], 4500);
    final usd = (await run('Paid \$19.99 for the book')).single;
    expect(usd.fields['amount'], 19.99);
    expect(usd.fields['currency'], 'USD');
    final q = (await run('Order: qty 12 of SKU-9')).single;
    expect(q.fields['qty'], 12);
    expect((await run('3 boxes arrived')).single.fields['unit'], 'boxes');
  });

  test('every sentence with something in it is a fragment; the rest is skipped',
      () async {
    final f = await run(
        'Hello there.\nRent paid 2026-06-01 for 900 USD.\nNothing to see.\nTaxi 8000원 on 6월 2일');
    expect(f, hasLength(2));
    expect(f.map((x) => x.fields['amount']), [900, 8000]);
    expect(await run('just words and no figures'), isEmpty);
  });

  test(
      'candidates from fragments: made at the minimum, joined when alike, never across types',
      () async {
    final host = InMemoryStorageContainer();
    final rt = FactGraphRuntime.fromStorages(host, defaultWorkspaceId: 'w1');
    final kit = FactGraphToolkit(rt, defaultWorkspaceId: 'w1');
    final e1 = await kit.call('factgraph.evidence.add', {
      'sourceType': 'text',
      'content':
          'Lunch ₩12,000 at Cafe Nero on 2026-05-30. Dentist visit on 2026-06-05 at 10:00.'
    });
    final x = await kit
        .call('factgraph.fragment.extract', {'evidenceId': e1['evidenceId']});
    expect(x['count'], 2);
    final cands = [
      for (final id in x['metadata']['candidateIds'])
        (await host.candidates.getCandidate(id as String))!
    ];
    expect(cands.map((c) => c.objectType).toSet(),
        {'expense', 'appointment'}); // two types, two candidates
    // the same expense again is joined, not duplicated
    final e2 = await kit.call('factgraph.evidence.add', {
      'sourceType': 'message',
      'content': 'Lunch ₩12,000 at Cafe Nero on 2026-05-30.'
    });
    final y = await kit
        .call('factgraph.fragment.extract', {'evidenceId': e2['evidenceId']});
    expect(y['metadata']['candidateIds'], hasLength(1));
    final all = await host.candidates
        .queryCandidates(CandidateQuery(workspaceId: 'w1'));
    expect(all.where((c) => c.objectType == 'expense'), hasLength(1));
    expect(all.firstWhere((c) => c.objectType == 'expense').fragmentIds,
        hasLength(2));
    // below the minimum: a date alone makes no candidate
    final e3 = await kit.call('factgraph.evidence.add',
        {'sourceType': 'text', 'content': 'See you on 2026-07-01.'});
    final z = await kit
        .call('factgraph.fragment.extract', {'evidenceId': e3['evidenceId']});
    expect(z['metadata']['candidateIds'], isEmpty);
    // evidence.add with fragments given proposes the candidate too
    final e4 = await kit.call('factgraph.evidence.add', {
      'sourceType': 'text',
      'content': 'receipt',
      'extractedFragments': [
        {
          'fields': {'date': '2026-06-09', 'amount': 700}
        }
      ]
    });
    expect(e4['candidateId'], isNotNull);
  });
}

void main2() {
  test('an image is saved with its format and size; author and tags ride along',
      () async {
    final rt = FactGraphRuntime.inMemory(defaultWorkspaceId: 'w1');
    final kit = FactGraphToolkit(rt, defaultWorkspaceId: 'w1');
    // a 3x2 PNG header
    final png = base64.encode([
      0x89,
      0x50,
      0x4E,
      0x47,
      0x0D,
      0x0A,
      0x1A,
      0x0A,
      0,
      0,
      0,
      13,
      0x49,
      0x48,
      0x44,
      0x52,
      0,
      0,
      0,
      3,
      0,
      0,
      0,
      2,
      8,
      2,
      0,
      0,
      0,
    ]);
    final r = await kit.call('factgraph.evidence.add', {
      'sourceType': 'image',
      'content': png,
      'metadata': {
        'author': 'kim',
        'tags': ['receipt']
      }
    });
    expect(r['ok'], true, reason: '$r');
    final e =
        (await rt.evidenceService.getEvidence(r['evidenceId'] as String))!;
    expect(e.author, 'kim');
    expect(e.metadata['image'],
        {'format': 'png', 'width': 3, 'height': 2, 'hasExif': false});
    expect(e.metadata['tags'], ['receipt']);
    expect(imageFactsOf('not an image'), isNull);
    final jpeg = base64.encode([
      0xFF,
      0xD8,
      0xFF,
      0xE1,
      0,
      8,
      0x45,
      0x78,
      0x69,
      0x66,
      0,
      0,
      0xFF,
      0xC0,
      0,
      11,
      8,
      0,
      20,
      0,
      30,
      1,
      1,
      0,
      0
    ]);
    expect(imageFactsOf(jpeg)!.toJson(),
        {'format': 'jpeg', 'width': 30, 'height': 20, 'hasExif': true});
  });
}
