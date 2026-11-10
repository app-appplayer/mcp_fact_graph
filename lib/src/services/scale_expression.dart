/// Speaking values as words (DDD 24 §4).
library;

import '../domain/entities/fact.dart';
import '../domain/entities/scale.dart';
import 'view_computers.dart';

/// Gives the word for a value in a reader's resolution. The stored value
/// never changes; the word follows the reader.
abstract final class ScaleExpression {
  /// The word of [scale] for [value] in [language]: the finest band of level
  /// at most [maxLevel] (every level when null) that contains the point, or
  /// overlaps the range most; the band's label when the language has no
  /// word; null when no band reaches the value.
  static String? describe(MeasuredValue value, Scale scale,
      {String language = 'en', int? maxLevel}) {
    final band = bandOf(value, scale, maxLevel: maxLevel);
    if (band == null) return null;
    final words = band.words[language] ?? band.words['*'];
    return words != null && words.isNotEmpty ? words.first : band.label;
  }

  /// The band of [scale] that speaks for [value] (see [describe]).
  static ScaleBand? bandOf(MeasuredValue value, Scale scale, {int? maxLevel}) {
    ScaleBand? best;
    var bestOverlap = -1.0;
    for (final b in scale.bands) {
      if (maxLevel != null && b.level > maxLevel) continue;
      final lo = value.min > b.min ? value.min : b.min;
      final hi = value.max < b.max ? value.max : b.max;
      if (lo > hi) continue;
      // A point inside a band overlaps it fully; prefer the finer band, then
      // the larger overlap.
      final overlap = value.value != null
          ? 1.0
          : (hi - lo) / (value.max - value.min).clamp(1e-9, double.infinity);
      if (best == null ||
          b.level > best.level ||
          (b.level == best.level && overlap > bestOverlap)) {
        best = b;
        bestOverlap = overlap;
      }
    }
    return best;
  }
}

/// A view computer a host registers under a view type: for each fact with
/// `values`, the word of every dimension that has a scale in [scales], in
/// [language] at resolution [maxLevel]. The result is
/// `{'values': {factId: {dimension: {'label': word, 'value': ...}}}}`.
ViewComputer scaleLabelsView(Iterable<Scale> scales,
    {String language = 'en', int? maxLevel}) {
  final byDimension = <String, List<Scale>>{};
  for (final s in scales) {
    byDimension.putIfAbsent(s.dimension, () => []).add(s);
  }
  return (List<Fact> facts, String? scope) {
    final out = <String, Map<String, dynamic>>{};
    for (final f in facts) {
      for (final e in factValuesOf(f).entries) {
        for (final scale in byDimension[e.key] ?? const <Scale>[]) {
          final v = e.value.withScale(scale);
          if (v.unit != scale.unit) continue;
          final word = ScaleExpression.describe(v, scale,
              language: language, maxLevel: maxLevel);
          if (word == null) continue;
          (out[f.factId] ??= {})[e.key] = {
            'label': word,
            'scaleId': scale.scaleId,
            ...v.toJson(),
          };
          break;
        }
      }
    }
    return {'values': out};
  };
}
