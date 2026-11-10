// FactGraphService branches: merging and splitting candidates, lifecycle
// refusals, correcting facts, and reproducing views.

import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:test/test.dart';

void main() {
  final t0 = DateTime.utc(2026, 6, 1, 12);
  late InMemoryStorageContainer host;
  late FactGraphService svc;

  Candidate cand(String id,
          {String ws = 'w1',
          String type = 'note',
          List<EntityLink> links = const [],
          Map<String, Object> fields = const {'text': 'x'},
          CandidateStatus status = CandidateStatus.open}) =>
      Candidate(
        candidateId: id,
        workspaceId: ws,
        objectType: type,
        confidence: 0.9,
        links: links,
        status: status,
        fields: {
          for (final e in fields.entries)
            e.key: CandidateField(value: e.value, confidence: 0.9)
        },
        createdAt: t0,
        updatedAt: t0,
      );

  setUp(() {
    host = InMemoryStorageContainer();
    svc = FactGraphService(
        candidateStorage: host.candidates,
        entityStorage: host.entities,
        factStorage: host.facts,
        viewStorage: host.views);
  });

  test('candidates of other workspaces or types do not merge; links are united',
      () async {
    await host.candidates.saveCandidate(cand('a'));
    await host.candidates.saveCandidate(cand('b', ws: 'w2'));
    await expectLater(svc.mergeCandidates('a', 'b'), throwsStateError);
    await host.candidates.saveCandidate(cand('c', type: 'expense'));
    await expectLater(svc.mergeCandidates('a', 'c'), throwsStateError);
    await host.candidates.saveCandidate(cand('d', links: [
      EntityLink(entityId: 'e1', role: 'x'),
      EntityLink(entityId: 'e2', role: 'x')
    ]));
    await host.candidates.saveCandidate(
        cand('e', links: [EntityLink(entityId: 'e1', role: 'y')]));
    final merged = await svc.mergeCandidates('d', 'e');
    expect(merged.links.map((l) => l.entityId).toSet(), {'e1', 'e2'});
    await expectLater(svc.mergeCandidates('d', 'zz'), throwsArgumentError);
  });

  test('a field group must not be empty', () async {
    await host.candidates.saveCandidate(cand('a', fields: {'x': 1, 'y': 2}));
    await expectLater(
        svc.splitCandidate('a', fieldGroups: [[]]), throwsArgumentError);
    await expectLater(
        svc.splitCandidate('a', fieldGroups: [
          ['zz']
        ]),
        throwsArgumentError);
  });

  test('lifecycle: unknown candidate, refused trigger, unconfirmed links',
      () async {
    await expectLater(
        svc.transitionCandidate('nope', 'qualify'), throwsArgumentError);
    await host.candidates.saveCandidate(cand('a'));
    await expectLater(svc.transitionCandidate('a', 'no.such.trigger'),
        throwsA(isA<InvalidTransitionError>()));
    await host.candidates.saveCandidate(cand('b',
        links: [EntityLink(entityId: 'e1', role: 'x')],
        status: CandidateStatus.qualifying));
    await expectLater(
        svc.transitionCandidate('b', 'qualification.passed', guardHolds: true),
        throwsA(anything));
  });

  test('entities created from a candidate remember it', () async {
    final e = await svc.resolveOrCreateEntity(
        workspaceId: 'w1',
        type: 'person',
        name: 'Kim',
        sourceCandidateId: 'c1');
    expect(e.sourceCandidateIds, ['c1']);
  });

  test('relations need their storage; facts and views need to exist', () async {
    await expectLater(svc.confirmRelation('r'), throwsStateError);
    final withRelations = FactGraphService(
        candidateStorage: host.candidates,
        entityStorage: host.entities,
        factStorage: host.facts,
        viewStorage: host.views,
        relationStorage: host.relations);
    await expectLater(withRelations.confirmRelation('r'), throwsA(anything));
    await expectLater(svc.transitionFact('nope', 'x'), throwsArgumentError);
    await expectLater(
        svc.correctFact(factId: 'a', newFactId: 'b'), throwsArgumentError);
    await host.facts.saveFact(Fact(
        factId: 'a',
        workspaceId: 'w1',
        factType: 'x',
        summary: 's',
        occurredAt: t0,
        candidateId: 'c',
        createdAt: t0));
    await expectLater(svc.correctFact(factId: 'a', newFactId: 'b'),
        throwsArgumentError); // b is missing
    await expectLater(svc.reproduceView('nope'), throwsArgumentError);
  });

  test('a fragment of another workspace cannot join a candidate', () async {
    await host.candidates.saveCandidate(cand('a'));
    await expectLater(
        svc.addToCandidate('a', fragments: [
          Fragment(
              fragmentId: 'f',
              workspaceId: 'w9',
              evidenceId: 'e',
              confidence: 0.5,
              createdAt: t0)
        ]),
        throwsStateError);
  });

  test('a correction can change the summary and names who made it', () async {
    await host.facts.saveFact(Fact(
        factId: 'a',
        workspaceId: 'w1',
        factType: 'x',
        summary: 'old',
        occurredAt: t0,
        candidateId: 'c',
        createdAt: t0));
    final r = await svc.applyFactCorrection(
        'a', {'summary': 'new', 'amount': 5},
        correctedBy: 'kim');
    expect(r.newFact.summary, 'new');
    expect(r.newFact.metadata['correction']['by'], 'kim');
    expect(r.newFact.actor, 'kim');
  });

  test(
      'views of schedule and expense families are reproduced with their computers',
      () async {
    for (final type in ['scheduleWeekly', 'expenseMonthly', 'custom']) {
      final computed = await svc.computeView(
          workspaceId: 'w1',
          viewType: type,
          title: type,
          period: ViewPeriod(
              start: t0.subtract(const Duration(days: 1)),
              end: t0.add(const Duration(days: 1))),
          scope: 'all',
          policyVersion: '1',
          asOf: t0);
      final re = await svc.reproduceView(computed.viewId);
      expect(re.view.viewId, computed.viewId);
    }
  });
}
