/// CandidateMatcher - how alike two candidates are (FR-GRAPH-001).
///
/// The engine finds look-alike candidates through this contract and leaves the
/// decision to merge to the caller; a host with a better judgement (an
/// embedding model, a domain rule) supplies its own matcher.
library;

import '../domain/entities/candidate.dart';
import 'text_terms.dart';

/// Judges the similarity of two candidates of the same object type.
abstract interface class CandidateMatcher {
  /// 0.0 (unrelated) .. 1.0 (the same).
  double similarity(Candidate a, Candidate b);
}

/// The matcher that ships: the text of a candidate's fields, compared by the
/// terms of [TextTerms] (so Korean, Japanese and Chinese work like English),
/// as the Dice coefficient of the two term sets.
///
/// Two candidates whose numbers differ are never alike, whatever else they
/// share: `14` and `15` are different facts, and a wrong merge hides a
/// contradiction where a missed merge only costs a second look.
class LexicalCandidateMatcher implements CandidateMatcher {
  const LexicalCandidateMatcher();

  @override
  double similarity(Candidate a, Candidate b) {
    final textA = _textOf(a);
    final textB = _textOf(b);
    if (textA.isEmpty || textB.isEmpty) return 0;
    if (_numbers(textA) != _numbers(textB)) return 0;
    final termsA = TextTerms.of(textA);
    final termsB = TextTerms.of(textB);
    if (termsA.isEmpty || termsB.isEmpty) return 0;
    final shared = termsA.intersection(termsB).length;
    return 2 * shared / (termsA.length + termsB.length);
  }

  /// The candidate's string and numeric field values, in field-name order.
  static String _textOf(Candidate c) {
    final keys = c.fields.keys.toList()..sort();
    final parts = <String>[];
    for (final key in keys) {
      final value = c.fields[key]!.value;
      if (value is String || value is num) parts.add(value.toString());
    }
    return parts.join(' ').trim();
  }

  static String _numbers(String text) =>
      RegExp(r'\d+').allMatches(text).map((m) => m.group(0)).join(',');
}
