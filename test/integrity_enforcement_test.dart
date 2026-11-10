// Write-time integrity (schema §8.3): every rule the schema marks write-time
// refuses a bad record, in strict mode; warn and disabled modes; and the
// engine's own flows pass the rules they are subject to.

import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:test/test.dart';

void main() {
  auditTests();
  final t0 = DateTime.utc(2026, 6, 1);
  late InMemoryStorageContainer host;
  late ValidatingStorages s;

  Future<void> refuses(String rule, Future<void> Function() write) async {
    try {
      await write();
    } on IntegrityViolationError catch (e) {
      expect(e.rules, contains(rule), reason: e.toString());
      return;
    }
    fail('$rule: the write was accepted');
  }

  setUp(() {
    host = InMemoryStorageContainer();
    s = ValidatingStorages(host);
  });

  Candidate cand(String id,
          {CandidateStatus status = CandidateStatus.open,
          ResolutionState res = ResolutionState.unresolved,
          List<AuditEntry> audit = const [],
          DateTime? created}) =>
      Candidate(
          candidateId: id,
          workspaceId: 'w1',
          objectType: 'note',
          confidence: 1,
          status: status,
          resolutionState: res,
          auditTrail: audit,
          createdAt: created ?? t0,
          updatedAt: t0);

  group('rules refuse bad records', () {
    test('EV-3, EV-4, TM-1 on evidence', () async {
      Evidence ev({String hash = 'h', String? ref, DateTime? created}) =>
          Evidence(
              evidenceId: 'e1',
              workspaceId: 'w1',
              sourceType: EvidenceSourceType.text,
              content: 'x',
              contentHash: hash,
              source: const SourceInfo(name: 's'),
              sourceRef: ref,
              createdAt: created ?? t0,
              ingestedAt: t0);
      await refuses('EV-3', () => s.evidence.saveEvidence(ev(hash: '')));
      await refuses(
          'EV-4', () => s.evidence.saveEvidence(ev(ref: 'not a uri %%')));
      await s.evidence.saveEvidence(ev(ref: 'https://example.com/a'));
      await refuses(
          'TM-1',
          () => s.evidence
              .saveEvidence(ev(created: t0.add(const Duration(days: 1)))));
    });

    test('FR-2, FR-5 on fragments (letters of any script are camelCase)',
        () async {
      Fragment fr(double c, Map<String, dynamic> f) => Fragment(
          fragmentId: 'f',
          workspaceId: 'w1',
          evidenceId: 'e',
          confidence: c,
          fields: f,
          createdAt: t0);
      await refuses('FR-2', () => s.evidence.saveFragments([fr(1.5, {})]));
      await refuses(
          'FR-5',
          () => s.evidence.saveFragments([
                fr(1, {'unit_price': 1})
              ]));
      await refuses(
          'FR-5',
          () => s.evidence.saveFragments([
                fr(1, {'Amount': 1})
              ]));
      await s.evidence.saveFragments([
        fr(0.9, {'amount': 1, 'startAt': 2, '금액': 3})
      ]);
    });

    test('CA-1, CA-4, CA-5, TM-1, TM-2 on candidates', () async {
      await refuses(
          'CA-1',
          () => s.candidates.saveCandidate(cand('c',
              status: CandidateStatus.ready, res: ResolutionState.partial)));
      await s.candidates.saveCandidate(cand('c', audit: [
        AuditEntry(timestamp: t0, action: 'a'),
        AuditEntry(timestamp: t0, action: 'b')
      ]));
      final stored = (await host.candidates.getCandidate('c'))!;
      await refuses(
          'CA-4',
          () => s.candidates
              .saveCandidate(stored.copyWith(auditTrail: const [])));
      await refuses(
          'CA-4',
          () => s.candidates.saveCandidate(stored.copyWith(auditTrail: [
                AuditEntry(timestamp: t0, action: 'x'),
                stored.auditTrail[1]
              ])));
      await refuses(
          'TM-1',
          () => s.candidates.saveCandidate(
              stored.copyWith(createdAt: t0.add(const Duration(days: 1)))));
      await refuses(
          'TM-2',
          () => s.candidates.saveCandidate(stored.copyWith(
              updatedAt: t0.subtract(const Duration(days: 1)))));
      await s.candidates
          .saveCandidate(cand('r', status: CandidateStatus.rejected));
      final rej = (await host.candidates.getCandidate('r'))!;
      await refuses(
          'CA-5',
          () => s.candidates
              .saveCandidate(rej.copyWith(status: CandidateStatus.open)));
      // confirmed may become promoted, nothing else
      await s.candidates.saveCandidate(cand('k',
          status: CandidateStatus.confirmed, res: ResolutionState.resolved));
      final conf = (await host.candidates.getCandidate('k'))!;
      await refuses(
          'CA-5',
          () => s.candidates
              .saveCandidate(conf.copyWith(status: CandidateStatus.open)));
      await s.candidates
          .saveCandidate(conf.copyWith(status: CandidateStatus.promoted));
    });

    test('RE-3, RE-4, RE-5, RE-6 on relations', () async {
      Relation rel(String id, String from, String to,
              {RelationStatus st = RelationStatus.proposed,
              DateTime? vf,
              DateTime? vt,
              List<String> ev = const [],
              Map<String, dynamic> attrs = const {}}) =>
          Relation(
              relationId: id,
              fromEntityId: from,
              toEntityId: to,
              relationType: 'knows',
              status: st,
              validFrom: vf,
              validTo: vt,
              evidenceRefs: ev,
              attributes: attrs,
              createdAt: t0);
      await refuses('RE-3', () => s.relations.saveRelation(rel('r', 'a', 'a')));
      await refuses(
          'RE-4',
          () => s.relations.saveRelation(
              rel('r', 'a', 'b', vf: t0.add(const Duration(days: 2)), vt: t0)));
      await refuses(
          'RE-5',
          () => s.relations
              .saveRelation(rel('r', 'a', 'b', st: RelationStatus.confirmed)));
      await s.relations.saveRelation(
          rel('ok1', 'a', 'b', st: RelationStatus.confirmed, ev: ['e1']));
      await s.relations.saveRelation(rel('ok2', 'a', 'c',
          st: RelationStatus.confirmed, attrs: {'confirmedBy': 'me'}));
      await refuses(
          'RE-6', () => s.relations.saveRelation(rel('dup', 'a', 'b')));
    });

    test('CL-V3, CL-V6 on claims; RV rules on validations', () async {
      VerifiableClaim cl(
              {ClaimStatus st = ClaimStatus.pending,
              double c = 0.5,
              Map<String, dynamic> m = const {}}) =>
          VerifiableClaim(
              claimId: 'c',
              workspaceId: 'w1',
              statement: 'x',
              verificationStatus: st,
              confidence: c,
              metadata: m,
              createdAt: t0);
      await refuses(
          'CL-V3', () => s.context.saveClaim(cl(st: ClaimStatus.conflicting)));
      await refuses('CL-V6', () => s.context.saveClaim(cl(c: 2)));
      await s.context.saveClaim(
          cl(st: ClaimStatus.conflicting, m: {'conflictReason': 'x'}));
      final bad = ResponseValidation(
        validationId: 'v',
        workspaceId: 'w1',
        originalResponse: 'x',
        policyVersion: '1',
        asOf: t0,
        createdAt: t0,
        result: ValidationResult.passed,
        extractedClaims: [
          cl(st: ClaimStatus.conflicting, m: {'conflictReason': 'x'})
              .copyWith(responseId: 'other')
        ],
        issues: [
          ValidationIssue(
              issueId: 'i',
              issueType: ValidationIssueType.contradiction,
              severity: IssueSeverity.error,
              description: 'd',
              relatedClaimIds: const ['ghost'])
        ],
      );
      expect(validateResponseValidation(bad).map((v) => v.rule),
          containsAll(['RV-1', 'RV-2', 'RV-4']));
    });

    test('PT-3, PT-4, PT-5 on patterns', () async {
      Pattern pat(
              {double c = 0.5,
              PatternStatus st = PatternStatus.proposed,
              int facts = 0,
              DateTime? vf,
              DateTime? vt}) =>
          Pattern(
              patternId: 'p',
              workspaceId: 'w1',
              name: 'n',
              description: 'd',
              confidence: c,
              status: st,
              supportingFactIds: [for (var i = 0; i < facts; i++) 'f$i'],
              validFrom: vf,
              validTo: vt,
              lastObservedAt: t0,
              createdAt: t0,
              updatedAt: t0);
      await refuses('PT-3', () => s.skillOps.savePattern(pat(c: 1.5)));
      await refuses(
          'PT-4',
          () => s.skillOps
              .savePattern(pat(vf: t0.add(const Duration(days: 1)), vt: t0)));
      await refuses(
          'PT-5',
          () => s.skillOps
              .savePattern(pat(st: PatternStatus.confirmed, facts: 2)));
      await s.skillOps.savePattern(pat(st: PatternStatus.confirmed, facts: 3));
    });

    test('SK-1, SK-2, SK-4, SK-5 on skills', () async {
      Skill sk(
              {List<SkillStep> steps = const [],
              List<QualityGate> gates = const [],
              String v = '1.0.0',
              SkillStatus st = SkillStatus.draft}) =>
          Skill(
              skillId: 's',
              workspaceId: 'w1',
              name: 'n',
              description: 'd',
              version: v,
              steps: steps,
              qualityGates: gates,
              status: st,
              createdAt: t0,
              updatedAt: t0);
      SkillStep step(int o) =>
          SkillStep(stepId: 's$o', order: o, name: 'n$o', description: 'd');
      await refuses('SK-1',
          () => s.skillOps.saveSkill(sk(steps: [step(2), step(2), step(5)])));
      await refuses(
          'SK-1', () => s.skillOps.saveSkill(sk(steps: [step(2), step(3)])));
      await s.skillOps.saveSkill(
          sk(steps: [step(2), step(1), step(3)])); // order is by number
      await refuses(
          'SK-2',
          () => s.skillOps.saveSkill(sk(gates: [
                QualityGate(
                    gateId: 'g',
                    name: 'g',
                    condition: '((x >',
                    onFailure: GateAction.block)
              ])));
      await refuses('SK-4', () => s.skillOps.saveSkill(sk(v: '1.0')));
      await refuses(
          'SK-5', () => s.skillOps.saveSkill(sk(st: SkillStatus.active)));
      await s.skillOps.saveSkill(sk(st: SkillStatus.active, steps: [step(1)]));
    });

    test('RB-1..RB-4 on rubrics, ER-4/ER-5 on evaluations', () async {
      Rubric rub(
              {Map<String, double> w = const {},
              List<RubricDimension>? dims,
              Map<String, dynamic> th = const {}}) =>
          Rubric(
              rubricId: 'r',
              workspaceId: 'w1',
              name: 'n',
              description: 'd',
              dimensions: dims ??
                  const [
                    RubricDimension(
                        dimensionId: 'a', name: 'a', description: 'a'),
                    RubricDimension(
                        dimensionId: 'b', name: 'b', description: 'b')
                  ],
              weights: w,
              thresholds: th,
              createdAt: t0,
              updatedAt: t0);
      await refuses(
          'RB-1', () => s.skillOps.saveRubric(rub(w: {'a': 0.5, 'b': 0.2})));
      await refuses('RB-2', () => s.skillOps.saveRubric(rub(w: {'a': 1.0})));
      await refuses('RB-3',
          () => s.skillOps.saveRubric(rub(th: {'pass': 90, 'excellent': 70})));
      await refuses(
          'RB-4',
          () => s.skillOps.saveRubric(rub(dims: const [
                RubricDimension(
                    dimensionId: 'a',
                    name: 'a',
                    description: 'a',
                    levels: [
                      ScoreLevel(
                          label: 'x',
                          minScore: 0,
                          maxScore: 60,
                          description: ''),
                      ScoreLevel(
                          label: 'y',
                          minScore: 50,
                          maxScore: 100,
                          description: '')
                    ])
              ])));
      await s.skillOps.saveRubric(
          rub(w: {'a': 0.6, 'b': 0.4}, th: {'pass': 70, 'excellent': 90}));
      EvaluationRun ev(Map<String, double> scores, double total) =>
          EvaluationRun(
              evaluationId: 'e',
              workspaceId: 'w1',
              rubricId: 'r',
              rubricVersion: '1.0.0',
              policyVersion: '1',
              asOf: t0,
              input: const EvaluationInput(targetType: 'x'),
              output:
                  EvaluationOutput(dimensionScores: scores, totalScore: total),
              status: EvaluationStatus.completed,
              createdAt: t0);
      await refuses(
          'ER-4', () => s.skillOps.saveEvaluationRun(ev({'a': 1}, 1)));
      await refuses('ER-5',
          () => s.skillOps.saveEvaluationRun(ev({'a': 1, 'b': 0}, 0.9)));
      await s.skillOps.saveEvaluationRun(ev({'a': 1, 'b': 0}, 0.6));
    });

    test('TM-4 on views; CB rules on bundles', () async {
      await refuses(
          'TM-4',
          () => s.views.saveView(View(
              viewId: 'v',
              workspaceId: 'w1',
              viewType: 't',
              title: 't',
              period: ViewPeriod(start: t0, end: t0),
              scope: 'all',
              computedAt: t0,
              asOf: t0)));
      Fact f(FactStatus st) => Fact(
          factId: 'f',
          workspaceId: 'w1',
          factType: 't',
          summary: 's',
          status: st,
          occurredAt: t0,
          candidateId: 'c',
          createdAt: t0);
      await refuses(
          'CB-1',
          () => s.context.saveContextBundle(InternalContextBundle(
              bundleId: 'b',
              workspaceId: 'w1',
              query: 'q',
              facts: [f(FactStatus.archived)],
              tokenEstimate: 1,
              budget: const BundleBudget(maxTokens: 10),
              asOf: t0,
              policyVersion: '1',
              createdAt: t0)));
      await refuses(
          'CB-3',
          () => s.context.saveContextBundle(InternalContextBundle(
              bundleId: 'b',
              workspaceId: 'w1',
              query: 'q',
              facts: [f(FactStatus.confirmed)],
              tokenEstimate: 99,
              budget: const BundleBudget(maxTokens: 10),
              asOf: t0,
              policyVersion: '1',
              createdAt: t0)));
      await refuses(
          'CB-4',
          () => s.context.saveContextBundle(InternalContextBundle(
              bundleId: 'b',
              workspaceId: 'w1',
              query: 'q',
              facts: [f(FactStatus.confirmed), f(FactStatus.confirmed)],
              tokenEstimate: 1,
              budget: const BundleBudget(maxTokens: 10, maxNodes: 1),
              asOf: t0,
              policyVersion: '1',
              createdAt: t0)));
    });
  });

  group('references (mode warn by default)', () {
    test('a missing reference is reported, not refused', () async {
      final warned = <IntegrityViolation>[];
      final lenient = ValidatingStorages(InMemoryStorageContainer(),
          IntegrityConfig(onWarning: warned.addAll));
      await lenient.facts.saveFact(Fact(
          factId: 'f',
          workspaceId: 'w1',
          factType: 't',
          summary: 's',
          occurredAt: t0,
          candidateId: 'c',
          evidenceRefs: const ['ghost'],
          entityRefs: const ['nobody'],
          factClusterId: 'nocluster',
          createdAt: t0));
      expect(warned.map((v) => v.rule).toSet(), {'FT-1', 'FT-2', 'FT-4'});
      expect((await lenient.facts.getFact('f')), isNotNull);
    });

    test('strict references refuse', () async {
      final strictRefs = ValidatingStorages(InMemoryStorageContainer(),
          const IntegrityConfig(references: IntegrityMode.strict));
      await refuses(
          'FT-1',
          () => strictRefs.facts.saveFact(Fact(
              factId: 'f',
              workspaceId: 'w1',
              factType: 't',
              summary: 's',
              occurredAt: t0,
              candidateId: 'c',
              evidenceRefs: const ['ghost'],
              createdAt: t0)));
      await refuses(
          'FR-1',
          () => strictRefs.evidence.saveFragments([
                Fragment(
                    fragmentId: 'f',
                    workspaceId: 'w1',
                    evidenceId: 'nope',
                    confidence: 1,
                    createdAt: t0)
              ]));
      await refuses(
          'RE-1',
          () => strictRefs.relations.saveRelation(Relation(
              relationId: 'r',
              fromEntityId: 'a',
              toEntityId: 'b',
              relationType: 'x',
              createdAt: t0)));
      await refuses(
          'ER-1',
          () => strictRefs.skillOps.saveEvaluationRun(EvaluationRun(
              evaluationId: 'e',
              workspaceId: 'w1',
              rubricId: 'nope',
              rubricVersion: '1',
              policyVersion: '1',
              asOf: t0,
              input: const EvaluationInput(targetType: 'x'),
              createdAt: t0)));
    });

    test(
        'a fact in another workspace than its pattern is XL-3; asOf before a fact is SN-4',
        () async {
      final strictRefs = ValidatingStorages(InMemoryStorageContainer(),
          const IntegrityConfig(references: IntegrityMode.strict));
      await strictRefs.facts.saveFact(Fact(
          factId: 'f',
          workspaceId: 'OTHER',
          factType: 't',
          summary: 's',
          occurredAt: t0,
          candidateId: 'c',
          createdAt: t0));
      await refuses(
          'XL-3',
          () => strictRefs.skillOps.savePattern(Pattern(
              patternId: 'p',
              workspaceId: 'w1',
              name: 'n',
              description: 'd',
              supportingFactIds: const ['f'],
              lastObservedAt: t0,
              createdAt: t0,
              updatedAt: t0)));
      await refuses(
          'SN-4',
          () => strictRefs.context.saveSummaryNode(SummaryNode(
              summaryId: 's',
              workspaceId: 'OTHER',
              summaryText: 't',
              coversFactIds: const ['f'],
              asOf: t0.subtract(const Duration(days: 1)),
              policyVersion: '1',
              scope: const SummaryScope(scopeType: 'topic'),
              createdAt: t0,
              updatedAt: t0)));
    });
  });

  group('modes', () {
    test('warn saves and reports; disabled and disabledRules do not check',
        () async {
      final warned = <IntegrityViolation>[];
      final warn = ValidatingStorages(
          InMemoryStorageContainer(),
          IntegrityConfig(
              onWrite: IntegrityMode.warn, onWarning: warned.addAll));
      await warn.evidence.saveFragments([
        Fragment(
            fragmentId: 'f',
            workspaceId: 'w1',
            evidenceId: 'e',
            confidence: 5,
            createdAt: t0)
      ]);
      expect(warned.map((v) => v.rule), contains('FR-2'));
      final off =
          ValidatingStorages(InMemoryStorageContainer(), IntegrityConfig.off);
      await off.evidence.saveFragments([
        Fragment(
            fragmentId: 'f',
            workspaceId: 'w1',
            evidenceId: 'e',
            confidence: 5,
            createdAt: t0)
      ]);
      final skip = ValidatingStorages(InMemoryStorageContainer(),
          const IntegrityConfig(disabledRules: {'FR-2'}));
      await skip.evidence.saveFragments([
        Fragment(
            fragmentId: 'f',
            workspaceId: 'w1',
            evidenceId: 'e',
            confidence: 5,
            createdAt: t0)
      ]);
    });

    test('FT-6 / TM-5 are warnings: an appointment may lie in the future',
        () async {
      final warned = <IntegrityViolation>[];
      final st = ValidatingStorages(InMemoryStorageContainer(),
          IntegrityConfig(onWarning: warned.addAll));
      await st.facts.saveFact(Fact(
          factId: 'f',
          workspaceId: 'w1',
          factType: 'appointment',
          summary: 's',
          occurredAt: DateTime.now().add(const Duration(days: 5)),
          candidateId: 'c',
          createdAt: t0));
      expect(warned.map((v) => v.rule), containsAll(['FT-6', 'TM-5']));
    });
  });

  group('the engine\'s own flows pass the rules', () {
    test(
        'ingest, extract, candidate, confirm, correct through a strict runtime',
        () async {
      final rt = FactGraphRuntime.inMemory(defaultWorkspaceId: 'w1');
      final ev = await rt.evidenceService.ingestEvidence(IngestionInput(
          workspaceId: 'w1',
          sourceId: 's',
          sourceType: EvidenceSourceType.text,
          content: 'Lunch 12 at cafe'));
      final cand = await rt.factGraphService.createCandidate(
          workspaceId: 'w1',
          objectType: 'action_item',
          fragments: [
            Fragment(
                fragmentId: 'fr1',
                workspaceId: 'w1',
                evidenceId: ev.evidenceId,
                confidence: 0.9,
                fields: const {'description': 'call Bo'},
                createdAt: DateTime.now())
          ]);
      final done = await rt.factGraphService.confirmCandidate(cand.candidateId);
      expect(done.factId, isNotNull);
      final stored =
          (await rt.factGraphService.getCandidate(cand.candidateId))!;
      expect(stored.resolutionState, ResolutionState.resolved);
      expect(ev.evidenceId, isNotEmpty);
    });

    test('a candidate walks its lifecycle without breaking CA-1', () async {
      final rt = FactGraphRuntime.inMemory(defaultWorkspaceId: 'w1');
      final cand = await rt.factGraphService
          .createCandidate(workspaceId: 'w1', objectType: 'note', fragments: [
        Fragment(
            fragmentId: 'fr1',
            workspaceId: 'w1',
            evidenceId: 'e',
            confidence: 0.9,
            fields: const {'text': 'x'},
            createdAt: DateTime.now())
      ]);
      await rt.factGraphService
          .transitionCandidate(cand.candidateId, 'fragment.added');
      final ready = await rt.factGraphService
          .transitionCandidate(cand.candidateId, 'qualification.met');
      expect(ready.status, CandidateStatus.ready);
      expect(ready.resolutionState, ResolutionState.resolved);
    });

    test('a skill from a pattern, a rubric and an evaluation pass', () async {
      final rt = FactGraphRuntime.inMemory(defaultWorkspaceId: 'w1');
      final ops = rt.skillOpsService;
      final skill = await ops.registerSkill(
          workspaceId: 'w1',
          name: 'n',
          description: 'd',
          steps: [
            SkillStep(stepId: 's1', order: 1, name: 'one', description: 'd')
          ]);
      expect(skill.status, SkillStatus.draft);
      final rubric = await ops.createRubric(
          workspaceId: 'w1',
          name: 'r',
          description: 'd',
          dimensions: const [
            RubricDimension(dimensionId: 'a', name: 'a', description: 'a')
          ],
          weights: const {
            'a': 1.0
          });
      final run = await ops.evaluate(
          workspaceId: 'w1',
          rubricId: rubric.rubricId,
          input: const EvaluationInput(targetType: 'x', params: {
            'measurements': {'a': 0.7}
          }));
      expect(run.output.totalScore, closeTo(0.7, 1e-9));
    });
  });

  group('cross-layer rules in the engine', () {
    Fragment fr(String ws) => Fragment(
        fragmentId: 'fr-$ws',
        workspaceId: ws,
        evidenceId: 'e',
        confidence: 0.9,
        fields: const {'description': 'call Bo'},
        createdAt: DateTime.now());

    test('XL-1: a fragment of another workspace is refused', () async {
      final rt = FactGraphRuntime.inMemory(defaultWorkspaceId: 'w1');
      await expectLater(
          rt.factGraphService.createCandidate(
              workspaceId: 'w1',
              objectType: 'action_item',
              fragments: [fr('OTHER')]),
          throwsA(predicate((e) => e.toString().contains('XL-1'))));
      final c = await rt.factGraphService.createCandidate(
          workspaceId: 'w1', objectType: 'action_item', fragments: [fr('w1')]);
      await expectLater(
          rt.factGraphService.appendFragments(c.candidateId, [fr('OTHER')]),
          throwsA(predicate((e) => e.toString().contains('XL-1'))));
    });

    test(
        'XL-2: confirming writes no warning, and a fact is written after its candidate',
        () async {
      final warned = <IntegrityViolation>[];
      final rt = FactGraphRuntime.inMemory(
          defaultWorkspaceId: 'w1',
          integrity: IntegrityConfig(onWarning: warned.addAll));
      final c = await rt.factGraphService.createCandidate(
          workspaceId: 'w1', objectType: 'action_item', fragments: [fr('w1')]);
      await rt.factGraphService.confirmCandidate(c.candidateId);
      expect(warned.where((v) => v.rule == 'XL-2'), isEmpty);
    });

    test(
        'a confirm that died before writing the fact is repaired by the next call',
        () async {
      final base = InMemoryStorageContainer();
      final rt = FactGraphRuntime.fromStorages(base, defaultWorkspaceId: 'w1');
      final c = await rt.factGraphService.createCandidate(
          workspaceId: 'w1', objectType: 'action_item', fragments: [fr('w1')]);
      final done = await rt.factGraphService.confirmCandidate(c.candidateId);
      await base.facts.deleteFact(
          done.factId!); // the crash: candidate says confirmed, no fact
      final again = await rt.factGraphService.confirmCandidate(c.candidateId);
      expect(again.factId, done.factId);
      expect(await base.facts.getFact(done.factId!), isNotNull);
    });
  });
}

// The audit uses the same rules as the write gate, over everything stored.
void auditTests() {
  final t0 = DateTime.utc(2026, 6, 1);
  group('audit of stored data', () {
    test('records written around the gate are found by rule id', () async {
      final c = InMemoryStorageContainer();
      // written straight to the host stores, as a restore or import would
      await c.skillOps.saveSkill(Skill(
          skillId: 's',
          workspaceId: 'w1',
          name: 'n',
          description: 'd',
          version: '1.0',
          status: SkillStatus.active,
          createdAt: t0,
          updatedAt: t0));
      await c.skillOps.saveRubric(Rubric(
          rubricId: 'r',
          workspaceId: 'w1',
          name: 'n',
          description: 'd',
          weights: const {'a': 0.2},
          dimensions: const [
            RubricDimension(dimensionId: 'a', name: 'a', description: 'a'),
            RubricDimension(dimensionId: 'b', name: 'b', description: 'b')
          ],
          createdAt: t0,
          updatedAt: t0));
      await c.context.saveClaim(VerifiableClaim(
          claimId: 'c',
          workspaceId: 'w1',
          statement: 'x',
          verificationStatus: ClaimStatus.conflicting,
          confidence: 3,
          createdAt: t0));
      await c.views.saveView(View(
          viewId: 'v',
          workspaceId: 'w1',
          viewType: 't',
          title: 't',
          period: ViewPeriod(start: t0, end: t0),
          scope: 'all',
          computedAt: t0,
          asOf: t0));
      await c.skillOps.saveEvaluationRun(EvaluationRun(
          evaluationId: 'e',
          workspaceId: 'w1',
          rubricId: 'ghost',
          rubricVersion: '1',
          policyVersion: '1',
          asOf: t0,
          input: const EvaluationInput(targetType: 'x'),
          createdAt: t0));
      final r = await IntegrityService(c).verify('w1');
      expect(
          r.countsByRule.keys.toSet(),
          containsAll([
            'SK-4',
            'SK-5',
            'RB-1',
            'RB-2',
            'CL-V3',
            'CL-V6',
            'TM-4',
            'ER-1'
          ]));
      expect(r.checked['skills'], 1);
      expect(r.isValid, isFalse);
    });

    test('a cycle among stored edges is CY-n', () async {
      final c = InMemoryStorageContainer();
      for (final (a, b) in [('x', 'y'), ('y', 'z'), ('z', 'x')]) {
        await c.edges.saveEdge(
            FactEdge(
                id: '$a$b', type: EdgeType.partOf, sourceId: a, targetId: b),
            workspaceId: 'w1');
      }
      final r = await IntegrityService(c).verify('w1');
      expect(r.byRule('CY-4'), isNotEmpty);
    });

    test(
        'audit reports; autoRepair quarantines a bad hash and removes orphan relations',
        () async {
      final c = InMemoryStorageContainer();
      await c.evidence.saveEvidence(Evidence(
          evidenceId: 'e',
          workspaceId: 'w1',
          sourceType: EvidenceSourceType.text,
          content: 'text',
          contentHash: 'wrong',
          source: const SourceInfo(name: 's'),
          createdAt: t0,
          ingestedAt: t0));
      await c.relations.saveRelation(Relation(
          relationId: 'r',
          fromEntityId: 'a',
          toEntityId: 'b',
          relationType: 'x',
          attributes: const {'workspaceId': 'w1'},
          createdAt: t0));
      final svc = IntegrityService(c);
      var rep = await svc.audit('w1');
      expect(
          rep.report.countsByRule.keys, containsAll(['EV-2', 'RE-1', 'RE-2']));
      expect(rep.quarantined, isEmpty);
      expect(await c.relations.getRelation('r'), isNotNull);
      rep = await svc.audit('w1', autoRepair: true);
      expect(rep.quarantined, ['e']);
      expect(rep.removed, ['r']);
      expect(
          (await c.evidence.getEvidence('e'))!.metadata['quarantined']['rule'],
          'EV-2');
      expect(await c.relations.getRelation('r'), isNull);
    });
  });
}
