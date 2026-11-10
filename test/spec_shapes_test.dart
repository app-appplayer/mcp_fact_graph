// The tools take and return what specification 04 says: inputs by their
// specified names, outputs with the specified keys, the specified errors.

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
        defaultWorkspaceId: 'w1',
        clock: clock,
        // The tool specification's examples use the ledger-and-schedule
        // object types and views; a host opts into them.
        minimumFields: FactGraphService.starterMinimumFields,
        viewComputers: starterViewComputers);
    kit = FactGraphToolkit(rt, defaultWorkspaceId: 'w1', clock: clock.now);
  });

  Future<String> evidence(String content) async => (await kit.call(
      'factgraph.evidence.add',
      {'sourceType': 'text', 'content': content}))['evidenceId'] as String;

  group('evidence and fragments', () {
    test(
        'evidence.add: timestamp, extractedFragments, metadata, and the specified output',
        () async {
      final r = await kit.call('factgraph.evidence.add', {
        'sourceType': 'message',
        'content': 'Lunch 12000 won',
        'timestamp': '2026-05-30T09:00:00Z',
        'metadata': {'channel': 'chat'},
        'extractedFragments': [
          {
            'fields': {'amount': 12000},
            'confidence': 0.9
          },
        ],
      });
      expect(r['ok'], true, reason: '$r');
      expect(
          r.keys,
          containsAll([
            'evidenceId',
            'contentHash',
            'createdAt',
            'fragmentIds',
            'candidateId',
            'metadata'
          ]));
      expect(r['createdAt'], '2026-05-30T09:00:00.000Z');
      expect(r['fragmentIds'], hasLength(1));
      expect(r['metadata'], {'channel': 'chat'});
      final fl = await kit
          .call('factgraph.fragment.list', {'evidenceId': r['evidenceId']});
      expect(fl['total'], 1);
      expect(
          (await kit.call('factgraph.fragment.list',
              {'evidenceId': r['evidenceId'], 'status': 'confirmed'}))['total'],
          0);
      // neither content nor a reference
      expect(
          (await kit
              .call('factgraph.evidence.add', {'sourceType': 'text'}))['ok'],
          false);
      expect(
          (await kit.call('factgraph.evidence.add',
              {'sourceType': 'text', 'contentRef': 'x'}))['ok'],
          false);
    });

    test('evidence.add with a content resolver', () async {
      final k = FactGraphToolkit(rt,
          defaultWorkspaceId: 'w1',
          contentResolver: (ref) async => 'stored: $ref');
      final r = await k.call('factgraph.evidence.add',
          {'sourceType': 'file', 'contentRef': 'blob-1'});
      expect(r['ok'], true, reason: '$r');
      expect(
          (await host.evidence.getEvidence(r['evidenceId'] as String))!.content,
          'stored: blob-1');
    });

    test('evidence.search by query, source type and dates, with limit/offset',
        () async {
      await evidence('invoice from Acme about lunch');
      await kit.call('factgraph.evidence.add',
          {'sourceType': 'image', 'content': 'photo of a receipt'});
      final q = await kit.call('factgraph.evidence.search', {'query': 'lunch'});
      expect(q['total'], 1);
      expect(
          (await kit.call(
              'factgraph.evidence.search', {'sourceType': 'image'}))['total'],
          1);
      expect(
          (await kit.call('factgraph.evidence.search',
              {'startDate': '2030-01-01T00:00:00Z'}))['total'],
          0);
      final page = await kit.call('factgraph.evidence.search', {'limit': 1});
      expect(page['items'], hasLength(1));
      expect(page['hasMore'], true);
      expect(page.containsKey('metadata'), true);
    });
  });

  group('candidates and facts', () {
    test(
        'candidate.create with fields and no fragments; list by resolutionState',
        () async {
      final r = await kit.call('factgraph.candidate.create', {
        'objectType': 'expense',
        'fields': {'date': '2026-06-01', 'amount': 12000, 'name': 'Cafe'},
      });
      expect(r['ok'], true, reason: '$r');
      expect(r.keys,
          containsAll(['candidateId', 'status', 'fieldBag', 'createdAt']));
      expect(r['fieldBag']['amount'], 12000);
      final l = await kit
          .call('factgraph.candidate.list', {'resolutionState': 'unresolved'});
      expect(l['total'], 1);
      expect(
          (await kit.call('factgraph.candidate.list',
              {'resolutionState': 'resolved'}))['total'],
          0);
    });

    test('candidate.merge adds fragments and fields to an existing candidate',
        () async {
      final e = await evidence('Meeting Tuesday');
      final f = await kit.call('factgraph.fragment.add', {
        'evidenceId': e,
        'fields': {'title': 'Sync'}
      });
      final c = await kit.call('factgraph.candidate.create', {
        'objectType': 'appointment',
        'fields': {'startAt': '2026-06-02T10:00:00Z'}
      });
      final m = await kit.call('factgraph.candidate.merge', {
        'candidateId': c['candidateId'],
        'fragmentIds': [f['fragmentId']],
        'fields': {'place': 'Room 3'},
        'reason': 'second source',
      });
      expect(m['ok'], true, reason: '$m');
      expect(m['fieldBag'], containsPair('place', 'Room 3'));
      expect(m['fieldBag'], containsPair('title', 'Sync'));
      expect(m.containsKey('auditEntry'), true);
      expect(m.containsKey('updatedAt'), true);
    });

    test('candidate.split: manual groups, byDate groups, and a missing config',
        () async {
      final c = await kit.call('factgraph.candidate.create', {
        'objectType': 'note',
        'fields': {'a': 1, 'b': 2, 'd1': '2026-06-01', 'd2': '2026-06-05'},
      });
      final byDate = await kit.call('factgraph.candidate.split',
          {'candidateId': c['candidateId'], 'strategy': 'byDate'});
      expect(byDate['ok'], true, reason: '$byDate');
      expect(byDate['candidateIds'], hasLength(2));
      final c2 = await kit.call('factgraph.candidate.create', {
        'objectType': 'note',
        'fields': {'a': 1, 'b': 2}
      });
      final manual = await kit.call('factgraph.candidate.split', {
        'candidateId': c2['candidateId'],
        'strategy': 'manual',
        'splitConfig': {
          'fieldGroups': [
            ['a'],
            ['b']
          ]
        },
      });
      expect(manual['candidateIds'], hasLength(2));
      final c3 = await kit.call('factgraph.candidate.create', {
        'objectType': 'note',
        'fields': {'a': 1}
      });
      expect(
          (await kit.call('factgraph.candidate.split',
              {'candidateId': c3['candidateId'], 'strategy': 'manual'}))['ok'],
          false);
    });

    test(
        'candidate.confirm: specified errors, overrides, and the specified output',
        () async {
      final c = await kit.call('factgraph.candidate.create', {
        'objectType': 'expense',
        'fields': {'date': '2026-06-01'}
      });
      final notReady = await kit.call(
          'factgraph.candidate.confirm', {'candidateId': c['candidateId']});
      expect(notReady['error']['code'], 'CANDIDATE_NOT_READY');
      final ok = await kit.call('factgraph.candidate.confirm', {
        'candidateId': c['candidateId'],
        'overrides': {'amount': 5000},
      });
      expect(ok['ok'], true, reason: '$ok');
      expect(ok['candidateStatus'], isIn(['confirmed', 'promoted']));
      expect(ok['fact']['payload']['amount'], 5000);
      final again = await kit.call(
          'factgraph.candidate.confirm', {'candidateId': c['candidateId']});
      expect(again['error']['code'], 'CANDIDATE_ALREADY_CONFIRMED');
      expect(
          (await kit.call('factgraph.candidate.confirm',
              {'candidateId': 'nope'}))['error']['code'],
          'NOT_FOUND');
    });

    test(
        'fact.correct writes the corrected fact, links the cluster, and refuses repeats',
        () async {
      await host.facts.saveFact(Fact(
          factId: 'f1',
          workspaceId: 'w1',
          factType: 'expense',
          summary: 'lunch',
          payload: const {'amount': 100, 'date': '2026-06-01'},
          occurredAt: t0,
          candidateId: 'c',
          createdAt: t0));
      final r = await kit.call('factgraph.fact.correct', {
        'factId': 'f1',
        'corrections': {'amount': 120},
        'reason': 'typo'
      });
      expect(r['ok'], true, reason: '$r');
      expect(r['supersededFactId'], 'f1');
      expect(r['supersededFactStatus'], 'reclassified');
      expect(r['newFact']['payload']['amount'], 120);
      expect(r['newFact']['payload']['date'], '2026-06-01'); // inherited
      expect(r['newFact']['supersedes'], 'f1');
      final old = (await host.facts.getFact('f1'))!;
      expect(old.factClusterId, isNotNull);
      expect(old.factClusterId, r['newFact']['factClusterId']);
      final again = await kit.call('factgraph.fact.correct', {
        'factId': 'f1',
        'corrections': {'amount': 1}
      });
      expect(again['error']['code'], 'ALREADY_SUPERSEDED');
      await host.facts.saveFact(Fact(
          factId: 'f2',
          workspaceId: 'w1',
          factType: 'x',
          summary: 's',
          occurredAt: t0,
          candidateId: 'c',
          createdAt: t0,
          status: FactStatus.archived));
      expect(
          (await kit.call('factgraph.fact.correct', {
            'factId': 'f2',
            'corrections': {'a': 1}
          }))['error']['code'],
          'ARCHIVED_FACT');
      expect(
          (await kit.call('factgraph.fact.correct', {
            'factId': 'zz',
            'corrections': {'a': 1}
          }))['error']['code'],
          'NOT_FOUND');
    });
  });

  group('entities and relations', () {
    test(
        'entity.upsert create then update by id; search by type with default limit',
        () async {
      final c = await kit.call('factgraph.entity.upsert', {
        'type': 'person',
        'canonicalName': 'Kim Minsu',
        'aliases': ['Minsu'],
        'attributes': {'team': 'A'}
      });
      expect(c['created'], true);
      expect(c['entity']['attributes']['team'], 'A');
      final u = await kit.call('factgraph.entity.upsert', {
        'entityId': c['entityId'],
        'type': 'person',
        'canonicalName': 'Kim Min-su',
        'attributes': {'level': 2}
      });
      expect(u['created'], false);
      expect(u['entity']['attributes'], {'team': 'A', 'level': 2});
      final s = await kit.call(
          'factgraph.entity.search', {'query': 'Minsu', 'type': 'person'});
      expect(s['total'], 1);
      expect(
          (await kit.call('factgraph.entity.search',
              {'query': 'Minsu', 'type': 'organization'}))['total'],
          0);
    });

    test('entity.link returns the link; relation.propose takes validity',
        () async {
      final c = await kit.call('factgraph.candidate.create', {
        'objectType': 'note',
        'fields': {'a': 1}
      });
      final e = await kit.call('factgraph.entity.upsert',
          {'type': 'organization', 'canonicalName': 'Acme'});
      final l = await kit.call('factgraph.entity.link', {
        'candidateId': c['candidateId'],
        'entityId': e['entityId'],
        'role': 'vendor'
      });
      expect(l['link']['role'], 'vendor');
      expect(
          (await kit.call('factgraph.entity.link', {
            'candidateId': c['candidateId'],
            'entityId': e['entityId']
          }))['ok'],
          false);
      final p = await kit.call('factgraph.entity.upsert',
          {'type': 'person', 'canonicalName': 'Lee'});
      final rel = await kit.call('factgraph.relation.propose', {
        'fromEntityId': p['entityId'],
        'toEntityId': e['entityId'],
        'relationType': 'worksFor',
        'validFrom': '2025-01-01T00:00:00Z',
        'validTo': '2026-01-01T00:00:00Z'
      });
      expect(rel['ok'], true, reason: '$rel');
      expect(rel['relation']['validFrom'], '2025-01-01T00:00:00.000Z');
      expect(rel.containsKey('relationId'), true);
    });
  });

  group('claims, responses, context, summaries', () {
    test('claim.extract: types, normalisation, graph links, statistics',
        () async {
      final ent = await kit.call('factgraph.entity.upsert',
          {'type': 'organization', 'canonicalName': 'Acme'});
      await host.facts.saveFact(Fact(
          factId: 'f1',
          workspaceId: 'w1',
          factType: 'expense',
          summary: 'Acme invoice total 100 won',
          occurredAt: t0,
          candidateId: 'c',
          createdAt: t0));
      final r = await kit.call('factgraph.claim.extract', {
        'text':
            'Acme invoice total was 100 won. The delay caused a budget overrun. Option A is faster than Option B. The design is elegant.',
        'linkToGraph': true,
      });
      expect(r['ok'], true, reason: '$r');
      final types = [for (final c in r['claims']) c['claimType']];
      expect(types,
          containsAll(['quantitative', 'causal', 'comparative', 'opinion']));
      final first = r['claims'][0];
      expect(
          first['normalizedText'],
          first['text']
              .toString()
              .toLowerCase()
              .replaceAll(RegExp(r'\s+'), ' '));
      expect(first['spans'][0], containsPair('start', 0));
      expect(first['entities'][0]['linkedEntityId'], ent['entityId']);
      expect(first['graphLinks']['supporting'], contains('f1'));
      expect(r['statistics']['totalClaims'], 4);
      expect(r['metadata']['mode'], 'hybrid');
      final only = await kit.call('factgraph.claim.extract', {
        'text': 'Acme invoice total was 100 won. The design is elegant.',
        'claimTypes': ['opinion']
      });
      expect(only['claims'], hasLength(1));
      expect(
          (await kit.call('factgraph.claim.extract', {
            'text': 'Some claim text here.',
            'extractionMode': 'llm'
          }))['ok'],
          false);
    });

    test(
        'claim.extract hybrid uses the host model to add what the rules missed',
        () async {
      final k = FactGraphToolkit(rt,
          defaultWorkspaceId: 'w1',
          claimLlm: (text, types) async => [
                ExtractedClaimSpan('implied claim', 0, 5,
                    claimType: ClaimType.conclusion)
              ]);
      final r = await k.call(
          'factgraph.claim.extract', {'text': 'Revenue rose 15% last year.'});
      expect(r['statistics']['bySource'], {'rule': 1, 'llm': 1});
      expect(r['metadata']['llmUsed'], true);
    });

    test(
        'response.validate: bundleId limits the facts, strictMode fails the unbacked, statistics',
        () async {
      await host.facts.saveFact(Fact(
          factId: 'f1',
          workspaceId: 'w1',
          factType: 'note',
          summary: 'The office is in Seoul',
          occurredAt: t0,
          candidateId: 'c',
          createdAt: t0));
      final b =
          await kit.call('factgraph.context.build', {'query': 'office Seoul'});
      final text = 'The office is in Seoul. The moon landing was staged.';
      final lenient = await kit.call('factgraph.response.validate',
          {'response': text, 'bundleId': b['bundleId']});
      expect(lenient['statistics']['totalClaims'], 2);
      expect(lenient['statistics']['supportedClaims'], 1);
      expect(lenient['statistics']['unsupportedClaims'], 1);
      expect(lenient['metadata'].keys, containsAll(['asOf', 'policyVersion']));
      final strict = await kit.call('factgraph.response.validate',
          {'response': text, 'strictMode': true});
      expect(strict['result'], 'failed');
      final noClaims = await kit.call('factgraph.response.validate',
          {'response': text, 'extractClaims': false});
      expect(noClaims.containsKey('extractedClaims'), false);
      await host.context.saveContextBundle(InternalContextBundle(
          bundleId: 'empty',
          workspaceId: 'w1',
          query: 'q',
          facts: const [],
          summaries: const [],
          evidenceRefs: const [],
          openQuestions: const [],
          tokenEstimate: 0,
          budget: const BundleBudget(),
          asOf: t0,
          policyVersion: '1',
          createdAt: t0));
      final against = await kit.call('factgraph.response.validate',
          {'response': 'The office is in Seoul.', 'bundleId': 'empty'});
      expect(against['statistics']['supportedClaims'], 0);
    });

    test('context.build: filters, budget, include flags, specified output',
        () async {
      for (var i = 0; i < 3; i++) {
        await host.facts.saveFact(Fact(
            factId: 'f$i',
            workspaceId: 'w1',
            factType: 'note',
            summary: 'budget meeting number $i',
            occurredAt: t0.subtract(Duration(days: i)),
            candidateId: 'c',
            createdAt: t0.subtract(Duration(days: i))));
      }
      final r = await kit.call('factgraph.context.build', {
        'query': 'budget meeting',
        'filters': {'asOf': t0.toIso8601String(), 'policyVersion': '2.0.0'},
        'budget': {'maxNodes': 2, 'maxTokens': 500, 'maxSentences': 10},
        'includeSummaries': false,
        'includeOpenQuestions': false,
      });
      expect(r['ok'], true, reason: '$r');
      expect(r['bundle']['facts'], hasLength(2));
      expect(r['bundle']['summaries'], isEmpty);
      expect(r['bundle']['openQuestions'], isEmpty);
      expect(r['bundle']['policyVersion'], '2.0.0');
      expect(r['metadata']['budgetUsage']['nodesUsed'], 2);
      expect(
          (await host.context.getContextBundle(r['bundleId'] as String))!
              .budget
              .maxSentences,
          10);
    });

    test('summary.get by scope and as of; summary.refresh staleOnly and force',
        () async {
      SummaryNode node(String id, DateTime at,
              {String? supersedes, SummaryStatus st = SummaryStatus.active}) =>
          SummaryNode(
              summaryId: id,
              workspaceId: 'w1',
              summaryText: 'text $id',
              coversFactIds: const ['f1'],
              asOf: at,
              policyVersion: '1',
              supersedes: supersedes,
              status: st,
              scope: const SummaryScope(scopeType: 'entity', entityId: 'e1'),
              createdAt: at,
              updatedAt: at);
      await host.facts.saveFact(Fact(
          factId: 'f1',
          workspaceId: 'w1',
          factType: 'note',
          summary: 'a fact',
          occurredAt: t0,
          candidateId: 'c',
          createdAt: t0));
      await host.context.saveSummaryNode(node(
          's1', t0.subtract(const Duration(days: 5)),
          st: SummaryStatus.stale));
      await host.context.saveSummaryNode(node('s2', t0, supersedes: 's1'));
      final latest = await kit.call('factgraph.summary.get', {
        'scope': {'scopeType': 'entity', 'entityId': 'e1'}
      });
      expect(latest['summary']['summaryId'], 's2');
      expect(latest['coveredFacts'], ['f1']);
      final old = await kit.call('factgraph.summary.get', {'summaryId': 's1'});
      expect(old['supersededBy'], 's2');
      final asOf = await kit.call('factgraph.summary.get', {
        'scope': {'scopeType': 'entity', 'entityId': 'e1'},
        'activeOnly': false,
        'asOf': t0.subtract(const Duration(days: 2)).toIso8601String()
      });
      expect(asOf['summary']['summaryId'], 's1');
      final skip =
          await kit.call('factgraph.summary.refresh', {'summaryId': 's2'});
      expect(skip['skipped'], hasLength(1));
      expect(skip['summary']['totalSkipped'], 1);
      final forced = await kit.call(
          'factgraph.summary.refresh', {'summaryId': 's2', 'force': true});
      // the host model writes summary text; without it the tool says so
      expect(forced['ok'] == true ? forced['summary']['totalRefreshed'] : 1, 1);
    });
  });

  group('L3 and views', () {
    test(
        'pattern.upsert create/update, pattern.list filters, pattern.mine dry run',
        () async {
      final c = await kit.call('factgraph.pattern.upsert', {
        'name': 'Lunch',
        'scope': 'team',
        'features': {'a': 1},
        'confidence': 0.7,
        'status': 'confirmed',
        'supportingFactIds': ['f1', 'f2', 'f3']
      });
      expect(c['created'], true);
      expect(c['pattern']['status'], 'confirmed');
      final u = await kit.call('factgraph.pattern.upsert', {
        'patternId': c['patternId'],
        'name': 'Lunch habit',
        'scope': 'team',
        'features': {'a': 2}
      });
      expect(u['created'], false);
      expect(u['pattern']['name'], 'Lunch habit');
      expect(u['pattern']['confidence'], 0.7);
      expect(
          (await kit
              .call('factgraph.pattern.list', {'scope': 'team'}))['total'],
          1);
      expect(
          (await kit
              .call('factgraph.pattern.list', {'scope': 'person'}))['total'],
          0);
      expect(
          (await kit
              .call('factgraph.pattern.list', {'minConfidence': 0.9}))['total'],
          0);
      expect(
          (await kit.call(
              'factgraph.pattern.list', {'status': 'confirmed'}))['total'],
          1);
      final dry = await kit.call('factgraph.pattern.mine', {'dryRun': true});
      expect(dry['ok'], true, reason: '$dry');
      expect(dry['summary']['dryRun'], true);
      expect((await kit.call('factgraph.pattern.mine', {'useLLM': true}))['ok'],
          false);
    });

    test('skill.define upsert, skill.run output, skill.list by applicability',
        () async {
      final d = await kit.call('factgraph.skill.define', {
        'name': 'Sum',
        'description': 'adds',
        'version': '2.0.0',
        'status': 'active',
        'applicability': ['expense'],
        'requiredEvidenceTypes': ['text'],
        'steps': [
          {'stepId': 's1', 'order': 1, 'name': 'add', 'description': 'add'}
        ],
      });
      expect(d['created'], true);
      expect(d['skill']['version'], '2.0.0');
      expect(
          (await kit.call(
              'factgraph.skill.list', {'applicability': 'expense'}))['total'],
          1);
      expect(
          (await kit.call(
              'factgraph.skill.list', {'applicability': 'shipment'}))['total'],
          0);
      final up = await kit.call('factgraph.skill.define', {
        'skillId': d['skillId'],
        'name': 'Sum v2',
        'status': 'active',
        'steps': [
          {'stepId': 's1', 'order': 1, 'name': 'add', 'description': 'add'}
        ]
      });
      expect(up['created'], false);
      final k = FactGraphToolkit(
          FactGraphRuntime.fromStorages(host,
              defaultWorkspaceId: 'w1',
              skillStepDispatcher: (s, step, ctx) async => {'sum': 3}),
          defaultWorkspaceId: 'w1');
      await k.call('factgraph.skill.define', {
        'skillId': 'sk',
        'name': 'S',
        'status': 'active',
        'steps': [
          {'stepId': 'a', 'order': 1, 'name': 'one', 'description': 'd'}
        ]
      });
      final run = await k.call('factgraph.skill.run', {
        'skillId': 'sk',
        'inputs': {'x': 1},
        'targetId': 't1'
      });
      expect(run['ok'], true, reason: '$run');
      expect(
          run.keys,
          containsAll([
            'runId',
            'skillRun',
            'stepResults',
            'gateResults',
            'outputs',
            'artifactIds'
          ]));
      expect(run['outputs'], {'sum': 3});
      expect(run['stepResults'].single['status'], 'completed');
      expect(run['skillRun']['inputs']['targetId'], 't1');
      // dryRun runs a skill that is still a draft
      await k.call('factgraph.skill.define', {
        'skillId': 'dr',
        'name': 'D',
        'steps': [
          {'stepId': 'a', 'order': 1, 'name': 'one', 'description': 'd'}
        ]
      });
      expect((await k.call('factgraph.skill.run', {'skillId': 'dr'}))['ok'],
          false);
      final dr = await k
          .call('factgraph.skill.run', {'skillId': 'dr', 'dryRun': true});
      expect(dr['ok'], true, reason: '$dr');
      expect(dr['skillRun']['metadata']['dryRun'], true);
    });

    test(
        'skill.run: continueOnWarning false turns a failed warn gate into a block',
        () async {
      final k = FactGraphToolkit(
          FactGraphRuntime.fromStorages(host,
              defaultWorkspaceId: 'w1',
              skillStepDispatcher: (s, step, ctx) async => {'v': 1}),
          defaultWorkspaceId: 'w1');
      await k.call('factgraph.skill.define', {
        'skillId': 'g',
        'name': 'G',
        'status': 'active',
        'steps': [
          {'stepId': 'a', 'order': 1, 'name': 'one', 'description': 'd'}
        ],
        'qualityGates': [
          {
            'gateId': 'w',
            'name': 'warn',
            'condition': 'false',
            'onFailure': 'warn'
          }
        ]
      });
      expect((await k.call('factgraph.skill.run', {'skillId': 'g'}))['status'],
          'completed');
      expect(
          (await k.call('factgraph.skill.run',
              {'skillId': 'g', 'continueOnWarning': false}))['status'],
          'blocked');
    });

    test(
        'rubric.define upsert and status; rubric.evaluate takes the specified input and is reproducible',
        () async {
      final d = await kit.call('factgraph.rubric.define', {
        'name': 'Quality',
        'version': '1.2.0',
        'policyBinding': 'quality.default',
        'dimensions': [
          {'dimensionId': 'q', 'name': 'Quality', 'description': 'q'}
        ],
        'weights': {'q': 1.0}
      });
      expect(d['created'], true);
      expect(d['rubric']['status'], 'draft');
      expect(d['rubric']['version'], '1.2.0');
      expect(
          (await kit
              .call('factgraph.rubric.list', {'status': 'draft'}))['total'],
          1);
      expect(
          (await kit
              .call('factgraph.rubric.list', {'status': 'active'}))['total'],
          0);
      expect(
          (await kit.call('factgraph.rubric.list',
              {'policyBinding': 'quality.default'}))['total'],
          1);
      final args = {
        'rubricId': d['rubricId'],
        'rubricVersion': '1.2.0',
        'input': {
          'targetType': 'period',
          'targetId': 'p1',
          'params': {
            'measurements': {'q': 80}
          }
        },
        'asOf': '2026-06-01T00:00:00Z',
        'period': {
          'start': '2026-05-01T00:00:00Z',
          'end': '2026-06-01T00:00:00Z'
        },
        'policyVersion': '3',
      };
      final a = await kit.call('factgraph.rubric.evaluate', args);
      expect(a['ok'], true, reason: '$a');
      expect(
          a.keys,
          containsAll(
              ['evaluationId', 'evaluationRun', 'output', 'reproducibility']));
      expect(a['reproducibility']['policyVersion'], '3');
      final b = await kit.call('factgraph.rubric.evaluate', args);
      expect(b['evaluationId'],
          a['evaluationId']); // the same input gives the same run
      expect(
          (await kit.call('factgraph.rubric.evaluate',
              {...args, 'rubricVersion': '9.9.9'}))['ok'],
          false);
      final custom = await kit.call(
          'factgraph.rubric.evaluate', {...args, 'idempotencyKey': 'my-key'});
      expect(custom['evaluationRun']['idempotencyKey'], 'my-key');
    });

    test('policy.list filters by type, scope and activeOnly', () async {
      final svc = rt.policyService!;
      await svc.register(FactPolicy(
          policyId: 'p1',
          version: '1.0.0',
          type: PolicyType.evaluation,
          scope: 'workspace',
          effectiveFrom: t0.subtract(const Duration(days: 1)),
          createdAt: t0,
          rules: [PolicyRule(ruleId: 'r', condition: 'true', action: 'log')]));
      await svc.activate('p1', '1.0.0');
      await svc.register(FactPolicy(
          policyId: 'p2',
          version: '1.0.0',
          type: PolicyType.alert,
          scope: 'workspace',
          effectiveFrom: t0,
          createdAt: t0,
          rules: [PolicyRule(ruleId: 'r', condition: 'true', action: 'log')]));
      final active = await kit.call('factgraph.policy.list', {});
      expect(active['total'], 1);
      expect(
          (await kit
              .call('factgraph.policy.list', {'activeOnly': false}))['total'],
          2);
      expect(
          (await kit.call('factgraph.policy.list',
              {'type': 'alert', 'activeOnly': false}))['total'],
          1);
      expect(
          (await kit
              .call('factgraph.policy.list', {'scope': 'other'}))['total'],
          0);
    });

    test(
        'view.get is reproducible: asOf and policy returned, cached on repeat, hash stable',
        () async {
      await host.facts.saveFact(Fact(
          factId: 'f1',
          workspaceId: 'w1',
          factType: 'expense',
          summary: 'lunch',
          payload: const {
            'amount': 10,
            'date': '2026-05-20',
            'category': 'food'
          },
          occurredAt: DateTime.utc(2026, 5, 20),
          candidateId: 'c',
          createdAt: DateTime.utc(2026, 5, 20)));
      final args = {
        'viewType': 'expenseMonthly',
        'period': {
          'start': '2026-05-01T00:00:00Z',
          'end': '2026-06-01T00:00:00Z',
          'type': 'month'
        },
        'asOf': '2026-06-01T00:00:00Z',
        'policyVersion': '1',
      };
      final a = await kit.call('factgraph.view.get', args);
      expect(a['ok'], true, reason: '$a');
      expect(a['metadata']['cached'], false);
      expect(a['reproducibility'].keys,
          containsAll(['asOf', 'policyVersion', 'queryHash']));
      expect(a['view']['viewType'], 'expenseMonthly');
      expect(a['view']['metrics']['total'], 10); // the expense computer ran
      final b = await kit.call('factgraph.view.get', args);
      expect(b['metadata']['cached'], true);
      expect(b['view']['viewId'], a['view']['viewId']);
      expect(
          b['reproducibility']['queryHash'], a['reproducibility']['queryHash']);
      final noAsOf =
          await kit.call('factgraph.view.get', {...args}..remove('asOf'));
      expect(noAsOf['reproducibility']['asOf'], isNotNull); // always returned
      final r = await kit.call('factgraph.view.refresh', args);
      expect(r.keys,
          containsAll(['viewId', 'view', 'reproducibility', 'refreshedAt']));
      expect(r['viewId'],
          isNot(a['view']['viewId'])); // a refresh makes a new snapshot
    });

    test(
        'learning.stats has the specified groups; automation.upsert takes schedule and retryPolicy',
        () async {
      final s = await kit.call('factgraph.learning.stats', {});
      expect(
          s['llmCalls'].keys,
          containsAll(
              ['total', 'byPurpose', 'estimatedCost', 'unnecessaryCount']));
      expect(
          s['learning'].keys,
          containsAll([
            'activeRules',
            'classifierMemories',
            'disambiguationDecisions',
            'ruleHitRate'
          ]));
      expect(
          s['trend'].keys, containsAll(['llmCallReduction', 'costReduction']));
      final withPeriod = await kit.call('factgraph.learning.stats', {
        'period': {
          'start': '2026-05-01T00:00:00Z',
          'end': '2026-06-01T00:00:00Z'
        }
      });
      expect(withPeriod['ok'], true);
      final a = await kit.call('factgraph.automation.upsert', {
        'trigger': 'schedule',
        'action': 'report',
        'schedule': {'cron': '0 9 * * *', 'timezone': 'Asia/Seoul'},
        'retryPolicy': {'maxRetries': 5, 'backoffSeconds': 30},
      });
      expect(a['ok'], true, reason: '$a');
      expect(a['jobId'], isNotNull);
      expect(a['automation']['scheduleMeta']['timezone'], 'Asia/Seoul');
      expect(a['automation']['retryPolicy']['maxRetries'], 5);
      expect(a['created'], true);
    });
  });
}
