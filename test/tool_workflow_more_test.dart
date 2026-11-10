// Tool workflow branches: durations, validation messages, timeouts,
// compensation, sub-workflow failures, loops, expressions and paths.

import 'dart:async';

import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:test/test.dart';

void main() {
  final t0 = DateTime.utc(2026, 6, 1, 12);
  late WorkflowRegistry reg;
  late ToolWorkflowExecutor ex;
  late List<String> log;

  ToolWorkflow wf(Map<String, dynamic> j) =>
      ToolWorkflow.fromJson({'id': 'w', 'version': '1', ...j});

  Map<String, dynamic> tool(String id, String name, Map<String, dynamic> inputs,
          {Map<String, dynamic>? extra}) =>
      {
        'id': id,
        'type': 'tool',
        'tool': {'toolName': name, 'inputs': inputs},
        ...?extra,
      };

  setUp(() {
    log = [];
    reg = WorkflowRegistry();
    ex = ToolWorkflowExecutor(
      registry: reg,
      sleep: (_) async {},
      clock: () => t0,
      knownTools: {'echo', 'fail', 'slow', 'list', 'undo'},
      call: (name, args) async {
        log.add(name);
        switch (name) {
          case 'echo':
            return {
              'ok': true,
              ...args,
              'items': [1, 2],
              'nested': {
                'a': {'b': 5}
              }
            };
          case 'slow':
            await Future<void>.delayed(const Duration(milliseconds: 200));
            return {'ok': true};
          case 'list':
            return {
              'ok': true,
              'items': [1, 2, 3]
            };
          case 'undo':
            return {'ok': true};
        }
        return {
          'ok': false,
          'error': {'code': 'BOOM', 'message': 'broke'}
        };
      },
    );
  });

  test('durations in every unit; a bad one is refused', () {
    expect(parseDuration(null), isNull);
    expect(parseDuration(250), const Duration(milliseconds: 250));
    expect(parseDuration('5ms'), const Duration(milliseconds: 5));
    expect(parseDuration('2s'), const Duration(seconds: 2));
    expect(parseDuration('3m'), const Duration(minutes: 3));
    expect(parseDuration('1.5h'), const Duration(minutes: 90));
    expect(parseDuration('2d'), const Duration(days: 2));
    expect(
        () => parseDuration('soon'), throwsA(isA<WorkflowValidationError>()));
  });

  test('validation names each problem', () async {
    reg.register(wf({
      'id': 'known',
      'steps': [tool('a', 'echo', {})]
    }));
    final bad = wf({
      'steps': [
        {'id': '', 'type': 'tool', 'tool': {}},
        tool('dup', 'echo', {}),
        tool('dup', 'echo', {}),
        {'id': 'notype', 'type': 'weird'},
        {
          'id': 'sw',
          'type': 'subworkflow',
          'subworkflow': {'workflowId': 'ghost'}
        },
        {
          'id': 'cond',
          'type': 'conditional',
          'conditional': {
            'condition': 'true',
            'then': tool('t', 'echo', {}),
            'else': tool('e', 'echo', {})
          }
        },
        {
          'id': 'par',
          'type': 'parallel',
          'parallel': {
            'branches': [tool('p1', 'echo', {}), tool('p2', 'nope', {})]
          }
        },
        {
          'id': 'lp',
          'type': 'loop',
          'loop': {'collection': [], 'body': tool('lb', 'echo', {})}
        },
      ]
    });
    final r = await ex.execute(bad, {});
    expect(r.status, 'failed');
    expect(r.error!['code'], 'INVALID_WORKFLOW');
    final msg = r.error!['message'] as String;
    for (final part in [
      'no id',
      'duplicate step id dup',
      'no toolName',
      'unknown type weird',
      'unknown workflow ghost',
      'unknown tool nope'
    ]) {
      expect(msg, contains(part));
    }
    expect(reg.all.map((w) => w.id), ['known']);
  });

  test('a workflow that outlasts its transaction timeout fails', () async {
    final r = await ex.execute(
        wf({
          'transaction': {'timeout': '20ms'},
          'steps': [tool('s', 'slow', {})]
        }),
        {});
    expect(r.status, 'failed');
    expect(r.error!['code'], 'TIMEOUT');
  });

  test('a tool that outlasts its own timeout fails the step', () async {
    final r = await ex.execute(
        wf({
          'steps': [
            tool('s', 'slow', {}, extra: null)..['tool']['timeout'] = '20ms'
          ]
        }),
        {});
    expect(r.status, 'failed');
    expect(r.error!['message'], contains('timed out'));
  });

  test(
      'automatic compensation undoes completed steps, newest first; one that fails is recorded',
      () async {
    final r = await ex.execute(
        wf({
          'transaction': {'mode': 'saga', 'autoRollback': true},
          'steps': [
            tool('a', 'echo', {}, extra: {
              'compensation': {'toolName': 'undo', 'inputs': {}}
            }),
            tool('b', 'echo', {}, extra: {
              'dependsOn': ['a'],
              'compensation': {'toolName': 'fail', 'inputs': {}}
            }),
            tool('c', 'fail', {}, extra: {
              'dependsOn': ['b']
            }),
          ]
        }),
        {});
    expect(r.status, 'failed');
    final comp =
        r.trace.where((t) => t.stepId.endsWith(':compensation')).toList();
    expect(comp.map((t) => t.stepId), ['b:compensation', 'a:compensation']);
    expect(comp.first.status, 'failed');
    expect(comp.last.status, 'compensated');
  });

  test('the compensate handler action undoes what ran, then fails the workflow',
      () async {
    final r = await ex.execute(
        wf({
          'steps': [
            tool('a', 'echo', {}, extra: {
              'compensation': {'toolName': 'undo', 'inputs': {}}
            }),
            tool('b', 'fail', {}, extra: {
              'dependsOn': ['a'],
              'onError': {'action': 'compensate'}
            }),
          ]
        }),
        {});
    expect(r.status, 'failed');
    expect(r.trace.any((t) => t.stepId == 'a:compensation'), isTrue);
  });

  test('a sub-workflow that fails fails its caller with its code', () async {
    reg.register(wf({
      'id': 'child',
      'steps': [tool('x', 'fail', {})]
    }));
    final r = await ex.execute(
        wf({
          'steps': [
            {
              'id': 'sw',
              'type': 'subworkflow',
              'subworkflow': {
                'workflowId': 'child',
                'inputs': {'a': 1}
              }
            }
          ]
        }),
        {});
    expect(r.status, 'failed');
    expect(r.error!['code'], 'BOOM');
  });

  test(
      'loops: not a list, continue on error, indexes; parallel merge and thresholds',
      () async {
    final notList = await ex.execute(
        wf({
          'steps': [
            {
              'id': 'l',
              'type': 'loop',
              'loop': {'collection': 5, 'body': tool('b', 'echo', {})}
            }
          ]
        }),
        {});
    expect(notList.error!['message'], contains('not a list'));

    final cont = await ex.execute(
        wf({
          'steps': [
            {
              'id': 'l',
              'type': 'loop',
              'loop': {
                'collection': [1, 2],
                'indexVariable': 'i',
                'continueOnError': true,
                'body':
                    tool('b', 'fail', {'n': r'${loop.item}', 'i': r'${loop.i}'})
              }
            }
          ]
        }),
        {});
    expect(cont.status, 'completed');

    Future<ToolWorkflowExecution> par(Map<String, dynamic> p) => ex.execute(
        wf({
          'steps': [
            {'id': 'p', 'type': 'parallel', 'parallel': p}
          ],
          'outputs': [
            {'name': 'out', 'source': r'${steps.p.output}'}
          ]
        }),
        {});
    final merged = await par({
      'branches': [
        tool('a', 'echo', {'x': 1}),
        tool('b', 'echo', {'y': 2}),
        tool('c', 'fail', {})
      ],
      'waitStrategy': 'n_of_m',
      'minSuccess': 2,
      'mergeStrategy': {'type': 'object'},
      'maxConcurrency': 1,
    });
    expect(merged.status, 'completed');
    final first = await par({
      'branches': [
        tool('a', 'echo', {'x': 1})
      ],
      'waitStrategy': 'any',
      'mergeStrategy': {'type': 'first'},
    });
    expect(first.outputs!['out'], isA<Map>());
    final none = await par({
      'branches': [tool('a', 'fail', {})],
      'waitStrategy': 'any',
    });
    expect(none.status, 'failed');
  });

  test('inputs by kind, expressions, list indexes and plain strings', () async {
    final r = await ex.execute(
        wf({
          'inputs': [
            {'name': 'who', 'type': 'string', 'required': true}
          ],
          'steps': [
            tool('a', 'echo', {
              'lit': {'type': 'literal', 'value': 'v'},
              'in': {'type': 'input', 'ref': r'${inputs.who}'},
              'ctx': {'type': 'context', 'ref': r'${context.workspaceId}'},
              'expr': {'type': 'expression', 'expr': r'${inputs.who}'},
              'calc': {'type': 'expression', 'expr': r'${inputs.n} + 1'},
              'broken': {'type': 'expression', 'expr': r'${inputs.who} +'},
              'other': {'type': 'mystery', 'x': r'${inputs.who}'},
              'plain': r'hello ${inputs.who}',
              'listed': [r'${inputs.who}', 2],
              'nested': {'deep': r'${inputs.who}'},
              'unknownRoot': r'${nothing.here}',
            }),
            tool('b', 'echo', {
              'first': r'${steps.a.output.items.0}',
              'past': r'${steps.a.output.items.9}',
              'deep': r'${steps.a.output.nested.a.b}',
              'bad': r'${steps.a.output.nested.a.b.c}',
            }, extra: {
              'dependsOn': ['a']
            }),
          ],
          'outputs': [
            {'name': 'first', 'source': r'${steps.b.output.first}'}
          ]
        }),
        {'who': 'Kim', 'n': 4},
        context: {'workspaceId': 'w1'});
    expect(r.status, 'completed', reason: '${r.error}');
    expect(r.outputs, {'first': 1});
  });

  test('output mapping picks fields; trace levels', () async {
    final r = await ex.execute(
        wf({
          'steps': [
            tool('a', 'echo', {}, extra: null)
              ..['tool']['outputMapping'] = {
                'fields': {'first': 'items.0', 'deep': 'nested.a.b'}
              },
          ]
        }),
        {},
        traceLevel: 'detailed');
    final json = r.toJson();
    expect(json['trace'], isA<Map>());
    final none = ToolWorkflowExecution('e', 'completed')..traceLevel = 'none';
    expect(none.toJson().containsKey('trace'), isFalse);
  });
}
