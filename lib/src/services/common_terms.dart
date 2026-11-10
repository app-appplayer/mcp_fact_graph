/// Common words of a workspace: the terms that occur in so many of its facts
/// that they say nothing about what a text is about (`the`, a currency code,
/// the year every dated fact carries). The context builder leaves them out
/// of a query and the response gate does not let them anchor a claim to a
/// fact. One rule, one count, so both read the same words as common.
library;

import '../ports/storage_port.dart';
import 'text_terms.dart';

/// The members of [terms] that occur in [share] or more of the facts of
/// [workspaceId], once the workspace holds at least [minFacts] facts (in a
/// small store every word is in half of the facts); empty below that.
///
/// Counted from [FactTermFrequency] when [store] has it; otherwise the
/// workspace's facts are read once (every stored fact, retracted ones
/// included, as the index counts them), so a store without the index gives
/// the same words, only slower.
Future<Set<String>> commonTermsOf(
  FactStoragePort store,
  Set<String> terms,
  String workspaceId, {
  required double share,
  required int minFacts,
}) async {
  if (terms.isEmpty || share >= 1.0) return const {};
  final counted = await termDocumentCountsOf(store, terms, workspaceId);
  if (counted.total < minFacts) return const {};
  return {
    for (final t in terms)
      if ((counted.counts[t] ?? 0) / counted.total >= share) t,
  };
}

/// [commonTermsOf] over several stores read as one scope (a workspace with
/// the workspaces shared into it): the counts and the totals are summed, so
/// a word is common when it is common across the whole scope.
Future<Set<String>> commonTermsAcross(
  Iterable<({FactStoragePort facts, String workspaceId})> scopes,
  Set<String> terms, {
  required double share,
  required int minFacts,
}) async {
  if (terms.isEmpty || share >= 1.0) return const {};
  final counts = <String, int>{};
  var total = 0;
  for (final scope in scopes) {
    final counted =
        await termDocumentCountsOf(scope.facts, terms, scope.workspaceId);
    total += counted.total;
    for (final e in counted.counts.entries) {
      counts[e.key] = (counts[e.key] ?? 0) + e.value;
    }
  }
  if (total < minFacts) return const {};
  return {
    for (final t in terms)
      if ((counts[t] ?? 0) / total >= share) t,
  };
}

/// In how many of the workspace's facts each of [terms] occurs, and how many
/// facts there are (see [commonTermsOf] for the source of the count).
Future<({Map<String, int> counts, int total})> termDocumentCountsOf(
  FactStoragePort store,
  Set<String> terms,
  String workspaceId,
) async {
  if (store is FactTermFrequency) {
    final counted = await (store as FactTermFrequency)
        .termDocumentCounts(terms, workspaceId: workspaceId);
    if (counted != null) return counted;
  }
  final all = await store
      .queryFacts(FactQuery(workspaceId: workspaceId, includeRetracted: true));
  final counts = <String, int>{};
  for (final f in all) {
    final factTerms = TextTerms.of(factSearchText(f));
    for (final t in terms) {
      if (factTerms.contains(t)) counts[t] = (counts[t] ?? 0) + 1;
    }
  }
  return (counts: counts, total: all.length);
}
