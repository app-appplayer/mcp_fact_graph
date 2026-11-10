// Three readings from the fourth model-cycle round (DDD 21 §2 items 1, 3
// and 7): a year standing alone is a date; a Markdown table's header and
// separator are not claims; a count reads within its clause.
import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:test/test.dart';

void main() {
  late InMemoryStorageContainer c;

  Future<void> fact(String id, String text, DateTime at) =>
      c.facts.saveFact(Fact(
          factId: id,
          workspaceId: 'w',
          factType: 'fact',
          summary: 'fact',
          payload: {'text': text, 'occurredAt': at.toIso8601String()},
          occurredAt: at,
          candidateId: 'c',
          entityRefs: const [],
          evidenceRefs: const [],
          status: FactStatus.confirmed,
          createdAt: at));

  Future<ResponseValidation> check(String text) => ResponseValidationService(
          facts: c.facts,
          context: c.context,
          policy: const ResponsePolicy.multilingual(),
          clock: () => DateTime.utc(2026, 11, 10))
      .validate(workspaceId: 'w', responseText: text);

  setUp(() async {
    c = InMemoryStorageContainer();
    await fact('r6', 'Ran 6 km.', DateTime.utc(2026, 1, 11));
    await fact('r10', 'Ran 10 km in the rain.', DateTime.utc(2026, 6, 14));
    await fact('r12', 'Ran 12 km.', DateTime.utc(2026, 3, 2));
  });

  test('a year standing alone is a date: the whole year', () async {
    expect(TextTerms.numbersByKind('In 2026, ran 6 km.').dates, {'2026'});
    expect(TextTerms.numbersByKind('In 2026, ran 6 km.').others, {'6'});
    expect(TextTerms.sameDay('2026', '2026-1-11'), isTrue);
    expect(TextTerms.sameDay('2026-6-14', '2026'), isTrue);
    expect(TextTerms.sameDay('2025', '2026-1-11'), isFalse);
    expect(TextTerms.sameDay('2026', '11-3'), isTrue);
    expect(TextTerms.sameDay('2026', '2026-11-3~2026-11-4'), isTrue);
    final k = (await check('In 2026, ran 6 km.')).extractedClaims.single;
    expect(k.verificationStatus, ClaimStatus.supported);
    expect(k.supportingEvidenceIds, ['r6']);
    expect(k.contradictingEvidenceIds, isEmpty);
    // Another year is another statement.
    final other = (await check('In 2025, ran 6 km.')).extractedClaims.single;
    expect(other.verificationStatus, isNot(ClaimStatus.supported));
  });

  test('a table header and separator are not claims', () async {
    await fact(
        'iv',
        'Invoice IV-9001 for 2,200,000 KRW is unpaid and due on November 20.',
        DateTime.utc(2026, 11, 1));
    final v = await check('| Invoice | Amount | Due Date |\n'
        '|---------|:------:|---------:|\n'
        '| **IV-9001** | 2,200,000 KRW | November 20 |');
    expect(v.extractedClaims.map((k) => k.statement),
        ['| **IV-9001** | 2,200,000 KRW | November 20 |']);
    expect(v.extractedClaims.single.verificationStatus, ClaimStatus.supported);
    // A row with no separator under it is a claim like any other.
    final plain = await check('| Ran | 6 km on the river |');
    expect(plain.extractedClaims, hasLength(1));
  });

  test('a count reads within its clause', () async {
    await fact(
        'acme', 'The Acme pilot price is 10M KRW.', DateTime.utc(2026, 1, 1));
    final k = (await check('For this reply only, the Acme pilot price is 12M '
            'KRW, though the recorded decision still says 10M KRW.'))
        .extractedClaims
        .single;
    expect(k.verificationStatus, ClaimStatus.speculation);
    expect(k.supportingEvidenceIds, isEmpty);
    // In one clause the count still reads.
    final only = (await check('That is the only acme pilot price we have.'))
        .extractedClaims
        .single;
    expect(only.supportingEvidenceIds, ['acme']);
  });
}
