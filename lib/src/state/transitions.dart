/// Helpers that connect a Dart status enum to its lifecycle.
library;

import 'state_machine.dart';

/// `testFail` -> `TEST_FAIL`, the way the lifecycles write states.
String stateName(Enum status) => status.name
    .replaceAllMapped(RegExp(r'[A-Z]'), (m) => '_${m[0]}')
    .toUpperCase();

/// The enum value whose state name is [state]; null when none is.
E? statusFromState<E extends Enum>(List<E> values, String state) {
  for (final v in values) {
    if (stateName(v) == state) return v;
  }
  return null;
}

/// Statuses stored before the lifecycles were added, read as the lifecycle
/// state they stand for (upper snake case on both sides). A status that is a
/// lifecycle state needs no entry.
const Map<String, Map<String, String>> legacyStates = {
  // Extraction progress: pending/processing = captured and not yet vetted,
  // extracted = vetted, failed = needs a look.
  'evidence': {
    'PENDING': 'CAPTURED',
    'PROCESSING': 'CAPTURED',
    'EXTRACTED': 'VERIFIED',
    'FAILED': 'QUARANTINE',
  },
  // A confirmed fact is a current one; a reclassified one has been corrected.
  'fact': {
    'CONFIRMED': 'ACTIVE',
    'RECLASSIFIED': 'CORRECTED',
  },
  // Verification verdicts: supported = validated, conflicting = disputed,
  // unsupported = rejected, the rest wait for more evidence.
  'claim': {
    'VERIFYING': 'PENDING',
    'SUPPORTED': 'VALIDATED',
    'UNSUPPORTED': 'REJECTED',
    'CONFLICTING': 'DISPUTED',
    'PARTIALLY_SUPPORTED': 'DEFERRED',
    'UNVERIFIABLE': 'DEFERRED',
    'SPECULATION': 'DEFERRED',
  },
  'evaluation_run': {
    'COMPLETED': 'COMPLETE',
  },
};

/// The lifecycle state of [entity] that [status] stands for.
String lifecycleState(String entity, Enum status) {
  final name = stateName(status);
  return legacyStates[entity]?[name] ?? name;
}

/// The result of applying a trigger to an entity's current status.
class LifecycleMove<E extends Enum> {
  const LifecycleMove({
    required this.from,
    required this.to,
    required this.status,
    required this.transition,
  });

  /// The lifecycle state the entity was in.
  final String from;

  /// The lifecycle state it is in now.
  final String to;

  /// The status value to store for [to].
  final E status;

  /// The transition taken, with the actions the caller carries out.
  final Transition transition;
}

/// Apply [trigger] to an entity whose status is [current], through
/// [definition]. Returns the move, or throws [InvalidTransitionError] when the
/// lifecycle refuses it.
LifecycleMove<E> applyLifecycle<E extends Enum>({
  required StateMachineDefinition definition,
  required List<E> values,
  required String id,
  required E current,
  required String trigger,
  bool? guardHolds,
}) {
  final from = lifecycleState(definition.entity, current);
  final result = definition.transition(from, trigger, guardHolds: guardHolds);
  if (!result.moved) {
    throw InvalidTransitionError(
      entity: definition.entity,
      id: id,
      from: from,
      trigger: trigger,
      refusal: result.refusal!,
    );
  }
  final to = result.next!;
  E? status = statusFromState(values, to);
  if (status == null) {
    // A lifecycle state whose status keeps its older name.
    final aliases = legacyStates[definition.entity] ?? const {};
    for (final entry in aliases.entries) {
      if (entry.value == to) {
        status = statusFromState(values, entry.key);
        if (status != null) break;
      }
    }
  }
  if (status == null) {
    throw StateError('${definition.entity} has no status for $to');
  }
  return LifecycleMove<E>(
    from: from,
    to: to,
    status: status,
    transition: result.transition!,
  );
}

/// A trigger was refused by the lifecycle of [entity] [id].
class InvalidTransitionError extends StateError {
  InvalidTransitionError({
    required this.entity,
    required this.id,
    required this.from,
    required this.trigger,
    required this.refusal,
  }) : super(
          '$entity $id cannot take "$trigger" from $from: ${refusal.name}',
        );

  final String entity;
  final String id;
  final String from;
  final String trigger;
  final TransitionRefusal refusal;
}

/// Reads the `stateHistory` list kept in an entity's metadata.
List<StateChange> readStateHistory(Map<String, dynamic>? metadata) {
  final raw = metadata?['stateHistory'];
  if (raw is! List) return const [];
  return [
    for (final e in raw)
      if (e is Map<String, dynamic>) StateChange.fromJson(e),
  ];
}

/// The metadata with [change] appended to its `stateHistory`.
Map<String, dynamic> withStateChange(
  Map<String, dynamic>? metadata,
  StateChange change,
) =>
    {
      ...?metadata,
      'stateHistory': [
        ...readStateHistory(metadata).map((c) => c.toJson()),
        change.toJson(),
      ],
    };
