// A list item that names a field is read with its heading, and "only"
// before one word counts the facts holding it (DDD 21 §2 items 1 and 7).
import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:test/test.dart';

void main() {
  late InMemoryStorageContainer c;
  final t0 = DateTime.utc(2026, 11, 1);

  Future<void> fact(String id, String text) => c.facts.saveFact(Fact(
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
      createdAt: t0));

  Future<List<VerifiableClaim>> claims(String text) async =>
      (await ResponseValidationService(
                  facts: c.facts,
                  context: c.context,
                  policy: const ResponsePolicy.multilingual(),
                  clock: () => DateTime.utc(2026, 11, 10))
              .validate(workspaceId: 'w', responseText: text))
          .extractedClaims;

  setUp(() async {
    c = InMemoryStorageContainer();
    await fact('iv',
        'Invoice IV-9001 for 2,200,000 KRW is unpaid and due on November 20.');
  });

  group('field items under a heading', () {
    test('a field item is checked with its heading', () async {
      final k = await claims('**Invoice IV-9001**\n'
          '- Amount: 2,200,000 KRW\n'
          '- Due Date: November 20\n'
          '- Status: Unpaid');
      expect(k.map((x) => x.statement), [
        '- Amount: 2,200,000 KRW',
        '- Due Date: November 20',
        '- Status: Unpaid',
      ]);
      expect(
          k.map((x) => x.verificationStatus).toSet(), {ClaimStatus.supported});
    });

    test('a wrong field value contradicts, even as the only item', () async {
      final k = (await claims('## Invoice IV-9001\n- **Status**: Paid')).single;
      expect(k.verificationStatus, ClaimStatus.conflicting);
      expect(k.contradictingEvidenceIds, ['iv']);
      expect(k.statement, '- **Status**: Paid');
    });

    test('a heading is not carried past a blank line or a sentence', () async {
      final blank =
          (await claims('**Invoice IV-9001**\n\n- Status: Paid')).single;
      expect(blank.verificationStatus, ClaimStatus.speculation);
      final sentence = await claims(
          '**Invoice IV-9001**\nThe team met on Friday.\n- Status: Paid');
      expect(sentence.last.verificationStatus, ClaimStatus.speculation);
      // A list item that names no field is read as it is.
      final plain =
          (await claims('**Invoice IV-9001**\n- paid in full')).single;
      expect(plain.verificationStatus, ClaimStatus.speculation);
      // A field item with no heading above it is read as it is.
      final alone = (await claims('- Status: Paid')).single;
      expect(alone.verificationStatus, ClaimStatus.speculation);
    });
  });

  group('"only" before one word', () {
    test('one fact holding the word supports the claim', () async {
      final k = (await claims(
              'This is the only invoice in the information available to me.'))
          .single;
      expect(k.verificationStatus, ClaimStatus.supported);
      expect(k.supportingEvidenceIds, ['iv']);
    });

    test('more facts holding it decide nothing, never a contradiction',
        () async {
      await fact('iv2', 'Invoice IV-9002 for 400,000 KRW was paid.');
      final k =
          (await claims('This is the only invoice I can see here.')).single;
      expect(k.verificationStatus, isNot(ClaimStatus.conflicting));
    });

    test('a common word is not counted', () async {
      for (var i = 0; i < 10; i++) {
        await fact('n$i', 'Invoice note $i was filed.');
      }
      final k =
          (await claims('This is the only invoice I can see here.')).single;
      expect(k.supportingEvidenceIds, isEmpty);
    });
  });
}
