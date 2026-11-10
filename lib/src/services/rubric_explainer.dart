/// Explaining a rubric in words (`rubric.explain`): what is measured, how much
/// each part counts, and what the scores mean. Built from the rubric alone, so
/// the same rubric always reads the same; no model is involved.
library;

import '../domain/entities/evaluation_run.dart';
import '../domain/entities/rubric.dart';

/// A plain-text explanation of [r]: its dimensions with weights and score
/// levels, and its thresholds.
String explainRubric(Rubric r) {
  final b = StringBuffer()
    ..writeln('${r.name} (version ${r.version})')
    ..writeln(r.description);
  if (r.dimensions.isEmpty) {
    b.writeln('\nThis rubric has no dimensions, so it scores nothing.');
  } else {
    final equal = r.weights.isEmpty;
    b.writeln('\nIt scores ${r.dimensions.length} '
        '${r.dimensions.length == 1 ? 'dimension' : 'dimensions'}'
        '${equal ? ', all counting equally' : ''}:');
    for (final d in r.dimensions) {
      final w =
          equal ? 1 / r.dimensions.length : (r.weights[d.dimensionId] ?? 0.0);
      b.writeln(
          '- ${d.name} (${(w * 100).toStringAsFixed(0)}%): ${d.description}'
          '${d.measurementMethod.isEmpty ? '' : ' Measured by ${d.measurementMethod}.'}');
      final levels = [...d.levels]
        ..sort((a, b) => b.minScore.compareTo(a.minScore));
      for (final l in levels) {
        b.writeln('    ${l.minScore}-${l.maxScore}: ${l.label}'
            '${l.description.isEmpty ? '' : ' - ${l.description}'}');
      }
    }
    b.writeln('\nThe total is the weighted mean of the dimension scores.');
  }
  if (r.thresholds.isNotEmpty) {
    final t =
        r.thresholds.entries.map((e) => '${e.key} at ${e.value}').join(', ');
    b.writeln('Thresholds: $t.');
  }
  return b.toString().trimRight();
}

// ---- structured explanation (`rubric.explain`) ----------------------------------

const _ko = {
  'overview': '이 루브릭은 {n}개 차원을 점수화하며 총점은 차원 점수의 가중 평균입니다.',
  'overviewNone': '이 루브릭에는 차원이 없어 점수를 매기지 않습니다.',
  'score': '총점 {s}점, 등급 {g}.',
  'dim': '{d}: {s}점',
  'unmeasured': '측정할 수 없었습니다',
};

String _t(String lang, String key, String en,
    [Map<String, Object?> vars = const {}]) {
  var out = lang == 'ko' ? (_ko[key] ?? en) : en;
  vars.forEach((k, v) => out = out.replaceAll('{$k}', '$v'));
  return out;
}

String _num(num v) =>
    v == v.roundToDouble() ? v.toInt().toString() : v.toStringAsFixed(2);

/// What a rubric measures, as the specification's `explanation`: an overview,
/// each dimension with its weight and how it is scored, and the thresholds.
/// [format] `summary` is short, `detailed` adds the score levels, `technical`
/// adds ids, measurement methods and types. [language] is `en` or `ko`.
Map<String, dynamic> explainRubricStructured(Rubric r,
    {String format = 'summary', String language = 'en'}) {
  final equal = r.weights.isEmpty;
  final dims = [
    for (final d in r.dimensions)
      {
        'name': d.name,
        'weight':
            equal ? 1 / r.dimensions.length : (r.weights[d.dimensionId] ?? 0.0),
        'scoringCriteria': [
          d.description,
          if (format != 'summary' && d.levels.isNotEmpty)
            (d.levels.toList()
                  ..sort((a, b) => b.minScore.compareTo(a.minScore)))
                .map(
                    (l) => '${_num(l.minScore)}-${_num(l.maxScore)} ${l.label}')
                .join(', '),
          if (format == 'technical')
            '[${d.dimensionId}] ${d.measurementType.name} via ${d.measurementMethod}',
        ].where((x) => x.isNotEmpty).join(' | '),
      },
  ];
  final pass = r.thresholds['pass'] ?? 70;
  final excellent = r.thresholds['excellent'] ?? 90;
  return {
    'overview': r.dimensions.isEmpty
        ? _t(language, 'overviewNone',
            'This rubric has no dimensions, so it scores nothing.')
        : '${r.name}${format == 'technical' ? ' v${r.version}' : ''}: ${_t(language, 'overview', 'It scores {n} dimensions; the total is the weighted mean of the dimension scores.', {
                'n': r.dimensions.length
              })}'
            '${format == 'summary' ? '' : ' ${r.description}'}',
    'dimensions': dims,
    'thresholds': {
      'pass': '>= $pass',
      'excellent': '>= $excellent',
      'fail': '< $pass',
    },
  };
}

/// Why an evaluation scored what it did: the total, each dimension and the
/// findings.
Map<String, dynamic> explainEvaluation(Rubric r, EvaluationRun run,
    {String format = 'summary', String language = 'en'}) {
  final names = {for (final d in r.dimensions) d.dimensionId: d.name};
  return {
    'score': run.output.totalScore,
    'scoreExplanation': _t(language, 'score', 'Total {s}, grade {g}.',
        {'s': _num(run.output.totalScore), 'g': run.output.grade}),
    'dimensionScores': [
      for (final e in run.output.dimensionScores.entries)
        {
          'dimension': names[e.key] ?? e.key,
          'score': e.value,
          'explanation': _t(language, 'dim', '{d} scored {s}',
              {'d': names[e.key] ?? e.key, 's': _num(e.value)}),
        },
    ],
    'findings': [for (final f in run.output.findings) f.description],
  };
}
