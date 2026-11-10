/// ContextBuilder - the context bundle algorithm (data model §2.15.2, tool
/// `factgraph.context.build`): the smallest set of facts and summaries that
/// answers a query, within a budget.
///
/// 1. **Targets.** Entities the query names (by name or alias) and any the
///    caller gives.
/// 2. **Expansion.** A k-hop walk over relations from the targets; relevance
///    falls by `decayFactor` each hop and by the strength of the relation, and
///    a node under `minRelevance` is dropped.
/// 3. **Facts.** The confirmed facts as of `asOf` that the query matches by
///    words or that belong to an expanded entity (asked of the store's term
///    and entity indexes, never read through), filtered by period, type,
///    confidence and the host's own test, each scored
///    `relevance×0.4 + confidence×0.3 + recency×0.2 + centrality×0.1`.
/// 4. **Summaries first.** An active summary covering the facts goes in ahead
///    of them, and the facts it covers are left out: the summary stands for
///    them (a summary the budget cannot hold does not hide its facts).
/// 5. **Budget cut.** Highest score first, until the token or node budget is
///    used.
///
/// The bundle also carries the evidence of what it contains, the open
/// questions around it (candidates still unresolved, claims in conflict, facts
/// without evidence), and the `asOf` and policy version it was built for, so it
/// can be built again the same way.
library;

import 'dart:math' as math;

import '../domain/entities/candidate.dart';
import '../domain/entities/claim.dart';
import '../domain/entities/context_bundle.dart';
import '../domain/entities/entity.dart';
import '../domain/entities/fact.dart';
import '../domain/entities/relation.dart';
import '../domain/entities/summary_node.dart';
import '../ports/storage_port.dart';
import 'id_generator.dart';
import 'common_terms.dart';
import 'text_terms.dart';

/// How far and how the walk over relations goes.
class ExpansionConfig {
  const ExpansionConfig({
    this.hops = 2,
    this.relationTypes,
    this.excludeRelationTypes,
    this.entityTypes,
    this.direction = 'both',
    this.decayFactor = 0.7,
    this.minRelevance = 0.1,
    this.maxNodesPerHop = 20,
  });

  /// 0..5.
  final int hops;
  final List<String>? relationTypes;
  final List<String>? excludeRelationTypes;
  final List<String>? entityTypes;

  /// `outgoing`, `incoming` or `both`.
  final String direction;
  final double decayFactor, minRelevance;
  final int maxNodesPerHop;
}

/// An entity reached by the walk.
class ExpandedNode {
  const ExpandedNode(
      this.entityId, this.hopDistance, this.relevance, this.path);

  final String entityId;
  final int hopDistance;
  final double relevance;

  /// The entities from the target to this one.
  final List<String> path;
}

/// Which facts the caller wants.
class ContextFilters {
  const ContextFilters({
    this.periodStart,
    this.periodEnd,
    this.minConfidence = 0.0,
    this.factTypes,
    this.excludeFactTypes,
    this.include,
  });

  final DateTime? periodStart, periodEnd;

  /// Facts hold their confidence in `metadata['confidence']` (1.0 when absent).
  final double minConfidence;
  final List<String>? factTypes;

  /// Fact types that never enter the context.
  final List<String>? excludeFactTypes;

  /// The host's test of a fact (for example the read scope of an agent). A fact
  /// it refuses is dropped before the budget is spent.
  final bool Function(Fact fact)? include;
}

class ContextBuilder {
  ContextBuilder({
    required FactStoragePort facts,
    required ContextStoragePort context,
    EntityStoragePort? entities,
    RelationStoragePort? relations,
    CandidateStoragePort? candidates,
    this.recencyHalfLifeDays = 30,
    this.minFacts = 5,
    this.scorerWindow = 200,
    this.commonTermShare = 0.5,
    this.commonTermMinFacts = 10,
    this.relevanceScorer,
    this.queryTermExpander,
    this.tokenEstimator,
    DateTime Function()? clock,
  })  : _facts = facts,
        _context = context,
        _entities = entities,
        _relations = relations,
        _candidates = candidates,
        _clock = clock ?? DateTime.now;

  final FactStoragePort _facts;
  final ContextStoragePort _context;
  final EntityStoragePort? _entities;
  final RelationStoragePort? _relations;
  final CandidateStoragePort? _candidates;
  final double recencyHalfLifeDays;

  /// How many facts a bundle holds at least: when fewer facts touch the query,
  /// the best-ranked others fill up to this number (a word match cannot see a
  /// paraphrase). A fact that touches nothing is otherwise left out: a bundle
  /// holds what is relevant, not the history.
  final int minFacts;

  /// How many of the most recently recorded facts the host's [relevanceScorer]
  /// ranks besides those the graph and the query words find (a scorer sees
  /// paraphrases the words cannot, but the workspace is not read through).
  final int scorerWindow;

  /// The host's relevance of a fact to a query, 0..1 (an embedding
  /// similarity). Without one the words in common decide.
  final Future<double> Function(String query, Fact fact)? relevanceScorer;
  final DateTime Function() _clock;

  /// A query word that occurs in at least this share of the workspace's facts
  /// says nothing about what the query is about (`the`, `and`, the year every
  /// dated fact carries) and is not a query term. Counted from the store's
  /// term index ([FactTermFrequency]); a store without it treats every word
  /// alike. 1.0 keeps every word.
  final double commonTermShare;

  /// A word is judged common only in a workspace with at least this many
  /// facts: in a small store every word is in half of the facts.
  final int commonTermMinFacts;

  /// The host's expansion of the query terms before they are matched, for a
  /// language rule the package does not have (plurals, inflections):
  /// [TextTerms.withEnglishSingulars] is one. Without one the words are
  /// matched as written.
  final Set<String> Function(Set<String> terms)? queryTermExpander;

  /// The host's token count for the budget, for the model it serves. Without
  /// one [TextTerms.estimateTokens] is used.
  final int Function(String text)? tokenEstimator;

  /// A rough token count for the budget ([TextTerms.estimateTokens]): a Han,
  /// Hiragana, Katakana or Hangul character is about one token, four
  /// characters of any other script are.
  static int estimateTokens(String text) => TextTerms.estimateTokens(text);

  int _tokens(String text) =>
      (tokenEstimator ?? TextTerms.estimateTokens)(text);

  /// The query terms that say what the query is about: [TextTerms.of] the
  /// query, less the words that occur in [commonTermShare] of the workspace's
  /// facts (when the store counts them), plus what [queryTermExpander] adds.
  Future<Set<String>> queryTermsOf(String query, String workspaceId) async {
    var terms = TextTerms.of(query);
    final common = await commonTermsOf(_facts, terms, workspaceId,
        share: commonTermShare, minFacts: commonTermMinFacts);
    // Common words are dropped only while a word that tells the facts apart
    // remains. A query made of common words only (the one subject of a
    // one-subject workspace) keeps them: with nothing to tell the facts
    // apart, the words it has are what it is about.
    final rare = terms.difference(common);
    if (rare.isNotEmpty) terms = rare;
    final expander = queryTermExpander;
    return expander == null ? terms : expander(terms);
  }

  String _factText(Fact f) => factSearchText(f);

  // ---- step 1: targets -----------------------------------------------------------------

  /// Entities of the workspace whose name or alias occurs in the query.
  Future<List<Entity>> findTargets(String workspaceId, String query) async {
    final entities = _entities;
    if (entities == null) return const [];
    return findEntitiesMentionedIn(entities, query, workspaceId: workspaceId);
  }

  // ---- step 2: k-hop expansion --------------------------------------------------------------

  double _relationWeight(Relation r) {
    final base = r.status == RelationStatus.confirmed ? 1.0 : 0.6;
    final w = r.attributes['weight'];
    return w is num ? (base * w.toDouble()).clamp(0.5, 1.0) : base;
  }

  /// Walk outward from [seeds]. A seed has relevance 1.0 at hop 0; a neighbour
  /// gets `relevance × decayFactor × relationWeight`, kept at its highest if
  /// reached again, and dropped under `minRelevance`.
  Future<Map<String, ExpandedNode>> expand(
    Iterable<String> seeds,
    ExpansionConfig config,
  ) async {
    final result = <String, ExpandedNode>{
      for (final s in seeds) s: ExpandedNode(s, 0, 1.0, [s]),
    };
    final relations = _relations;
    if (relations == null) return result;
    final hops = config.hops.clamp(0, 5);
    var frontier = [...result.keys];
    for (var hop = 0; hop < hops && frontier.isNotEmpty; hop++) {
      final next = <String>[];
      for (final id in frontier) {
        final from = result[id]!;
        final candidates = <(String, double)>[];
        for (final r in await relations.getRelationsForEntity(id)) {
          if (config.relationTypes != null &&
              !config.relationTypes!.contains(r.relationType)) {
            continue;
          }
          if (config.excludeRelationTypes != null &&
              config.excludeRelationTypes!.contains(r.relationType)) {
            continue;
          }
          final outgoing = r.fromEntityId == id;
          if (config.direction == 'outgoing' && !outgoing) continue;
          if (config.direction == 'incoming' && outgoing) continue;
          final neighbor = outgoing ? r.toEntityId : r.fromEntityId;
          final relevance =
              from.relevance * config.decayFactor * _relationWeight(r);
          if (relevance < config.minRelevance) continue;
          candidates.add((neighbor, relevance));
        }
        candidates.sort((a, b) => b.$2.compareTo(a.$2));
        for (final (neighbor, relevance)
            in candidates.take(config.maxNodesPerHop)) {
          if (config.entityTypes != null) {
            final e = await _entities?.getEntity(neighbor);
            if (e == null || !config.entityTypes!.contains(e.type)) continue;
          }
          final held = result[neighbor];
          if (held == null) {
            result[neighbor] = ExpandedNode(
                neighbor, hop + 1, relevance, [...from.path, neighbor]);
            next.add(neighbor);
          } else if (relevance > held.relevance) {
            result[neighbor] =
                ExpandedNode(neighbor, held.hopDistance, relevance, held.path);
          }
        }
      }
      frontier = next;
    }
    return result;
  }

  // ---- prioritization ----------------------------------------------------------------------

  /// Rank the confirmed facts for a context by `recency`, graph `centrality`
  /// and `confidence` (weights default 0.3 / 0.3 / 0.4, scaled to add up to 1)
  /// and fill the budget best first. Facts are limited to [factTypes] and, when
  /// [entityIds] are given, to those of the entities and their neighbours.
  /// Unlike [build] this does not match a query: it decides what a context
  /// about these entities should hold.
  Future<PrioritizedContext> prioritize({
    required String workspaceId,
    List<String> entityIds = const [],
    List<String>? factTypes,
    double recencyWeight = 0.3,
    double centralityWeight = 0.3,
    double confidenceWeight = 0.4,
    int maxTokens = 4096,
    int maxNodes = 0,
    DateTime? asOf,
  }) async {
    final at = asOf ?? _clock();
    final total = recencyWeight + centralityWeight + confidenceWeight;
    final wr = total == 0 ? 0.0 : recencyWeight / total;
    final wc = total == 0 ? 0.0 : centralityWeight / total;
    final wf = total == 0 ? 0.0 : confidenceWeight / total;
    final scope = entityIds.isEmpty
        ? <String>{}
        : (await expand(entityIds, const ExpansionConfig(hops: 1)))
            .keys
            .toSet();
    final facts = await _facts.queryFacts(FactQuery(
        workspaceId: workspaceId,
        status: FactStatus.confirmed,
        asOf: at,
        entityIds: scope.isEmpty ? null : scope.toList()));
    final degree = <String, int>{};
    final relations = _relations;
    Future<int> degreeOf(String id) async {
      if (relations == null) return 0;
      return degree[id] ??= (await relations.getRelationsForEntity(id)).length;
    }

    final candidates = <(Fact, double)>[];
    var maxDegree = 0;
    final raw = <(Fact, int)>[];
    for (final f in facts) {
      if (factTypes != null && !factTypes.contains(f.factType)) continue;
      if (scope.isNotEmpty && !f.entityRefs.any(scope.contains)) continue;
      var d = 0;
      for (final e in f.entityRefs) {
        d = math.max(d, await degreeOf(e));
      }
      maxDegree = math.max(maxDegree, d);
      raw.add((f, d));
    }
    for (final (f, d) in raw) {
      final confidence = (f.metadata['confidence'] as num?)?.toDouble() ?? 1.0;
      final days = at.difference(f.occurredAt).inHours / 24.0;
      final recency = math.exp(-math.max(days, 0) / recencyHalfLifeDays);
      final centrality = maxDegree == 0 ? 0.0 : d / maxDegree;
      candidates.add((f, recency * wr + centrality * wc + confidence * wf));
    }
    candidates.sort((a, b) => b.$2.compareTo(a.$2));
    final nodes = <PrioritizedNode>[];
    var tokens = 0;
    var cutoff = 0.0;
    for (final (f, score) in candidates) {
      final t = _tokens(_factText(f));
      if (tokens + t > maxTokens) continue;
      if (maxNodes > 0 && nodes.length >= maxNodes) break;
      nodes.add(PrioritizedNode(
        nodeId: f.factId,
        nodeType: 'fact',
        priorityScore: score,
        tokenEstimate: t,
        inclusionReason: nodes.isEmpty ? 'highest priority' : 'within budget',
      ));
      tokens += t;
      cutoff = score;
    }
    return PrioritizedContext(
        nodes: nodes,
        tokensUsed: tokens,
        cutoffScore: cutoff,
        maxTokens: maxTokens);
  }

  static int _sentenceCount(String text) {
    final n = RegExp(r'[^.!?。！？]+[.!?。！？]*')
        .allMatches(text)
        .where((m) => m.group(0)!.trim().isNotEmpty)
        .length;
    return n == 0 ? 1 : n;
  }

  // ---- the algorithm --------------------------------------------------------------------------

  /// Build the bundle. [asOf] (default now) limits the facts to those that had
  /// occurred by then and is recorded in the bundle; [policyVersion] is recorded
  /// too. [seedEntityIds] are added to the entities the query names.
  Future<InternalContextBundle> build({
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
    bool expand = true,
  }) async {
    final now = _clock();
    final at = asOf ?? now;
    final queryTerms = await queryTermsOf(query, workspaceId);

    // 1 + 2: targets and expansion
    final targets = {
      ...seedEntityIds,
      for (final e in await findTargets(workspaceId, query)) e.entityId,
    };
    final nodes = expand && targets.isNotEmpty
        ? await this.expand(targets, expansion)
        : <String, ExpandedNode>{};

    // 3: candidate facts, asked of the indexes
    // `asOf` is what the system knew by then (RP-1): facts recorded later, and
    // facts retracted or superseded by then, are not seen.
    FactQuery factQuery({
      List<String>? entityIds,
      Set<String>? terms,
      bool newest = false,
      int? limit,
      int? offset,
    }) =>
        FactQuery(
          workspaceId: workspaceId,
          status: FactStatus.confirmed,
          asOf: at,
          entityIds: entityIds,
          anyTerms: terms,
          newestFirst: newest,
          limit: limit,
          offset: offset,
        );
    bool passes(Fact f) {
      if (filters.periodStart != null &&
          f.occurredAt.isBefore(filters.periodStart!)) return false;
      if (filters.periodEnd != null && f.occurredAt.isAfter(filters.periodEnd!))
        return false;
      if (filters.factTypes != null && !filters.factTypes!.contains(f.factType))
        return false;
      if (filters.excludeFactTypes?.contains(f.factType) ?? false) return false;
      if (filters.include != null && !filters.include!(f)) return false;
      final confidence = (f.metadata['confidence'] as num?)?.toDouble() ?? 1.0;
      return confidence >= filters.minConfidence;
    }

    final found = <String, Fact>{};
    // The facts the term index returned. A fact the graph found that is not
    // among them shares no term with the query (a store that cannot answer by
    // terms returns every fact, so then all are), so its text need not be
    // analysed to know its word overlap is zero.
    final termHits = <String>{};
    void take(Iterable<Fact> facts, {bool byTerms = false}) {
      for (final f in facts) {
        if (byTerms) termHits.add(f.factId);
        if (passes(f)) found[f.factId] = f;
      }
    }

    if (nodes.isNotEmpty) {
      take(await _facts.queryFacts(factQuery(entityIds: nodes.keys.toList())));
    }
    final scorer = relevanceScorer;
    if (queryTerms.isNotEmpty) {
      take(await _facts.queryFacts(factQuery(terms: queryTerms)),
          byTerms: true);
    }
    if (scorer != null) {
      take(await _facts
          .queryFacts(factQuery(newest: true, limit: scorerWindow)));
    }

    // How many query terms each fact has, from the term index when the store
    // has one (no fact is analysed); otherwise the facts are analysed.
    final store = _facts;
    final sharedTerms =
        scorer == null && queryTerms.isNotEmpty && store is FactTermIndex
            ? await (store as FactTermIndex)
                .countSharedTerms(queryTerms, workspaceId: workspaceId)
            : null;
    final entityDegree = <String, int>{};
    final relationStore = _relations;
    if (relationStore != null) {
      for (final id in nodes.keys) {
        entityDegree[id] =
            (await relationStore.getRelationsForEntity(id)).length;
      }
    }
    final maxDegree = entityDegree.values.fold<int>(0, math.max);
    Future<_Scored> scoreOf(Fact f) async {
      final confidence = (f.metadata['confidence'] as num?)?.toDouble() ?? 1.0;
      final lexical = scorer != null
          ? await scorer(query, f)
          : queryTerms.isEmpty
              ? 0.0
              : sharedTerms != null
                  ? (sharedTerms[f.factId] ?? 0) / queryTerms.length
                  : !termHits.contains(f.factId)
                      ? 0.0
                      : TextTerms.overlap(
                          queryTerms, TextTerms.of(_factText(f)));
      var graph = 0.0;
      var degree = 0;
      for (final id in f.entityRefs) {
        final n = nodes[id];
        if (n != null && n.relevance > graph) graph = n.relevance;
        degree = math.max(degree, entityDegree[id] ?? 0);
      }
      final relevance = math.max(lexical, graph);
      final days = at.difference(f.occurredAt).inHours / 24.0;
      final recency = math.exp(-math.max(days, 0) / recencyHalfLifeDays);
      final centrality = maxDegree == 0 ? 0.0 : degree / maxDegree;
      return _Scored(
        f,
        lexical,
        relevance * 0.4 + confidence * 0.3 + recency * 0.2 + centrality * 0.1,
        relevance,
      );
    }

    // Only facts the query touches (by words or by the graph) are candidates;
    // if fewer than [minFacts] do, the most recently recorded others fill up.
    final scored = [for (final f in found.values) await scoreOf(f)];
    scored.sort(_byScore);
    final touching = [
      for (final s in scored)
        if (s.relevance > 0) s
    ];
    final pool = [...touching];
    if (touching.length < minFacts) {
      // The most recently recorded others (Fact.createdAt descending, then id)
      // that pass the filters. The order is applied here as well, so a store
      // that cannot narrow by recency gives the same facts, only slower.
      final need = minFacts - touching.length;
      final taken = {for (final s in touching) s.fact.factId};
      final fill = <Fact>[];
      var offset = 0;
      const page = 50;
      // A filter on one fact type is asked of the store (its type index), so
      // the pages hold facts that can pass instead of facts to refuse.
      final onlyType = filters.factTypes?.length == 1 &&
              !(filters.excludeFactTypes?.contains(filters.factTypes!.single) ??
                  false)
          ? filters.factTypes!.single
          : null;
      while (true) {
        final batch = await _facts.queryFacts(FactQuery(
          workspaceId: workspaceId,
          status: FactStatus.confirmed,
          asOf: at,
          factType: onlyType,
          newestFirst: true,
          limit: page,
          offset: offset,
        ));
        var fresh = false;
        for (final f in batch) {
          if (!taken.add(f.factId)) continue;
          fresh = true;
          if (passes(f)) fill.add(f);
        }
        if (fill.length >= need || batch.length != page || !fresh) break;
        offset += page;
      }
      fill.sort((a, b) {
        final byTime = b.createdAt.compareTo(a.createdAt);
        return byTime != 0 ? byTime : a.factId.compareTo(b.factId);
      });
      for (final f in fill.take(need)) {
        pool.add(await scoreOf(f));
      }
    }

    // 4: summaries first
    final summaries = [
      for (final s in await _context.querySummaryNodes(SummaryNodeQuery(
          workspaceId: workspaceId, status: SummaryStatus.active)))
        if (!s.asOf.isAfter(at) &&
            s.coversFactIds.any((id) => pool.any((p) => p.fact.factId == id)))
          s,
    ];
    final covered = {for (final s in summaries) ...s.coversFactIds};

    // 5: budget cut
    var tokens = 0, used = 0, sentences = 0;
    final keptSummaries = <SummaryNode>[];
    for (final s in summaries) {
      final t = _tokens(s.summaryText);
      final n = _sentenceCount(s.summaryText);
      if (tokens + t > tokenBudget ||
          (maxNodes > 0 && used + 1 > maxNodes) ||
          (maxSentences > 0 && sentences + n > maxSentences)) {
        break;
      }
      keptSummaries.add(s);
      tokens += t;
      used++;
      sentences += n;
    }
    final keptCovered = {for (final s in keptSummaries) ...s.coversFactIds};
    final ranked = pool
        .where((s) => !keptCovered.contains(s.fact.factId))
        .toList()
      ..sort(_byScore);
    final facts = <Fact>[];
    for (final s in ranked) {
      final t = _tokens(_factText(s.fact));
      if (tokens + t > tokenBudget) continue;
      if (maxNodes > 0 && used + 1 > maxNodes) break;
      facts.add(s.fact);
      tokens += t;
      used++;
    }

    final evidenceRefs = <String>{
      for (final f in facts) ...f.evidenceRefs,
    }.toList();
    final questions =
        await _openQuestions(workspaceId, queryTerms, facts, targets);

    final bundle = InternalContextBundle(
      bundleId: generateId('ctx'),
      workspaceId: workspaceId,
      query: query,
      facts: facts,
      summaries: keptSummaries,
      evidenceRefs: evidenceRefs,
      openQuestions: questions,
      tokenEstimate: tokens,
      budget: BundleBudget(
          maxTokens: tokenBudget,
          maxNodes: maxNodes,
          maxSentences: maxSentences),
      asOf: at,
      policyVersion: policyVersion,
      createdAt: now,
      metadata: {
        'algorithm': 'khop-v1',
        'targets': targets.toList(),
        'expandedEntities': nodes.length,
        'budgetUsage': {
          'nodesUsed': used,
          'tokensUsed': tokens,
          'sentencesUsed': sentences,
        },
        'coveredBySummaries': covered.length,
      },
    );
    await _context.saveContextBundle(bundle);
    return bundle;
  }

  /// What the bundle leaves unsettled: candidates still to resolve that touch
  /// the query (`unresolved`), claims in conflict that touch it (`conflict`),
  /// and included facts that cite no evidence (`missingEvidence`).
  Future<List<OpenQuestion>> _openQuestions(
    String workspaceId,
    Set<String> queryTerms,
    List<Fact> facts,
    Set<String> targets,
  ) async {
    final out = <OpenQuestion>[];
    final candidates = _candidates;
    if (candidates != null && queryTerms.isNotEmpty) {
      for (final c in await candidates.queryCandidates(CandidateQuery(
          workspaceId: workspaceId,
          statuses: {CandidateStatus.open, CandidateStatus.qualifying}))) {
        final text = [for (final f in c.fields.values) '${f.value}'].join(' ');
        final touches =
            TextTerms.overlap(queryTerms, TextTerms.of(text)) >= 0.3 ||
                c.links.any((l) => targets.contains(l.entityId));
        if (touches) {
          out.add(OpenQuestion(
            questionId: generateId('oq'),
            questionType: 'unresolved',
            description:
                'Candidate ${c.candidateId} (${c.objectType}) is still ${c.resolutionState.name}',
            relatedIds: [c.candidateId],
            reasonCode: 'CANDIDATE_${c.resolutionState.name.toUpperCase()}',
          ));
        }
      }
    }
    if (queryTerms.isNotEmpty) {
      for (final cl in [
        for (final status in [ClaimStatus.conflicting, ClaimStatus.disputed])
          ...await _context.queryClaims(
              ClaimQuery(workspaceId: workspaceId, verificationStatus: status)),
      ]) {
        if (TextTerms.overlap(queryTerms, TextTerms.of(cl.statement)) >= 0.3) {
          out.add(OpenQuestion(
            questionId: generateId('oq'),
            questionType: 'conflict',
            description:
                'Claim "${cl.statement}" is ${cl.verificationStatus.name}',
            relatedIds: [cl.claimId, ...cl.contradictingEvidenceIds],
            reasonCode: 'CLAIM_${cl.verificationStatus.name.toUpperCase()}',
          ));
        }
      }
    }
    for (final f in facts) {
      if (f.evidenceRefs.isEmpty) {
        out.add(OpenQuestion(
          questionId: generateId('oq'),
          questionType: 'missingEvidence',
          description: 'Fact ${f.factId} cites no evidence',
          relatedIds: [f.factId],
          reasonCode: 'FACT_NO_EVIDENCE',
        ));
      }
    }
    return out;
  }
}

/// One node of a prioritized context.
class PrioritizedNode {
  const PrioritizedNode({
    required this.nodeId,
    required this.nodeType,
    required this.priorityScore,
    required this.tokenEstimate,
    required this.inclusionReason,
  });

  final String nodeId, nodeType, inclusionReason;
  final double priorityScore;
  final int tokenEstimate;
}

class PrioritizedContext {
  const PrioritizedContext({
    required this.nodes,
    required this.tokensUsed,
    required this.cutoffScore,
    required this.maxTokens,
  });

  final List<PrioritizedNode> nodes;
  final int tokensUsed, maxTokens;

  /// The lowest priority score that made it in (0 when nothing did).
  final double cutoffScore;

  int get nodesIncluded => nodes.length;
  double get tokenUtilization => maxTokens == 0 ? 0 : tokensUsed / maxTokens;
}

/// Highest score first; equal scores: the later occurrence, then the smaller id
/// (the same facts in the same order whichever way they were found).
int _byScore(_Scored a, _Scored b) {
  final byScore = b.score.compareTo(a.score);
  if (byScore != 0) return byScore;
  final byTime = b.fact.occurredAt.compareTo(a.fact.occurredAt);
  return byTime != 0 ? byTime : a.fact.factId.compareTo(b.fact.factId);
}

class _Scored {
  _Scored(this.fact, this.lexical, this.score, this.relevance);
  final Fact fact;
  final double lexical, score, relevance;
}
