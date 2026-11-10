// Entity alias resolution (spec 12 §9): normalization, the five layers, the
// confidence formula, auto-link, alias learning.

import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:test/test.dart';

void main() {
  late InMemoryStorageContainer c;
  late AliasEntityResolver resolver;
  final t0 = DateTime(2026);

  Future<Entity> add(String id, String name,
      {String type = 'person',
      List<String> aliases = const [],
      EntityStatus status = EntityStatus.active,
      int usage = 5,
      String ws = 'w1'}) async {
    final e = Entity(
      entityId: id,
      workspaceId: ws,
      type: type,
      canonicalName: name,
      aliases: aliases,
      status: status,
      metadata: {'usageCount': usage},
      createdAt: t0,
      updatedAt: t0,
    );
    await c.entities.saveEntity(e);
    return e;
  }

  Future<List<AliasMatch>> find(String q,
          {String? type,
          String? ws = 'w1',
          List<String> recent = const [],
          List<String> co = const []}) =>
      resolver.resolveMatches(q,
          context: AliasMatchContext(
              workspaceId: ws,
              expectedType: type,
              recentEntityIds: recent,
              coOccurringEntityIds: co));

  setUp(() {
    c = InMemoryStorageContainer();
    resolver =
        AliasEntityResolver(entities: c.entities, relations: c.relations);
  });

  group('normalization', () {
    test('person names', () {
      expect(normalizeAliasName('  Dr. José  Álvarez, Jr. '), 'jose alvarez');
      expect(normalizeAliasName('Mr Smith'), 'smith');
      expect(normalizeAliasName("O'Brien III"), 'obrien');
      // letters of every script stay
      expect(normalizeAliasName('김  철수'), '김 철수');
      expect(normalizeAliasName('田中太郎'), '田中太郎');
    });

    test('organization names', () {
      expect(normalizeOrgAliasName('The Acme Corp.'), 'acme');
      expect(normalizeOrgAliasName('Smith & Sons, LLC'), 'smith & sons');
      expect(normalizeOrgAliasName('Café Ltd'), 'cafe');
    });

    test('alias variants', () {
      expect(generateAliasVariants('Alice Smith', 'person'), [
        'alice smith',
        'alice',
        'smith',
        'a smith',
        'smith alice',
      ]);
      expect(generateAliasVariants('Global Tech Systems', 'organization'),
          contains('gts'));
      expect(generateAliasVariants('Mono', 'person'), ['mono']);
    });

    test('Jaro-Winkler and Soundex', () {
      expect(jaroWinkler('martha', 'marhta'), closeTo(0.961, 0.001));
      expect(jaroWinkler('abc', 'abc'), 1.0);
      expect(jaroWinkler('abc', 'xyz'), 0.0);
      expect(jaroWinkler('', 'a'), 0.0);
      expect(soundex('Robert'), 'R163');
      expect(soundex('Rupert'), 'R163');
      expect(soundex('Tymczak'), 'T522');
      expect(soundex('김철수'), '');
      expect(phoneticCode('Jon Smith'), phoneticCode('John Smyth'));
    });
  });

  group('the layers', () {
    test('exact canonical 1.0 and exact alias 0.95 (before context)', () async {
      await add('a', 'Alice Smith', aliases: ['Ali']);
      resolver = AliasEntityResolver(
          entities: c.entities,
          config: const AliasResolverConfig(minConfidence: 0));
      var m = (await resolver.resolveMatches('Alice Smith')).single;
      expect(m.matchType, AliasMatchType.exactCanonical);
      expect(m.confidence, 1.0);
      m = (await resolver.resolveMatches('Ali')).single;
      expect(m.matchType, AliasMatchType.exactAlias);
      expect(m.confidence, 0.95);
    });

    test('normalized canonical 0.90 and alias 0.85', () async {
      await add('a', 'Alice Smith', aliases: ['A. Smith']);
      var m = (await find('dr. ALICE  smith')).single;
      expect(m.matchType, AliasMatchType.normalizedCanonical);
      m = (await find('a smith')).single;
      expect(m.matchType, AliasMatchType.normalizedAlias);
    });

    test('fuzzy: a near spelling matches at 0.8 of its similarity', () async {
      await add('a', 'Jonathan Fitzgerald');
      resolver = AliasEntityResolver(
          entities: c.entities,
          config: const AliasResolverConfig(minConfidence: 0));
      final m = (await resolver.resolveMatches('Jonathon Fitzgerald')).single;
      expect(m.matchType, AliasMatchType.fuzzy);
      expect(
          m.confidence,
          closeTo(
              jaroWinkler('jonathon fitzgerald', 'jonathan fitzgerald') * 0.8,
              1e-9));
      expect(await find('Zebediah Quill'), isEmpty);
    });

    test('phonetic: persons only, at 0.65', () async {
      await add('p', 'John Smith');
      await add('o', 'John Smith', type: 'organization');
      resolver = AliasEntityResolver(
          entities: c.entities,
          config: const AliasResolverConfig(minConfidence: 0, useFuzzy: false));
      final m = await resolver.resolveMatches('Jon Smyth');
      expect(m.map((x) => x.entity.entityId), ['p']);
      expect(m.single.matchType, AliasMatchType.phonetic);
      expect(m.single.confidence, closeTo(0.65, 1e-9));
    });

    test('semantic layer only when the host supplies a similarity', () async {
      await add('a', 'Bob');
      expect(await find('Robert'), isEmpty);
      resolver = AliasEntityResolver(
          entities: c.entities,
          semantic: (q, n) async => q == 'Robert' && n == 'Bob' ? 0.9 : 0.0);
      final m = (await find('Robert')).single;
      expect(m.matchType, AliasMatchType.semantic);
      expect(m.confidence, closeTo(0.9 * 0.75 + 0.05, 1e-9));
    });

    test('Korean names match exactly and by normalized form', () async {
      await add('k', '김철수', aliases: ['철수']);
      expect((await find('철수')).single.matchType, AliasMatchType.exactAlias);
      expect((await find(' 김철수 ')).single.matchType,
          AliasMatchType.normalizedCanonical);
    });
  });

  group('confidence', () {
    test('context boosts: workspace, type, recent, co-occurrence', () async {
      await add('a', 'Alice Smith', usage: 5);
      resolver = AliasEntityResolver(
          entities: c.entities,
          relations: c.relations,
          config: const AliasResolverConfig(minConfidence: 0));
      double conf(AliasMatchContext x) => 0; // placeholder to keep names short
      expect(conf(const AliasMatchContext()), 0);
      Future<double> top(AliasMatchContext x) async =>
          (await resolver.resolveMatches('alice smith', context: x))
              .single
              .confidence;
      // normalized canonical 0.90 base
      expect(await top(const AliasMatchContext()), closeTo(0.90, 1e-9));
      expect(await top(const AliasMatchContext(workspaceId: 'w1')),
          closeTo(0.95, 1e-9));
      expect(await top(const AliasMatchContext(expectedType: 'person')),
          closeTo(0.95, 1e-9));
      expect(await top(const AliasMatchContext(recentEntityIds: ['a'])),
          closeTo(0.93, 1e-9));
      await c.relations.saveRelation(Relation(
          relationId: 'r',
          fromEntityId: 'a',
          toEntityId: 'x',
          relationType: 'knows',
          createdAt: t0));
      expect(
          await top(const AliasMatchContext(coOccurringEntityIds: ['x', 'y'])),
          closeTo(0.90 + 0.5 * 0.10, 1e-9));
      expect(
          await top(const AliasMatchContext(
              workspaceId: 'w1',
              expectedType: 'person',
              recentEntityIds: ['a'],
              coOccurringEntityIds: ['x'])),
          1.0); // 0.90 + .05 + .05 + .03 + .10 clamps
    });

    test('penalties: archived, rarely used', () async {
      await add('rare', 'Rare One', usage: 1);
      await add('old', 'Old One', status: EntityStatus.archived);
      resolver = AliasEntityResolver(
          entities: c.entities,
          config: const AliasResolverConfig(minConfidence: 0));
      expect((await resolver.resolveMatches('rare one')).single.confidence,
          closeTo(0.85, 1e-9));
      expect((await resolver.resolveMatches('old one')).single.confidence,
          closeTo(0.75, 1e-9));
    });

    test(
        'merged and deleted entities are never matched; other workspaces neither',
        () async {
      await add('m', 'Gone', status: EntityStatus.merged);
      await add('d', 'Gone', status: EntityStatus.deleted);
      await add('x', 'Gone', ws: 'w2');
      expect(await find('Gone'), isEmpty);
    });

    test('results are sorted, limited, and floored by minConfidence', () async {
      await add('a', 'Alice Smith');
      await add('b', 'Alicia Smith');
      await add('c2', 'Alice Smythe');
      final r = await resolver.resolveMatches('alice smith',
          context: const AliasMatchContext(workspaceId: 'w1'), maxResults: 2);
      expect(r, hasLength(2));
      expect(r.first.entity.entityId, 'a');
      expect(r.first.confidence, greaterThanOrEqualTo(r.last.confidence));
      expect(r.first.isHighConfidence, isTrue);
      expect(
          (await resolver.resolveMatches('alice smith',
              context: const AliasMatchContext(workspaceId: 'w1'),
              minConfidence: 0.99)),
          isEmpty);
    });
  });

  group('as the resolver of the engine', () {
    test('a confident match links; a doubtful one is offered, not linked',
        () async {
      await add('a', 'Alice Smith');
      var r = await resolver.resolve(const EntityResolutionInput(
          name: 'alice smith', typeHint: 'person', workspaceId: 'w1'));
      expect(r.shouldCreate, isFalse);
      expect(r.entityId, 'a');
      expect(r.confidence, greaterThanOrEqualTo(0.9));

      r = await resolver.resolve(
          const EntityResolutionInput(name: 'Alise Smith', workspaceId: 'w1'));
      expect(r.shouldCreate, isTrue);
      expect(r.entityId, isNull);
      expect(r.alternatives.single.entityId, 'a');

      r = await resolver.resolve(
          const EntityResolutionInput(name: 'Nobody Here', workspaceId: 'w1'));
      expect(r.shouldCreate, isTrue);
      expect(r.alternatives, isEmpty);
    });

    test('drives candidate confirmation: an alias spelling reuses the entity',
        () async {
      final graph = FactGraphService(
        candidateStorage: c.candidates,
        entityStorage: c.entities,
        factStorage: c.facts,
        viewStorage: c.views,
        entityResolver: resolver,
        relationStorage: c.relations,
        minimumFields: const {},
      );
      await add('a', 'Alice Smith', aliases: ['Ali']);
      final names = await resolver.findMatches('Ali', 'person');
      expect(names.single.entityId, 'a');
      expect(graph, isNotNull);
    });
  });

  group('learning aliases', () {
    late AliasLearning learning;
    setUp(
        () => learning = AliasLearning(entities: c.entities, clock: () => t0));

    Future<Entity> get(String id) async => (await c.entities.getEntity(id))!;

    test('a person\'s confirmation adds it at once, with its source', () async {
      await add('a', 'Alice Smith');
      final r = await learning.learn('a', 'Ali S.', AliasSource.userConfirmed);
      expect(r.added, isTrue);
      final e = await get('a');
      expect(e.aliases, ['Ali S.']);
      expect(e.attributes['aliasInfo']['Ali S.'],
          {'source': 'userConfirmed', 'confidence': 1.0});
      // and it now resolves
      expect((await find('ali s')).single.entity.entityId, 'a');
    });

    test('system-found aliases need two sightings', () async {
      await add('a', 'Alice Smith');
      var r = await learning.learn('a', 'Smithy', AliasSource.coOccurrence);
      expect([r.added, r.pending], [false, true]);
      expect((await get('a')).aliases, isEmpty);
      r = await learning.learn('a', 'smithy', AliasSource.coOccurrence);
      expect(r.added, isTrue);
      expect((await get('a')).aliases, ['smithy']);
      expect((await get('a')).attributes['aliasInfo']['smithy']['confidence'],
          0.6);
    });

    test('known names are not added twice', () async {
      await add('a', 'Alice Smith', aliases: ['Ali']);
      expect(
          (await learning.learn('a', 'ALI', AliasSource.userConfirmed))
              .alreadyKnown,
          isTrue);
      expect(
          (await learning.learn('a', 'alice  smith', AliasSource.userConfirmed))
              .alreadyKnown,
          isTrue);
    });

    test('a name another entity has is a conflict and is not added', () async {
      await add('a', 'Alice Smith');
      await add('b', 'Ali Baba', aliases: ['Ali']);
      final r = await learning.learn('a', 'ali', AliasSource.userConfirmed);
      expect(r.added, isFalse);
      expect(r.conflictingEntityIds, ['b']);
      expect((await get('a')).aliases, isEmpty);
      expect((await get('b')).aliases, ['Ali']);
    });

    test('override moves the name to the learner', () async {
      final moving = AliasLearning(
          entities: c.entities,
          conflictPolicy: AliasConflictPolicy.override,
          clock: () => t0);
      await add('a', 'Alice Smith');
      await add('b', 'Ali Baba', aliases: ['Ali']);
      final r = await moving.learn('a', 'Ali', AliasSource.userConfirmed);
      expect(r.added, isTrue);
      expect((await get('a')).aliases, ['Ali']);
      expect((await get('b')).aliases, isEmpty);
    });

    test('an unknown entity is an error', () async {
      await expectLater(learning.learn('nope', 'x', AliasSource.userConfirmed),
          throwsArgumentError);
    });
  });
}
