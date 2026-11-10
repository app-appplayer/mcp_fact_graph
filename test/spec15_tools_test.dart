// The additional tools of specification 15, in their specified shapes.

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
        skillStepDispatcher: (s, step, ctx) async => {
              'sum': (ctx['inputs']['a'] as int? ?? 0) + 1,
              'mock': ctx['mockPorts']
            });
    kit = FactGraphToolkit(rt, defaultWorkspaceId: 'w1', clock: clock.now);
  });

  Future<void> fact(String id, String summary,
          {List<String> evidence = const [], int daysAgo = 1}) =>
      host.facts.saveFact(Fact(
          factId: id,
          workspaceId: 'w1',
          factType: 'note',
          summary: summary,
          occurredAt: t0.subtract(Duration(days: daysAgo)),
          candidateId: 'c',
          evidenceRefs: evidence,
          createdAt: t0.subtract(Duration(days: daysAgo))));

  SummaryNode sum(String id,
          {List<String> on = const [], List<String> covers = const []}) =>
      SummaryNode(
          summaryId: id,
          workspaceId: 'w1',
          summaryText: 'text $id',
          coversFactIds: covers,
          asOf: t0,
          policyVersion: '1',
          scope: const SummaryScope(scopeType: 'topic'),
          metadata: {'dependsOn': on},
          createdAt: t0,
          updatedAt: t0);

  test(
      'summary.cascade from a fact, an evidence and a summary, with dry run and depth',
      () async {
    await fact('f1', 'a fact', evidence: ['ev1']);
    await host.context.saveSummaryNode(sum('a', covers: ['f1']));
    await host.context.saveSummaryNode(sum('b', on: ['a']));
    await host.context.saveSummaryNode(sum('c', on: ['b']));
    await host.context.saveSummaryNode(sum('lone', covers: ['other']));
    final dry = await kit.call('factgraph.summary.cascade',
        {'sourceId': 'f1', 'sourceType': 'fact', 'dryRun': true});
    expect(dry['totalAffected'], 3);
    expect([for (final e in dry['affectedSummaries']) e['summaryId']],
        ['a', 'b', 'c']);
    expect([for (final e in dry['affectedSummaries']) e['depth']], [1, 2, 3]);
    expect(dry['affectedSummaries'][0]['previousState'], 'active');
    expect((await host.context.getSummaryNode('a'))!.status,
        SummaryStatus.active); // nothing changed
    expect(dry['cascadeTree']['children'][0]['children'][0]['id'], 'b');
    final limited = await kit.call('factgraph.summary.cascade',
        {'sourceId': 'f1', 'sourceType': 'fact', 'cascadeDepth': 2});
    expect(limited['totalAffected'], 2);
    expect(
        (await host.context.getSummaryNode('a'))!.status, SummaryStatus.stale);
    expect(
        (await host.context.getSummaryNode('c'))!.status, SummaryStatus.active);
    final byEvidence = await kit.call('factgraph.summary.cascade',
        {'sourceId': 'ev1', 'sourceType': 'evidence', 'dryRun': true});
    expect(byEvidence['totalAffected'], greaterThanOrEqualTo(1));
    expect(
        (await kit.call('factgraph.summary.cascade',
            {'sourceId': 'x', 'sourceType': 'fact', 'cascadeDepth': 11}))['ok'],
        false);
  });

  test(
      'claim.dispute: created, merged on repeat, against a fact, recommended action',
      () async {
    for (final id in ['c1', 'c2', 'c3']) {
      await host.context.saveClaim(VerifiableClaim(
          claimId: id,
          workspaceId: 'w1',
          statement: 'claim $id statement',
          confidence: 0.4,
          createdAt: t0));
    }
    await rt.claimValidationQueue!.enqueue('c1');
    await rt.claimValidationQueue!.enqueue('c2');
    final d = await kit.call('factgraph.claim.dispute', {
      'claimId': 'c1',
      'contradictingClaimId': 'c2',
      'disputeType': 'logical',
      'severity': 'critical'
    });
    expect(d['status'], 'created');
    expect(d['disputeId'], startsWith('dispute:'));
    expect(d['affectedClaims'], ['c1', 'c2']);
    expect(d['recommendedAction'], 'escalate');
    final again = await kit.call('factgraph.claim.dispute', {
      'claimId': 'c1',
      'contradictingClaimId': 'c2',
      'disputeType': 'logical',
      'evidence': 'more'
    });
    expect(again['status'], 'mergedExisting');
    expect(again['disputeId'], d['disputeId']);
    expect(again['recommendedAction'], 'manualReview');
    final fa = await kit.call('factgraph.claim.dispute', {
      'claimId': 'c3',
      'contradictingFactId': 'f9',
      'disputeType': 'factual',
      'severity': 'minor'
    });
    expect(fa['recommendedAction'], 'autoResolve');
    expect(fa['affectedClaims'], ['c3']);
    expect(
        (await kit.call('factgraph.claim.dispute',
            {'claimId': 'c3', 'disputeType': 'factual'}))['ok'],
        false);
    expect((await host.context.getClaim('c1'))!.verificationStatus,
        ClaimStatus.disputed);
  });

  test('claim.priority: factors, position, bucket names, queueStats, filters',
      () async {
    for (final id in ['c1', 'c2']) {
      await host.context.saveClaim(VerifiableClaim(
          claimId: id,
          workspaceId: 'w1',
          statement: 'claim $id statement',
          confidence: 0.4,
          createdAt: t0));
      await rt.claimValidationQueue!.enqueue(id);
    }
    final q = await kit.call('factgraph.claim.priority', {});
    final claims = q['claims'] as List;
    expect(claims, hasLength(2));
    expect(
        claims[0].keys,
        containsAll([
          'claimId',
          'priority',
          'bucket',
          'queuePosition',
          'estimatedWait',
          'factors'
        ]));
    expect(claims[0]['factors'].keys,
        containsAll(['risk', 'impact', 'urgency', 'confidenceGap', 'source']));
    expect([for (final c in claims) c['queuePosition']], [1, 2]);
    expect(claims[0]['bucket'], isIn(['critical', 'high', 'medium', 'low']));
    expect(q['queueStats'].keys,
        containsAll(['totalPending', 'byBucket', 'averageWait']));
    expect(
        (await kit.call('factgraph.claim.priority', {
          'claimIds': ['c2']
        }))['claims'],
        hasLength(1));
    expect(
        (await kit.call(
            'factgraph.claim.priority', {'minPriority': 0.999}))['claims'],
        isEmpty);
    expect((await kit.call('factgraph.claim.priority', {'limit': 1}))['claims'],
        hasLength(1));
  });

  test(
      'pattern.deprecate migrates, flags or leaves linked skills; a future date only records',
      () async {
    final ops = rt.skillOpsService;
    Future<Pattern> codified(String name) async {
      final p = (await ops.registerPattern(
              workspaceId: 'w1', name: name, description: 'd'))
          .copyWith(
              status: PatternStatus.codified,
              supportingFactIds: ['a', 'b', 'c']);
      await host.skillOps.savePattern(p);
      return p;
    }

    final old = await codified('old');
    final next = await codified('next');
    final skill = await ops.registerSkill(
        workspaceId: 'w1',
        name: 's',
        description: 'd',
        steps: [
          const SkillStep(stepId: 's', order: 1, name: 'x', description: 'x')
        ]);
    await host.skillOps.saveSkill(
        skill.copyWith(metadata: {'sourcePatternId': old.patternId}));
    final r = await kit.call('factgraph.pattern.deprecate', {
      'patternId': old.patternId,
      'reason': 'superseded',
      'replacementPatternId': next.patternId
    });
    expect(r['ok'], true, reason: '$r');
    expect(r['success'], true);
    expect(r['affectedSkills'].single, {
      'skillId': skill.skillId,
      'action': 'migrated',
      'newPatternId': next.patternId
    });
    expect(r['deprecationRecord'].keys,
        containsAll(['deprecationId', 'timestamp']));
    expect((await host.skillOps.getPattern(old.patternId))!.status,
        PatternStatus.deprecated);
    expect(
        (await host.skillOps.getSkill(skill.skillId))!
            .metadata['sourcePatternId'],
        next.patternId);
    // flagged without a replacement
    final p2 = await codified('p2');
    await host.skillOps
        .saveSkill(skill.copyWith(metadata: {'sourcePatternId': p2.patternId}));
    final f = await kit.call('factgraph.pattern.deprecate',
        {'patternId': p2.patternId, 'reason': 'stale'});
    expect(f['affectedSkills'].single['action'], 'flagged');
    // unchanged when migrateSkills is off
    final p3 = await codified('p3');
    await host.skillOps
        .saveSkill(skill.copyWith(metadata: {'sourcePatternId': p3.patternId}));
    final u = await kit.call('factgraph.pattern.deprecate',
        {'patternId': p3.patternId, 'reason': 'x', 'migrateSkills': false});
    expect(u['affectedSkills'].single['action'], 'unchanged');
    // a future effective date records without deprecating yet
    final p4 = await codified('p4');
    final fut = await kit.call('factgraph.pattern.deprecate', {
      'patternId': p4.patternId,
      'reason': 'later',
      'effectiveDate': t0.add(const Duration(days: 5)).toIso8601String()
    });
    expect(fut['success'], true);
    expect((await host.skillOps.getPattern(p4.patternId))!.status,
        PatternStatus.codified);
    expect(
        (await kit.call('factgraph.pattern.deprecate',
            {'patternId': 'nope', 'reason': 'x'}))['error']['code'],
        'NOT_FOUND');
  });

  test('skill.test: cases, diff, coverage, mock ports, and no run is recorded',
      () async {
    await kit.call('factgraph.skill.define', {
      'skillId': 'sk',
      'name': 'Inc',
      'status': 'draft',
      'version': '1.0.0',
      'steps': [
        {'stepId': 'a', 'order': 1, 'name': 'inc', 'description': 'd'},
        {'stepId': 'b', 'order': 2, 'name': 'inc2', 'description': 'd'},
      ],
      'qualityGates': [
        {'gateId': 'g', 'name': 'g', 'condition': 'true', 'onFailure': 'warn'}
      ],
    });
    final r = await kit.call('factgraph.skill.test', {
      'skillId': 'sk',
      'testCases': [
        {
          'name': 'adds one',
          'inputs': {'a': 1},
          'expectedOutput': {'sum': 2}
        },
        {
          'name': 'wrong expectation',
          'inputs': {'a': 1},
          'expectedOutput': {'sum': 99}
        },
      ],
      'mockPorts': {
        'llm': {'answer': 'x'}
      },
    });
    expect(r['ok'], true, reason: '$r');
    expect(r['results'][0]['passed'], true);
    expect(r['results'][1]['passed'], false);
    expect(r['results'][1]['diff'], {
      'sum': {'expected': 99, 'actual': 2}
    });
    expect(r['results'][0]['actualOutput']['mock'], {
      'llm': {'answer': 'x'}
    });
    expect(
        r['summary'], {'total': 2, 'passed': 1, 'failed': 1, 'passRate': 0.5});
    expect(r['coverage']['stepsExecuted'], 2);
    expect(r['coverage']['totalSteps'], 2);
    expect(r['coverage']['branchesCovered'], contains('g:pass'));
    expect(await host.skillRuns.queryRuns(const SkillRunQuery(skillId: 'sk')),
        isEmpty);
    expect(
        (await kit.call('factgraph.skill.test',
            {'skillId': 'sk', 'version': '9.9.9'}))['ok'],
        false);
  });

  test(
      'rubric.explain: the specified explanation and the evaluation explanation, in two languages',
      () async {
    final d = await kit.call('factgraph.rubric.define', {
      'name': 'Quality',
      'description': 'How good',
      'status': 'active',
      'dimensions': [
        {
          'dimensionId': 'a',
          'name': 'Accuracy',
          'description': 'Is it right',
          'measurementMethod': 'meter',
          'levels': [
            {
              'label': 'Good',
              'minScore': 70,
              'maxScore': 100,
              'description': 'right'
            }
          ]
        },
      ],
      'weights': {'a': 1.0},
      'thresholds': {'pass': 70, 'excellent': 90}
    });
    final e =
        await kit.call('factgraph.rubric.explain', {'rubricId': d['rubricId']});
    expect(e['explanation'].keys,
        containsAll(['overview', 'dimensions', 'thresholds']));
    expect(e['explanation']['dimensions'][0], containsPair('name', 'Accuracy'));
    expect(e['explanation']['dimensions'][0]['weight'], 1.0);
    expect(e['explanation']['thresholds'],
        {'pass': '>= 70', 'excellent': '>= 90', 'fail': '< 70'});
    expect(e.containsKey('evaluationExplanation'), false);
    final detailed = await kit.call('factgraph.rubric.explain',
        {'rubricId': d['rubricId'], 'format': 'detailed'});
    expect(detailed['explanation']['dimensions'][0]['scoringCriteria'],
        contains('Good'));
    final tech = await kit.call('factgraph.rubric.explain',
        {'rubricId': d['rubricId'], 'format': 'technical'});
    expect(tech['explanation']['dimensions'][0]['scoringCriteria'],
        contains('meter'));
    final ev = await kit.call('factgraph.rubric.evaluate', {
      'rubricId': d['rubricId'],
      'input': {
        'targetType': 'period',
        'params': {
          'measurements': {'a': 80}
        }
      }
    });
    final x = await kit.call('factgraph.rubric.explain', {
      'rubricId': d['rubricId'],
      'evaluationRunId': ev['evaluationId'],
      'language': 'ko'
    });
    expect(
        x['evaluationExplanation'].keys,
        containsAll(
            ['score', 'scoreExplanation', 'dimensionScores', 'findings']));
    expect(x['evaluationExplanation']['scoreExplanation'], contains('총점'));
    expect(x['evaluationExplanation']['dimensionScores'][0]['dimension'],
        'Accuracy');
  });

  test(
      'response.validate leaves signals; signal.collect reads them by date, type and domain',
      () async {
    await fact('f1', 'The office is in Seoul');
    await kit.call('factgraph.response.validate',
        {'response': 'The office is in Seoul. The moon landing was staged.'});
    clock.advance(const Duration(days: 2));
    final r = await kit.call('factgraph.signal.collect', {
      'fromDate': t0.subtract(const Duration(days: 1)).toIso8601String(),
      'toDate': t0.add(const Duration(days: 1)).toIso8601String(),
    });
    expect(r['ok'], true, reason: '$r');
    expect(r['summary']['total'], 2);
    expect(
        r['signals'][0].keys,
        containsAll([
          'signalId',
          'claimId',
          'type',
          'timestamp',
          'domain',
          'strength',
          'features'
        ]));
    expect(r['summary']['byDomain'], {'general': 2});
    final pos = await kit.call('factgraph.signal.collect', {
      'fromDate': t0.subtract(const Duration(days: 1)).toIso8601String(),
      'toDate': t0.add(const Duration(days: 1)).toIso8601String(),
      'signalTypes': ['positive'],
    });
    expect(pos['summary']['total'], 1);
    expect(
        (await kit.call('factgraph.signal.collect', {
          'fromDate': t0.add(const Duration(days: 1)).toIso8601String(),
          'toDate': t0.add(const Duration(days: 9)).toIso8601String()
        }))['summary']['total'],
        0);
    expect(
        (await kit.call('factgraph.signal.collect', {
          'domain': 'medical',
          'fromDate': t0.subtract(const Duration(days: 1)).toIso8601String(),
          'toDate': t0.add(const Duration(days: 1)).toIso8601String()
        }))['summary']['total'],
        0);
    expect(
        (await kit.call('factgraph.signal.collect', {
          'limit': 1,
          'fromDate': t0.subtract(const Duration(days: 1)).toIso8601String(),
          'toDate': t0.add(const Duration(days: 1)).toIso8601String()
        }))['signals'],
        hasLength(1));
  });

  test(
      'feedback.trigger: proposes by default (nothing applied), applies with autoApply, filters by type',
      () async {
    await host.classifications.saveClassification(Classification(
        classificationId: 'k',
        targetType: 'fact',
        targetId: 'f0',
        taxonomyId: 'topic',
        categoryId: 'weather',
        confidence: 0.6,
        policyVersion: '1',
        createdAt: t0));
    await host.classifications.saveClassification(Classification(
        classificationId: 'k2',
        targetType: 'fact',
        targetId: 'f1',
        taxonomyId: 'topic',
        categoryId: 'sport',
        confidence: 0.6,
        policyVersion: '1',
        createdAt: t0));
    final p = (await rt.skillOpsService.registerPattern(
            workspaceId: 'w1',
            name: 'rain',
            description: 'd',
            features: {'taxonomyId': 'topic', 'categoryId': 'weather'}))
        .copyWith(
            status: PatternStatus.confirmed,
            supportingFactIds: ['f0', 'f1', 'f2']);
    await host.skillOps.savePattern(p);
    final dry = await kit.call('factgraph.feedback.trigger',
        {'sourceType': 'pattern', 'sourceId': p.patternId});
    expect(dry['ok'], true, reason: '$dry');
    expect(dry['feedbackId'], isNotNull);
    expect(dry['classificationsAffected'], 2);
    expect(dry['policiesReviewed'], 1);
    final strengthen = (dry['updates'] as List)
        .firstWhere((u) => u['updateType'] == 'strengthen');
    expect(strengthen['applied'], false);
    expect(strengthen['before'], {'confidence': 0.6});
    expect(strengthen['after']['confidence'], closeTo(0.65, 1e-9));
    expect(dry['requiresApproval'], hasLength(2));
    expect((await host.classifications.getClassification('k'))!.confidence,
        0.6); // not applied
    final only = await kit.call('factgraph.feedback.trigger', {
      'sourceType': 'pattern',
      'sourceId': p.patternId,
      'feedbackType': 'strengthenClassification'
    });
    expect(only['classificationsAffected'], 1);
    final applied = await kit.call('factgraph.feedback.trigger',
        {'sourceType': 'pattern', 'sourceId': p.patternId, 'autoApply': true});
    expect(
        (applied['updates'] as List)
            .firstWhere((u) => u['updateType'] == 'strengthen')['applied'],
        true);
    expect((await host.classifications.getClassification('k'))!.confidence,
        closeTo(0.65, 1e-9));
  });

  test(
      'view.reproduce and context.reproduce carry the specified reproducibility',
      () async {
    await host.facts.saveFact(Fact(
        factId: 'f1',
        workspaceId: 'w1',
        factType: 'expense',
        summary: 'lunch',
        payload: const {'amount': 10, 'date': '2026-05-20'},
        occurredAt: DateTime.utc(2026, 5, 20),
        candidateId: 'c',
        createdAt: DateTime.utc(2026, 5, 20)));
    final v = await kit.call('factgraph.view.get', {
      'viewType': 'expenseMonthly',
      'period': {
        'start': '2026-05-01T00:00:00Z',
        'end': '2026-06-01T00:00:00Z'
      },
      'asOf': '2026-06-01T00:00:00Z',
      'policyVersion': '1'
    });
    final r = await kit
        .call('factgraph.view.reproduce', {'viewId': v['view']['viewId']});
    expect(r['ok'], true, reason: '$r');
    expect(r['verification']['canReproduce'], true);
    expect(r['verification']['reproductionCommand'],
        contains('factgraph.view.get'));
    expect(
        r['reproducibility'].keys,
        containsAll([
          'inputHash',
          'queryHash',
          'policyVersion',
          'asOf',
          'snapshotId',
          'budgetUsed',
          'algorithm'
        ]));
    expect(r['view'], isNotNull);
    // a fact recorded later does not change the view as of its own asOf
    await host.facts.saveFact(Fact(
        factId: 'f2',
        workspaceId: 'w1',
        factType: 'expense',
        summary: 'dinner',
        payload: const {'amount': 5, 'date': '2026-05-21'},
        occurredAt: DateTime.utc(2026, 5, 21),
        candidateId: 'c',
        createdAt: DateTime.utc(2026, 6, 15)));
    final again = await kit
        .call('factgraph.view.reproduce', {'viewId': v['view']['viewId']});
    expect(again['verification']['canReproduce'], true);
    expect(again['reproducibility']['inputHash'],
        r['reproducibility']['inputHash']);
    // asked as of a later time, the input differs
    final later = await kit.call('factgraph.view.reproduce',
        {'viewId': v['view']['viewId'], 'asOf': '2026-07-01T00:00:00Z'});
    expect(later['reproducibility']['inputHash'],
        isNot(r['reproducibility']['inputHash']));
    expect(later['verification']['canReproduce'], false);

    await fact('g1', 'budget meeting one');
    final args = {
      'query': {'text': 'budget meeting'},
      'budget': {'maxTokens': 500, 'maxNodes': 5},
      'asOf': t0.toIso8601String(),
    };
    final a = await kit.call('factgraph.context.reproduce', args);
    expect(a['ok'], true, reason: '$a');
    expect([for (final f in a['bundle']['facts']) f['factId']], contains('g1'));
    expect(
        a['reproducibility'].keys,
        containsAll([
          'bundleHash',
          'inputHash',
          'queryHash',
          'asOf',
          'budgetUsed',
          'algorithm',
          'snapshotId'
        ]));
    expect(a['reproducibility']['algorithm'].keys,
        containsAll(['prioritization', 'expansion', 'version']));
    final b = await kit.call('factgraph.context.reproduce', args);
    expect(
        b['reproducibility']['bundleHash'], a['reproducibility']['bundleHash']);
    expect(
        b['reproducibility']['inputHash'], a['reproducibility']['inputHash']);
  });

  test(
      'queue.stats by queue with history; health.check by component with alerts',
      () async {
    for (final id in ['c1', 'c2']) {
      await host.context.saveClaim(VerifiableClaim(
          claimId: id,
          workspaceId: 'w1',
          statement: 'claim $id statement',
          confidence: 0.4,
          createdAt: t0));
      await rt.claimValidationQueue!.enqueue(id);
    }
    final s = await kit.call('factgraph.queue.stats', {'includeHistory': true});
    expect((s['queues'] as Map).keys,
        containsAll(['validation', 'refresh', 'mining', 'evaluation']));
    expect(s['queues']['validation']['depth'], 2);
    expect(
        s['queues']['validation'].keys,
        containsAll([
          'depth',
          'processing',
          'failed',
          'avgWaitTime',
          'avgProcessTime',
          'throughput',
          'oldestItem'
        ]));
    clock.advance(const Duration(hours: 1));
    final s2 = await kit.call('factgraph.queue.stats', {
      'queues': ['validation'],
      'includeHistory': true,
      'historyHours': 24
    });
    expect((s2['queues'] as Map).keys, ['validation']);
    expect(s2['history']['validation'], hasLength(2));
    clock.advance(const Duration(hours: 30));
    final s3 = await kit.call('factgraph.queue.stats', {
      'queues': ['validation'],
      'includeHistory': true,
      'historyHours': 24
    });
    expect(s3['history']['validation'],
        hasLength(1)); // older points left the window

    final h = await kit.call('factgraph.health.check', {});
    expect(h['status'], isIn(['healthy', 'degraded']));
    expect(h['components'].keys,
        containsAll(['storage', 'llm', 'mcp', 'queues', 'cache']));
    expect(h['components']['storage'].keys,
        containsAll(['status', 'latency', 'lastChecked']));
    expect(h['alerts'], isA<List>());
    final one = await kit.call('factgraph.health.check', {
      'components': ['storage']
    });
    expect((one['components'] as Map).keys, ['storage']);
    // an invalid record shows up as a degraded storage on a deep check
    await host.skillOps.saveSkill(Skill(
        skillId: 's',
        workspaceId: 'w1',
        name: 'n',
        description: 'd',
        version: 'bad',
        createdAt: t0,
        updatedAt: t0));
    final deep = await kit.call('factgraph.health.check', {
      'components': ['storage'],
      'deep': true
    });
    expect(deep['status'], 'degraded');
    expect(deep['alerts'].single['component'], 'storage');
  });
}
