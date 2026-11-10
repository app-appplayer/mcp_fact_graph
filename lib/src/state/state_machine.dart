/// StateMachine - the lifecycle of an entity as data: its states, the
/// transitions between them, what triggers each, and the history of what
/// happened.
///
/// A definition says what is allowed; [StateMachineDefinition.transition]
/// applies one trigger and either returns the next state or says why not. The
/// definition holds no entity and calls no storage, so it is the same
/// authority for every host (FR-CTX-*, FR-SKILL-*, the state machine
/// reference).
library;

/// A transition from one or more states to another, fired by [trigger].
class Transition {
  const Transition({
    required this.from,
    required this.to,
    required this.trigger,
    this.guard,
    this.actions = const [],
  });

  /// The states this transition may be taken from.
  final Set<String> from;

  /// The state it leads to.
  final String to;

  /// The event that fires it, written `subject.event` (`fragment.added`).
  final String trigger;

  /// The condition, as the specification words it. The definition does not
  /// evaluate it; the caller passes whether it holds (see
  /// [StateMachineDefinition.transition]).
  final String? guard;

  /// Names of the effects the specification attaches to the transition.
  final List<String> actions;
}

/// A state left on its own after [after]: the machine moves to [target]
/// (or the host acts, when [target] is null) if [condition] holds.
class StateTimeout {
  const StateTimeout({
    required this.state,
    required this.after,
    required this.action,
    this.condition,
    this.target,
  });

  final String state;
  final Duration after;
  final String action;
  final String? condition;
  final String? target;
}

/// Why a trigger was not applied.
enum TransitionRefusal {
  /// The state is not one of the machine's states.
  unknownState,

  /// The state is terminal; nothing leaves it.
  terminalState,

  /// No transition leaves the state on this trigger.
  noSuchTransition,

  /// The transition exists but its guard does not hold.
  guardNotMet,
}

/// The outcome of one [StateMachineDefinition.transition] call.
class TransitionResult {
  const TransitionResult.moved(this.transition) : refusal = null;

  const TransitionResult.refused(this.refusal) : transition = null;

  /// The transition that was taken, or null when refused.
  final Transition? transition;

  /// Why nothing happened, or null when it moved.
  final TransitionRefusal? refusal;

  bool get moved => transition != null;

  /// The state after the call: the transition's target, or null if refused.
  String? get next => transition?.to;
}

/// One entry of an entity's history.
class StateChange {
  const StateChange({
    required this.from,
    required this.to,
    required this.trigger,
    required this.at,
    this.reason,
  });

  final String from;
  final String to;
  final String trigger;
  final DateTime at;
  final String? reason;

  Map<String, dynamic> toJson() => {
        'from': from,
        'to': to,
        'trigger': trigger,
        'at': at.toIso8601String(),
        if (reason != null) 'reason': reason,
      };

  factory StateChange.fromJson(Map<String, dynamic> json) => StateChange(
        from: json['from'] as String,
        to: json['to'] as String,
        trigger: json['trigger'] as String,
        at: DateTime.parse(json['at'] as String),
        reason: json['reason'] as String?,
      );
}

/// The states and transitions of one entity kind.
class StateMachineDefinition {
  StateMachineDefinition({
    required this.entity,
    required this.states,
    required this.initial,
    required this.transitions,
    this.terminal = const {},
    this.timeouts = const [],
  }) {
    assert(states.contains(initial), '$entity: initial state is not a state');
    for (final t in transitions) {
      assert(states.contains(t.to), '$entity: ${t.trigger} -> ${t.to}');
      assert(t.from.every(states.contains), '$entity: ${t.trigger} from');
    }
  }

  /// The entity kind (`candidate`, `pattern`, ...).
  final String entity;

  /// Every state, in the order the specification lists them.
  final List<String> states;

  /// The state a new entity starts in.
  final String initial;

  /// States nothing leaves.
  final Set<String> terminal;

  final List<Transition> transitions;
  final List<StateTimeout> timeouts;

  /// The transitions that leave [state].
  List<Transition> from(String state) => [
        for (final t in transitions)
          if (t.from.contains(state)) t
      ];

  /// The triggers that can fire in [state].
  Set<String> triggersIn(String state) =>
      {for (final t in from(state)) t.trigger};

  /// Whether [trigger] leads somewhere from [state].
  bool canTransition(String state, String trigger) =>
      states.contains(state) &&
      !terminal.contains(state) &&
      from(state).any((t) => t.trigger == trigger);

  /// Apply [trigger] in [state]. [guardHolds] says whether the guard of the
  /// matching transition holds; when it is null the guard is taken to hold, so
  /// a host that checks guards itself can ask only whether the move exists.
  TransitionResult transition(
    String state,
    String trigger, {
    bool? guardHolds,
  }) {
    if (!states.contains(state)) {
      return const TransitionResult.refused(TransitionRefusal.unknownState);
    }
    if (terminal.contains(state)) {
      return const TransitionResult.refused(TransitionRefusal.terminalState);
    }
    final matches = [
      for (final t in from(state))
        if (t.trigger == trigger) t,
    ];
    if (matches.isEmpty) {
      return const TransitionResult.refused(TransitionRefusal.noSuchTransition);
    }
    if (guardHolds == false) {
      return const TransitionResult.refused(TransitionRefusal.guardNotMet);
    }
    return TransitionResult.moved(matches.first);
  }

  /// The timeout of [state], if the specification gives it one.
  List<StateTimeout> timeoutsOf(String state) => [
        for (final t in timeouts)
          if (t.state == state) t
      ];

  /// Every (from, to) pair of the machine.
  Set<(String, String)> get edges => {
        for (final t in transitions)
          for (final f in t.from) (f, t.to),
      };
}
