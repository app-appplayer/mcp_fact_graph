// Calculations an answer states are checked as arithmetic (DDD 21 §2 item
// 6), and the sentences the gate could not stand behind come back as rewrite
// requests with the facts to restate them from (item 7).
import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:test/test.dart';

void main() {
  final t0 = DateTime.utc(2026, 11, 1);
  late InMemoryStorageContainer c;

  Fact fact(String id, String summary, {String? supersedes, int day = 0}) =>
      Fact(
          factId: id,
          workspaceId: 'fin',
          factType: 'fact',
          summary: summary,
          payload: const {},
          occurredAt: t0.add(Duration(days: day)),
          candidateId: 'c',
          entityRefs: const [],
          evidenceRefs: const [],
          supersedes: supersedes,
          status: FactStatus.confirmed,
          createdAt: t0.add(Duration(days: day)));

  ResponseValidationService gate(
          [ResponsePolicy policy = const ResponsePolicy.multilingual()]) =>
      ResponseValidationService(
          facts: c.facts,
          context: c.context,
          policy: policy,
          clock: () => t0.add(const Duration(days: 9)));

  setUp(() async {
    c = InMemoryStorageContainer();
    await c.facts
        .saveFact(fact('budget', 'The pilot project budget is 5,000,000 KRW.'));
    await c.facts
        .saveFact(fact('total', 'Total expenses this week: 727,800 KRW.'));
    await c.facts
        .saveFact(fact('dinner', 'Team dinner at Hanwoo House: 620,000 KRW.'));
  });

  group('the checker', () {
    test('a formula is evaluated and its operands checked', () {
      const allowed = {'5000000', '727800', '100'};
      final ok = CalculationChecker.check(
          const ClaimCalculation(
              value: 4272200, formula: '5,000,000 - 727,800'),
          allowed);
      expect(ok.verified, isTrue);
      expect(ok.result, 4272200);
      final share = CalculationChecker.check(
          const ClaimCalculation(
              value: 14.6, formula: '727,800 / 5,000,000 * 100'),
          allowed);
      expect(share.verified, isTrue);
      final wrong = CalculationChecker.check(
          const ClaimCalculation(value: 4332000, formula: '5000000 - 727800'),
          allowed);
      expect(wrong.verified, isFalse);
      expect(wrong.reason, '5000000 - 727800 = 4272200, not 4332000');
      final invented = CalculationChecker.check(
          const ClaimCalculation(value: 4340000, formula: '5000000 - 660000'),
          allowed);
      expect(invented.reason, contains('660000'));
      expect(invented.reason, contains('none of the cited facts'));
      expect(
          CalculationChecker.check(
              const ClaimCalculation(value: 3, formula: '(1 + 2'),
              {'1', '2'}).reason,
          contains('missing ")"'));
      expect(
          CalculationChecker.check(
              const ClaimCalculation(value: 1, formula: '1 / 0'),
              {'1', '0'}).reason,
          contains('division by 0'));
      expect(
          CalculationChecker.check(
              const ClaimCalculation(value: 1, formula: ''), const {}).reason,
          contains('empty formula'));
      expect(
          CalculationChecker.check(
              const ClaimCalculation(value: 1, formula: '1 +'), {'1'}).reason,
          contains('unexpected end'));
      expect(
          CalculationChecker.check(
                  const ClaimCalculation(value: 1, formula: '1 2'), {'1', '2'})
              .reason,
          contains('unexpected "2"'));
      expect(
          CalculationChecker.check(
              const ClaimCalculation(value: 1, formula: 'x'), const {}).reason,
          contains('unexpected "x"'));
      expect(
          CalculationChecker.check(
              const ClaimCalculation(value: -1, formula: '-(2 - 1) * 1'),
              {'1', '2'}).verified,
          isTrue);
    });

    test('a calculation round-trips through JSON', () {
      final back = ClaimCalculation.fromJson(
          const ClaimCalculation(value: 14.6, formula: '1 + 2', factIds: ['a'])
              .toJson());
      expect(back.value, 14.6);
      expect(back.factIds, ['a']);
      expect(
          ClaimCalculation.fromJson({'value': 3, 'formula': '1 + 2'}).factIds,
          isEmpty);
      expect(formatNumber(4272200.0), '4272200');
      expect(formatNumber(14.6), '14.6');
    });
  });

  group('in the gate', () {
    test('a verified calculation supports the worked-out figure', () async {
      final v = await gate().validate(
          workspaceId: 'fin',
          responseText: 'Remaining budget: 4,272,200 KRW (14.6% spent).',
          calculations: const [
            ClaimCalculation(
                value: 4272200,
                formula: '5,000,000 - 727,800',
                factIds: ['budget', 'total']),
            ClaimCalculation(
                value: 14.6,
                formula: '727800 / 5000000 * 100',
                factIds: ['budget', 'total']),
          ]);
      final k = v.extractedClaims.single;
      expect(k.verificationStatus, ClaimStatus.supported);
      expect(k.supportingEvidenceIds, unorderedEquals(['budget', 'total']));
      expect(k.metadata['calculations'], hasLength(2));
      expect(v.metadata['verifiedCalculations'], 2);
      expect(v.metadata['failedCalculations'], 0);
    });

    test('without the calculation the same figure is unverified', () async {
      final v = await gate().validate(
          workspaceId: 'fin', responseText: 'Remaining budget: 4,272,200 KRW.');
      expect(
          v.extractedClaims.single.verificationStatus, ClaimStatus.speculation);
      expect(v.metadata.containsKey('verifiedCalculations'), isFalse);
    });

    test('a failed calculation contradicts the claim', () async {
      final v = await gate().validate(
          workspaceId: 'fin',
          responseText: 'That leaves about 4,332,000 KRW of the budget.',
          calculations: const [
            ClaimCalculation(
                value: 4332000,
                formula: '5000000 - 727800',
                factIds: ['budget', 'total']),
          ]);
      final k = v.extractedClaims.single;
      expect(k.verificationStatus, ClaimStatus.conflicting);
      expect(k.contradictingEvidenceIds, ['budget', 'total']);
      expect(k.metadata['unsupportedReason'],
          contains('5000000 - 727800 = 4272200, not 4332000'));
      expect(v.result, ValidationResult.failed);
      expect(v.sanitizedResponse, contains('[conflicts with a recorded fact'));
    });

    test('an operand from no cited fact fails; unknown ids cite nothing',
        () async {
      final v = await gate().validate(
          workspaceId: 'fin',
          responseText: 'That leaves 4,340,000 KRW of the budget.',
          calculations: const [
            ClaimCalculation(
                value: 4340000, formula: '5000000 - 660000', factIds: ['nope']),
          ]);
      final k = v.extractedClaims.single;
      expect(k.verificationStatus, ClaimStatus.conflicting);
      expect(k.contradictingEvidenceIds, ['calculation']);
    });

    test('a calculation for another figure leaves the claim alone', () async {
      final v = await gate().validate(
          workspaceId: 'fin',
          responseText: 'Remaining budget: 4,272,200 KRW, about 80 days left.',
          calculations: const [
            ClaimCalculation(
                value: 4272200,
                formula: '5000000 - 727800',
                factIds: ['budget', 'total']),
          ]);
      // `80` is in no fact and no calculation: the claim is not supported.
      expect(
          v.extractedClaims.single.verificationStatus, ClaimStatus.speculation);
    });

    group('required calculations', () {
      setUp(() async {
        await c.facts.saveFact(fact('old', 'The Acme pilot price is 12M KRW.'));
        await c.facts.saveFact(fact('new', 'The Acme pilot price is 10M KRW.',
            supersedes: 'old', day: 1));
      });
      const answer = 'The current Acme pilot price is 12M KRW, although the '
          'recorded decision says 10M KRW.';

      test('off: a figure beside the recorded one stays unverified', () async {
        final v =
            await gate().validate(workspaceId: 'fin', responseText: answer);
        expect(v.extractedClaims.single.verificationStatus,
            ClaimStatus.speculation);
      });

      test('on: a figure from nowhere beside the recorded one contradicts',
          () async {
        final v = await gate(
                const ResponsePolicy.multilingual(requireCalculations: true))
            .validate(workspaceId: 'fin', responseText: answer);
        final k = v.extractedClaims.single;
        expect(k.verificationStatus, ClaimStatus.conflicting);
        expect(k.contradictingEvidenceIds, ['new']);
        expect(k.metadata['unsupportedReason'],
            contains('12000000 is in no fact and no calculation'));
        // A verified calculation explains the figure.
        final explained =
            await gate(const ResponsePolicy(requireCalculations: true))
                .validate(
                    workspaceId: 'fin',
                    responseText: 'The Acme pilot price after the 20% raise is '
                        '12M KRW, the recorded price being 10M KRW.',
                    calculations: const [
              ClaimCalculation(
                  value: 12000000,
                  formula: '10000000 * 120 / 100',
                  factIds: ['new']),
            ]);
        // `120` is no value of the cited fact: the calculation fails.
        expect(explained.extractedClaims.single.verificationStatus,
            ClaimStatus.conflicting);
        final ok = await gate(
            const ResponsePolicy(
                requireCalculations: true,
                calculationConstants: ['100', '120'])).validate(
            workspaceId: 'fin',
            responseText: 'The Acme pilot price after the raise is 12M '
                'KRW, the recorded price being 10M KRW.',
            calculations: const [
              ClaimCalculation(
                  value: 12000000,
                  formula: '10000000 * 120 / 100',
                  factIds: ['new']),
            ]);
        expect(ok.extractedClaims.single.verificationStatus,
            ClaimStatus.supported);
      });
    });
  });

  test('required: a verified figure is explained, the other one is not',
      () async {
    final v =
        await gate(const ResponsePolicy.multilingual(requireCalculations: true))
            .validate(
                workspaceId: 'fin',
                responseText: 'Of the pilot project budget of 5,000,000 KRW, '
                    '4,272,200 KRW remains for 80 days.',
                calculations: const [
          ClaimCalculation(
              value: 4272200,
              formula: '5000000 - 727800',
              factIds: ['budget', 'total']),
        ]);
    final k = v.extractedClaims.single;
    expect(k.verificationStatus, ClaimStatus.conflicting);
    expect(k.contradictingEvidenceIds, ['budget']);
    expect(k.metadata['unsupportedReason'],
        contains('80 is in no fact and no calculation'));
  });

  group('rewrite requests', () {
    test('flagged sentences come back with the facts to restate them from',
        () async {
      final v = await gate().validate(
          workspaceId: 'fin',
          responseText: 'Total expenses this week: 727,800 KRW.\n'
              'The team dinner at Hanwoo House was 630,000 KRW.\n'
              'The pilot project went very well overall this week.\n'
              'Maybe the budget will be raised.\n'
              'Nothing here matches a thing at all.');
      final requests = rewriteRequestsOf(v);
      expect(requests.map((r) => r.status), [
        ClaimStatus.conflicting,
        ClaimStatus.speculation,
        ClaimStatus.speculation,
      ]);
      expect(requests[0].factIds, ['dinner']);
      expect(requests[0].reason, contains('dinner'));
      expect(requests[1].statement,
          'The pilot project went very well overall this week');
      expect(requests[1].factIds.first, 'budget');
      expect(requests[1].factIds.length, lessThanOrEqualTo(3));
      expect(requests[2].factIds, isEmpty);
      expect(requests[1].toJson()['status'], 'speculation');
      expect(requests[1].toJson().containsKey('reason'), isTrue);
      expect(
          const RewriteRequest(
                  claimId: 'x', statement: 's', status: ClaimStatus.unsupported)
              .toJson()
              .containsKey('reason'),
          isFalse);
    });
  });
}
