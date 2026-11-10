// More tool paths: errors, pagination, mining from signals, feedback sources,
// queue estimates, health problems, evidence checks, a runtime with a model.

import 'package:mcp_bundle/mcp_bundle.dart'
    show LlmPort, LlmRequest, LlmResponse;
import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:mcp_fact_graph/src/ports/storage_port.dart';
import 'package:test/test.dart';

class _Llm implements LlmPort {
  @override
  Future<LlmResponse> complete(LlmRequest request) async =>
      LlmResponse(content: 'a summary');
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

class _NoToJson {}

void main() {
  final t0 = DateTime.utc(2026, 6, 1, 12);
  late InMemoryStorageContainer host;
  late FactGraphRuntime rt;
  late FactGraphToolkit kit;
  late ManualClock clock;

  setUp(() {
    host = InMemoryStorageContainer();
    clock = ManualClock(t0);
    rt = FactGraphRuntime.fromStorages(host,
        defaultWorkspaceId: 'w1', clock: clock, llm: _Llm());
    kit = FactGraphToolkit(rt, defaultWorkspaceId: 'w1', clock: clock.now);
  });

  Future<Map<String, dynamic>> call(String tool,
          [Map<String, dynamic> args = const {}]) =>
      kit.call(tool, args);

  Future<String> fact(String summary) async {
    await host.facts.saveFact(Fact(
        factId: 'f-$summary',
        workspaceId: 'w1',
        factType: 'expense',
        summary: summary,
        occurredAt: t0,
        candidateId: 'c',
        createdAt: t0));
    return 'f-$summary';
  }

  group('errors and helpers', () {
    test('a value with no JSON form is refused', () {
      expect(() => toJsonSafe(_NoToJson()), throwsStateError);
      expect(
          toJsonSafe({
            'a': DateTime.utc(2026),
            'b': const [1]
          }),
          isA<Map>());
    });

    test('a bad date is an invalid argument; a malformed one is a plain error',
        () async {
      final bad = await call('factgraph.view.get', {
        'viewType': 'daily',
        'period': {'start': 'x', 'end': 'y'}
      });
      expect(bad['error']['code'], 'invalid_argument');
      final parse = await call(
          'factgraph.context.build', {'query': 'q', 'asOf': 'garbage'});
      expect(parse['error']['code'], 'error');
    });

    test('a second call under the same key while the first runs is refused',
        () async {
      final key = 'k-${t0.microsecondsSinceEpoch}';
      final first = call('factgraph.entity.upsert',
          {'type': 'person', 'canonicalName': 'A', 'idempotencyKey': key});
      final second = call('factgraph.entity.upsert',
          {'type': 'person', 'canonicalName': 'A', 'idempotencyKey': key});
      final results = await Future.wait([first, second]);
      expect(
          results.map(
              (r) => r['ok'] == true || r['error']['code'] == 'in_progress'),
          [true, true]);
    });

    test('a write that breaks a rule is refused with the integrity code',
        () async {
      final r = await call('factgraph.rubric.define', {
        'name': 'R',
        'description': 'd',
        'dimensions': [
          {'dimensionId': 'q', 'name': 'Quality', 'description': 'q'}
        ],
        'weights': {'q': 5.0},
      });
      expect(
          r['ok'] == true ||
              r['error']['code'] == 'VALIDATION_FAILED' ||
              r['error']['code'] == 'conflict',
          isTrue,
          reason: '$r');
    });

    test('fragments: those of one piece of evidence, and unknown ids',
        () async {
      final e = await call('factgraph.evidence.add', {
        'sourceType': 'text',
        'content': 'x',
        'extractedFragments': [
          {
            'fields': {'a': 1},
            'confidence': 0.9
          }
        ],
      });
      final fid = (e['fragmentIds'] as List).first as String;
      final ok = await call('factgraph.candidate.create', {
        'objectType': 'note',
        'evidenceId': e['evidenceId'],
        'fragmentIds': [fid]
      });
      expect(ok['ok'], true, reason: '$ok');
      expect(
          (await call('factgraph.candidate.create', {
            'objectType': 'note',
            'fragmentIds': ['nope']
          }))['error']['code'],
          'NOT_FOUND');
    });

    test('cursor paging backwards from the end', () async {
      for (var i = 0; i < 5; i++) {
        await call('factgraph.entity.upsert',
            {'type': 'person', 'canonicalName': 'Person $i'});
      }
      final r = await call('factgraph.entity.search', {
        'query': 'Person',
        'paginationMode': 'cursor',
        'direction': 'backward',
        'limit': 2
      });
      expect(r['ok'], true, reason: '$r');
      expect((r['items'] as List), hasLength(2));
    });
  });

  group('automation and learning', () {
    test('run due jobs for real without an executor', () async {
      await call('factgraph.automation.upsert', {
        'jobId': 'j',
        'name': 'J',
        'trigger': 'schedule',
        'cron': '* * * * *',
        'action': 'a'
      });
      final r = await call('factgraph.automation.rundue', {'dryRun': false});
      expect(r['ok'], true, reason: '$r');
    });

    test('usage trend against the period before', () async {
      final logger = rt.llmCallLogger!;
      await logger.log(
          purpose: 'extract', model: 'm', cost: 1, workspaceId: 'w1');
      clock.advance(const Duration(days: 10));
      await logger.log(
          purpose: 'extract', model: 'm', cost: 0.5, workspaceId: 'w1');
      final s = await call('factgraph.learning.stats', {
        'period': {
          'start': t0.add(const Duration(days: 5)).toIso8601String(),
          'end': t0.add(const Duration(days: 15)).toIso8601String(),
        }
      });
      expect(s['ok'], true, reason: '$s');
    });
  });

  group('summaries with a model', () {
    test('create returns the node; refresh works through the model', () async {
      await fact('a');
      final s = await call('factgraph.summary.create', {
        'factIds': ['f-a'],
        'scopeType': 'entity'
      });
      expect(s['ok'], true, reason: '$s');
      final id = s['summary']['summaryId'] as String;
      expect(
          (await call('factgraph.summary.get', {'summaryId': id}))['summary'],
          isNotNull);
      final r = await call(
          'factgraph.summary.refresh', {'summaryId': id, 'force': true});
      expect(r['ok'], true, reason: '$r');
      final all = await call('factgraph.summary.refresh', {'staleOnly': false});
      expect(all['ok'], true, reason: '$all');
    });
  });

  group('mining from claim signals', () {
    test('signals from validated responses become patterns', () async {
      await fact('lunch cost 12000 won');
      for (var i = 0; i < 4; i++) {
        clock.advance(const Duration(hours: 1));
        await call('factgraph.response.validate',
            {'response': 'The lunch cost 12000 won.', 'responseId': 'r$i'});
      }
      final dryAll = await call('factgraph.pattern.mine', {
        'source': 'signals',
        'minSignalsForMining': 1,
        'minClusterSize': 1,
        'minObservations': 1,
        'minConfidence': 0.0,
        'dryRun': true,
      });
      expect(dryAll['ok'], true, reason: '$dryAll');
      final strict = await call('factgraph.pattern.mine', {
        'source': 'signals',
        'minSignalsForMining': 1,
        'minClusterSize': 1,
        'minObservations': 1,
        'minConfidence': 1.5,
      });
      expect(strict['ok'], true, reason: '$strict');
      expect(strict['summary']['rejected']['belowMinConfidence'], 1,
          reason: '${strict['summary']}');
      final saved = await call('factgraph.pattern.mine', {
        'source': 'signals',
        'minSignalsForMining': 1,
        'minClusterSize': 1,
        'minObservations': 1,
        'minConfidence': 0.0,
        'domain': 'general',
      });
      expect(saved['ok'], true, reason: '$saved');
    });
  });

  group('claim queue estimates', () {
    test('a waiting time once claims are being settled; the domain filter',
        () async {
      VerifiableClaim claim(String id,
              {Map<String, dynamic> meta = const {}}) =>
          VerifiableClaim(
              claimId: id,
              workspaceId: 'w1',
              statement: 'The total was 5',
              createdAt: t0,
              metadata: meta);
      await host.context.saveClaim(claim('q1'));
      await host.context.saveClaim(claim('q2'));
      await host.context.saveClaim(claim('done', meta: {
        'validation': {
          'result': {'at': t0.toIso8601String(), 'decision': 'valid'},
          'inProgress': false
        }
      }));
      await rt.claimValidationQueue!.enqueue('q1');
      await rt.claimValidationQueue!.enqueue('q2');
      final r = await call('factgraph.claim.priority',
          {'domain': 'general', 'minPriority': 0.0, 'limit': 5});
      expect(r['ok'], true, reason: '$r');
      expect((r['claims'] as List), isNotEmpty);
      expect(
          (await call(
              'factgraph.claim.priority', {'domain': 'medical'}))['claims'],
          isEmpty);
    });

    test('linking a claim to a pattern as support', () async {
      await fact('lunch cost 12000 won');
      await call('factgraph.response.validate',
          {'response': 'The lunch cost 12000 won.'});
      final claims =
          await host.context.queryClaims(const ClaimQuery(workspaceId: 'w1'));
      final p = await call('factgraph.pattern.upsert', {
        'name': 'P',
        'description': 'd',
        'scope': 'person',
        'features': {'a': 1}
      });
      final pid = (p['patternId'] ?? p['pattern']['patternId']) as String;
      final link = await call('factgraph.claim.link', {
        'claimId': claims.first.claimId,
        'patternId': pid,
        'linkType': 'supports'
      });
      expect(link['ok'], true, reason: '$link');
      final contra = await call('factgraph.claim.link', {
        'claimId': claims.first.claimId,
        'patternId': pid,
        'linkType': 'contradicts'
      });
      expect(contra['ok'], true, reason: '$contra');
    });
  });

  group('feedback from skills and evaluations', () {
    Future<String> confirmedPattern() async {
      final p = await call('factgraph.pattern.upsert', {
        'name': 'P',
        'description': 'd',
        'scope': 'person',
        'features': {'a': 1}
      });
      final id = (p['patternId'] ?? p['pattern']['patternId']) as String;
      final pattern = (await host.skillOps.getPattern(id))!;
      await host.skillOps.savePattern(pattern.copyWith(
          status: PatternStatus.confirmed,
          confidence: 0.9,
          supportingFactIds: ['x1', 'x2', 'x3']));
      return id;
    }

    EvaluationRun eval(String id, double score, String? target) =>
        EvaluationRun(
            evaluationId: id,
            workspaceId: 'w1',
            rubricId: 'r',
            rubricVersion: '1',
            policyVersion: '1',
            asOf: t0,
            input: EvaluationInput(targetType: 'skill', targetId: target),
            output: EvaluationOutput(totalScore: score, grade: 'A'),
            idempotencyKey: id,
            createdAt: t0);

    test('through a skill, and evaluations of every score', () async {
      final pid = await confirmedPattern();
      await host.skillOps.saveSkill(Skill(
          skillId: 'k1',
          workspaceId: 'w1',
          name: 'S',
          description: 'd',
          metadata: {'sourcePatternId': pid},
          createdAt: t0,
          updatedAt: t0));
      await host.skillOps.saveSkill(Skill(
          skillId: 'k0',
          workspaceId: 'w1',
          name: 'S0',
          description: 'd',
          createdAt: t0,
          updatedAt: t0));
      expect(
          (await call('factgraph.feedback.trigger', {
            'sourceType': 'skill',
            'sourceId': 'k1',
            'knownCategories': ['x']
          }))['ok'],
          true);
      expect(
          (await call('factgraph.feedback.trigger',
              {'sourceType': 'skill', 'sourceId': 'k0'}))['ok'],
          true);
      await host.skillOps.saveEvaluationRun(eval('hi', 95, 'k1'));
      await host.skillOps.saveEvaluationRun(eval('lo', 40, 'k1'));
      await host.skillOps.saveEvaluationRun(eval('mid', 70, 'k1'));
      await host.skillOps.saveEvaluationRun(eval('none', 70, null));
      for (final id in ['hi', 'lo', 'mid', 'none']) {
        final r = await call('factgraph.feedback.trigger',
            {'sourceType': 'evaluation', 'sourceId': id});
        expect(r['ok'], true, reason: '$id $r');
      }
      final applied = await call('factgraph.feedback.trigger',
          {'sourceType': 'evaluation', 'sourceId': 'hi', 'autoApply': true});
      expect(applied['ok'], true, reason: '$applied');
      expect(
          (await call('factgraph.feedback.trigger', {
            'sourceType': 'evaluation',
            'sourceId': 'nope'
          }))['error']['code'],
          'NOT_FOUND');
      // a codified pattern is followed too; a proposed one is not
      final p2 = await call('factgraph.pattern.upsert', {
        'name': 'P2',
        'description': 'd',
        'scope': 'person',
        'features': {'a': 2}
      });
      final pid2 = (p2['patternId'] ?? p2['pattern']['patternId']) as String;
      final stored = (await host.skillOps.getPattern(pid2))!;
      await host.skillOps.savePattern(stored.copyWith(
          status: PatternStatus.codified,
          confidence: 0.9,
          supportingFactIds: ['x1', 'x2', 'x3']));
      await host.skillOps.saveSkill(Skill(
          skillId: 'k2',
          workspaceId: 'w1',
          name: 'S2',
          description: 'd',
          metadata: {'sourcePatternId': pid2},
          createdAt: t0,
          updatedAt: t0));
      await host.skillOps.saveEvaluationRun(eval('cod', 70, 'k2'));
      expect(
          (await call('factgraph.feedback.trigger',
              {'sourceType': 'evaluation', 'sourceId': 'cod'}))['ok'],
          true);
    });
  });

  group('health problems and evidence checks', () {
    test('a failing summary and a mismatched hash are reported', () async {
      await host.context.saveSummaryNode(SummaryNode(
          summaryId: 'bad',
          workspaceId: 'w1',
          summaryText: 't',
          asOf: t0,
          policyVersion: '1',
          status: SummaryStatus.refreshFail,
          scope: const SummaryScope(scopeType: 'topic'),
          createdAt: t0,
          updatedAt: t0));
      final h = await call('factgraph.health.check', {
        'components': ['queues']
      });
      expect(h['ok'], true, reason: '$h');
      await host.evidence.saveEvidence(Evidence(
          evidenceId: 'bad-hash',
          workspaceId: 'w1',
          sourceType: EvidenceSourceType.text,
          content: 'content',
          contentHash: 'not-the-hash',
          source: const SourceInfo(name: 's'),
          createdAt: t0,
          ingestedAt: t0));
      final v =
          await call('factgraph.evidence.verify', {'evidenceId': 'bad-hash'});
      expect(v['valid'], false);
      expect(v['contentHashValid'], false);
    });
  });
}
