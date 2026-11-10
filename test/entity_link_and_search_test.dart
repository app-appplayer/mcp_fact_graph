// Behaviour pinned by the entity-link / multilingual-search work: the fact is
// written once with its entities, names and aliases are found through an
// index, retrieval and context selection understand Korean/Japanese/Chinese,
// merging re-points facts and relations, and indexed fact queries return what
// a full scan would.

import 'package:mcp_bundle/mcp_bundle.dart' as b;
import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:mcp_fact_graph/src/ports/storage_port.dart'
    show EntityQuery, FactQuery;
import 'package:test/test.dart';

/// Counts writes so "the fact is stored once" is observable.
class _CountingFactStorage extends InMemoryFactStorage {
  int saves = 0;

  @override
  Future<void> saveFact(Fact fact) {
    saves++;
    return super.saveFact(fact);
  }
}

Fact _fact(
  String id, {
  String ws = 'w1',
  String type = 'note',
  String summary = 'text',
  List<String> refs = const [],
  DateTime? at,
  FactStatus status = FactStatus.confirmed,
  String? supersedes,
}) {
  final t = at ?? DateTime(2026, 1, 1);
  return Fact(
    factId: id,
    workspaceId: ws,
    factType: type,
    summary: summary,
    occurredAt: t,
    candidateId: 'c',
    createdAt: t,
    status: status,
    entityRefs: refs,
    supersedes: supersedes,
  );
}

Entity _entity(
  String id, {
  String ws = 'w1',
  String name = 'Name',
  List<String> aliases = const [],
  String type = 'person',
}) {
  final now = DateTime(2026, 1, 1);
  return Entity(
    entityId: id,
    workspaceId: ws,
    type: type,
    canonicalName: name,
    aliases: aliases,
    createdAt: now,
    updatedAt: now,
  );
}

Candidate _candidate(
  String id, {
  String ws = 'w1',
  Map<String, CandidateField> fields = const {},
  List<EntityLink> links = const [],
}) {
  final now = DateTime(2026, 1, 1);
  return Candidate(
    candidateId: id,
    workspaceId: ws,
    objectType: 'person',
    status: CandidateStatus.open,
    fragmentIds: const [],
    fields: fields,
    confidence: 0.9,
    createdAt: now,
    updatedAt: now,
    links: links,
  );
}

void main() {
  group('TextTerms', () {
    test('English words are lower-cased whole terms', () {
      expect(TextTerms.of('Shipping, INCLUDED! 2 items'),
          {'shipping', 'included', '2', 'items'});
    });

    test('Hangul, kana and Han runs become bigrams', () {
      expect(TextTerms.of('배송비는 포함'), {'배송', '송비', '비는', '포함'});
      expect(TextTerms.of('配送料込み'), {'配送', '送料', '料込', '込み'});
      expect(TextTerms.of('运费包含'), {'运费', '费包', '包含'});
    });

    test('a lone CJK character is its own term', () {
      expect(TextTerms.of('a 값 b'), {'a', '값', 'b'});
    });

    test('mixed text keeps both kinds of term', () {
      expect(TextTerms.of('Wi-Fi 비밀번호'), {'wi', 'fi', '비밀', '밀번', '번호'});
    });

    test('overlap is the matched share of the query and 0 for empty sides', () {
      final q = TextTerms.of('배송비는 포함입니다');
      expect(TextTerms.overlap(q, TextTerms.of('배송비는 포함입니다')), 1.0);
      expect(TextTerms.overlap(q, TextTerms.of('unrelated')), 0.0);
      expect(TextTerms.overlap(<String>{}, TextTerms.of('x')), 0.0);
    });
  });

  group('retrieval and context', () {
    late FactGraphRuntime rt;
    setUp(() => rt = FactGraphRuntime.inMemory(defaultWorkspaceId: 'w1'));

    Future<void> write(String id, String summary, {String ws = 'w1'}) =>
        rt.facts.writeFacts([
          b.FactRecord(
            id: id,
            workspaceId: ws,
            type: 'note',
            content: {'summary': summary},
            createdAt: DateTime(2026, 1, 1),
          ),
        ]);

    test('a Korean query matches Korean facts; unrelated facts score nothing',
        () async {
      await write('ko', '배송비는 포함입니다');
      await write('en', 'Shipping is included');
      final ko = await rt.retrieval.queryKnowledge('배송비는 포함입니다');
      expect(ko.passages.map((p) => p.id), ['ko']);
      final en = await rt.retrieval.queryKnowledge('shipping included');
      expect(en.passages.map((p) => p.id), ['en']);
    });

    test('Japanese and Chinese queries match their own language', () async {
      await write('ja', '配送料は込みです');
      await write('zh', '运费已包含');
      expect(
          (await rt.retrieval.queryKnowledge('配送料')).passages.map((p) => p.id),
          ['ja']);
      expect(
          (await rt.retrieval.queryKnowledge('运费包含')).passages.map((p) => p.id),
          ['zh']);
    });

    test('a matching fact is found past the first N stored facts', () async {
      for (var i = 0; i < 120; i++) {
        await write('filler$i', 'filler number $i');
      }
      await write('target', '배송비는 포함입니다');
      final r = await rt.retrieval.queryKnowledge('배송비는 포함입니다', maxResults: 5);
      expect(r.passages.map((p) => p.id), ['target']);
    });

    test('context holds only the requested workspace and ranks by relevance',
        () async {
      await write('a-old', 'unrelated gardening note', ws: 'w1');
      await write('a-hit', 'refund policy is thirty days', ws: 'w1');
      await write('b-hit', 'refund policy elsewhere', ws: 'w2');
      final c = await rt.contextBundle.buildContextBundle(
          const b.ContextBundleRequest(
              workspaceId: 'w1', query: 'refund policy'));
      final ids = c.events.map((e) => e.id).toList();
      expect(ids, isNot(contains('b-hit')));
      expect(ids.first, 'a-hit');
      expect(ids, contains('a-old'));
    });
  });

  group('entity names', () {
    late InMemoryStorageContainer c;
    setUp(() => c = InMemoryStorageContainer());

    test('exact lookup matches canonical name and alias, normalised', () async {
      await c.entities
          .saveEntity(_entity('e1', name: 'Kim  Minsu', aliases: ['민수']));
      expect((await c.entities.findByExactName('  kim minsu ')).single.entityId,
          'e1');
      expect((await c.entities.findByExactName('민수')).single.entityId, 'e1');
      expect(await c.entities.findByExactName('Kim'), isEmpty);
    });

    test('exact lookup respects workspace and type', () async {
      await c.entities.saveEntity(_entity('e1', ws: 'w1', name: 'Acme'));
      await c.entities
          .saveEntity(_entity('e2', ws: 'w2', name: 'Acme', type: 'org'));
      expect(
          (await c.entities.findByExactName('acme', workspaceId: 'w2'))
              .single
              .entityId,
          'e2');
      expect(
          await c.entities
              .findByExactName('acme', workspaceId: 'w1', type: 'org'),
          isEmpty);
    });

    test('partial search sees aliases', () async {
      await c.entities
          .saveEntity(_entity('e1', name: 'Alexander', aliases: ['Sasha']));
      expect((await c.entities.findByName('sash')).single.entityId, 'e1');
      final q =
          await c.entities.queryEntities(EntityQuery(namePattern: 'sash'));
      expect(q.single.entityId, 'e1');
    });

    test('the index follows renames and deletes', () async {
      await c.entities.saveEntity(_entity('e1', name: 'Old', aliases: ['A']));
      await c.entities.saveEntity(_entity('e1', name: 'New'));
      expect(await c.entities.findByExactName('old'), isEmpty);
      expect(await c.entities.findByExactName('a'), isEmpty);
      expect((await c.entities.findByExactName('new')).single.entityId, 'e1');
      await c.entities.deleteEntity('e1');
      expect(await c.entities.findByExactName('new'), isEmpty);
    });

    test('the generic helper scans a store without a name index', () async {
      final plain = _PlainEntityStorage(c.entities);
      await c.entities.saveEntity(_entity('e1', name: 'Zed', aliases: ['Z']));
      expect((await findEntitiesByExactName(plain, 'z')).single.entityId, 'e1');
    });

    test(
        'ExactNameEntityResolver resolves, prefers the hinted type, or creates',
        () async {
      await c.entities.saveEntity(_entity('p', name: 'Jin', type: 'person'));
      await c.entities.saveEntity(_entity('o', name: 'Jin', type: 'org'));
      final r = ExactNameEntityResolver(entities: c.entities);
      final hit = await r.resolve(const EntityResolutionInput(
          name: 'jin', typeHint: 'org', workspaceId: 'w1'));
      expect(hit.entityId, 'o');
      expect(hit.shouldCreate, isFalse);
      expect(hit.alternatives.single.entityId, 'p');
      final miss = await r.resolve(
          const EntityResolutionInput(name: 'Nobody', workspaceId: 'w1'));
      expect(miss.entityId, isNull);
      expect(miss.shouldCreate, isTrue);
    });
  });

  group('FactGraphService entity work', () {
    late InMemoryStorageContainer c;
    late _CountingFactStorage facts;
    late FactGraphService service;

    setUp(() {
      c = InMemoryStorageContainer();
      facts = _CountingFactStorage();
      service = FactGraphService(
        candidateStorage: c.candidates,
        entityStorage: c.entities,
        factStorage: facts,
        viewStorage: c.views,
        entityResolver: ExactNameEntityResolver(entities: c.entities),
        relationStorage: c.relations,
      );
    });

    test('resolveOrCreateEntity returns one entity per name and adds aliases',
        () async {
      final a = await service.resolveOrCreateEntity(
          workspaceId: 'w1', name: 'Acme Corp', type: 'org');
      final b = await service.resolveOrCreateEntity(
          workspaceId: 'w1', name: ' acme  corp', aliases: ['ACME']);
      expect(b.entityId, a.entityId);
      expect(b.aliases, ['ACME']);
      final other = await service.resolveOrCreateEntity(
          workspaceId: 'w2', name: 'Acme Corp');
      expect(other.entityId, isNot(a.entityId));
      expect(() => service.resolveOrCreateEntity(workspaceId: 'w1', name: '  '),
          throwsArgumentError);
    });

    test('confirmCandidate writes the fact once with links and resolved entity',
        () async {
      final person = await service.resolveOrCreateEntity(
          workspaceId: 'w1', name: 'Dana', type: 'person');
      final org = await service.resolveOrCreateEntity(
          workspaceId: 'w1', name: 'Initech', type: 'org');
      await c.candidates.saveCandidate(_candidate(
        'c1',
        fields: {
          'name': const CandidateField(
              value: 'Dana', confidence: 1, sourceFragmentId: 'f'),
        },
        links: [EntityLink(entityId: org.entityId, role: 'employer')],
      ));

      final result = await service.confirmCandidate('c1');

      expect(facts.saves, 1);
      final fact = (await facts.getFact(result.factId!))!;
      expect(fact.entityRefs, unorderedEquals([org.entityId, person.entityId]));
      expect(result.entityId, person.entityId);
      expect((await facts.getFactsForEntity(org.entityId)).single.factId,
          result.factId!);
      final saved = (await c.candidates.getCandidate('c1'))!;
      expect(saved.links.single.status, LinkStatus.confirmed);
      expect(saved.status, CandidateStatus.confirmed);
    });

    test('confirmCandidate with links and no resolver still links the fact',
        () async {
      final plain = FactGraphService(
        candidateStorage: c.candidates,
        entityStorage: c.entities,
        factStorage: facts,
        viewStorage: c.views,
      );
      await c.candidates.saveCandidate(_candidate('c2',
          links: const [EntityLink(entityId: 'e9', role: 'x')]));
      final result = await plain.confirmCandidate('c2');
      expect((await facts.getFact(result.factId!))!.entityRefs, ['e9']);
      expect(facts.saves, 1);
    });

    test('merge re-points facts and relations; the absorbed entity is merged',
        () async {
      final keep =
          await service.resolveOrCreateEntity(workspaceId: 'w1', name: 'Keep');
      final gone = await service.resolveOrCreateEntity(
          workspaceId: 'w1', name: 'Gone', aliases: ['G']);
      final other =
          await service.resolveOrCreateEntity(workspaceId: 'w1', name: 'Other');
      await facts.saveFact(_fact('f1', refs: [gone.entityId, keep.entityId]));
      await facts.saveFact(_fact('f2', refs: [gone.entityId]));
      await c.relations.saveRelation(Relation(
        relationId: 'r1',
        fromEntityId: gone.entityId,
        toEntityId: other.entityId,
        relationType: 'knows',
        status: RelationStatus.confirmed,
        createdAt: DateTime(2026, 1, 1),
      ));

      final merged = await service.mergeEntities(
          survivingId: keep.entityId, absorbedId: gone.entityId);

      expect(merged.aliases, containsAll(['Gone', 'G']));
      expect((await c.entities.getEntity(gone.entityId))!.status,
          EntityStatus.merged);
      expect((await facts.getFact('f1'))!.entityRefs, [keep.entityId]);
      expect((await facts.getFact('f2'))!.entityRefs, [keep.entityId]);
      expect(await facts.getFactsForEntity(gone.entityId), isEmpty);
      expect((await facts.getFactsForEntity(keep.entityId)).length, 2);
      final r = (await c.relations.getRelation('r1'))!;
      expect(r.fromEntityId, keep.entityId);
      expect(r.toEntityId, other.entityId);
      await expectLater(
          service.mergeEntities(survivingId: 'nope', absorbedId: keep.entityId),
          throwsStateError);
    });

    test('related entities follow relations; confirmation is recorded',
        () async {
      final a =
          await service.resolveOrCreateEntity(workspaceId: 'w1', name: 'A');
      final bb =
          await service.resolveOrCreateEntity(workspaceId: 'w1', name: 'B');
      final cc =
          await service.resolveOrCreateEntity(workspaceId: 'w1', name: 'C');
      Relation rel(String id, String from, String to, RelationStatus s) =>
          Relation(
            relationId: id,
            fromEntityId: from,
            toEntityId: to,
            relationType: 'works_with',
            status: s,
            createdAt: DateTime(2026, 1, 1),
          );
      await c.relations.saveRelation(
          rel('r1', a.entityId, bb.entityId, RelationStatus.proposed));
      await c.relations.saveRelation(
          rel('r2', cc.entityId, a.entityId, RelationStatus.confirmed));

      expect(
          (await service.getRelatedEntities(a.entityId)).map((e) => e.entityId),
          unorderedEquals([bb.entityId, cc.entityId]));
      expect(
          (await service.getRelatedEntities(a.entityId, confirmedOnly: true))
              .map((e) => e.entityId),
          [cc.entityId]);
      expect((await c.entities.getRelated(a.entityId)).length, 2);

      final confirmed =
          await service.confirmRelation('r1', confirmedBy: 'reviewer');
      expect(confirmed.status, RelationStatus.confirmed);
      expect(confirmed.attributes['confirmedBy'], 'reviewer');
      expect(confirmed.attributes['confirmedAt'], isA<String>());
      expect(
          (await service.getRelatedEntities(a.entityId, confirmedOnly: true))
              .length,
          2);
      await expectLater(service.confirmRelation('missing'), throwsStateError);
    });

    test('linkEntity through the port stores a proposal', () async {
      final port = EntitiesPortAdapter(
        factGraphService: service,
        entityStoragePort: c.entities,
        relationStoragePort: c.relations,
        defaultWorkspaceId: 'w1',
      );
      final e1 =
          await service.resolveOrCreateEntity(workspaceId: 'w1', name: 'One');
      final e2 =
          await service.resolveOrCreateEntity(workspaceId: 'w1', name: 'Two');
      await port.linkEntity(e1.entityId, e2.entityId, 'knows');
      expect(
          (await service.getRelatedEntities(e1.entityId, confirmedOnly: true))
              .length,
          0);
      expect((await service.getRelatedEntities(e1.entityId)).length, 1);
    });
  });

  group('indexed fact queries equal a full scan', () {
    test('every filter combination, order, and re-saved facts', () async {
      final store = InMemoryFactStorage();
      final all = <Fact>[];
      for (var i = 0; i < 60; i++) {
        final f = _fact(
          'f$i',
          ws: 'w${i % 3}',
          type: 't${i % 4}',
          refs: [if (i % 5 == 0) 'e1', if (i % 7 == 0) 'e2'],
          at: DateTime(2026, 1, 1).add(Duration(days: i)),
          status: i % 6 == 0 ? FactStatus.archived : FactStatus.confirmed,
        );
        all.add(f);
        await store.saveFact(f);
      }
      // Move some facts between workspace, type and entities.
      for (final i in [3, 10, 20]) {
        final moved = _fact(
          'f$i',
          ws: 'w2',
          type: 't1',
          refs: ['e2'],
          at: all[i].createdAt,
        );
        all[i] = moved;
        await store.saveFact(moved);
      }

      List<String> scan(FactQuery q) => [
            for (final f in all)
              if ((q.workspaceId == null || f.workspaceId == q.workspaceId) &&
                  (q.factType == null || f.factType == q.factType) &&
                  (q.status == null || f.status == q.status) &&
                  (q.entityIds == null ||
                      q.entityIds!.isEmpty ||
                      f.entityRefs.any(q.entityIds!.contains)))
                f.factId,
          ];

      final queries = [
        const FactQuery(),
        const FactQuery(workspaceId: 'w1'),
        const FactQuery(factType: 't2'),
        const FactQuery(workspaceId: 'w2', factType: 't1'),
        const FactQuery(entityIds: ['e1']),
        const FactQuery(entityIds: ['e1', 'e2'], workspaceId: 'w0'),
        const FactQuery(workspaceId: 'none'),
        const FactQuery(status: FactStatus.confirmed, workspaceId: 'w1'),
      ];
      for (final q in queries) {
        expect(
            (await store.queryFacts(q)).map((f) => f.factId).toList(), scan(q),
            reason: 'query ${q.workspaceId}/${q.factType}/${q.entityIds}');
      }
    });

    test('deleting a fact removes it from every index', () async {
      final store = InMemoryFactStorage();
      await store.saveFact(_fact('a', refs: ['e1']));
      await store.deleteFact('a');
      expect(
          await store.queryFacts(const FactQuery(workspaceId: 'w1')), isEmpty);
      expect(await store.getFactsForEntity('e1'), isEmpty);
      await store.saveFact(_fact('a', ws: 'w9'));
      expect(
          (await store.queryFacts(const FactQuery(workspaceId: 'w9'))).length,
          1);
    });

    test('point-in-time reads still hide superseded facts', () async {
      final store = InMemoryFactStorage();
      final t0 = DateTime(2026, 1, 1);
      await store.saveFact(_fact('old', at: t0));
      await store.saveFact(
          _fact('new', at: t0.add(const Duration(days: 2)), supersedes: 'old'));
      expect(
          (await store.queryFacts(FactQuery(
                  workspaceId: 'w1', asOf: t0.add(const Duration(days: 1)))))
              .map((f) => f.factId),
          ['old']);
      expect(
          (await store.queryFacts(FactQuery(
                  workspaceId: 'w1', asOf: t0.add(const Duration(days: 3)))))
              .map((f) => f.factId),
          ['new']);
    });
  });
}

/// An entity store that does not offer a name index.
class _PlainEntityStorage implements EntityStoragePort {
  final InMemoryEntityStorage _inner;
  _PlainEntityStorage(this._inner);

  @override
  Future<void> saveEntity(Entity entity) => _inner.saveEntity(entity);
  @override
  Future<Entity?> getEntity(String id) => _inner.getEntity(id);
  @override
  Future<List<Entity>> queryEntities(EntityQuery q) => _inner.queryEntities(q);
  @override
  Future<List<Entity>> findByName(String q) => _inner.findByName(q);
  @override
  Future<List<Entity>> getRelated(String id) => _inner.getRelated(id);
  @override
  Future<void> deleteEntity(String id) => _inner.deleteEntity(id);
}
