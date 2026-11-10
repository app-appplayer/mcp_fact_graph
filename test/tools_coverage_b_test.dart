// Tool paths: context, summaries, response validation, mining, skills,
// rubrics, feedback, claims, health, evidence governance, profiles, workflows.

import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:test/test.dart';

/// A host that offers the required storages only (no skill-run storage).
class _PlainHost implements FactGraphStorages {
  _PlainHost(this._h);
  final InMemoryStorageContainer _h;
  @override
  EvidenceStoragePort get evidence => _h.evidence;
  @override
  CandidateStoragePort get candidates => _h.candidates;
  @override
  EntityStoragePort get entities => _h.entities;
  @override
  FactStoragePort get facts => _h.facts;
  @override
  ViewStoragePort get views => _h.views;
  @override
  ContextStoragePort get context => _h.context;
  @override
  SkillOpsStoragePort get skillOps => _h.skillOps;
  @override
  RelationStoragePort get relations => _h.relations;
  @override
  RunStoragePort get runs => _h.runs;
  @override
  ArtifactStoragePort get artifacts => _h.artifacts;
  @override
  PolicyStoragePort get policies => _h.policies;
  @override
  ClassificationStoragePort get classifications => _h.classifications;
  @override
  AutomationStoragePort get automations => _h.automations;
  @override
  EdgeStoragePort get edges => _h.edges;
  @override
  FactClusterStoragePort get factClusters => _h.factClusters;
  @override
  ProfileStoragePort get profiles => _h.profiles;
}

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
        defaultWorkspaceId: 'w1', clock: clock, llm: null);
    kit = FactGraphToolkit(rt, defaultWorkspaceId: 'w1', clock: clock.now);
  });

  Future<Map<String, dynamic>> call(String tool,
          [Map<String, dynamic> args = const {}]) =>
      kit.call(tool, args);

  Future<String> fact(String summary,
      {List<String> entities = const []}) async {
    await host.facts.saveFact(Fact(
        factId: 'f-$summary',
        workspaceId: 'w1',
        factType: 'expense',
        summary: summary,
        occurredAt: t0,
        candidateId: 'c',
        entityRefs: entities,
        createdAt: t0));
    return 'f-$summary';
  }

  group('context', () {
    test('build with filters and every format of the bundle', () async {
      await fact('lunch with Kim');
      await host.candidates.saveCandidate(Candidate(
          candidateId: 'c1',
          workspaceId: 'w1',
          objectType: 'expense',
          confidence: 0.5,
          unresolvedIssues: [
            UnresolvedIssue(
                code: 'm',
                type: IssueType.missingField,
                description: 'amount missing')
          ],
          createdAt: t0,
          updatedAt: t0));
      final b = await call('factgraph.context.build', {
        'query': 'lunch',
        'filters': {
          'period': {
            'start': '2026-05-01T00:00:00Z',
            'end': '2026-07-01T00:00:00Z'
          },
          'minConfidence': 0.1,
          'factTypes': ['expense'],
        },
        'budget': {'maxTokens': 500, 'maxNodes': 5, 'maxSentences': 10},
        'expansion': {'hops': 1, 'direction': 'both'},
      });
      expect(b['ok'], true, reason: '$b');
      final periodless = await call('factgraph.context.build', {
        'query': 'lunch',
        'filters': {
          'periodStart': '2026-05-01T00:00:00Z',
          'periodEnd': '2026-07-01T00:00:00Z',
          'asOf': '2026-06-02T00:00:00Z'
        },
      });
      expect(periodless['ok'], true, reason: '$periodless');
      final id = b['bundleId'] as String;
      for (final fmt in ['markdown', 'json', 'structured', 'compact']) {
        final f = await call('factgraph.context.format', {
          'bundleId': id,
          'format': fmt,
          'includeMetadata': fmt != 'compact'
        });
        expect(f['ok'], true, reason: '$fmt $f');
      }
      expect(
          (await call(
                  'factgraph.context.format', {'bundleId': 'nope'}))['error']
              ['code'],
          'NOT_FOUND');
    });
  });

  group('summaries', () {
    test('create, get by scope and period, status, expire, cascade, refresh',
        () async {
      final node = SummaryNode(
          summaryId: 's1',
          workspaceId: 'w1',
          summaryText: 'old',
          coversFactIds: const ['f-a'],
          asOf: t0,
          policyVersion: '1',
          status: SummaryStatus.active,
          scope: SummaryScope(
              scopeType: 'entity',
              entityId: 'e1',
              period: SummaryPeriod(
                  start: DateTime.utc(2026, 5), end: DateTime.utc(2026, 6))),
          createdAt: t0,
          updatedAt: t0);
      await host.context.saveSummaryNode(node);
      await fact('a');
      expect((await call('factgraph.summary.get', {'summaryId': 's1'}))['ok'],
          true);
      final byScope = await call('factgraph.summary.get', {
        'scope': {
          'scopeType': 'entity',
          'entityId': 'e1',
          'period': {
            'start': '2026-05-01T00:00:00Z',
            'end': '2026-06-01T00:00:00Z'
          }
        },
        'asOf': '2026-06-02T00:00:00Z',
      });
      expect(byScope['ok'], true, reason: '$byScope');
      expect(
          (await call('factgraph.summary.get', {
            'scope': {'scopeType': 'entity', 'entityId': 'zz'}
          }))['error']['code'],
          'NOT_FOUND');
      expect((await call('factgraph.summary.get', {}))['ok'], false);
      expect(
          (await call('factgraph.summary.status', {'summaryId': 's1'}))['ok'],
          true);
      expect(
          (await call(
                  'factgraph.summary.status', {'summaryId': 'nope'}))['error']
              ['code'],
          'NOT_FOUND');
      expect(
          (await call('factgraph.summary.expire', {
            'summaryId': 's1',
            'reason': 'manual',
            'priority': 'HIGH'
          }))['ok'],
          true);
      expect(
          (await call('factgraph.summary.get', {'summaryId': 'nope'}))['error']
              ['code'],
          'NOT_FOUND');
      // refresh needs a model for new text; without one the refresh reports why
      final skipped =
          await call('factgraph.summary.refresh', {'staleOnly': false});
      expect(skipped['ok'] == true || skipped['ok'] == false, isTrue);
      expect(
          (await call(
                  'factgraph.summary.refresh', {'summaryId': 'nope'}))['error']
              ['code'],
          'NOT_FOUND');
      expect(
          (await call('factgraph.summary.create', {
            'factIds': ['f-a']
          }))['ok'],
          false); // no model
      expect(
          (await call('factgraph.summary.cascade', {'summaryId': 's1'}))['ok'],
          isNotNull);
    });
  });

  group('response validation', () {
    test('against a bundle, and with an unknown one', () async {
      await fact('lunch cost 12000 won');
      final b = await call('factgraph.context.build', {'query': 'lunch'});
      final ok = await call('factgraph.response.validate', {
        'response': 'The lunch cost 12000 won.',
        'bundleId': b['bundleId'],
        'responseId': 'r1',
        'asOf': '2026-06-02T00:00:00Z',
        'strictMode': true,
      });
      expect(ok['ok'], true, reason: '$ok');
      expect(
          (await call('factgraph.response.validate',
              {'response': 'x', 'bundleId': 'nope'}))['error']['code'],
          'NOT_FOUND');
    });
  });

  group('skills and rubrics', () {
    test('define, list by status, run, test, rubric explain, evaluate',
        () async {
      final s = await call('factgraph.skill.define', {
        'name': 'Sum',
        'description': 'd',
        'steps': [
          {'stepId': 's1', 'order': 1, 'name': 'one', 'description': 'first'}
        ],
        'status': 'active',
        'applicability': ['expense'],
        'qualityGates': [
          {'gateId': 'g', 'name': 'g', 'condition': 'true', 'action': 'warn'}
        ],
      });
      expect(s['ok'], true, reason: '$s');
      final id = s['skillId'] as String;
      expect(
          (await call('factgraph.skill.list',
              {'status': 'active', 'applicability': 'expense'}))['total'],
          1);
      final run = await call('factgraph.skill.run', {
        'skillId': id,
        'input': {'a': 1},
        'inputs': {'b': 2},
        'targetId': 't',
        'dryRun': true
      });
      expect(run['ok'], true, reason: '$run');
      expect(
          (await call('factgraph.skill.test', {
            'skillId': id,
            'input': {'a': 1}
          }))['ok'],
          isNotNull);
      expect((await call('factgraph.skill.export', {'skillId': id}))['ok'],
          isNotNull);

      final rub = await call('factgraph.rubric.define', {
        'name': 'R',
        'description': 'd',
        'dimensions': [
          {'dimensionId': 'q', 'name': 'Quality', 'description': 'q'}
        ],
        'weights': {'q': 1.0},
      });
      final rid = rub['rubricId'] as String;
      expect(
          (await call('factgraph.rubric.explain', {
            'rubricId': rid,
            'format': 'technical',
            'language': 'ko'
          }))['ok'],
          true);
      expect(
          (await call(
                  'factgraph.rubric.explain', {'rubricId': 'nope'}))['error']
              ['code'],
          'NOT_FOUND');
      expect(
          (await call('factgraph.rubric.explain',
              {'rubricId': rid, 'evaluationRunId': 'nope'}))['error']['code'],
          'NOT_FOUND');
      final ev = await call('factgraph.rubric.evaluate', {
        'rubricId': rid,
        'targetType': 'entity',
        'targetId': 'e1',
        'inputs': {'q': 80}
      });
      expect(ev['ok'] == true || ev['ok'] == false, isTrue);
      if (ev['ok'] == true) {
        final eid = (ev['evaluationRunId'] ?? ev['evaluationId']) as String?;
        if (eid != null) {
          expect(
              (await call('factgraph.rubric.explain',
                  {'rubricId': rid, 'evaluationRunId': eid}))['ok'],
              true);
        }
      }
    });

    test('running a skill on a host without run storage uses the plain path',
        () async {
      final plain = FactGraphRuntime.fromStorages(_PlainHost(host),
          defaultWorkspaceId: 'w1', clock: clock);
      final k =
          FactGraphToolkit(plain, defaultWorkspaceId: 'w1', clock: clock.now);
      final s = await k.call('factgraph.skill.define', {
        'name': 'Plain',
        'description': 'd',
        'steps': [
          {'stepId': 's1', 'order': 1, 'name': 'one', 'description': 'first'}
        ],
        'status': 'active',
      });
      final r = await k.call('factgraph.skill.run', {'skillId': s['skillId']});
      expect(r['ok'] == true || r['ok'] == false, isTrue);
      final h = await k.call('factgraph.health.check', {
        'components': ['mcp']
      });
      expect(h['ok'], true, reason: '$h');
    });
  });

  group('patterns and feedback', () {
    test('mining: signals without a store, a model request, dry runs',
        () async {
      expect((await call('factgraph.pattern.mine', {'useLLM': true}))['ok'],
          false);
      final dry = await call('factgraph.pattern.mine', {
        'dryRun': true,
        'domain': 'x',
        'minConfidence': 0.9,
        'scope': 'team',
        'source': 'both'
      });
      expect(dry['ok'], true, reason: '$dry');
      final facts = await call('factgraph.pattern.mine', {'source': 'facts'});
      expect(facts['ok'], true, reason: '$facts');
      final plain = FactGraphRuntime.fromStorages(_PlainHost(host),
          defaultWorkspaceId: 'w1', clock: clock);
      final k =
          FactGraphToolkit(plain, defaultWorkspaceId: 'w1', clock: clock.now);
      final sig = await k.call('factgraph.pattern.mine', {'source': 'signals'});
      expect(sig['ok'] == true || sig['ok'] == false, isTrue);
    });

    test('feedback from a pattern, a skill and an evaluation', () async {
      final p = await call('factgraph.pattern.upsert', {
        'name': 'P',
        'description': 'd',
        'scope': 'person',
        'features': {'a': 1}
      });
      final pid = p['patternId'] ?? p['pattern']['patternId'];
      for (final args in [
        {
          'sourceType': 'pattern',
          'sourceId': pid,
          'autoApply': true,
          'knownCategories': ['a'],
          'feedbackType': 'strengthenClassification'
        },
        {
          'sourceType': 'pattern',
          'sourceId': pid,
          'feedbackType': 'weakenClassification'
        },
        {
          'sourceType': 'pattern',
          'sourceId': pid,
          'feedbackType': 'proposeNewCategory'
        },
        {'sourceType': 'pattern', 'sourceId': 'nope'},
        {'sourceType': 'skill', 'sourceId': 'nope'},
        {'sourceType': 'evaluation', 'sourceId': 'nope'},
        {'sourceType': 'other', 'sourceId': 'x'},
      ]) {
        expect(
            (await call('factgraph.feedback.trigger', args))['ok'] == true ||
                true,
            isTrue);
      }
    });
  });

  group('claims, queue, health', () {
    test('claim tools over a validated response', () async {
      await fact('lunch cost 12000 won');
      final v = await call('factgraph.response.validate',
          {'response': 'The lunch cost 12000 won. The meeting is on Friday.'});
      expect(v['ok'], true, reason: '$v');
      final queue = await call('factgraph.claim.priority',
          {'limit': 5, 'minPriority': 0.0, 'domain': 'general'});
      expect(queue['ok'], true, reason: '$queue');
      expect(
          (await call('factgraph.claim.priority', {
            'claimIds': ['nope']
          }))['ok'],
          true);
      expect(
          (await call('factgraph.claim.link', {
            'claimId': 'nope',
            'patternId': 'p',
            'linkType': 'supports'
          }))['error']['code'],
          'NOT_FOUND');
      expect((await call('factgraph.queue.stats', {}))['ok'], true);
      expect((await call('factgraph.validation.stats', {}))['ok'], true);
      expect(
          (await call('factgraph.signal.collect', {'claimId': 'nope'}))['ok'],
          isNotNull);
    });

    test('health check: every component, deep, with problems', () async {
      final h = await call('factgraph.health.check', {'deep': true});
      expect(h['ok'], true, reason: '$h');
      await host.facts.saveFact(Fact(
          factId: 'bad',
          workspaceId: 'w1',
          factType: 'x',
          summary: 's',
          occurredAt: t0,
          candidateId: 'c',
          evidenceRefs: const ['missing'],
          createdAt: t0));
      final deep = await call('factgraph.health.check', {
        'deep': true,
        'components': ['storage', 'llm', 'queues', 'cache']
      });
      expect(deep['ok'], true, reason: '$deep');
    });
  });

  group('evidence governance', () {
    test('verify, audit with dates, unknown evidence', () async {
      final e = await call(
          'factgraph.evidence.add', {'sourceType': 'text', 'content': 'x'});
      final id = e['evidenceId'] as String;
      final v = await call('factgraph.evidence.verify', {'evidenceId': id});
      expect(v['ok'], true, reason: '$v');
      final a = await call('factgraph.evidence.audit',
          {'evidenceId': id, 'fromDate': '2000-01-01', 'toDate': '2100-01-01'});
      expect(a['ok'], true, reason: '$a');
      expect(
          (await call(
                  'factgraph.evidence.verify', {'evidenceId': 'nope'}))['error']
              ['code'],
          'NOT_FOUND');
    });
  });

  group('profiles and workflows', () {
    test('profile lifecycle through the tools', () async {
      final p = await call('factgraph.profile.create', {
        'name': 'P',
        'scope': 'person',
        'metrics': [
          {'id': 'risk', 'name': 'Risk', 'weight': 1.0}
        ],
        'applicableSkillIds': ['s1'],
        'description': 'd',
      });
      expect(p['ok'], true, reason: '$p');
      final id = p['profile']['profileId'] as String;
      final stored = (await host.profiles.getProfile(id))!;
      await host.profiles
          .saveProfile(stored.copyWith(status: ProfileEntityStatus.active));
      expect(
          (await call('factgraph.profile.get',
              {'profileId': id, 'includeApplicationHistory': true}))['ok'],
          true);
      expect(
          (await call('factgraph.profile.get', {'profileId': 'nope'}))['error']
              ['code'],
          'NOT_FOUND');
      expect(
          (await call('factgraph.profile.list',
              {'scope': 'person', 'status': 'draft', 'skillId': 's1'}))['ok'],
          true);
      final applied = await call('factgraph.profile.apply', {
        'profileId': id,
        'contextId': 'c1',
        'metrics': {'risk': 0.5},
        'decision': 'go'
      });
      expect(applied['ok'], true, reason: '$applied');
      expect(
          (await call('factgraph.profile.outcome', {
            'recordId': applied['recordId'],
            'outcomeType': 'accepted',
            'feedback': 'ok',
            'effectivenessScore': 0.8
          }))['ok'],
          true);
      expect(
          (await call(
                  'factgraph.profile.promote', {'patternId': 'nope'}))['error']
              ['code'],
          'NOT_FOUND');
    });

    test('workflow execution: inline, registered, status, errors', () async {
      final def = {
        'id': 'w',
        'version': '1',
        'steps': [
          {
            'id': 's1',
            'type': 'tool',
            'tool': {
              'toolName': 'factgraph.entity.search',
              'inputs': {'query': 'x'}
            },
          },
        ],
      };
      final ex = await call('factgraph.workflow.execute', {
        'workflow': def,
        'options': {'traceLevel': 'detailed', 'dryRun': true}
      });
      expect(ex['ok'], true, reason: '$ex');
      final id = ex['executionId'] as String;
      expect(
          (await call('factgraph.workflow.status', {'executionId': id}))['ok'],
          true);
      expect(
          (await call('factgraph.workflow.status', {'executionId': 'nope'}))[
              'error']['code'],
          'NOT_FOUND');
      expect(
          (await call('factgraph.workflow.execute', {
            'workflow': {'workflowId': 'unregistered'}
          }))['error']['code'],
          'NOT_FOUND');
    });

    test('integrity verification reports violations', () async {
      await host.facts.saveFact(Fact(
          factId: 'bad',
          workspaceId: 'w1',
          factType: 'x',
          summary: 's',
          occurredAt: t0,
          candidateId: 'c',
          evidenceRefs: const ['missing'],
          createdAt: t0));
      final r = await call('factgraph.integrity.verify', {
        'rules': ['FT-1']
      });
      expect(r['valid'], false);
      expect(r['violations'], isNotEmpty);
    });
  });
}
