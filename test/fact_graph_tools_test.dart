// The tool surface: every tool is described, calls return JSON-safe maps, and
// a real flow runs through the tools alone.

import 'dart:convert';

import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:test/test.dart';

void main() {
  late FactGraphRuntime rt;
  late FactGraphToolkit kit;

  setUp(() {
    rt = FactGraphRuntime.inMemory(defaultWorkspaceId: 'w1');
    kit = FactGraphToolkit(rt, defaultWorkspaceId: 'w1');
  });

  test('the registry lists the specification\'s tools with valid schemas', () {
    final names = kit.tools.map((t) => t.name).toSet();
    expect(
        names,
        containsAll([
          'factgraph.evidence.add',
          'factgraph.evidence.get',
          'factgraph.evidence.search',
          'factgraph.fragment.extract',
          'factgraph.fragment.list',
          'factgraph.candidate.create',
          'factgraph.candidate.reject',
          'factgraph.candidate.list',
          'factgraph.candidate.merge',
          'factgraph.candidate.split',
          'factgraph.candidate.confirm',
          'factgraph.fact.correct',
          'factgraph.entity.search',
          'factgraph.entity.upsert',
          'factgraph.entity.link',
          'factgraph.relation.propose',
          'factgraph.relation.confirm',
          'factgraph.classification.propose',
          'factgraph.classification.confirm',
          'factgraph.policy.list',
          'factgraph.policy.activate',
          'factgraph.view.get',
          'factgraph.view.refresh',
          'factgraph.report.materialize',
          'factgraph.automation.upsert',
          'factgraph.automation.rundue',
          'factgraph.learning.extract',
          'factgraph.learning.record',
          'factgraph.learning.stats',
          'factgraph.context.build',
          'factgraph.context.format',
          'factgraph.summary.get',
          'factgraph.summary.refresh',
          'factgraph.response.validate',
          'factgraph.pattern.mine',
          'factgraph.pattern.upsert',
          'factgraph.pattern.list',
          'factgraph.skill.define',
          'factgraph.skill.run',
          'factgraph.skill.list',
          'factgraph.rubric.define',
          'factgraph.rubric.evaluate',
          'factgraph.rubric.list',
          'factgraph.integrity.verify',
        ]));
    for (final t in kit.tools) {
      expect(t.name, startsWith('factgraph.'));
      expect(t.description, isNotEmpty);
      expect(t.inputSchema['type'], 'object');
      final props = (t.inputSchema['properties'] as Map).keys;
      expect(props, contains('idempotencyKey'));
      for (final r in t.required) {
        expect(props, contains(r), reason: '${t.name} requires $r');
      }
    }
    expect(() => jsonDecode(kit.describeJson()), returnsNormally);
  });

  test('unknown tools and missing arguments are errors, never exceptions',
      () async {
    var r = await kit.call('factgraph.nope');
    expect(r['ok'], false);
    expect(r['error']['code'], 'unknown_tool');
    r = await kit.call('factgraph.evidence.get');
    expect(r['error']['code'], 'invalid_argument');
    expect(r['error']['message'], contains('evidenceId'));
    r = await kit.call('factgraph.evidence.get', {'evidenceId': 'missing'});
    expect(r['ok'], false);
  });

  test('a flow through the tools: evidence, fragments, candidate, fact, entity',
      () async {
    final ev = await kit.call('factgraph.evidence.add', {
      'sourceType': 'text',
      'sourceId': 's1',
      'content': 'Alice paid 12 for lunch at Cafe'
    });
    expect(ev['ok'], true);
    final evidenceId = ev['evidence']['evidenceId'] as String;
    final got =
        await kit.call('factgraph.evidence.get', {'evidenceId': evidenceId});
    expect(got['evidence']['evidenceId'], evidenceId);
    expect((await kit.call('factgraph.evidence.search'))['total'], 1);

    final up = await kit.call('factgraph.entity.upsert', {
      'canonicalName': 'Alice',
      'type': 'person',
      'aliases': ['Ali']
    });
    final again = await kit.call(
        'factgraph.entity.upsert', {'canonicalName': 'Ali', 'type': 'person'});
    expect(again['entity']['entityId'], up['entity']['entityId']);
    expect(
        (await kit
            .call('factgraph.entity.search', {'query': 'Alice'}))['total'],
        1);

    final cand = await kit.call('factgraph.candidate.create', {
      'evidenceId': evidenceId,
      'objectType': 'expense',
      'additionalData': {'amount': 12, 'summary': 'lunch'},
    });
    expect(cand['ok'], true, reason: '$cand');
    final candidateId = cand['candidate']['candidateId'] as String;
    expect(
        (await kit
            .call('factgraph.candidate.list', {'status': 'open'}))['total'],
        greaterThanOrEqualTo(1));
    final linked = await kit.call('factgraph.entity.link', {
      'candidateId': candidateId,
      'entityId': up['entity']['entityId'],
      'role': 'payer',
    });
    expect(linked['ok'], true);
    expect(() => jsonEncode(linked), returnsNormally);
  });

  test('relations: propose then confirm', () async {
    final a = await kit.call(
        'factgraph.entity.upsert', {'canonicalName': 'A', 'type': 'person'});
    final b = await kit.call(
        'factgraph.entity.upsert', {'canonicalName': 'B', 'type': 'person'});
    final p = await kit.call('factgraph.relation.propose', {
      'fromEntityId': a['entity']['entityId'],
      'toEntityId': b['entity']['entityId'],
      'relationType': 'knows',
    });
    expect(p['ok'], true);
    expect(p['relation']['status'], 'proposed');
    final c = await kit.call('factgraph.relation.confirm',
        {'relationId': p['relation']['relationId'], 'confirmedBy': 'me'});
    expect(c['ok'], true, reason: '$c');
    expect(c['relation']['status'], 'confirmed');
  });

  test('a call with an idempotency key runs once and replays', () async {
    final args = {
      'canonicalName': 'Zed',
      'type': 'person',
      'idempotencyKey': 'k-1',
    };
    final first = await kit.call('factgraph.entity.upsert', args);
    final second = await kit.call('factgraph.entity.upsert', args);
    expect(first['replayed'], isNull);
    expect(second['replayed'], true);
    expect(second['entity']['entityId'], first['entity']['entityId']);
    // a read tool ignores the key
    final read = await kit.call(
        'factgraph.entity.search', {'query': 'Zed', 'idempotencyKey': 'k-1'});
    expect(read['replayed'], isNull);
  });

  test('classification errors keep their rule id', () async {
    final r = await kit.call('factgraph.classification.propose', {
      'targetType': 'fact',
      'targetId': 'nope',
      'taxonomyId': 't',
      'categoryId': 'c',
      'policyVersion': '1',
    });
    expect(r['ok'], false);
    expect(r['error']['code'], 'CL-1');
  });

  test('skills, rubrics and patterns', () async {
    final skill = await kit.call('factgraph.skill.define', {
      'name': 'S',
      'description': 'd',
      'steps': [
        {'stepId': 's1', 'order': 1, 'name': 'one', 'description': 'first'}
      ],
    });
    expect(skill['ok'], true, reason: '$skill');
    expect((await kit.call('factgraph.skill.list'))['total'], 1);
    final pat = await kit.call('factgraph.pattern.upsert', {
      'name': 'P',
      'description': 'd',
      'scope': 'person',
      'features': {'a': 1}
    });
    expect(pat['ok'], true);
    expect((await kit.call('factgraph.pattern.list'))['ok'], true);
    final rub = await kit.call('factgraph.rubric.define', {
      'name': 'R',
      'description': 'd',
      'dimensions': [
        {'dimensionId': 'q', 'name': 'Quality', 'description': 'q'}
      ],
      'weights': {'q': 1.0},
    });
    expect(rub['ok'], true, reason: '$rub');
    expect((await kit.call('factgraph.rubric.list'))['total'], 1);
  });

  test('model-reduction and integrity tools', () async {
    final stats = await kit.call('factgraph.learning.stats');
    expect(stats['calls'], 0);
    final rec = await kit.call('factgraph.learning.record', {
      'decisionType': 'merge',
      'context': {'a': 1},
      'choice': {'merge': true},
    });
    expect(rec['ok'], true);
    final ex = await kit.call('factgraph.learning.extract', {
      'sourceType': 'receipt',
      'text': 'x',
      'requiredFields': ['amount']
    });
    expect(ex['needsModel'], true);
    final v = await kit.call('factgraph.integrity.verify');
    expect(v['valid'], true);
  });

  test('rundue without an executor only reports', () async {
    await kit.call('factgraph.automation.upsert', {
      'jobId': 'daily',
      'name': 'Daily',
      'trigger': 'schedule',
      'cron': '* * * * *',
      'action': 'report',
    });
    final r = await kit.call('factgraph.automation.rundue');
    expect(r['dryRun'], true);
    expect(r['totalDue'], 1);
    expect(r['executed'][0]['runId'], isNull);
  });
}
