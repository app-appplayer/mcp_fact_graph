/// Scales: qualitative words as value ranges (DDD 24).
///
/// A word such as "sky blue" or "severe" names a range on a dimension. A
/// scale says which words name which ranges, so the word can be compared in
/// value space and a value can be spoken in a reader's words. The package
/// ships the format and no scale of its own: scales are the host's knowledge.
library;

import 'fact.dart';

/// A named range of a scale.
class ScaleBand {
  const ScaleBand({
    required this.label,
    required this.min,
    required this.max,
    this.words = const {},
    this.level = 0,
  });

  /// The band's canonical name (`sky blue`); it counts as an English word.
  final String label;

  /// The words that name the band, by language code (`en`, `ko`, `ja`, `zh`;
  /// `*` for any language).
  final Map<String, List<String>> words;

  /// The closed range, in the scale's unit.
  final double min, max;

  /// Resolution: `0` is the coarsest ("blue"), higher is finer ("cerulean").
  final int level;

  /// The words of [language] (`*` words always); every word without one.
  Iterable<String> wordsIn(String? language) sync* {
    if (language == null || language == 'en') yield label;
    for (final e in words.entries) {
      if (language == null || e.key == language || e.key == '*') {
        yield* e.value;
      }
    }
  }

  double get span => max - min;

  factory ScaleBand.fromJson(Map<String, dynamic> json) => ScaleBand(
        label: json['label'] as String,
        min: (json['min'] as num).toDouble(),
        max: (json['max'] as num).toDouble(),
        level: (json['level'] as num?)?.toInt() ?? 0,
        words: {
          for (final e in (json['words'] as Map? ?? const {}).entries)
            '${e.key}': [for (final w in e.value as List) '$w'],
        },
      );

  Map<String, dynamic> toJson() => {
        'label': label,
        'min': min,
        'max': max,
        if (level != 0) 'level': level,
        if (words.isNotEmpty) 'words': words,
      };
}

/// The words of one dimension and the ranges they name.
class Scale {
  const Scale({
    required this.scaleId,
    required this.dimension,
    required this.unit,
    this.bands = const [],
  });

  /// The scale's name (`color.hue`, `severity`).
  final String scaleId;

  /// What is measured; the key of a fact's `values` entry.
  final String dimension;

  /// The unit of every value on the scale. Values are compared in one unit
  /// only; no conversion is attempted.
  final String unit;

  final List<ScaleBand> bands;

  /// This scale with [more] bands added.
  Scale withBands(Iterable<ScaleBand> more) => Scale(
      scaleId: scaleId,
      dimension: dimension,
      unit: unit,
      bands: [...bands, ...more]);

  factory Scale.fromJson(Map<String, dynamic> json) => Scale(
        scaleId: json['scaleId'] as String,
        dimension: json['dimension'] as String,
        unit: json['unit'] as String? ?? '',
        bands: [
          for (final b in json['bands'] as List? ?? const [])
            ScaleBand.fromJson(Map<String, dynamic>.from(b as Map)),
        ],
      );

  Map<String, dynamic> toJson() => {
        'scaleId': scaleId,
        'dimension': dimension,
        'unit': unit,
        'bands': [for (final b in bands) b.toJson()],
      };
}

/// A value on a dimension: a point ([value]) or a range ([min]..[max]) in a
/// [unit], and, when it was read through a scale, the [scaleId] and [label]
/// it came from.
class MeasuredValue {
  MeasuredValue({
    required this.dimension,
    required this.unit,
    double? value,
    double? min,
    double? max,
    this.scaleId,
    this.label,
  })  : value = value,
        min = min ?? value ?? max!,
        max = max ?? value ?? min!;

  final String dimension;
  final String unit;

  /// The point, when the value is exact.
  final double? value;

  /// The range; a point has `min == max == value`.
  final double min, max;
  final String? scaleId;
  final String? label;

  /// Whether the two are in one unit (and so can agree or differ).
  bool comparable(MeasuredValue other) =>
      dimension == other.dimension && unit == other.unit;

  /// Whether the two are comparable and their ranges intersect: a coarse
  /// word that contains an exact point agrees with it.
  bool overlaps(MeasuredValue other) =>
      comparable(other) && min <= other.max && other.min <= max;

  /// Whether the two are comparable and their ranges are disjoint.
  bool differs(MeasuredValue other) => comparable(other) && !overlaps(other);

  /// This value with the unit of [scale] when it names none of its own.
  MeasuredValue withScale(Scale scale) => unit.isNotEmpty
      ? this
      : MeasuredValue(
          dimension: dimension,
          unit: scale.unit,
          value: value,
          min: min,
          max: max,
          scaleId: scaleId ?? scale.scaleId,
          label: label);

  /// The value of [dimension] from one `values` entry of a fact's payload.
  factory MeasuredValue.fromJson(String dimension, Map<String, dynamic> json) {
    final v = (json['value'] as num?)?.toDouble();
    final lo = (json['min'] as num?)?.toDouble();
    final hi = (json['max'] as num?)?.toDouble();
    if (v == null && lo == null && hi == null) {
      throw ArgumentError.value(json, 'json', 'a value or a range is needed');
    }
    return MeasuredValue(
      dimension: dimension,
      unit: json['unit'] as String? ?? '',
      value: v,
      min: lo,
      max: hi,
      scaleId: json['scaleId'] as String?,
      label: json['label'] as String?,
    );
  }

  Map<String, dynamic> toJson() => {
        if (value != null) 'value': value,
        if (value == null) ...{'min': min, 'max': max},
        'unit': unit,
        if (scaleId != null) 'scaleId': scaleId,
        if (label != null) 'label': label,
      };

  @override
  String toString() =>
      label ?? (value != null ? '$value $unit' : '$min..$max $unit').trim();
}

/// The measured values a fact carries in its payload under `values`, by
/// dimension (DDD 24 §2.4). Entries that are not value maps are skipped.
Map<String, MeasuredValue> factValuesOf(Fact fact) {
  final raw = fact.payload['values'];
  if (raw is! Map) return const {};
  final out = <String, MeasuredValue>{};
  for (final e in raw.entries) {
    final v = e.value;
    if (v is! Map) continue;
    final json = Map<String, dynamic>.from(v);
    if (json['value'] is! num && json['min'] is! num && json['max'] is! num) {
      continue;
    }
    out['${e.key}'] = MeasuredValue.fromJson('${e.key}', json);
  }
  return out;
}
