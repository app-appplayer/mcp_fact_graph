/// FactGraphStorages - the storage ports a `FactGraphRuntime` is built over.
///
/// A host with its own persistence implements this (or extends
/// `InMemoryStorageContainer`) and builds the runtime with
/// `FactGraphRuntime.fromStorages`, instead of repeating the service wiring.
library;

import '../ports/edge_storage_port.dart';
import '../ports/evidence_audit_port.dart';
import '../ports/llm_reduction_ports.dart';
import '../ports/profile_storage_port.dart';
import '../ports/response_validation_port.dart';
import '../ports/storage_port.dart';

/// The storage ports the runtime's services and adapters read and write.
abstract interface class FactGraphStorages {
  EvidenceStoragePort get evidence;
  CandidateStoragePort get candidates;
  EntityStoragePort get entities;
  FactStoragePort get facts;
  ViewStoragePort get views;
  ContextStoragePort get context;
  SkillOpsStoragePort get skillOps;
  RelationStoragePort get relations;
  RunStoragePort get runs;
  ArtifactStoragePort get artifacts;
  PolicyStoragePort get policies;
  ClassificationStoragePort get classifications;
  AutomationStoragePort get automations;
  EdgeStoragePort get edges;
  FactClusterStoragePort get factClusters;
  ProfileStoragePort get profiles;
}

/// The stores of the model-reduction services. A host that wants them
/// implements this beside [FactGraphStorages] (the in-memory container does);
/// without it the runtime has no `ruleExtractor`, `llmCallLogger`,
/// `idempotencyService`, `classifierMemoryService` or `disambiguationService`.
abstract interface class LlmReductionStorages {
  ExtractionRuleStoragePort get extractionRules;
  ExtractionValidatorStoragePort get extractionValidators;
  ClassifierMemoryStoragePort get classifierMemories;
  LlmCallLogStoragePort get llmCallLogs;
  DisambiguationStoragePort get disambiguations;
  IdempotencyStoragePort get idempotency;
}

/// The store of the evidence audit chain. A host that wants evidence
/// governance (`FactGraphRuntime.evidenceGovernance`) implements this beside
/// [FactGraphStorages]; the in-memory container does. The chain is the record
/// of what happened to evidence, so it belongs in durable storage.
abstract interface class GovernanceStorages {
  EvidenceAuditStoragePort get evidenceAudit;
}

/// The store of response validations. A host whose validations must survive a
/// restart implements this beside [FactGraphStorages]; without it they are
/// kept in memory.
abstract interface class ResponseValidationStorages {
  ResponseValidationStoragePort get responseValidations;
}
