// Automation (FR-AUTO-001): cron schedules, conditions, one run per
// occurrence, run records, retry with backoff, dry run.

import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:test/test.dart';

void main() {
  group('CronSchedule', () {
    DateTime t(int h, int m, [int d = 1, int mo = 6]) =>
        DateTime.utc(2026, mo, d, h, m);

    test('fields: numbers, lists, ranges, steps', () {
      final c = CronSchedule.tryParse('*/15 9-17 * * 1-5')!;
      // 2026-06-01 is a Monday.
      expect(c.matches(t(9, 0)), isTrue);
      expect(c.matches(t(9, 15)), isTrue);
      expect(c.matches(t(9, 10)), isFalse);
      expect(c.matches(t(18, 0)), isFalse);
      expect(c.matches(t(9, 0, 6)), isFalse); // Saturday
      final list = CronSchedule.tryParse('0,30 8 1,15 * *')!;
      expect(list.matches(t(8, 30, 15)), isTrue);
      expect(list.matches(t(8, 30, 2)), isFalse);
      final stepRange = CronSchedule.tryParse('0-30/10 * * * *')!;
      expect([0, 10, 20, 30, 40].map((m) => stepRange.matches(t(5, m))),
          [true, true, true, true, false]);
    });

    test(
        'day of week: Sunday is 0 and 7; day-of-month or day-of-week when both',
        () {
      expect(CronSchedule.tryParse('0 0 * * 0')!.matches(t(0, 0, 7)), isTrue);
      expect(CronSchedule.tryParse('0 0 * * 7')!.matches(t(0, 0, 7)), isTrue);
      final either =
          CronSchedule.tryParse('0 0 13 * 5')!; // the 13th or Fridays
      expect(either.matches(t(0, 0, 13)), isTrue); // Saturday the 13th
      expect(either.matches(t(0, 0, 5)), isTrue); // Friday the 5th
      expect(either.matches(t(0, 0, 4)), isFalse);
    });

    test('time zones: UTC and fixed offsets', () {
      final c = CronSchedule.tryParse('0 9 * * *')!;
      expect(c.matches(t(0, 0), 'UTC+09:00'), isTrue); // 09:00 in Seoul
      expect(c.matches(t(9, 0), 'UTC'), isTrue);
      expect(c.matches(t(9, 0), 'UTC+09:00'), isFalse);
      expect(c.matches(t(14, 0), 'UTC-05:00'), isTrue);
      expect(c.matches(t(9, 0), 'Asia/Seoul'), isFalse); // not supported
    });

    test('bad expressions do not parse', () {
      for (final bad in [
        '',
        '* * * *',
        '60 * * * *',
        '* 24 * * *',
        '* * 0 * *',
        '* * * 13 *',
        '*/0 * * * *',
        '5-3 * * * *',
        'a * * * *',
        '1-2-3 * * * *',
      ]) {
        expect(CronSchedule.tryParse(bad), isNull, reason: bad);
      }
    });

    test('next finds the following fire', () {
      final c = CronSchedule.tryParse('30 2 * * *')!;
      expect(c.next(DateTime.utc(2026, 6, 1, 2, 30)),
          DateTime.utc(2026, 6, 2, 2, 30));
      expect(c.next(DateTime.utc(2026, 6, 1, 0, 0)),
          DateTime.utc(2026, 6, 1, 2, 30));
    });
  });

  group('AutomationService', () {
    late InMemoryStorageContainer c;
    late AutomationService service;
    late DateTime now;

    Automation job(
      String id, {
      AutomationTriggerType trigger = AutomationTriggerType.schedule,
      String cron = '0 9 * * *',
      String? condition,
      RetryPolicy retry = const RetryPolicy(maxRetries: 2, backoffSeconds: 60),
      String strategy = 'time-based',
      bool enabled = true,
    }) =>
        Automation(
          jobId: id,
          name: id,
          trigger: trigger,
          condition: condition,
          action: 'report',
          enabled: enabled,
          scheduleMeta: trigger == AutomationTriggerType.schedule
              ? ScheduleMeta(cron: cron)
              : null,
          retryPolicy: retry,
          idempotencyKeyStrategy: strategy,
          createdAt: DateTime(2026),
          updatedAt: DateTime(2026),
        );

    setUp(() {
      c = InMemoryStorageContainer();
      now = DateTime.utc(2026, 6, 1, 9, 0);
      service = AutomationService(
        automations: c.automations,
        runs: c.runs,
        clock: () => now,
      );
    });

    group('definitions', () {
      test('upsert creates, then replaces, and computes the next run',
          () async {
        final first = await service.upsert(job('daily'));
        expect(first.created, isTrue);
        expect(first.automation.nextRunAt, DateTime.utc(2026, 6, 2, 9, 0));
        final again = await service.upsert(job('daily', cron: '0 10 * * *'));
        expect(again.created, isFalse);
        expect(again.automation.scheduleMeta!.cron, '0 10 * * *');
        expect(again.automation.createdAt, first.automation.createdAt);
      });

      test('a scheduled job needs a valid cron, a conditional one a condition',
          () async {
        await expectLater(
            service.upsert(job('bad', cron: 'nope')), throwsArgumentError);
        await expectLater(
            service.upsert(job('bad2',
                trigger: AutomationTriggerType.condition, condition: 'x >')),
            throwsArgumentError);
        await expectLater(
            service
                .upsert(job('bad3', trigger: AutomationTriggerType.condition)),
            throwsArgumentError);
        expect(
            (await service.upsert(
                    job('manual', trigger: AutomationTriggerType.manual)))
                .created,
            isTrue);
      });

      test('setEnabled switches a job off and on', () async {
        await service.upsert(job('daily'));
        expect((await service.setEnabled('daily', false)).enabled, isFalse);
        expect(await service.due(now), isEmpty);
        await service.setEnabled('daily', true);
        expect(await service.due(now), hasLength(1));
        await expectLater(
            service.setEnabled('nope', true), throwsArgumentError);
      });
    });

    group('what is due', () {
      test(
          'scheduled jobs are due in their minute, conditional ones when the condition holds',
          () async {
        await service.upsert(job('nine'));
        await service.upsert(job('noon', cron: '0 12 * * *'));
        await service.upsert(job('cond',
            trigger: AutomationTriggerType.condition,
            condition: 'backlog > 10'));
        await service
            .upsert(job('manual', trigger: AutomationTriggerType.manual));
        final at9 = await service.due(now, context: {'backlog': 3});
        expect(at9.map((d) => d.automation.jobId), ['nine']);
        final busy = await service.due(now, context: {'backlog': 50});
        expect(busy.map((d) => d.automation.jobId), ['nine', 'cond']);
        final noon = await service.due(DateTime.utc(2026, 6, 1, 12, 0, 40));
        expect(noon.map((d) => d.automation.jobId), ['noon']);
        expect(noon.single.scheduledAt, DateTime.utc(2026, 6, 1, 12, 0));
      });

      test('keys follow the job\'s strategy', () async {
        final t = DateTime.utc(2026, 6, 1, 9, 5);
        expect(
            service.idempotencyKey(job('j'), t), 'j:2026-06-01T09:05:00.000Z');
        expect(service.idempotencyKey(job('j', strategy: 'period-daily'), t),
            'j:2026-06-01');
        expect(service.idempotencyKey(job('j', strategy: 'period-hourly'), t),
            'j:2026-06-01T09');
        expect(
            service.idempotencyKey(job('j', strategy: 'content-based'), t,
                content: 'sha1'),
            'j:sha1');
        expect(
            () =>
                service.idempotencyKey(job('j', strategy: 'request-based'), t),
            throwsArgumentError);
      });
    });

    group('one run per occurrence', () {
      test('a second claim for the same occurrence is refused', () async {
        final a = (await service.upsert(job('daily'))).automation;
        final first = await service.claimRun(a, now);
        expect(first, isNotNull);
        expect(first!.status, RunStatus.running);
        expect(await service.claimRun(a, now), isNull);
        expect(await service.claimRun(a, now.add(const Duration(days: 1))),
            isNotNull);
      });

      test('two callers claiming at once get one run between them', () async {
        final a = (await service.upsert(job('daily'))).automation;
        final claims = await Future.wait([
          for (var i = 0; i < 8; i++) service.claimRun(a, now),
        ]);
        expect(claims.where((r) => r != null), hasLength(1));
        expect(await c.runs.getRunsForAutomation('daily'), hasLength(1));
      });

      test('runDue twice for the same minute runs the job once', () async {
        await service.upsert(job('daily'));
        var ran = 0;
        Future<RunOutput?> exec(Automation a, Run r) async {
          ran++;
          return const RunOutput(metrics: {'rows': 12});
        }

        final first = await service.runDue(exec, asOf: now);
        expect(first.totalDue, 1);
        expect(first.executed.single.status, RunStatus.success);
        expect(first.skipped, isEmpty);
        final second = await service.runDue(exec, asOf: now);
        expect(second.executed, isEmpty);
        expect(second.skipped.single.jobId, 'daily');
        expect(ran, 1);
        final run = (await c.runs.getRunsForAutomation('daily')).single;
        expect(run.status, RunStatus.success);
        expect(run.finishedAt, isNotNull);
        expect(run.output!.metrics['rows'], 12);
        expect(run.output!.metrics['attempts'], 1);
        expect(run.logs.map((l) => l.message), ['claimed', 'success']);
        expect(run.input.params['scheduledAt'], '2026-06-01T09:00:00.000Z');
        final stored = (await c.automations.getAutomation('daily'))!;
        expect(stored.lastRunAt, now);
        expect(stored.nextRunAt, DateTime.utc(2026, 6, 2, 9, 0));
      });

      test('a dry run reports what is due and claims nothing', () async {
        await service.upsert(job('daily'));
        final r = await service.runDue((a, run) async => null,
            asOf: now, dryRun: true);
        expect(r.totalDue, 1);
        expect(r.executed.single.runId, isNull);
        expect(await c.runs.getRunsForAutomation('daily'), isEmpty);
      });

      test('a skipped occurrence is recorded and is not run again', () async {
        final a = (await service.upsert(job('daily'))).automation;
        final run = (await service.claimRun(a, now))!;
        final skipped = await service.skip(run.runId, 'holiday');
        expect(skipped.status, RunStatus.skipped);
        final r = await service.runDue((a, run) async => null, asOf: now);
        expect(r.executed, isEmpty);
        expect(r.skipped, hasLength(1));
      });
    });

    group('retry with backoff', () {
      Future<Run> lastRun() async =>
          (await c.runs.getRunsForAutomation('daily')).single;

      test('a failure is recorded, retried after its backoff, then succeeds',
          () async {
        await service.upsert(job('daily'));
        var calls = 0;
        Future<RunOutput?> flaky(Automation a, Run r) async {
          calls++;
          if (calls < 3) throw StateError('network down');
          return null;
        }

        var r = await service.runDue(flaky, asOf: now);
        expect(r.executed.single.status, RunStatus.failed);
        expect(r.failed, 1);
        var run = await lastRun();
        expect(run.status, RunStatus.failed);
        expect(run.errorMessage, contains('network down'));
        expect(run.output!.metrics['nextRetryAt'], '2026-06-01T09:01:00.000Z');

        // Not yet: the backoff has not passed.
        now = DateTime.utc(2026, 6, 1, 9, 0, 30);
        // (The 09:00 occurrence is still this minute's, but it already has its
        // run, so it is skipped rather than run again.)
        r = await service.runDue(flaky, asOf: now);
        expect(r.executed, isEmpty);
        expect(r.skipped, hasLength(1));
        expect(calls, 1);

        // Backoff passed: the retry runs (attempt 2), fails again, backs off longer.
        now = DateTime.utc(2026, 6, 1, 9, 1, 0);
        r = await service.runDue(flaky, asOf: now);
        expect(r.executed.single.attempt, 2);
        run = await lastRun();
        expect(run.status, RunStatus.failed);
        expect(run.output!.metrics['attempts'], 2);
        expect(run.output!.metrics['nextRetryAt'], '2026-06-01T09:03:00.000Z');

        now = DateTime.utc(2026, 6, 1, 9, 3, 0);
        r = await service.runDue(flaky, asOf: now);
        expect(r.executed.single.status, RunStatus.success);
        expect(r.executed.single.attempt, 3);
        run = await lastRun();
        expect(run.status, RunStatus.success);
        expect(run.output!.metrics['attempts'], 3);
        expect(run.output!.metrics.containsKey('nextRetryAt'), isFalse);
        expect(calls, 3);
        // One run record for the occurrence, with every attempt in its log.
        expect(
            run.logs.where((l) => l.message.startsWith('retry')), hasLength(2));
      });

      test('retries stop when the policy is used up', () async {
        await service.upsert(job('daily',
            retry: const RetryPolicy(maxRetries: 1, backoffSeconds: 60)));
        var calls = 0;
        Future<RunOutput?> never(Automation a, Run r) async {
          calls++;
          throw StateError('always');
        }

        await service.runDue(never, asOf: now);
        now = now.add(const Duration(minutes: 5));
        await service.runDue(never, asOf: now);
        now = now.add(const Duration(minutes: 30));
        final r = await service.runDue(never, asOf: now);
        expect(calls, 2); // the first run and one retry
        expect(r.totalDue, 0);
        final run = await lastRun();
        expect(run.status, RunStatus.failed);
        expect(run.output!.metrics.containsKey('nextRetryAt'), isFalse);
      });

      test('fixed backoff does not grow', () async {
        await service.upsert(job('daily',
            retry: const RetryPolicy(
                maxRetries: 3, backoffSeconds: 60, exponentialBackoff: false)));
        Future<RunOutput?> never(Automation a, Run r) async =>
            throw StateError('x');
        await service.runDue(never, asOf: now);
        now = now.add(const Duration(minutes: 1));
        await service.runDue(never, asOf: now);
        final run = await lastRun();
        expect(run.output!.metrics['nextRetryAt'], '2026-06-01T09:02:00.000Z');
      });
    });

    test('FactGraphRuntime wires the service', () async {
      final rt = FactGraphRuntime.inMemory();
      expect(rt.automationService, isNotNull);
      expect(rt.classificationService, isNotNull);
    });
  });
}
