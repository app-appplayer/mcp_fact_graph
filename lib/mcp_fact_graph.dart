/// MCP Fact Graph - Knowledge representation with 4-layer architecture.
///
/// Layers:
/// - L0: Evidence Layer (ingestion, extraction)
/// - L1: FactGraph Layer (candidates, entities, events, views)
/// - L2: ContextOps Layer (context bundles, summaries, claims)
/// - L3: SkillOps Layer (patterns, skills, rubrics, evaluation)
library mcp_fact_graph;

// =============================================================================
// Domain Entities - L0: Evidence Layer
// =============================================================================
export 'src/domain/entities/evidence.dart';
export 'src/domain/entities/fragment.dart';

// =============================================================================
// Domain Entities - L1: FactGraph Layer
// =============================================================================
export 'src/domain/entities/candidate.dart';
export 'src/domain/entities/entity.dart';
export 'src/domain/entities/fact.dart';
export 'src/domain/entities/view.dart';
export 'src/domain/entities/fact_cluster.dart';
export 'src/domain/entities/classification.dart';
export 'src/domain/entities/relation.dart';
export 'src/domain/entities/fact_policy.dart';
export 'src/domain/entities/automation.dart';
export 'src/domain/entities/run.dart' hide Period;
export 'src/domain/entities/artifact.dart';

// =============================================================================
// Domain Entities - L2: ContextOps Layer
// =============================================================================
export 'src/domain/entities/context_bundle.dart';
export 'src/domain/entities/summary_node.dart';
export 'src/domain/entities/claim.dart';
export 'src/domain/entities/response_validation.dart';
// Scales: qualitative words as value ranges, the host's knowledge the gate
// and the views read through (DDD 24).
export 'src/domain/entities/scale.dart';
export 'src/ports/scale_port.dart';
export 'src/services/scale_reader.dart';
export 'src/services/scale_expression.dart';
// Calculations an answer states, checked as arithmetic, and the rewrite
// requests a host loops on (DDD 21 §2 items 6–7).
export 'src/services/claim_calculation.dart';

// =============================================================================
// Domain Entities - LLM Call Reduction
// =============================================================================
export 'src/domain/entities/extraction_rule.dart';
export 'src/domain/entities/extraction_validator.dart' hide ValidationResult;
export 'src/domain/entities/classifier_memory.dart';
export 'src/domain/entities/disambiguation_decision.dart';
export 'src/domain/entities/llm_call_log.dart';
export 'src/domain/entities/idempotency_record.dart';

// =============================================================================
// Domain Entities - L2-L3 Bridge
// =============================================================================
export 'src/domain/entities/claim_signal.dart';

// =============================================================================
// Domain Entities - L3: SkillOps Layer
// =============================================================================
export 'src/domain/entities/pattern.dart';
export 'src/domain/entities/skill.dart';
export 'src/domain/entities/rubric.dart';
export 'src/domain/entities/evaluation_run.dart';
export 'src/domain/entities/skill_run.dart' hide GateAction;

// =============================================================================
// Services
// =============================================================================
export 'src/services/evidence_service.dart';
export 'src/services/fact_graph_service.dart';
export 'src/services/context_service.dart';
export 'src/services/skill_ops_service.dart';
export 'src/services/pattern_miner.dart';
export 'src/services/summary_scheduler.dart';
export 'src/services/consistency_checker.dart';
export 'src/services/candidate_deduplicator.dart';
export 'src/services/text_terms.dart';
export 'src/services/common_terms.dart';
export 'src/services/view_computers.dart';
export 'src/services/candidate_matcher.dart';
export 'src/services/pattern_confidence.dart';
export 'src/services/policy_service.dart';
export 'src/services/classification_service.dart';
export 'src/services/automation_service.dart';
export 'src/services/integrity_service.dart';
export 'src/services/claim_priority.dart';
export 'src/services/claim_validation_queue.dart';
export 'src/services/summary_refresh_service.dart';
export 'src/services/report_service.dart';
export 'src/services/skill_promotion_service.dart';
export 'src/ports/edge_storage_port.dart';
export 'src/services/edge_trigger_service.dart';
export 'src/services/alias_entity_resolver.dart';
export 'src/services/claim_pattern_mining.dart';
export 'src/services/bridge_feedback.dart';
export 'src/ports/profile_storage_port.dart';
export 'src/services/profile_service.dart';
export 'src/ports/llm_reduction_ports.dart';
export 'src/services/llm_reduction_service.dart';
export 'src/services/fact_cluster_service.dart';
export 'src/services/context_builder.dart';
export 'src/ports/clock_id_ports.dart';
export 'src/ports/claim_signal_port.dart';
export 'src/ports/skill_run_port.dart';
export 'src/storage/batch.dart';
export 'src/storage/repository_queries.dart';
export 'src/tools/tool_workflow.dart';
export 'src/storage/compliance.dart';
export 'src/storage/migration.dart';
export 'src/storage/cdc.dart';
export 'src/services/skill_run_service.dart';
export 'src/services/rubric_explainer.dart';
export 'src/services/policy_extensions.dart';
export 'src/services/claim_extractor.dart';
export 'src/services/rule_fragment_extractor.dart';
export 'src/services/pattern_mining_trigger.dart';
export 'src/services/image_metadata.dart';
export 'src/services/state_timeout_sweeper.dart';
export 'src/ports/evidence_audit_port.dart';
export 'src/ports/response_validation_port.dart';
export 'src/services/evidence_governance.dart';
export 'src/integrity/integrity_gate.dart';
export 'src/integrity/entity_validators.dart';
export 'src/integrity/validating_storages.dart';
export 'src/integrity/reference_checker.dart';
export 'src/services/response_validation_service.dart';
export 'src/tools/fact_graph_tools.dart';
export 'src/state/state_machine.dart';
export 'src/state/lifecycles.dart';
export 'src/state/transitions.dart';
export 'src/storage/fact_graph_storages.dart';
// The ingestion input that `EvidenceService.ingestEvidence` takes. The file's
// local `EvidencePort` shares its name with `mcp_bundle`'s port and stays
// internal.
export 'src/services/ingestion_source.dart'
    show IngestionInput, ExtractionConfig, SourceCapabilities;
export 'src/services/exact_name_entity_resolver.dart';

// Exceptions
export 'src/exceptions/fact_conflict_exception.dart';
export 'src/exceptions/immutability_violation_error.dart';
export 'src/exceptions/storage_exceptions.dart';
export 'src/storage/conformance.dart';

// =============================================================================
// Storage ports — re-exported for persistence injection
// =============================================================================
// The low-level `*StoragePort` interfaces and their `*Query` value types are
// the injection seam of the primary `FactGraphRuntime(...)` constructor: a
// host can supply persistent (disk-backed) implementations instead of the
// default in-memory stack. They are re-exported here so persistence adapters
// can be authored outside the package without path-importing `src/`.
//
// `UnifiedStoragePort`, `LlmPort`, and the local ingestion `EvidencePort` /
// `FragmentExtractorPort` remain package-internal — reach them via the
// standard adapters and `FactGraphRuntime`.
//
// The five `*Query` value types whose names also exist in `mcp_bundle`
// (ClaimQuery / EntityQuery / FactQuery / PatternQuery / RunQuery) are hidden
// under their own names so a package that re-exports both this barrel and
// `mcp_bundle` (`mcp_knowledge`) compiles without ambiguous exports. They are
// public under the `Engine*Query` aliases below: the arguments of
// `FactGraphService.queryFacts` and of the `*StoragePort` read methods a host
// store implements (for example `EngineFactQuery(includeRetracted: true)`).
export 'src/ports/storage_port.dart'
    hide ClaimQuery, EntityQuery, FactQuery, PatternQuery, RunQuery;
export 'src/ports/engine_queries.dart';

// Entity resolution contract, so a host can supply or wrap a resolver
// (`ExactNameEntityResolver` is the shipped one).
export 'src/ports/llm_port.dart'
    show
        EntityResolutionPort,
        EntityResolutionInput,
        EntityResolutionResult,
        EntityMatch;

// =============================================================================
// Phase 2 — Standard capability adapters + FactGraphRuntime
// =============================================================================
// Composition root exposing the 12 capability-named standard adapters
// (MOD-INFRA-011..022). Phase 2 public entry point per
// REDESIGN-PLAN.md §3.3 and the Scenario A standalone host test.
// The individual adapter classes in `src/adapters/standard/` are also
// re-exported so hosts can construct them directly without reaching
// for the `src/` path. Legacy consumer-sliced adapters
// (FactGraphPortAdapter / SkillFactGraphPortAdapter / legacy
// EvidencePortAdapter) were removed in Phase 2.1 (Phase 9 completion).
export 'src/runtime/fact_graph_runtime.dart';
export 'src/adapters/standard/facts_port_adapter.dart';
export 'src/adapters/standard/claims_port_adapter.dart';
export 'src/adapters/standard/entities_port_adapter.dart';
export 'src/adapters/standard/evidence_port_adapter.dart';
export 'src/adapters/standard/llm_evidence_port.dart';
export 'src/adapters/standard/candidates_port_adapter.dart';
export 'src/adapters/standard/patterns_port_adapter.dart';
export 'src/adapters/standard/summaries_port_adapter.dart';
export 'src/adapters/standard/runs_port_adapter.dart';
export 'src/adapters/standard/context_bundle_port_adapter.dart';
export 'src/adapters/standard/retrieval_port_adapter.dart';
export 'src/adapters/standard/asset_port_adapter.dart';
export 'src/adapters/standard/index_port_adapter.dart';

// =============================================================================
// Legacy Graph Components (for backward compatibility)
// =============================================================================
export 'src/graph/fact_node.dart';
export 'src/graph/fact_edge.dart';
export 'src/graph/fact_graph.dart';

// Query components
export 'src/query/graph_query.dart';
export 'src/query/query_result.dart';

// Storage
export 'src/storage/graph_storage.dart';

// In-memory storage stack — re-exported as the subclassing base for
// out-of-package persistence adapters. A persistent storage port can
// `extends InMemory*Storage`, override only the mutating methods to flush
// to disk, and reuse all query/index logic unchanged. `InMemoryStorageContainer`
// is the matching default stack used by `FactGraphRuntime.inMemory`.
export 'src/storage/in_memory_storage.dart';
