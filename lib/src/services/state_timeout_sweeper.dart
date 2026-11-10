/// StateTimeoutSweeper - runs the timeouts of the state machines (state machine
/// reference §3..§11).
///
/// A lifecycle says what happens to a record that sits in a state too long: a
/// proposed fragment is rejected after 30 days, a stale summary is escalated
/// after an hour, a deferred claim is rejected after 7 days. The lifecycles
/// hold those as data; nothing happens by itself. A host calls [sweep] on a
/// schedule and this applies every timeout that has come due.
///
/// How long a record has been in its state is read from its `stateHistory`
/// (the last change into that state), or from its last update when it has no
/// history. A timeout with a condition acts only when the condition holds;
/// a timeout without a target (an escalation) acts on the record without
/// changing its state and is not repeated before another full period.
library;

import '../domain/entities/candidate.dart';
import '../domain/entities/claim.dart';
import '../domain/entities/evaluation_run.dart';
import '../domain/entities/evidence.dart';
import '../domain/entities/fragment.dart';
import '../domain/entities/pattern.dart';
import '../domain/entities/summary_node.dart';
import '../ports/profile_storage_port.dart';
import '../ports/storage_port.dart';
import '../state/lifecycles.dart';
import '../state/state_machine.dart';
import '../state/transitions.dart';
import '../storage/fact_graph_storages.dart';
import 'fact_graph_service.dart';
import 'summary_refresh_service.dart';

/// A timeout that was applied.
class AppliedTimeout {
  const AppliedTimeout({
    required this.entityType,
    required this.entityId,
    required this.state,
    required this.action,
    this.target,
  });

  final String entityType, entityId, state, action;

  /// Null for an escalation, which keeps the record in its state.
  final String? target;

  @override
  String toString() =>
      '$entityType/$entityId $state -> ${target ?? 'escalated'} ($action)';
}

class TimeoutSweepResult {
  const TimeoutSweepResult(this.applied, this.checked);

  final List<AppliedTimeout> applied;

  /// Records examined that were in a state with a timeout.
  final int checked;

  Iterable<AppliedTimeout> get moved => applied.where((a) => a.target != null);
  Iterable<AppliedTimeout> get escalated =>
      applied.where((a) => a.target == null);
}

class _Rec {
  _Rec({
    required this.type,
    required this.id,
    required this.state,
    required this.enteredAt,
    required this.apply,
    this.escalatedAt,
    this.facts = const {},
  });

  final String type, id, state;
  final DateTime enteredAt;

  /// Facts a condition may read (`fragmentCount`, `confirmationScore`, ...).
  final Map<String, num> facts;
  final DateTime? escalatedAt;

  /// Move the record to [target] (null: escalate in place), recording [action].
  final Future<void> Function(String? target, String action) apply;
}

class StateTimeoutSweeper {
  StateTimeoutSweeper({
    required FactGraphStorages storages,
    FactGraphService? graph,
    SummaryRefreshService? summaryRefresh,
    DateTime Function()? clock,
  })  : _s = storages,
        _graph = graph,
        _refresh = summaryRefresh,
        _clock = clock ?? DateTime.now;

  final FactGraphStorages _s;
  final FactGraphService? _graph;
  final SummaryRefreshService? _refresh;
  final DateTime Function() _clock;

  DateTime _entered(
      Map<String, dynamic>? metadata, String state, DateTime fallback) {
    DateTime? at;
    for (final c in readStateHistory(metadata)) {
      if (c.to == state) at = c.at;
    }
    return at ?? fallback;
  }

  DateTime? _escalated(Map<String, dynamic>? metadata) =>
      DateTime.tryParse('${(metadata?['timeoutEscalatedAt'])}');

  Map<String, dynamic> _moved(Map<String, dynamic>? metadata, String from,
          String to, String action, DateTime now) =>
      withStateChange(
          metadata,
          StateChange(
              from: from,
              to: to,
              trigger: 'timeout.$action',
              at: now,
              reason: 'state timeout'));

  /// Apply every timeout that is due for [workspaceId] as of [now] (default:
  /// the clock). With [dryRun] nothing is changed: the result lists what would
  /// be.
  Future<TimeoutSweepResult> sweep(String workspaceId,
      {DateTime? now, bool dryRun = false}) async {
    final at = now ?? _clock();
    final records = await _records(workspaceId, at);
    final applied = <AppliedTimeout>[];
    var checked = 0;
    for (final r in records) {
      final def = lifecycles[r.type];
      if (def == null) continue;
      for (final t in def.timeoutsOf(r.state)) {
        checked++;
        if (at.difference(r.enteredAt) < t.after) continue;
        if (!_condition(t.condition, r)) continue;
        if (t.target == null) {
          final last = r.escalatedAt;
          if (last != null && at.difference(last) < t.after) continue;
        }
        if (!dryRun) await r.apply(t.target, t.action);
        applied.add(AppliedTimeout(
            entityType: r.type,
            entityId: r.id,
            state: r.state,
            action: t.action,
            target: t.target));
        break;
      }
    }
    return TimeoutSweepResult(applied, checked);
  }

  /// The built-in conditions of the lifecycles' timeouts.
  bool _condition(String? condition, _Rec r) {
    if (condition == null) return true;
    final f = r.facts;
    switch (condition) {
      case 'fragmentCount < 2':
        return (f['fragmentCount'] ?? 0) < 2;
      case 'autoConfirmScore >= 0.9':
        return (f['autoConfirmScore'] ?? 0) >= 0.9;
      case 'confirmationScore < 0.5':
        return (f['confirmationScore'] ?? 0) < 0.5;
      case 'noFixAttempts':
        return (f['fixAttempts'] ?? 0) == 0;
    }
    return false;
  }

  Future<List<_Rec>> _records(String ws, DateTime now) async {
    final out = <_Rec>[];

    // evidence (QUARANTINE escalates) and fragments (PROPOSED auto-rejects)
    final evidence =
        await _s.evidence.queryEvidence(EvidenceQuery(workspaceId: ws));
    for (final e in evidence) {
      if (e.status == EvidenceStatus.quarantine) {
        out.add(_Rec(
          type: 'evidence',
          id: e.evidenceId,
          state: 'QUARANTINE',
          enteredAt: _entered(e.metadata, 'QUARANTINE', e.ingestedAt),
          escalatedAt: _escalated(e.metadata),
          apply: (target, action) async {
            await _s.evidence.saveEvidence(e.copyWith(metadata: {
              ...e.metadata,
              'timeoutEscalatedAt': now.toUtc().toIso8601String(),
              'needsReview': {
                'reason': 'quarantined too long',
                'action': action
              },
            }));
          },
        ));
      }
      for (final f in await _s.evidence.getFragments(e.evidenceId)) {
        if (f.status != FragmentStatus.proposed) continue;
        out.add(_Rec(
          type: 'fragment',
          id: f.fragmentId,
          state: 'PROPOSED',
          enteredAt: _entered(f.metadata, 'PROPOSED', f.createdAt),
          apply: (target, action) async {
            await _s.evidence.saveFragments([
              f.copyWith(
                  status: FragmentStatus.rejected,
                  metadata:
                      _moved(f.metadata, 'PROPOSED', target!, action, now)),
            ]);
          },
        ));
      }
    }

    // candidates
    for (final c in await _s.candidates
        .queryCandidates(CandidateQuery(workspaceId: ws))) {
      if (c.status != CandidateStatus.qualifying &&
          c.status != CandidateStatus.ready) {
        continue;
      }
      final state =
          c.status == CandidateStatus.qualifying ? 'QUALIFYING' : 'READY';
      out.add(_Rec(
        type: 'candidate',
        id: c.candidateId,
        state: state,
        enteredAt: c.updatedAt,
        facts: {
          'fragmentCount': c.fragmentIds.length,
          'autoConfirmScore': c.confidence
        },
        apply: (target, action) async {
          final graph = _graph;
          if (target == 'CONFIRMED' && graph != null) {
            await graph.confirmCandidate(c.candidateId,
                actor: 'timeout.$action');
          } else if (target == 'REJECTED') {
            await _s.candidates.saveCandidate(c.copyWith(
              status: CandidateStatus.rejected,
              updatedAt: now,
              auditTrail: [
                ...c.auditTrail,
                AuditEntry(
                    timestamp: now,
                    action: 'timeout',
                    changes: {'from': state, 'to': target, 'action': action},
                    reason: 'state timeout'),
              ],
            ));
          }
        },
      ));
    }

    // summaries
    for (final s in await _s.context
        .querySummaryNodes(SummaryNodeQuery(workspaceId: ws))) {
      if (s.status == SummaryStatus.stale) {
        out.add(_Rec(
          type: 'summary',
          id: s.summaryId,
          state: 'STALE',
          enteredAt: _entered(s.metadata, 'STALE', s.updatedAt),
          escalatedAt: _escalated(s.metadata),
          apply: (target, action) async {
            await _refresh?.enqueue(s.summaryId,
                modifier: RefreshModifier.high,
                triggerEvent: 'timeout.$action');
            final fresh = await _s.context.getSummaryNode(s.summaryId) ?? s;
            await _s.context.saveSummaryNode(fresh.copyWith(metadata: {
              ...?fresh.metadata,
              'timeoutEscalatedAt': now.toUtc().toIso8601String(),
            }));
          },
        ));
      } else if (s.status == SummaryStatus.refreshFail) {
        out.add(_Rec(
          type: 'summary',
          id: s.summaryId,
          state: 'REFRESH_FAIL',
          enteredAt: _entered(s.metadata, 'REFRESH_FAIL', s.updatedAt),
          apply: (target, action) async {
            await _s.context.saveSummaryNode(s.copyWith(
              status: SummaryStatus.archived,
              updatedAt: now,
              metadata:
                  _moved(s.metadata, 'REFRESH_FAIL', target!, action, now),
            ));
          },
        ));
      }
    }

    // claims
    for (final c in await _s.context.queryClaims(ClaimQuery(workspaceId: ws))) {
      if (c.verificationStatus != ClaimStatus.deferred) continue;
      out.add(_Rec(
        type: 'claim',
        id: c.claimId,
        state: 'DEFERRED',
        enteredAt: _entered(c.metadata, 'DEFERRED', c.createdAt),
        apply: (target, action) async {
          await _s.context.saveClaim(c.copyWith(
            verificationStatus: ClaimStatus.rejected,
            metadata: _moved(c.metadata, 'DEFERRED', target!, action, now),
          ));
        },
      ));
    }

    // patterns
    for (final p
        in await _s.skillOps.queryPatterns(PatternQuery(workspaceId: ws))) {
      if (p.status != PatternStatus.proposed) continue;
      out.add(_Rec(
        type: 'pattern',
        id: p.patternId,
        state: 'PROPOSED',
        enteredAt: _entered(p.metadata, 'PROPOSED', p.createdAt),
        facts: {'confirmationScore': p.confidence},
        apply: (target, action) async {
          await _s.skillOps.savePattern(p.copyWith(
            status: PatternStatus.rejected,
            updatedAt: now,
            metadata: _moved(p.metadata, 'PROPOSED', target!, action, now),
          ));
        },
      ));
    }

    // evaluation runs
    for (final e in await _s.skillOps
        .queryEvaluationRuns(EvaluationRunQuery(workspaceId: ws))) {
      if (e.status != EvaluationStatus.pending &&
          e.status != EvaluationStatus.running) {
        continue;
      }
      final state =
          e.status == EvaluationStatus.pending ? 'PENDING' : 'RUNNING';
      out.add(_Rec(
        type: 'evaluation_run',
        id: e.evaluationId,
        state: state,
        enteredAt: _entered(e.metadata, state, e.createdAt),
        apply: (target, action) async {
          await _s.skillOps.saveEvaluationRun(e.copyWith(
            status: target == 'RUNNING'
                ? EvaluationStatus.running
                : EvaluationStatus.timeout,
            metadata: _moved(e.metadata, state, target!, action, now),
          ));
        },
      ));
    }

    // profiles
    for (final p in await _s.profiles.queryProfiles(workspaceId: ws)) {
      if (p.status != ProfileEntityStatus.validating &&
          p.status != ProfileEntityStatus.validationFail) {
        continue;
      }
      final state = p.status == ProfileEntityStatus.validating
          ? 'VALIDATING'
          : 'VALIDATION_FAIL';
      out.add(_Rec(
        type: 'profile',
        id: p.profileId,
        state: state,
        enteredAt: _entered(p.metadata, state, p.updatedAt),
        facts: {'fixAttempts': (p.metadata['fixAttempts'] as num?) ?? 0},
        apply: (target, action) async {
          await _s.profiles.saveProfile(p.copyWith(
            status: target == 'DEPRECATED'
                ? ProfileEntityStatus.deprecated
                : ProfileEntityStatus.validationFail,
            updatedAt: now,
            metadata: _moved(p.metadata, state, target!, action, now),
          ));
        },
      ));
    }
    return out;
  }
}
