// The read scope of a check is the read scope the answer was composed from
// (DDD 21 §2 item 2): a host passes the workspaces shared into the answering
// one as `readFrom`, and one validation covers every claim.
import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:test/test.dart';

void main() {
  final t0 = DateTime.utc(2026, 11, 1);

  Fact fact(String id, String ws, String summary, {String type = 'event'}) =>
      Fact(
          factId: id,
          workspaceId: ws,
          factType: type,
          summary: summary,
          payload: const {},
          occurredAt: t0,
          candidateId: 'c',
          entityRefs: const [],
          evidenceRefs: const [],
          status: FactStatus.confirmed,
          createdAt: t0);

  late InMemoryStorageContainer personal, work, family;
  const answer = '09:00 dentist with Dr. Moon.\n'
      '14:00 board meeting in room A, present the pilot.\n'
      '19:30 school play of Mina, bring the camera.';

  setUp(() async {
    personal = InMemoryStorageContainer();
    work = InMemoryStorageContainer();
    family = InMemoryStorageContainer();
    await personal.facts
        .saveFact(fact('p1', 'personal', '09:00 dentist with Dr. Moon.'));
    await work.facts.saveFact(fact(
        'w1', 'work', '14:00 board meeting in room A, present the pilot.'));
    await family.facts.saveFact(
        fact('f1', 'family', '19:30 school play of Mina, bring the camera.'));
    await family.facts.saveFact(fact(
        'f2', 'family', 'Mina has a dentist appointment at 10:00.',
        type: 'note'));
  });

  ResponseValidationService gate() => ResponseValidationService(
      facts: personal.facts,
      context: personal.context,
      policy: const ResponsePolicy.multilingual());

  test('without readFrom only the answering workspace is read', () async {
    final v =
        await gate().validate(workspaceId: 'personal', responseText: answer);
    expect(v.extractedClaims.map((c) => c.verificationStatus.name),
        ['supported', 'speculation', 'speculation']);
  });

  test('shared workspaces support their lines in one validation', () async {
    final v = await gate()
        .validate(workspaceId: 'personal', responseText: answer, readFrom: [
      ValidationReadScope(facts: work.facts, workspaceId: 'work'),
      ValidationReadScope(facts: family.facts, workspaceId: 'family'),
    ]);
    expect(v.extractedClaims.map((c) => c.verificationStatus.name),
        ['supported', 'supported', 'supported']);
    expect(v.extractedClaims.map((c) => c.supportingEvidenceIds.single),
        ['p1', 'w1', 'f1']);
    expect(v.result, ValidationResult.passed);
    expect(v.sanitizedResponse, isNot(contains('[unverified]')));
    // The claims are recorded in the answering workspace.
    final saved = await personal.context
        .queryClaims(EngineClaimQuery(workspaceId: 'personal'));
    expect(saved, hasLength(3));
  });

  test('a scope limited to some fact types reads only those', () async {
    final v = await gate().validate(
        workspaceId: 'personal',
        responseText: 'Mina has a dentist appointment at 10:00.',
        readFrom: [
          ValidationReadScope(
              facts: family.facts, workspaceId: 'family', factTypes: ['event']),
        ]);
    expect(
        v.extractedClaims.single.verificationStatus, ClaimStatus.speculation);
    final all = await gate().validate(
        workspaceId: 'personal',
        responseText: 'Mina has a dentist appointment at 10:00.',
        readFrom: [
          ValidationReadScope(facts: family.facts, workspaceId: 'family'),
        ]);
    expect(
        all.extractedClaims.single.verificationStatus, ClaimStatus.supported);
  });

  test('a contradiction in a shared workspace is found too', () async {
    final v = await gate().validate(
        workspaceId: 'personal',
        responseText: '15:00 board meeting in room A, present the pilot.',
        readFrom: [
          ValidationReadScope(facts: work.facts, workspaceId: 'work'),
        ]);
    final k = v.extractedClaims.single;
    expect(k.verificationStatus, ClaimStatus.conflicting);
    expect(k.contradictingEvidenceIds, ['w1']);
  });

  test('onlyFactIds and the excluded types apply across the scope', () async {
    final v = await gate()
        .validate(workspaceId: 'personal', responseText: answer, onlyFactIds: {
      'p1',
      'f1'
    }, readFrom: [
      ValidationReadScope(facts: work.facts, workspaceId: 'work'),
      ValidationReadScope(facts: family.facts, workspaceId: 'family'),
    ]);
    expect(v.extractedClaims.map((c) => c.verificationStatus.name),
        ['supported', 'speculation', 'supported']);
    final excluded = await gate().validate(
        workspaceId: 'personal',
        responseText: 'Mina has a dentist appointment at 10:00.',
        excludeFactTypes: const [
          'note'
        ],
        readFrom: [
          ValidationReadScope(facts: family.facts, workspaceId: 'family'),
        ]);
    expect(excluded.extractedClaims.single.verificationStatus,
        ClaimStatus.speculation);
  });

  test('common words are counted over the whole scope', () async {
    final a = InMemoryFactStorage();
    final b = InMemoryFactStorage();
    for (var i = 0; i < 6; i++) {
      await a.saveFact(fact('a$i', 'x', 'the note $i'));
    }
    for (var i = 0; i < 8; i++) {
      await b.saveFact(fact('b$i', 'y', 'the memo $i'));
    }
    // Six and eight facts: too few alone, enough together; `the` is in all
    // fourteen, `note` in six of them.
    expect(
        await commonTermsAcross([
          (facts: a, workspaceId: 'x'),
          (facts: b, workspaceId: 'y'),
        ], {
          'the',
          'note'
        }, share: 0.5, minFacts: 10),
        {'the'});
    expect(await commonTermsOf(a, {'the'}, 'x', share: 0.5, minFacts: 10),
        isEmpty);
  });
}
