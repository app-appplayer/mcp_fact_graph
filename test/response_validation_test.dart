// The response validation gate (FR-CTX-003): claims, evidence check,
// contradiction check, output policy, sanitized text.

import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:test/test.dart';

void main() {
  late InMemoryStorageContainer c;
  late ResponseValidationService gate;
  final t0 = DateTime.utc(2026, 6, 1);

  Fact fact(String id, String summary,
          {Map<String, dynamic> payload = const {},
          FactStatus status = FactStatus.confirmed,
          String ws = 'w1',
          DateTime? at}) =>
      Fact(
        factId: id,
        workspaceId: ws,
        factType: 'note',
        summary: summary,
        payload: payload,
        status: status,
        occurredAt: at ?? t0,
        candidateId: 'c',
        createdAt: t0,
      );

  setUp(() async {
    c = InMemoryStorageContainer();
    gate = ResponseValidationService(
        facts: c.facts,
        context: c.context,
        policy: const ResponsePolicy.multilingual(),
        clock: () => DateTime.utc(2026, 7));
    await c.facts.saveFact(
        fact('f1', 'The team meeting was on 12 June with 8 attendees'));
    await c.facts.saveFact(fact('f2', 'Lunch cost 15000 won at the cafe'));
  });

  Future<ResponseValidation> validate(String text,
          {ResponseValidationService? g}) =>
      (g ?? gate).validate(workspaceId: 'w1', responseText: text);

  group('claims', () {
    test('sentences in several scripts, with positions', () {
      const text =
          'The sky is blue today. 오늘 점심은 만오천원이었습니다。 Short.\nWhat is next here?';
      final spans = extractClaimSpans(text);
      expect(spans.map((s) => s.text), [
        'The sky is blue today',
        '오늘 점심은 만오천원이었습니다',
        'What is next here',
      ]);
      for (final s in spans) {
        expect(text.substring(s.start, s.end), s.text);
      }
    });
  });

  group('the checks', () {
    test('a claim a fact covers is supported', () async {
      final v = await validate('Lunch cost 15000 won at the cafe.');
      expect(v.result, ValidationResult.passed);
      final claim = v.extractedClaims.single;
      expect(claim.verificationStatus, ClaimStatus.supported);
      expect(claim.supportingEvidenceIds, ['f2']);
      expect(claim.confidence, 1.0);
      expect(v.issues, isEmpty);
      expect(v.sanitizedResponse, 'Lunch cost 15000 won at the cafe.');
    });

    test('the same words with other numbers conflict with the fact', () async {
      final v = await validate('Lunch cost 25000 won at the cafe.');
      expect(v.result, ValidationResult.failed);
      final claim = v.extractedClaims.single;
      expect(claim.verificationStatus, ClaimStatus.conflicting);
      expect(claim.contradictingEvidenceIds, ['f2']);
      expect(v.issues.single.issueType, ValidationIssueType.contradiction);
      expect(v.sanitizedResponse,
          contains('[conflicts with a recorded fact: Lunch cost 15000 won'));
    });

    test('a claim nothing supports becomes speculation with its reason',
        () async {
      final v = await validate(
          'Lunch cost 15000 won at the cafe. The moon landing was staged for television.');
      final bad = v.extractedClaims.last;
      expect(bad.verificationStatus, ClaimStatus.speculation);
      expect(bad.metadata['unsupportedReason'], 'no fact supports this');
      expect(v.issues.single.issueType, ValidationIssueType.missingEvidence);
      expect(v.issues.single.severity, IssueSeverity.warning);
      expect(v.sanitizedResponse,
          'Lunch cost 15000 won at the cafe. The moon landing was staged for television [unverified].');
      expect(v.result,
          ValidationResult.passed); // 1 of 2 unsupported = 50%, not over
    });

    test('too many unsupported claims need review; the reject policy fails',
        () async {
      const text =
          'Aliens built the old pyramids long ago. Dragons live under the quiet mountain. Lunch cost 15000 won at the cafe.';
      expect((await validate(text)).result, ValidationResult.needsReview);
      final strict = ResponseValidationService(
          facts: c.facts,
          context: c.context,
          policy: const ResponsePolicy(unsupported: UnsupportedPolicy.reject));
      final v = await validate(text, g: strict);
      expect(v.result, ValidationResult.failed);
      expect(
          v.extractedClaims.first.verificationStatus, ClaimStatus.unsupported);
    });

    test('opinions and guesses are not checked or flagged', () async {
      final v = await validate('Maybe the weather will be nicer next week.');
      expect(
          v.extractedClaims.single.verificationStatus, ClaimStatus.speculation);
      expect(v.issues, isEmpty);
      expect(v.result, ValidationResult.passed);
      expect(v.sanitizedResponse, 'Maybe the weather will be nicer next week.');
    });

    test('only confirmed facts of the workspace, as of the date, count',
        () async {
      await c.facts.saveFact(fact(
          'draft', 'The office moved to Busan last spring',
          status: FactStatus.archived));
      await c.facts.saveFact(fact(
          'foreign', 'The warehouse holds 500 pallets in total',
          ws: 'w2'));
      await c.facts.saveFact(fact(
          'future', 'The festival has 300 stalls this year',
          at: DateTime.utc(2027)));
      for (final text in [
        'The office moved to Busan last spring.',
        'The warehouse holds 500 pallets in total.',
        'The festival has 300 stalls this year.',
      ]) {
        expect((await validate(text)).extractedClaims.single.verificationStatus,
            ClaimStatus.speculation,
            reason: text);
      }
    });
  });

  group('record', () {
    test('claims are saved and the validation can be read back', () async {
      final v = await validate('Lunch cost 15000 won at the cafe.');
      expect((await c.context.getClaim(v.extractedClaims.single.claimId)),
          isNotNull);
      expect((await gate.store.get(v.validationId))!.result, v.result);
      expect((await gate.store.list('w1')).length, 1);
      expect(v.extractedClaims.single.responseId, v.validationId);
    });

    test('a host splitter replaces the sentence splitter', () async {
      final custom = ResponseValidationService(
        facts: c.facts,
        context: c.context,
        splitter: (text) async =>
            [ClaimSpan('Lunch cost 15000 won at the cafe', 0, 33)],
      );
      final v = await validate('anything at all here', g: custom);
      expect(
          v.extractedClaims.single.verificationStatus, ClaimStatus.supported);
    });

    test('tools and runtime', () async {
      final rt = FactGraphRuntime.inMemory(defaultWorkspaceId: 'w1');
      expect(rt.responseValidationService, isNotNull);
      final kit = FactGraphToolkit(rt, defaultWorkspaceId: 'w1');
      final r = await kit.call('factgraph.response.validate',
          {'response': 'The moon landing was staged for television.'});
      expect(r['ok'], true);
      expect(r['sanitizedResponse'], contains('[unverified]'));
      final cl = await kit.call('factgraph.claim.extract',
          {'text': 'First claim is here. Second claim is here.'});
      expect(cl['count'], 2);
    });
  });
}
