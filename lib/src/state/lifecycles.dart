/// Lifecycles - the state machines of the knowledge entities, as the state
/// machine reference defines them: Evidence and Fragment (L0), Candidate, Fact
/// and SummaryNode (L1/L2), Claim (L2), Pattern, Skill, EvaluationRun and
/// Profile (L3).
///
/// States are written as the reference writes them (`CAPTURED`, `TEST_FAIL`).
/// An entity whose Dart status enum names the same states uses them as they
/// are; where an enum differs, the difference is the open item the
/// conformance tests report.
library;

import 'state_machine.dart';

Transition _t(
  Object from,
  String to,
  String trigger,
  String guard,
  List<String> actions,
) =>
    Transition(
      from: from is String ? {from} : (from as List<String>).toSet(),
      to: to,
      trigger: trigger,
      guard: guard.isEmpty ? null : guard,
      actions: actions,
    );

const _h = Duration(hours: 1);

/// Evidence: captured, then verified or quarantined; never edited, only
/// deprecated, superseded or archived.
final StateMachineDefinition evidenceLifecycle = StateMachineDefinition(
  entity: 'evidence',
  states: [
    'CAPTURED',
    'VERIFIED',
    'QUARANTINE',
    'REJECTED',
    'DEPRECATED',
    'SUPERSEDED',
    'ARCHIVED',
  ],
  initial: 'CAPTURED',
  terminal: {'REJECTED', 'ARCHIVED'},
  transitions: [
    _t(
        'CAPTURED',
        'VERIFIED',
        'validation.complete',
        'hashValid && schemaValid',
        ['recordValidation', 'indexForSearch', 'emitEvidenceVerified']),
    _t('CAPTURED', 'QUARANTINE', 'validation.suspicious',
        'suspicionScore > 0.7', ['createReviewTask', 'notifyReviewers']),
    _t('QUARANTINE', 'VERIFIED', 'review.approved', 'reviewerApproved',
        ['recordApproval', 'indexForSearch']),
    _t('QUARANTINE', 'REJECTED', 'review.rejected', 'reviewerRejected',
        ['recordRejection', 'removeFromSearch']),
    _t('VERIFIED', 'DEPRECATED', 'deprecation.requested', 'hasValidReason',
        ['markDerivedStale', 'notifyDependents', 'recordDeprecation']),
    _t(
        'VERIFIED',
        'SUPERSEDED',
        'supersession.requested',
        'supersedingEvidenceVerified',
        ['createSupersededByEdge', 'markDerivedStale', 'recordSupersession']),
    _t('VERIFIED', 'ARCHIVED', 'archival.requested', 'retentionPeriodMet',
        ['moveToArchiveStorage', 'updateIndexes']),
    _t('DEPRECATED', 'ARCHIVED', 'archival.scheduled',
        'deprecationAgeDays > 90', ['moveToArchiveStorage']),
    _t('SUPERSEDED', 'ARCHIVED', 'archival.scheduled',
        'supersessionAgeDays > 90', ['moveToArchiveStorage']),
  ],
  timeouts: [
    StateTimeout(
      state: 'QUARANTINE',
      after: Duration(days: 7),
      action: 'escalateReview',
    ),
  ],
);

/// Fragment: extracted, proposed, confirmed by corroboration or a person, and
/// incorporated into a fact through its candidate.
final StateMachineDefinition fragmentLifecycle = StateMachineDefinition(
  entity: 'fragment',
  states: ['EXTRACTED', 'PROPOSED', 'CONFIRMED', 'REJECTED', 'INCORPORATED'],
  initial: 'EXTRACTED',
  terminal: {'REJECTED', 'INCORPORATED'},
  transitions: [
    _t('EXTRACTED', 'PROPOSED', 'extraction.complete', 'confidenceScore >= 0.5',
        ['linkToCandidate', 'calculateRelevance']),
    _t('EXTRACTED', 'REJECTED', 'extraction.lowConfidence',
        'confidenceScore < 0.5', ['recordRejectionReason']),
    _t(
        'PROPOSED',
        'CONFIRMED',
        'confirmation.received',
        'corroboratingFragments >= 2 || manualConfirmation',
        ['updateCandidateScore', 'recordConfirmation']),
    _t(
        'PROPOSED',
        'REJECTED',
        'contradiction.detected',
        'contradictionConfidence > 0.8',
        ['recordContradiction', 'updateCandidateScore']),
    _t('CONFIRMED', 'INCORPORATED', 'candidate.promoted', 'candidateConfirmed',
        ['linkToFact', 'recordLineage']),
  ],
  timeouts: [
    StateTimeout(
      state: 'PROPOSED',
      after: Duration(days: 30),
      action: 'autoReject',
      target: 'REJECTED',
    ),
  ],
);

/// Candidate: open, qualifying once it has fragments, ready when qualified,
/// confirmed by score or a person and promoted to a fact; orphaned when its
/// evidence goes, merged into a duplicate.
final StateMachineDefinition candidateLifecycle = StateMachineDefinition(
  entity: 'candidate',
  states: [
    'OPEN',
    'QUALIFYING',
    'READY',
    'CONFIRMED',
    'REJECTED',
    'PROMOTED',
    'ORPHANED',
    'MERGED',
  ],
  initial: 'OPEN',
  terminal: {'REJECTED', 'PROMOTED', 'MERGED'},
  transitions: [
    _t('OPEN', 'QUALIFYING', 'fragment.added', 'fragmentCount >= 1',
        ['recalculateScore', 'checkQualification']),
    _t('QUALIFYING', 'READY', 'qualification.met', 'isQualified()',
        ['scheduleReview', 'notifyIfAutoConfirmable']),
    _t('QUALIFYING', 'OPEN', 'fragment.removed', '!isQualified()',
        ['recalculateScore']),
    _t(
        'READY',
        'CONFIRMED',
        'confirmation.received',
        'confirmationScore >= 0.8 || manualApproval',
        ['recordConfirmation', 'prepareForPromotion']),
    _t('READY', 'REJECTED', 'rejection.received', 'rejectionReason != null',
        ['recordRejection', 'unlinkFragments']),
    _t('READY', 'OPEN', 'reopen.requested', 'reopenReason != null',
        ['recordReopen', 'resetQualification']),
    _t('CONFIRMED', 'PROMOTED', 'fact.created', 'factId != null',
        ['linkToFact', 'markFragmentsIncorporated']),
    _t(['OPEN', 'QUALIFYING', 'READY'], 'ORPHANED', 'evidence.deleted',
        'sourceEvidenceDeleted', ['markOrphaned']),
    _t('ORPHANED', 'OPEN', 'evidence.linked', 'newEvidenceLinked',
        ['restoreCandidate']),
    _t(['OPEN', 'QUALIFYING', 'READY'], 'MERGED', 'duplicate.found',
        'duplicateCandidateFound && mergeApproved', ['mergeCandidates']),
  ],
  timeouts: [
    StateTimeout(
      state: 'QUALIFYING',
      after: Duration(days: 7),
      action: 'checkAutoReject',
      condition: 'fragmentCount < 2',
      target: 'REJECTED',
    ),
    StateTimeout(
      state: 'READY',
      after: Duration(days: 14),
      action: 'autoConfirm',
      condition: 'autoConfirmScore >= 0.9',
      target: 'CONFIRMED',
    ),
  ],
);

/// Fact: created, active; stale when its evidence changes, disputed by a
/// contradiction, corrected by a superseding fact, deprecated and archived.
///
/// The reference's summary table lists only ARCHIVED as terminal, but no
/// transition leaves SUPERSEDED either: a superseded fact stays as history, so
/// it is terminal here.
final StateMachineDefinition factLifecycle = StateMachineDefinition(
  entity: 'fact',
  states: [
    'CREATED',
    'ACTIVE',
    'STALE',
    'DISPUTED',
    'CORRECTED',
    'DEPRECATED',
    'SUPERSEDED',
    'ARCHIVED',
  ],
  initial: 'CREATED',
  terminal: {'SUPERSEDED', 'ARCHIVED'},
  transitions: [
    _t(
        'CREATED',
        'ACTIVE',
        'validation.passed',
        'schemaValid && evidenceLinked',
        ['indexForSearch', 'updateRelatedEntities', 'emitFactCreated']),
    _t('ACTIVE', 'STALE', 'evidence.updated', 'evidenceChanged',
        ['markDerivedStale', 'scheduleRefresh']),
    _t('STALE', 'ACTIVE', 'refresh.complete', 'refreshValid',
        ['updateContent', 'clearStaleFlag', 'emitFactRefreshed']),
    _t('ACTIVE', 'DISPUTED', 'contradiction.detected',
        'contradictingFactId != null', [
      'createContradictionEdge',
      'notifyForResolution',
      'holdDependentOperations'
    ]),
    _t('DISPUTED', 'ACTIVE', 'resolution.thisWins', 'resolutionApproved', [
      'removeContradictionEdge',
      'deprecateContradictingFact',
      'resumeDependentOperations'
    ]),
    _t('DISPUTED', 'ARCHIVED', 'resolution.otherWins', 'resolutionApproved',
        ['markAsResolved', 'archiveWithReason']),
    _t('ACTIVE', 'CORRECTED', 'correction.applied', 'correctionValid',
        ['createSupersedingFact', 'recordCorrection']),
    _t(
        'CORRECTED',
        'SUPERSEDED',
        'superseding.fact.active',
        'supersedingFactActive',
        ['createSupersededByEdge', 'updateReferences']),
    _t('ACTIVE', 'DEPRECATED', 'deprecation.requested',
        'deprecationReason != null', ['markDerivedStale', 'notifyDependents']),
    _t('DEPRECATED', 'ACTIVE', 'restore.requested', 'restoreApproved',
        ['clearDeprecation', 'refreshDerived']),
    _t('DEPRECATED', 'ARCHIVED', 'archival.scheduled',
        'deprecationAgeDays > 90', ['moveToArchive']),
  ],
);

/// SummaryNode: created, active; stale when its sources change or its time to
/// live ends, refreshed, or failed after three attempts.
final StateMachineDefinition summaryLifecycle = StateMachineDefinition(
  entity: 'summary',
  states: ['CREATED', 'ACTIVE', 'STALE', 'REFRESH_FAIL', 'ARCHIVED'],
  initial: 'CREATED',
  terminal: {'ARCHIVED'},
  transitions: [
    _t(
        'CREATED',
        'ACTIVE',
        'generation.complete',
        'contentValid && derivationLinked',
        ['indexForRetrieval', 'updateTokenCount']),
    _t('ACTIVE', 'STALE', 'source.changed', 'derivedFromChanged',
        ['enqueueRefresh', 'notifyDependents', 'recordStaleReason']),
    _t('ACTIVE', 'STALE', 'ttl.expired', 'age > ttlDuration',
        ['enqueueRefresh']),
    _t('STALE', 'ACTIVE', 'refresh.complete', 'refreshSuccess', [
      'updateContent',
      'updateVersion',
      'clearStaleFlag',
      'notifyDependents'
    ]),
    _t('STALE', 'REFRESH_FAIL', 'refresh.failed', 'refreshAttempts >= 3',
        ['recordFailure', 'alertOperators']),
    _t('REFRESH_FAIL', 'STALE', 'retry.requested', 'retryApproved',
        ['resetAttempts', 'enqueueRefresh']),
    _t('REFRESH_FAIL', 'ARCHIVED', 'archival.requested', 'archivalApproved',
        ['moveToArchive']),
  ],
  timeouts: [
    StateTimeout(
      state: 'STALE',
      after: _h,
      action: 'escalateRefresh',
    ),
    StateTimeout(
      state: 'REFRESH_FAIL',
      after: Duration(days: 7),
      action: 'autoArchive',
      target: 'ARCHIVED',
    ),
  ],
);

/// Claim: extracted, pending validation; validated, rejected, deferred for
/// more evidence or disputed by a contradiction; validated claims feed pattern
/// mining.
final StateMachineDefinition claimLifecycle = StateMachineDefinition(
  entity: 'claim',
  states: [
    'EXTRACTED',
    'PENDING',
    'VALIDATED',
    'REJECTED',
    'DEFERRED',
    'DISPUTED',
    'RESOLVED',
    'PATTERN_INPUT',
  ],
  initial: 'EXTRACTED',
  // RESOLVED has no way out in the reference either: a settled dispute stays.
  terminal: {'REJECTED', 'RESOLVED', 'PATTERN_INPUT'},
  transitions: [
    _t('EXTRACTED', 'PENDING', 'extraction.complete', 'claimContent != null',
        ['calculatePriority', 'enqueueValidation']),
    _t(
        'PENDING',
        'VALIDATED',
        'validation.passed',
        'confidence >= 0.7 && !hasContradiction',
        ['recordValidation', 'linkToSupportingFacts', 'emitClaimValidated']),
    _t(
        'PENDING',
        'REJECTED',
        'validation.failed',
        'confidence < 0.3 || invalidFormat',
        ['recordRejection', 'emitClaimRejected']),
    _t('PENDING', 'DEFERRED', 'validation.needsMore', 'insufficientEvidence',
        ['scheduleRecheck', 'requestAdditionalEvidence']),
    _t(
        'PENDING',
        'DISPUTED',
        'contradiction.found',
        'contradictingClaimId != null',
        ['createContradictionLink', 'escalateForResolution']),
    _t('DEFERRED', 'PENDING', 'evidence.available', 'newEvidenceAdded',
        ['recalculatePriority', 'reEnqueueValidation']),
    _t(
        'DISPUTED',
        'RESOLVED',
        'resolution.complete',
        'resolutionDecision != null',
        ['recordResolution', 'updateRelatedClaims']),
    _t('VALIDATED', 'PATTERN_INPUT', 'patternMining.scheduled',
        'eligibleForPatternMining', ['emitSignal', 'linkToPatternCandidate']),
  ],
  timeouts: [
    StateTimeout(
      state: 'DEFERRED',
      after: Duration(days: 7),
      action: 'autoReject',
      target: 'REJECTED',
    ),
  ],
);

/// Pattern: observed, proposed once seen often enough, confirmed, codified
/// into a skill, deprecated and archived; or rejected or merged.
final StateMachineDefinition patternLifecycle = StateMachineDefinition(
  entity: 'pattern',
  states: [
    'OBSERVED',
    'PROPOSED',
    'CONFIRMED',
    'REJECTED',
    'MERGED',
    'CODIFIED',
    'DEPRECATED',
    'ARCHIVED',
  ],
  initial: 'OBSERVED',
  terminal: {'MERGED', 'ARCHIVED'},
  transitions: [
    _t(
        'OBSERVED',
        'PROPOSED',
        'observations.threshold',
        'observationCount >= 5',
        ['calculateConfirmationScore', 'scheduleReview']),
    _t(
        'PROPOSED',
        'CONFIRMED',
        'confirmation.received',
        'confirmationScore >= 0.7',
        ['recordConfirmation', 'scheduleSkillGeneration']),
    _t('PROPOSED', 'REJECTED', 'rejection.received', '', ['recordRejection']),
    _t('PROPOSED', 'MERGED', 'duplicate.found', 'similarPatternExists',
        ['mergeIntoExisting', 'redirectReferences']),
    _t('CONFIRMED', 'CODIFIED', 'skill.generated', 'skillId != null',
        ['linkToSkill', 'recordCodification']),
    _t(
        'CODIFIED',
        'DEPRECATED',
        'deprecation.triggered',
        'noRecentObservations || betterPatternExists',
        ['markDeprecated', 'notifySkill']),
    _t('DEPRECATED', 'ARCHIVED', 'archival.triggered', 'retentionPeriodExpired',
        ['moveToArchiveStorage', 'unlinkSkill', 'recordArchival']),
    _t('REJECTED', 'ARCHIVED', 'archival.triggered', 'retentionPeriodExpired',
        ['moveToArchiveStorage', 'recordArchival']),
  ],
  timeouts: [
    StateTimeout(
      state: 'PROPOSED',
      after: Duration(days: 30),
      action: 'autoReject',
      condition: 'confirmationScore < 0.5',
      target: 'REJECTED',
    ),
  ],
);

/// Skill: drafted, tested, active, published; suspended on a serious issue,
/// deprecated at the end of life.
final StateMachineDefinition skillLifecycle = StateMachineDefinition(
  entity: 'skill',
  states: [
    'DRAFT',
    'TESTING',
    'TEST_FAIL',
    'ACTIVE',
    'PUBLISHED',
    'SUSPENDED',
    'DEPRECATED',
  ],
  initial: 'DRAFT',
  terminal: {'DEPRECATED'},
  transitions: [
    _t('DRAFT', 'TESTING', 'validation.passed', 'schemaValid && procedureValid',
        ['scheduleTestRuns', 'notifyReviewers']),
    _t('TESTING', 'ACTIVE', 'tests.passed', 'testPassRate >= 0.9',
        ['recordActivation', 'enableForExecution']),
    _t('TESTING', 'TEST_FAIL', 'tests.failed', 'testPassRate < 0.9',
        ['recordFailures', 'notifyDeveloper']),
    _t('TEST_FAIL', 'TESTING', 'fix.applied', 'fixCommitted',
        ['scheduleRetest']),
    _t(
        'ACTIVE',
        'PUBLISHED',
        'publish.requested',
        'publishApproved && bundleReady',
        ['createVersion', 'generateBundle', 'publishToRegistry']),
    _t('PUBLISHED', 'SUSPENDED', 'issue.detected', 'severityHigh',
        ['disableExecution', 'notifyUsers', 'createIncident']),
    _t('SUSPENDED', 'PUBLISHED', 'issue.resolved', 'fixVerified',
        ['enableExecution', 'notifyUsers', 'closeIncident']),
    _t(
        'PUBLISHED',
        'DEPRECATED',
        'deprecation.scheduled',
        'replacementAvailable || endOfLife',
        ['markDeprecated', 'notifyUsers', 'scheduleRemoval']),
  ],
);

/// EvaluationRun: pending, running; completes, fails, times out or is aborted;
/// a failed or timed-out run may be retried.
///
/// The reference's summary table lists FAILED as terminal while its
/// transitions let a failed run retry; the transitions rule, so FAILED is not
/// terminal here.
final StateMachineDefinition evaluationRunLifecycle = StateMachineDefinition(
  entity: 'evaluation_run',
  states: ['PENDING', 'RUNNING', 'COMPLETE', 'FAILED', 'TIMEOUT', 'ABORTED'],
  initial: 'PENDING',
  terminal: {'COMPLETE', 'ABORTED'},
  transitions: [
    _t('PENDING', 'RUNNING', 'execution.start', 'resourcesAvailable',
        ['acquireResources', 'startTimer', 'emitRunStarted']),
    _t('RUNNING', 'COMPLETE', 'execution.complete', 'allDimensionsScored', [
      'calculateFinalScore',
      'generateFindings',
      'releaseResources',
      'emitRunComplete'
    ]),
    _t('RUNNING', 'FAILED', 'execution.error', 'errorOccurred',
        ['recordError', 'releaseResources', 'emitRunFailed']),
    _t('RUNNING', 'TIMEOUT', 'timer.expired', 'executionTime > maxDuration',
        ['abortExecution', 'releaseResources', 'emitRunTimeout']),
    _t('RUNNING', 'ABORTED', 'abort.requested', 'abortApproved',
        ['abortExecution', 'releaseResources', 'recordAbortReason']),
    _t('FAILED', 'PENDING', 'retry.requested', 'retryCount < maxRetries',
        ['incrementRetryCount', 'resetState']),
    _t('TIMEOUT', 'PENDING', 'retry.requested', 'retryCount < maxRetries',
        ['incrementRetryCount', 'increaseTimeout', 'resetState']),
  ],
  timeouts: [
    StateTimeout(
      state: 'PENDING',
      after: _h,
      action: 'autoStart',
      target: 'RUNNING',
    ),
    StateTimeout(
      state: 'RUNNING',
      after: Duration(minutes: 5),
      action: 'timeout',
      target: 'TIMEOUT',
    ),
  ],
);

/// Profile: drafted, validated, active, published; suspended on a serious issue
/// or a policy conflict, deprecated at the end of life.
final StateMachineDefinition profileLifecycle = StateMachineDefinition(
  entity: 'profile',
  states: [
    'DRAFT',
    'VALIDATING',
    'VALIDATION_FAIL',
    'ACTIVE',
    'PUBLISHED',
    'SUSPENDED',
    'DEPRECATED',
  ],
  initial: 'DRAFT',
  terminal: {'DEPRECATED'},
  transitions: [
    _t('DRAFT', 'VALIDATING', 'validation.requested', 'hasAppraisalMetrics',
        ['validateSchema', 'validatePolicies', 'checkMetricSources']),
    _t(
        'VALIDATING',
        'ACTIVE',
        'validation.passed',
        'schemaValid && policiesValid && sourcesValid',
        ['recordActivation', 'enableForEvaluation', 'indexProfile']),
    _t(
        'VALIDATING',
        'VALIDATION_FAIL',
        'validation.failed',
        '!schemaValid || !policiesValid',
        ['recordFailures', 'notifyAuthor', 'generateFixSuggestions']),
    _t('VALIDATION_FAIL', 'VALIDATING', 'fix.applied', 'fixCommitted',
        ['scheduleRevalidation']),
    _t('ACTIVE', 'PUBLISHED', 'publish.requested',
        'publishApproved && bundleReady', [
      'createVersion',
      'generateBundleSection',
      'publishToRegistry',
      'linkToSkillBindings'
    ]),
    _t(
        'PUBLISHED',
        'SUSPENDED',
        'issue.detected',
        'severityHigh || policyConflict',
        ['disableEvaluation', 'notifyBoundSkills', 'createIncident']),
    _t('SUSPENDED', 'PUBLISHED', 'issue.resolved', 'fixVerified',
        ['enableEvaluation', 'notifyBoundSkills', 'closeIncident']),
    _t('PUBLISHED', 'DEPRECATED', 'deprecation.scheduled',
        'replacementAvailable || endOfLife', [
      'markDeprecated',
      'notifyBoundSkills',
      'scheduleRemoval',
      'migrateBindings'
    ]),
    _t('ACTIVE', 'DEPRECATED', 'deprecation.requested',
        'deprecationReason != null', ['markDeprecated', 'recordReason']),
  ],
  timeouts: [
    StateTimeout(
      state: 'VALIDATING',
      after: _h,
      action: 'timeout',
      target: 'VALIDATION_FAIL',
    ),
    StateTimeout(
      state: 'VALIDATION_FAIL',
      after: Duration(days: 7),
      action: 'autoArchive',
      condition: 'noFixAttempts',
      target: 'DEPRECATED',
    ),
  ],
);

/// Policy version: drafted, validated, approved into force; suspended and
/// resumed; deprecated and archived, or expired at its end date.
///
/// The specification's diagram draws "resume" next to ARCHIVED; a suspended
/// policy that is resumed is in force again, so it leads back to ACTIVE.
final StateMachineDefinition policyLifecycle = StateMachineDefinition(
  entity: 'policy',
  states: [
    'DRAFT',
    'PENDING',
    'ACTIVE',
    'SUSPENDED',
    'DEPRECATED',
    'EXPIRED',
    'ARCHIVED',
  ],
  initial: 'DRAFT',
  terminal: {'EXPIRED', 'ARCHIVED'},
  transitions: [
    _t('DRAFT', 'PENDING', 'policy.validate', 'validationPassed',
        ['recordValidation']),
    _t('PENDING', 'ACTIVE', 'policy.approve', 'approved',
        ['recordApproval', 'deprecatePreviousVersion']),
    _t('ACTIVE', 'SUSPENDED', 'policy.suspend', 'reasonGiven',
        ['recordSuspension']),
    _t('SUSPENDED', 'ACTIVE', 'policy.resume', '', ['recordResume']),
    _t('ACTIVE', 'DEPRECATED', 'policy.deprecate', '', ['recordDeprecation']),
    _t('ACTIVE', 'EXPIRED', 'policy.expire', 'effectiveToPassed',
        ['recordExpiry']),
    _t('DEPRECATED', 'ARCHIVED', 'policy.archive', '', ['recordArchival']),
  ],
);

/// All lifecycles, by entity kind.
final Map<String, StateMachineDefinition> lifecycles = {
  for (final m in [
    evidenceLifecycle,
    fragmentLifecycle,
    candidateLifecycle,
    factLifecycle,
    summaryLifecycle,
    claimLifecycle,
    patternLifecycle,
    skillLifecycle,
    evaluationRunLifecycle,
    profileLifecycle,
    policyLifecycle,
  ])
    m.entity: m,
};
