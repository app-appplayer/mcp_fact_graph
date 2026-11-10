// Integrity rules on edges of the data: candidates behind facts, overlapping
// relations, rubric versions, bundles with inactive summaries, thresholds, and
// the change hook on entities and views.

import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:test/test.dart';

void main() {
  final t0 = DateTime.utc(2026, 6, 1, 12);
  late InMemoryStorageContainer c;

  setUp(() => c = InMemoryStorageContainer());

  Relation rel(String id, {DateTime? from, DateTime? to}) => Relation(
        relationId: id,
        fromEntityId: 'a',
        toEntityId: 'b',
        relationType: 'knows',
        validFrom: from,
        validTo: to,
        attributes: const {'workspaceId': 'w1'},
        createdAt: t0,
      );

  test('XL-2: a fact whose candidate is still open', () async {
    await c.candidates.saveCandidate(Candidate(
        candidateId: 'c1',
        workspaceId: 'w1',
        objectType: 'note',
        confidence: 0.5,
        createdAt: t0,
        updatedAt: t0));
    await c.facts.saveFact(Fact(
        factId: 'f1',
        workspaceId: 'w1',
        factType: 'note',
        summary: 's',
        occurredAt: t0,
        candidateId: 'c1',
        createdAt: t0));
    final r = await IntegrityService(c).verify('w1');
    expect(r.byRule('XL-2'), hasLength(1));
  });

  test('RE-6: relations over periods that do and do not overlap', () async {
    final day = const Duration(days: 1);
    // open-ended on both sides, bounded after bounded, and clear gaps
    await c.relations.saveRelation(rel('open'));
    await c.relations.saveRelation(rel('early', from: t0, to: t0.add(day)));
    await c.relations
        .saveRelation(rel('late', from: t0.add(day * 3), to: t0.add(day * 4)));
    await c.relations.saveRelation(rel('startsOpen', to: t0.add(day * 10)));
    await c.relations.saveRelation(rel('endsOpen', from: t0.add(day * 20)));
    final r = await IntegrityService(c).verify('w1', rules: {'RE-6'});
    expect(r.byRule('RE-6'), isNotEmpty);
  });

  test('ER-1: an evaluation against another version of its rubric', () async {
    await c.skillOps.saveRubric(Rubric(
        rubricId: 'rb',
        workspaceId: 'w1',
        name: 'n',
        description: 'd',
        version: '2.0.0',
        createdAt: t0,
        updatedAt: t0));
    await c.skillOps.saveEvaluationRun(EvaluationRun(
        evaluationId: 'e1',
        workspaceId: 'w1',
        rubricId: 'rb',
        rubricVersion: '1.0.0',
        policyVersion: '1',
        asOf: t0,
        input: const EvaluationInput(targetType: 'x'),
        createdAt: t0));
    final r = await IntegrityService(c).verify('w1', rules: {'ER-1'});
    expect(r.byRule('ER-1').single.severity, IntegritySeverity.warning);
  });

  test('CB-2: a summary that is no longer active', () {
    final bundle = InternalContextBundle(
        bundleId: 'b',
        workspaceId: 'w1',
        query: 'q',
        asOf: t0,
        policyVersion: '1',
        summaries: [
          SummaryNode(
              summaryId: 's',
              workspaceId: 'w1',
              summaryText: 't',
              asOf: t0,
              policyVersion: '1',
              status: SummaryStatus.stale,
              scope: const SummaryScope(scopeType: 'topic'),
              createdAt: t0,
              updatedAt: t0)
        ],
        createdAt: t0);
    expect(validateContextBundle(bundle).map((v) => v.rule), contains('CB-2'));
  });

  test('RB-3: thresholds must rise, whichever pair is wrong', () {
    Rubric rubric(Map<String, dynamic> t) => Rubric(
        rubricId: 'r',
        workspaceId: 'w1',
        name: 'n',
        description: 'd',
        thresholds: t,
        createdAt: t0,
        updatedAt: t0);
    expect(
        validateRubric(rubric({'fail': 0.5, 'pass': 0.4})).map((v) => v.rule),
        contains('RB-3'));
    expect(
        validateRubric(rubric({'pass': 0.9, 'excellent': 0.8}))
            .map((v) => v.rule),
        contains('RB-3'));
    expect(
        validateRubric(rubric({'fail': 0.9, 'excellent': 0.8}))
            .map((v) => v.rule),
        contains('RB-3'));
    expect(
        validateRubric(rubric({'fail': 0.1, 'pass': 0.5, 'excellent': 0.9}))
            .map((v) => v.rule),
        isNot(contains('RB-3')));
    final existing = rubric({});
    expect(
        validateRubric(rubric({}), existing), isA<List<IntegrityViolation>>());
  });

  test('writes of entities and views are reported to the change hook',
      () async {
    final seen = <String>[];
    final s = ValidatingStorages(c, const IntegrityConfig(),
        (type, id, before, after) async {
      seen.add(
          '$type:$id:${before == null ? 'new' : 'old'}:${after == null ? 'gone' : 'set'}');
    });
    await s.entities.saveEntity(Entity(
        entityId: 'e',
        workspaceId: 'w1',
        type: 'person',
        canonicalName: 'Kim',
        createdAt: t0,
        updatedAt: t0));
    expect(await findEntitiesByExactName(s.entities, 'kim'), hasLength(1));
    await s.entities.deleteEntity('e');
    await s.entities.deleteEntity('nope'); // nothing there: no report
    final view = View(
        viewId: 'v',
        workspaceId: 'w1',
        viewType: 'daily',
        title: 't',
        period: ViewPeriod(start: t0, end: t0.add(const Duration(days: 1))),
        scope: 's',
        computedAt: t0,
        asOf: t0);
    await s.views.saveView(view);
    await s.views.deleteView('v');
    await s.views.deleteView('v');
    expect(seen, [
      'entity:e:new:set',
      'entity:e:old:gone',
      'view:v:new:set',
      'view:v:old:gone'
    ]);
    final plain = ValidatingStorages(c);
    await plain.views.deleteView('v'); // no hook: just deletes
  });
}
