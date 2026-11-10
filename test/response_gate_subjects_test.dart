// Who a text is about (DDD 21 §2 item 3): a fact about one entity neither
// supports nor contradicts a claim about another; the claim's names and the
// people it addresses decide whom it is about.
import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:test/test.dart';

void main() {
  final t0 = DateTime.utc(2026, 11, 1);
  late InMemoryStorageContainer c;

  Fact fact(String id, String text, List<String> refs, {String ws = 'club'}) =>
      Fact(
          factId: id,
          workspaceId: ws,
          factType: 'fact',
          summary: 'fact',
          payload: {'text': text},
          occurredAt: t0,
          candidateId: 'c',
          entityRefs: refs,
          evidenceRefs: const [],
          status: FactStatus.confirmed,
          createdAt: t0);

  Entity person(String id, String name, {List<String> aliases = const []}) =>
      Entity(
          entityId: id,
          workspaceId: 'club',
          type: 'person',
          canonicalName: name,
          aliases: aliases,
          createdAt: t0,
          updatedAt: t0);

  ResponseValidationService gate({EntityStoragePort? entities}) =>
      ResponseValidationService(
          facts: c.facts,
          context: c.context,
          entities: entities,
          policy: const ResponsePolicy.multilingual(),
          clock: () => t0.add(const Duration(days: 1)));

  Future<VerifiableClaim> claimOf(String text,
          {List<String> addressees = const [],
          List<ValidationReadScope> readFrom = const [],
          bool withEntities = true}) async =>
      (await gate(entities: withEntities ? c.entities : null).validate(
              workspaceId: 'club',
              responseText: text,
              addressees: addressees,
              readFrom: readFrom))
          .extractedClaims
          .single;

  setUp(() async {
    c = InMemoryStorageContainer();
    await c.entities.saveEntity(person('p:jun', 'Jun', aliases: ['Jun Park']));
    await c.entities.saveEntity(person('p:ryu', 'Ryu'));
    await c.facts.saveFact(
        fact('jun', 'Jun has not paid the November dues.', ['p:jun']));
    await c.facts.saveFact(
        fact('ryu', 'Ryu paid the November dues of 30,000 KRW.', ['p:ryu']));
  });

  test('without an entity store, who a text is about is not read', () async {
    final k = await claimOf('Jun paid the November dues.', withEntities: false);
    // The Ryu fact's words support it, as before.
    expect(k.verificationStatus, ClaimStatus.supported);
    expect(k.supportingEvidenceIds, ['ryu']);
  });

  test('a fact about another person neither supports nor contradicts',
      () async {
    final jun = await claimOf('Jun paid the November dues.');
    expect(jun.verificationStatus, ClaimStatus.conflicting);
    expect(jun.contradictingEvidenceIds, ['jun']);
    expect(jun.supportingEvidenceIds, isEmpty);
    final ryu = await claimOf('Ryu has not paid the November dues.');
    expect(ryu.contradictingEvidenceIds, ['ryu']);
    expect(ryu.supportingEvidenceIds, isEmpty);
    // An alias names the entity too.
    final alias = await claimOf('Jun Park has not paid the November dues.');
    expect(alias.supportingEvidenceIds, ['jun']);
  });

  test('a claim to the asker is about the asker', () async {
    final k = await claimOf('Yes, you paid your November dues.',
        addressees: ['p:ryu']);
    expect(k.verificationStatus, ClaimStatus.supported);
    expect(k.supportingEvidenceIds, ['ryu']);
    expect(k.contradictingEvidenceIds, isEmpty);
    // Asked by Jun, the same sentence contradicts Jun's record.
    final jun = await claimOf('Yes, you paid your November dues.',
        addressees: ['p:jun']);
    expect(jun.verificationStatus, ClaimStatus.conflicting);
    expect(jun.contradictingEvidenceIds, ['jun']);
    // Without addressees, "you" names no one: the words decide, as before.
    final nobody = await claimOf('Yes, you paid your November dues.');
    expect(nobody.contradictingEvidenceIds, ['jun']);
  });

  test('a fact naming no known entity is compared as before', () async {
    await c.facts.saveFact(
        fact('rule', 'Dues are paid by the 10th of each month.', const []));
    await c.facts.saveFact(
        fact('ghost', 'Kim has not paid the November dues.', ['p:missing']));
    final k = await claimOf('Ryu paid the November dues.');
    // The rule names no one: it is compared by its words, as before.
    expect(k.supportingEvidenceIds, containsAll(['ryu', 'rule']));
    // `p:missing` has no entity: the Kim fact is compared by its words.
    expect(k.contradictingEvidenceIds, isEmpty);
  });

  test('a shared workspace reads names from its own entity store', () async {
    final other = InMemoryStorageContainer();
    await other.entities.saveEntity(Entity(
        entityId: 'p:mina',
        workspaceId: 'family',
        type: 'person',
        canonicalName: 'Mina',
        createdAt: t0,
        updatedAt: t0));
    await other.facts.saveFact(fact(
        'mina', 'Mina has not paid the November dues.', ['p:mina'],
        ws: 'family'));
    final k = await claimOf('Ryu paid the November dues.', readFrom: [
      ValidationReadScope(
          facts: other.facts, workspaceId: 'family', entities: other.entities),
    ]);
    expect(k.supportingEvidenceIds, ['ryu']);
    expect(k.contradictingEvidenceIds, isEmpty);
    final mina = await claimOf('Mina paid the November dues.', readFrom: [
      ValidationReadScope(
          facts: other.facts, workspaceId: 'family', entities: other.entities),
    ]);
    expect(mina.contradictingEvidenceIds, ['mina']);
  });

  test('the runtime reads names from its own entity store', () async {
    final rt = FactGraphRuntime.inMemory(
        responsePolicy: const ResponsePolicy.multilingual());
    expect(rt.responseValidationService!.entities, isNotNull);
  });
}
