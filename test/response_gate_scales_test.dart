// The response gate in value space (DDD 24 §6, DDD 21 §2 item 3): a claim's
// qualitative words are read through the host's scales and set against the
// fact's values; without a scales port nothing changes.
import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:test/test.dart';

void main() {
  final t0 = DateTime.utc(2026, 11, 1);
  const hue =
      Scale(scaleId: 'color.hue', dimension: 'color', unit: 'deg', bands: [
    ScaleBand(label: 'blue', min: 180, max: 250, words: {
      'ko': ['파란', '푸른', '푸르']
    }),
    ScaleBand(label: 'crimson', min: 340, max: 355, words: {
      'ko': ['진홍']
    }),
    ScaleBand(label: 'sky blue', min: 190, max: 205, level: 1, words: {
      'ko': ['하늘색']
    }),
  ]);
  late InMemoryStorageContainer c;

  Fact fact(String id, String summary,
          {Map<String, dynamic> payload = const {}}) =>
      Fact(
          factId: id,
          workspaceId: 'w',
          factType: 'note',
          summary: summary,
          payload: payload,
          occurredAt: t0,
          candidateId: 'c',
          entityRefs: const [],
          evidenceRefs: const [],
          status: FactStatus.confirmed,
          createdAt: t0);

  ResponseValidationService gate({ScalePort? scales, String? language}) =>
      ResponseValidationService(
          facts: c.facts,
          context: c.context,
          policy: const ResponsePolicy.multilingual(),
          scales: scales,
          language: language,
          clock: () => t0.add(const Duration(days: 1)));

  Future<VerifiableClaim> claimOf(String text,
          {ScalePort? scales, String? language}) async =>
      (await gate(scales: scales, language: language)
              .validate(workspaceId: 'w', responseText: text))
          .extractedClaims
          .single;

  setUp(() async {
    c = InMemoryStorageContainer();
    // The coat's colour is stored as an exact hue beside the words.
    await c.facts.saveFact(
        fact('coat', 'Mina wore the new coat to the school play.', payload: {
      'values': {
        'color': {'value': 197, 'scaleId': 'color.hue'}
      }
    }));
    // A fact whose words name the band, with no value stored.
    await c.facts
        .saveFact(fact('wall', 'The meeting room wall was painted crimson.'));
  });

  test('without a scales port the words are only words', () async {
    final k = await claimOf('Mina wore the red coat to the school play.');
    // `red` is not on the scale and nothing is compared in value space; the
    // claim is supported by its words alone.
    expect(k.verificationStatus, ClaimStatus.supported);
    final k2 = await claimOf('Mina wore the crimson coat to the school play.');
    expect(k2.verificationStatus, ClaimStatus.supported);
    expect(k2.claimType, ClaimType.fact);
  });

  test('a coarse word that contains the exact value is the same fact',
      () async {
    final scales = InMemoryScales([hue]);
    final k = await claimOf('Mina wore the blue coat to the school play.',
        scales: scales);
    expect(k.verificationStatus, ClaimStatus.supported);
    expect(k.supportingEvidenceIds, ['coat']);
    expect(k.claimType, ClaimType.quantitative);
    final fine = await claimOf(
        'Mina wore the sky blue coat to the school play.',
        scales: scales);
    expect(fine.verificationStatus, ClaimStatus.supported);
    final ko = await claimOf('Mina wore the 하늘색 coat to the school play.',
        scales: scales);
    expect(ko.verificationStatus, ClaimStatus.supported);
  });

  test('a word whose range excludes the value contradicts', () async {
    final scales = InMemoryScales([hue]);
    final k = await claimOf('Mina wore the crimson coat to the school play.',
        scales: scales);
    expect(k.verificationStatus, ClaimStatus.conflicting);
    expect(k.contradictingEvidenceIds, ['coat']);
    final v = await gate(scales: scales).validate(
        workspaceId: 'w',
        responseText: 'Mina wore the crimson coat to the school play.');
    expect(v.issues.single.description, contains('color: crimson / 197.0 deg'));
    expect(v.result, ValidationResult.failed);
  });

  test('a fact\'s words are read through the scales too', () async {
    final scales = InMemoryScales([hue]);
    final k = await claimOf('The meeting room wall was painted blue.',
        scales: scales);
    expect(k.verificationStatus, ClaimStatus.conflicting);
    expect(k.contradictingEvidenceIds, ['wall']);
    final same = await claimOf('The meeting room wall was painted crimson.',
        scales: scales);
    expect(same.verificationStatus, ClaimStatus.supported);
  });

  test('different units and the language filter decide nothing', () async {
    await c.facts
        .saveFact(fact('rgb', 'The logo is blue on the new sign.', payload: {
      'values': {
        'color': {'value': 30, 'unit': 'rgb'}
      }
    }));
    final scales = InMemoryScales([hue]);
    // The claim's word (deg) against a value in rgb: not compared; the words
    // alone support the claim.
    final k =
        await claimOf('The logo is crimson on the new sign.', scales: scales);
    expect(k.verificationStatus, isNot(ClaimStatus.conflicting));
    // With the language set to Korean the English word is not read.
    final en = await claimOf('Mina wore the crimson coat to the school play.',
        scales: scales, language: 'ko');
    expect(en.verificationStatus, ClaimStatus.supported);
    final ko = await claimOf('Mina wore the 진홍 coat to the school play.',
        scales: scales, language: 'ko');
    expect(ko.verificationStatus, ClaimStatus.conflicting);
  });

  test('scales learned by the workspace join the skill\'s', () async {
    await c.facts.saveFact(Fact(
        factId: 'learned',
        workspaceId: 'w',
        factType: 'scale',
        summary: 'the workspace calls 195-200 teal-blue',
        payload: {
          'scaleId': 'color.hue',
          'dimension': 'color',
          'unit': 'deg',
          'bands': [
            {'label': 'teal-blue', 'min': 195, 'max': 200, 'level': 2}
          ],
        },
        occurredAt: t0,
        candidateId: 'c',
        status: FactStatus.confirmed,
        createdAt: t0));
    final scales = CompositeScalePort([
      InMemoryScales([hue]),
      FactScalePort(c.facts, 'w'),
    ]);
    final k = await claimOf('Mina wore the teal-blue coat to the school play.',
        scales: scales);
    expect(k.verificationStatus, ClaimStatus.supported);
    expect(k.supportingEvidenceIds, ['coat']);
  });

  test('the runtime hands the scales to its gate', () async {
    final rt = FactGraphRuntime.inMemory(
        responsePolicy: const ResponsePolicy.multilingual(),
        responseScales: InMemoryScales([hue]),
        responseLanguage: 'en');
    final gate = rt.responseValidationService!;
    expect(gate.scales, isNotNull);
    expect(gate.language, 'en');
    final plain = FactGraphRuntime.inMemory().responseValidationService!;
    expect(plain.scales, isNull);
    expect(plain.language, isNull);
  });

  test('a fact silent on the measure does not support it', () async {
    // Two facts of one room: one measures the colour, one the severity. A
    // claim of another colour shares the room number with both; the leak
    // says nothing about colour and must not support it, so the stain's
    // contradiction stands.
    const severity = Scale(
        scaleId: 'severity',
        dimension: 'severity',
        unit: 'level',
        bands: [
          ScaleBand(label: 'minor', min: 1, max: 1),
          ScaleBand(label: 'serious', min: 3, max: 3, words: {
            'en': ['major']
          }),
        ]);
    Future<void> room(String id, String text, Map<String, dynamic> values) =>
        c.facts.saveFact(fact(id, 'fact',
            payload: {'text': text, 'kind': 'fact', 'values': values}));
    await room('stain', 'The stain on the ceiling of room 204 is sky blue.', {
      'color': {'min': 190, 'max': 205, 'unit': 'deg', 'scaleId': 'color.hue'}
    });
    await room('leak', 'The leak in room 204 is serious.', {
      'severity': {'min': 3, 'max': 3, 'unit': 'level', 'scaleId': 'severity'}
    });
    final scales = InMemoryScales([hue, severity]);
    final red = await claimOf(
        'The stain on the ceiling of room 204 is crimson.',
        scales: scales);
    expect(red.verificationStatus, ClaimStatus.conflicting);
    expect(red.contradictingEvidenceIds, ['stain']);
    expect(red.supportingEvidenceIds, isEmpty);
    final minor =
        await claimOf('The leak in room 204 is minor.', scales: scales);
    expect(minor.verificationStatus, ClaimStatus.conflicting);
    expect(minor.contradictingEvidenceIds, ['leak']);
    final blue = await claimOf('The stain on the ceiling of room 204 is blue.',
        scales: scales);
    expect(blue.verificationStatus, ClaimStatus.supported);
    expect(blue.supportingEvidenceIds, ['stain']);
    final major =
        await claimOf('The leak in room 204 is major.', scales: scales);
    expect(major.supportingEvidenceIds, ['leak']);
  });

  test('a composed sentence needs a part that agrees on its measure', () async {
    final scales = InMemoryScales([hue]);
    await c.facts
        .saveFact(fact('dinner', 'Team dinner at Hanwoo House: 620,000 KRW.'));
    await c.facts
        .saveFact(fact('stand', 'Laptop stand from Office Depot: 48,000 KRW.'));
    // The numbers are covered by two parts, but neither measures colour.
    final k = await claimOf(
        'The blue laptop stand (48,000) and the team dinner at Hanwoo House '
        '(620,000).',
        scales: scales);
    expect(k.verificationStatus, ClaimStatus.speculation);
    // Without the colour word the same parts support it.
    final plain = await claimOf(
        'The laptop stand (48,000) and the team dinner at Hanwoo House '
        '(620,000).',
        scales: scales);
    expect(plain.verificationStatus, ClaimStatus.supported);
  });
}
