// FR-SKILL-004: an evaluation is deterministic and reproducible, with no model
// in the scoring path.

import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:mcp_fact_graph/src/ports/llm_port.dart' show LlmPort;
import 'package:test/test.dart';

void main() {
  late InMemorySkillOpsStorage storage;
  late SkillOpsService svc;
  final asOf = DateTime.utc(2026, 6, 1, 12);

  Future<Rubric> rubric({double max = 1.0}) => svc.createRubric(
        workspaceId: 'w1',
        name: 'R',
        description: 'd',
        dimensions: [
          RubricDimension(
              dimensionId: 'accuracy',
              name: 'Accuracy',
              description: 'a',
              maxScore: max),
          const RubricDimension(
              dimensionId: 'coverage',
              name: 'Coverage',
              description: 'c',
              measurementMethod: 'share_with_refs'),
        ],
        weights: const {'accuracy': 0.75, 'coverage': 0.25},
      );

  setUp(() {
    storage = InMemorySkillOpsStorage();
    svc = SkillOpsService(storage: storage, meters: {
      'share_with_refs': (d, input) async => input.factIds.isEmpty ? null : 0.5,
    });
  });

  test('the same inputs give the same run, once', () async {
    final r = await rubric();
    const input = EvaluationInput(targetType: 'skill', targetId: 's', factIds: [
      'f1',
      'f2'
    ], params: {
      'measurements': {'accuracy': 0.8}
    });
    final a = await svc.evaluate(
        workspaceId: 'w1',
        rubricId: r.rubricId,
        input: input,
        asOf: asOf,
        policyVersion: '2');
    final b = await svc.evaluate(
        workspaceId: 'w1',
        rubricId: r.rubricId,
        input: input,
        asOf: asOf,
        policyVersion: '2');
    expect(b.evaluationId, a.evaluationId);
    expect(b.idempotencyKey, a.idempotencyKey);
    expect(a.idempotencyKey, hasLength(64));
    expect(a.asOf, asOf);
    expect(a.policyVersion, '2');
    expect(
        (await storage.queryEvaluationRuns(
                const EvaluationRunQuery(workspaceId: 'w1')))
            .length,
        1);
    // total: accuracy 0.8 × 0.75 + coverage 0.5 × 0.25
    expect(a.output.totalScore, closeTo(0.725, 1e-9));
  });

  test('another time, policy version or input is another evaluation', () async {
    final r = await rubric();
    const input = EvaluationInput(targetType: 'skill', params: {
      'measurements': {'accuracy': 0.8}
    });
    final base = await svc.evaluate(
        workspaceId: 'w1', rubricId: r.rubricId, input: input, asOf: asOf);
    final later = await svc.evaluate(
        workspaceId: 'w1',
        rubricId: r.rubricId,
        input: input,
        asOf: asOf.add(const Duration(days: 1)));
    final policy = await svc.evaluate(
        workspaceId: 'w1',
        rubricId: r.rubricId,
        input: input,
        asOf: asOf,
        policyVersion: '9');
    final other = await svc.evaluate(
        workspaceId: 'w1',
        rubricId: r.rubricId,
        input: const EvaluationInput(targetType: 'skill', params: {
          'measurements': {'accuracy': 0.1}
        }),
        asOf: asOf);
    expect(
        {base, later, policy, other}
            .map((e) => e.idempotencyKey)
            .toSet()
            .length,
        4);
  });

  test('key order inside the input does not change the key', () async {
    final r = await rubric();
    final a = await svc.evaluate(
        workspaceId: 'w1',
        rubricId: r.rubricId,
        input: const EvaluationInput(targetType: 'x', params: {
          'measurements': {'accuracy': 1, 'coverage': 1}
        }),
        asOf: asOf);
    final b = await svc.evaluate(
        workspaceId: 'w1',
        rubricId: r.rubricId,
        input: const EvaluationInput(targetType: 'x', params: {
          'measurements': {'coverage': 1, 'accuracy': 1}
        }),
        asOf: asOf);
    expect(b.evaluationId, a.evaluationId);
  });

  test('values scale from the dimension\'s own range', () async {
    final r = await rubric(max: 100);
    final run = await svc.evaluate(
        workspaceId: 'w1',
        rubricId: r.rubricId,
        input: const EvaluationInput(targetType: 'x', params: {
          'measurements': {'accuracy': 80}
        }),
        asOf: asOf);
    expect(run.output.dimensionScores['accuracy'], closeTo(0.8, 1e-9));
  });

  test('findings cite the inputs and say what could not be measured', () async {
    final r = await rubric();
    final run = await svc.evaluate(
        workspaceId: 'w1',
        rubricId: r.rubricId,
        input: const EvaluationInput(targetType: 'x', factIds: [], viewIds: [
          'v1'
        ], params: {
          'measurements': {'accuracy': 0.9}
        }),
        asOf: asOf);
    final byDim = {for (final f in run.output.findings) f.dimensionId: f};
    expect(byDim['accuracy']!.findingType, FindingType.strength);
    expect(byDim['accuracy']!.supportingRefs, ['v1']);
    expect(byDim['coverage']!.description, contains('could not be measured'));
    expect(run.output.dimensionScores['coverage'], 0.0);
    expect(run.output.evidenceRefs, ['v1']);
  });

  test('scoring never asks a model, even when one is supplied', () async {
    final asked = <String>[];
    final withModel = SkillOpsService(
      storage: storage,
      // ignore: deprecated_member_use_from_same_package
      llm: _RecordingLlm(asked),
    );
    final r = await rubric();
    await withModel.evaluate(
        workspaceId: 'w1',
        rubricId: r.rubricId,
        input: const EvaluationInput(targetType: 'x'),
        asOf: asOf);
    expect(asked, isEmpty);
  });
}

class _RecordingLlm implements LlmPort {
  _RecordingLlm(this.asked);
  final List<String> asked;

  @override
  dynamic noSuchMethod(Invocation invocation) {
    asked.add(invocation.memberName.toString());
    return null;
  }
}
