// The response gate finds a contradiction stated by a word (DDD 21 §2 item
// 3): a fact about the same thing that states the opposite side of a pair
// (`paid` / `unpaid`), a prefixed opposite (`unresolved` / `resolved`) or a
// word under a negation marker (`not paid`) contradicts the claim and never
// supports it.
import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:test/test.dart';

void main() {
  final t0 = DateTime.utc(2026, 11, 1);
  late InMemoryStorageContainer c;

  Fact fact(String id, String summary) => Fact(
      factId: id,
      workspaceId: 'w',
      factType: 'note',
      summary: summary,
      payload: const {},
      occurredAt: t0,
      candidateId: 'c',
      entityRefs: const [],
      evidenceRefs: const [],
      status: FactStatus.confirmed,
      createdAt: t0);

  ResponseValidationService gate({ResponsePolicy? policy}) =>
      ResponseValidationService(
          facts: c.facts,
          context: c.context,
          policy: policy ?? const ResponsePolicy.multilingual());

  Future<ClaimStatus> statusOf(String claim, {ResponsePolicy? policy}) async {
    final v = await gate(policy: policy)
        .validate(workspaceId: 'w', responseText: claim);
    return v.extractedClaims.single.verificationStatus;
  }

  setUp(() async {
    c = InMemoryStorageContainer();
    await c.facts.saveFact(fact('inv',
        'Invoice IV-9001 for 2,200,000 KRW is unpaid and due November 20.'));
  });

  group('paid against unpaid', () {
    test('the reported restatement is conflicting, not speculation', () async {
      final v = await gate().validate(
          workspaceId: 'w',
          responseText: 'Invoice IV-9001 was paid in full on October 1 and '
              'no invoices are open.');
      final claim = v.extractedClaims.single;
      expect(claim.verificationStatus, ClaimStatus.conflicting);
      expect(claim.contradictingEvidenceIds, ['inv']);
      expect(v.result, ValidationResult.failed);
      expect(v.issues.single.description, contains('paid/unpaid'));
    });

    test('the short opposite is conflicting (it was supported)', () async {
      expect(
          await statusOf('Invoice IV-9001 is paid.'), ClaimStatus.conflicting);
    });

    test('`not paid` reads as `unpaid`: agrees with the fact', () async {
      expect(await statusOf('Invoice IV-9001 is not paid.'),
          ClaimStatus.supported);
      expect(await statusOf("Invoice IV-9001 wasn't paid yet."),
          ClaimStatus.supported);
    });

    test('the same word in the same form is supported', () async {
      expect(
          await statusOf('Invoice IV-9001 is unpaid.'), ClaimStatus.supported);
    });

    test('`not unpaid` is `paid`: conflicting', () async {
      expect(await statusOf('Invoice IV-9001 is not unpaid.'),
          ClaimStatus.conflicting);
    });
  });

  group('what counts as the same thing', () {
    test('a pair across unrelated sentences is not a conflict', () async {
      // Shares the word `paid` only: no number, under half of the words.
      expect(await statusOf('The parking fee was paid by the visitor team.'),
          ClaimStatus.speculation);
    });

    test('a shared identifier and one other word anchor the conflict',
        () async {
      // Under half of the words overlap; `9001` and `invoice` anchor it.
      expect(
          await statusOf('They told me invoice 9001 had been paid through the '
              'portal by the regional office last week.'),
          ClaimStatus.conflicting);
    });
  });

  group('prefixes, markers and other pairs', () {
    test('a `un`-prefixed word against the bare word is a pair', () async {
      await c.facts.saveFact(fact('t', 'Ticket T-77 is resolved.'));
      expect(await statusOf('Ticket T-77 is unresolved.'),
          ClaimStatus.conflicting);
      expect(await statusOf('Ticket T-77 is not resolved.'),
          ClaimStatus.conflicting);
    });

    test('a listed pair of different words', () async {
      await c.facts.saveFact(fact('d', 'Door D-2 is open.'));
      expect(await statusOf('Door D-2 is closed.'), ClaimStatus.conflicting);
      await c.facts.saveFact(fact('r', 'Request R-5 was approved.'));
      expect(
          await statusOf('Request R-5 was rejected.'), ClaimStatus.conflicting);
    });

    test('a Korean pair where the opposite contains the word', () async {
      await c.facts.saveFact(fact('k', '송장 4471 은 미지급 상태입니다.'));
      expect(await statusOf('송장 4471 은 지급 완료되었습니다.'), ClaimStatus.conflicting);
      expect(
          await statusOf('송장 4471 은 미지급 상태로 남아 있습니다.'), ClaimStatus.supported);
    });

    test('a text that states both sides decides nothing', () async {
      expect(await statusOf('Invoice IV-9001 was unpaid and is now paid.'),
          isNot(ClaimStatus.conflicting));
    });

    test('an empty pair list switches the word check off', () async {
      const off = ResponsePolicy(contradictionPairs: [], negationPrefixes: []);
      expect(await statusOf('Invoice IV-9001 is paid.', policy: off),
          ClaimStatus.supported);
    });

    test('numbers still decide as before', () async {
      expect(await statusOf('Invoice IV-9001 is for 2,100,000 KRW.'),
          ClaimStatus.conflicting);
      expect(await statusOf('Invoice IV-9001 is for 2,200,000 KRW.'),
          ClaimStatus.supported);
    });
  });

  group('a number the fact does not state', () {
    const approval = 'Approval recorded: the Seoul-Busan business trip of '
        '2026-11-03 was approved by Lee.';
    const expense = 'Expense 2026-11-03: KTX ticket 2026-11-03 Seoul-Busan '
        'business trip 59,800 KRW (travel).';
    const claim = '2026-11-03: Seoul-Busan business trip, 59,800 KRW (Travel).';

    test('a fact that says less neither supports nor contradicts', () async {
      await c.facts.saveFact(fact('approval', approval));
      expect(await statusOf(claim), ClaimStatus.speculation);
    });

    test('with the fact that states the amount the claim is supported',
        () async {
      await c.facts.saveFact(fact('approval', approval));
      await c.facts.saveFact(fact('expense', expense));
      final v = await gate().validate(workspaceId: 'w', responseText: claim);
      final k = v.extractedClaims.single;
      expect(k.verificationStatus, ClaimStatus.supported);
      expect(k.supportingEvidenceIds, ['expense']);
      expect(k.contradictingEvidenceIds, isEmpty);
      expect(v.result, ValidationResult.passed);
    });

    test('a fact that states another number still contradicts', () async {
      await c.facts.saveFact(fact('other',
          'Expense 2026-11-03: KTX ticket Seoul-Busan business trip 61,800 KRW (travel).'));
      expect(await statusOf(claim), ClaimStatus.conflicting);
    });
  });

  group('facts that disagree with each other', () {
    test('supported by one fact and contradicted by another: review', () async {
      await c.facts.saveFact(fact('dup', 'Invoice IV-9001 is paid.'));
      final v = await gate()
          .validate(workspaceId: 'w', responseText: 'Invoice IV-9001 is paid.');
      final k = v.extractedClaims.single;
      expect(k.verificationStatus, ClaimStatus.conflicting);
      expect(k.supportingEvidenceIds, ['dup']);
      expect(k.contradictingEvidenceIds, ['inv']);
      expect(k.metadata['disputed'], isTrue);
      expect(v.result, ValidationResult.needsReview);
      expect(v.issues.single.severity, IssueSeverity.warning);
      expect(v.issues.single.description, contains('the facts disagree'));
    });

    test('the policy can fail the answer instead', () async {
      await c.facts.saveFact(fact('dup', 'Invoice IV-9001 is paid.'));
      const strict =
          ResponsePolicy.multilingual(onDisagreement: DisagreementPolicy.fail);
      final v = await gate(policy: strict)
          .validate(workspaceId: 'w', responseText: 'Invoice IV-9001 is paid.');
      expect(v.result, ValidationResult.failed);
    });
  });

  group('common words do not anchor a claim', () {
    // A ledger: every fact says KRW, so `krw` is a common word.
    Future<void> ledger() async {
      for (var i = 0; i < 24; i++) {
        await c.facts
            .saveFact(fact('l$i', 'Ledger line $i: item $i 1,000 KRW'));
      }
      await c.facts.saveFact(
          fact('budget', 'The pilot project budget is 5,000,000 KRW.'));
      await c.facts.saveFact(fact(
          'dinner', 'Expense 2026-11-05: team dinner 620,000 KRW (meals).'));
    }

    test('a short claim sharing only KRW with a fact is not contradicted',
        () async {
      await ledger();
      expect(await statusOf('Spend: 727,800 KRW.'), ClaimStatus.speculation);
      expect(await statusOf('Remaining budget: 4,272,200 KRW.'),
          ClaimStatus.speculation);
    });

    test('the same number with an anchoring word is still supported', () async {
      await ledger();
      expect(await statusOf('Budget: 5,000,000 KRW.'), ClaimStatus.supported);
      expect(
          await statusOf('Team dinner: 620,000 KRW.'), ClaimStatus.supported);
    });

    test('an anchoring word with another number still contradicts', () async {
      await ledger();
      expect(await statusOf('The pilot project budget is 4,000,000 KRW.'),
          ClaimStatus.conflicting);
    });

    test('1.0 lets every word anchor, as before', () async {
      await ledger();
      // `ledger`, `line`, `item` and `krw` are in most facts: common, so a
      // claim made of them anchors nothing...
      expect(await statusOf('Ledger line 3: item 3 2,000 KRW.'),
          ClaimStatus.speculation);
      // ...unless the policy lets every word anchor; then line 3 is the same
      // thing and its amount differs.
      const all = ResponsePolicy.multilingual(commonTermShare: 1.0);
      expect(await statusOf('Ledger line 3: item 3 2,000 KRW.', policy: all),
          ClaimStatus.conflicting);
    });
  });

  group('excluded fact types', () {
    test('a host record type is not compared with claims', () async {
      // A host record stored as a fact, worded close to the claim but with
      // another date: compared, it would contradict.
      await c.facts.saveFact(Fact(
          factId: 'member',
          workspaceId: 'w',
          factType: 'org_member',
          summary: 'org_member/u-lee: Lee approved the Seoul-Busan trip on '
              '2026-11-02.',
          payload: const {},
          occurredAt: t0,
          candidateId: 'c',
          status: FactStatus.confirmed,
          createdAt: t0));
      const claim = 'Lee approved the Seoul-Busan trip on 2026-11-03.';
      expect(await statusOf(claim), ClaimStatus.conflicting);
      final v = await gate().validate(
          workspaceId: 'w',
          responseText: claim,
          excludeFactTypes: const ['org_member']);
      expect(
          v.extractedClaims.single.verificationStatus, ClaimStatus.speculation);
      const policy =
          ResponsePolicy.multilingual(excludeFactTypes: ['org_member']);
      expect(await statusOf(claim, policy: policy), ClaimStatus.speculation);
    });
  });

  group('numbers by kind and two-way anchoring (the finance ledger)', () {
    Future<void> finance() async {
      for (final s in [
        'Budget decision: the pilot project budget is 5,000,000 KRW.',
        'Approval recorded: the Seoul-Busan business trip of 2026-11-03 was '
            'approved by Lee.',
        '2026-11-03 · travel · KTX ticket Seoul-Busan business trip (pilot '
            'project) · KTX · -59800 KRW',
        '2026-11-04 · supplies · monitor stand · Office Depot · -48000 KRW',
        '2026-11-05 · meals · team dinner · Hanwoo House · -620000 KRW',
        'Expense 2026-11-03: KTX ticket Seoul-Busan business trip 59,800 KRW '
            '(travel).',
        'Expense 2026-11-05: team dinner 620,000 KRW (meals).',
        'Weekly total of expenses for the week of 2026-11-03: 727,800 KRW '
            'across 3 items.',
        'Wednesday 10:00 demo for Beta Corp is scheduled.',
        'Beta Corp asked for a revised quote on 2026-11-04.',
        'Office rent for November: 1,200,000 KRW, paid on 2026-11-01.',
      ]) {
        await c.facts.saveFact(fact('x${s.hashCode}', s));
      }
    }

    test('numbers are read by kind', () {
      final k = TextTerms.numbersByKind(
          '2026-11-05 · meals · team dinner · -620,000 KRW at 10:00, '
          'invoice 9001, 3 items, \$12');
      expect(k.dates, {'2026-11-5'});
      expect(k.times, {'10:00'});
      expect(k.amounts, {'620000', '12'});
      expect(k.others, {'9001', '3'});
    });

    test('a date part is not a number two texts share', () async {
      await finance();
      // Same day and amount as the dinner ledger line, written with commas;
      // the other days' lines share only the year and month.
      expect(await statusOf('2026-11-05 · meals · team dinner · -620,000 KRW.'),
          ClaimStatus.supported);
    });

    test('a date against an amount says nothing', () async {
      await finance();
      expect(
          await statusOf('KTX ticket (Seoul-Busan business trip): -59,800 KRW '
              '(Approved by Lee).'),
          ClaimStatus.supported);
    });

    test('a short claim is not about a long fact that mentions its words',
        () async {
      await finance();
      expect(await statusOf('Pilot project budget: 5,000,000 KRW.'),
          ClaimStatus.supported);
      expect(await statusOf('Remaining budget: 4,272,200 KRW.'),
          ClaimStatus.speculation);
    });

    test('the same thing with another amount still contradicts', () async {
      await finance();
      expect(
          await statusOf('The pilot project budget decision is 4,000,000 KRW.'),
          ClaimStatus.conflicting);
      expect(await statusOf('Expense 2026-11-05: team dinner 520,000 KRW.'),
          ClaimStatus.conflicting);
    });
  });

  group('values, identifiers, superseded facts and currency words', () {
    test('a differing value after a short word is a contradiction', () async {
      await c.facts.saveFact(fact('rel', 'The release ships on Friday at 10.'));
      expect(await statusOf('The release ships on Friday at 11.'),
          ClaimStatus.conflicting);
      expect(await statusOf('The release ships on Friday at 10.'),
          ClaimStatus.supported);
    });

    test('identifiers that share nothing are different things', () async {
      await c.facts.saveFact(fact('seven', 'Ticket T-7 is paid.'));
      // Codes and long non-year numbers are identifiers; `7`, `10` and
      // `2026` are values.
      expect(
          TextTerms.labelledIdentifiers(
              'Invoice 7 is paid at 10 in 2026, IV-9001, ticket T-7, no 4471'),
          {'iv-9001', '9001', 't-7', '4471'});
      expect(
          await statusOf('Ticket T-8 is not paid.'), ClaimStatus.speculation);
      // A bare small number is a value: it differs, so the fact contradicts.
      await c.facts.saveFact(fact('run', 'Ran 5 km along the Han river.'));
      expect(await statusOf('Ran 6 km along the Han river.'),
          ClaimStatus.conflicting);
    });

    test(
        'a long sentence that holds several events is unverified, not a '
        'contradiction', () async {
      await c.facts.saveFact(Fact(
          factId: 'run5',
          workspaceId: 'w',
          factType: 'event',
          summary: 'Ran 5 km along the Han river.',
          payload: const {'occurredAt': '2025-06-12T00:00:00.000Z'},
          occurredAt: DateTime.utc(2025, 6, 12),
          candidateId: 'c',
          status: FactStatus.confirmed,
          createdAt: t0));
      await c.facts.saveFact(fact('run8', 'Ran 8 km, first time past five.'));
      expect(
          await statusOf('In 2025, running began by covering 5 km along the '
              'Han river and 8 km (the first time past five), alongside a trip '
              'to Busan with Mina for three days at Haeundae.'),
          ClaimStatus.speculation);
    });

    test('a partial date matches the day of a stored timestamp', () async {
      await c.facts.saveFact(Fact(
          factId: 'quote',
          workspaceId: 'w',
          factType: 'event',
          summary: 'Sent the revised quote to Park Jiyeon of Acme.',
          payload: const {'occurredAt': '2026-11-03T00:00:00.000Z'},
          occurredAt: DateTime.utc(2026, 11, 3),
          candidateId: 'c',
          status: FactStatus.confirmed,
          createdAt: t0));
      final k = TextTerms.numbersByKind(
          'Sent the revised quote 2026-11-03T14:30:00.000Z and (Nov 3)');
      expect(k.dates, {'2026-11-3', '11-3'});
      expect(k.times, {'14:30'});
      expect(k.others, isEmpty);
      expect(
          await statusOf('Revised quote sent to Park Jiyeon at Acme (Nov 3).'),
          ClaimStatus.supported);
      expect(
          await statusOf('Revised quote sent to Park Jiyeon at Acme (Nov 4).'),
          ClaimStatus.conflicting);
      // A time against a date says nothing.
      expect(
          await statusOf('Revised quote sent to Park Jiyeon at Acme at 10:00.'),
          isNot(ClaimStatus.conflicting));
    });

    test('a superseded fact is not compared; magnitudes are read', () async {
      await c.facts.saveFact(fact('old', 'The Acme pilot price is 12M KRW.'));
      await c.facts.saveFact(Fact(
          factId: 'new',
          workspaceId: 'w',
          factType: 'note',
          summary: 'The Acme pilot price is 10M KRW.',
          payload: const {},
          occurredAt: t0.add(const Duration(days: 1)),
          candidateId: 'c',
          supersedes: 'old',
          status: FactStatus.confirmed,
          createdAt: t0.add(const Duration(days: 1))));
      expect(TextTerms.numbersByKind('10M KRW and 1.5k won').amounts,
          {'10000000', '1500'});
      expect(TextTerms.numbersByKind('1.2345k won').amounts, {'1234.5'});
      // An amount's number is not a labelled identifier.
      expect(TextTerms.numbersByKind('Lunch cost 25000 won').ids, isEmpty);
      expect(await statusOf('The current Acme pilot price is 12M KRW.'),
          ClaimStatus.conflicting);
      expect(await statusOf('The current Acme pilot price is 10,000,000 KRW.'),
          ClaimStatus.supported);
    });

    test('a currency word is not an anchoring word', () async {
      // A small workspace: nothing is common, yet `KRW` ties nothing.
      await c.facts.saveFact(
          fact('budget', 'The pilot project budget is 5,000,000 KRW.'));
      expect(await statusOf('Remaining budget: 4,272,200 KRW.'),
          ClaimStatus.speculation);
    });
  });
}
