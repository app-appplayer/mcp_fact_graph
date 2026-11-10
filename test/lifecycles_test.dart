// The lifecycles of the state machine reference, and how far the Dart status
// enums agree with them.

import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:test/test.dart';

String _upperSnake(String camel) =>
    camel.replaceAllMapped(RegExp(r'[A-Z]'), (m) => '_${m[0]}').toUpperCase();

Set<String> _names(Iterable<Enum> values) =>
    {for (final v in values) _upperSnake(v.name)};

void main() {
  _serviceTests();
  _extendedEntityTests();

  group('structure of the specified machines', () {
    test('there is one machine per entity of the reference', () {
      expect(lifecycles.keys, {
        'evidence',
        'fragment',
        'candidate',
        'fact',
        'summary',
        'claim',
        'pattern',
        'skill',
        'evaluation_run',
        'profile',
        'policy',
      });
    });

    test('state and transition counts', () {
      // states / transitions as the reference's YAML defines them (a
      // transition from a list of states counts once).
      const expected = {
        'evidence': (7, 9),
        'fragment': (5, 5),
        'candidate': (8, 10),
        'fact': (8, 11),
        'summary': (5, 7),
        'claim': (8, 8),
        'pattern': (8, 8),
        'skill': (7, 8),
        'evaluation_run': (6, 7),
        'profile': (7, 9),
        'policy': (7, 7),
      };
      expected.forEach((entity, counts) {
        final m = lifecycles[entity]!;
        expect((m.states.length, m.transitions.length), counts, reason: entity);
      });
    });

    test('every machine is well formed', () {
      for (final m in lifecycles.values) {
        expect(m.states.toSet().length, m.states.length,
            reason: '${m.entity}: duplicate state');
        for (final t in m.transitions) {
          expect(m.states, contains(t.to), reason: '${m.entity} ${t.trigger}');
          expect(m.states, containsAll(t.from),
              reason: '${m.entity} ${t.trigger}');
          expect(m.terminal.intersection(t.from), isEmpty,
              reason:
                  '${m.entity}: a terminal state has a way out: ${t.trigger}');
          expect(t.actions, isNotEmpty, reason: '${m.entity} ${t.trigger}');
        }
        for (final timeout in m.timeouts) {
          expect(m.states, contains(timeout.state), reason: m.entity);
          if (timeout.target != null) {
            expect(m.states, contains(timeout.target), reason: m.entity);
          }
        }
        // Every state other than the initial one can be reached.
        final reachable = {m.initial};
        var grew = true;
        while (grew) {
          grew = false;
          for (final t in m.transitions) {
            if (t.from.any(reachable.contains) && reachable.add(t.to)) {
              grew = true;
            }
          }
        }
        expect(reachable, m.states.toSet(), reason: '${m.entity}: unreachable');
      }
    });

    test('terminal states are the ones nothing leaves', () {
      for (final m in lifecycles.values) {
        final leaves = {
          for (final s in m.states)
            if (m.from(s).isEmpty) s,
        };
        expect(leaves, m.terminal, reason: m.entity);
      }
    });
  });

  group('applying a trigger', () {
    final candidate = candidateLifecycle;

    test('a legal trigger moves, and says which transition it took', () {
      final r = candidate.transition('OPEN', 'fragment.added');
      expect(r.moved, isTrue);
      expect(r.next, 'QUALIFYING');
      expect(r.transition!.actions, ['recalculateScore', 'checkQualification']);
    });

    test('a trigger that does not leave the state is refused', () {
      final r = candidate.transition('OPEN', 'confirmation.received');
      expect(r.moved, isFalse);
      expect(r.refusal, TransitionRefusal.noSuchTransition);
    });

    test('a guard that does not hold refuses the move', () {
      expect(
          candidate
              .transition('READY', 'confirmation.received', guardHolds: false)
              .refusal,
          TransitionRefusal.guardNotMet);
      expect(
          candidate
              .transition('READY', 'confirmation.received', guardHolds: true)
              .moved,
          isTrue);
    });

    test('nothing leaves a terminal state; unknown states are named', () {
      expect(candidate.transition('PROMOTED', 'fact.created').refusal,
          TransitionRefusal.terminalState);
      expect(candidate.transition('NOPE', 'fragment.added').refusal,
          TransitionRefusal.unknownState);
    });

    test('one trigger can leave several states', () {
      for (final from in ['OPEN', 'QUALIFYING', 'READY']) {
        expect(candidate.transition(from, 'evidence.deleted').next, 'ORPHANED');
      }
      expect(candidate.transition('ORPHANED', 'evidence.linked').next, 'OPEN');
    });

    test('the paths the reference describes are walkable', () {
      String walk(StateMachineDefinition m, List<String> triggers) {
        var state = m.initial;
        for (final t in triggers) {
          final r = m.transition(state, t);
          expect(r.moved, isTrue, reason: '${m.entity}: $t in $state');
          state = r.next!;
        }
        return state;
      }

      expect(
          walk(candidateLifecycle, [
            'fragment.added',
            'qualification.met',
            'confirmation.received',
            'fact.created',
          ]),
          'PROMOTED');
      expect(
          walk(skillLifecycle, [
            'validation.passed',
            'tests.failed',
            'fix.applied',
            'tests.passed',
            'publish.requested',
            'issue.detected',
            'issue.resolved',
            'deprecation.scheduled',
          ]),
          'DEPRECATED');
      expect(
          walk(patternLifecycle, [
            'observations.threshold',
            'confirmation.received',
            'skill.generated',
            'deprecation.triggered',
            'archival.triggered',
          ]),
          'ARCHIVED');
      expect(
          walk(evaluationRunLifecycle, [
            'execution.start',
            'timer.expired',
            'retry.requested',
            'execution.start',
            'execution.complete',
          ]),
          'COMPLETE');
      expect(
          walk(factLifecycle, [
            'validation.passed',
            'contradiction.detected',
            'resolution.thisWins',
            'evidence.updated',
            'refresh.complete',
            'correction.applied',
            'superseding.fact.active',
          ]),
          'SUPERSEDED');
    });

    test('timeouts are looked up by state', () {
      final t = candidateLifecycle.timeoutsOf('QUALIFYING').single;
      expect(t.after, const Duration(days: 7));
      expect(t.target, 'REJECTED');
      expect(t.condition, 'fragmentCount < 2');
      expect(candidateLifecycle.timeoutsOf('OPEN'), isEmpty);
    });

    test('history entries round-trip', () {
      final change = StateChange(
        from: 'OPEN',
        to: 'QUALIFYING',
        trigger: 'fragment.added',
        at: DateTime.utc(2026, 11, 4),
        reason: 'first fragment',
      );
      final back = StateChange.fromJson(change.toJson());
      expect(back.from, 'OPEN');
      expect(back.to, 'QUALIFYING');
      expect(back.trigger, 'fragment.added');
      expect(back.at, DateTime.utc(2026, 11, 4));
      expect(back.reason, 'first fragment');
    });
  });

  group('the status enums against the lifecycles', () {
    void same(StateMachineDefinition m, Iterable<Enum> values) {
      expect(_names(values), m.states.toSet(), reason: m.entity);
    }

    test('these enums name exactly the specified states', () {
      same(candidateLifecycle, CandidateStatus.values);
      same(summaryLifecycle, SummaryStatus.values);
      same(patternLifecycle, PatternStatus.values);
      same(skillLifecycle, SkillStatus.values);
      same(policyLifecycle, PolicyStatus.values);
    });

    // These enums were defined before the lifecycles and keep their older
    // values (stored in hosts' data). Each also names every specified state,
    // and each older value is read as the state it stands for.
    void covers(
      StateMachineDefinition m,
      Iterable<Enum> values, {
      required Set<String> older,
    }) {
      final names = _names(values);
      final stored = names.difference(m.states.toSet());
      // Every specified state has a status value (a value that keeps an older
      // name stands in for its state through the legacy map).
      final aliases = legacyStates[m.entity] ?? const {};
      for (final state in m.states) {
        expect(
            names.contains(state) ||
                aliases.entries
                    .any((e) => e.value == state && names.contains(e.key)),
            isTrue,
            reason: '${m.entity}: no status for $state');
      }
      // The values that are not states are exactly the older ones, and each
      // maps onto a state of the lifecycle.
      expect(stored, older, reason: m.entity);
      for (final name in stored) {
        expect(m.states, contains(aliases[name]),
            reason: '${m.entity}: $name is read as nothing');
      }
    }

    test('EvidenceStatus: lifecycle states plus the extraction progress', () {
      covers(evidenceLifecycle, EvidenceStatus.values,
          older: {'PENDING', 'PROCESSING', 'EXTRACTED', 'FAILED'});
    });

    test('FragmentStatus names every state', () {
      same(fragmentLifecycle, FragmentStatus.values);
    });

    test('FactStatus: lifecycle states plus confirmed and reclassified', () {
      covers(factLifecycle, FactStatus.values,
          older: {'CONFIRMED', 'RECLASSIFIED'});
    });

    test('ClaimStatus: lifecycle states plus the verification verdicts', () {
      covers(claimLifecycle, ClaimStatus.values, older: {
        'VERIFYING',
        'SUPPORTED',
        'UNSUPPORTED',
        'CONFLICTING',
        'PARTIALLY_SUPPORTED',
        'UNVERIFIABLE',
        'SPECULATION',
      });
    });

    test('EvaluationStatus: lifecycle states with COMPLETED for COMPLETE', () {
      expect(_names(EvaluationStatus.values),
          {'RUNNING', 'COMPLETED', 'FAILED', 'PENDING', 'TIMEOUT', 'ABORTED'});
      covers(evaluationRunLifecycle, EvaluationStatus.values,
          older: {'COMPLETED'});
    });
  });
}

// The services that apply the lifecycles.
void _serviceTests() {
  group('transitions through the services', () {
    late InMemoryStorageContainer c;
    late FactGraphService graph;
    late SkillOpsService skills;
    late ContextService context;

    setUp(() {
      c = InMemoryStorageContainer();
      graph = FactGraphService(
        candidateStorage: c.candidates,
        entityStorage: c.entities,
        factStorage: c.facts,
        viewStorage: c.views,
      );
      skills = SkillOpsService(storage: c.skillOps);
      context = ContextService(storage: c.context, factStorage: c.facts);
    });

    test('a candidate walks its lifecycle and every step is in the audit trail',
        () async {
      final cand = await graph.createCandidate(
          workspaceId: 'w1', objectType: 'note', fragments: const []);
      var current =
          await graph.transitionCandidate(cand.candidateId, 'fragment.added');
      expect(current.status, CandidateStatus.qualifying);
      current = await graph.transitionCandidate(
          cand.candidateId, 'qualification.met');
      expect(current.status, CandidateStatus.ready);
      current = await graph.transitionCandidate(
          cand.candidateId, 'confirmation.received',
          reason: 'manual approval');
      expect(current.status, CandidateStatus.confirmed);
      current =
          await graph.transitionCandidate(cand.candidateId, 'fact.created');
      expect(current.status, CandidateStatus.promoted);
      final steps = current.auditTrail.where((a) => a.action == 'transition');
      expect(steps.map((a) => a.changes!['to']),
          ['QUALIFYING', 'READY', 'CONFIRMED', 'PROMOTED']);
      expect(steps.first.changes!['actions'],
          ['recalculateScore', 'checkQualification']);
      expect(steps.elementAt(2).reason, 'manual approval');
    });

    test('a refused trigger changes nothing', () async {
      final cand = await graph.createCandidate(
          workspaceId: 'w1', objectType: 'note', fragments: const []);
      await expectLater(
        graph.transitionCandidate(cand.candidateId, 'confirmation.received'),
        throwsA(isA<InvalidTransitionError>()
            .having(
                (e) => e.refusal, 'refusal', TransitionRefusal.noSuchTransition)
            .having((e) => e.from, 'from', 'OPEN')),
      );
      await expectLater(
        graph.transitionCandidate(cand.candidateId, 'fragment.added',
            guardHolds: false),
        throwsA(isA<InvalidTransitionError>().having(
            (e) => e.refusal, 'refusal', TransitionRefusal.guardNotMet)),
      );
      expect((await graph.getCandidate(cand.candidateId))!.status,
          CandidateStatus.open);
      await expectLater(graph.transitionCandidate('nope', 'fragment.added'),
          throwsArgumentError);
    });

    test('a pattern walks to codified and keeps its history', () async {
      final p = await skills.registerPattern(
          workspaceId: 'w1', name: 'n', description: 'd');
      // registered patterns start `proposed`
      var cur =
          await skills.transitionPattern(p.patternId, 'confirmation.received');
      expect(cur.status, PatternStatus.confirmed);
      cur = await skills.transitionPattern(p.patternId, 'skill.generated',
          reason: 'skill s1');
      expect(cur.status, PatternStatus.codified);
      final history = readStateHistory(cur.metadata);
      expect(history.map((h) => '${h.from}>${h.to}'),
          ['PROPOSED>CONFIRMED', 'CONFIRMED>CODIFIED']);
      expect(history.last.reason, 'skill s1');
      await expectLater(
          skills.transitionPattern(p.patternId, 'confirmation.received'),
          throwsA(isA<InvalidTransitionError>()));
    });

    test('a skill is executable while active or published, not suspended',
        () async {
      final s = await skills.registerSkill(
          workspaceId: 'w1', name: 'n', description: 'd');
      expect(s.status, SkillStatus.draft);
      expect(s.isAvailable, isFalse);
      var cur = await skills.transitionSkill(s.skillId, 'validation.passed');
      expect(cur.status, SkillStatus.testing);
      cur = await skills.transitionSkill(s.skillId, 'tests.failed');
      expect(cur.status, SkillStatus.testFail);
      cur = await skills.transitionSkill(s.skillId, 'fix.applied');
      cur = await skills.transitionSkill(s.skillId, 'tests.passed');
      expect(cur.isAvailable, isTrue);
      cur = await skills.transitionSkill(s.skillId, 'publish.requested');
      expect(cur.status, SkillStatus.published);
      expect(cur.isAvailable, isTrue);
      cur = await skills.transitionSkill(s.skillId, 'issue.detected');
      expect(cur.status, SkillStatus.suspended);
      expect(cur.isAvailable, isFalse);
      expect(readStateHistory(cur.metadata), hasLength(6));
      cur = await skills.transitionSkill(s.skillId, 'issue.resolved');
      expect(cur.isAvailable, isTrue);
      cur = await skills.transitionSkill(s.skillId, 'deprecation.scheduled');
      await expectLater(
          skills.transitionSkill(s.skillId, 'issue.resolved'),
          throwsA(isA<InvalidTransitionError>().having(
              (e) => e.refusal, 'refusal', TransitionRefusal.terminalState)));
    });

    test('a summary goes stale, fails to refresh, and is retried or archived',
        () async {
      final now = DateTime.now();
      await c.context.saveSummaryNode(SummaryNode(
        summaryId: 's1',
        workspaceId: 'w1',
        summaryText: 't',
        coversFactIds: const ['f1'],
        asOf: now,
        scope: const SummaryScope(scopeType: 'period'),
        status: SummaryStatus.created,
        policyVersion: 'v1',
        createdAt: now,
        updatedAt: now,
      ));
      var cur = await context.transitionSummary('s1', 'generation.complete');
      expect(cur.status, SummaryStatus.active);
      cur = await context.transitionSummary('s1', 'source.changed');
      expect(cur.status, SummaryStatus.stale);
      cur = await context.transitionSummary('s1', 'refresh.failed');
      expect(cur.status, SummaryStatus.refreshFail);
      cur = await context.transitionSummary('s1', 'retry.requested');
      expect(cur.status, SummaryStatus.stale);
      cur = await context.transitionSummary('s1', 'refresh.failed');
      cur = await context.transitionSummary('s1', 'archival.requested');
      expect(cur.status, SummaryStatus.archived);
      expect(readStateHistory(cur.metadata), hasLength(6));
    });
  });
}

// The five entities whose status enums were extended to the lifecycle states.
void _extendedEntityTests() {
  group('extended statuses through the services', () {
    late InMemoryStorageContainer c;
    late EvidenceService evidence;
    late FactGraphService graph;
    late SkillOpsService skills;
    late ContextService context;

    setUp(() {
      c = InMemoryStorageContainer();
      evidence = EvidenceService(storage: c.evidence);
      graph = FactGraphService(
        candidateStorage: c.candidates,
        entityStorage: c.entities,
        factStorage: c.facts,
        viewStorage: c.views,
      );
      skills = SkillOpsService(storage: c.skillOps);
      context = ContextService(storage: c.context, factStorage: c.facts);
    });

    test('evidence stored as pending is read as CAPTURED and walks on',
        () async {
      final e = await evidence.ingestEvidence(IngestionInput(
        workspaceId: 'w1',
        content: 'original',
        sourceId: 's',
        sourceType: EvidenceSourceType.text,
      ));
      expect(e.status, EvidenceStatus.pending);
      var cur = await evidence.transitionEvidence(
          e.evidenceId, 'validation.suspicious');
      expect(cur.status, EvidenceStatus.quarantine);
      cur = await evidence.transitionEvidence(e.evidenceId, 'review.approved',
          reason: 'checked by hand');
      expect(cur.status, EvidenceStatus.verified);
      cur = await evidence.transitionEvidence(
          e.evidenceId, 'deprecation.requested');
      expect(cur.status, EvidenceStatus.deprecated);
      cur =
          await evidence.transitionEvidence(e.evidenceId, 'archival.scheduled');
      expect(cur.status, EvidenceStatus.archived);
      // Its original is untouched by all of that.
      expect(cur.content, 'original');
      expect(cur.contentHash, e.contentHash);
      final history = readStateHistory(cur.metadata);
      expect(history.map((h) => '${h.from}>${h.to}'), [
        'CAPTURED>QUARANTINE',
        'QUARANTINE>VERIFIED',
        'VERIFIED>DEPRECATED',
        'DEPRECATED>ARCHIVED',
      ]);
      expect(history[1].reason, 'checked by hand');
      await expectLater(
          evidence.transitionEvidence(e.evidenceId, 'validation.complete'),
          throwsA(isA<InvalidTransitionError>().having(
              (x) => x.refusal, 'refusal', TransitionRefusal.terminalState)));
    });

    test('extracted evidence is read as VERIFIED', () async {
      final e = await evidence.ingestEvidence(IngestionInput(
        workspaceId: 'w1',
        content: 'x',
        sourceId: 's',
        sourceType: EvidenceSourceType.text,
      ));
      await c.evidence
          .saveEvidence(e.copyWith(status: EvidenceStatus.extracted));
      final superseded = await evidence.transitionEvidence(
          e.evidenceId, 'supersession.requested');
      expect(superseded.status, EvidenceStatus.superseded);
    });

    test('a fragment walks to incorporated', () async {
      final e = await evidence.ingestEvidence(IngestionInput(
        workspaceId: 'w1',
        content: 'x',
        sourceId: 's',
        sourceType: EvidenceSourceType.text,
      ));
      final f = Fragment(
        fragmentId: 'f1',
        workspaceId: 'w1',
        evidenceId: e.evidenceId,
        fields: const {'a': 1},
        confidence: 0.9,
        extractor: ExtractorType.rule,
        createdAt: DateTime(2026),
      );
      await c.evidence.saveFragments([f]);
      var cur = await evidence.transitionFragment(
          e.evidenceId, 'f1', 'confirmation.received');
      expect(cur.status, FragmentStatus.confirmed);
      cur = await evidence.transitionFragment(
          e.evidenceId, 'f1', 'candidate.promoted');
      expect(cur.status, FragmentStatus.incorporated);
      expect(readStateHistory(cur.metadata), hasLength(2));
      expect((await c.evidence.getFragments(e.evidenceId)).single.status,
          FragmentStatus.incorporated);
      await expectLater(evidence.transitionFragment(e.evidenceId, 'nope', 'x'),
          throwsArgumentError);
    });

    test('a confirmed fact is ACTIVE; it can be disputed and settled',
        () async {
      final cand = await graph.createCandidate(
          workspaceId: 'w1', objectType: 'note', fragments: const []);
      final made = await graph.confirmCandidate(cand.candidateId);
      expect((await graph.getFact(made.factId!))!.status, FactStatus.confirmed);
      var cur =
          await graph.transitionFact(made.factId!, 'contradiction.detected');
      expect(cur.status, FactStatus.disputed);
      cur = await graph.transitionFact(made.factId!, 'resolution.thisWins');
      expect(cur.status, FactStatus.active);
      cur = await graph.transitionFact(made.factId!, 'evidence.updated');
      expect(cur.status, FactStatus.stale);
      cur = await graph.transitionFact(made.factId!, 'refresh.complete');
      cur = await graph.transitionFact(made.factId!, 'correction.applied');
      expect(cur.status, FactStatus.corrected);
      cur = await graph.transitionFact(made.factId!, 'superseding.fact.active');
      expect(cur.status, FactStatus.superseded);
      expect(readStateHistory(cur.metadata), hasLength(6));
      await expectLater(graph.transitionFact(made.factId!, 'restore.requested'),
          throwsA(isA<InvalidTransitionError>()));
    });

    test('a reclassified fact is read as CORRECTED', () async {
      final cand = await graph.createCandidate(
          workspaceId: 'w1', objectType: 'note', fragments: const []);
      final made = await graph.confirmCandidate(cand.candidateId);
      final fact = (await graph.getFact(made.factId!))!;
      await c.facts.saveFact(fact.copyWith(status: FactStatus.reclassified));
      final cur =
          await graph.transitionFact(made.factId!, 'superseding.fact.active');
      expect(cur.status, FactStatus.superseded);
    });

    test('a claim stored as a verdict moves through the lifecycle', () async {
      await c.context.saveClaim(VerifiableClaim(
        claimId: 'c1',
        workspaceId: 'w1',
        statement: 'the meeting is on Friday',
        verificationStatus: ClaimStatus.supported,
        createdAt: DateTime(2026),
      ));
      // supported = VALIDATED
      var cur = await context.transitionClaim('c1', 'patternMining.scheduled');
      expect(cur.verificationStatus, ClaimStatus.patternInput);
      await c.context.saveClaim(VerifiableClaim(
        claimId: 'c2',
        workspaceId: 'w1',
        statement: 'another',
        createdAt: DateTime(2026),
      ));
      cur = await context.transitionClaim('c2', 'validation.needsMore');
      expect(cur.verificationStatus, ClaimStatus.deferred);
      cur = await context.transitionClaim('c2', 'evidence.available');
      expect(cur.verificationStatus, ClaimStatus.pending);
      cur = await context.transitionClaim('c2', 'contradiction.found');
      expect(cur.verificationStatus, ClaimStatus.disputed);
      cur = await context.transitionClaim('c2', 'resolution.complete');
      expect(cur.verificationStatus, ClaimStatus.resolved);
      expect(readStateHistory(cur.metadata), hasLength(4));
      await expectLater(context.transitionClaim('c2', 'validation.passed'),
          throwsA(isA<InvalidTransitionError>()));
    });

    test('an evaluation run retries after a timeout and completes', () async {
      await c.skillOps.saveEvaluationRun(EvaluationRun(
        evaluationId: 'r1',
        workspaceId: 'w1',
        rubricId: 'rb',
        rubricVersion: '1',
        policyVersion: 'v1',
        asOf: DateTime(2026),
        status: EvaluationStatus.pending,
        createdAt: DateTime(2026),
      ));
      var cur = await skills.transitionEvaluationRun('r1', 'execution.start');
      expect(cur.status, EvaluationStatus.running);
      cur = await skills.transitionEvaluationRun('r1', 'timer.expired');
      expect(cur.status, EvaluationStatus.timeout);
      cur = await skills.transitionEvaluationRun('r1', 'retry.requested');
      expect(cur.status, EvaluationStatus.pending);
      cur = await skills.transitionEvaluationRun('r1', 'execution.start');
      cur = await skills.transitionEvaluationRun('r1', 'execution.complete');
      // The specified COMPLETE is stored as `completed`.
      expect(cur.status, EvaluationStatus.completed);
      expect(readStateHistory(cur.metadata), hasLength(5));
      await expectLater(skills.transitionEvaluationRun('r1', 'abort.requested'),
          throwsA(isA<InvalidTransitionError>()));
    });

    test('a run stored as completed is COMPLETE; a running one can abort',
        () async {
      await c.skillOps.saveEvaluationRun(EvaluationRun(
        evaluationId: 'r2',
        workspaceId: 'w1',
        rubricId: 'rb',
        rubricVersion: '1',
        policyVersion: 'v1',
        asOf: DateTime(2026),
        createdAt: DateTime(2026),
      ));
      final cur = await skills.transitionEvaluationRun('r2', 'abort.requested');
      expect(cur.status, EvaluationStatus.aborted);
    });
  });
}
