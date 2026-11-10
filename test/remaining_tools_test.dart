// The tools no other test calls: entity.merge, evidence.supersede, fact.get,
// fact.retract, summary.create, profile.outcome.

import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:test/test.dart';

void main() {
  final t0 = DateTime.utc(2026, 6, 1, 12);
  late InMemoryStorageContainer host;
  late FactGraphRuntime rt;
  late FactGraphToolkit kit;

  setUp(() {
    host = InMemoryStorageContainer();
    rt = FactGraphRuntime.fromStorages(host, defaultWorkspaceId: 'w1');
    kit = FactGraphToolkit(rt, defaultWorkspaceId: 'w1');
  });

  test('entity.merge takes surviving/absorbed or target/source', () async {
    Future<String> ent(String n) async => (await kit.call(
            'factgraph.entity.upsert',
            {'canonicalName': n, 'type': 'person'}))['entity']['entityId']
        as String;
    final a = await ent('A one'),
        b = await ent('B one'),
        c = await ent('C one'),
        d = await ent('D one');
    final m1 = await kit
        .call('factgraph.entity.merge', {'survivingId': a, 'absorbedId': b});
    expect(m1['ok'], true, reason: '$m1');
    final m2 = await kit
        .call('factgraph.entity.merge', {'targetId': c, 'sourceId': d});
    expect(m2['ok'], true, reason: '$m2');
    expect((await host.entities.getEntity(d))!.status, EntityStatus.merged);
    expect((await kit.call('factgraph.entity.merge', {'survivingId': a}))['ok'],
        false);
  });

  test('fact.get and fact.retract', () async {
    await host.facts.saveFact(Fact(
        factId: 'f1',
        workspaceId: 'w1',
        factType: 'note',
        summary: 's',
        occurredAt: t0,
        candidateId: 'c',
        createdAt: t0));
    final g = await kit.call('factgraph.fact.get', {'factId': 'f1'});
    expect(g['fact']['factId'], 'f1');
    final r = await kit
        .call('factgraph.fact.retract', {'factId': 'f1', 'retractedBy': 'kim'});
    expect(r['ok'], true, reason: '$r');
    expect(
        (await kit.call('factgraph.fact.get', {'factId': 'f1'}))['fact']
            ['retractedAt'],
        isNotNull);
  });

  test('summary.create needs the host model', () async {
    await host.facts.saveFact(Fact(
        factId: 'f1',
        workspaceId: 'w1',
        factType: 'note',
        summary: 'lunch with Kim',
        occurredAt: t0,
        candidateId: 'c',
        createdAt: t0));
    final s = await kit.call('factgraph.summary.create', {
      'factIds': ['f1'],
      'scopeType': 'topic'
    });
    // writing the summary text is the host model's job; without one the tool
    // says so instead of inventing text
    expect(s['ok'], false);
    expect(s['error']['message'], contains('LLM port'));
  });

  test('evidence.supersede replaces verified evidence with related content',
      () async {
    final e = await rt.evidenceService.ingestEvidence(IngestionInput(
        workspaceId: 'w1',
        sourceId: 's1',
        sourceType: EvidenceSourceType.text,
        content: 'invoice total is 100 won for the lunch'));
    await rt.evidenceGovernance!
        .transition(e.evidenceId, 'validation.complete', guardHolds: true);
    final r = await kit.call('factgraph.evidence.supersede', {
      'originalEvidenceId': e.evidenceId,
      'newEvidence': {
        'content': 'invoice total is 120 won for the lunch',
        'sourceId': 's1'
      },
      'reason': 'amount corrected',
      'supersessionType': 'correction',
    });
    expect(r['ok'], true, reason: '$r');
    expect(r['originalId'], e.evidenceId);
    expect((await host.evidence.getEvidence(e.evidenceId))!.status,
        EvidenceStatus.superseded);
  });

  test('profile.outcome moves the confidence of an active profile', () async {
    final p = (await kit.call('factgraph.profile.create', {
      'name': 'Careful',
      'scope': 'person',
      'metrics': [
        {'name': 'risk'}
      ]
    }))['profile']['profileId'] as String;
    await rt.profileService!.transition(p, 'validation.requested');
    await rt.profileService!
        .transition(p, 'validation.passed', guardHolds: true);
    final app = await kit.call('factgraph.profile.apply', {
      'profileId': p,
      'contextId': 'ctx',
      'metrics': {'risk': 0.5},
      'decision': 'go'
    });
    expect(app['ok'], true, reason: '$app');
    final before = (await rt.profileService!.get(p))!.confidence;
    final o = await kit.call('factgraph.profile.outcome', {
      'recordId': app['recordId'],
      'outcomeType': 'effective',
      'feedback': 'worked'
    });
    expect(o['ok'], true, reason: '$o');
    expect(o['profile']['confidence'], greaterThan(before));
    final g = await kit.call('factgraph.profile.get',
        {'profileId': p, 'includeApplicationHistory': true});
    expect(g['applications'].single['outcome']['type'], 'effective');
  });
}
