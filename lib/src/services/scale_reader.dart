/// Reading qualitative words into values (DDD 24 §3).
library;

import 'package:mcp_bundle/mcp_bundle.dart' as bundle;

import '../domain/entities/scale.dart';
import 'text_terms.dart';

/// Finds the words of the host's scales in a text and gives the value range
/// each names. Deterministic; nothing here depends on which model wrote the
/// text.
abstract final class ScaleReader {
  /// One value per dimension named in [text] by a band word of [scales]: the
  /// band's range, unit, `scaleId` and `label`. An alphabetic word matches as
  /// a whole term of the text, a CJK word anywhere in it, a phrase (`sky
  /// blue`) as the phrase. When several bands of one dimension match, the
  /// narrowest range wins. With [language] only that language's words (and
  /// `*`) are looked for.
  static Map<String, MeasuredValue> read(String text, Iterable<Scale> scales,
      {String? language}) {
    final lower = text.toLowerCase();
    final terms = TextTerms.of(text);
    final out = <String, MeasuredValue>{};
    for (final scale in scales) {
      for (final band in scale.bands) {
        if (!band.wordsIn(language).any((w) => hasWord(lower, terms, w))) {
          continue;
        }
        final seen = out[scale.dimension];
        if (seen != null && seen.max - seen.min <= band.span) continue;
        out[scale.dimension] = MeasuredValue(
          dimension: scale.dimension,
          unit: scale.unit,
          min: band.min,
          max: band.max,
          scaleId: scale.scaleId,
          label: band.label,
        );
      }
    }
    return out;
  }

  /// What [read] finds in [text], as the JSON an evidence fragment's
  /// `values` and a fact's `payload['values']` hold.
  static Map<String, Map<String, dynamic>> valuesJson(
          String text, Iterable<Scale> scales,
          {String? language}) =>
      {
        for (final e in read(text, scales, language: language).entries)
          e.key: e.value.toJson(),
      };

  /// [fragment] with the values its words name on [scales] (none added
  /// when they name none).
  static bundle.EvidenceFragment withValues(
      bundle.EvidenceFragment fragment, Iterable<Scale> scales,
      {Map<String, Map<String, dynamic>> chosen = const {}}) {
    final read = valuesJson(fragment.text, scales);
    final values = {...chosen, ...read};
    if (values.isEmpty) return fragment;
    return bundle.EvidenceFragment(
      text: fragment.text,
      type: fragment.type,
      confidence: fragment.confidence,
      sourceOffset: fragment.sourceOffset,
      sourceLength: fragment.sourceLength,
      verbatim: fragment.verbatim,
      emphasis: fragment.emphasis,
      entityHints: fragment.entityHints,
      values: values,
    );
  }

  /// Whether [lowerText] (lower-cased, with its [terms]) states [word]: a
  /// phrase (`sky blue`, `sky-blue`) or a CJK word anywhere in the text, an
  /// alphabetic word as a whole term.
  static bool hasWord(String lowerText, Set<String> terms, String word) {
    final w = word.toLowerCase().trim();
    if (w.isEmpty) return false;
    if (_joined.hasMatch(w) || TextTerms.isCjk(w.runes.first)) {
      return lowerText.contains(w);
    }
    return terms.contains(w);
  }

  // A word with a space or a mark in it (a phrase, a hyphenated word).
  static final RegExp _joined = RegExp(r'[^\p{L}\p{N}]', unicode: true);
}
