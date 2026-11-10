/// RetrievalPortAdapter - Implements mcp_bundle's capability `RetrievalPort`.
///
/// MOD-INFRA-020. Phase 2 ships with a single built-in retriever id
/// `factgraph.default` that scores facts by lexical overlap with the
/// incoming query string.
library;

import 'package:mcp_bundle/mcp_bundle.dart' as bundle;

import '../../domain/entities/fact.dart';
import '../../ports/storage_port.dart' as storage;
import '../../services/fact_graph_service.dart';
import '../../services/text_terms.dart';

/// Implements `bundle.RetrievalPort` on top of `FactGraphService`.
class RetrievalPortAdapter implements bundle.RetrievalPort {
  final FactGraphService _factGraphService;
  final String _defaultWorkspaceId;
  final double _minScore;
  final int _defaultMaxResults;

  RetrievalPortAdapter({
    required FactGraphService factGraphService,
    String defaultWorkspaceId = 'default',
    double minScore = 0.15,
    int defaultMaxResults = 20,
  })  : _factGraphService = factGraphService,
        _defaultWorkspaceId = defaultWorkspaceId,
        _minScore = minScore,
        _defaultMaxResults = defaultMaxResults;

  @override
  Future<bundle.RetrievalResult> queryKnowledge(
    String query, {
    String? retrieverId,
    Map<String, dynamic>? filters,
    int? maxResults,
  }) async {
    final workspaceId =
        (filters?['workspaceId'] as String?) ?? _defaultWorkspaceId;
    final limit = maxResults ?? _defaultMaxResults;
    final queryTokens = TextTerms.of(query);
    // Every fact that can score is scored before the cut to [limit]; the cut
    // never keeps only the first N stored facts. With a positive [minScore]
    // only a fact sharing a term with the query can pass, so the term index
    // answers which facts those are (a store without the index returns every
    // fact and the result is the same); with a minimum of zero every fact
    // qualifies and the workspace is read.
    final narrow = _minScore > 0 && queryTokens.isNotEmpty;
    final facts = await _factGraphService.queryFacts(
      storage.FactQuery(
        workspaceId: workspaceId,
        anyTerms: narrow ? queryTokens : null,
      ),
    );
    // How many query terms each fact has, from the term index when the store
    // has one, so no fact text is analysed.
    final counts = narrow
        ? await _factGraphService.countSharedTerms(queryTokens,
            workspaceId: workspaceId)
        : null;

    final scored = <_ScoredFact>[];
    for (final fact in facts) {
      final score = counts != null
          ? (counts[fact.factId] ?? 0) / queryTokens.length
          : _scoreFact(fact, queryTokens);
      if (score >= _minScore) {
        scored.add(_ScoredFact(fact, score));
      }
    }
    scored.sort((a, b) {
      final byScore = b.score.compareTo(a.score);
      if (byScore != 0) return byScore;
      // Equal scores: the newest recorded first, then id, so the same facts
      // come out in the same order whichever way they were found.
      final byTime = b.fact.createdAt.compareTo(a.fact.createdAt);
      return byTime != 0 ? byTime : a.fact.factId.compareTo(b.fact.factId);
    });
    final top = scored.take(limit).toList();

    return bundle.RetrievalResult(
      passages: top
          .map(
            (s) => bundle.RetrievedPassage(
              id: s.fact.factId,
              content: _factContent(s.fact),
              score: s.score,
              sourceId: s.fact.factType,
            ),
          )
          .toList(),
      totalMatches: top.length,
    );
  }

  @override
  Future<List<bundle.RetrieverInfo>> listRetrievers() async {
    return const [
      bundle.RetrieverInfo(
        id: 'factgraph.default',
        name: 'FactGraph Lexical Retriever',
        type: 'lexical',
        sourceRefs: ['facts', 'summaries'],
        description: 'Lexical overlap over Fact.payload and Fact.summary text.',
      ),
    ];
  }

  // ---- scoring helpers ----

  double _scoreFact(Fact fact, Set<String> queryTokens) {
    return TextTerms.overlap(queryTokens, TextTerms.of(_factContent(fact)));
  }

  /// The text a fact is scored and returned as: its summary and the values of
  /// its payload, the same text the term index holds.
  String _factContent(Fact fact) => factSearchText(fact);
}

class _ScoredFact {
  final Fact fact;
  final double score;
  _ScoredFact(this.fact, this.score);
}
