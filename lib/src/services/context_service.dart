/// Context Service - L2 Layer operations.
///
/// Handles context bundles, summaries, and claim verification.
library;

import '../domain/entities/context_bundle.dart';
import '../domain/entities/summary_node.dart';
import '../domain/entities/claim.dart';
import '../domain/entities/fact.dart';
import '../ports/storage_port.dart';
import '../ports/llm_port.dart';
import '../state/lifecycles.dart';
import '../state/state_machine.dart';
import '../state/transitions.dart';
import 'context_builder.dart';
import 'summary_refresh_service.dart'
    show RefreshStrategy, selectRefreshStrategy;
import '../ports/clock_id_ports.dart';

/// Service for L2 ContextOps Layer operations.
class ContextService {
  /// Context storage port.
  final ContextStoragePort _storage;

  /// Fact storage port.
  final FactStoragePort _factStorage;

  /// LLM port for summarization.
  final LlmPort? _llm;

  /// Claim verification port.
  final ClaimVerificationPort? _verifier;

  ContextService({
    required ContextStoragePort storage,
    required FactStoragePort factStorage,
    LlmPort? llm,
    ClaimVerificationPort? verifier,
    EntityStoragePort? entityStorage,
    RelationStoragePort? relationStorage,
    CandidateStoragePort? candidateStorage,
    Future<double> Function(String query, Fact fact)? relevanceScorer,
    Set<String> Function(Set<String> terms)? queryTermExpander,
    int Function(String text)? tokenEstimator,
    double commonTermShare = 0.5,
    int commonTermMinFacts = 10,
    int minFacts = 5,
    int scorerWindow = 200,
    ClockPort clock = const WallClock(),
    IdPort ids = const ProcessIdPort(),
  })  : _clock = clock,
        _ids = ids,
        _storage = storage,
        _factStorage = factStorage,
        _llm = llm,
        _verifier = verifier,
        _builder = ContextBuilder(
          facts: factStorage,
          context: storage,
          entities: entityStorage,
          relations: relationStorage,
          candidates: candidateStorage,
          relevanceScorer: relevanceScorer,
          queryTermExpander: queryTermExpander,
          tokenEstimator: tokenEstimator,
          commonTermShare: commonTermShare,
          commonTermMinFacts: commonTermMinFacts,
          minFacts: minFacts,
          scorerWindow: scorerWindow,
          clock: clock.now,
        );

  /// Builds context bundles (see [ContextBuilder]); it walks relations and
  /// lists open questions when the entity, relation and candidate stores are
  /// given.
  final ContextBuilder _builder;

  /// The bundle builder, for operations beyond [buildContext] such as
  /// [ContextBuilder.prioritize].
  ContextBuilder get builder => _builder;
  final ClockPort _clock;
  final IdPort _ids;

  // =========================================================================
  // Context Bundle Operations
  // =========================================================================

  /// Build a context bundle for a query within [tokenBudget] (and [maxNodes],
  /// when set): the entities the query names are expanded over their relations
  /// ([expansion]), facts and summaries are scored and cut to the budget, and
  /// the bundle records its evidence, open questions, [asOf] and
  /// [policyVersion]. See [ContextBuilder] for the algorithm.
  Future<InternalContextBundle> buildContext({
    required String workspaceId,
    required String query,
    int tokenBudget = 4096,
    int maxNodes = 0,
    int maxSentences = 100,
    DateTime? asOf,
    String policyVersion = '1.0.0',
    ExpansionConfig expansion = const ExpansionConfig(),
    ContextFilters filters = const ContextFilters(),
    List<String> seedEntityIds = const [],
  }) =>
      _builder.build(
        workspaceId: workspaceId,
        query: query,
        tokenBudget: tokenBudget,
        maxNodes: maxNodes,
        maxSentences: maxSentences,
        asOf: asOf,
        policyVersion: policyVersion,
        expansion: expansion,
        filters: filters,
        seedEntityIds: seedEntityIds,
      );

  /// Build the bundle of [bundleId] again from what it was built with (query,
  /// budget, `asOf`, policy version) and compare. Identical when the same facts
  /// and summaries come out in the same order; otherwise the ids that differ
  /// are listed. The bundle built is saved.
  Future<ContextReproduction> reproduceContext(String bundleId) async {
    final original = await _storage.getContextBundle(bundleId);
    if (original == null)
      throw ArgumentError('Context bundle not found: $bundleId');
    final again = await buildContext(
      workspaceId: original.workspaceId,
      query: original.query,
      tokenBudget: original.budget.maxTokens,
      maxNodes: original.budget.maxNodes,
      maxSentences: original.budget.maxSentences,
      asOf: original.asOf,
      policyVersion: original.policyVersion,
    );
    List<String> ids(InternalContextBundle b) => [
          for (final s in b.summaries) 's:${s.summaryId}',
          for (final f in b.facts) 'f:${f.factId}'
        ];
    final a = ids(original), b = ids(again);
    final same = a.length == b.length &&
        [for (var i = 0; i < a.length; i++) a[i] == b[i]].every((e) => e);
    return ContextReproduction(
      identical: same,
      original: original,
      rebuilt: again,
      onlyInOriginal: a.where((x) => !b.contains(x)).toList(),
      onlyInRebuilt: b.where((x) => !a.contains(x)).toList(),
    );
  }

  /// Get context bundle by ID.
  Future<InternalContextBundle?> getContextBundle(String bundleId) {
    return _storage.getContextBundle(bundleId);
  }

  // =========================================================================
  // Summary Operations
  // =========================================================================

  /// Create summary from facts.
  Future<SummaryNode> createSummary({
    required String workspaceId,
    required List<String> factIds,
    required SummaryScope scope,
  }) async {
    if (_llm == null) {
      throw StateError('LLM port not configured for summarization');
    }

    final nodeId = _generateId('sum');
    final now = _clock.now();

    // Fetch facts
    final facts = <Fact>[];
    for (final factId in factIds) {
      final fact = await _factStorage.getFact(factId);
      if (fact != null) facts.add(fact);
    }

    // Generate summary using LLM
    final content = await _generateSummary(facts);

    final node = SummaryNode(
      summaryId: nodeId,
      workspaceId: workspaceId,
      summaryText: content,
      coversFactIds: factIds,
      asOf: now,
      policyVersion: '1.0.0',
      scope: scope,
      createdAt: now,
      updatedAt: now,
      status: SummaryStatus.active,
    );

    await _storage.saveSummaryNode(node);
    return node;
  }

  /// The facts that came after [node] was written and belong to its scope: for
  /// an entity scope, the facts that cite the entity; for a period scope, those
  /// inside the period; else every confirmed fact.
  Future<List<Fact>> factsSince(SummaryNode node) async {
    final facts = await _factStorage.queryFacts(FactQuery(
      workspaceId: node.workspaceId,
      fromDate: node.scope.period?.start,
      toDate: node.scope.period?.end,
    ));
    return [
      for (final f in facts)
        if (f.createdAt.isAfter(node.asOf) &&
            f.status == FactStatus.confirmed &&
            !f.isRetracted &&
            !node.coversFactIds.contains(f.factId) &&
            (node.scope.entityId == null ||
                f.entityRefs.contains(node.scope.entityId)))
          f,
    ];
  }

  /// Write the new text of a stale summary (`incrementalRefresh`): the model
  /// gets the old text and only the facts that came since (incremental), all
  /// the facts again (full), or nothing (extend: the text stays). Returns what
  /// a refresh worker passes to `SummaryRefreshService.complete`.
  Future<SummaryRefresh> regenerate(
    SummaryNode node, {
    RefreshStrategy? strategy,
  }) async {
    final delta = await factsSince(node);
    final covered = <Fact>[];
    var withdrawn = 0;
    for (final id in node.coversFactIds) {
      final f = await _factStorage.getFact(id);
      if (f == null || f.isRetracted || f.status != FactStatus.confirmed) {
        withdrawn++;
      } else {
        covered.add(f);
      }
    }
    // A new fact that corrects a covered one contradicts the summary.
    final contradicts = delta.any((f) =>
        f.supersedes != null && node.coversFactIds.contains(f.supersedes));
    final chosen = strategy ??
        (delta.isEmpty && withdrawn == 0
            ? RefreshStrategy.extend
            : selectRefreshStrategy(
                totalSources: node.coversFactIds.length,
                changedSources: delta.length + withdrawn,
                anyContradiction: contradicts || withdrawn > 0,
                allMetadataOnly: false,
              ));
    if (chosen == RefreshStrategy.extend) {
      return SummaryRefresh(
          node.summaryText, node.coversFactIds, RefreshStrategy.extend, 0);
    }
    if (_llm == null)
      throw StateError('LLM port not configured for summarization');
    final covers = [
      for (final f in [...covered, ...delta]) f.factId
    ];
    String text;
    final incremental = chosen == RefreshStrategy.incremental ||
        chosen == RefreshStrategy.merge;
    if (incremental && delta.isNotEmpty) {
      final response = await _llm!.complete(LlmRequest(
        systemPrompt:
            'You update a summary. Add the new facts to it; keep it concise and keep what is still true.',
        prompt:
            'Current summary:\n${node.summaryText}\n\nNew facts:\n${delta.map(_factToContent).join('\n')}',
        maxTokens: 500,
      ));
      text = response.content;
    } else {
      text = await _generateSummary([...covered, ...delta]);
    }
    return SummaryRefresh(text, covers, chosen, delta.length + withdrawn);
  }

  /// Get summary node by ID.
  Future<SummaryNode?> getSummaryNode(String nodeId) {
    return _storage.getSummaryNode(nodeId);
  }

  /// Refresh stale summary.
  Future<SummaryNode> refreshSummary(String nodeId) async {
    final node = await _storage.getSummaryNode(nodeId);
    if (node == null) {
      throw ArgumentError('Summary node not found: $nodeId');
    }

    // Mark as stale before regenerating
    final stale = node.copyWith(
      status: SummaryStatus.stale,
      updatedAt: _clock.now(),
    );
    await _storage.saveSummaryNode(stale);

    // Regenerate summary
    return createSummary(
      workspaceId: node.workspaceId,
      factIds: node.coversFactIds,
      scope: node.scope,
    );
  }

  /// Move a summary node along its lifecycle (`summaryLifecycle`), recording
  /// the change in its `stateHistory`. Throws [InvalidTransitionError] when the
  /// lifecycle refuses it.
  Future<SummaryNode> transitionSummary(
    String nodeId,
    String trigger, {
    bool? guardHolds,
    String? reason,
  }) async {
    final node = await _storage.getSummaryNode(nodeId);
    if (node == null) throw ArgumentError('Summary node not found: $nodeId');
    final from = stateName(node.status);
    final result =
        summaryLifecycle.transition(from, trigger, guardHolds: guardHolds);
    if (!result.moved) {
      throw InvalidTransitionError(
        entity: 'summary',
        id: nodeId,
        from: from,
        trigger: trigger,
        refusal: result.refusal!,
      );
    }
    final to = result.next!;
    final now = _clock.now();
    final updated = node.copyWith(
      status: statusFromState(SummaryStatus.values, to),
      updatedAt: now,
      metadata: withStateChange(
        node.metadata,
        StateChange(
          from: from,
          to: to,
          trigger: trigger,
          at: now,
          reason: reason,
        ),
      ),
    );
    await _storage.saveSummaryNode(updated);
    return updated;
  }

  /// Move a claim along its lifecycle (`claimLifecycle`). A verdict stored
  /// before the lifecycle existed is read as the state it stands for
  /// (`legacyStates`). The change is appended to the claim's `stateHistory`.
  /// Throws [InvalidTransitionError] when the lifecycle refuses it.
  Future<VerifiableClaim> transitionClaim(
    String claimId,
    String trigger, {
    bool? guardHolds,
    String? reason,
  }) async {
    final claim = await _storage.getClaim(claimId);
    if (claim == null) throw ArgumentError('Claim not found: $claimId');
    final move = applyLifecycle(
      definition: claimLifecycle,
      values: ClaimStatus.values,
      id: claimId,
      current: claim.verificationStatus,
      trigger: trigger,
      guardHolds: guardHolds,
    );
    final updated = claim.copyWith(
      verificationStatus: move.status,
      metadata: withStateChange(
        claim.metadata,
        StateChange(
          from: move.from,
          to: move.to,
          trigger: trigger,
          at: _clock.now(),
          reason: reason,
        ),
      ),
    );
    await _storage.saveClaim(updated);
    return updated;
  }

  // =========================================================================
  // Claim Verification Operations
  // =========================================================================

  /// Extract and verify claims from text.
  Future<List<VerifiableClaim>> verifyClaims({
    required String workspaceId,
    required String responseText,
    String? responseId,
    List<String>? evidenceIds,
  }) async {
    if (_verifier == null) {
      throw StateError('Claim verifier not configured');
    }

    // Extract claims (simple sentence splitting for now)
    final statements = _extractStatements(responseText);
    final claims = <VerifiableClaim>[];

    for (final statement in statements) {
      final claim = await _verifyClaim(
        workspaceId: workspaceId,
        statement: statement,
        responseId: responseId,
        evidenceIds: evidenceIds,
      );
      claims.add(claim);
      await _storage.saveClaim(claim);
    }

    return claims;
  }

  /// Get claim by ID.
  Future<VerifiableClaim?> getClaim(String claimId) {
    return _storage.getClaim(claimId);
  }

  /// Get pending claims.
  Future<List<VerifiableClaim>> getPendingClaims() {
    return _storage.getPendingClaims();
  }

  // =========================================================================
  // Private Methods
  // =========================================================================

  String _factToContent(Fact fact) {
    final buffer = StringBuffer();
    buffer.writeln('${fact.factType}: ${fact.summary}');
    if (fact.payload.isNotEmpty) {
      for (final entry in fact.payload.entries) {
        buffer.writeln('  ${entry.key}: ${entry.value}');
      }
    }
    return buffer.toString();
  }

  Future<String> _generateSummary(List<Fact> facts) async {
    if (_llm == null || facts.isEmpty) {
      return 'No facts to summarize.';
    }

    final factsText = facts.map(_factToContent).join('\n');

    final response = await _llm!.complete(LlmRequest(
      systemPrompt:
          'You are a concise summarizer. Summarize the following facts.',
      prompt: factsText,
      maxTokens: 500,
    ));

    return response.content;
  }

  List<String> _extractStatements(String text) {
    // Simple sentence extraction
    return text
        .split(RegExp(r'[.!?]+'))
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty && s.length > 10)
        .toList();
  }

  Future<VerifiableClaim> _verifyClaim({
    required String workspaceId,
    required String statement,
    String? responseId,
    List<String>? evidenceIds,
  }) async {
    final claimId = _generateId('clm');
    final now = _clock.now();

    // Gather evidence
    final evidence = <String>[];
    if (evidenceIds != null) {
      for (final factId in evidenceIds) {
        final fact = await _factStorage.getFact(factId);
        if (fact != null) {
          evidence.add(_factToContent(fact));
        }
      }
    }

    // Verify claim
    VerificationResult? result;
    if (_verifier != null && evidence.isNotEmpty) {
      final input = ClaimVerificationInput(
        claim: statement,
        evidence: evidence,
      );
      final verificationResult = await _verifier!.verify(input);

      result = VerificationResult(
        verdict: VerificationVerdict.fromString(verificationResult.verdict),
        confidence: verificationResult.confidence,
        explanation: verificationResult.explanation,
        durationMs: 0,
      );
    }

    return VerifiableClaim(
      claimId: claimId,
      workspaceId: workspaceId,
      statement: statement,
      responseId: responseId,
      verificationStatus:
          result != null ? ClaimStatus.supported : ClaimStatus.pending,
      verificationResult: result,
      confidence: result?.confidence ?? 0.0,
      createdAt: now,
      verifiedAt: result != null ? now : null,
    );
  }

  String _generateId(String prefix) => _ids.generate(prefix);
}

/// The outcome of [ContextService.reproduceContext].
class ContextReproduction {
  const ContextReproduction({
    required this.identical,
    required this.original,
    required this.rebuilt,
    this.onlyInOriginal = const [],
    this.onlyInRebuilt = const [],
  });

  final bool identical;
  final InternalContextBundle original, rebuilt;

  /// Node ids (`f:<fact>` / `s:<summary>`) that were in only one of the two.
  final List<String> onlyInOriginal, onlyInRebuilt;
}

/// What [ContextService.regenerate] produced for a stale summary.
class SummaryRefresh {
  const SummaryRefresh(
      this.text, this.coversFactIds, this.strategy, this.changed);
  final String text;
  final List<String> coversFactIds;
  final RefreshStrategy strategy;

  /// How many sources changed (new facts and withdrawn ones).
  final int changed;
}
