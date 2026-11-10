// Data model alignment (spec 03): Relation.workspaceId, View.createdAt,
// inputFactIds / modifiedFactIds.

import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:test/test.dart';

void main() {
  final t0 = DateTime.utc(2026, 6, 1);

  test('Relation carries its workspace; older data still answers', () {
    final r = Relation(
        relationId: 'r',
        fromEntityId: 'a',
        toEntityId: 'b',
        relationType: 'x',
        workspaceId: 'w1',
        createdAt: t0);
    expect(r.workspace, 'w1');
    expect(Relation.fromJson(r.toJson()).workspaceId, 'w1');
    final old = Relation(
        relationId: 'r',
        fromEntityId: 'a',
        toEntityId: 'b',
        relationType: 'x',
        attributes: const {'workspaceId': 'w9'},
        createdAt: t0);
    expect(old.workspaceId, isNull);
    expect(old.workspace, 'w9');
    expect(old.copyWith(workspaceId: 'w2').workspace, 'w2');
  });

  test(
      'relations are queried by workspace from the field or the older attribute',
      () async {
    final c = InMemoryStorageContainer();
    await c.relations.saveRelation(Relation(
        relationId: 'new',
        fromEntityId: 'a',
        toEntityId: 'b',
        relationType: 'x',
        workspaceId: 'w1',
        createdAt: t0));
    await c.relations.saveRelation(Relation(
        relationId: 'old',
        fromEntityId: 'a',
        toEntityId: 'c',
        relationType: 'x',
        attributes: const {'workspaceId': 'w1'},
        createdAt: t0));
    await c.relations.saveRelation(Relation(
        relationId: 'other',
        fromEntityId: 'a',
        toEntityId: 'd',
        relationType: 'x',
        workspaceId: 'w2',
        createdAt: t0));
    final r =
        await c.relations.queryRelations(RelationQuery(workspaceId: 'w1'));
    expect(r.map((e) => e.relationId).toSet(), {'new', 'old'});
  });

  test('a relation made through the entities port has the field', () async {
    final rt = FactGraphRuntime.inMemory(defaultWorkspaceId: 'w1');
    final a = await rt.factGraphService
        .resolveOrCreateEntity(workspaceId: 'w1', name: 'A');
    final b = await rt.factGraphService
        .resolveOrCreateEntity(workspaceId: 'w1', name: 'B');
    await rt.entities.linkEntity(a.entityId, b.entityId, 'knows');
    final rels = await rt.relationStorage.getRelationsForEntity(a.entityId);
    expect(rels.single.workspaceId, 'w1');
  });

  test('View.createdAt defaults to computedAt and round-trips', () {
    final v = View(
        viewId: 'v',
        workspaceId: 'w',
        viewType: 't',
        title: 't',
        period: ViewPeriod(start: t0, end: t0.add(const Duration(days: 1))),
        scope: 'all',
        computedAt: t0.add(const Duration(hours: 1)),
        asOf: t0);
    expect(v.createdAt, t0.add(const Duration(hours: 1)));
    final later = v.copyWith(computedAt: t0.add(const Duration(days: 2)));
    expect(
        later.createdAt, v.createdAt); // a recomputation does not make it new
    expect(View.fromJson(later.toJson()).createdAt, v.createdAt);
    expect(View.fromJson({...v.toJson()}..remove('createdAt')).createdAt,
        v.computedAt);
  });

  test('inputFactIds and modifiedFactIds, with the older JSON keys still read',
      () {
    final input =
        RunInput(asOf: t0, policyVersion: 'p', inputFactIds: const ['f1']);
    expect(RunInput.fromJson(input.toJson()).inputFactIds, ['f1']);
    expect(
        RunInput.fromJson({
          'asOf': t0.toIso8601String(),
          'policyVersion': 'p',
          'inputEventIds': ['e1']
        }).inputFactIds,
        ['e1']);
    const out = RunOutput(modifiedFactIds: ['f2']);
    expect(RunOutput.fromJson(out.toJson()).modifiedFactIds, ['f2']);
    expect(
        RunOutput.fromJson({
          'modifiedEventIds': ['e2']
        }).modifiedFactIds,
        ['e2']);
    // ignore: deprecated_member_use_from_same_package
    expect(input.inputEventIds, ['f1']);
    final ctx = GenerationContext(
        asOf: t0,
        policyVersion: 'p',
        inputFactIds: const ['f3'],
        queryHash: 'h');
    expect(GenerationContext.fromJson(ctx.toJson()).inputFactIds, ['f3']);
  });
}
