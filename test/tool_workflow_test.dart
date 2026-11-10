// Tool workflows (spec 04 §2.7): sequence, parallel, conditional, loop,
// subworkflow, retry, fallback, compensation, dry run, async, the built-in
// patterns, and the tool surface.

import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:test/test.dart';

void main() {
  final t0 = DateTime.utc(2026, 6, 1, 12);

  ToolWorkflow wf(Map<String, dynamic> j) =>
      ToolWorkflow.fromJson({'id': 'w', 'version': '1', ...j});

  /// A tool set for the executor tests: echo, fail, flaky, record.
  late List<String> log;
  late int flaky;
  late ToolWorkflowExecutor ex;
  late WorkflowRegistry reg;

  setUp(() {
    log = [];
    flaky = 0;
    reg = WorkflowRegistry();
    ex = ToolWorkflowExecutor(
      registry: reg,
      sleep: (_) async {},
      clock: () => t0,
      knownTools: {'echo', 'fail', 'flaky', 'undo', 'num', 'list'},
      call: (name, args) async {
        log.add('$name ${args.isEmpty ? '' : args}'.trim());
        switch (name) {
          case 'echo':
            return {'ok': true, ...args};
          case 'num':
            return {'ok': true, 'score': args['score'] ?? 0.9, 'id': 'n1'};
          case 'list':
            return {
              'ok': true,
              'items': [1, 2, 3]
            };
          case 'fail':
            return {
              'ok': false,
              'error': {'code': 'BOOM', 'message': 'it broke'}
            };
          case 'flaky':
            if (++flaky < 3)
              return {
                'ok': false,
                'error': {'code': 'TRANSIENT', 'message': 'try again'}
              };
            return {'ok': true, 'done': true};
          case 'undo':
            return {'ok': true};
        }
        return {
          'ok': false,
          'error': {'code': 'unknown_tool', 'message': name}
        };
      },
    );
  });

  Map<String, dynamic> tool(String id, String name, Map<String, dynamic> inputs,
          {Map<String, dynamic>? extra}) =>
      {
        'id': id,
        'type': 'tool',
        'tool': {'toolName': name, 'inputs': inputs},
        ...?extra,
      };

  test(
      'a sequence passes outputs on, maps them, and returns the workflow outputs',
      () async {
    final w = wf({
      'inputs': [
        {'name': 'who', 'type': 'string', 'required': true},
        {'name': 'times', 'type': 'number', 'required': false, 'default': 2},
      ],
      'steps': [
        tool('a', 'echo', {
          'name': {'type': 'input', 'ref': r'${inputs.who}'},
          'n': {'type': 'input', 'ref': r'${inputs.times}'},
        }),
        tool('b', 'echo', {
          'greeting': {
            'type': 'expression',
            'expr': r'hello ${steps.a.output.name}'
          },
          'copy': {'type': 'step', 'ref': r'${steps.a.output.n}'},
        }, extra: {
          'dependsOn': ['a']
        }),
      ],
      'outputs': [
        {'name': 'greeting', 'source': r'${steps.b.output.greeting}'},
        {'name': 'n', 'source': r'${steps.b.output.copy}'},
      ],
    });
    final r = await ex.execute(w, {'who': 'Kim'});
    expect(r.status, 'completed', reason: '${r.error}');
    expect(r.outputs, {'greeting': 'hello Kim', 'n': 2});
    expect(r.trace.map((t) => t.status), ['completed', 'completed']);
  });

  test(
      'missing required input, bad dependsOn, cycles and unknown tools are refused up front',
      () async {
    final w = wf({
      'inputs': [
        {'name': 'x', 'type': 'string', 'required': true}
      ],
      'steps': [tool('a', 'echo', {})],
      'outputs': [],
    });
    expect((await ex.execute(w, {})).error!['code'], 'MISSING_INPUT');
    expect(
        (await ex.execute(
                wf({
                  'steps': [tool('a', 'nope', {})],
                  'outputs': []
                }),
                {}))
            .error!['message'],
        contains('unknown tool'));
    expect(
        (await ex.execute(
                wf({
                  'steps': [
                    tool('a', 'echo', {}, extra: {
                      'dependsOn': ['zz']
                    })
                  ],
                  'outputs': []
                }),
                {}))
            .error!['message'],
        contains('unknown step'));
    final cyc = await ex.execute(
        wf({
          'steps': [
            tool('a', 'echo', {}, extra: {
              'dependsOn': ['b']
            }),
            tool('b', 'echo', {}, extra: {
              'dependsOn': ['a']
            })
          ],
          'outputs': []
        }),
        {});
    expect(cyc.error!['message'], contains('cycle'));
    expect(log, isEmpty);
  });

  test('dependsOn orders the steps', () async {
    final w = wf({
      'steps': [
        tool('late', 'echo', {
          'v': {'type': 'literal', 'value': 'late'}
        }, extra: {
          'dependsOn': ['early']
        }),
        tool('early', 'echo', {
          'v': {'type': 'literal', 'value': 'early'}
        }),
      ],
      'outputs': [],
    });
    await ex.execute(w, {});
    expect(log, ["echo {v: early}", "echo {v: late}"]);
  });

  test('conditional runs the branch the condition picks', () async {
    Map<String, dynamic> flow(double score) => {
          'steps': [
            tool('eval', 'num', {
              'score': {'type': 'literal', 'value': score}
            }),
            {
              'id': 'c',
              'type': 'conditional',
              'conditional': {
                'condition': r'${steps.eval.output.score} >= 0.8',
                'then': tool('yes', 'echo', {
                  'r': {'type': 'literal', 'value': 'confirmed'}
                }),
                'else': tool('no', 'echo', {
                  'r': {'type': 'literal', 'value': 'review'}
                }),
              },
            },
          ],
          'outputs': [
            {'name': 'r', 'source': r'${steps.c.output.r}'}
          ],
        };
    expect((await ex.execute(wf(flow(0.9)), {})).outputs, {'r': 'confirmed'});
    expect((await ex.execute(wf(flow(0.5)), {})).outputs, {'r': 'review'});
  });

  test('loop runs the body per item, honors maxIterations and continueOnError',
      () async {
    final w = wf({
      'steps': [
        tool('l', 'list', {}),
        {
          'id': 'each',
          'type': 'loop',
          'dependsOn': ['l'],
          'loop': {
            'collection': {'type': 'step', 'ref': r'${steps.l.output.items}'},
            'itemVariable': 'it',
            'indexVariable': 'i',
            'maxIterations': 2,
            'body': tool('e', 'echo', {
              'v': {'type': 'input', 'ref': r'${loop.it}'},
              'i': {'type': 'input', 'ref': r'${loop.i}'},
            }),
          },
        },
      ],
      'outputs': [
        {'name': 'all', 'source': r'${steps.each.output}'}
      ],
    });
    final r = await ex.execute(w, {});
    expect(r.outputs!['all'], [
      {'v': 1, 'i': 0},
      {'v': 2, 'i': 1},
    ]);
    final failing = wf({
      'steps': [
        {
          'id': 'each',
          'type': 'loop',
          'loop': {
            'collection': {
              'type': 'literal',
              'value': [1, 2]
            },
            'itemVariable': 'it',
            'continueOnError': true,
            'body': tool('f', 'fail', {}),
          },
        },
      ],
      'outputs': [
        {'name': 'all', 'source': r'${steps.each.output}'}
      ],
    });
    final r2 = await ex.execute(failing, {});
    expect(r2.status, 'completed');
    expect(r2.outputs!['all'], [null, null]);
  });

  test('parallel: all, any, n_of_m and the merge strategies', () async {
    Map<String, dynamic> par(String wait, List<Map<String, dynamic>> branches,
            {Object? min, String merge = 'array'}) =>
        {
          'steps': [
            {
              'id': 'p',
              'type': 'parallel',
              'parallel': {
                'branches': branches,
                'waitStrategy': wait,
                if (min != null) 'minSuccess': min,
                'mergeStrategy': {'type': merge},
              },
            },
          ],
          'outputs': [
            {'name': 'o', 'source': r'${steps.p.output}'}
          ],
        };
    final a = tool('a', 'echo', {
      'x': {'type': 'literal', 'value': 1}
    });
    final b = tool('b', 'echo', {
      'y': {'type': 'literal', 'value': 2}
    });
    final bad = tool('bad', 'fail', {});
    expect(
        (await ex.execute(wf(par('all', [a, b], merge: 'object')), {})).outputs,
        {
          'o': {'x': 1, 'y': 2}
        });
    expect((await ex.execute(wf(par('all', [a, bad])), {})).status, 'failed');
    expect(
        (await ex.execute(wf(par('any', [bad, a])), {})).status, 'completed');
    expect(
        (await ex.execute(wf(par('n_of_m', [a, bad, b], min: 2)), {}))
            .outputs!['o'],
        hasLength(2));
    expect(
        (await ex.execute(wf(par('n_of_m', [a, bad, bad], min: 2)), {})).status,
        'failed');
    expect(
        (await ex.execute(wf(par('all', [a, b], merge: 'first')), {})).outputs,
        {
          'o': {'x': 1}
        });
  });

  test('retry with backoff, retryOn, fallback and skip', () async {
    final slept = <Duration>[];
    ex = ToolWorkflowExecutor(
        call: (n, a) async {
          log.add(n);
          if (n == 'flaky') {
            return ++flaky < 3
                ? {
                    'ok': false,
                    'error': {'code': 'TRANSIENT', 'message': 'x'}
                  }
                : {'ok': true, 'done': true};
          }
          return n == 'fail'
              ? {
                  'ok': false,
                  'error': {'code': 'BOOM', 'message': 'broke'}
                }
              : {'ok': true, ...a};
        },
        sleep: (d) async => slept.add(d),
        clock: () => t0);
    final retry = {
      'action': 'retry',
      'retry': {
        'maxAttempts': 3,
        'initialDelay': '100ms',
        'maxDelay': '150ms',
        'backoffMultiplier': 2.0
      },
    };
    var r = await ex.execute(
        wf({
          'steps': [
            tool('f', 'flaky', {}, extra: {'onError': retry})
          ],
          'outputs': [
            {'name': 'd', 'source': r'${steps.f.output.done}'}
          ]
        }),
        {});
    expect(r.outputs, {'d': true});
    expect(slept,
        [const Duration(milliseconds: 100), const Duration(milliseconds: 150)]);
    // retryOn that does not match the error code: no retry
    flaky = 0;
    slept.clear();
    r = await ex.execute(
        wf({
          'steps': [
            tool('f', 'flaky', {}, extra: {
              'onError': {
                'action': 'retry',
                'retry': {
                  'maxAttempts': 3,
                  'retryOn': ['OTHER']
                }
              }
            })
          ],
          'outputs': []
        }),
        {});
    expect(r.status, 'failed');
    expect(slept, isEmpty);
    // fallback
    r = await ex.execute(
        wf({
          'steps': [
            tool('f', 'fail', {}, extra: {
              'onError': {
                'action': 'fallback',
                'fallback': tool('fb', 'echo', {
                  'v': {'type': 'literal', 'value': 'plan b'}
                })
              }
            })
          ],
          'outputs': [
            {'name': 'v', 'source': r'${steps.f.output.v}'}
          ]
        }),
        {});
    expect(r.outputs, {'v': 'plan b'});
    // skip
    r = await ex.execute(
        wf({
          'steps': [
            tool('f', 'fail', {}, extra: {
              'onError': {'action': 'skip'}
            }),
            tool('g', 'echo', {
              'z': {'type': 'literal', 'value': 1}
            })
          ],
          'outputs': []
        }),
        {});
    expect(r.status, 'completed');
    expect(r.trace.first.status, 'skipped');
  });

  test(
      'a failure compensates completed steps in reverse when rollback is automatic',
      () async {
    final w = wf({
      'steps': [
        tool('a', 'echo', {
          'id': {'type': 'literal', 'value': 'A'}
        }, extra: {
          'compensation': {
            'toolName': 'undo',
            'inputs': {
              'id': {'type': 'step', 'ref': r'${steps.a.output.id}'}
            }
          },
        }),
        tool('b', 'echo', {
          'id': {'type': 'literal', 'value': 'B'}
        }, extra: {
          'compensation': {
            'toolName': 'undo',
            'inputs': {
              'id': {'type': 'step', 'ref': r'${steps.b.output.id}'}
            }
          },
        }),
        tool('c', 'fail', {}),
      ],
      'outputs': [],
      'transaction': {'mode': 'compensating', 'autoRollback': true},
    });
    final r = await ex.execute(w, {});
    expect(r.status, 'failed');
    expect(r.error!['code'], 'BOOM');
    expect(log.where((l) => l.startsWith('undo')).toList(),
        ['undo {id: B}', 'undo {id: A}']);
    expect(r.trace.where((t) => t.status == 'compensated').length, 2);
    // without autoRollback nothing is undone
    log.clear();
    final r2 = await ex.execute(
        wf({
          'steps': w.steps,
          'outputs': [],
          'transaction': {'mode': 'none'}
        }),
        {});
    expect(log.where((l) => l.startsWith('undo')), isEmpty);
    expect(r2.status, 'failed');
  });

  test('subworkflow, dry run, async and trace levels', () async {
    reg.register(wf({
      'id': 'child',
      'inputs': [
        {'name': 'v', 'type': 'string', 'required': true}
      ],
      'steps': [
        tool('e', 'echo', {
          'v': {'type': 'input', 'ref': r'${inputs.v}'}
        })
      ],
      'outputs': [
        {'name': 'v', 'source': r'${steps.e.output.v}'}
      ],
    }));
    final parent = wf({
      'steps': [
        {
          'id': 's',
          'type': 'subworkflow',
          'subworkflow': {
            'workflowId': 'child',
            'inputs': {'v': 'from parent'}
          },
        },
      ],
      'outputs': [
        {'name': 'v', 'source': r'${steps.s.output.v}'}
      ],
    });
    final r = await ex.execute(parent, {});
    expect(r.outputs, {'v': 'from parent'});

    log.clear();
    final dry = await ex.execute(parent, {}, dryRun: true);
    expect(dry.status, 'completed');
    expect(dry.trace.single.status, 'skipped');
    expect(log, isEmpty);

    final a = await ex.execute(parent, {}, async: true);
    expect(a.status, 'pending');
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(ex.status(a.executionId)!.status, 'completed');

    expect(r.toJson().containsKey('trace'), isTrue);
    final none = await ex.execute(parent, {}, traceLevel: 'none');
    expect(none.toJson().containsKey('trace'), isFalse);
    final detailed = await ex.execute(parent, {}, traceLevel: 'detailed');
    expect(
        (detailed.toJson()['trace']['steps'] as List)
            .first
            .containsKey('output'),
        isTrue);
  });

  test('durations parse', () {
    expect(parseDuration('5m'), const Duration(minutes: 5));
    expect(parseDuration('250ms'), const Duration(milliseconds: 250));
    expect(parseDuration('1.5s'), const Duration(milliseconds: 1500));
    expect(parseDuration(40), const Duration(milliseconds: 40));
    expect(
        () => parseDuration('soon'), throwsA(isA<WorkflowValidationError>()));
  });

  group('through the toolkit', () {
    late InMemoryStorageContainer host;
    late FactGraphToolkit kit;
    setUp(() {
      host = InMemoryStorageContainer();
      final rt = FactGraphRuntime.fromStorages(host, defaultWorkspaceId: 'w1');
      kit = FactGraphToolkit(rt, defaultWorkspaceId: 'w1');
    });

    test(
        'the built-in evidence_to_fact pattern adds evidence and extracts fragments',
        () async {
      final r = await kit.call('factgraph.workflow.execute', {
        'workflow': {'workflowId': 'evidence_to_fact'},
        'inputs': {
          'evidenceContent': 'Lunch 12000 won at Cafe on 2026-05-30',
          'evidenceType': 'text',
          'workspaceId': 'w1'
        },
      });
      expect(r['status'], 'completed', reason: '$r');
      expect(r['outputs']['evidenceId'], isNotNull);
      expect(r['outputs']['fragments'], isNotEmpty);
    });

    test('a failing step retires the evidence the workflow added', () async {
      kit.workflows.register(ToolWorkflow.fromJson({
        'id': 'x',
        'version': '1',
        'inputs': [
          {'name': 'c', 'type': 'string', 'required': true}
        ],
        'steps': [
          {
            'id': 'add',
            'type': 'tool',
            'tool': {
              'toolName': 'factgraph.evidence.add',
              'inputs': {
                'content': {'type': 'input', 'ref': r'${inputs.c}'},
                'sourceType': {'type': 'literal', 'value': 'text'},
              },
              'outputMapping': {
                'fields': {'id': 'evidenceId'}
              }
            },
            'compensation': {
              'toolName': 'factgraph.evidence.delete',
              'inputs': {
                'evidenceId': {
                  'type': 'step',
                  'ref': r'${steps.add.output.id}'
                },
                'reason': {'type': 'literal', 'value': 'invalid'},
              }
            },
          },
          {
            'id': 'boom',
            'type': 'tool',
            'dependsOn': ['add'],
            'tool': {
              'toolName': 'factgraph.evidence.get',
              'inputs': {
                'evidenceId': {'type': 'literal', 'value': 'nope'}
              }
            }
          },
        ],
        'outputs': [],
        'transaction': {'mode': 'compensating', 'autoRollback': true},
      }));
      final r = await kit.call('factgraph.workflow.execute', {
        'workflow': {'workflowId': 'x'},
        'inputs': {'c': 'some content'}
      });
      expect(r['status'], 'failed');
      expect([for (final s in r['trace']['steps']) s['status']],
          contains('compensated'));
      final all =
          await host.evidence.queryEvidence(EvidenceQuery(workspaceId: 'w1'));
      expect(all.single.status, EvidenceStatus.rejected); // retired, not erased
    });

    test(
        'the built-in batch_entity_merge pattern merges pairs and skips bad ones',
        () async {
      final a = (await kit.call('factgraph.entity.upsert',
          {'canonicalName': 'Kim A', 'type': 'person'}))['entity']['entityId'];
      final b = (await kit.call('factgraph.entity.upsert',
          {'canonicalName': 'Kim B', 'type': 'person'}))['entity']['entityId'];
      final r = await kit.call('factgraph.workflow.execute', {
        'workflow': {'workflowId': 'batch_entity_merge'},
        'inputs': {
          'entityPairs': [
            {'sourceId': a, 'targetId': b},
            {'sourceId': 'ghost', 'targetId': b},
          ],
        },
      });
      expect(r['status'], 'completed', reason: '$r');
      expect((await host.entities.getEntity(a))!.status, EntityStatus.merged);
      expect(await host.entities.getEntity(b), isNotNull);
    });

    test('dry run, unknown workflow, and status of an async run', () async {
      final dry = await kit.call('factgraph.workflow.execute', {
        'workflow': {'workflowId': 'batch_entity_merge'},
        'inputs': {'entityPairs': []},
        'options': {'dryRun': true},
      });
      expect(dry['status'], 'completed');
      final no = await kit.call('factgraph.workflow.execute', {
        'workflow': {'workflowId': 'nope'}
      });
      expect(no['ok'], false);
      final a = await kit.call('factgraph.workflow.execute', {
        'workflow': {'workflowId': 'batch_entity_merge'},
        'inputs': {'entityPairs': []},
        'options': {'async': true},
      });
      expect(a['status'], 'pending');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(
          (await kit.call('factgraph.workflow.status',
              {'executionId': a['executionId']}))['status'],
          'completed');
    });
  });
}
