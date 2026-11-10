// Soft delete, archive, anonymization and the compliance flow: the branches
// that the main storage-layer test leaves out.

import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:test/test.dart';

void main() {
  final t0 = DateTime.utc(2026, 6, 1, 12);
  late DateTime now;
  setUp(() => now = t0);

  group('soft delete store', () {
    test('queries, counts and purges by type and age', () async {
      final soft = InMemorySoftDeleteStore(clock: () => now);
      await soft.softDelete('a', '1', {'x': 1},
          deletedBy: 'u',
          type: DeletionType.userRequest,
          retentionPeriod: const Duration(days: 1));
      now = t0.add(const Duration(days: 2));
      await soft.softDelete('b', '2', {'x': 2},
          deletedBy: 'u', type: DeletionType.compliance);
      expect(await soft.queryIncludingDeleted(), hasLength(2));
      expect(
          (await soft.queryIncludingDeleted(entityType: 'b')).single.entityId,
          '2');
      expect(
          await soft.queryIncludingDeleted(
              deletedAfter: t0.add(const Duration(days: 1))),
          hasLength(1));
      expect(
          await soft.queryIncludingDeleted(
              deletedBefore: t0.add(const Duration(days: 1))),
          hasLength(1));
      expect(
          await soft.queryIncludingDeleted(
              deletionType: DeletionType.compliance),
          hasLength(1));
      expect(
          await soft.queryIncludingDeleted(limit: 1, offset: 1), hasLength(1));
      expect(
          await soft.countDeleted(
              deletedAfter: t0.add(const Duration(days: 1))),
          1);
      expect(
          await soft.countDeleted(
              deletedBefore: t0.add(const Duration(days: 1))),
          1);
      expect(
          await soft.purgeDeleted(
              olderThan: Duration.zero, type: DeletionType.compliance),
          1);
      expect(await soft.purgeDeleted(olderThan: Duration.zero), 1);
      await expectLater(soft.restore('a', '1', restoredBy: 'u'),
          throwsA(isA<NotFoundException>()));
    });
  });

  group('archive repository', () {
    late InMemoryArchiveRepository arch;
    setUp(() => arch = InMemoryArchiveRepository(clock: () => now));

    test('batch, lookup, query filters, stats', () async {
      final batch = await arch.archiveBatch([
        ArchiveRequest(
            entityType: 'fact',
            entityId: '1',
            data: const {'v': 1, 'version': '3'},
            archivedBy: 'u',
            reason: ArchiveReason.userRequest,
            policyId: 'p',
            customRetention: const Duration(days: 10),
            tags: const {'t': 'x'}),
        ArchiveRequest(
            entityType: 'fact',
            entityId: '2',
            data: const {'v': 2},
            archivedBy: 'u',
            reason: ArchiveReason.compliance),
      ]);
      expect(batch.succeeded, hasLength(2));
      expect(
          (await arch.findByOriginalId('fact', '1'))!.metadata.originalVersion,
          '3');
      now = t0.add(const Duration(days: 1));
      await arch.archive('fact', '1', const {'v': 1},
          archivedBy: 'u', reason: ArchiveReason.migration);
      expect((await arch.findByOriginalId('fact', '1'))!.metadata.reason,
          ArchiveReason.migration); // the newest
      expect(await arch.findByOriginalId('fact', 'zz'), isNull);
      expect(await arch.findById('nope'), isNull);

      expect(await arch.query(entityType: 'fact'), hasLength(3));
      expect(await arch.query(entityType: 'other'), isEmpty);
      expect(await arch.query(archivedAfter: t0.add(const Duration(hours: 1))),
          hasLength(1));
      expect(await arch.query(archivedBefore: t0.add(const Duration(hours: 1))),
          hasLength(2));
      expect(await arch.query(reason: ArchiveReason.compliance), hasLength(1));
      expect(await arch.query(tags: {'t': 'x'}), hasLength(1));
      expect(await arch.query(limit: 1, offset: 1), hasLength(1));

      final stats = await arch.getStats();
      expect(stats.totalArchives, 3);
      expect(stats.expiringSoon, greaterThanOrEqualTo(1));
      expect(stats.compressionRatio, 1.0);
      expect(
          const ArchiveStats(
                  totalArchives: 0,
                  totalSizeBytes: 0,
                  compressedSizeBytes: 0,
                  countByEntityType: {},
                  countByReason: {},
                  expiringSoon: 0,
                  underLegalHold: 0)
              .compressionRatio,
          1.0);
      expect(const EncryptionConfig().algorithm, 'aes256');
    });

    test('missing archives are reported; holds expire on their release date',
        () async {
      await expectLater(
          arch.restore('nope'), throwsA(isA<NotFoundException>()));
      await expectLater(
          arch.verifyIntegrity('nope'), throwsA(isA<NotFoundException>()));
      await expectLater(arch.applyLegalHold('nope', holdId: 'h', reason: 'r'),
          throwsA(isA<NotFoundException>()));
      final rec = await arch.archive('fact', '1', const {'v': 1},
          archivedBy: 'u', reason: ArchiveReason.legalHold);
      await arch.applyLegalHold(rec.archiveId,
          holdId: 'h',
          reason: 'case',
          releaseDate: t0.add(const Duration(days: 1)));
      expect(arch.isHeld(rec.archiveId), isTrue);
      now = t0.add(const Duration(days: 2));
      expect(arch.isHeld(rec.archiveId), isFalse); // the hold ran out
      expect(arch.isHeld('unknown'), isFalse);
      await arch.releaseLegalHold('unknown', 'h');
    });

    test('a record that no longer matches its hash does not restore', () async {
      final repo = _TamperedArchive(clock: () => now);
      final rec = await repo.archive('fact', '1', const {'v': 1},
          archivedBy: 'u', reason: ArchiveReason.userRequest);
      expect((await repo.verifyIntegrity(rec.archiveId)).isValid, isFalse);
      await expectLater(
          repo.restore(rec.archiveId), throwsA(isA<ConstraintException>()));
    });
  });

  group('anonymization', () {
    late Map<String, Map<String, dynamic>> store;
    late AnonymizationService svc;
    setUp(() {
      store = {
        'user/1': {
          'ssn': '1',
          'email': 'a@b.c',
          'phone': '555',
          'name': 'x',
          'born': '1990-05-17',
          'keep': 'k'
        }
      };
      svc = AnonymizationService(
        configs: const {
          'user': AnonymizationConfig(entityType: 'user', removeFields: [
            'ssn'
          ], hashFields: [
            HashFieldConfig(field: 'email', algorithm: 'sha512', salt: 's'),
            HashFieldConfig(field: 'name', algorithm: 'sha1'),
            HashFieldConfig(field: 'missing'),
          ], maskFields: [
            MaskFieldConfig(
                field: 'phone', pattern: MaskPattern.keepFirst, keepChars: 1),
            MaskFieldConfig(field: 'keep', pattern: MaskPattern.replaceAll),
          ], generalizeFields: [
            GeneralizeFieldConfig(
                field: 'born', type: GeneralizationType.dateToYear),
          ], preserveFields: [
            'keep'
          ]),
        },
        access: EntityAccess(
          read: (t, id) async => store['$t/$id'],
          write: (t, id, d) async => store['$t/$id'] = d,
          removeActive: (t, id) async => store.remove('$t/$id'),
        ),
        clock: () => now,
      );
    });

    test('hash algorithms, keep-first masking and year generalization',
        () async {
      final cfg = svc.configs['user']!;
      final out = svc.anonymize('user', store['user/1']!, cfg);
      expect((out['email'] as String).length, 128); // sha512
      expect((out['name'] as String).length, 40); // sha1
      expect(out['phone'], '5**');
      expect(out['keep'], 'k'); // preserved
      expect(out['born'], '1990');
      expect(out.containsKey('ssn'), isFalse);
    });

    test('mask, generalize and parse failures', () {
      final out = anonymizeData(
          {
            'a': 'abc',
            'b': 'notadate',
            'c': 'x',
            'd': 7,
            'e': 'xx',
            'f': 'Paris',
            'g': 'abcdef',
            'h': 'hello'
          },
          const AnonymizationConfig(entityType: 'x', maskFields: [
            MaskFieldConfig(field: 'a', pattern: MaskPattern.replaceAll),
            MaskFieldConfig(field: 'e', pattern: MaskPattern.maskMiddle),
            MaskFieldConfig(field: 'missing', pattern: MaskPattern.replaceAll),
          ], generalizeFields: [
            GeneralizeFieldConfig(
                field: 'b', type: GeneralizationType.dateToYear),
            GeneralizeFieldConfig(
                field: 'c', type: GeneralizationType.ageToRange),
            GeneralizeFieldConfig(
                field: 'd', type: GeneralizationType.numericToRange),
            GeneralizeFieldConfig(
                field: 'f',
                type: GeneralizationType.locationToRegion,
                parameter: {'Paris': 'EU'}),
            GeneralizeFieldConfig(
                field: 'g', type: GeneralizationType.zipToPrefix, parameter: 2),
            GeneralizeFieldConfig(
                field: 'h', type: GeneralizationType.locationToRegion),
            GeneralizeFieldConfig(
                field: 'absent', type: GeneralizationType.dateToMonth),
          ]));
      expect(out['a'], '***');
      expect(out['e'], '**');
      expect(out['b'], isNull);
      expect(out['c'], isNull);
      expect(out['d'], '0-10');
      expect(out['f'], 'EU');
      expect(out['g'], 'ab');
      expect(out['h'], 'other');
      expect(
          anonymizeData(
              {'x': null},
              const AnonymizationConfig(entityType: 'x', generalizeFields: [
                GeneralizeFieldConfig(
                    field: 'x', type: GeneralizationType.dateToYear)
              ]))['x'],
          isNull);
      expect(
          anonymizeData(
              {'d': '2026-03-04'},
              const AnonymizationConfig(entityType: 'x', generalizeFields: [
                GeneralizeFieldConfig(
                    field: 'd', type: GeneralizationType.dateToMonth)
              ]))['d'],
          '2026-03');
      expect(
          anonymizeData(
              {'d': 'bad'},
              const AnonymizationConfig(entityType: 'x', generalizeFields: [
                GeneralizeFieldConfig(
                    field: 'd', type: GeneralizationType.dateToMonth)
              ]))['d'],
          isNull);
      expect(
          anonymizeData(
              {'d': 'bad'},
              const AnonymizationConfig(entityType: 'x', generalizeFields: [
                GeneralizeFieldConfig(
                    field: 'd', type: GeneralizationType.numericToRange)
              ]))['d'],
          isNull);
    });

    test('errors, batch and the audit log filters', () async {
      await expectLater(
          svc.anonymizeEntity('nothing', '1',
              requestedBy: 'u', reason: AnonymizationReason.legal),
          throwsA(isA<ConstraintException>()));
      await expectLater(
          svc.anonymizeEntity('user', 'zz',
              requestedBy: 'u', reason: AnonymizationReason.legal),
          throwsA(isA<NotFoundException>()));
      final batch = await svc.anonymizeBatch('user', ['1', 'zz'],
          requestedBy: 'u', reason: AnonymizationReason.accountDeletion);
      expect(batch.succeeded, hasLength(1));
      expect(batch.failed, hasLength(1));
      expect(await svc.getAuditLog(entityType: 'user'), hasLength(1));
      expect(await svc.getAuditLog(entityType: 'other'), isEmpty);
      expect(await svc.getAuditLog(entityId: 'zz'), isEmpty);
      expect(await svc.getAuditLog(after: t0.subtract(const Duration(days: 1))),
          hasLength(1));
      expect(
          await svc.getAuditLog(before: t0.subtract(const Duration(days: 1))),
          isEmpty);
    });

    test('verification reports what is left', () async {
      store['user/2'] = {'ssn': '1', 'email': 'plain', 'phone': 'plain'};
      final r = await svc.verify('user', '2', svc.configs['user']!);
      expect(r.isValid, isFalse);
      expect(
          r.problems,
          containsAll([
            'ssn was not removed',
            'email is not hashed',
            'phone is not masked'
          ]));
      await expectLater(svc.verify('user', 'zz', svc.configs['user']!),
          throwsA(isA<NotFoundException>()));
    });
  });

  group('compliance delete service', () {
    late Map<String, Map<String, dynamic>> active;
    late InMemorySoftDeleteStore soft;
    late InMemoryArchiveRepository arch;
    EntityAccess access() => EntityAccess(
          read: (t, id) async => active['$t/$id'],
          write: (t, id, d) async => active['$t/$id'] = d,
          removeActive: (t, id) async => active.remove('$t/$id'),
          children: (t, id) async => t == 'evidence'
              ? [('fragment', 'gone'), ('fragment', 'f1')]
              : const [],
        );
    ComplianceDeleteService service(
            Map<String, ComplianceDeletePolicy> policies,
            {AnonymizationService? anon}) =>
        ComplianceDeleteService(
            policies: policies,
            softDeletes: soft,
            archives: arch,
            access: access(),
            anonymizer: anon,
            clock: () => now);
    setUp(() {
      active = {
        'evidence/e1': {'id': 'e1'},
        'fragment/f1': {'id': 'f1'},
        'fact/x1': {'id': 'x1'},
        'user/u1': {'id': 'u1'},
        'note/n1': {'id': 'n1'},
      };
      soft = InMemorySoftDeleteStore(clock: () => now);
      arch = InMemoryArchiveRepository(clock: () => now);
    });

    test('a policy is required; a missing record is reported', () async {
      final none = service({});
      expect(() => none.policyFor('x'), throwsA(isA<ConstraintException>()));
      await expectLater(
          none.executeDelete('x', '1',
              requestedBy: 'u', reason: DeleteReason.userRequest),
          throwsA(isA<ConstraintException>()));
      final s = service({
        'default': const ComplianceDeletePolicy(mode: DeleteMode.softDelete)
      });
      await expectLater(
          s.executeDelete('note', 'zz',
              requestedBy: 'u', reason: DeleteReason.userRequest),
          throwsA(isA<NotFoundException>()));
    });

    test('every reason maps to its archive and soft-delete type', () async {
      for (final reason in DeleteReason.values) {
        active['fact/r-${reason.name}'] = {'id': reason.name};
        final s = service({
          'default': const ComplianceDeletePolicy(mode: DeleteMode.archive)
        });
        final r = await s.executeDelete('fact', 'r-${reason.name}',
            requestedBy: 'u', reason: reason);
        expect(r.archiveId, isNotNull, reason: reason.name);
        active['note/r-${reason.name}'] = {'id': reason.name};
        final soft2 = service({
          'default': const ComplianceDeletePolicy(mode: DeleteMode.softDelete)
        });
        await soft2.executeDelete('note', 'r-${reason.name}',
            requestedBy: 'u', reason: reason);
      }
      expect(await soft.countDeleted(), DeleteReason.values.length);
    });

    test('anonymize needs a service, and maps reasons', () async {
      final s = service({
        'default': const ComplianceDeletePolicy(mode: DeleteMode.anonymize)
      });
      await expectLater(
          s.executeDelete('user', 'u1',
              requestedBy: 'u', reason: DeleteReason.userRequest),
          throwsA(isA<ConstraintException>()));
      final anon = AnonymizationService(
          configs: const {'user': AnonymizationConfig(entityType: 'user')},
          access: access(),
          clock: () => now);
      final withAnon = service(
          {'default': const ComplianceDeletePolicy(mode: DeleteMode.anonymize)},
          anon: anon);
      for (final reason in [
        DeleteReason.userRequest,
        DeleteReason.retentionExpired,
        DeleteReason.administrative
      ]) {
        await withAnon.executeDelete('user', 'u1',
            requestedBy: 'u', reason: reason);
      }
      expect((await anon.getAuditLog()).map((e) => e.reason), [
        AnonymizationReason.accountDeletion,
        AnonymizationReason.retentionPolicy,
        AnonymizationReason.legal
      ]);
    });

    test('cascade skips a child that is already gone', () async {
      final s = service({
        'default': const ComplianceDeletePolicy(mode: DeleteMode.softDelete),
        'evidence': const ComplianceDeletePolicy(
            mode: DeleteMode.softDelete, cascadeToFragments: true),
      });
      final r = await s.executeDelete('evidence', 'e1',
          requestedBy: 'u', reason: DeleteReason.userRequest);
      expect(r.cascaded, hasLength(1)); // 'gone' has no record
    });

    test(
        'restore: not allowed, from an archive id, archive not found, a child already restored',
        () async {
      final noRestore = service({
        'default': const ComplianceDeletePolicy(
            mode: DeleteMode.softDelete, allowRestore: false)
      });
      await expectLater(noRestore.restore('note', 'n1', restoredBy: 'u'),
          throwsA(isA<ConstraintException>()));

      final archived = service(
          {'default': const ComplianceDeletePolicy(mode: DeleteMode.archive)});
      final r = await archived.executeDelete('fact', 'x1',
          requestedBy: 'u', reason: DeleteReason.userRequest);
      await archived.restore('fact', 'x1',
          restoredBy: 'u', archiveId: r.archiveId);
      expect(active['fact/x1'], {'id': 'x1'});
      await expectLater(archived.restore('fact', 'never', restoredBy: 'u'),
          throwsA(isA<NotFoundException>()));

      final withChildren = service({
        'default': const ComplianceDeletePolicy(mode: DeleteMode.softDelete),
        'evidence': const ComplianceDeletePolicy(
            mode: DeleteMode.softDelete, cascadeToFragments: true),
      });
      await withChildren.executeDelete('evidence', 'e1',
          requestedBy: 'u', reason: DeleteReason.userRequest);
      await soft.restore('fragment', 'f1',
          restoredBy: 'u'); // the child is already back
      await withChildren.restore('evidence', 'e1', restoredBy: 'u');
      expect(active['evidence/e1'], {'id': 'e1'});
    });
  });
}

class _TamperedArchive extends InMemoryArchiveRepository {
  _TamperedArchive({super.clock});
  @override
  Future<IntegrityCheckResult> verifyIntegrity(String archiveId) async {
    final r = await super.verifyIntegrity(archiveId);
    return IntegrityCheckResult(
        archiveId: archiveId,
        isValid: false,
        error: 'hash mismatch',
        expectedHash: r.expectedHash,
        actualHash: 'other',
        checkedAt: r.checkedAt);
  }
}
