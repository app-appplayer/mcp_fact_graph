// The eighth-pass reading rules of the response gate (DDD 21 §2 items 1
// and 2): headings are not claims; ratios, month-and-day dates and ranges of
// days are read; a sentence composed from several facts is supported by them
// together; a bare number is the amount a fact states with its currency; a
// number held only in a fact's data fields confirms but never contradicts.
import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:test/test.dart';

void main() {
  final t0 = DateTime.utc(2026, 11, 1);
  late InMemoryStorageContainer c;

  Fact fact(String id, String summary,
          {Map<String, dynamic> payload = const {}, DateTime? at}) =>
      Fact(
          factId: id,
          workspaceId: 'fin',
          factType: 'fact',
          summary: summary,
          payload: payload,
          occurredAt: at ?? t0,
          candidateId: 'c',
          entityRefs: const [],
          evidenceRefs: const [],
          status: FactStatus.confirmed,
          createdAt: t0);

  // A ledger posting as the bookkeeper writes it: the words, and the rows
  // with their bare bookkeeping numbers in the payload.
  Map<String, dynamic> ledger(String group, String day, int minor) => {
        'ledger': {
          'groupId': group,
          'entries': [
            {
              'entryId': '$group-1',
              'occurredOn': day,
              'amountMinor': minor,
              'currency': 'KRW',
              'qtyMilli': 0,
            }
          ],
        },
        'occurredAt': day,
      };

  ResponseValidationService gate() => ResponseValidationService(
      facts: c.facts,
      context: c.context,
      policy: const ResponsePolicy.multilingual(),
      clock: () => DateTime.utc(2026, 11, 9));

  Future<VerifiableClaim> claimOf(String text) async =>
      (await gate().validate(workspaceId: 'fin', responseText: text))
          .extractedClaims
          .single;

  setUp(() async {
    c = InMemoryStorageContainer();
    await c.facts.saveFact(fact(
        'approval',
        'Approval recorded: the Seoul-Busan business trip of 2026-11-03 was '
            'approved by Lee.',
        payload: {'occurredAt': '2026-11-03'},
        at: DateTime.utc(2026, 11, 3)));
    await c.facts.saveFact(fact('ktx',
        '2026-11-03 · travel · KTX ticket Seoul-Busan business trip · -59800 KRW',
        payload: ledger('lg_1762660000000001_0', '2026-11-03', -59800),
        at: DateTime.utc(2026, 11, 3)));
    await c.facts.saveFact(fact('stand',
        '2026-11-04 · equipment · laptop stand · Office Depot · -48000 KRW',
        payload: ledger('lg_1762660000000002_1', '2026-11-04', -48000),
        at: DateTime.utc(2026, 11, 4)));
    await c.facts.saveFact(fact('dinner',
        '2026-11-05 · meals · team dinner · Hanwoo House · -620000 KRW',
        payload: ledger('lg_1762660000000003_2', '2026-11-05', -620000),
        at: DateTime.utc(2026, 11, 5)));
    await c.facts
        .saveFact(fact('total', 'Total expenses this week: 727,800 KRW.',
            payload: {
              'ledgerAggregate': {
                'question': 'balance',
                'result': {'KRW': -727800},
              }
            },
            at: DateTime.utc(2026, 11, 8)));
  });

  group('number kinds', () {
    test('ratios, month-and-day dates and ranges of days are read', () {
      final k = TextTerms.numbersByKind(
          'Spent 727,800 KRW (14.6%) on 11-03; 15 percent of 20퍼센트; '
          'Nov 3–4, 11월 5~6일, 11-07~11-08, 11/09~10, 2026년 12월 1-2일');
      expect(k.amounts, {'727800'});
      expect(k.ratios, {'14.6', '15', '20'});
      expect(k.dates, {
        '11-3',
        '11-3~11-4',
        '11-5~11-6',
        '11-7~11-8',
        '11-9~11-10',
        '2026-12-1~2026-12-2',
      });
      expect(k.others, isEmpty);
    });

    test('two digits that are no month and day stay bare numbers', () {
      final k = TextTerms.numbersByKind('codes 13-45 and 00-10, ratio 3-4');
      expect(k.dates, isEmpty);
      expect(k.others, {'13', '45', '0', '10', '3', '4'});
      // A full date with a time is not a month-and-day of its own.
      expect(TextTerms.numbersByKind('2026-11-03 10:30').dates, {'2026-11-3'});
    });

    test('sameDay: partial dates, and ranges that contain the day', () {
      expect(TextTerms.sameDay('11-3', '2026-11-3'), isTrue);
      expect(TextTerms.sameDay('11-4', '2026-11-3'), isFalse);
      expect(TextTerms.sameDay('11-3~11-4', '2026-11-3'), isTrue);
      expect(TextTerms.sameDay('2026-11-4', '11-3~11-4'), isTrue);
      expect(TextTerms.sameDay('11-3~11-4', '11-5'), isFalse);
      expect(TextTerms.sameDay('11-3~11-4', '11-4~11-6'), isTrue);
      expect(TextTerms.sameDay('2025-11-3', '2026-11-3'), isFalse);
      expect(TextTerms.sameDay('2026-11-3~2026-11-4', '2025-11-4'), isFalse);
    });
  });

  group('headings and labels', () {
    test('a heading line is not a claim; a labelled line is', () async {
      final v = await gate().validate(
          workspaceId: 'fin',
          responseText: '## Weekly report\n'
              '**Finance**\n'
              '**Corrections to my previous report:**\n'
              '- **Spent this week:** 727,800 KRW in total.\n'
              '_Travel_\n'
              '**Spent 727,800 KRW this week.**');
      expect(v.extractedClaims.map((k) => k.statement), [
        '- **Spent this week:** 727,800 KRW in total',
        '**Spent 727,800 KRW this week.**',
      ]);
      expect(v.extractedClaims.map((k) => k.verificationStatus),
          [ClaimStatus.supported, ClaimStatus.supported]);
      expect(v.sanitizedResponse, isNot(contains('[unverified]')));
    });
  });

  group('composed sentences and bare numbers', () {
    test('a sentence composed from several facts is supported by them',
        () async {
      final k = await claimOf(
          'The spend is the team dinner at Hanwoo House (620,000), the laptop '
          'stand (48,000), and the KTX ticket for the Seoul–Busan trip '
          '(59,800).');
      expect(k.verificationStatus, ClaimStatus.supported);
      expect(k.supportingEvidenceIds, ['ktx', 'stand', 'dinner']);
    });

    test('a composed sentence with a wrong number is not supported', () async {
      // No single fact is about the whole sentence, so the wrong dinner
      // figure is not a contradiction; the parts do not cover it, so the
      // sentence stays unverified rather than passing.
      final k = await claimOf(
          'The spend is the team dinner at Hanwoo House (630,000), the laptop '
          'stand (48,000), and the KTX ticket for the Seoul–Busan trip '
          '(59,800).');
      expect(k.verificationStatus, ClaimStatus.speculation);
      expect(k.supportingEvidenceIds, isEmpty);
    });

    test('a bare number against the amount a fact states contradicts',
        () async {
      final k = await claimOf('The team dinner at Hanwoo House was 630,000.');
      expect(k.verificationStatus, ClaimStatus.conflicting);
      expect(k.contradictingEvidenceIds, ['dinner']);
      final same =
          await claimOf('The team dinner at Hanwoo House was 620,000.');
      expect(same.verificationStatus, ClaimStatus.supported);
    });

    test('a number only a data field holds confirms but never contradicts',
        () async {
      // The ledger rows' `qtyMilli: 0`, entry suffix `1` and group id are
      // not numbers the posting says, so a bare `11-03` read as a date and
      // a `(14.6%)` ratio are not set against them.
      final trip =
          await claimOf('Seoul–Busan business trip (11-03) approved by Lee.');
      expect(trip.verificationStatus, ClaimStatus.supported);
      expect(trip.supportingEvidenceIds, ['approval', 'ktx']);
      final spent = await claimOf('Spent this week: 727,800 KRW (14.6%).');
      expect(spent.verificationStatus, ClaimStatus.supported);
      // A payload field that is a date still says when: another day
      // contradicts it (the approval's `occurredAt`).
      final other =
          await claimOf('Seoul–Busan business trip approved by Lee on 11-04.');
      expect(other.verificationStatus, ClaimStatus.conflicting);
    });

    test('the sentences in a fact\'s data fields are what it says', () async {
      // A confirmed statement: the engine's summary is the object type and
      // the words are in the `text` field. Its `at 10` contradicts `at 11`.
      await c.facts.saveFact(fact('ship', 'fact', payload: {
        'text': 'The release ships on Friday at 10.',
        'kind': 'fact',
        'entryId': 'lg_1762660000000009_0-1',
        'revision': 3,
      }));
      final k = await claimOf('The release ships on Friday at 11.');
      expect(k.verificationStatus, ClaimStatus.conflicting);
      expect(k.contradictingEvidenceIds, ['ship']);
      // The token field and the numeric field say nothing: a claim that
      // states the sentence's number and another bare number is unverified,
      // not contradicted.
      final other =
          await claimOf('The release ships on Friday at 10, revision 4.');
      expect(other.verificationStatus, ClaimStatus.speculation);
    });

    test('a range of days that contains the fact\'s day is the same day',
        () async {
      final k = await claimOf(
          'The Seoul–Busan business trip (Nov 3–4) was approved by Lee.');
      expect(k.verificationStatus, ClaimStatus.supported);
      final off = await claimOf(
          'The Seoul–Busan business trip (Nov 5–6) was approved by Lee.');
      expect(off.verificationStatus, ClaimStatus.conflicting);
    });

    test('a ratio contradicts only a ratio the fact says', () async {
      await c.facts
          .saveFact(fact('share', 'Travel took 8.2% of the weekly expenses.'));
      final k = await claimOf('Travel took 9% of the weekly expenses.');
      expect(k.verificationStatus, ClaimStatus.conflicting);
      expect(k.contradictingEvidenceIds, ['share']);
      final same = await claimOf('Travel took 8.2% of the weekly expenses.');
      expect(same.verificationStatus, ClaimStatus.supported);
    });

    test('parts that do not cover every number give no support', () async {
      final k = await claimOf(
          'The spend is the team dinner at Hanwoo House (620,000) and the '
          'projector (300,000).');
      expect(k.verificationStatus, ClaimStatus.speculation);
    });
  });
}
