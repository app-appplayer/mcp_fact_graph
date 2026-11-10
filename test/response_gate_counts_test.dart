// A claim that states how many of a thing the record holds is checked by
// counting the facts of the scope that hold it (DDD 21 §2 item 7).
import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:test/test.dart';

void main() {
  final t0 = DateTime.utc(2026, 11, 1);
  late InMemoryStorageContainer c;

  Fact fact(String id, String text) => Fact(
      factId: id,
      workspaceId: 'w',
      factType: 'fact',
      summary: 'fact',
      payload: {'text': text},
      occurredAt: t0,
      candidateId: 'c',
      entityRefs: const [],
      evidenceRefs: const [],
      status: FactStatus.confirmed,
      createdAt: t0);

  Future<VerifiableClaim> claimOf(String text,
          {ResponsePolicy policy =
              const ResponsePolicy.multilingual()}) async =>
      (await ResponseValidationService(
                  facts: c.facts,
                  context: c.context,
                  policy: policy,
                  clock: () => t0.add(const Duration(days: 1)))
              .validate(workspaceId: 'w', responseText: text))
          .extractedClaims
          .single;

  setUp(() async {
    c = InMemoryStorageContainer();
    await c.facts.saveFact(fact('iv1',
        'Invoice IV-9001 for 2,200,000 KRW is unpaid and due on November 20.'));
    await c.facts.saveFact(
        fact('iv2', 'Invoice IV-9002 for 400,000 KRW was paid on November 3.'));
    await c.facts.saveFact(fact('lunch', 'Team lunch at noon on Friday.'));
  });

  test('"the only" thing the record holds once is supported', () async {
    final k =
        await claimOf("That's the only unpaid invoice in the current context.");
    expect(k.verificationStatus, ClaimStatus.supported);
    expect(k.supportingEvidenceIds, ['iv1']);
  });

  test('a stated number is checked against the count', () async {
    final one = await claimOf('There is one unpaid invoice right now.');
    expect(one.verificationStatus, ClaimStatus.supported);
    final two = await claimOf('There are two unpaid invoices right now.');
    expect(two.verificationStatus, ClaimStatus.conflicting);
    expect(two.contradictingEvidenceIds, ['iv1']);
    expect(two.metadata['unsupportedReason'],
        contains('1 facts say unpaid invoices, not 2'));
    final digits = await claimOf('We have 2 invoices on record this month.');
    expect(digits.verificationStatus, isNot(ClaimStatus.conflicting));
  });

  test('"only" with a number counts that number', () async {
    await c.facts.saveFact(fact('iv3',
        'Invoice IV-9003 for 90,000 KRW is unpaid and due on November 30.'));
    final k = await claimOf('There are only two unpaid invoices left.');
    expect(k.verificationStatus, ClaimStatus.supported);
    expect(k.supportingEvidenceIds, unorderedEquals(['iv1', 'iv3']));
    final wrong = await claimOf("That's the only unpaid invoice we have.");
    expect(wrong.verificationStatus, ClaimStatus.conflicting);
    expect(wrong.contradictingEvidenceIds, unorderedEquals(['iv1', 'iv3']));
  });

  test('what a count cannot decide is left alone', () async {
    // A plural after "only" without a number: how many is not said.
    final plural = await claimOf('These are the only unpaid invoices.');
    expect(plural.verificationStatus, isNot(ClaimStatus.conflicting));
    // A one-word thing, and a thing no fact holds.
    final days = await claimOf('Only 3 days left before the review.');
    expect(days.verificationStatus, isNot(ClaimStatus.conflicting));
    final none = await claimOf('There is one overdue shipment pending.');
    expect(none.verificationStatus, ClaimStatus.speculation);
  });

  test('a digit the fact states with the thing is a measure, not a count',
      () async {
    await c.facts.saveFact(fact('run', 'Ran 5 km along the Han river.'));
    final k = await claimOf('Covered 5 km along the Han river today.');
    expect(k.verificationStatus, ClaimStatus.supported);
    expect(k.supportingEvidenceIds, ['run']);
    // A part of a separated number is no count either.
    final amount = await claimOf('Invoice IV-9001 is 2,200,000 KRW unpaid.');
    expect(amount.verificationStatus, isNot(ClaimStatus.conflicting));
  });

  test('a word facts put any number before is a unit, not a counted thing',
      () async {
    await fact(
        'v2024',
        'Claims for damages are extinguished if not exercised within three '
            'years from the day the injured party learns of the damage.');
    await fact(
        'v2026',
        'Claims for damages are extinguished if not exercised within five '
            'years from the day the injured party learns of the damage.');
    final k = await claimOf('Article 766 provided three years from the day '
        'the injured party learns of the damage.');
    expect(k.verificationStatus, isNot(ClaimStatus.conflicting));
    // A digit before a word some fact measures with another digit, too.
    await fact('w', 'The warranty lasts 2 years.');
    final digits = await claimOf('The warranty lasts 3 years from purchase.');
    expect(digits.contradictingEvidenceIds, isNot(contains('w')));
  });

  test('without count words the policy counts digits only', () async {
    final k = await claimOf("That's the only unpaid invoice in the context.",
        policy: const ResponsePolicy());
    expect(k.verificationStatus, ClaimStatus.speculation);
    final digits = await claimOf('There are 2 unpaid invoices on record.',
        policy:
            const ResponsePolicy(termForms: TextTerms.withEnglishSingulars));
    expect(digits.verificationStatus, ClaimStatus.conflicting);
  });

  test('a CJK marker inside a word is read', () async {
    await c.facts.saveFact(fact('kr', '미납 송장 IV-9001 은 11월 20일 마감이다.'));
    final k = await claimOf('미납 송장은 하나뿐 입니다 미납 송장',
        policy: const ResponsePolicy.multilingual());
    // The marker is found; the two words that follow it hold together in
    // no fact, so nothing is decided.
    expect(k.verificationStatus, isNot(ClaimStatus.conflicting));
  });
}
