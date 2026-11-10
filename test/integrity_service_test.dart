// Integrity verification (spec 17): clean data passes; each seeded violation
// is reported under its rule id, and only for the workspace asked about.

import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:test/test.dart';

void main() {
  late InMemoryStorageContainer c;
  late IntegrityService service;
  final t0 = DateTime(2026, 1, 1);

  Entity entity(String id, {String ws = 'w1'}) => Entity(
        entityId: id,
        workspaceId: ws,
        type: 'person',
        canonicalName: id,
        createdAt: t0,
        updatedAt: t0,
      );

  Fact fact(String id,
          {List<String> evidence = const [],
          List<String> entities = const [],
          String? supersedes,
          FactStatus status = FactStatus.confirmed,
          DateTime? occurredAt,
          String ws = 'w1'}) =>
      Fact(
        factId: id,
        workspaceId: ws,
        factType: 'note',
        summary: id,
        occurredAt: occurredAt ?? t0,
        candidateId: 'c',
        evidenceRefs: evidence,
        entityRefs: entities,
        supersedes: supersedes,
        status: status,
        createdAt: t0.add(const Duration(days: 1)),
      );

  Relation relation(String id, String from, String to,
          {RelationStatus status = RelationStatus.proposed,
          List<String> evidence = const [],
          DateTime? validFrom,
          DateTime? validTo,
          String type = 'knows'}) =>
      Relation(
        relationId: id,
        fromEntityId: from,
        toEntityId: to,
        relationType: type,
        status: status,
        evidenceRefs: evidence,
        validFrom: validFrom,
        validTo: validTo,
        attributes: const {'workspaceId': 'w1'},
        createdAt: t0,
      );

  Future<Evidence> evidence(String id, String content, String hash) async {
    final e = Evidence(
      evidenceId: id,
      workspaceId: 'w1',
      sourceType: EvidenceSourceType.text,
      content: content,
      contentHash: hash,
      source: const SourceInfo(name: 's'),
      createdAt: t0,
      ingestedAt: t0,
    );
    await c.evidence.saveEvidence(e);
    return e;
  }

  Future<IntegrityReport> verify([Set<String>? rules]) =>
      service.verify('w1', rules: rules);

  setUp(() {
    c = InMemoryStorageContainer();
    service = IntegrityService(c);
  });

  test('an empty workspace and a well-formed one are valid', () async {
    expect((await verify()).isValid, isTrue);
    final ev = await EvidenceService(storage: c.evidence).ingestEvidence(
        IngestionInput(
            workspaceId: 'w1',
            sourceId: 'src',
            sourceType: EvidenceSourceType.text,
            content: 'hello'));
    await c.entities.saveEntity(entity('e1'));
    await c.facts
        .saveFact(fact('f1', evidence: [ev.evidenceId], entities: ['e1']));
    final r = await verify();
    expect(r.violations, isEmpty);
    expect(r.checked['evidence'], 1);
    expect(r.checked['facts'], 1);
  });

  test('EV-2: a tampered content hash; EV-3: empty required fields', () async {
    await evidence('bad', 'text', 'not-the-hash');
    await evidence('', 'text', 'x');
    final r = await verify();
    expect(r.byRule('EV-2'), hasLength(2));
    expect(r.byRule('EV-3').single.message, contains('evidenceId'));
    expect(r.isValid, isFalse);
  });

  test('FT-1, FT-2, FT-3, FT-6 on facts', () async {
    await c.entities.saveEntity(entity('e1'));
    await c.facts.saveFact(fact('old'));
    await c.facts.saveFact(
        fact('f1', evidence: ['missing-ev'], entities: ['e1', 'missing-ent']));
    await c.facts.saveFact(fact('f2', supersedes: 'old'));
    await c.facts.saveFact(fact('f3', supersedes: 'ghost'));
    await c.facts
        .saveFact(fact('f4', occurredAt: t0.add(const Duration(days: 9))));
    final r = await verify();
    expect(r.byRule('FT-1').single.entityId, 'f1');
    expect(r.byRule('FT-2').single.message, contains('missing-ent'));
    expect(
        r.byRule('FT-3').map((v) => v.entityId), unorderedEquals(['f2', 'f3']));
    expect(r.byRule('FT-6').single.entityId, 'f4');
    // a reclassified predecessor satisfies FT-3
    await c.facts.saveFact(fact('old', status: FactStatus.reclassified));
    expect(
        (await verify({'FT-3'})).byRule('FT-3').map((v) => v.entityId), ['f3']);
  });

  test('CA-1 status/resolution matrix and CA-3 missing link entity', () async {
    Candidate cand(String id, CandidateStatus s, ResolutionState r,
            [List<EntityLink> links = const []]) =>
        Candidate(
          candidateId: id,
          workspaceId: 'w1',
          objectType: 'note',
          confidence: 1,
          status: s,
          resolutionState: r,
          links: links,
          createdAt: t0,
          updatedAt: t0,
        );
    await c.candidates.saveCandidate(
        cand('ok-open', CandidateStatus.open, ResolutionState.partial));
    await c.candidates.saveCandidate(
        cand('bad-ready', CandidateStatus.ready, ResolutionState.partial));
    await c.candidates.saveCandidate(cand(
        'bad-promoted', CandidateStatus.promoted, ResolutionState.unresolved));
    await c.candidates.saveCandidate(cand(
        'ok-rejected', CandidateStatus.rejected, ResolutionState.unresolved));
    await c.candidates.saveCandidate(
        cand('linked', CandidateStatus.open, ResolutionState.resolved, [
      EntityLink(
          entityId: 'ghost', role: 'subject', status: LinkStatus.confirmed),
    ]));
    final r = await verify();
    expect(r.byRule('CA-1').map((v) => v.entityId),
        unorderedEquals(['bad-ready', 'bad-promoted']));
    expect(r.byRule('CA-3').single.entityId, 'linked');
  });

  test('RE-1..RE-6 on relations', () async {
    await c.entities.saveEntity(entity('a'));
    await c.entities.saveEntity(entity('b'));
    await c.relations.saveRelation(relation('r-ghost', 'a', 'ghost'));
    await c.relations.saveRelation(relation('r-self', 'a', 'a'));
    await c.relations.saveRelation(relation('r-time', 'a', 'b',
        type: 'time', validFrom: t0.add(const Duration(days: 5)), validTo: t0));
    await c.relations.saveRelation(relation('r-conf', 'a', 'b',
        type: 'conf', status: RelationStatus.confirmed));
    await c.relations.saveRelation(relation('d1', 'a', 'b', type: 'dup'));
    await c.relations.saveRelation(relation('d2', 'a', 'b', type: 'dup'));
    // same triple but disjoint periods is allowed
    await c.relations.saveRelation(relation('p1', 'a', 'b',
        type: 'periods',
        validFrom: t0,
        validTo: t0.add(const Duration(days: 1))));
    await c.relations.saveRelation(relation('p2', 'a', 'b',
        type: 'periods',
        validFrom: t0.add(const Duration(days: 2)),
        validTo: t0.add(const Duration(days: 3))));
    final r = await verify();
    expect(r.byRule('RE-2').single.entityId, 'r-ghost');
    expect(r.byRule('RE-3').single.entityId, 'r-self');
    expect(r.byRule('RE-4').single.entityId, 'r-time');
    expect(r.byRule('RE-5').single.entityId, 'r-conf');
    expect(r.byRule('RE-6').single.entityId, 'd2');
    expect(r.byRule('RE-1'), isEmpty);
  });

  test('SN-1, SN-2, SN-4 on summaries', () async {
    await c.facts
        .saveFact(fact('f1', occurredAt: t0.add(const Duration(days: 5))));
    SummaryNode node(String id, List<String> covers, DateTime asOf,
            {String? supersedes}) =>
        SummaryNode(
          summaryId: id,
          workspaceId: 'w1',
          summaryText: 't',
          coversFactIds: covers,
          asOf: asOf,
          policyVersion: '1.0.0',
          supersedes: supersedes,
          scope: const SummaryScope(scopeType: 'topic'),
          createdAt: t0,
          updatedAt: t0,
        );
    await c.context.saveSummaryNode(node('s-ghost', ['nope'], t0));
    await c.context.saveSummaryNode(node('s-early', ['f1'], t0));
    await c.context.saveSummaryNode(node(
        's-chain', ['f1'], t0.add(const Duration(days: 6)),
        supersedes: 'gone'));
    final r = await verify();
    expect(r.byRule('SN-1').single.entityId, 's-ghost');
    expect(r.byRule('SN-4').single.entityId, 's-early');
    expect(r.byRule('SN-2').single.entityId, 's-chain');
  });

  test('PT-1..PT-5 on patterns', () async {
    await c.facts.saveFact(fact('f1'));
    Pattern pattern(String id,
            {List<String> facts = const ['f1'],
            List<String> evidence = const [],
            double confidence = 0.5,
            PatternStatus status = PatternStatus.observed,
            DateTime? from,
            DateTime? to}) =>
        Pattern(
          patternId: id,
          workspaceId: 'w1',
          name: id,
          description: id,
          supportingFactIds: facts,
          evidenceRefs: evidence,
          confidence: confidence,
          status: status,
          validFrom: from,
          validTo: to,
          lastObservedAt: t0,
          createdAt: t0,
          updatedAt: t0,
        );
    await c.skillOps.savePattern(pattern('p-fact', facts: ['nope']));
    await c.skillOps.savePattern(pattern('p-ev', evidence: ['nope']));
    await c.skillOps.savePattern(pattern('p-conf', confidence: 1.5));
    await c.skillOps.savePattern(
        pattern('p-time', from: t0.add(const Duration(days: 2)), to: t0));
    await c.skillOps
        .savePattern(pattern('p-sup', status: PatternStatus.confirmed));
    final r = await verify();
    expect(r.byRule('PT-1').single.entityId, 'p-fact');
    expect(r.byRule('PT-2').single.entityId, 'p-ev');
    expect(r.byRule('PT-3').single.entityId, 'p-conf');
    expect(r.byRule('PT-4').single.entityId, 'p-time');
    expect(r.byRule('PT-5').single.entityId, 'p-sup');
  });

  test('only the asked workspace is checked, and rules can be limited',
      () async {
    await c.facts.saveFact(fact('other', evidence: ['nope'], ws: 'w2'));
    expect((await verify()).violations, isEmpty);
    await c.facts.saveFact(fact('mine',
        evidence: ['nope'], occurredAt: t0.add(const Duration(days: 9))));
    final all = await verify();
    expect(all.countsByRule, {'FT-1': 1, 'FT-6': 1});
    expect((await verify({'FT-6'})).countsByRule, {'FT-6': 1});
  });

  test('FactGraphRuntime exposes the service', () {
    expect(FactGraphRuntime.inMemory().integrityService, isNotNull);
  });
}
