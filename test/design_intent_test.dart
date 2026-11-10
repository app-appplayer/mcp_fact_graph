// The design promises the engine had not kept: a real content hash and an
// immutable original, facts that trace back to their evidence, candidates
// that build up and split with an audit trail, a minimum-field gate before
// confirmation, and views that state exact figures for their workspace.

import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:mcp_fact_graph/src/ports/storage_port.dart'
    show CandidateQuery, FactQuery;
import 'package:test/test.dart';

void main() {
  late InMemoryStorageContainer c;
  late EvidenceService evidence;
  late FactGraphService graph;

  setUp(() {
    c = InMemoryStorageContainer();
    evidence = EvidenceService(storage: c.evidence);
    graph = FactGraphService(
      candidateStorage: c.candidates,
      entityStorage: c.entities,
      factStorage: c.facts,
      viewStorage: c.views,
      // The ledger-and-schedule sets are the host's choice, not the default.
      minimumFields: FactGraphService.starterMinimumFields,
      viewComputers: starterViewComputers,
    );
  });

  IngestionInput input(String content, {String ws = 'w1'}) => IngestionInput(
        workspaceId: ws,
        content: content,
        sourceId: 'src',
        sourceType: EvidenceSourceType.text,
      );

  Fragment fragment(
    String id,
    String evidenceId,
    Map<String, dynamic> fields, {
    double confidence = 0.9,
    String ws = 'w1',
  }) =>
      Fragment(
        fragmentId: id,
        workspaceId: ws,
        evidenceId: evidenceId,
        fields: fields,
        confidence: confidence,
        extractor: ExtractorType.rule,
        createdAt: DateTime(2026, 1, 1),
      );

  group('evidence', () {
    test('the content hash is SHA-256 of the UTF-8 content', () async {
      final e = await evidence.ingestEvidence(input('배송비는 포함입니다'));
      expect(
          e.contentHash, sha256.convert(utf8.encode('배송비는 포함입니다')).toString());
      expect(e.contentHash, hasLength(64));
      final again = await evidence.ingestEvidence(input('배송비는 포함입니다'));
      expect(again.contentHash, e.contentHash);
      final other = await evidence.ingestEvidence(input('다른 내용'));
      expect(other.contentHash, isNot(e.contentHash));
    });

    test('the original cannot be changed after creation', () async {
      final e = await evidence.ingestEvidence(input('original'));
      await expectLater(
        c.evidence.saveEvidence(e.copyWith(content: 'TAMPERED')),
        throwsA(isA<StateError>()
            .having((x) => x.message, 'message', contains('content'))),
      );
      await expectLater(
        c.evidence.saveEvidence(e.copyWith(contentHash: 'x')),
        throwsStateError,
      );
      expect((await c.evidence.getEvidence(e.evidenceId))!.content, 'original');
    });

    test('status and fragment list may still change', () async {
      final e = await evidence.ingestEvidence(input('original'));
      await c.evidence.saveEvidence(
          e.copyWith(status: EvidenceStatus.extracted, fragmentIds: ['f1']));
      final saved = (await c.evidence.getEvidence(e.evidenceId))!;
      expect(saved.status, EvidenceStatus.extracted);
      expect(saved.fragmentIds, ['f1']);
    });
  });

  group('facts trace back to their evidence', () {
    test('candidate and confirmed fact carry the fragments\' evidence ids',
        () async {
      final e1 = await evidence.ingestEvidence(input('a'));
      final e2 = await evidence.ingestEvidence(input('b'));
      final cand = await graph.createCandidate(
        workspaceId: 'w1',
        objectType: 'note',
        fragments: [
          fragment('f1', e1.evidenceId, {'text': 'x'}),
          fragment('f2', e2.evidenceId, {'more': 'y'}),
          fragment('f3', e1.evidenceId, {'again': 'z'}),
        ],
      );
      expect(cand.evidenceIds, unorderedEquals([e1.evidenceId, e2.evidenceId]));
      expect(cand.auditTrail.single.action, 'create');
      final result = await graph.confirmCandidate(cand.candidateId);
      final fact = (await graph.getFact(result.factId!))!;
      expect(
          fact.evidenceRefs, unorderedEquals([e1.evidenceId, e2.evidenceId]));
      final confirmed = (await graph.getCandidate(cand.candidateId))!;
      expect(confirmed.auditTrail.map((a) => a.action), ['create', 'confirm']);
    });
  });

  group('minimum fields before confirmation', () {
    test('an incomplete candidate of a listed type is not confirmed', () async {
      final cand = await graph.createCandidate(
        workspaceId: 'w1',
        objectType: 'expense',
        fragments: [
          fragment('f1', 'e', {'amount': 15})
        ],
      );
      await expectLater(
        graph.confirmCandidate(cand.candidateId),
        throwsA(isA<CandidateIncompleteError>()
            .having((e) => e.missing, 'missing', ['date'])),
      );
      expect((await graph.getCandidate(cand.candidateId))!.status,
          CandidateStatus.open);
      expect(await c.facts.queryFacts(FactQuery(workspaceId: 'w1')), isEmpty);
    });

    test('a blank value does not count; completing the candidate confirms it',
        () async {
      final cand = await graph.createCandidate(
        workspaceId: 'w1',
        objectType: 'expense',
        fragments: [
          fragment('f1', 'e', {'amount': 15, 'date': '  '})
        ],
      );
      await expectLater(
          graph.confirmCandidate(cand.candidateId), throwsStateError);
      await graph.appendFragments(cand.candidateId, [
        fragment('f2', 'e', {'date': '2026-11-04'})
      ]);
      final result = await graph.confirmCandidate(cand.candidateId);
      expect(result.factId, isNotNull);
    });

    test('the table of required fields is the v0.1 one', () {
      expect(FactGraphService.defaultMinimumFields, {
        'appointment': ['startAt'],
        'expense': ['date', 'amount'],
        'shipment': ['partner', 'sku', 'qty'],
        'action_item': ['description'],
        'decision': ['summary|text'],
      });
    });

    test('a requirement a|b is met by either field', () async {
      final statement = await graph.createCandidate(
        workspaceId: 'w1',
        objectType: 'decision',
        fragments: [
          fragment('f1', 'e', {'text': 'we ship on Friday'})
        ],
      );
      expect((await graph.confirmCandidate(statement.candidateId)).factId,
          isNotNull);
      final recorded = await graph.createCandidate(
        workspaceId: 'w1',
        objectType: 'decision',
        fragments: [
          fragment('f2', 'e', {'summary': 'ship on Friday'})
        ],
      );
      expect((await graph.confirmCandidate(recorded.candidateId)).factId,
          isNotNull);
      final empty = await graph.createCandidate(
        workspaceId: 'w1',
        objectType: 'decision',
        fragments: [
          fragment('f3', 'e', {'other': 'x'})
        ],
      );
      await expectLater(
          graph.confirmCandidate(empty.candidateId),
          throwsA(isA<CandidateIncompleteError>()
              .having((e) => e.missing, 'missing', ['summary|text'])));
    });

    test('types without a requirement and a host-supplied table', () async {
      final free = await graph.createCandidate(
        workspaceId: 'w1',
        objectType: 'note',
        fragments: const [],
      );
      expect(
          (await graph.confirmCandidate(free.candidateId)).factId, isNotNull);

      final strict = FactGraphService(
        candidateStorage: c.candidates,
        entityStorage: c.entities,
        factStorage: c.facts,
        viewStorage: c.views,
        minimumFields: const {
          'note': ['text']
        },
      );
      final bare = await strict.createCandidate(
        workspaceId: 'w1',
        objectType: 'note',
        fragments: const [],
      );
      await expectLater(
          strict.confirmCandidate(bare.candidateId), throwsStateError);
    });
  });

  group('candidates build up, merge and split', () {
    test('appendFragments keeps the more confident value and records the merge',
        () async {
      final cand = await graph.createCandidate(
        workspaceId: 'w1',
        objectType: 'expense',
        fragments: [
          fragment('f1', 'e1', {'amount': 10, 'merchant': 'A'}, confidence: 0.6)
        ],
      );
      final updated = await graph.appendFragments(cand.candidateId, [
        fragment('f2', 'e2', {'amount': 12, 'date': '2026-11-04'},
            confidence: 0.9),
        fragment('f3', 'e3', {'merchant': 'B'}, confidence: 0.3),
      ]);
      expect(updated.fields['amount']!.value, 12);
      expect(updated.fields['merchant']!.value, 'A');
      expect(updated.fields['date']!.value, '2026-11-04');
      expect(updated.fragmentIds, ['f1', 'f2', 'f3']);
      expect(updated.evidenceIds, ['e1', 'e2', 'e3']);
      final merge = updated.auditTrail.last;
      expect(merge.action, 'merge');
      expect(merge.changes!['fields'], unorderedEquals(['amount', 'date']));
    });

    test('candidates of different object types never merge', () async {
      final a = await graph.createCandidate(
          workspaceId: 'w1',
          objectType: 'appointment',
          fragments: [
            fragment('f1', 'e', {'startAt': 'x'})
          ]);
      final b = await graph.createCandidate(
          workspaceId: 'w1',
          objectType: 'expense',
          fragments: [
            fragment('f2', 'e', {'amount': 1})
          ]);
      await expectLater(graph.mergeCandidates(a.candidateId, b.candidateId),
          throwsStateError);
      expect((await graph.getCandidate(b.candidateId))!.status,
          CandidateStatus.open);
    });

    test('merging same-type candidates folds one into the other', () async {
      final a = await graph.createCandidate(
          workspaceId: 'w1',
          objectType: 'expense',
          fragments: [
            fragment('f1', 'e1', {'amount': 10}, confidence: 0.5)
          ]);
      final b = await graph.createCandidate(
          workspaceId: 'w1',
          objectType: 'expense',
          fragments: [
            fragment('f2', 'e2', {'amount': 11, 'date': '2026-11-04'},
                confidence: 0.8)
          ]);
      final merged = await graph.mergeCandidates(a.candidateId, b.candidateId,
          reason: 'same receipt');
      expect(merged.fields['amount']!.value, 11);
      expect(merged.fields['date']!.value, '2026-11-04');
      expect(merged.fragmentIds, ['f1', 'f2']);
      expect(merged.evidenceIds, ['e1', 'e2']);
      expect(merged.auditTrail.last.sourceId, b.candidateId);
      expect(merged.auditTrail.last.reason, 'same receipt');
      final absorbed = (await graph.getCandidate(b.candidateId))!;
      expect(absorbed.status, CandidateStatus.rejected);
      expect(absorbed.auditTrail.last.sourceId, a.candidateId);
      // A settled candidate cannot be changed any more.
      await expectLater(
          graph.appendFragments(b.candidateId, const []), throwsStateError);
    });

    test('splitCandidate moves field groups into new candidates', () async {
      final cand = await graph.createCandidate(
        workspaceId: 'w1',
        objectType: 'note',
        fragments: [
          fragment('f1', 'e1', {'a': 1, 'b': 2, 'c': 3})
        ],
      );
      final created = await graph.splitCandidate(
        cand.candidateId,
        fieldGroups: [
          ['a'],
          ['b']
        ],
        reason: 'two topics',
      );
      expect(created, hasLength(2));
      expect(created[0].fields.keys, ['a']);
      expect(created[1].fields.keys, ['b']);
      expect(created[0].evidenceIds, ['e1']);
      expect(created[0].auditTrail.single.action, 'split');
      expect(created[0].auditTrail.single.sourceId, cand.candidateId);
      final left = (await graph.getCandidate(cand.candidateId))!;
      expect(left.fields.keys, ['c']);
      expect(left.auditTrail.last.action, 'split');
      final all = await c.candidates
          .queryCandidates(const CandidateQuery(workspaceId: 'w1'));
      expect(all, hasLength(3));
      await expectLater(
          graph.splitCandidate(cand.candidateId, fieldGroups: [
            ['zzz']
          ]),
          throwsArgumentError);
      await expectLater(
          graph.splitCandidate(cand.candidateId, fieldGroups: [
            ['c'],
            ['c']
          ]),
          throwsArgumentError);
    });
  });

  group('look-alike candidates, support, correction, links', () {
    Future<Candidate> open(String ws, String type, Map<String, dynamic> fields,
            {String id = 'f'}) =>
        graph.createCandidate(
          workspaceId: ws,
          objectType: type,
          fragments: [fragment('$id-${fields.hashCode}', 'e', fields, ws: ws)],
        );

    test('finds same-type, same-workspace candidates above the threshold',
        () async {
      final a = await open('w1', 'note', {'text': '배송비는 포함입니다'});
      final same = await open('w1', 'note', {'text': '배송비는 포함입니다.'});
      final other = await open('w1', 'note', {'text': '환불은 불가합니다'});
      final otherType = await open('w1', 'task', {'text': '배송비는 포함입니다'});
      final otherWorkspace = await open('w2', 'note', {'text': '배송비는 포함입니다'});
      final found = await graph.findSimilarCandidates(a);
      expect(found.map((s) => s.candidate.candidateId), [same.candidateId]);
      expect(found.single.similarity, greaterThanOrEqualTo(0.8));
      expect(found.any((s) => s.candidate.candidateId == other.candidateId),
          isFalse);
      expect(found.any((s) => s.candidate.candidateId == otherType.candidateId),
          isFalse);
      expect(
          found.any(
              (s) => s.candidate.candidateId == otherWorkspace.candidateId),
          isFalse);
    });

    test('candidates whose numbers differ are never alike', () async {
      final a = await open('w1', 'note', {'text': 'The meeting is on day 14'});
      await open('w1', 'note', {'text': 'The meeting is on day 15'});
      expect(await graph.findSimilarCandidates(a), isEmpty);
    });

    test('a host can supply its own matcher', () async {
      final custom = FactGraphService(
        candidateStorage: c.candidates,
        entityStorage: c.entities,
        factStorage: c.facts,
        viewStorage: c.views,
        candidateMatcher: _FixedMatcher(0.5),
      );
      final a = await open('w1', 'note', {'text': 'x'});
      await open('w1', 'note', {'text': 'completely different'});
      expect(await custom.findSimilarCandidates(a), isEmpty);
      expect(await custom.findSimilarCandidates(a, minimum: 0.4), hasLength(1));
    });

    test('support is added to a fact once and to a candidate with a trail',
        () async {
      final cand = await open('w1', 'note', {'text': 'said'});
      final withSupport =
          await graph.addCandidateSupport(cand.candidateId, 'e9');
      expect(withSupport.evidenceIds, contains('e9'));
      expect(withSupport.auditTrail.last.action, 'update');
      final again = await graph.addCandidateSupport(cand.candidateId, 'e9');
      expect(again.auditTrail.length, withSupport.auditTrail.length);

      final result = await graph.confirmCandidate(cand.candidateId);
      final fact = await graph.addFactSupport(result.factId!, 'e10');
      expect(fact.evidenceRefs, containsAll(['e', 'e9', 'e10']));
      final same = await graph.addFactSupport(result.factId!, 'e10');
      expect(same.evidenceRefs, fact.evidenceRefs);
      await expectLater(graph.addFactSupport('nope', 'e'), throwsArgumentError);
    });

    test('correctFact points the new fact at the old and withdraws it',
        () async {
      final a = await graph.confirmCandidate(
          (await open('w1', 'note', {'text': 'deadline is Friday'}))
              .candidateId);
      final b = await graph.confirmCandidate(
          (await open('w1', 'note', {'text': 'deadline is Monday'}))
              .candidateId);
      final corrected = await graph.correctFact(
          factId: a.factId!, newFactId: b.factId!, correctedBy: 'dana');
      expect(corrected.supersedes, a.factId);
      final old = (await graph.getFact(a.factId!))!;
      expect(old.isRetracted, isTrue);
      expect(old.retractedBy, 'dana');
      final current = await c.facts.queryFacts(FactQuery(workspaceId: 'w1'));
      expect(current.map((f) => f.factId), [b.factId]);
      await expectLater(
          graph.correctFact(factId: a.factId!, newFactId: b.factId!),
          throwsArgumentError);
      await expectLater(
          graph.correctFact(factId: b.factId!, newFactId: b.factId!),
          throwsArgumentError);
    });

    test('linkEntities adds links once, with a trail, and they reach the fact',
        () async {
      final dana = await graph.resolveOrCreateEntity(
          workspaceId: 'w1', name: 'Dana', type: 'person');
      final cand = await open('w1', 'note', {'text': 'Dana agreed'});
      final linked = await graph.linkEntities(cand.candidateId, [
        EntityLink(entityId: dana.entityId, role: 'mentioned'),
        EntityLink(entityId: dana.entityId, role: 'again'),
      ]);
      expect(linked.links, hasLength(1));
      expect(linked.resolutionState, ResolutionState.partial);
      expect(linked.auditTrail.last.reason, 'entities linked');
      final result = await graph.confirmCandidate(cand.candidateId);
      expect(
          (await graph.getFact(result.factId!))!.entityRefs, [dana.entityId]);
      await expectLater(
          graph.linkEntities(cand.candidateId, const []), throwsStateError);
    });
  });

  group('a runtime over the host\'s own storages', () {
    test('wires relations, resolver and view computers like the in-memory one',
        () async {
      final host = _HostStorages(InMemoryStorageContainer());
      final rt = FactGraphRuntime.fromStorages(
        host,
        defaultWorkspaceId: 'w1',
        entityResolver: ExactNameEntityResolver(entities: host.entities),
        skillDispatcher: (skill, input) async => {'ok': true},
        viewComputers: starterViewComputers,
      );
      final a = await rt.factGraphService
          .resolveOrCreateEntity(workspaceId: 'w1', name: 'A');
      final b = await rt.factGraphService
          .resolveOrCreateEntity(workspaceId: 'w1', name: 'B');
      await rt.entities.linkEntity(a.entityId, b.entityId, 'knows');
      expect(
          (await rt.factGraphService.getRelatedEntities(a.entityId))
              .single
              .entityId,
          b.entityId);
      // The storages the host handed in are the ones in use.
      expect(await host.inner.entities.getEntity(a.entityId), isNotNull);
      // Evidence goes through the checking store into the host's store.
      await rt.evidenceStorage.saveEvidence(Evidence(
          evidenceId: 'ev-host',
          workspaceId: 'w1',
          sourceType: EvidenceSourceType.text,
          content: 'x',
          contentHash: 'h',
          source: const SourceInfo(name: 's'),
          createdAt: DateTime(2026),
          ingestedAt: DateTime(2026)));
      expect(await host.evidence.getEvidence('ev-host'), isNotNull);
      final skill = await rt.factGraphService
          .getEntity(a.entityId); // sanity: service reads the host store
      expect(skill, isNotNull);
    });
  });

  group('views', () {
    Future<void> fact(String id, String ws, String type,
        Map<String, dynamic> payload, DateTime at) {
      return c.facts.saveFact(Fact(
        factId: id,
        workspaceId: ws,
        factType: type,
        summary: id,
        payload: payload,
        occurredAt: at,
        candidateId: 'c',
        createdAt: at,
      ));
    }

    final period = ViewPeriod(start: DateTime(2026), end: DateTime(2027));

    Future<View> view(String type, {String ws = 'w1'}) => graph.computeView(
          workspaceId: ws,
          viewType: type,
          title: type,
          period: period,
          scope: 'all',
          policyVersion: 'v1',
        );

    test('a view holds only its own workspace\'s facts', () async {
      await fact('a', 'w1', 'note', {}, DateTime(2026, 5, 1));
      await fact('b', 'w2', 'note', {}, DateTime(2026, 5, 1));
      final v = await view('anything');
      expect(v.sourceRefs, ['a']);
      expect(v.metrics['factCount'], 1);
    });

    test('expense view states exact totals per category and day', () async {
      await fact(
          'e1',
          'w1',
          'expense',
          {'amount': 15000, 'category': 'food', 'date': '2026-11-03'},
          DateTime(2026, 11, 3));
      await fact(
          'e2',
          'w1',
          'expense',
          {'amount': 2500.5, 'category': 'food', 'date': '2026-11-04'},
          DateTime(2026, 11, 4));
      await fact('e3', 'w1', 'expense', {'amount': 700}, DateTime(2026, 11, 4));
      await fact(
          'e4', 'w1', 'expense', {'memo': 'no amount'}, DateTime(2026, 11, 4));
      await fact('x', 'w2', 'expense', {'amount': 999}, DateTime(2026, 11, 4));
      await fact('n', 'w1', 'appointment', {}, DateTime(2026, 11, 4));
      final m = (await view('expense')).metrics;
      expect(m['count'], 4);
      expect(m['total'], 18200.5);
      expect(m['byCategory'], {'food': 17500.5, 'uncategorized': 700});
      expect(m['byDay'], {'2026-11-03': 15000, '2026-11-04': 3200.5});
      expect(m['unpriced'], ['e4']);
    });

    test('schedule view lists appointments in start order', () async {
      await fact(
          'late',
          'w1',
          'appointment',
          {'startAt': '2026-11-05T15:00:00', 'title': 'Dentist'},
          DateTime(2026, 11, 1));
      await fact(
          'early',
          'w1',
          'appointment',
          {'startAt': '2026-11-04T09:00:00', 'location': 'Clinic'},
          DateTime(2026, 11, 1));
      await fact(
          'open', 'w1', 'appointment', {'title': 'TBD'}, DateTime(2026, 11, 1));
      final m = (await view('schedule')).metrics;
      final items = (m['items'] as List).cast<Map<String, dynamic>>();
      expect(items.map((i) => i['factId']), ['early', 'late', 'open']);
      expect(items[1]['title'], 'Dentist');
      expect(items[0]['location'], 'Clinic');
      expect(items[2]['startAt'], isNull);
    });

    test('a host can add a view computer', () async {
      final custom = FactGraphService(
        candidateStorage: c.candidates,
        entityStorage: c.entities,
        factStorage: c.facts,
        viewStorage: c.views,
        viewComputers: {
          'count_by_type': (facts, scope) => {
                'n': facts.length,
              },
        },
      );
      await fact('a', 'w1', 'note', {}, DateTime(2026, 5, 1));
      final v = await custom.computeView(
        workspaceId: 'w1',
        viewType: 'count_by_type',
        title: 't',
        period: period,
        scope: 'all',
        policyVersion: 'v1',
      );
      expect(v.metrics, {'n': 1});
      expect(v.computationMeta!.algorithm, 'count_by_type');
    });
  });
}

/// A host that keeps its own storages behind the engine's ports.
class _HostStorages implements FactGraphStorages {
  _HostStorages(this.inner);
  final InMemoryStorageContainer inner;

  @override
  EvidenceStoragePort get evidence => inner.evidence;
  @override
  CandidateStoragePort get candidates => inner.candidates;
  @override
  EntityStoragePort get entities => inner.entities;
  @override
  FactStoragePort get facts => inner.facts;
  @override
  ViewStoragePort get views => inner.views;
  @override
  ContextStoragePort get context => inner.context;
  @override
  SkillOpsStoragePort get skillOps => inner.skillOps;
  @override
  RelationStoragePort get relations => inner.relations;
  @override
  RunStoragePort get runs => inner.runs;
  @override
  ArtifactStoragePort get artifacts => inner.artifacts;
  @override
  PolicyStoragePort get policies => inner.policies;
  @override
  ClassificationStoragePort get classifications => inner.classifications;
  @override
  AutomationStoragePort get automations => inner.automations;
  @override
  EdgeStoragePort get edges => inner.edges;
  @override
  FactClusterStoragePort get factClusters => inner.factClusters;
  @override
  ProfileStoragePort get profiles => inner.profiles;
}

/// A matcher that rates every pair the same.
class _FixedMatcher implements CandidateMatcher {
  _FixedMatcher(this.value);
  final double value;

  @override
  double similarity(Candidate a, Candidate b) => value;
}
