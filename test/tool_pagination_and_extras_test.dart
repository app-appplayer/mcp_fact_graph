// Tool pagination (spec 04 §2.6), the richer context tools, and the additional
// tools of spec 15.

import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:test/test.dart';

void main() {
  late InMemoryStorageContainer host;
  late FactGraphRuntime rt;
  late FactGraphToolkit kit;
  late ManualClock clock;
  final t0 = DateTime.utc(2026, 6, 1, 12);

  setUp(() {
    host = InMemoryStorageContainer();
    clock = ManualClock(t0);
    rt = FactGraphRuntime.fromStorages(host,
        defaultWorkspaceId: 'w1', clock: clock);
    kit = FactGraphToolkit(rt, defaultWorkspaceId: 'w1', clock: clock.now);
  });

  Future<void> entities(int n) async {
    for (var i = 0; i < n; i++) {
      await host.entities.saveEntity(Entity(
          entityId: 'e${i.toString().padLeft(3, '0')}',
          workspaceId: 'w1',
          type: 'person',
          canonicalName: 'Person $i',
          createdAt: t0,
          updatedAt: t0));
    }
  }

  group('pagination', () {
    test('offset mode: limit, offset, total, hasMore', () async {
      await entities(50);
      var r = await kit.call('factgraph.entity.search', {'query': 'Person'});
      expect((r['items'] as List).length, 10); // entity.search defaults to 10
      expect(r['total'], 50);
      expect(r['hasMore'], isTrue);
      expect(r['pagination']['currentOffset'], 0);
      r = await kit.call('factgraph.entity.search',
          {'query': 'Person', 'limit': 20, 'offset': 40});
      expect((r['items'] as List).length, 10);
      expect(r['hasMore'], isFalse);
      expect((r['items'] as List).first['entityId'], 'e040');
      // limit 0 gives the total only
      r = await kit
          .call('factgraph.entity.search', {'query': 'Person', 'limit': 0});
      expect((r['items'] as List), isEmpty);
      expect(r['total'], 50);
    });

    test('cursor mode walks forward without gaps or repeats, and back again',
        () async {
      await entities(45);
      final seen = <String>[];
      String? cursor;
      var pages = 0;
      do {
        final r = await kit.call('factgraph.entity.search', {
          'query': 'Person',
          'paginationMode': 'cursor',
          'limit': 20,
          if (cursor != null) 'cursor': cursor,
        });
        seen.addAll(
            [for (final i in r['items'] as List) i['entityId'] as String]);
        cursor = r['pagination']['nextCursor'] as String?;
        pages++;
        expect(r['hasMore'], cursor != null);
      } while (cursor != null);
      expect(pages, 3);
      expect(seen.length, 45);
      expect(seen.toSet().length, 45);
      // from the last page back
      final last = await kit.call('factgraph.entity.search', {
        'query': 'Person',
        'paginationMode': 'cursor',
        'limit': 20,
        'cursor': (await kit.call('factgraph.entity.search', {
          'query': 'Person',
          'paginationMode': 'cursor',
          'limit': 20,
        }))['pagination']['nextCursor'],
      });
      final back = await kit.call('factgraph.entity.search', {
        'query': 'Person',
        'paginationMode': 'cursor',
        'limit': 20,
        'direction': 'backward',
        'cursor': last['pagination']['prevCursor'],
      });
      expect(
          [for (final i in back['items'] as List) i['entityId']].first, 'e000');
      expect((back['items'] as List).length, 20);
    });

    test('a cursor survives new records being added', () async {
      await entities(30);
      final first = await kit.call('factgraph.entity.search',
          {'query': 'Person', 'paginationMode': 'cursor', 'limit': 10});
      await host.entities.saveEntity(Entity(
          entityId: 'e000a',
          workspaceId: 'w1',
          type: 'person',
          canonicalName: 'Person new',
          createdAt: t0,
          updatedAt: t0));
      final second = await kit.call('factgraph.entity.search', {
        'query': 'Person',
        'paginationMode': 'cursor',
        'limit': 10,
        'cursor': first['pagination']['nextCursor']
      });
      expect((second['items'] as List).first['entityId'], 'e010');
    });

    test('errors: limit, offset, malformed and expired cursors', () async {
      await entities(5);
      Future<String> code(Map<String, dynamic> a) async => (await kit.call(
              'factgraph.entity.search', {'query': 'Person', ...a}))['error']
          ['code'] as String;
      expect(await code({'limit': 101}), 'LIMIT_EXCEEDED');
      expect(await code({'limit': -1}), 'LIMIT_EXCEEDED');
      expect(await code({'offset': 10001}), 'OFFSET_TOO_LARGE');
      expect(await code({'paginationMode': 'cursor', 'cursor': 'garbage'}),
          'INVALID_CURSOR');
      final page = await kit.call('factgraph.entity.search',
          {'query': 'Person', 'paginationMode': 'cursor', 'limit': 2});
      final cursor = page['pagination']['nextCursor'] as String;
      expect(
          (await kit.call('factgraph.entity.search', {
            'query': 'Person',
            'paginationMode': 'cursor',
            'cursor': cursor
          }))['ok'],
          true);
      clock.advance(const Duration(hours: 25));
      expect(await code({'paginationMode': 'cursor', 'cursor': cursor}),
          'CURSOR_EXPIRED');
      // a tampered cursor fails the checksum
      final tampered = cursor.substring(0, cursor.length - 4) + 'AAAA';
      expect(await code({'paginationMode': 'cursor', 'cursor': tampered}),
          'INVALID_CURSOR');
    });
  });

  group('context tools', () {
    Future<void> fact(String id, String summary,
            {List<String> entities = const [], int daysAgo = 1}) =>
        host.facts.saveFact(Fact(
            factId: id,
            workspaceId: 'w1',
            factType: 'note',
            summary: summary,
            occurredAt: t0.subtract(Duration(days: daysAgo)),
            candidateId: 'c',
            entityRefs: entities,
            evidenceRefs: const ['ev1'],
            createdAt: t0.subtract(Duration(days: daysAgo))));

    test(
        'context.build takes the algorithm\'s inputs and returns the bundle shape',
        () async {
      await entities(2);
      await host.relations.saveRelation(Relation(
          relationId: 'r',
          fromEntityId: 'e000',
          toEntityId: 'e001',
          relationType: 'knows',
          status: RelationStatus.confirmed,
          evidenceRefs: const ['x'],
          workspaceId: 'w1',
          createdAt: t0));
      await fact('f1', 'about zero', entities: ['e000']);
      await fact('f2', 'about one', entities: ['e001']);
      final r = await kit.call('factgraph.context.build', {
        'query': 'Person 0',
        'tokenBudget': 500,
        'maxNodes': 5,
        'policyVersion': '2.0.0',
        'asOf': t0.toIso8601String(),
        'expansion': {'hops': 1},
        'filters': {'minConfidence': 0.5},
      });
      expect(r['ok'], true, reason: '$r');
      expect(r['bundle']['policyVersion'], '2.0.0');
      expect((r['bundle']['facts'] as List).map((f) => f['factId']),
          containsAll(['f1', 'f2']));
      expect(r['bundle']['evidenceRefs'], ['ev1']);
      expect(r['metadata']['algorithm'], 'khop-v1');
      expect(r['metadata']['budgetUsage']['nodesUsed'], 2);
      expect(r['bundle']['tokenEstimate'], lessThanOrEqualTo(500));
    });

    test('context.format in four shapes, with and without metadata', () async {
      await fact('f1', 'hello world fact');
      final b = await kit.call('factgraph.context.build', {'query': 'hello'});
      final id = b['bundleId'];
      for (final fmt in ['markdown', 'json', 'structured', 'compact']) {
        final r = await kit
            .call('factgraph.context.format', {'bundleId': id, 'format': fmt});
        expect(r['ok'], true, reason: fmt);
        expect(r['formattedContext'], contains('hello world fact'));
        expect(r['tokenCount'], greaterThan(0));
      }
      final md = await kit.call('factgraph.context.format', {'bundleId': id});
      expect(md['formattedContext'], contains('policy'));
      final bare = await kit.call('factgraph.context.format',
          {'bundleId': id, 'format': 'compact', 'includeMetadata': false});
      expect(bare['metadata'], isNull);
    });

    test(
        'context.prioritize ranks by recency, centrality and confidence within a budget',
        () async {
      await entities(2);
      await host.relations.saveRelation(Relation(
          relationId: 'r',
          fromEntityId: 'e000',
          toEntityId: 'e001',
          relationType: 'knows',
          status: RelationStatus.confirmed,
          evidenceRefs: const ['x'],
          workspaceId: 'w1',
          createdAt: t0));
      await fact('new', 'recent fact here', entities: ['e000'], daysAgo: 1);
      await fact('old', 'old fact here', entities: ['e001'], daysAgo: 200);
      final r = await kit.call('factgraph.context.prioritize', {
        'query': {
          'entityIds': ['e000']
        },
        'budget': {'maxTokens': 1000},
      });
      final nodes = r['prioritizedNodes'] as List;
      expect(nodes.first['nodeId'], 'new');
      expect(nodes.first['priorityScore'],
          greaterThan(nodes.last['priorityScore']));
      expect(r['budget']['tokensUsed'], greaterThan(0));
      expect(r['cutoffScore'], nodes.last['priorityScore']);
      final tiny = await kit.call('factgraph.context.prioritize', {
        'query': {},
        'budget': {'maxTokens': 1000, 'maxNodes': 1}
      });
      expect((tiny['prioritizedNodes'] as List).length, 1);
    });
  });

  test('the registry now lists every tool of specifications 04 and 15', () {
    final names = kit.tools.map((t) => t.name).toSet();
    expect(
        names,
        containsAll([
          'factgraph.context.prioritize',
          'factgraph.summary.cascade',
          'factgraph.claim.dispute',
          'factgraph.claim.priority',
          'factgraph.pattern.deprecate',
          'factgraph.skill.test',
          'factgraph.rubric.explain',
          'factgraph.signal.collect',
          'factgraph.pattern.mine',
          'factgraph.feedback.trigger',
          'factgraph.view.reproduce',
          'factgraph.context.reproduce',
          'factgraph.queue.stats',
          'factgraph.health.check',
        ]));
    expect(names.length, greaterThanOrEqualTo(61));
  });
}
