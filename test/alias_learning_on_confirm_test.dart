// Confirming a candidate under a spelling the entity does not yet answer to
// teaches the entity that spelling (spec 12 §9.7).

import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:test/test.dart';

/// Resolves every name to one entity, as a resolver does for a match a person
/// confirms.
class _AlwaysE1 implements EntityResolutionPort {
  @override
  Future<EntityResolutionResult> resolve(EntityResolutionInput input) async =>
      EntityResolutionResult(
          entityId: 'e1', shouldCreate: false, confidence: 0.95);

  @override
  Future<List<EntityMatch>> findMatches(
          String query, String entityType) async =>
      const [];
}

void main() {
  final t0 = DateTime.utc(2026, 6, 1);

  Candidate candidate(String id, String name) => Candidate(
        candidateId: id,
        workspaceId: 'w1',
        objectType: 'person',
        status: CandidateStatus.open,
        fragmentIds: const [],
        fields: {
          'name':
              CandidateField(value: name, confidence: 1, sourceFragmentId: 'f')
        },
        confidence: 0.9,
        createdAt: t0,
        updatedAt: t0,
      );

  test('the confirmed spelling becomes an alias of the entity it resolved to',
      () async {
    final host = InMemoryStorageContainer();
    await host.entities.saveEntity(Entity(
        entityId: 'e1',
        workspaceId: 'w1',
        type: 'person',
        canonicalName: 'Kim Minsu',
        createdAt: t0,
        updatedAt: t0));
    final rt = FactGraphRuntime.fromStorages(host,
        defaultWorkspaceId: 'w1', entityResolver: _AlwaysE1());
    await host.candidates.saveCandidate(candidate('c1', 'Dr. K'));
    final r = await rt.factGraphService.confirmCandidate('c1');
    expect(r.entityId, 'e1');
    final e = (await host.entities.getEntity('e1'))!;
    expect(e.aliases, contains('Dr. K'));
    // and a later candidate with that spelling now matches exactly
    await host.candidates.saveCandidate(candidate('c2', 'Dr. K'));
    expect((await rt.factGraphService.confirmCandidate('c2')).entityId, 'e1');
    expect(
        (await host.entities.getEntity('e1'))!
            .aliases
            .where((a) => a == 'Dr. K')
            .length,
        1);
  });

  test('a name the entity already answers to adds nothing', () async {
    final host = InMemoryStorageContainer();
    await host.entities.saveEntity(Entity(
        entityId: 'e1',
        workspaceId: 'w1',
        type: 'person',
        canonicalName: 'Kim Minsu',
        createdAt: t0,
        updatedAt: t0));
    final rt = FactGraphRuntime.fromStorages(host,
        defaultWorkspaceId: 'w1', entityResolver: _AlwaysE1());
    await host.candidates.saveCandidate(candidate('c1', 'kim  minsu'));
    await rt.factGraphService.confirmCandidate('c1');
    expect((await host.entities.getEntity('e1'))!.aliases, isEmpty);
  });
}
