// Evidence governance (policy 11 §4, §6, §7): audit chain, correction,
// supersession, deletion that only archives, legal hold, subject rights.

import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:test/test.dart';

void main() {
  late InMemoryStorageContainer host;
  late FactGraphRuntime rt;
  late EvidenceGovernance gov;
  final t0 = DateTime.utc(2026, 6, 1);

  var n = 0;
  Future<Evidence> ingest(String content,
      {String author = 'alice', String source = 's1'}) async {
    final e = Evidence(
        evidenceId: 'ev-${n++}',
        workspaceId: 'w1',
        sourceType: EvidenceSourceType.text,
        content: content,
        contentHash: 'h',
        author: author,
        source: SourceInfo(name: source),
        createdAt: t0,
        ingestedAt: t0);
    await host.evidence.saveEvidence(e);
    await gov.recordCreated(e);
    return e;
  }

  Future<Evidence> verified(String content, {String source = 's1'}) async {
    final e = await ingest(content, source: source);
    await gov.transition(e.evidenceId, 'validation.complete', guardHolds: true);
    return (await host.evidence.getEvidence(e.evidenceId))!;
  }

  setUp(() {
    host = InMemoryStorageContainer();
    rt = FactGraphRuntime.fromStorages(host, defaultWorkspaceId: 'w1');
    gov = rt.evidenceGovernance!;
  });

  group('audit chain', () {
    test('the runtime opens the chain when evidence is ingested', () async {
      final e = await rt.evidenceService.ingestEvidence(IngestionInput(
          workspaceId: 'w1',
          sourceId: 's',
          sourceType: EvidenceSourceType.text,
          content: 'hello world'));
      expect((await gov.audit.chain(e.evidenceId)).single.action,
          AuditAction.created);
      expect((await gov.audit.verify(e.evidenceId)).valid, isTrue);
    });

    test('ingesting opens a chain; every change adds a linked record',
        () async {
      final e = await ingest('the invoice total is 100');
      await gov.transition(e.evidenceId, 'validation.complete',
          guardHolds: true, reason: 'ok');
      await gov.annotate(e.evidenceId, 'checked', 'bob');
      await gov.correctMetadata(e.evidenceId, 'merchant', 'ACME',
          reason: 'typo', correctedBy: 'bob');
      final chain = await gov.audit.chain(e.evidenceId);
      expect(chain.map((r) => r.action), [
        AuditAction.created,
        AuditAction.stateChanged,
        AuditAction.metadataCorrected,
      ]);
      expect(chain[1].previousAuditHash, chain[0].auditHash);
      expect(chain.first.previousAuditHash, isNull);
      final v = await gov.audit.verify(e.evidenceId);
      expect(v.valid, isTrue);
      expect(v.recordCount, 3);
      expect(v.chainHash, chain.last.auditHash);
    });

    test('a removed, rewritten or reordered record breaks the chain', () async {
      final e = await ingest('some content here');
      await gov.transition(e.evidenceId, 'validation.complete',
          guardHolds: true);
      await gov.correctMetadata(e.evidenceId, 'tag', 'x',
          reason: 'r', correctedBy: 'me');
      final store = host.evidenceAudit;
      final chain = await store.chain(e.evidenceId);

      store.replaceChain(e.evidenceId, [chain[0], chain[2]]); // removed
      expect((await gov.audit.verify(e.evidenceId)).reason,
          contains('chain broken'));

      final forged = EvidenceAuditRecord(
          id: chain[1].id,
          evidenceId: e.evidenceId,
          action: chain[1].action,
          timestamp: chain[1].timestamp,
          performedBy: 'mallory',
          auditHash: chain[1].auditHash,
          previousAuditHash: chain[1].previousAuditHash,
          previousState: chain[1].previousState,
          newState: chain[1].newState);
      store.replaceChain(
          e.evidenceId, [chain[0], forged, chain[2]]); // rewritten
      expect(
          (await gov.audit.verify(e.evidenceId)).reason, contains('mismatch'));

      store.replaceChain(
          e.evidenceId, [chain[1], chain[0], chain[2]]); // reordered
      expect((await gov.audit.verify(e.evidenceId)).valid, isFalse);
      store.replaceChain(e.evidenceId, const []);
      expect((await gov.audit.verify(e.evidenceId)).reason,
          contains('No audit records'));
      store.replaceChain(e.evidenceId, [chain[1]]);
      expect(
          (await gov.audit.verify(e.evidenceId)).reason, contains('creation'));
    });
  });

  group('correction', () {
    test(
        'appended with the old value; the latest is effective; fixed fields refuse',
        () async {
      final e = await ingest('content of the evidence');
      await gov.correctMetadata(e.evidenceId, 'merchant', 'Acme',
          reason: 'misread', correctedBy: 'bob', supportingEvidenceId: 'ev-2');
      final second = await gov.correctMetadata(
          e.evidenceId, 'merchant', 'ACME Inc',
          reason: 'legal name', correctedBy: 'carol');
      final list = second.metadata['corrections'] as List;
      expect(list.length, 2);
      expect(list.last['previousValue'], 'Acme');
      expect(list.first['supportingEvidenceId'], 'ev-2');
      expect(EvidenceGovernance.effectiveValue(second, 'merchant'), 'ACME Inc');
      expect(EvidenceGovernance.effectiveValue(second, 'other'), isNull);
      for (final f in [
        'content',
        'contentHash',
        'capturedAt',
        'sourceUri',
        'type',
        'capturedBy'
      ]) {
        await expectLater(
            gov.correctMetadata(e.evidenceId, f, 'x',
                reason: 'r', correctedBy: 'me'),
            throwsA(isA<UncorrectableFieldError>()),
            reason: f);
      }
      await expectLater(
          gov.correctMetadata(e.evidenceId, 'merchant', 'x',
              reason: ' ', correctedBy: 'me'),
          throwsArgumentError);
    });

    test('dependents are told', () async {
      final e = await ingest('content of the evidence');
      Map<String, dynamic>? told;
      await gov.correctMetadata(e.evidenceId, 'merchant', 'X',
          reason: 'r', correctedBy: 'me', onChange: (ev, c) async => told = c);
      expect(told!['field'], 'merchant');
    });
  });

  group('supersession', () {
    test(
        'new evidence replaces the content; facts and summaries that rely on it are flagged',
        () async {
      final original = await verified('invoice total is 100 won for the lunch');
      await host.facts.saveFact(Fact(
          factId: 'f1',
          workspaceId: 'w1',
          factType: 'expense',
          summary: 'lunch 100',
          occurredAt: t0,
          candidateId: 'c',
          evidenceRefs: [original.evidenceId],
          createdAt: t0));
      await host.context.saveSummaryNode(SummaryNode(
          summaryId: 's1',
          workspaceId: 'w1',
          summaryText: 't',
          coversFactIds: const ['f1'],
          asOf: t0,
          policyVersion: '1',
          status: SummaryStatus.active,
          scope: const SummaryScope(scopeType: 'topic'),
          createdAt: t0,
          updatedAt: t0));
      final res = await gov.supersede(
        original.evidenceId,
        IngestionInput(
            workspaceId: 'w1',
            sourceId: 's1',
            sourceType: EvidenceSourceType.text,
            content: 'invoice total is 120 won for the lunch'),
        reason: 'amount corrected',
      );
      expect(res.affectedFactIds, ['f1']);
      expect(res.staleSummaryIds, ['s1']);
      expect((await host.context.getSummaryNode('s1'))!.status,
          SummaryStatus.stale);
      final old = (await host.evidence.getEvidence(original.evidenceId))!;
      expect(old.status, EvidenceStatus.superseded);
      final fresh = (await host.evidence.getEvidence(res.newId))!;
      expect(fresh.status, EvidenceStatus.verified);
      final edge = (await host.edges
              .queryEdges(const EdgeQuery(type: EdgeType.supersedes)))
          .single;
      expect((edge.sourceId, edge.targetId), (res.newId, original.evidenceId));
      expect((await gov.audit.chain(original.evidenceId)).map((r) => r.action),
          contains(AuditAction.superseded));
      expect((await gov.audit.verify(res.newId)).valid, isTrue);
    });

    test('only verified evidence, and only a related replacement', () async {
      final pending = await ingest('invoice total is 100 won');
      IngestionInput repl(String c, {String src = 's1'}) => IngestionInput(
          workspaceId: 'w1',
          sourceId: src,
          sourceType: EvidenceSourceType.text,
          content: c);
      await expectLater(
          gov.supersede(pending.evidenceId, repl('invoice total is 100 won'),
              reason: 'r'),
          throwsStateError);
      final ok = await verified('quarterly revenue report for the board',
          source: 'sx');
      await expectLater(
          gov.supersede(ok.evidenceId, repl('zzz qqq www', src: 'other'),
              reason: 'r'),
          throwsArgumentError);
      expect((await host.evidence.getEvidence(ok.evidenceId))!.status,
          EvidenceStatus.verified);
    });
  });

  group('deletion only archives', () {
    test('each reason moves to its terminal state', () async {
      final a = await verified('content a is here');
      expect(
          (await gov.requestDeletion(a.evidenceId, DeletionReason.expired))
              .status,
          EvidenceStatus.archived);
      final r = await verified('content r is here');
      expect(
          (await gov.requestDeletion(r.evidenceId, DeletionReason.retraction))
              .status,
          EvidenceStatus.deprecated);
      final d = await verified('content d is here');
      expect(
          (await gov.requestDeletion(d.evidenceId, DeletionReason.duplicate))
              .status,
          EvidenceStatus.superseded);
      // the evidence is still stored
      expect(await host.evidence.getEvidence(a.evidenceId), isNotNull);
      // invalid: not for verified evidence, but captured or quarantined evidence
      // can be rejected (a captured one goes through quarantine)
      final v = await verified('content v is here');
      await expectLater(
          gov.requestDeletion(v.evidenceId, DeletionReason.invalid),
          throwsStateError);
      final c = await ingest('content c is here');
      expect(
          (await gov.requestDeletion(c.evidenceId, DeletionReason.invalid))
              .status,
          EvidenceStatus.rejected);
      final q = await ingest('content q is here');
      await gov.transition(q.evidenceId, 'validation.suspicious',
          guardHolds: true);
      expect(
          (await gov.requestDeletion(q.evidenceId, DeletionReason.invalid))
              .status,
          EvidenceStatus.rejected);
    });

    test('compliance archives and anonymizes the person; the audit says so',
        () async {
      final e = await verified('personal content of someone');
      await gov.annotate(e.evidenceId, 'note', 'dave');
      final done =
          await gov.requestDeletion(e.evidenceId, DeletionReason.compliance);
      expect(done.status, EvidenceStatus.archived);
      expect(done.author, redactedMarker);
      expect(((done.metadata['annotations'] as List).single as Map)['author'],
          redactedMarker);
      expect(done.content, e.content); // content itself is untouched
      expect((await gov.audit.chain(e.evidenceId)).map((r) => r.action),
          containsAll([AuditAction.stateChanged, AuditAction.anonymized]));
      // and the author cannot be changed by anything else
      await expectLater(
          host.evidence.saveEvidence(done.copyWith(author: 'someone else')),
          throwsA(isA<ImmutabilityViolationError>()));
    });
  });

  group('legal hold', () {
    test(
        'blocks state change, correction, supersession and deletion until released',
        () async {
      final e = await verified('content under hold here');
      final held = await gov.applyHold(e.evidenceId,
          caseReference: 'CASE-1', reason: 'audit');
      final id = (held.metadata['legalHolds'] as List).single['id'] as String;
      expect(gov.isHeld(held), isTrue);
      await expectLater(
          gov.requestDeletion(e.evidenceId, DeletionReason.expired),
          throwsA(isA<LegalHoldError>()));
      await expectLater(
          gov.transition(e.evidenceId, 'deprecation.requested',
              guardHolds: true),
          throwsA(isA<LegalHoldError>()));
      await expectLater(
          gov.correctMetadata(e.evidenceId, 'tag', 'x',
              reason: 'r', correctedBy: 'me'),
          throwsA(isA<LegalHoldError>()));
      await expectLater(
          gov.supersede(
              e.evidenceId,
              IngestionInput(
                  workspaceId: 'w1',
                  sourceId: 's1',
                  sourceType: EvidenceSourceType.text,
                  content: 'content under hold here'),
              reason: 'r'),
          throwsA(isA<LegalHoldError>()));
      final released = await gov.releaseHold(e.evidenceId, id);
      expect(gov.isHeld(released), isFalse);
      expect(
          (await gov.requestDeletion(e.evidenceId, DeletionReason.expired))
              .status,
          EvidenceStatus.archived);
      final actions =
          (await gov.audit.chain(e.evidenceId)).map((r) => r.action);
      expect(
          actions,
          containsAll(
              [AuditAction.legalHoldApplied, AuditAction.legalHoldReleased]));
    });

    test('two holds: released only when both are', () async {
      final e = await verified('content under two holds');
      await gov.applyHold(e.evidenceId, caseReference: 'A');
      final h = await gov.applyHold(e.evidenceId, caseReference: 'B');
      final holds = h.metadata['legalHolds'] as List;
      await gov.releaseHold(e.evidenceId, holds.first['id'] as String);
      expect(
          gov.isHeld((await host.evidence.getEvidence(e.evidenceId))!), isTrue);
    });
  });

  group('rights of the data subject', () {
    test('access: the evidence, its trail and what is derived from it',
        () async {
      final e = await verified('personal data of the subject');
      await host.facts.saveFact(Fact(
          factId: 'f1',
          workspaceId: 'w1',
          factType: 't',
          summary: 'derived',
          occurredAt: t0,
          candidateId: 'c',
          evidenceRefs: [e.evidenceId],
          createdAt: t0));
      final data = await gov.accessRequest(e.evidenceId);
      expect(data['evidence']['content'], 'personal data of the subject');
      expect((data['derivations'] as List).single['factId'], 'f1');
      expect((data['auditTrail'] as List).map((r) => r['action']),
          containsAll(['created', 'stateChanged']));
      expect((await gov.audit.chain(e.evidenceId)).last.action,
          AuditAction.accessed);
    });

    test('portability in json and csv, recorded as an export', () async {
      final e = await verified('portable, "quoted" content');
      expect(await gov.exportPortable(e.evidenceId), contains('"contentHash"'));
      final csv = await gov.exportPortable(e.evidenceId, format: 'csv');
      expect(csv.split('\n').first,
          'evidenceId,author,status,contentHash,content');
      expect(csv, contains('""quoted""'));
      expect(
          (await gov.audit.chain(e.evidenceId))
              .where((r) => r.action == AuditAction.exported)
              .length,
          2);
    });
  });

  test('the chain stays valid through all of it', () async {
    final e = await verified('final check content here');
    await gov.annotate(e.evidenceId, 'n', 'x');
    await gov.requestDeletion(e.evidenceId, DeletionReason.compliance);
    expect((await gov.audit.verify(e.evidenceId)).valid, isTrue);
  });
}
