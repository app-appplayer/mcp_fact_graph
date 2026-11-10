/// The evidence ports read the host's scales while extracting (DDD 24
/// §2.4): the engine's reader first; the model may only choose one band
/// label of a dimension the reader found nothing for.
library;

import 'package:mcp_bundle/mcp_bundle.dart' as bundle;
import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:test/test.dart';

class _Llm implements bundle.LlmPort {
  _Llm(this.reply, {this.failWith});

  final String reply;
  final Object? failWith;
  bundle.LlmRequest? last;

  @override
  bundle.LlmCapabilities get capabilities =>
      const bundle.LlmCapabilities.minimal();

  @override
  Future<bool> isAvailable() async => true;

  @override
  bool hasCapability(String capability) => capability == 'completion';

  @override
  Future<bundle.LlmResponse> complete(bundle.LlmRequest request) async {
    last = request;
    if (failWith != null) throw failWith!;
    return bundle.LlmResponse(content: reply);
  }

  @override
  Stream<bundle.LlmChunk> completeStream(bundle.LlmRequest request) =>
      throw UnsupportedError('not used');

  @override
  Future<List<double>> embed(String text) => throw UnsupportedError('x');

  @override
  Future<List<List<double>>> embedBatch(List<String> texts) =>
      throw UnsupportedError('x');

  @override
  Future<double> similarity(String text1, String text2) =>
      throw UnsupportedError('x');

  @override
  Future<bundle.LlmResponse> completeWithTools(
    bundle.LlmRequest request,
    List<bundle.LlmTool> tools,
  ) =>
      throw UnsupportedError('x');

  @override
  Future<bundle.LlmResponse> completeWithContext(
    bundle.LlmRequest request,
    dynamic context,
  ) =>
      throw UnsupportedError('x');
}

class _Plain implements bundle.EvidencePort {
  @override
  Future<List<bundle.EvidenceFragment>> extractFragments(
          String content, String mimeType) async =>
      [
        bundle.EvidenceFragment(text: content, type: 'fact', confidence: 0.5),
      ];

  @override
  Future<double> computeConfidence(String fragment) async => 0.5;

  @override
  Future<String> classifyFragment(String fragment) async => 'fact';
}

void main() {
  const hue =
      Scale(scaleId: 'color.hue', dimension: 'color', unit: 'deg', bands: [
    ScaleBand(label: 'blue', min: 180, max: 250),
    ScaleBand(label: 'sky blue', min: 190, max: 205, level: 1),
    ScaleBand(label: 'red', min: 345, max: 360),
  ]);
  const severity =
      Scale(scaleId: 'severity', dimension: 'severity', unit: 'level', bands: [
    ScaleBand(label: 'minor', min: 1, max: 1),
    ScaleBand(label: 'serious', min: 3, max: 3),
  ]);
  final scales = [hue.toJson(), severity.toJson()];

  test('the heuristic port reads values with the engine only', () async {
    final out = await EvidencePortAdapter().extractFragmentsOnScales(
        'The stain is sky blue. The leak is serious. Nothing else.',
        'text/plain',
        scales);
    expect(out.map((f) => f.values.keys.toList()), [
      ['color'],
      ['severity'],
      <String>[],
    ]);
    expect(out[0].values['color']!['label'], 'sky blue');
    expect(out[0].values['color']!['min'], 190.0);
    expect(out[1].values['severity']!['scaleId'], 'severity');
    expect(ScaleReader.valuesJson('nothing', [hue]), isEmpty);
  });

  test('the model may choose a listed label for words the engine cannot read',
      () async {
    final llm = _Llm('''[
      {"text":"The stain is the colour of a summer sky","verbatim":true,
       "kind":"fact","confidence":0.9,"values":{"color":"sky blue"}},
      {"text":"The leak is serious","verbatim":true,"kind":"fact",
       "confidence":0.9,"values":{"severity":"minor"}},
      {"text":"The paint looks like dusk","verbatim":false,"kind":"fact",
       "confidence":0.5,"values":{"color":"violet","mood":"calm","size":3}},
      {"text":"Plain note","verbatim":false,"kind":"fact","confidence":0.5,
       "values":"none"}
    ]''');
    final out = await LlmEvidencePort(llm: llm).extractFragmentsOnScales(
        'The stain is the colour of a summer sky. The leak is serious.',
        'text/plain',
        scales);
    // The scales are listed to the model as its only answers.
    expect(
        llm.last!.systemPrompt, contains('color (deg): blue, sky blue, red'));
    expect(
        llm.last!.systemPrompt, contains('severity (level): minor, serious'));
    // A chosen label becomes the band's range, marked as the model's.
    expect(out[0].values['color'], {
      'min': 190.0,
      'max': 205.0,
      'unit': 'deg',
      'scaleId': 'color.hue',
      'label': 'sky blue',
      'chosenBy': 'model',
    });
    // The engine read `serious`: the model's `minor` is not taken.
    expect(out[1].values['severity']!['label'], 'serious');
    expect(out[1].values['severity']!.containsKey('chosenBy'), isFalse);
    // A label not on the scale, an unknown dimension, a non-label: dropped.
    expect(out[2].values, isEmpty);
    expect(out[3].values, isEmpty);
  });

  test('without scales the model is not told of any', () async {
    final llm = _Llm('[{"text":"x is sky blue","verbatim":false,'
        '"kind":"fact","confidence":0.5}]');
    final out =
        await LlmEvidencePort(llm: llm).extractFragments('x', 'text/plain');
    expect(llm.last!.systemPrompt, isNot(contains('values (object')));
    expect(out.single.values, isEmpty);
  });

  test('the fallback reads values too', () async {
    final failing = _Llm('', failWith: StateError('down'));
    final viaAware = await LlmEvidencePort(llm: failing)
        .extractFragmentsOnScales('The leak is serious.', 'text/plain', scales);
    expect(viaAware.single.values['severity']!['label'], 'serious');
    final viaPlain = await LlmEvidencePort(llm: failing, fallback: _Plain())
        .extractFragmentsOnScales('The leak is minor', 'text/plain', scales);
    expect(viaPlain.single.values['severity']!['label'], 'minor');
    final noScales = await LlmEvidencePort(llm: failing, fallback: _Plain())
        .extractFragmentsOnScales('The leak is minor', 'text/plain', const []);
    expect(noScales.single.values, isEmpty);
  });
}
