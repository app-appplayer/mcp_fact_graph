/// ExactNameEntityResolver - resolves a mention to an existing entity by exact
/// (normalised) canonical name or alias, without an LLM.
library;

import '../domain/entities/entity.dart';
import '../ports/llm_port.dart';
import '../ports/storage_port.dart';

/// Default [EntityResolutionPort]: a mention that equals an entity's name or
/// alias resolves to it; anything else is a new entity.
///
/// Names compare through [normalizeEntityName]. Within the matches, an entity
/// of the hinted type wins; the rest are returned as alternatives.
class ExactNameEntityResolver implements EntityResolutionPort {
  final EntityStoragePort _entities;

  ExactNameEntityResolver({required EntityStoragePort entities})
      : _entities = entities;

  @override
  Future<EntityResolutionResult> resolve(EntityResolutionInput input) async {
    final matches = await findEntitiesByExactName(
      _entities,
      input.name,
      workspaceId: input.workspaceId,
    );
    final active =
        matches.where((e) => e.status != EntityStatus.merged).toList();
    if (active.isEmpty) {
      return const EntityResolutionResult(
        shouldCreate: true,
        confidence: 1.0,
      );
    }
    final hint = input.typeHint;
    final chosen = active.firstWhere(
      (e) => hint != null && e.type == hint,
      orElse: () => active.first,
    );
    return EntityResolutionResult(
      entityId: chosen.entityId,
      shouldCreate: false,
      confidence: 1.0,
      alternatives: [
        for (final e in active)
          if (e.entityId != chosen.entityId) _match(e),
      ],
    );
  }

  @override
  Future<List<EntityMatch>> findMatches(String query, String entityType) async {
    final found = await _entities.findByName(query);
    return [
      for (final e in found)
        if (e.status != EntityStatus.merged &&
            (entityType.isEmpty || e.type == entityType))
          _match(e),
    ];
  }

  EntityMatch _match(Entity e) => EntityMatch(
        entityId: e.entityId,
        name: e.canonicalName,
        entityType: e.type,
        confidence: 1.0,
        reason: 'exact name or alias',
      );
}
