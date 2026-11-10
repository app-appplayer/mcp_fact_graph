// Storage contract §8.2-§9: batch partial failure, soft delete / archive /
// anonymize / legal hold, change data capture and the outbox, migrations.

import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:test/test.dart';

void main() {
  final t0 = DateTime.utc(2026, 6, 1, 12);

  group('batch', () {
    Future<int> op(int x, int i) async {
      if (x < 0) throw ArgumentError('negative: $x');
      return x * 2;
    }

    test('bestEffort keeps going and reports each failure', () async {
      final r = await BatchExecutor<int, int>(BatchConfig.bestEffort, op)
          .execute([1, -2, 3], (x) => '$x');
      expect(r.succeeded.map((s) => s.result), [2, 6]);
      expect(r.failed.single.index, 1);
      expect(r.failed.single.errorType, BatchErrorType.validation);
      expect(r.isPartialSuccess, isTrue);
      expect(r.successRate, closeTo(2 / 3, 1e-9));
    });

    test('failFast stops and skips the rest; what ran stays', () async {
      final r = await BatchExecutor<int, int>(BatchConfig.failFast, op)
          .execute([1, -2, 3, 4], (x) => '$x');
      expect(r.succeeded.length, 1);
      expect(r.skipped.map((s) => s.index), [2, 3]);
      expect(r.skipped.first.reason, SkipReason.previousFailure);
      expect(r.metadata.abortedEarly, isTrue);
    });

    test('allOrNothing throws and undoes what had been done, last first',
        () async {
      final undone = <int>[];
      final ex = BatchExecutor<int, int>(BatchConfig.transactional, op,
          compensate: (item, result) async => undone.add(item));
      await expectLater(ex.execute([1, 2, -3, 4], (x) => '$x'),
          throwsA(isA<BatchRollbackException>()));
      expect(undone, [4, 2, 1]); // every item was tried, then undone in reverse
    });

    test('failFastRollback stops at the first failure, then undoes', () async {
      final undone = <int>[];
      final ex = BatchExecutor<int, int>(
          const BatchConfig(failurePolicy: BatchFailurePolicy.failFastRollback),
          op,
          compensate: (item, result) async => undone.add(item));
      try {
        await ex.execute([1, -2, 3], (x) => '$x');
        fail('should throw');
      } on BatchRollbackException catch (e) {
        expect(e.rollbackRequired, isTrue);
      }
      expect(undone, [1]);
    });

    test('error threshold, max errors and total timeout abort the batch',
        () async {
      var r = await BatchExecutor<int, int>(
              const BatchConfig(
                  failurePolicy: BatchFailurePolicy.bestEffort, maxErrors: 2),
              op)
          .execute([-1, -1, 1, 1], (x) => '$x');
      expect(r.failed.length, 2);
      expect(r.skipped.length, 2);
      r = await BatchExecutor<int, int>(
              const BatchConfig(
                  failurePolicy: BatchFailurePolicy.bestEffort,
                  errorThresholdPercent: 0.4),
              op)
          .execute([1, -1, -1, 1, 1], (x) => '$x');
      expect(r.skipped.first.reason, SkipReason.errorThresholdExceeded);
      expect(
          r.skipped
              .skip(1)
              .every((s) => s.reason == SkipReason.previousFailure),
          isTrue);
      var now = t0;
      r = await BatchExecutor<int, int>(
          const BatchConfig(
              failurePolicy: BatchFailurePolicy.bestEffort,
              totalTimeout: Duration(seconds: 1)), (x, i) async {
        now = now.add(const Duration(seconds: 2));
        return x;
      }, clock: () => now).execute([1, 2, 3], (x) => '$x');
      expect(r.succeeded.length, 1);
      expect(r.skipped.first.reason, SkipReason.batchTimeout);
    });

    test('per-item timeout and parallelism', () async {
      final r = await BatchExecutor<int, int>(
          const BatchConfig(
              failurePolicy: BatchFailurePolicy.bestEffort,
              perItemTimeout: Duration(milliseconds: 20)),
          (x, i) => x == 2
              ? Future.delayed(const Duration(seconds: 1), () => x)
              : Future.value(x)).execute([1, 2, 3], (x) => '$x');
      expect(r.failed.single.errorType, BatchErrorType.timeout);
      expect(r.failed.single.retryable, isTrue);
      final p = await BatchExecutor<int, int>(
              const BatchConfig(
                  failurePolicy: BatchFailurePolicy.bestEffort, parallelism: 3),
              op)
          .execute([1, 2, 3, 4, 5], (x) => '$x');
      expect(p.succeeded.map((s) => s.result), [2, 4, 6, 8, 10]);
    });

    test('BatchOperations: create, update, delete, upsert with undo', () async {
      final store = <String, String>{'a': '1'};
      final ops = BatchOperations<MapEntry<String, String>, String>(
        idOf: (e) => e.key,
        get: (id) async =>
            store.containsKey(id) ? MapEntry(id, store[id]!) : null,
        save: (e) async => store[e.key] = e.value,
        delete: (id) async => store.remove(id),
      );
      // create: 'a' exists, so the whole transactional batch fails and 'b' is undone
      await expectLater(
          ops.createBatch([const MapEntry('b', '2'), const MapEntry('a', 'x')]),
          throwsA(isA<BatchRollbackException>()));
      expect(store, {'a': '1'});
      var r = await ops
          .createBatch([const MapEntry('b', '2'), const MapEntry('c', '3')]);
      expect(r.isFullSuccess, isTrue);
      r = await ops.updateBatch([const MapEntry('a', 'new')]);
      expect(store['a'], 'new');
      await expectLater(
          ops.updateBatch(
              [const MapEntry('a', 'again'), const MapEntry('zzz', 'x')]),
          throwsA(isA<BatchRollbackException>()));
      expect(store['a'], 'new'); // restored
      final d = await ops.deleteBatch(['b', 'c']);
      expect(d.succeeded.length, 2);
      expect(store.keys, ['a']);
      final u = await ops.upsertBatch(
          [const MapEntry('a', 'u'), const MapEntry('n', 'v')],
          strategy: UpsertStrategy.skipOnConflict);
      expect(store['a'], 'new');
      expect(store['n'], 'v');
      expect(u.succeeded.length, 2);
      await expectLater(
          ops.upsertBatch([const MapEntry('a', 'z')],
              strategy: UpsertStrategy.failOnConflict),
          throwsA(isA<BatchRollbackException>()));
    });
  });

  group('compliance', () {
    late DateTime now;
    late Map<String, Map<String, dynamic>> active;
    late InMemorySoftDeleteStore soft;
    late InMemoryArchiveRepository arch;
    late ComplianceDeleteService svc;
    final held = <String>{};

    setUp(() {
      now = t0;
      active = {
        'user/u1': {
          'userId': 'u1',
          'email': 'kim@example.com',
          'phone': '010-1234-5678',
          'ssn': '123',
          'createdAt': '2020-01-01'
        },
        'evidence/e1': {'evidenceId': 'e1', 'content': 'x'},
        'fragment/f1': {'fragmentId': 'f1', 'evidenceId': 'e1'},
        'fact/x1': {'factId': 'x1'},
        'temp/t1': {'id': 't1'},
      };
      soft = InMemorySoftDeleteStore(clock: () => now);
      arch = InMemoryArchiveRepository(clock: () => now);
      final access = EntityAccess(
        read: (t, id) async => active['$t/$id'],
        write: (t, id, d) async => active['$t/$id'] = d,
        removeActive: (t, id) async => active.remove('$t/$id'),
        children: (t, id) async =>
            t == 'evidence' ? [('fragment', 'f1')] : const [],
      );
      final anon = AnonymizationService(
        configs: const {
          'user': AnonymizationConfig(
            entityType: 'user',
            removeFields: ['ssn'],
            hashFields: [HashFieldConfig(field: 'email', salt: 's')],
            maskFields: [
              MaskFieldConfig(
                  field: 'phone', pattern: MaskPattern.keepLast, keepChars: 4)
            ],
            preserveFields: ['userId', 'createdAt'],
          ),
        },
        access: access,
        clock: () => now,
      );
      svc = ComplianceDeleteService(
        policies: {
          'default': const ComplianceDeletePolicy(
              mode: DeleteMode.softDelete, retentionDays: 90),
          'evidence': const ComplianceDeletePolicy(
              mode: DeleteMode.softDelete,
              retentionDays: 365,
              cascadeToFragments: true),
          'fact': const ComplianceDeletePolicy(
              mode: DeleteMode.archive, retentionDays: 2555),
          'user': const ComplianceDeletePolicy(mode: DeleteMode.anonymize),
          'temp': const ComplianceDeletePolicy(
              mode: DeleteMode.hardDelete, retentionDays: 7),
        },
        softDeletes: soft,
        archives: arch,
        access: access,
        anonymizer: anon,
        hasLegalHold: (t, id) async => held.contains('$t/$id'),
        clock: () => now,
      );
      held.clear();
    });

    test(
        'soft delete keeps the record, restores it, and purges after retention',
        () async {
      final r = await svc.executeDelete('evidence', 'e1',
          requestedBy: 'admin', reason: DeleteReason.userRequest);
      expect(r.mode, DeleteMode.softDelete);
      expect(r.recoverable, isTrue);
      expect(r.retentionUntil, t0.add(const Duration(days: 365)));
      expect(active.containsKey('evidence/e1'), isFalse);
      expect(r.cascaded.single.entityId, 'f1'); // cascadeToFragments
      expect(active.containsKey('fragment/f1'), isFalse);
      expect(await soft.countDeleted(), 2);
      await svc.restore('evidence', 'e1', restoredBy: 'admin');
      expect(active['evidence/e1'], {'evidenceId': 'e1', 'content': 'x'});
      expect(active.containsKey('fragment/f1'),
          isTrue); // its fragment came back with it
      expect(await soft.countDeleted(), 0);
      await svc.executeDelete('evidence', 'e1',
          requestedBy: 'admin', reason: DeleteReason.userRequest);
      now = now.add(const Duration(days: 366));
      final purged = await svc.purgeExpired();
      expect(purged.softDeleted, 2);
      expect(await soft.countDeleted(), 0);
    });

    test(
        'archive moves the record out, verifies its hash, restores; hold blocks purge',
        () async {
      final r = await svc.executeDelete('fact', 'x1',
          requestedBy: 'admin', reason: DeleteReason.retentionExpired);
      expect(r.mode, DeleteMode.archive);
      expect(r.archiveId, isNotNull);
      expect(active.containsKey('fact/x1'), isFalse);
      expect((await arch.verifyIntegrity(r.archiveId!)).isValid, isTrue);
      await arch.applyLegalHold(r.archiveId!, holdId: 'h1', reason: 'case 7');
      now = now.add(const Duration(days: 3000));
      expect(await arch.purgeExpired(), 0);
      expect((await arch.getStats()).underLegalHold, 1);
      await svc.restore('fact', 'x1', restoredBy: 'admin');
      expect(active['fact/x1'], {'factId': 'x1'});
      await arch.releaseLegalHold(r.archiveId!, 'h1');
      expect(await arch.purgeExpired(), 1);
    });

    test(
        'anonymize removes, hashes and masks; preserves what is listed; verifies; audits',
        () async {
      final r = await svc.executeDelete('user', 'u1',
          requestedBy: 'dpo',
          reason: DeleteReason.privacyRequest,
          requestId: 'REQ1');
      expect(r.recoverable, isFalse);
      final u = active['user/u1']!;
      expect(u.containsKey('ssn'), isFalse);
      expect(u['email'], isNot('kim@example.com'));
      expect((u['email'] as String).length, 64);
      expect(u['phone'], '*********5678');
      expect(u['userId'], 'u1');
      expect(u['createdAt'], '2020-01-01');
      final cfg = svc.anonymizer!.configs['user']!;
      expect((await svc.anonymizer!.verify('user', 'u1', cfg)).isValid, isTrue);
      final log = await svc.anonymizer!.getAuditLog(entityId: 'u1');
      expect(log.single.reason, AnonymizationReason.gdprErasure);
      expect(log.single.requestId, 'REQ1');
      expect(log.single.fieldsAffected, containsAll(['ssn', 'email', 'phone']));
      // the same salt gives the same hash, so records stay joinable
      expect(anonymizeData({'email': 'kim@example.com'}, cfg)['email'],
          u['email']);
    });

    test('generalization and masking patterns', () {
      final out = anonymizeData(
          {
            'born': '1990-05-17T00:00:00Z',
            'age': 34,
            'zip': '06236',
            'income': 5300,
            'name': 'Jonathan',
            'card': '1234567812345678',
          },
          const AnonymizationConfig(entityType: 'x', generalizeFields: [
            GeneralizeFieldConfig(
                field: 'born', type: GeneralizationType.dateToMonth),
            GeneralizeFieldConfig(
                field: 'age', type: GeneralizationType.ageToRange),
            GeneralizeFieldConfig(
                field: 'zip', type: GeneralizationType.zipToPrefix),
            GeneralizeFieldConfig(
                field: 'income',
                type: GeneralizationType.numericToRange,
                parameter: 1000),
          ], maskFields: [
            MaskFieldConfig(field: 'name', pattern: MaskPattern.maskMiddle),
            MaskFieldConfig(
                field: 'card',
                pattern: MaskPattern.keepFirstAndLast,
                keepChars: 4),
          ]));
      expect(out['born'], '1990-05');
      expect(out['age'], '30-39');
      expect(out['zip'], '062');
      expect(out['income'], '5000-6000');
      expect(out['name'], 'J******n');
      expect(out['card'], '12************78');
    });

    test(
        'a legal hold refuses a delete unless forced; hard delete leaves nothing',
        () async {
      held.add('evidence/e1');
      await expectLater(
          svc.executeDelete('evidence', 'e1',
              requestedBy: 'a', reason: DeleteReason.userRequest),
          throwsA(isA<LegalHoldException>()));
      expect(active.containsKey('evidence/e1'), isTrue);
      expect(svc.audit.any((a) => a.kind == 'delete.blocked'), isTrue);
      await svc.executeDelete('evidence', 'e1',
          requestedBy: 'a', reason: DeleteReason.userRequest, force: true);
      final h = await svc.executeDelete('temp', 't1',
          requestedBy: 'a', reason: DeleteReason.systemCleanup);
      expect(h.recoverable, isFalse);
      expect(await soft.findByIdIncludingDeleted('temp', 't1'), isNull);
      await expectLater(
          svc.restore('temp', 't1', restoredBy: 'a'), throwsA(anything));
    });
  });

  group('change data capture', () {
    test(
        'events are numbered, filtered by type and operation, and read since a sequence',
        () async {
      final rec = ChangeRecorder(clock: () => t0);
      await rec.record('fact', 'f1', ChangeOperation.insert,
          after: {'factId': 'f1', 'v': 1});
      await rec.record('fact', 'f1', ChangeOperation.update,
          before: {'factId': 'f1', 'v': 1}, after: {'factId': 'f1', 'v': 2});
      await rec.record('entity', 'e1', ChangeOperation.insert,
          after: {'entityId': 'e1'});
      final all = await rec.cdcSubscriber.getChangesSince(0);
      expect(all.map((e) => e.sequenceId), [1, 2, 3]);
      expect(all[1].changedFields, ['v']);
      expect(
          (await rec.cdcSubscriber.getChangesSince(1, entityTypes: ['fact']))
              .single
              .sequenceId,
          2);
      expect(
          (await rec.cdcSubscriber
                  .getChangesSince(0, operations: [ChangeOperation.insert]))
              .length,
          2);
      expect(await rec.cdcSubscriber.getLag(1), 2);
      await rec.cdcSubscriber.acknowledge('s1', 2);
      expect(await rec.cdcSubscriber.getLastAcknowledged('s1'), 2);
      final st = await rec.getCDCStatus();
      expect(st.latestSequenceId, 3);
      expect(st.subscriberLags, {'s1': 1});
      final round = ChangeEvent.fromJson(all.first.toJson());
      expect(round.eventId, all.first.eventId);
    });

    test('capture levels and filters', () async {
      Future<ChangeEvent> one(CDCPublisherConfig c) async {
        final r = ChangeRecorder(config: c, clock: () => t0);
        await r.record('fact', 'f1', ChangeOperation.update,
            before: {'factId': 'f1', 'summary': 'a', 'v': 1},
            after: {'factId': 'f1', 'summary': 'a', 'v': 2});
        return (await r.cdcSubscriber.getChangesSince(0)).single;
      }

      const sync = CDCPublishMode.sync;
      expect(
          (await one(const CDCPublisherConfig(
                  mode: sync, captureLevel: DataCaptureLevel.idsOnly)))
              .after,
          isNull);
      expect(
          (await one(const CDCPublisherConfig(
                  mode: sync,
                  captureLevel: DataCaptureLevel.changedFieldsOnly)))
              .after,
          {'v': 2});
      expect(
          (await one(const CDCPublisherConfig(
                  mode: sync, captureLevel: DataCaptureLevel.keyFieldsOnly)))
              .after,
          {'factId': 'f1'});
      expect(
          (await one(
                  const CDCPublisherConfig(mode: sync, includeBefore: false)))
              .before,
          isNull);
      final off = ChangeRecorder(
          config: const CDCPublisherConfig(
              mode: sync, excludeEntityTypes: ['fact']));
      expect(await off.record('fact', 'f', ChangeOperation.insert), isFalse);
      final ops = ChangeRecorder(
          config: const CDCPublisherConfig(
              mode: sync, includeOperations: [ChangeOperation.delete]));
      expect(await ops.record('fact', 'f', ChangeOperation.insert), isFalse);
      expect(await ops.record('fact', 'f', ChangeOperation.delete), isTrue);
      await ops.setCDCEnabled(false);
      expect(await ops.record('fact', 'f', ChangeOperation.delete), isFalse);
    });

    test(
        'outbox mode: written first, published by the processor, retried, then failed',
        () async {
      var now = t0;
      final rec = ChangeRecorder(
          config: const CDCPublisherConfig(mode: CDCPublishMode.outbox),
          clock: () => now);
      await rec.record('fact', 'f1', ChangeOperation.insert,
          after: {'factId': 'f1'});
      expect((await rec.outbox.getStats()).pendingCount, 1);
      expect(await rec.log.getLatestSequenceId(), 0); // nothing published yet
      final proc = OutboxProcessor(rec.outbox, rec.log);
      final res = await proc.processPending();
      expect(res.published, 1);
      expect(await rec.log.getLatestSequenceId(), 1);
      expect((await rec.outbox.getStats()).publishedCount, 1);
      now = now.add(const Duration(hours: 25));
      expect(await rec.outbox.cleanupPublished(const Duration(hours: 24)), 1);

      final broken = _FailingPublisher();
      final box = InMemoryOutbox(clock: () => now);
      await box.add(OutboxEntry(
          entryId: 'o1',
          entityType: 'fact',
          entityId: 'f',
          operation: ChangeOperation.insert,
          payload: const {},
          createdAt: now));
      final p2 = OutboxProcessor(
          box, broken, const OutboxProcessorConfig(maxRetries: 2));
      expect((await p2.processPending()).retried, 1);
      expect((await p2.processPending()).retried, 1);
      expect((await p2.processPending()).failed, 1);
      expect((await box.getStats()).failedCount, 1);
      now = now.add(const Duration(minutes: 10));
      await box.retryFailed();
      expect((await box.getStats()).pendingCount, 1);
    });

    test('a failing publish is retried with backoff and then raised', () async {
      final slept = <Duration>[];
      final rec = _RecorderWithFailingLog(slept);
      await expectLater(rec.record('fact', 'f', ChangeOperation.insert),
          throwsA(isA<StateError>()));
      expect(slept, [
        const Duration(milliseconds: 100),
        const Duration(milliseconds: 200),
        const Duration(milliseconds: 400)
      ]);
      expect((await rec.getCDCStatus()).lastError, contains('down'));
    });

    test('the runtime records every write when given a recorder', () async {
      final host = InMemoryStorageContainer();
      final rec = ChangeRecorder(clock: () => t0);
      final rt = FactGraphRuntime.fromStorages(host,
          defaultWorkspaceId: 'w1', changeRecorder: rec);
      final ev = await rt.evidenceService.ingestEvidence(IngestionInput(
          workspaceId: 'w1',
          sourceId: 's',
          sourceType: EvidenceSourceType.text,
          content: 'hello world'));
      await rt.factGraphService.resolveOrCreateEntity(
          workspaceId: 'w1', type: 'person', name: 'Kim');
      final changes = await rec.cdcSubscriber.getChangesSince(0);
      expect(changes.map((c) => '${c.entityType}:${c.operation.name}'),
          containsAll(['evidence:insert', 'entity:insert']));
      expect(changes.firstWhere((c) => c.entityType == 'evidence').entityId,
          ev.evidenceId);
      final before = changes.length;
      await host.evidence.getEvidence(ev.evidenceId); // reads are not changes
      expect((await rec.cdcSubscriber.getChangesSince(0)).length, before);
    });

    test('subscribe delivers events published after it starts', () async {
      final rec = ChangeRecorder(clock: () => t0);
      final got = <int>[];
      final sub = rec.cdcSubscriber.subscribe(
          entityTypes: ['fact']).listen((e) => got.add(e.sequenceId));
      await rec.record('fact', 'a', ChangeOperation.insert);
      await rec.record('entity', 'b', ChangeOperation.insert);
      await rec.record('fact', 'c', ChangeOperation.insert);
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(got, [1, 3]);
      await sub.cancel();
    });
  });

  group('migrations', () {
    test(
        'applies the registered ones above the current version, in order, once',
        () async {
      var version = 0;
      final log = <String>[];
      final m = MigrationRunner<List<String>>(
        db: log,
        readVersion: () async => version,
        writeVersion: (v) async => version = v,
      );
      m.registerMigration(
          2,
          FunctionMigration<List<String>>(
              (db) async => db.add('up2'), (db) async => db.add('down2')));
      m.registerMigration(
          1, FunctionMigration<List<String>>((db) async => db.add('up1')));
      expect(
          () => m.registerMigration(
              1, FunctionMigration<List<String>>((db) async {})),
          throwsA(isA<DuplicateException>()));
      await m.migrate();
      expect(log, ['up1', 'up2']);
      expect(await m.getSchemaVersion(), 2);
      await m.migrate();
      expect(log.length, 2);
      await m.migrateDownTo(1);
      expect(log.last, 'down2');
      expect(version, 1);
      await expectLater(m.migrateDownTo(0),
          throwsA(isA<ConstraintException>())); // 1 has no down
    });

    test('a failing migration leaves the earlier ones applied', () async {
      var version = 0;
      final m = MigrationRunner<int>(
          db: 0,
          readVersion: () async => version,
          writeVersion: (v) async => version = v);
      m.registerMigration(1, FunctionMigration<int>((_) async {}));
      m.registerMigration(
          2, FunctionMigration<int>((_) async => throw StateError('bad')));
      await expectLater(m.migrate(), throwsStateError);
      expect(version, 1);
    });
  });
}

class _FailingPublisher implements CDCPublisher {
  @override
  Future<void> publish(ChangeEvent event) async => throw StateError('down');
  @override
  Future<void> publishBatch(List<ChangeEvent> events) async =>
      throw StateError('down');
  @override
  Future<int> getLatestSequenceId() async => 0;
  @override
  Future<bool> isHealthy() async => false;
}

class _RecorderWithFailingLog extends ChangeRecorder {
  _RecorderWithFailingLog(List<Duration> slept)
      : super(
          config: const CDCPublisherConfig(mode: CDCPublishMode.sync),
          log: _FailingLog(),
          sleep: (d) async => slept.add(d),
        );
}

class _FailingLog extends InMemoryChangeLog {
  @override
  Future<void> publish(ChangeEvent event) async => throw StateError('down');
}
