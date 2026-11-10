// NFR-REL-001: confirming, merging and splitting candidates are atomic,
// idempotent and safe under concurrent calls.

import 'dart:async';

import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:mcp_fact_graph/src/ports/storage_port.dart' show FactQuery;
import 'package:test/test.dart';

/// A candidate store that fails on demand.
class _FlakyCandidates extends InMemoryCandidateStorage {
  int failOnSave = -1; // fail the nth save from now (0 = next); -1 never
  int saves = 0;

  @override
  Future<void> saveCandidate(Candidate candidate) async {
    if (failOnSave >= 0 && saves++ == failOnSave) {
      failOnSave = -1;
      throw StateError('disk full');
    }
    return super.saveCandidate(candidate);
  }
}

void main() {
  late _FlakyCandidates candidates;
  late InMemoryFactStorage facts;
  late FactGraphService svc;

  Candidate cand(String id,
          {Map<String, Object> f = const {'description': 'call Bo'}}) =>
      Candidate(
        candidateId: id,
        workspaceId: 'w1',
        objectType: 'action_item',
        confidence: 0.9,
        fields: {
          for (final e in f.entries)
            e.key: CandidateField(value: e.value, confidence: 0.9),
        },
        createdAt: DateTime(2026),
        updatedAt: DateTime(2026),
      );

  Future<List<Fact>> allFacts() => facts.queryFacts(const FactQuery());

  setUp(() {
    candidates = _FlakyCandidates();
    facts = InMemoryFactStorage();
    svc = FactGraphService(
      candidateStorage: candidates,
      entityStorage: InMemoryEntityStorage(),
      factStorage: facts,
      viewStorage: InMemoryViewStorage(),
    );
  });

  group('confirm', () {
    test('confirming twice makes one fact and returns the same result',
        () async {
      await candidates.saveCandidate(cand('c1'));
      final a = await svc.confirmCandidate('c1');
      final b = await svc.confirmCandidate('c1');
      expect(b.factId, a.factId);
      expect(await allFacts(), hasLength(1));
    });

    test('concurrent confirmations make one fact', () async {
      await candidates.saveCandidate(cand('c1'));
      final results = await Future.wait([
        for (var i = 0; i < 6; i++) svc.confirmCandidate('c1'),
      ]);
      expect(results.map((r) => r.factId).toSet(), hasLength(1));
      expect(await allFacts(), hasLength(1));
    });

    test(
        'a failure after the fact is written removes the fact; a retry succeeds',
        () async {
      await candidates.saveCandidate(cand('c1'));
      candidates.saves = 0;
      candidates.failOnSave = 0; // the save that marks the candidate confirmed
      await expectLater(svc.confirmCandidate('c1'), throwsStateError);
      expect(await allFacts(), isEmpty);
      expect(
          (await candidates.getCandidate('c1'))!.status, CandidateStatus.open);
      final ok = await svc.confirmCandidate('c1');
      expect(ok.factId, isNotNull);
      expect(await allFacts(), hasLength(1));
    });

    test('a rejected candidate cannot be confirmed', () async {
      await candidates.saveCandidate(cand('c1'));
      await svc.rejectCandidate('c1');
      await expectLater(svc.confirmCandidate('c1'), throwsStateError);
      expect(await allFacts(), isEmpty);
    });
  });

  group('merge and split', () {
    test('a merge that fails half way leaves both candidates as they were',
        () async {
      await candidates
          .saveCandidate(cand('a', f: {'description': 'one', 'who': 'Bo'}));
      await candidates
          .saveCandidate(cand('b', f: {'description': 'two', 'when': 'mon'}));
      candidates.saves = 0;
      candidates.failOnSave = 1; // the absorbed candidate's save
      await expectLater(svc.mergeCandidates('a', 'b'), throwsStateError);
      final a = (await candidates.getCandidate('a'))!;
      final b = (await candidates.getCandidate('b'))!;
      expect(a.fields.keys.toSet(), {'description', 'who'});
      expect(a.auditTrail, isEmpty);
      expect(b.status, CandidateStatus.open);
      // and it can be done afterwards
      final merged = await svc.mergeCandidates('a', 'b');
      expect(merged.fields.keys.toSet(), {'description', 'who', 'when'});
    });

    test('a split that fails leaves no stray children and the original intact',
        () async {
      await candidates.saveCandidate(
          cand('a', f: {'description': 'x', 'amount': 5, 'date': 'd'}));
      candidates.saves = 0;
      candidates.failOnSave = 1; // the second child
      await expectLater(
          svc.splitCandidate('a', fieldGroups: [
            ['amount'],
            ['date']
          ]),
          throwsStateError);
      final all = await candidates.queryCandidates(const CandidateQuery());
      expect(all.map((c) => c.candidateId), ['a']);
      expect((await candidates.getCandidate('a'))!.fields.keys.toSet(),
          {'description', 'amount', 'date'});
    });

    test('concurrent merges of the same pair do not corrupt it', () async {
      await candidates.saveCandidate(cand('a'));
      await candidates.saveCandidate(cand('b'));
      final results = await Future.wait([
        svc
            .mergeCandidates('a', 'b')
            .then<Object>((c) => c)
            .catchError((e) => e as Object),
        svc
            .mergeCandidates('a', 'b')
            .then<Object>((c) => c)
            .catchError((e) => e as Object),
      ]);
      expect(results.whereType<Candidate>(),
          hasLength(1)); // the second finds b rejected
      expect((await candidates.getCandidate('b'))!.status,
          CandidateStatus.rejected);
    });
  });

  test('a host transaction wraps the whole change', () async {
    var entered = 0, committed = 0;
    final withTx = FactGraphService(
      candidateStorage: candidates,
      entityStorage: InMemoryEntityStorage(),
      factStorage: facts,
      viewStorage: InMemoryViewStorage(),
      atomicRunner: <T>(body) async {
        entered++;
        final r = await body();
        committed++;
        return r;
      },
    );
    await candidates.saveCandidate(cand('c1'));
    await withTx.confirmCandidate('c1');
    expect([entered, committed], [1, 1]);
    // a failure reaches the transaction, so the host rolls back as well
    await candidates.saveCandidate(cand('c2'));
    candidates.saves = 0;
    candidates.failOnSave = 0;
    await expectLater(withTx.confirmCandidate('c2'), throwsStateError);
    expect([entered, committed], [2, 1]);
  });
}
