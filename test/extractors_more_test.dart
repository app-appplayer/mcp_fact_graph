// Extractors and splitters: times without minutes, quantities inside amounts,
// a last sentence without an end mark, claims linked to the graph as of a
// date, and bundle explanations of empty rubrics.

import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:test/test.dart';

void main() {
  final t0 = DateTime.utc(2026, 6, 1, 12);

  test('rule extractor: 12 am, quantity inside an amount, supported methods',
      () async {
    final ex = RuleFragmentExtractor();
    expect(ex.supportedMethods, [ExtractorType.rule]);
    final evidence = Evidence(
        evidenceId: 'e',
        workspaceId: 'w1',
        sourceType: EvidenceSourceType.text,
        content: 'Meet at 12 am today. Paid \$5 kg total.',
        contentHash: 'h',
        source: const SourceInfo(name: 's'),
        createdAt: t0,
        ingestedAt: t0);
    final frs = await ex.extract(evidence, const ExtractionConfig());
    expect(frs.first.fields['time'], '00:00');
    expect(frs.last.fields['amount'], 5);
    expect(frs.last.fields.containsKey('unit'), isFalse);
  });

  test('a last sentence without an end mark is still a claim', () {
    final spans = extractClaimSpans(
        'The first sentence is here. And the second has no end');
    expect(spans.map((s) => s.text),
        ['The first sentence is here', 'And the second has no end']);
  });

  test('claims are linked to entities by alias and to facts known by the date',
      () async {
    final entity = Entity(
        entityId: 'e1',
        workspaceId: 'w1',
        type: 'person',
        canonicalName: 'Alice Kim',
        aliases: const ['', 'Ali'],
        createdAt: t0,
        updatedAt: t0);
    Fact fact(String id, DateTime at) => Fact(
        factId: id,
        workspaceId: 'w1',
        factType: 'note',
        summary: 'Ali paid 12000 for lunch',
        occurredAt: at,
        candidateId: 'c',
        createdAt: t0);
    final r = await TextClaimExtractor().extract(
        'Ali paid 12000 for lunch yesterday.',
        linkToGraph: true,
        entities: [entity],
        facts: [
          fact('early', t0),
          fact('late', t0.add(const Duration(days: 30)))
        ],
        asOf: t0.add(const Duration(days: 1)));
    expect(r.claims, isNotEmpty);
    expect(r.claims.first.entities.single.linkedEntityId, 'e1');
    expect(r.claims.first.supporting, ['early']);
    expect(r.metadata['asOf'], isNotNull);
  });

  test('an empty rubric explains that it scores nothing', () {
    final rubric = Rubric(
        rubricId: 'r',
        workspaceId: 'w1',
        name: 'Empty',
        description: 'd',
        createdAt: t0,
        updatedAt: t0);
    expect(explainRubric(rubric), contains('scores nothing'));
    expect(explainRubricStructured(rubric)['overview'],
        contains('scores nothing'));
  });
}
