// Scales (DDD 24): the format, reading words into value ranges, speaking
// values as words, and where scales come from.
import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:test/test.dart';

void main() {
  final t0 = DateTime.utc(2026, 11, 1);
  // Hue in degrees: a layperson's bands (level 0) and a painter's (level 1).
  const hue =
      Scale(scaleId: 'color.hue', dimension: 'color', unit: 'deg', bands: [
    ScaleBand(label: 'blue', min: 180, max: 250, words: {
      'ko': ['파란', '파랑', '푸른', '푸르'],
      'ja': ['青'],
      'zh': ['蓝'],
    }),
    ScaleBand(label: 'red', min: 345, max: 360, words: {
      'ko': ['빨간']
    }),
    ScaleBand(label: 'red', min: 0, max: 15, words: {
      'ko': ['빨간']
    }),
    ScaleBand(label: 'sky blue', min: 190, max: 205, level: 1, words: {
      'en': ['skyblue', 'sky-blue'],
      'ko': ['하늘색']
    }),
    ScaleBand(label: 'cerulean', min: 195, max: 200, level: 2, words: {
      'ko': ['세룰리안']
    }),
    ScaleBand(label: 'cobalt', min: 215, max: 225, level: 2),
  ]);
  const severity =
      Scale(scaleId: 'severity', dimension: 'severity', unit: 'level', bands: [
    ScaleBand(label: 'minor', min: 1, max: 2, words: {
      '*': ['minor']
    }),
    ScaleBand(label: 'severe', min: 4, max: 5, words: {
      'ko': ['심각']
    }),
  ]);

  Fact fact(String id, String summary, Map<String, dynamic> payload,
          {String type = 'note'}) =>
      Fact(
          factId: id,
          workspaceId: 'w',
          factType: type,
          summary: summary,
          payload: payload,
          occurredAt: t0,
          candidateId: 'c',
          entityRefs: const [],
          evidenceRefs: const [],
          status: FactStatus.confirmed,
          createdAt: t0);

  group('format', () {
    test('a scale round-trips through JSON', () {
      final back = Scale.fromJson(hue.toJson());
      expect(back.scaleId, 'color.hue');
      expect(back.bands.length, hue.bands.length);
      expect(back.bands[3].level, 1);
      expect(back.bands[0].words['ko'], ['파란', '파랑', '푸른', '푸르']);
      expect(back.bands[0].wordsIn('ko'), ['파란', '파랑', '푸른', '푸르']);
      expect(back.bands[0].wordsIn('en'), ['blue']);
      expect(back.bands[0].wordsIn(null), contains('青'));
      expect(severity.bands[0].wordsIn('ja'), ['minor']);
    });

    test('measured values: points, ranges, agreement and difference', () {
      final point = MeasuredValue(dimension: 'color', unit: 'deg', value: 197);
      final sky =
          MeasuredValue(dimension: 'color', unit: 'deg', min: 190, max: 205);
      final red =
          MeasuredValue(dimension: 'color', unit: 'deg', min: 0, max: 15);
      final other = MeasuredValue(dimension: 'color', unit: 'rgb', value: 197);
      expect(point.min, 197);
      expect(point.max, 197);
      expect(sky.overlaps(point), isTrue);
      expect(sky.differs(red), isTrue);
      expect(sky.overlaps(other), isFalse);
      expect(sky.differs(other), isFalse);
      expect(point.toString(), '197.0 deg');
      expect(sky.toString(), '190.0..205.0 deg');
      expect(
          MeasuredValue.fromJson(
                  'color', {'value': 197, 'unit': 'deg', 'label': 'sky blue'})
              .toString(),
          'sky blue');
      expect(() => MeasuredValue.fromJson('color', {'unit': 'deg'}),
          throwsArgumentError);
      expect(MeasuredValue.fromJson('color', {'min': 1, 'max': 2}).toJson(),
          {'min': 1.0, 'max': 2.0, 'unit': ''});
      final bare = MeasuredValue(
          dimension: 'color', unit: '', value: 197, scaleId: 'color.hue');
      expect(bare.withScale(hue).unit, 'deg');
      expect(point.withScale(hue).unit, 'deg');
    });

    test('a fact\'s values are read from its payload', () {
      final f = fact('f', 'a coat', {
        'values': {
          'color': {'value': 197, 'unit': 'deg', 'scaleId': 'color.hue'},
          'severity': {'min': 4, 'max': 5, 'unit': 'level'},
          'broken': {'unit': 'deg'},
          'text': 'not a value',
        }
      });
      final v = factValuesOf(f);
      expect(v.keys, ['color', 'severity']);
      expect(v['color']!.value, 197);
      expect(v['severity']!.min, 4);
      expect(factValuesOf(fact('g', 'none', const {})), isEmpty);
      expect(factValuesOf(fact('h', 'none', {'values': 3})), isEmpty);
    });
  });

  group('reader', () {
    test('words of any language become the band\'s range; finest wins', () {
      final en =
          ScaleReader.read('A sky-blue coat, severity minor.', [hue, severity]);
      expect(en['color']!.label, 'sky blue');
      expect(en['color']!.min, 190);
      expect(en['color']!.unit, 'deg');
      expect(en['severity']!.label, 'minor');
      final ko = ScaleReader.read('푸르끼리한 외투', [hue]);
      expect(ko['color']!.label, 'blue');
      final fine = ScaleReader.read('a blue coat, cerulean really', [hue]);
      expect(fine['color']!.label, 'cerulean');
      expect(ScaleReader.read('nothing here', [hue]), isEmpty);
      // Only the given language's words are looked for.
      expect(ScaleReader.read('a blue coat', [hue], language: 'ko'), isEmpty);
      expect(ScaleReader.read('파란 외투', [hue], language: 'ko')['color']!.label,
          'blue');
      expect(
          ScaleReader.read('minor issue', [severity],
              language: 'ko')['severity'],
          isNotNull);
      expect(ScaleReader.hasWord('x', {}, ' '), isFalse);
    });
  });

  group('expression', () {
    test('a value is spoken at the reader\'s resolution and language', () {
      final v = MeasuredValue(dimension: 'color', unit: 'deg', value: 197);
      expect(ScaleExpression.describe(v, hue), 'cerulean');
      expect(ScaleExpression.describe(v, hue, maxLevel: 1), 'skyblue');
      expect(
          ScaleExpression.describe(v, hue, maxLevel: 1, language: 'ko'), '하늘색');
      expect(
          ScaleExpression.describe(v, hue, maxLevel: 0, language: 'ja'), '青');
      expect(ScaleExpression.describe(v, hue, maxLevel: 0, language: 'fr'),
          'blue');
      final cobalt = MeasuredValue(dimension: 'color', unit: 'deg', value: 220);
      expect(ScaleExpression.describe(cobalt, hue), 'cobalt');
      final far = MeasuredValue(dimension: 'color', unit: 'deg', value: 100);
      expect(ScaleExpression.describe(far, hue), isNull);
      // A range is spoken by the band it overlaps most.
      final range =
          MeasuredValue(dimension: 'color', unit: 'deg', min: 185, max: 212);
      expect(ScaleExpression.describe(range, hue, maxLevel: 1), 'skyblue');
      final wide =
          MeasuredValue(dimension: 'color', unit: 'deg', min: 180, max: 250);
      expect(ScaleExpression.describe(wide, hue, maxLevel: 0), 'blue');
      // Two bands of one level: the larger overlap speaks.
      final mostlyBlue =
          MeasuredValue(dimension: 'color', unit: 'deg', min: 240, max: 350);
      expect(ScaleExpression.describe(mostlyBlue, hue, maxLevel: 0), 'blue');
      final mostlyRed =
          MeasuredValue(dimension: 'color', unit: 'deg', min: 248, max: 352);
      expect(ScaleExpression.describe(mostlyRed, hue, maxLevel: 0), 'red');
    });

    test('the labels view speaks each fact\'s values', () {
      final view =
          scaleLabelsView([hue, severity], language: 'ko', maxLevel: 1);
      final facts = [
        fact('coat', 'a coat', {
          'values': {
            'color': {'value': 197, 'scaleId': 'color.hue'},
            'severity': {'value': 4.5, 'unit': 'level'},
            'weight': {'value': 2, 'unit': 'kg'},
          }
        }),
        fact('rgb', 'another', {
          'values': {
            'color': {'value': 197, 'unit': 'rgb'},
          }
        }),
        fact('plain', 'no values', const {}),
      ];
      final out = view(facts, null)['values'] as Map;
      expect(out.keys, ['coat']);
      expect(out['coat']['color']['label'], '하늘색');
      expect(out['coat']['color']['scaleId'], 'color.hue');
      expect(out['coat']['severity']['label'], '심각');
      expect(out['coat'].containsKey('weight'), isFalse);
    });
  });

  group('ports', () {
    test('in-memory, fact-backed and composite ports merge by scaleId',
        () async {
      final store = InMemoryFactStorage();
      await store.saveFact(fact(
          's1',
          'the workspace knows teal',
          {
            'scaleId': 'color.hue',
            'dimension': 'color',
            'unit': 'deg',
            'bands': [
              {'label': 'teal', 'min': 170, 'max': 185, 'level': 1}
            ],
          },
          type: 'scale'));
      await store
          .saveFact(fact('s2', 'not a scale', {'scaleId': 'x'}, type: 'scale'));
      await store.saveFact(fact('s3', 'other type', hue.toJson()));
      final fromFacts = FactScalePort(store, 'w');
      expect((await fromFacts.scales()).single.bands.single.label, 'teal');
      expect((await fromFacts.scale('color.hue'))!.dimension, 'color');
      expect(await fromFacts.scale('none'), isNull);

      final skill = InMemoryScales([hue, severity]);
      expect((await skill.scales()).length, 2);
      expect((await skill.scale('severity'))!.unit, 'level');

      final both = CompositeScalePort([skill, fromFacts]);
      final merged = await both.scale('color.hue');
      expect(merged!.bands.map((b) => b.label), contains('teal'));
      expect(merged.bands.length, hue.bands.length + 1);
      expect((await both.scales()).length, 2);
      expect(await both.scale('none'), isNull);
      expect(
          ScaleReader.read('a teal coat', await both.scales())['color']!.label,
          'teal');
    });
  });
}
