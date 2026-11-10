/// FactGraphRuntime - Phase 2 composition root.
///
/// MOD-INFRA-023. Owns the 12 standard adapters and exposes each as a
/// typed `final` field, so host code can compose the full
/// `mcp_fact_graph` surface with a single constructor call. The
/// [FactGraphRuntime.inMemory] factory wires an in-memory storage stack
/// end-to-end — the entry point used by the *Scenario A* standalone
/// integration test.
library;

import 'package:mcp_bundle/mcp_bundle.dart' as bundle;

import '../adapters/standard/asset_port_adapter.dart';
import '../adapters/standard/candidates_port_adapter.dart';
import '../adapters/standard/claims_port_adapter.dart';
import '../adapters/standard/context_bundle_port_adapter.dart';
import '../adapters/standard/entities_port_adapter.dart';
import '../adapters/standard/evidence_port_adapter.dart';
import '../adapters/standard/facts_port_adapter.dart';
import '../adapters/standard/index_port_adapter.dart';
import '../adapters/standard/patterns_port_adapter.dart';
import '../adapters/standard/retrieval_port_adapter.dart';
import '../adapters/standard/runs_port_adapter.dart';
import '../adapters/standard/summaries_port_adapter.dart';
import '../ports/llm_port.dart' show EntityResolutionPort, LlmPort;
import '../domain/entities/claim.dart' show ClaimStatus, VerifiableClaim;
import '../domain/entities/context_bundle.dart' show InternalContextBundle;
import '../domain/entities/evaluation_run.dart' show EvaluationRun;
import '../domain/entities/fact.dart' show Fact, FactStatus;
import '../domain/entities/relation.dart' show Relation, RelationStatus;
import '../domain/entities/summary_node.dart' show SummaryNode;
import '../domain/entities/view.dart' show View;
import '../ports/storage_port.dart';
import '../services/automation_service.dart';
import '../services/candidate_deduplicator.dart';
import '../services/classification_service.dart';
import '../services/claim_validation_queue.dart';
import '../services/summary_refresh_service.dart';
import '../services/report_service.dart';
import '../services/skill_promotion_service.dart';
import '../services/edge_trigger_service.dart';
import '../integrity/integrity_gate.dart';
import '../ports/clock_id_ports.dart';
import '../ports/claim_signal_port.dart';
import '../ports/scale_port.dart';
import '../services/bridge_feedback.dart';
import '../integrity/validating_storages.dart';
import '../services/profile_service.dart';
import '../services/fact_cluster_service.dart';
import '../services/state_timeout_sweeper.dart';
import '../services/evidence_governance.dart';
import '../ports/evidence_audit_port.dart';
import '../services/response_validation_service.dart';
import '../services/llm_reduction_service.dart';
import '../services/integrity_service.dart';
import '../services/consistency_checker.dart';
import '../services/context_service.dart';
import '../services/evidence_service.dart';
import '../services/fact_graph_service.dart';
import '../services/pattern_miner.dart';
import '../services/alias_entity_resolver.dart' show AliasLearning;
import '../services/policy_service.dart';
import '../services/policy_extensions.dart';
import '../services/skill_ops_service.dart';
import '../services/skill_run_service.dart';
import '../services/rule_fragment_extractor.dart';
import '../services/pattern_mining_trigger.dart';
import '../services/ingestion_source.dart' show FragmentExtractorPort;
import '../storage/cdc.dart';
import '../ports/skill_run_port.dart';
import '../services/summary_scheduler.dart';
import '../services/view_computers.dart';
import '../storage/fact_graph_storages.dart';
import '../storage/in_memory_storage.dart';

/// Phase 2 composition root for `mcp_fact_graph`.
///
/// The primary constructor takes pre-wired services and storage ports.
/// The [FactGraphRuntime.inMemory] factory offers a zero-config
/// single-line setup that the *Scenario A* host uses:
///
/// ```dart
/// final runtime = FactGraphRuntime.inMemory(defaultWorkspaceId: 'ws1');
/// await runtime.initialize();
/// await runtime.facts.writeFacts([...]);
/// ```
class FactGraphRuntime {
  /// Primary constructor. All services and storage ports must be
  /// wired; the factory [FactGraphRuntime.inMemory] assembles a
  /// default in-memory stack on the caller's behalf.
  FactGraphRuntime({
    required this.evidenceService,
    required FactGraphService factGraphService,
    required this.contextService,
    required this.skillOpsService,
    this.policyService,
    this.policyFunctions,
    this.skillRunService,
    this.patternMiningTrigger,
    this.changeRecorder,
    this.classificationService,
    this.automationService,
    this.integrityService,
    this.claimValidationQueue,
    this.summaryRefreshService,
    this.reportService,
    this.skillPromotionService,
    this.edgeTriggerService,
    this.profileService,
    this.factClusterService,
    this.responseValidationService,
    this.stateTimeoutSweeper,
    this.evidenceGovernance,
    this.claimSignals,
    this.patternFeedback,
    this.ruleExtractor,
    this.extractionRuleStorage,
    this.llmReduction,
    this.llmCallLogger,
    this.idempotencyService,
    this.classifierMemoryService,
    this.disambiguationService,
    required EvidenceStoragePort evidenceStoragePort,
    required CandidateStoragePort candidateStoragePort,
    required EntityStoragePort entityStoragePort,
    required FactStoragePort factStoragePort,
    required ContextStoragePort contextStoragePort,
    required SkillOpsStoragePort skillOpsStoragePort,
    required RelationStoragePort relationStoragePort,
    required RunStoragePort runStoragePort,
    required ArtifactStoragePort artifactStoragePort,
    PatternMiner? patternMiner,
    SummaryScheduler? summaryScheduler,
    ConsistencyChecker? consistencyChecker,
    CandidateDeduplicator? candidateDeduplicator,
    String defaultWorkspaceId = 'default',
    String defaultPolicyVersion = 'v1',
  })  : patternMiner = patternMiner,
        summaryScheduler = summaryScheduler,
        factGraphService = factGraphService,
        evidenceStorage = evidenceStoragePort,
        relationStorage = relationStoragePort,
        entityStorage = entityStoragePort,
        candidateStorage = candidateStoragePort,
        skillOpsStorage = skillOpsStoragePort,
        contextStorage = contextStoragePort,
        _factStoragePort = factStoragePort,
        _defaultWorkspaceId = defaultWorkspaceId,
        facts = FactsPortAdapter(
          factGraphService: factGraphService,
          factStoragePort: factStoragePort,
          defaultWorkspaceId: defaultWorkspaceId,
          consistencyChecker: consistencyChecker,
        ),
        claims = ClaimsPortAdapter(
          contextService: contextService,
          contextStoragePort: contextStoragePort,
          defaultWorkspaceId: defaultWorkspaceId,
        ),
        entities = EntitiesPortAdapter(
          factGraphService: factGraphService,
          entityStoragePort: entityStoragePort,
          relationStoragePort: relationStoragePort,
          defaultWorkspaceId: defaultWorkspaceId,
        ),
        evidence = EvidencePortAdapter(),
        candidates = CandidatesPortAdapter(
          factGraphService: factGraphService,
          candidateStoragePort: candidateStoragePort,
          defaultWorkspaceId: defaultWorkspaceId,
          defaultPolicyVersion: defaultPolicyVersion,
          deduplicator: candidateDeduplicator,
        ),
        patterns = PatternsPortAdapter(
          skillOpsStoragePort: skillOpsStoragePort,
          defaultWorkspaceId: defaultWorkspaceId,
        ),
        summaries = SummariesPortAdapter(
          contextStoragePort: contextStoragePort,
          defaultWorkspaceId: defaultWorkspaceId,
        ),
        runs = RunsPortAdapter(
          runStoragePort: runStoragePort,
          defaultWorkspaceId: defaultWorkspaceId,
        ),
        contextBundle = ContextBundlePortAdapter(
          contextService: contextService,
          defaultWorkspaceId: defaultWorkspaceId,
        ),
        retrieval = RetrievalPortAdapter(
          factGraphService: factGraphService,
          defaultWorkspaceId: defaultWorkspaceId,
        ),
        asset = AssetPortAdapter(
          artifactStoragePort: artifactStoragePort,
        ),
        index = IndexPortAdapter();

  /// Convenience constructor: wires a full in-memory storage stack,
  /// default services, and the 12 standard adapters. Intended for
  /// tests and the *Scenario A* standalone host.
  factory FactGraphRuntime.inMemory({
    String defaultWorkspaceId = 'default',
    String defaultPolicyVersion = 'v1',
    bool enablePatternMining = true,
    bool enableSummaryScheduler = true,
    bool enableConsistencyCheck = true,
    bool enableCandidateDedup = true,
    EntityResolutionPort? entityResolver,
    SkillDispatcher? skillDispatcher,
    ResponsePolicy responsePolicy = const ResponsePolicy(),
    ScalePort? responseScales,
    String? responseLanguage,
    Map<String, List<String>> minimumFields = const {},
    Map<String, ViewComputer> viewComputers = const {},
    Future<double> Function(String query, Fact fact)? relevanceScorer,
    Set<String> Function(Set<String> terms)? queryTermExpander,
    int Function(String text)? tokenEstimator,
    double commonTermShare = 0.5,
    int commonTermMinFacts = 10,
    IntegrityConfig integrity = const IntegrityConfig(),
    ClockPort clock = const WallClock(),
    IdPort ids = const ProcessIdPort(),
  }) {
    return FactGraphRuntime.fromStorages(
      InMemoryStorageContainer(),
      integrity: integrity,
      clock: clock,
      ids: ids,
      defaultWorkspaceId: defaultWorkspaceId,
      defaultPolicyVersion: defaultPolicyVersion,
      enablePatternMining: enablePatternMining,
      enableSummaryScheduler: enableSummaryScheduler,
      enableConsistencyCheck: enableConsistencyCheck,
      enableCandidateDedup: enableCandidateDedup,
      entityResolver: entityResolver,
      skillDispatcher: skillDispatcher,
      responsePolicy: responsePolicy,
      responseScales: responseScales,
      responseLanguage: responseLanguage,
      minimumFields: minimumFields,
      viewComputers: viewComputers,
      relevanceScorer: relevanceScorer,
      queryTermExpander: queryTermExpander,
      tokenEstimator: tokenEstimator,
      commonTermShare: commonTermShare,
      commonTermMinFacts: commonTermMinFacts,
    );
  }

  /// Builds the runtime over the host's [container]: the same services,
  /// workers and standard adapters as [FactGraphRuntime.inMemory], with the
  /// host's persistence underneath. The relation storage reaches the fact
  /// graph service, so related entities, relation confirmation and the
  /// relation part of an entity merge work.
  factory FactGraphRuntime.fromStorages(
    FactGraphStorages host, {
    IntegrityConfig integrity = const IntegrityConfig(),
    ClockPort clock = const WallClock(),
    IdPort ids = const ProcessIdPort(),
    ClaimSignalStoragePort? claimSignals,
    PolicyFunctionRegistry? policyFunctions,
    SkillStepDispatcher? skillStepDispatcher,
    ChangeRecorder? changeRecorder,
    AliasLearning? aliasLearning,
    FragmentExtractorPort? fragmentExtractor,
    LlmPort? llm,
    Future<double> Function(String query, Fact fact)? relevanceScorer,
    Set<String> Function(Set<String> terms)? queryTermExpander,
    int Function(String text)? tokenEstimator,
    double commonTermShare = 0.5,
    int commonTermMinFacts = 10,
    String defaultWorkspaceId = 'default',
    String defaultPolicyVersion = 'v1',
    bool enablePatternMining = true,
    bool enableSummaryScheduler = true,
    bool enableConsistencyCheck = true,
    bool enableCandidateDedup = true,
    EntityResolutionPort? entityResolver,
    SkillDispatcher? skillDispatcher,
    ResponsePolicy responsePolicy = const ResponsePolicy(),
    // The host's scales the response gate compares qualitative words through
    // (DDD 24), and the language whose scale words it looks for.
    ScalePort? responseScales,
    String? responseLanguage,
    Map<String, List<String>> minimumFields = const {},
    Map<String, ViewComputer> viewComputers = const {},
    AtomicRunner? atomicRunner,
  }) {
    // The services write through checking stores (integrity schema §8.3).
    // The edge triggers (spec 06) fire on the writes the services make; the
    // service itself exists only after the stores, hence the late reference.
    EdgeTriggerService? edges;
    Future<void> viaEdges(Future<void> Function(EdgeTriggerService e) f) async {
      final e = edges;
      if (e == null) return;
      try {
        await f(e);
      } on EdgeConstraintError {
        // An edge the constraints refuse is not made; the write that caused it
        // stands.
      }
    }

    Future<void> onWrite(
            String type, String id, Object? before, Object? after) =>
        viaEdges((e) async {
          switch (type) {
            case 'fact':
              final f = after as Fact?;
              final b = before as Fact?;
              if (f == null) return;
              if (b == null) {
                await e.onFactCreated(f);
                if (f.supersedes != null) {
                  await e.onFactCorrected(f, f.supersedes!);
                }
              } else if (b.status != FactStatus.archived &&
                  f.status == FactStatus.archived) {
                await e.onFactArchived(f);
              }
            case 'summary':
              final n = after as SummaryNode?;
              if (n == null || before != null) return;
              await e.onSummaryCreated(n);
              if (n.supersedes != null) {
                await e.onSummarySuperseded(n.supersedes!, n.summaryId);
              }
            case 'view':
              final v = after as View?;
              if (v != null && before == null) await e.onViewCreated(v);
            case 'context_bundle':
              final b = after as InternalContextBundle?;
              if (b != null && before == null) {
                await e.onContextBundleBuilt(b.workspaceId, b.bundleId,
                    [for (final f in b.facts) f.factId]);
              }
            case 'relation':
              final r = after as Relation?;
              final b = before as Relation?;
              if (r != null &&
                  r.status == RelationStatus.confirmed &&
                  b?.status != RelationStatus.confirmed) {
                await e.onRelationConfirmed(r.workspaceId ?? '', r);
              }
            case 'evaluation_run':
              final ev = after as EvaluationRun?;
              if (ev != null && before == null) await e.onEvaluationRun(ev);
            case 'claim':
              final c = after as VerifiableClaim?;
              final b = before as VerifiableClaim?;
              if (c == null) return;
              if (c.verificationStatus == ClaimStatus.supported &&
                  b?.verificationStatus != ClaimStatus.supported) {
                await e.onClaimValidated(
                    c.workspaceId, c.claimId, c.supportingEvidenceIds);
              }
              if (c.verificationStatus == ClaimStatus.unsupported &&
                  b?.verificationStatus != ClaimStatus.unsupported) {
                await e.onClaimRejected(c.claimId);
              }
          }
        });

    final container = ValidatingStorages(
      host,
      integrity,
      (type, id, before, after) async {
        await onWrite(type, id, before, after);
        await changeRecorder?.record(
          type,
          id,
          before == null
              ? ChangeOperation.insert
              : after == null
                  ? ChangeOperation.delete
                  : ChangeOperation.update,
          before: _asChangeMap(before),
          after: _asChangeMap(after),
        );
      },
      // Entity writes matter to the change recorder only; the edge triggers
      // do not read them.
      changeRecorder != null,
    );
    final governanceStore = host is GovernanceStorages
        ? (host as GovernanceStorages).evidenceAudit
        : null;
    final auditChain = governanceStore == null
        ? null
        : AuditChain(clock: clock.now, governanceStore);
    final evidenceService = EvidenceService(
      clock: clock,
      ids: ids,
      storage: container.evidence,
      extractor:
          fragmentExtractor ?? RuleFragmentExtractor(clock: clock, ids: ids),
      onFragments: (ws, evidenceId, ids) =>
          viaEdges((e) => e.onFragmentsExtracted(ws, evidenceId, ids)),
      onIngested: auditChain == null
          ? null
          : (e) async {
              await auditChain.append(e.evidenceId, AuditAction.created,
                  newState: {
                    'status': e.status.name,
                    'contentHash': e.contentHash
                  });
            },
    );
    final factGraphService = FactGraphService(
      clock: clock,
      ids: ids,
      candidateStorage: container.candidates,
      entityStorage: container.entities,
      factStorage: container.facts,
      viewStorage: container.views,
      entityResolver: entityResolver,
      relationStorage: container.relations,
      minimumFields: minimumFields,
      viewComputers: viewComputers,
      atomicRunner: atomicRunner,
      queryTermExpander: queryTermExpander,
      aliasLearning:
          aliasLearning ?? AliasLearning(entities: container.entities),
      onEntitiesMerged: (source, target) =>
          viaEdges((e) => e.onEntityMerged(source, target)),
    );
    final contextService = ContextService(
      llm: llm,
      relevanceScorer: relevanceScorer,
      queryTermExpander: queryTermExpander,
      tokenEstimator: tokenEstimator,
      commonTermShare: commonTermShare,
      commonTermMinFacts: commonTermMinFacts,
      clock: clock,
      ids: ids,
      storage: container.context,
      factStorage: container.facts,
      entityStorage: container.entities,
      relationStorage: container.relations,
      candidateStorage: container.candidates,
    );
    final skillOpsService = SkillOpsService(
      clock: clock,
      ids: ids,
      storage: container.skillOps,
      dispatcher: skillDispatcher,
    );
    final skillRunService = host is SkillRunStorages
        ? SkillRunService(
            runs: (host as SkillRunStorages).skillRuns,
            loadSkill: container.skillOps.getSkill,
            stepDispatcher: skillStepDispatcher,
            onCompleted: (run) => viaEdges((e) => e.onSkillRunCompleted(
                run.workspaceId, run.runId, run.skillId, run.skillVersion)),
            wholeSkill: skillDispatcher,
            clock: clock,
            ids: ids,
          )
        : null;
    skillOpsService.runService = skillRunService;

    final patternsPort = PatternsPortAdapter(
      skillOpsStoragePort: container.skillOps,
      defaultWorkspaceId: defaultWorkspaceId,
    );
    final patternMiner = PatternMiner(
      clock: clock.now,
      factStorage: container.facts,
      patternStorage: patternsPort,
      enabled: enablePatternMining,
    );

    final summariesPort = SummariesPortAdapter(
      contextStoragePort: container.context,
      defaultWorkspaceId: defaultWorkspaceId,
    );
    final summaryScheduler = SummaryScheduler(
      summaries: summariesPort,
      enabled: enableSummaryScheduler,
    );
    final consistencyChecker = ConsistencyChecker(
      storage: container.facts,
      enabled: enableConsistencyCheck,
    );
    final candidateDeduplicator = CandidateDeduplicator(
      storage: container.candidates,
      enabled: enableCandidateDedup,
    );

    final summaryRefreshService = SummaryRefreshService(
      facts: container.facts,
      clock: clock.now,
      storage: container.context,
      context: contextService,
    );

    final reduction =
        host is LlmReductionStorages ? host as LlmReductionStorages : null;
    final edgeTriggerService = EdgeTriggerService(
      clock: clock.now,
      edges: container.edges,
      summaryRefresh: summaryRefreshService,
    );
    edges = edgeTriggerService;

    return FactGraphRuntime(
      evidenceService: evidenceService,
      factGraphService: factGraphService,
      contextService: contextService,
      skillOpsService: skillOpsService,
      evidenceStoragePort: container.evidence,
      candidateStoragePort: container.candidates,
      entityStoragePort: container.entities,
      factStoragePort: container.facts,
      contextStoragePort: container.context,
      skillOpsStoragePort: container.skillOps,
      relationStoragePort: container.relations,
      runStoragePort: container.runs,
      artifactStoragePort: container.artifacts,
      policyService: PolicyService(
          clock: clock.now,
          storage: container.policies,
          functions: policyFunctions),
      classificationService: ClassificationService(
        clock: clock.now,
        storage: container.classifications,
        candidates: container.candidates,
        facts: container.facts,
        policies: container.policies,
        onProposed: (c) => viaEdges((e) async {
          final ws = c.targetType == 'fact'
              ? (await container.facts.getFact(c.targetId))?.workspaceId
              : (await container.candidates.getCandidate(c.targetId))
                  ?.workspaceId;
          await e.onClassificationProposed(ws ?? defaultWorkspaceId, c);
        }),
      ),
      automationService: AutomationService(
        clock: clock.now,
        automations: container.automations,
        runs: container.runs,
      ),
      integrityService: IntegrityService(container),
      claimValidationQueue: ClaimValidationQueue(
        onContradiction: (ws, a, b) =>
            viaEdges((e) => e.onContradiction(ws, a, b)),
        onContradictionResolved: (a, b) =>
            viaEdges((e) => e.onContradictionResolved(a, b)),
        clock: clock.now,
        storage: container.context,
        context: contextService,
      ),
      summaryRefreshService: summaryRefreshService,
      reportService: ReportService(
        clock: clock.now,
        views: container.views,
        artifacts: container.artifacts,
        onCreated: (a) => viaEdges((e) => e.onArtifactCreated(a)),
      ),
      skillPromotionService: SkillPromotionService(
        clock: clock.now,
        skillOps: skillOpsService,
        storage: container.skillOps,
      ),
      edgeTriggerService: edgeTriggerService,
      policyFunctions: policyFunctions,
      skillRunService: skillRunService,
      patternMiningTrigger: PatternMiningTrigger(
          facts: container.facts,
          classifications: container.classifications,
          clock: clock.now),
      changeRecorder: changeRecorder,
      claimSignals: ClaimCheckingSignalStorage(
          claimSignals ?? InMemoryClaimSignalStorage(),
          (id) async => (await container.context.getClaim(id)) != null),
      patternFeedback: PatternToClassificationFeedback(
          classifications: container.classifications, clock: clock.now),
      evidenceGovernance: auditChain == null
          ? null
          : EvidenceGovernance(
              clock: clock.now,
              evidence: evidenceService,
              evidenceStorage: container.evidence,
              facts: container.facts,
              audit: auditChain,
              edges: edgeTriggerService,
              summaryRefresh: summaryRefreshService,
            ),
      stateTimeoutSweeper: StateTimeoutSweeper(
        clock: clock.now,
        storages: container,
        graph: factGraphService,
        summaryRefresh: summaryRefreshService,
      ),
      responseValidationService: ResponseValidationService(
        policy: responsePolicy,
        scales: responseScales,
        language: responseLanguage,
        clock: clock.now,
        facts: container.facts,
        entities: container.entities,
        context: container.context,
        store: host is ResponseValidationStorages
            ? (host as ResponseValidationStorages).responseValidations
            : null,
      ),
      factClusterService: FactClusterService(
        clock: clock.now,
        clusters: container.factClusters,
        facts: container.facts,
      ),
      profileService: ProfileService(
        clock: clock.now,
        storage: container.profiles,
        edges: edgeTriggerService,
      ),
      extractionRuleStorage: reduction?.extractionRules,
      llmReduction: reduction,
      ruleExtractor: reduction == null
          ? null
          : RuleExtractor(
              clock: clock.now,
              rules: reduction.extractionRules,
              validators: reduction.extractionValidators),
      llmCallLogger: reduction == null
          ? null
          : LlmCallLogger(clock: clock.now, storage: reduction.llmCallLogs),
      idempotencyService: reduction == null
          ? null
          : IdempotencyService(
              clock: clock.now, storage: reduction.idempotency),
      classifierMemoryService: reduction == null
          ? null
          : ClassifierMemoryService(
              clock: clock.now, storage: reduction.classifierMemories),
      disambiguationService: reduction == null
          ? null
          : DisambiguationService(
              clock: clock.now, storage: reduction.disambiguations),
      patternMiner: patternMiner,
      summaryScheduler: summaryScheduler,
      consistencyChecker: consistencyChecker,
      candidateDeduplicator: candidateDeduplicator,
      defaultWorkspaceId: defaultWorkspaceId,
      defaultPolicyVersion: defaultPolicyVersion,
    );
  }

  /// Capability: facts CRUD.
  final bundle.FactsPort facts;

  /// Capability: claim lifecycle.
  final bundle.ClaimsPort claims;

  /// Capability: entity CRUD / linking / merging.
  final bundle.EntitiesPort entities;

  /// Capability: evidence fragment extraction / confidence / classification.
  final bundle.EvidencePort evidence;

  /// Capability: candidate CRUD and review.
  final bundle.CandidatesPort candidates;

  /// Capability: pattern CRUD.
  final bundle.PatternsPort patterns;

  /// Capability: summary storage and refresh.
  final bundle.SummariesPort summaries;

  /// Capability: run record storage.
  final bundle.RunsPort runs;

  /// Capability: context bundle construction.
  final bundle.ContextBundlePort contextBundle;

  /// Capability: lexical retrieval over facts.
  final bundle.RetrievalPort retrieval;

  /// Capability: binary asset retrieval.
  final bundle.AssetPort asset;

  /// Capability: knowledge index lifecycle.
  final bundle.IndexPort index;

  /// The L1 service behind the capability ports, for operations the standard
  /// ports do not carry (`resolveOrCreateEntity`, `mergeEntities`,
  /// `confirmRelation`, …).
  final FactGraphService factGraphService;

  /// L0 evidence and fragments.
  final EvidenceService evidenceService;

  /// L2 context bundles, summaries and claims.
  final ContextService contextService;

  /// L3 patterns, skills, rubrics and evaluations.
  final SkillOpsService skillOpsService;

  /// Versioned policies and their evaluation. Null when the runtime was built
  /// without one; `fromStorages` and `inMemory` always supply it.
  final PolicyService? policyService;

  /// The custom functions policy expressions can call.
  final PolicyFunctionRegistry? policyFunctions;

  /// When pattern mining is due (daily, 100 facts, 50 classifications).
  final PatternMiningTrigger? patternMiningTrigger;

  /// Runs skills and records them (null when the host has no run storage).
  final SkillRunService? skillRunService;

  /// Records every write as a change event (null unless one was passed).
  final ChangeRecorder? changeRecorder;

  /// Categories on candidates and facts, with their history.
  final ClassificationService? classificationService;

  /// Scheduled and conditional jobs, run once per occurrence.
  final AutomationService? automationService;

  /// Read-time verification of the integrity schema over stored data.
  final IntegrityService? integrityService;

  /// The order in which claims are validated (priority, defer, dispute).
  final ClaimValidationQueue? claimValidationQueue;

  /// When summaries go stale and the order they are rebuilt in.
  final SummaryRefreshService? summaryRefreshService;

  /// Reports and exports built from views, saved as artifacts.
  final ReportService? reportService;

  /// Pattern → skill → rubric → published workflow.
  final SkillPromotionService? skillPromotionService;

  /// Which edges the graph gets and when.
  final EdgeTriggerService? edgeTriggerService;

  /// Profiles as L3 entities: promotion, lifecycle, use and learning.
  final ProfileService? profileService;

  /// Facts that describe the same occurrence, grouped.
  final FactClusterService? factClusterService;

  /// The gate between a model's answer and the user.
  final ResponseValidationService? responseValidationService;

  /// Applies the timeouts of the state machines; call `sweep` on a schedule.
  final StateTimeoutSweeper? stateTimeoutSweeper;

  /// Audit chain, correction, supersession, deletion, legal hold and data
  /// subject rights for evidence; present when the storages implement
  /// [GovernanceStorages].
  final EvidenceGovernance? evidenceGovernance;

  /// Where claim signals are kept for pattern mining (in memory unless the
  /// host passes its own to `fromStorages`).
  final ClaimSignalStoragePort? claimSignals;

  /// Feeds a confirmed pattern back to the classifications it bears on.
  final PatternToClassificationFeedback? patternFeedback;

  /// Extraction by rules and validators, before any model is asked. The
  /// services below it exist when the storages implement [LlmReductionStorages].
  final RuleExtractor? ruleExtractor;

  /// The extraction rules the rule extractor uses (null without the model-
  /// reduction stores).
  final ExtractionRuleStoragePort? extractionRuleStorage;

  /// The model-reduction stores (null when the host has none).
  final LlmReductionStorages? llmReduction;

  /// The log of model calls and what they cost.
  final LlmCallLogger? llmCallLogger;

  /// Runs an operation once per key.
  final IdempotencyService? idempotencyService;

  /// Classifications remembered from earlier confirmations.
  final ClassifierMemoryService? classifierMemoryService;

  /// Past decisions on ambiguous values.
  final DisambiguationService? disambiguationService;

  /// Evidence and fragment storage, so a pipeline outside this package (for
  /// example `mcp_ingest`) can persist what it produced.
  final EvidenceStoragePort evidenceStorage;
  final RelationStoragePort relationStorage;

  /// The entity store.
  final EntityStoragePort entityStorage;

  /// The candidate store.
  final CandidateStoragePort candidateStorage;
  final SkillOpsStoragePort skillOpsStorage;
  final ContextStoragePort contextStorage;

  /// Optional L0 pattern miner. When wired, hosts can call
  /// [mineAllPatterns] to run the three default algorithms.
  final PatternMiner? patternMiner;

  /// Optional summary refresh scheduler (C3). Built automatically by
  /// [FactGraphRuntime.inMemory] and left stopped; hosts call
  /// [startSummaryScheduler] to begin periodic refresh and
  /// [stopSummaryScheduler] to halt it. [close] cancels the timer.
  final SummaryScheduler? summaryScheduler;

  /// Backing fact storage — retained so mining can be invoked without
  /// passing the port around separately.
  // ignore: unused_field
  final FactStoragePort _factStoragePort;

  /// The fact store the services write through.
  FactStoragePort get factStorage => _factStoragePort;

  /// Default workspace id used when the caller omits an explicit one.
  final String _defaultWorkspaceId;

  bool _initialized = false;

  /// Initialize the runtime. Idempotent.
  Future<void> initialize() async {
    _initialized = true;
  }

  /// Whether the runtime has been initialized successfully.
  Future<bool> isReady() async => _initialized;

  /// Release runtime resources. The in-memory adapters have nothing to
  /// do here but subclasses may override for a real backend.
  Future<void> close() async {
    summaryScheduler?.stop();
    _initialized = false;
  }

  /// Start the periodic summary refresh loop, if a scheduler is wired.
  /// No-op when none.
  void startSummaryScheduler() {
    summaryScheduler?.start();
  }

  /// Stop the periodic summary refresh loop, if a scheduler is wired.
  /// Safe to call when never started.
  void stopSummaryScheduler() {
    summaryScheduler?.stop();
  }

  /// Run the L0 pattern miner across all default algorithms for the
  /// given workspace. No-op and returns an empty list when no
  /// [patternMiner] is wired.
  Future<List<bundle.PatternRecord>> mineAllPatterns([
    String? workspaceId,
  ]) async {
    final miner = patternMiner;
    if (miner == null) return const [];
    return miner.mineAll(workspaceId ?? _defaultWorkspaceId);
  }
}

Map<String, dynamic>? _asChangeMap(Object? e) {
  if (e == null) return null;
  final j = (e as dynamic).toJson();
  return (j as Map).cast<String, dynamic>();
}
