// Evidence immutability tiers (policy 11): tier 0 fields never change, tier 1
// lists only grow, tiers 2 and 3 (tags, status, fragments) stay free.

import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:test/test.dart';

void main() {
  late InMemoryEvidenceStorage storage;
  late Evidence base;

  setUp(() async {
    storage = InMemoryEvidenceStorage();
    base = Evidence(
      evidenceId: 'e1',
      workspaceId: 'w1',
      sourceType: EvidenceSourceType.file,
      content: 'original text',
      contentHash: 'h1',
      source: SourceInfo(
          name: 'a', uri: 'file:///a.txt', capturedAt: DateTime(2026)),
      timestamp: DateTime(2026, 1, 2),
      author: 'alice',
      createdAt: DateTime(2026),
      ingestedAt: DateTime(2026),
      metadata: {
        'corrections': [
          {'field': 'author', 'to': 'bob'},
        ],
        'tags': ['a'],
      },
    );
    await storage.saveEvidence(base);
  });

  Future<List<String>> refusedFields(Evidence changed) async {
    try {
      await storage.saveEvidence(changed);
    } on ImmutabilityViolationError catch (e) {
      expect(e.evidenceId, 'e1');
      return e.violatedFields;
    }
    fail('expected ImmutabilityViolationError');
  }

  group('tier 0: never changes', () {
    test('each fixed field is refused by its policy name', () async {
      expect(
          await refusedFields(base.copyWith(content: 'edited')), ['content']);
      expect(await refusedFields(base.copyWith(contentHash: 'h2')),
          ['contentHash']);
      expect(await refusedFields(base.copyWith(timestamp: DateTime(2030))),
          ['capturedAt']);
      expect(await refusedFields(base.copyWith(author: 'mallory')),
          ['capturedBy']);
      expect(
          await refusedFields(
              base.copyWith(sourceType: EvidenceSourceType.message)),
          ['type']);
      expect(
          await refusedFields(base.copyWith(
              source: SourceInfo(
                  name: 'a',
                  uri: 'file:///b.txt',
                  capturedAt: DateTime(2026)))),
          ['sourceUri']);
    });

    test('several violations are all named', () async {
      expect(await refusedFields(base.copyWith(content: 'x', author: 'y')),
          containsAll(['content', 'capturedBy']));
    });

    test('a refused save changes nothing', () async {
      await refusedFields(base.copyWith(content: 'edited'));
      expect((await storage.getEvidence('e1'))!.content, 'original text');
    });
  });

  group('tier 1: only grows', () {
    test('appending a correction is allowed', () async {
      await storage.saveEvidence(base.copyWith(metadata: {
        ...base.metadata,
        'corrections': [
          ...base.metadata['corrections'] as List,
          {'field': 'author', 'to': 'carol'},
        ],
      }));
      expect(
          ((await storage.getEvidence('e1'))!.metadata['corrections'] as List)
              .length,
          2);
    });

    test('removing, emptying or dropping the list is refused', () async {
      expect(
          await refusedFields(base.copyWith(metadata: {
            'corrections': <Object>[],
            'tags': ['a']
          })),
          ['corrections']);
      expect(
          await refusedFields(base.copyWith(metadata: {
            'tags': ['a']
          })),
          ['corrections']);
    });

    test('rewriting an existing entry is refused, naming the entry', () async {
      expect(
          await refusedFields(base.copyWith(metadata: {
            'corrections': [
              {'field': 'author', 'to': 'someone else'},
            ],
          })),
          ['corrections[0]']);
    });

    test('state history and annotations are append-only too', () async {
      await storage.saveEvidence(base.copyWith(metadata: {
        ...base.metadata,
        'stateHistory': [
          {'to': 'verified'},
        ],
        'annotations': ['n1'],
      }));
      final current = (await storage.getEvidence('e1'))!;
      expect(
          await refusedFields(current.copyWith(metadata: {
            ...current.metadata,
            'stateHistory': <Object>[],
          })),
          ['stateHistory']);
      expect(
          await refusedFields(current.copyWith(metadata: {
            ...current.metadata,
            'annotations': ['n2'],
          })),
          ['annotations[0]']);
    });
  });

  group('tiers 2 and 3: free', () {
    test('tags, status and fragment ids can change', () async {
      await storage.saveEvidence(base.copyWith(
        status: EvidenceStatus.values.last,
        fragmentIds: const ['f1', 'f2'],
        metadata: {
          ...base.metadata,
          'tags': ['a', 'b'],
          'qualityScore': 0.9,
        },
      ));
      final saved = (await storage.getEvidence('e1'))!;
      expect(saved.fragmentIds, ['f1', 'f2']);
      expect(saved.metadata['tags'], ['a', 'b']);
    });

    test('the violation is still a StateError for older callers', () async {
      await expectLater(
          storage.saveEvidence(base.copyWith(content: 'x')), throwsStateError);
    });
  });
}
