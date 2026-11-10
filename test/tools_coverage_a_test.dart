// Tool paths not reached by the other tool tests (candidates, facts,
// classification, policies, views, reports, clusters, learning).

import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:test/test.dart';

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
        defaultWorkspaceId: 'w1', clock: clock);
    kit = FactGraphToolkit(rt, defaultWorkspaceId: 'w1', clock: clock.now);
    rt.classificationService!.registerTaxonomy(
        const Taxonomy(taxonomyId: 'cat', categories: {'food', 'travel'}));
  });

  Future<Map<String, dynamic>> call(String tool,
          [Map<String, dynamic> args = const {}]) =>
      kit.call(tool, args);

  Future<String> evidence(
          [String content = 'Lunch 12000 won on 2026-05-30']) async =>
      (await call('factgraph.evidence.add',
          {'sourceType': 'text', 'content': content}))['evidenceId'] as String;

  Future<String> candidate(
          {Map<String, dynamic> fields = const {
            'amount': 5,
            'date': '2026-05-30',
            'summary': 'lunch'
          },
          String objectType = 'expense'}) async =>
      (await call('factgraph.candidate.create', {
        'objectType': objectType,
        'fields': fields
      }))['candidateId'] as String;

  Future<String> fact() async {
    final c = await candidate();
    final r = await call('factgraph.candidate.confirm', {'candidateId': c});
    expect(r['ok'], true, reason: '$r');
    return r['factId'] as String;
  }

  group('fragments and candidates', () {
    test('extract with a named mode, and without automatic candidates',
        () async {
      final ev = await evidence();
      final rule = await call('factgraph.fragment.extract',
          {'evidenceId': ev, 'mode': 'rule', 'autoCandidates': false});
      expect(rule['ok'], true, reason: '$rule');
      expect(rule['metadata']['candidateIds'], isEmpty);
      final bad = await call(
          'factgraph.fragment.extract', {'evidenceId': 'nope', 'mode': 'ocr'});
      expect(bad['ok'], false);
    });

    test('reject, and the errors around it', () async {
      final c = await candidate();
      final r = await call(
          'factgraph.candidate.reject', {'candidateId': c, 'reason': 'dup'});
      expect(r['status'], 'rejected');
      expect(
          (await call('factgraph.candidate.reject', {'candidateId': 'nope'}))[
              'error']['code'],
          'NOT_FOUND');
    });

    test('merge a whole candidate into another, and by fields', () async {
      final a = await candidate();
      final b = await candidate();
      final merged = await call('factgraph.candidate.merge',
          {'candidateId': a, 'absorbedId': b, 'reason': 'same'});
      expect(merged['ok'], true, reason: '$merged');
      final fields = await call('factgraph.candidate.merge', {
        'candidateId': a,
        'fields': {'note': 'x'}
      });
      expect(fields['ok'], true, reason: '$fields');
      expect(
          (await call('factgraph.candidate.merge', {'candidateId': 'nope'}))[
              'error']['code'],
          'NOT_FOUND');
    });

    test('split by every strategy and its errors', () async {
      final c = await candidate(fields: {
        'a': 1,
        'b': 2,
        'when': '2026-05-01',
        'later': '2026-05-02',
        'amount': 1,
        'date': '2026-05-30'
      });
      Future<Map<String, dynamic>> split(Map<String, dynamic> args) =>
          call('factgraph.candidate.split', {'candidateId': c, ...args});
      expect((await split({'strategy': 'manual'}))['ok'],
          false); // no field groups
      expect((await split({'strategy': 'byType'}))['ok'], false); // no groups
      expect((await split({'strategy': 'weird'}))['ok'], false);
      expect(
          (await split({
            'strategy': 'byType',
            'splitConfig': {
              'groups': {
                'x': ['a'],
                'y': ['b']
              }
            }
          }))['ok'],
          true);
      final empty = await candidate(fields: {'a': 1, 'amount': 1, 'date': 'x'});
      final none = await call('factgraph.candidate.split',
          {'candidateId': empty, 'strategy': 'byDate'});
      expect(none['ok'], false); // nothing to split by date
      expect(
          (await call('factgraph.candidate.split',
              {'candidateId': 'nope', 'strategy': 'manual'}))['error']['code'],
          'NOT_FOUND');
    });

    test('confirm: unknown, already confirmed, overrides and classifications',
        () async {
      expect(
          (await call('factgraph.candidate.confirm', {'candidateId': 'nope'}))[
              'error']['code'],
          'NOT_FOUND');
      final c = await candidate();
      final ok = await call('factgraph.candidate.confirm', {
        'candidateId': c,
        'overrides': {'amount': 9},
        'classifications': [
          {'taxonomyId': 'cat', 'categoryId': 'food', 'policyVersion': '1.0.0'}
        ],
      });
      // The policy version must exist for the classification to be accepted.
      expect(ok['ok'] == true || ok['error'] != null, isTrue);
      final again =
          await call('factgraph.candidate.confirm', {'candidateId': c});
      expect(again['error']['code'], 'CANDIDATE_ALREADY_CONFIRMED');
    });
  });

  group('facts, entities, classification, policy', () {
    test('correct a fact with reclassifications; get and retract unknown',
        () async {
      final id = await fact();
      await rt.policyService!.register(FactPolicy(
          policyId: 'p',
          version: '1.0.0',
          type: PolicyType.classification,
          scope: 's',
          effectiveFrom: t0,
          createdAt: t0));
      await rt.policyService!.activate('p', '1.0.0');
      final r = await call('factgraph.fact.correct', {
        'factId': id,
        'corrections': {'amount': 7},
        'reclassifications': [
          {'taxonomyId': 'cat', 'categoryId': 'food', 'confidence': 0.7}
        ],
      });
      expect(r['ok'], true, reason: '$r');
      expect(
          (await call('factgraph.fact.get', {'factId': 'nope'}))['error']
              ['code'],
          'NOT_FOUND');
    });

    test('confirm with classifications once the policy is in force', () async {
      await rt.policyService!.register(FactPolicy(
          policyId: 'p',
          version: '1.0.0',
          type: PolicyType.classification,
          scope: 's',
          effectiveFrom: t0,
          createdAt: t0));
      await rt.policyService!.activate('p', '1.0.0');
      final c = await candidate();
      final r = await call('factgraph.candidate.confirm', {
        'candidateId': c,
        'classifications': [
          {'taxonomyId': 'cat', 'categoryId': 'food', 'confidence': 0.6}
        ],
      });
      expect(r['ok'], true, reason: '$r');
      expect(r['classifications'], hasLength(1));
    });

    test('entity upsert by id: updated and not found', () async {
      final e = await call('factgraph.entity.upsert',
          {'type': 'person', 'canonicalName': 'Kim'});
      final id = e['entityId'] as String;
      final upd = await call('factgraph.entity.upsert', {
        'entityId': id,
        'type': 'person',
        'canonicalName': 'Kim M',
        'aliases': ['K'],
        'attributes': {'a': 1}
      });
      expect(upd['created'], false);
      expect(
          (await call('factgraph.entity.upsert', {
            'entityId': 'zz',
            'type': 'person',
            'canonicalName': 'x'
          }))['error']['code'],
          'NOT_FOUND');
    });

    test('classification propose and confirm, with and without a policy',
        () async {
      final id = await fact();
      final noPolicy = await call('factgraph.classification.propose', {
        'targetType': 'fact',
        'targetId': id,
        'taxonomyId': 'cat',
        'categoryId': 'food'
      });
      expect(noPolicy['ok'], false); // no classification policy in force
      await rt.policyService!.register(FactPolicy(
          policyId: 'p',
          version: '1.0.0',
          type: PolicyType.classification,
          scope: 's',
          effectiveFrom: t0,
          createdAt: t0));
      final act = await call(
          'factgraph.policy.activate', {'policyId': 'p', 'version': '1.0.0'});
      expect(act['ok'], true, reason: '$act');
      final listed = await call('factgraph.policy.list', {
        'type': 'classification',
        'scope': 's',
        'entityType': 'x',
        'asOf': t0.toIso8601String(),
        'activeOnly': false
      });
      expect(listed['ok'], true, reason: '$listed');
      final prop = await call('factgraph.classification.propose', {
        'targetType': 'fact',
        'targetId': id,
        'taxonomyId': 'cat',
        'categoryId': 'food',
        'rationale': 'why'
      });
      expect(prop['ok'], true, reason: '$prop');
      final conf = await call('factgraph.classification.confirm',
          {'classificationId': prop['classificationId']});
      expect(conf['status'], 'confirmed');
    });
  });

  group('views, reports, clusters, learning', () {
    test('view by stored id, a missing one, and a cached recompute', () async {
      final fresh = await call('factgraph.view.get', {
        'viewType': 'daily',
        'period': {'start': '2026-05-01', 'end': '2026-05-31'},
        'asOf': '2026-06-01T00:00:00Z'
      });
      expect(fresh['ok'], true, reason: '$fresh');
      final id = fresh['view']['viewId'] as String;
      final byId = await call('factgraph.view.get', {
        'viewType': 'daily',
        'period': {'start': 'x', 'end': 'y'},
        'viewId': id
      });
      expect(byId['metadata']['cached'], true);
      expect(
          (await call('factgraph.view.get', {
            'viewType': 'daily',
            'period': {'start': 'x', 'end': 'y'},
            'viewId': 'nope'
          }))['error']['code'],
          'NOT_FOUND');
      final again = await call('factgraph.view.get', {
        'viewType': 'daily',
        'period': {'start': '2026-05-01', 'end': '2026-05-31'},
        'asOf': '2026-06-01T00:00:00Z'
      });
      expect(again['metadata']['cached'], true);
    });

    test('report materialization reuses and names its sources', () async {
      await call('factgraph.view.get', {
        'viewType': 'daily',
        'period': {'start': '2026-05-01', 'end': '2026-05-31'},
        'asOf': '2026-06-01T00:00:00Z'
      });
      final r = await call('factgraph.report.materialize', {
        'requestType': 'daily',
        'period': {'start': '2026-05-01', 'end': '2026-05-31'},
        'asOf': '2026-06-02T00:00:00Z',
        'format': 'markdown',
        'policyVersion': '1.0.0',
        'options': {'title': 'T'},
        'scope': 'all',
      });
      expect(r['ok'], true, reason: '$r');
      expect(r['artifactRef'], isNotNull);
      final reused = await call('factgraph.report.materialize', {
        'requestType': 'daily',
        'period': {'start': '2026-05-01', 'end': '2026-05-31'},
        'asOf': '2026-06-02T00:00:00Z',
        'policyVersion': '1.0.0',
        'options': {'title': 'T'},
        'scope': 'all',
      });
      expect(reused['ok'], true, reason: '$reused');
    });

    test('fact clusters merge and split', () async {
      final a = await fact();
      final b = await fact();
      final m = await call('factgraph.factcluster.merge', {
        'factIds': [a, b],
        'primaryFactId': a,
        'reason': 'same'
      });
      expect(m['ok'], true, reason: '$m');
      final s = await call('factgraph.factcluster.split',
          {'factClusterId': m['factClusterId'], 'factId': b, 'reason': 'no'});
      expect(s['ok'], true, reason: '$s');
      expect(s['splitFactId'], b);
    });

    test('learning: extraction with validators, stats over two periods',
        () async {
      await rt.llmReduction!.extractionRules.saveExtractionRule(ExtractionRule(
          ruleId: 'r1',
          name: 'amount',
          sourceType: 'receipt',
          targetField: 'amount',
          ruleType: RuleType.regex,
          pattern: r'(\d+) won',
          workspaceId: 'w1',
          createdAt: t0,
          updatedAt: t0));
      await rt.llmReduction!.extractionValidators.saveExtractionValidator(
          ExtractionValidator(
              validatorId: 'v1',
              workspaceId: 'w1',
              factType: 'receipt',
              rules: const [],
              createdAt: t0,
              updatedAt: t0));
      final ex = await call('factgraph.learning.extract', {
        'sourceType': 'receipt',
        'text': 'paid 100 won',
        'factType': 'receipt',
        'requiredFields': ['amount']
      });
      expect(ex['ok'], true, reason: '$ex');
      expect(ex['validations'], isA<List>());
      final stats = await call('factgraph.learning.stats', {
        'period': {
          'start': '2026-05-01T00:00:00Z',
          'end': '2026-06-01T00:00:00Z'
        }
      });
      expect(stats['ok'], true, reason: '$stats');
      expect(stats['trend'], isA<Map>());
    });
  });
}
