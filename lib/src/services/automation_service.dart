/// AutomationService - scheduled and conditional jobs that run once
/// (FR-AUTO-001).
///
/// An automation says when something runs (a cron schedule, a condition, or
/// only on request) and what, with a retry policy. This service decides what is
/// due, makes sure the same occurrence never runs twice, records every run, and
/// retries failures with backoff. It does not run the job: the host passes an
/// executor to [AutomationService.runDue]. Ticking the clock is the host's
/// (a scheduler calls `runDue`).
///
/// The occurrence of a scheduled job is identified by an idempotency key
/// derived from the job and the scheduled time (`time-based`); claiming that key
/// is what makes a second `runDue` for the same minute a no-op, even from two
/// callers of the same service.
library;

import 'dart:async';

import 'package:mcp_bundle/mcp_bundle.dart'
    show EvaluationContext, ExpressionEvaluator, Lexer, Parser;

import '../domain/entities/automation.dart';
import '../domain/entities/run.dart';
import '../ports/storage_port.dart';
import 'id_generator.dart';

/// Runs one automation; returns what it produced, or throws.
typedef AutomationExecutor = Future<RunOutput?> Function(
  Automation automation,
  Run run,
);

/// A job that was left out of a [AutomationService.runDue] pass, and why.
class SkippedJob {
  const SkippedJob(this.jobId, this.reason);

  final String jobId;
  final String reason;
}

/// A job that ran (or would run, in a dry run).
class ExecutedJob {
  const ExecutedJob({
    required this.jobId,
    required this.runId,
    required this.status,
    this.attempt = 1,
  });

  final String jobId;

  /// Null in a dry run.
  final String? runId;
  final RunStatus status;
  final int attempt;
}

/// The outcome of one [AutomationService.runDue] pass.
class RunDueResult {
  const RunDueResult({
    required this.executed,
    required this.skipped,
    required this.totalDue,
  });

  final List<ExecutedJob> executed;
  final List<SkippedJob> skipped;
  final int totalDue;

  int get failed => executed.where((e) => e.status == RunStatus.failed).length;
}

class AutomationService {
  AutomationService({
    required AutomationStoragePort automations,
    required RunStoragePort runs,
    DateTime Function()? clock,
  })  : _automations = automations,
        _runs = runs,
        _clock = clock ?? DateTime.now;

  final AutomationStoragePort _automations;
  final RunStoragePort _runs;
  final DateTime Function() _clock;

  /// Claims in progress, so two callers of this service cannot both claim one
  /// key.
  final Map<String, Future<void>> _claimLocks = {};

  // ---- definitions ------------------------------------------------------------

  /// Create the automation, or replace it when its `jobId` exists. Returns it
  /// and whether it was created. A scheduled automation must have a valid cron
  /// expression and a conditional one a parsable condition.
  Future<({Automation automation, bool created})> upsert(
    Automation automation,
  ) async {
    switch (automation.trigger) {
      case AutomationTriggerType.schedule:
        final cron = automation.scheduleMeta?.cron;
        if (cron == null || CronSchedule.tryParse(cron) == null) {
          throw ArgumentError(
              'A scheduled automation needs a valid cron expression');
        }
      case AutomationTriggerType.condition:
        final condition = automation.condition;
        if (condition == null || _parseProblem(condition) != null) {
          throw ArgumentError(
              'A conditional automation needs a parsable condition');
        }
      case AutomationTriggerType.manual:
        break;
    }
    final existing = await _automations.getAutomation(automation.jobId);
    final now = _clock();
    final stored = automation.copyWith(
      createdAt: existing?.createdAt ?? automation.createdAt,
      updatedAt: now,
      lastRunAt: existing?.lastRunAt,
      nextRunAt: _nextRun(automation, now),
    );
    await _automations.saveAutomation(stored);
    return (automation: stored, created: existing == null);
  }

  Future<Automation> setEnabled(String jobId, bool enabled) async {
    final a = await _automations.getAutomation(jobId);
    if (a == null) throw ArgumentError('Automation not found: $jobId');
    final updated = a.copyWith(enabled: enabled, updatedAt: _clock());
    await _automations.saveAutomation(updated);
    return updated;
  }

  /// The idempotency key of one occurrence of a job. `time-based`:
  /// `<jobId>:<scheduled time>`; `period-daily` / `period-hourly`:
  /// `<jobId>:<day>` / `<jobId>:<hour>`; `content-based`: `<jobId>:<content>`
  /// (the caller's `content`); `request-based`: `<jobId>:<request id>`.
  String idempotencyKey(
    Automation automation,
    DateTime scheduledAt, {
    String? content,
  }) {
    final t = scheduledAt.toUtc();
    String two(int n) => n.toString().padLeft(2, '0');
    final day = '${t.year}-${two(t.month)}-${two(t.day)}';
    switch (automation.idempotencyKeyStrategy) {
      case 'period-daily':
        return '${automation.jobId}:$day';
      case 'period-hourly':
        return '${automation.jobId}:${day}T${two(t.hour)}';
      case 'content-based':
      case 'request-based':
        if (content == null) {
          throw ArgumentError(
              '${automation.idempotencyKeyStrategy} needs content or a request id');
        }
        return '${automation.jobId}:$content';
      default:
        return '${automation.jobId}:${t.toIso8601String()}';
    }
  }

  // ---- what is due ------------------------------------------------------------

  /// The scheduled automations whose cron matches the minute of [asOf], the
  /// conditional ones whose condition holds in [context], and failed runs that
  /// may be retried now.
  Future<List<DueJob>> due(
    DateTime asOf, {
    Map<String, dynamic> context = const {},
  }) async {
    final minute = DateTime.utc(asOf.toUtc().year, asOf.toUtc().month,
        asOf.toUtc().day, asOf.toUtc().hour, asOf.toUtc().minute);
    final found = <DueJob>[];
    for (final a in await _automations.getEnabledAutomations()) {
      switch (a.trigger) {
        case AutomationTriggerType.schedule:
          final cron = CronSchedule.tryParse(a.scheduleMeta?.cron ?? '');
          if (cron != null && cron.matches(minute, a.scheduleMeta!.timezone)) {
            found.add(DueJob(a, minute));
          }
        case AutomationTriggerType.condition:
          if (_conditionHolds(a.condition!, context))
            found.add(DueJob(a, minute));
        case AutomationTriggerType.manual:
          break;
      }
      // A failed run with retries left comes due again after its backoff.
      final latest = await _runs.getRunsForAutomation(a.jobId);
      for (final r in latest) {
        if (r.status != RunStatus.failed) continue;
        final attempts = _attempts(r);
        if (attempts > a.retryPolicy.maxRetries) continue;
        final at = _nextRetryAt(a, r, attempts);
        if (at != null && !asOf.isBefore(at)) {
          found.add(DueJob(a, _scheduledAtOf(r) ?? minute, retryOf: r));
        }
      }
    }
    return found;
  }

  // ---- running -----------------------------------------------------------------

  /// Claim the run of an occurrence. Returns the new `running` run, or null
  /// when that occurrence already has a run that is running, finished, or
  /// skipped (a `failed` run is claimed again by the retry path of [runDue]).
  Future<Run?> claimRun(
    Automation automation,
    DateTime scheduledAt, {
    RunInput? input,
    String? content,
  }) async {
    final key = idempotencyKey(automation, scheduledAt, content: content);
    return _withLock(key, () async {
      final existing = await _runs.getRunByIdempotencyKey(key);
      if (existing != null) return null;
      final now = _clock();
      final run = Run(
        runId: generateId('run'),
        jobId: automation.jobId,
        startedAt: now,
        idempotencyKey: key,
        workspaceId: automation.workspaceId,
        input: input ??
            RunInput(
              asOf: scheduledAt,
              policyVersion: '',
              params: {'scheduledAt': scheduledAt.toUtc().toIso8601String()},
            ),
        output: const RunOutput(metrics: {'attempts': 1}),
        logs: [LogEntry(timestamp: now, level: 'info', message: 'claimed')],
      );
      await _runs.saveRun(run);
      return run;
    });
  }

  /// Record that a run finished well.
  Future<Run> complete(String runId, {RunOutput? output}) async {
    final run = await _requireRun(runId);
    final now = _clock();
    final merged = RunOutput(
      createdViewIds: output?.createdViewIds ?? const [],
      createdArtifactIds: output?.createdArtifactIds ?? const [],
      modifiedFactIds: output?.modifiedFactIds ?? const [],
      metrics: {...?run.output?.metrics, ...?output?.metrics},
    );
    final done = run.copyWith(
      status: RunStatus.success,
      finishedAt: now,
      output: merged,
      artifacts: merged.createdArtifactIds,
      logs: [
        ...run.logs,
        LogEntry(timestamp: now, level: 'info', message: 'success')
      ],
    );
    await _runs.saveRun(done);
    await _touch(run.jobId, now);
    return done;
  }

  /// Record that a run failed, with the time of the next retry when the retry
  /// policy allows one.
  Future<Run> fail(String runId, String error) async {
    final run = await _requireRun(runId);
    final a = await _automations.getAutomation(run.jobId);
    final now = _clock();
    final attempts = _attempts(run);
    final metrics = {...?run.output?.metrics};
    if (a != null && attempts <= a.retryPolicy.maxRetries) {
      final at = _backoffEnd(a, now, attempts);
      metrics['nextRetryAt'] = at.toUtc().toIso8601String();
    } else {
      metrics.remove('nextRetryAt');
    }
    final failed = run.copyWith(
      status: RunStatus.failed,
      finishedAt: now,
      errorMessage: error,
      output: RunOutput(metrics: metrics),
      logs: [
        ...run.logs,
        LogEntry(timestamp: now, level: 'error', message: error)
      ],
    );
    await _runs.saveRun(failed);
    await _touch(run.jobId, now);
    return failed;
  }

  /// Record that an occurrence was deliberately not run.
  Future<Run> skip(String runId, String reason) async {
    final run = await _requireRun(runId);
    final now = _clock();
    final skipped = run.copyWith(
      status: RunStatus.skipped,
      finishedAt: now,
      logs: [
        ...run.logs,
        LogEntry(timestamp: now, level: 'warn', message: reason)
      ],
    );
    await _runs.saveRun(skipped);
    return skipped;
  }

  /// Run what is due at [asOf] (default: now) through [executor]. With
  /// [dryRun] nothing is claimed or run; the due jobs are only reported.
  ///
  /// Each occurrence runs once: a second pass for the same minute finds its
  /// claim and skips it. A job whose executor throws is recorded as failed and
  /// comes due again after its backoff until its retries are used up.
  Future<RunDueResult> runDue(
    AutomationExecutor executor, {
    DateTime? asOf,
    bool dryRun = false,
    Map<String, dynamic> context = const {},
  }) async {
    final at = asOf ?? _clock();
    final dueJobs = await due(at, context: context);
    final executed = <ExecutedJob>[];
    final skipped = <SkippedJob>[];
    for (final job in dueJobs) {
      if (dryRun) {
        executed.add(ExecutedJob(
          jobId: job.automation.jobId,
          runId: null,
          status: RunStatus.running,
          attempt: job.retryOf == null ? 1 : _attempts(job.retryOf!) + 1,
        ));
        continue;
      }
      final Run? run;
      var attempt = 1;
      if (job.retryOf != null) {
        run = await _beginRetry(job.retryOf!);
        attempt = run == null ? 0 : _attempts(run);
      } else {
        run = await claimRun(job.automation, job.scheduledAt);
      }
      if (run == null) {
        skipped.add(SkippedJob(
            job.automation.jobId, 'already ran for this occurrence'));
        continue;
      }
      try {
        final output = await executor(job.automation, run);
        final done = await complete(run.runId, output: output);
        executed.add(ExecutedJob(
          jobId: job.automation.jobId,
          runId: done.runId,
          status: done.status,
          attempt: attempt,
        ));
      } catch (e) {
        final failed = await fail(run.runId, e.toString());
        executed.add(ExecutedJob(
          jobId: job.automation.jobId,
          runId: failed.runId,
          status: failed.status,
          attempt: attempt,
        ));
      }
    }
    return RunDueResult(
      executed: executed,
      skipped: skipped,
      totalDue: dueJobs.length,
    );
  }

  // ---- internals ------------------------------------------------------------------

  /// Take a failed run back into `running` for another attempt, once: the
  /// attempt count is raised under the key's lock so two callers do not both
  /// retry.
  Future<Run?> _beginRetry(Run failed) {
    return _withLock(failed.idempotencyKey, () async {
      final latest = await _runs.getRun(failed.runId);
      if (latest == null || latest.status != RunStatus.failed) return null;
      final now = _clock();
      final attempts = _attempts(latest) + 1;
      final run = latest.copyWith(
        status: RunStatus.running,
        errorMessage: null,
        output: RunOutput(
            metrics: {
          ...?latest.output?.metrics,
          'attempts': attempts,
        }..remove('nextRetryAt')),
        logs: [
          ...latest.logs,
          LogEntry(timestamp: now, level: 'info', message: 'retry $attempts'),
        ],
      );
      await _runs.saveRun(run);
      return run;
    });
  }

  Future<T> _withLock<T>(String key, Future<T> Function() body) async {
    while (_claimLocks.containsKey(key)) {
      await _claimLocks[key];
    }
    final done = Completer<void>();
    _claimLocks[key] = done.future;
    try {
      return await body();
    } finally {
      _claimLocks.remove(key);
      done.complete();
    }
  }

  Future<Run> _requireRun(String runId) async {
    final run = await _runs.getRun(runId);
    if (run == null) throw ArgumentError('Run not found: $runId');
    return run;
  }

  Future<void> _touch(String jobId, DateTime at) async {
    final a = await _automations.getAutomation(jobId);
    if (a == null) return;
    await _automations
        .saveAutomation(a.copyWith(lastRunAt: at, nextRunAt: _nextRun(a, at)));
  }

  int _attempts(Run run) =>
      (run.output?.metrics['attempts'] as num?)?.toInt() ?? 1;

  DateTime? _scheduledAtOf(Run run) =>
      DateTime.tryParse('${run.input.params['scheduledAt']}');

  DateTime? _nextRetryAt(Automation a, Run run, int attempts) =>
      DateTime.tryParse('${run.output?.metrics['nextRetryAt']}');

  DateTime _backoffEnd(Automation a, DateTime from, int attempts) {
    final base = a.retryPolicy.backoffSeconds;
    final seconds = a.retryPolicy.exponentialBackoff
        ? base * (1 << (attempts - 1).clamp(0, 20))
        : base;
    return from.add(Duration(seconds: seconds));
  }

  DateTime? _nextRun(Automation a, DateTime after) {
    if (a.trigger != AutomationTriggerType.schedule) return null;
    final cron = CronSchedule.tryParse(a.scheduleMeta?.cron ?? '');
    return cron?.next(after, a.scheduleMeta!.timezone);
  }

  bool _conditionHolds(String condition, Map<String, dynamic> context) {
    try {
      final ast = Parser(Lexer(condition).tokenize()).parse();
      final result = ExpressionEvaluator(EvaluationContext(variables: context))
          .evaluate(ast);
      return result.success && result.value == true;
    } catch (_) {
      return false;
    }
  }

  String? _parseProblem(String expression) {
    try {
      Parser(Lexer(expression).tokenize()).parse();
      return null;
    } catch (e) {
      return e.toString();
    }
  }
}

/// An automation that is due, and for which occurrence.
class DueJob {
  const DueJob(this.automation, this.scheduledAt, {this.retryOf});

  final Automation automation;

  /// The minute the occurrence is for.
  final DateTime scheduledAt;

  /// The failed run this is a retry of, or null.
  final Run? retryOf;
}

/// A five-field cron expression: minute hour day-of-month month day-of-week.
///
/// Each field takes `*`, numbers, lists (`1,15`), ranges (`1-5`) and steps
/// (`*/10`, `0-30/5`). Day of week is 0..6 from Sunday (7 also means Sunday).
/// When both day-of-month and day-of-week are restricted, a day matches if
/// either does (standard cron). The time zone is `UTC` or a fixed offset
/// written `UTC+09:00` / `UTC-05:30`; a named zone is not supported.
class CronSchedule {
  CronSchedule._(this._minute, this._hour, this._dom, this._month, this._dow,
      this._domRestricted, this._dowRestricted);

  final Set<int> _minute, _hour, _dom, _month, _dow;
  final bool _domRestricted, _dowRestricted;

  static CronSchedule? tryParse(String expression) {
    final parts = expression.trim().split(RegExp(r'\s+'));
    if (parts.length != 5) return null;
    final minute = _field(parts[0], 0, 59);
    final hour = _field(parts[1], 0, 23);
    final dom = _field(parts[2], 1, 31);
    final month = _field(parts[3], 1, 12);
    final dow = _field(parts[4], 0, 7);
    if ([minute, hour, dom, month, dow].any((f) => f == null)) return null;
    return CronSchedule._(
      minute!,
      hour!,
      dom!,
      month!,
      {for (final d in dow!) d % 7},
      parts[2] != '*',
      parts[4] != '*',
    );
  }

  /// Whether the cron fires in the minute of [at] (given in UTC), read in
  /// [timezone].
  bool matches(DateTime at, [String timezone = 'UTC']) {
    final offset = _offset(timezone);
    if (offset == null) return false;
    final t = at.toUtc().add(offset);
    if (!_minute.contains(t.minute) ||
        !_hour.contains(t.hour) ||
        !_month.contains(t.month)) {
      return false;
    }
    final domOk = _dom.contains(t.day);
    final dowOk = _dow.contains(t.weekday % 7);
    if (_domRestricted && _dowRestricted) return domOk || dowOk;
    return domOk && dowOk;
  }

  /// The first minute after [after] at which the cron fires (within four
  /// years), or null.
  DateTime? next(DateTime after, [String timezone = 'UTC']) {
    var t = DateTime.utc(after.toUtc().year, after.toUtc().month,
            after.toUtc().day, after.toUtc().hour, after.toUtc().minute)
        .add(const Duration(minutes: 1));
    final limit = t.add(const Duration(days: 366 * 4));
    while (t.isBefore(limit)) {
      if (matches(t, timezone)) return t;
      t = t.add(const Duration(minutes: 1));
    }
    return null;
  }

  static Duration? _offset(String timezone) {
    if (timezone == 'UTC' || timezone == 'Z') return Duration.zero;
    final m = RegExp(r'^UTC([+-])(\d{2}):(\d{2})$').firstMatch(timezone);
    if (m == null) return null;
    final minutes = int.parse(m[2]!) * 60 + int.parse(m[3]!);
    return Duration(minutes: m[1] == '-' ? -minutes : minutes);
  }

  static Set<int>? _field(String text, int min, int max) {
    final out = <int>{};
    for (final item in text.split(',')) {
      final stepParts = item.split('/');
      if (stepParts.length > 2) return null;
      final step = stepParts.length == 2 ? int.tryParse(stepParts[1]) : 1;
      if (step == null || step < 1) return null;
      int from, to;
      final range = stepParts[0];
      if (range == '*') {
        from = min;
        to = max;
      } else if (range.contains('-')) {
        final ends = range.split('-');
        if (ends.length != 2) return null;
        final a = int.tryParse(ends[0]);
        final b = int.tryParse(ends[1]);
        if (a == null || b == null) return null;
        from = a;
        to = b;
      } else {
        final v = int.tryParse(range);
        if (v == null) return null;
        from = v;
        to = stepParts.length == 2 ? max : v;
      }
      if (from < min || to > max || from > to) return null;
      for (var v = from; v <= to; v += step) {
        out.add(v);
      }
    }
    return out.isEmpty ? null : out;
  }
}
