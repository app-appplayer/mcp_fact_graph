/// A conformance check for storages (storage contract §10): a host that
/// implements [FactGraphStorages] over its own database runs this against it
/// and gets a list of what holds and what does not.
///
/// It is written against the ports only, so it needs no test framework: call
/// [checkStorageConformance] from any test (`expect(report.failed, isEmpty)`)
/// or from a start-up self-check. It writes records with ids of the form
/// `conformance-...` in a workspace of its own and removes what it can; use a
/// scratch database.
library;

import '../domain/entities/candidate.dart';
import '../domain/entities/claim.dart';
import '../domain/entities/entity.dart';
import '../domain/entities/evidence.dart';
import '../domain/entities/fact.dart';
import '../domain/entities/fragment.dart';
import '../domain/entities/relation.dart';
import '../domain/entities/skill.dart';
import '../domain/entities/summary_node.dart';
import '../domain/entities/view.dart';
import '../graph/fact_edge.dart';
import '../ports/edge_storage_port.dart';
import '../ports/storage_port.dart';
import 'fact_graph_storages.dart';

class ConformanceCheck {
  const ConformanceCheck(this.name, this.passed, [this.error]);

  final String name;
  final bool passed;
  final String? error;

  @override
  String toString() => passed ? 'ok   $name' : 'FAIL $name: $error';
}

class ConformanceReport {
  const ConformanceReport(this.checks, [this.capabilities = const {}]);

  final List<ConformanceCheck> checks;

  /// The optional index capabilities the storages implement
  /// (`FactTermIndex`, `EntityNameIndex`, `EntityMentionIndex`,
  /// `FragmentLookup`) and the query narrowings they honour (`anyTerms`,
  /// `evidenceIds`). None is required; without them the engine reads more
  /// and gives the same answers, so a host sees here what it still pays for.
  final Map<String, bool> capabilities;

  List<ConformanceCheck> get failed => [
        for (final c in checks)
          if (!c.passed) c
      ];
  bool get passed => failed.isEmpty;

  @override
  String toString() => [
        ...checks,
        for (final e in capabilities.entries)
          '${e.value ? 'has ' : 'lacks'} ${e.key}',
      ].join('\n');
}

class _Fail implements Exception {
  _Fail(this.message);
  final String message;
}

void _expect(bool ok, String message) {
  if (!ok) throw _Fail(message);
}

/// Run the checks against [s]. [workspaceId] is the scratch workspace.
Future<ConformanceReport> checkStorageConformance(
  FactGraphStorages s, {
  String workspaceId = 'conformance-ws',
}) async {
  final results = <ConformanceCheck>[];
  final capabilities = <String, bool>{
    'FactTermIndex': s.facts is FactTermIndex,
    'EntityNameIndex': s.entities is EntityNameIndex,
    'EntityMentionIndex': s.entities is EntityMentionIndex,
    'FragmentLookup': s.evidence is FragmentLookup,
  };
  final t0 = DateTime.utc(2026, 1, 1);
  Future<void> check(String name, Future<void> Function() body) async {
    try {
      await body();
      results.add(ConformanceCheck(name, true));
    } on _Fail catch (e) {
      results.add(ConformanceCheck(name, false, e.message));
    } catch (e) {
      results.add(ConformanceCheck(name, false, 'threw $e'));
    }
  }

  Evidence evidence(String id,
          {String content = 'content', String hash = 'h'}) =>
      Evidence(
          evidenceId: id,
          workspaceId: workspaceId,
          sourceType: EvidenceSourceType.text,
          content: content,
          contentHash: hash,
          source: const SourceInfo(name: 'conformance'),
          createdAt: t0,
          ingestedAt: t0);

  // ---- evidence ------------------------------------------------------------------
  await check('evidence: save, get, query by workspace, delete', () async {
    await s.evidence.saveEvidence(evidence('conformance-e1'));
    final got = await s.evidence.getEvidence('conformance-e1');
    _expect(got != null && got.content == 'content',
        'saved evidence is not returned');
    _expect(await s.evidence.getEvidence('conformance-missing') == null,
        'a missing evidence must read as null');
    final list =
        await s.evidence.queryEvidence(EvidenceQuery(workspaceId: workspaceId));
    _expect(list.any((e) => e.evidenceId == 'conformance-e1'),
        'query by workspace misses it');
    final other = await s.evidence
        .queryEvidence(EvidenceQuery(workspaceId: '$workspaceId-other'));
    _expect(!other.any((e) => e.evidenceId == 'conformance-e1'),
        'query leaks across workspaces');
    await s.evidence.deleteEvidence('conformance-e1');
    _expect(await s.evidence.getEvidence('conformance-e1') == null,
        'delete did not delete');
    await s.evidence.deleteEvidence('conformance-missing'); // must not throw
  });
  await check('evidence: content is immutable (tier 0)', () async {
    await s.evidence.saveEvidence(evidence('conformance-e2'));
    var refused = false;
    try {
      await s.evidence.saveEvidence(
          evidence('conformance-e2', content: 'changed', hash: 'h2'));
    } catch (_) {
      refused = true;
    }
    _expect(refused, 'saving different content over evidence must be refused');
    _expect(
        (await s.evidence.getEvidence('conformance-e2'))!.content == 'content',
        'a refused save changed the stored content');
    await s.evidence.deleteEvidence('conformance-e2');
  });
  await check('fragments: saved with the evidence, replaced by id', () async {
    await s.evidence.saveEvidence(evidence('conformance-e3'));
    Fragment f(double c) => Fragment(
        fragmentId: 'conformance-f1',
        workspaceId: workspaceId,
        evidenceId: 'conformance-e3',
        confidence: c,
        createdAt: t0);
    await s.evidence.saveFragments([f(0.5)]);
    await s.evidence.saveFragments([f(0.9)]);
    final got = await s.evidence.getFragments('conformance-e3');
    _expect(got.length == 1,
        'a fragment saved twice must be one (found ${got.length})');
    _expect(got.single.confidence == 0.9, 'the later save must win');
    await s.evidence.deleteEvidence('conformance-e3');
  });

  // ---- candidates and facts ------------------------------------------------------------
  await check('candidates: round trip, replace, delete, workspace isolation',
      () async {
    Candidate c(String note) => Candidate(
        candidateId: 'conformance-c1',
        workspaceId: workspaceId,
        objectType: 'note',
        confidence: 1,
        metadata: {'note': note},
        createdAt: t0,
        updatedAt: t0);
    await s.candidates.saveCandidate(c('a'));
    await s.candidates.saveCandidate(c('b'));
    _expect(
        (await s.candidates.getCandidate('conformance-c1'))!.metadata['note'] ==
            'b',
        'saving again must replace');
    final mine = await s.candidates
        .queryCandidates(CandidateQuery(workspaceId: workspaceId));
    _expect(mine.where((x) => x.candidateId == 'conformance-c1').length == 1,
        'one candidate must be listed once');
    final other = await s.candidates
        .queryCandidates(CandidateQuery(workspaceId: '$workspaceId-other'));
    _expect(!other.any((x) => x.candidateId == 'conformance-c1'),
        'query leaks across workspaces');
    await s.candidates.deleteCandidate('conformance-c1');
    _expect(await s.candidates.getCandidate('conformance-c1') == null,
        'delete did not delete');
  });
  await check('facts: round trip, by entity, asOf snapshot (RP-1)', () async {
    Fact f(String id, DateTime created, {List<String> entities = const []}) =>
        Fact(
            factId: id,
            workspaceId: workspaceId,
            factType: 'note',
            summary: id,
            occurredAt: t0,
            candidateId: 'c',
            entityRefs: entities,
            createdAt: created);
    await s.facts
        .saveFact(f('conformance-f-old', t0, entities: ['conformance-ent']));
    await s.facts.saveFact(f(
        'conformance-f-new', t0.add(const Duration(days: 10)),
        entities: ['conformance-ent']));
    _expect(
        (await s.facts.getFact('conformance-f-old'))!.summary ==
            'conformance-f-old',
        'saved fact is not returned');
    final byEntity = await s.facts.getFactsForEntity('conformance-ent');
    _expect(byEntity.length == 2,
        'facts by entity returned ${byEntity.length}, not 2');
    final snapshot = await s.facts.queryFacts(FactQuery(
        workspaceId: workspaceId, asOf: t0.add(const Duration(days: 1))));
    final ids = snapshot.map((x) => x.factId);
    _expect(
        ids.contains('conformance-f-old') && !ids.contains('conformance-f-new'),
        'asOf must hide facts recorded later');
    final a = (await s.facts.queryFacts(FactQuery(workspaceId: workspaceId)))
        .map((x) => x.factId)
        .toList();
    final b = (await s.facts.queryFacts(FactQuery(workspaceId: workspaceId)))
        .map((x) => x.factId)
        .toList();
    _expect('$a' == '$b', 'the same query must return the same order (RP-4)');
    await s.facts.deleteFact('conformance-f-old');
    await s.facts.deleteFact('conformance-f-new');
  });

  await check('facts: by entity ids, newest first with a limit, term filter',
      () async {
    Fact f(String id, int day, String entity) => Fact(
        factId: id,
        workspaceId: workspaceId,
        factType: 'note',
        summary: 'conformance kiwi $id',
        occurredAt: t0,
        candidateId: 'c',
        entityRefs: [entity],
        createdAt: t0.add(Duration(days: day)));
    await s.facts.saveFact(f('conformance-q1', 1, 'conformance-ea'));
    await s.facts.saveFact(f('conformance-q2', 2, 'conformance-eb'));
    await s.facts.saveFact(f('conformance-q3', 3, 'conformance-ea'));
    final byEntities = await s.facts.queryFacts(
        FactQuery(workspaceId: workspaceId, entityIds: ['conformance-ea']));
    _expect(
        byEntities
                .map((x) => x.factId)
                .toSet()
                .containsAll({'conformance-q1', 'conformance-q3'}) &&
            !byEntities.any((x) => x.factId == 'conformance-q2'),
        'entityIds must return the facts of those entities only');
    final newest = await s.facts.queryFacts(
        FactQuery(workspaceId: workspaceId, newestFirst: true, limit: 2));
    _expect(
        newest.length == 2 &&
            newest[0].factId == 'conformance-q3' &&
            newest[1].factId == 'conformance-q2',
        'newestFirst with a limit must return the latest saved facts, latest first');
    final paged = await s.facts.queryFacts(FactQuery(
        workspaceId: workspaceId, newestFirst: true, limit: 1, offset: 1));
    _expect(paged.length == 1 && paged.single.factId == 'conformance-q2',
        'newestFirst must apply offset after the order');
    final terms = await s.facts
        .queryFacts(FactQuery(workspaceId: workspaceId, anyTerms: {'kiwi'}));
    _expect(
        {'conformance-q1', 'conformance-q2', 'conformance-q3'}
            .every((id) => terms.any((x) => x.factId == id)),
        'anyTerms must not drop a fact that has one of the terms');
    // Narrowing by terms and by evidence is optional; what the store does is
    // reported as a capability.
    capabilities['anyTerms narrowing'] = !(await s.facts.queryFacts(FactQuery(
            workspaceId: workspaceId, anyTerms: {'conformance-no-such-term'})))
        .any((x) => x.factId.startsWith('conformance-q'));
    await s.facts.saveFact(Fact(
        factId: 'conformance-q4',
        workspaceId: workspaceId,
        factType: 'note',
        summary: 'cites',
        occurredAt: t0,
        candidateId: 'c',
        evidenceRefs: const ['conformance-ev-x'],
        createdAt: t0));
    final cited = await s.facts.queryFacts(FactQuery(
        workspaceId: workspaceId, evidenceIds: const ['conformance-ev-x']));
    _expect(cited.any((x) => x.factId == 'conformance-q4'),
        'evidenceIds must not drop a fact that cites the evidence');
    capabilities['evidenceIds narrowing'] =
        !cited.any((x) => x.factId != 'conformance-q4');
    // Term document counts are optional; a store that has them must count
    // the facts that hold the term and the facts in the workspace.
    final frequency = s.facts;
    if (frequency is FactTermFrequency) {
      final counted = await (frequency as FactTermFrequency).termDocumentCounts(
          {'kiwi', 'conformance-no-such-term'},
          workspaceId: workspaceId);
      capabilities['FactTermFrequency'] = counted != null;
      if (counted != null) {
        _expect(
            counted.counts['kiwi'] == 3 &&
                !counted.counts.containsKey('conformance-no-such-term') &&
                counted.total >= 4,
            'termDocumentCounts must count the facts that hold each term and '
            'the facts of the workspace');
      }
    } else {
      capabilities['FactTermFrequency'] = false;
    }
    for (final id in [
      'conformance-q1',
      'conformance-q2',
      'conformance-q3',
      'conformance-q4'
    ]) {
      await s.facts.deleteFact(id);
    }
  });
  await check('entities: names found in a text', () async {
    Entity e(String id, String name, EntityStatus st) => Entity(
        entityId: id,
        workspaceId: workspaceId,
        type: 'person',
        canonicalName: name,
        status: st,
        createdAt: t0,
        updatedAt: t0);
    await s.entities.saveEntity(
        e('conformance-n1', 'Conformance Kim', EntityStatus.active));
    await s.entities.saveEntity(
        e('conformance-n2', 'Conformance Lee', EntityStatus.merged));
    final found = await findEntitiesMentionedIn(
        s.entities, 'did conformance kim and conformance lee meet?',
        workspaceId: workspaceId);
    _expect(
        found.any((x) => x.entityId == 'conformance-n1') &&
            !found.any((x) => x.entityId == 'conformance-n2'),
        'a name in the text finds its active entity, not a merged one');
    final inside = await findEntitiesMentionedIn(
        s.entities, 'the conformance kimchi was good',
        workspaceId: workspaceId);
    _expect(!inside.any((x) => x.entityId == 'conformance-n1'),
        'a name inside a longer word is not a mention');
    final none = await findEntitiesMentionedIn(s.entities, 'conformance kim',
        workspaceId: '$workspaceId-other');
    _expect(none.isEmpty, 'the mention search leaks across workspaces');
    await s.entities.deleteEntity('conformance-n1');
    await s.entities.deleteEntity('conformance-n2');
  });
  await check('candidates: by several statuses', () async {
    Candidate c(String id, CandidateStatus st) => Candidate(
        candidateId: id,
        workspaceId: workspaceId,
        objectType: 'note',
        confidence: 1,
        status: st,
        createdAt: t0,
        updatedAt: t0);
    await s.candidates.saveCandidate(c('conformance-s1', CandidateStatus.open));
    await s.candidates
        .saveCandidate(c('conformance-s2', CandidateStatus.qualifying));
    await s.candidates
        .saveCandidate(c('conformance-s3', CandidateStatus.rejected));
    final got = await s.candidates.queryCandidates(CandidateQuery(
        workspaceId: workspaceId,
        statuses: {CandidateStatus.open, CandidateStatus.qualifying}));
    _expect(
        got
                .map((x) => x.candidateId)
                .toSet()
                .containsAll({'conformance-s1', 'conformance-s2'}) &&
            !got.any((x) => x.candidateId == 'conformance-s3'),
        'statuses must return the candidates in any of them only');
    for (final id in ['conformance-s1', 'conformance-s2', 'conformance-s3']) {
      await s.candidates.deleteCandidate(id);
    }
  });

  // ---- relations, views, context ---------------------------------------------------------
  await check('relations: by entity and by workspace', () async {
    await s.relations.saveRelation(Relation(
        relationId: 'conformance-r1',
        fromEntityId: 'conformance-a',
        toEntityId: 'conformance-b',
        relationType: 'knows',
        workspaceId: workspaceId,
        createdAt: t0));
    _expect(
        (await s.relations.getRelationsForEntity('conformance-b')).length == 1,
        'a relation must be found from either end');
    _expect(
        (await s.relations
                .queryRelations(RelationQuery(workspaceId: workspaceId)))
            .any((r) => r.relationId == 'conformance-r1'),
        'query by workspace misses the relation');
    await s.relations.deleteRelation('conformance-r1');
    _expect(await s.relations.getRelation('conformance-r1') == null,
        'delete did not delete');
  });
  await check('views: round trip and delete', () async {
    await s.views.saveView(View(
        viewId: 'conformance-v1',
        workspaceId: workspaceId,
        viewType: 'basic',
        title: 't',
        period: ViewPeriod(start: t0, end: t0.add(const Duration(days: 1))),
        scope: 'all',
        computedAt: t0,
        asOf: t0));
    _expect(await s.views.getView('conformance-v1') != null,
        'saved view is not returned');
    await s.views.deleteView('conformance-v1');
    _expect(await s.views.getView('conformance-v1') == null,
        'delete did not delete');
  });
  await check('claims and summaries: round trip, pending claims', () async {
    await s.context.saveClaim(VerifiableClaim(
        claimId: 'conformance-cl1',
        workspaceId: workspaceId,
        statement: 'x',
        createdAt: t0));
    _expect(
        (await s.context.getPendingClaims())
            .any((c) => c.claimId == 'conformance-cl1'),
        'a pending claim must be listed');
    await s.context.saveSummaryNode(SummaryNode(
        summaryId: 'conformance-s1',
        workspaceId: workspaceId,
        summaryText: 't',
        coversFactIds: const [],
        asOf: t0,
        policyVersion: '1',
        scope: const SummaryScope(scopeType: 'topic'),
        createdAt: t0,
        updatedAt: t0));
    _expect(await s.context.getSummaryNode('conformance-s1') != null,
        'saved summary is not returned');
    _expect(
        (await s.context
                .querySummaryNodes(SummaryNodeQuery(workspaceId: workspaceId)))
            .any((n) => n.summaryId == 'conformance-s1'),
        'query by workspace misses the summary');
  });
  await check('skills: round trip and replace', () async {
    Skill sk(String name) => Skill(
        skillId: 'conformance-sk1',
        workspaceId: workspaceId,
        name: name,
        description: 'd',
        createdAt: t0,
        updatedAt: t0);
    await s.skillOps.saveSkill(sk('one'));
    await s.skillOps.saveSkill(sk('two'));
    _expect((await s.skillOps.getSkill('conformance-sk1'))!.name == 'two',
        'saving must replace');
    _expect(await s.skillOps.getSkill('conformance-nope') == null,
        'a missing skill reads as null');
  });
  await check('edges: round trip, query by node and type, delete', () async {
    final e = FactEdge(
        id: 'conformance-edge1',
        type: EdgeType.supports,
        sourceId: 'conformance-x',
        targetId: 'conformance-y');
    await s.edges.saveEdge(e, workspaceId: workspaceId);
    _expect((await s.edges.edgesOf('conformance-y')).length == 1,
        'edgesOf misses the edge');
    _expect(
        (await s.edges.queryEdges(const EdgeQuery(
                    type: EdgeType.supports, sourceId: 'conformance-x')))
                .length ==
            1,
        'query by type and source misses the edge');
    await s.edges.deleteEdge('conformance-edge1');
    _expect(await s.edges.getEdge('conformance-edge1') == null,
        'delete did not delete');
  });
  return ConformanceReport(results, capabilities);
}
