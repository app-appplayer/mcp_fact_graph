/// Batch operations with defined partial-failure behaviour (storage contract
/// §8.2): four failure policies, a per-item and a total timeout, an error
/// threshold, and the result as three lists (succeeded, failed, skipped).
library;

import 'dart:async';

import '../exceptions/storage_exceptions.dart';

enum BatchFailurePolicy {
  /// All items succeed or none stays (the default for transactions).
  allOrNothing,

  /// Go on after a failure.
  bestEffort,

  /// Stop at the first failure; what succeeded stays.
  failFast,

  /// Stop at the first failure and undo what succeeded.
  failFastRollback,
}

class BatchConfig {
  const BatchConfig({
    this.failurePolicy = BatchFailurePolicy.allOrNothing,
    this.maxErrors,
    this.errorThresholdPercent,
    this.collectDetailedErrors = true,
    this.perItemTimeout,
    this.totalTimeout,
    this.parallelism = 1,
  });

  final BatchFailurePolicy failurePolicy;

  /// Errors after which a `bestEffort` batch stops.
  final int? maxErrors;

  /// Error rate (0..1) above which a batch stops.
  final double? errorThresholdPercent;
  final bool collectDetailedErrors;
  final Duration? perItemTimeout, totalTimeout;

  /// Items run at once (1 = in order).
  final int parallelism;

  static const transactional =
      BatchConfig(failurePolicy: BatchFailurePolicy.allOrNothing);
  static const bestEffort =
      BatchConfig(failurePolicy: BatchFailurePolicy.bestEffort, maxErrors: 100);
  static const failFast =
      BatchConfig(failurePolicy: BatchFailurePolicy.failFast);
}

enum BatchErrorType {
  validation,
  duplicate,
  notFound,
  constraint,
  timeout,
  transient,
  unknown
}

enum SkipReason {
  previousFailure,
  batchTimeout,
  errorThresholdExceeded,
  cancelled
}

class BatchItemResult<T> {
  const BatchItemResult({
    required this.index,
    required this.itemId,
    required this.result,
    required this.duration,
  });

  final int index;
  final String itemId;
  final T result;
  final Duration duration;
}

class BatchItemError {
  const BatchItemError({
    required this.index,
    required this.itemId,
    required this.errorType,
    required this.message,
    this.code,
    this.exception,
    this.retryable = false,
    this.retryDelay,
  });

  final int index;
  final String itemId;
  final BatchErrorType errorType;
  final String message;
  final String? code;
  final Object? exception;
  final bool retryable;
  final Duration? retryDelay;
}

class BatchItemSkipped {
  const BatchItemSkipped(
      {required this.index, required this.itemId, required this.reason});
  final int index;
  final String itemId;
  final SkipReason reason;
}

class BatchMetadata {
  const BatchMetadata({
    required this.totalDuration,
    required this.startedAt,
    required this.completedAt,
    required this.failurePolicy,
    this.abortedEarly = false,
    this.abortReason,
  });

  final Duration totalDuration;
  final DateTime startedAt, completedAt;
  final BatchFailurePolicy failurePolicy;
  final bool abortedEarly;
  final String? abortReason;
}

class BatchResult<T> {
  const BatchResult({
    required this.succeeded,
    required this.failed,
    required this.skipped,
    required this.metadata,
  });

  final List<BatchItemResult<T>> succeeded;
  final List<BatchItemError> failed;
  final List<BatchItemSkipped> skipped;
  final BatchMetadata metadata;

  int get totalItems => succeeded.length + failed.length + skipped.length;
  double get successRate =>
      totalItems > 0 ? succeeded.length / totalItems : 1.0;
  bool get isFullSuccess => failed.isEmpty && skipped.isEmpty;
  bool get isPartialSuccess =>
      succeeded.isNotEmpty && (failed.isNotEmpty || skipped.isNotEmpty);
  bool get isFullFailure => succeeded.isEmpty;
}

/// Thrown by a transactional batch that failed; what had been done was undone
/// when a compensation was given.
class BatchRollbackException extends StorageException {
  BatchRollbackException({
    required String message,
    required this.failedItems,
    this.rollbackRequired = false,
  }) : super(message);

  final List<BatchItemError> failedItems;
  final bool rollbackRequired;
}

/// Runs [operation] over items under a [BatchConfig].
///
/// With `allOrNothing` every item is tried (so all failures are reported) and a
/// failure throws [BatchRollbackException]; with `failFastRollback` it stops
/// at the first failure and throws. In both, [compensate] is called in reverse
/// order for the items that had succeeded, so the host can undo them.
class BatchExecutor<T, R> {
  BatchExecutor(
    this.config,
    this.operation, {
    this.compensate,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final BatchConfig config;
  final Future<R> Function(T item, int index) operation;
  final Future<void> Function(T item, R result)? compensate;
  final DateTime Function() _clock;

  Future<BatchResult<R>> execute(
      List<T> items, String Function(T item) getItemId) async {
    final started = _clock();
    final succeeded = <BatchItemResult<R>>[];
    final failed = <BatchItemError>[];
    final skipped = <BatchItemSkipped>[];
    final done = <int, (T, R)>{};
    var aborted = false;
    String? abortReason;

    SkipReason? gate(int i) {
      if (aborted) return SkipReason.previousFailure;
      final total = config.totalTimeout;
      if (total != null && _clock().difference(started) >= total) {
        aborted = true;
        abortReason = 'Batch timeout exceeded';
        return SkipReason.batchTimeout;
      }
      final pct = config.errorThresholdPercent;
      if (pct != null && i > 0 && failed.length / i > pct) {
        aborted = true;
        abortReason =
            'Error threshold exceeded: ${(failed.length / i * 100).toStringAsFixed(1)}%';
        return SkipReason.errorThresholdExceeded;
      }
      final max = config.maxErrors;
      if (max != null && failed.length >= max) {
        aborted = true;
        abortReason = 'Max errors exceeded: $max';
        return SkipReason.errorThresholdExceeded;
      }
      return null;
    }

    Future<void> run(int i) async {
      final begun = _clock();
      try {
        final r = await _withTimeout(items[i], i);
        succeeded.add(BatchItemResult(
            index: i,
            itemId: getItemId(items[i]),
            result: r,
            duration: _clock().difference(begun)));
        done[i] = (items[i], r);
      } catch (e) {
        failed.add(_classify(e, i, getItemId(items[i])));
        switch (config.failurePolicy) {
          case BatchFailurePolicy.failFast:
            aborted = true;
            abortReason = 'Fail fast on error at index $i';
          case BatchFailurePolicy.failFastRollback:
            aborted = true;
            abortReason = 'Fail fast with rollback on error at index $i';
          case BatchFailurePolicy.allOrNothing:
          case BatchFailurePolicy.bestEffort:
            break;
        }
      }
    }

    final width = config.parallelism < 1 ? 1 : config.parallelism;
    for (var from = 0; from < items.length; from += width) {
      final window = <int>[];
      for (var i = from; i < from + width && i < items.length; i++) {
        final why = gate(i);
        if (why != null) {
          skipped.add(BatchItemSkipped(
              index: i, itemId: getItemId(items[i]), reason: why));
        } else {
          window.add(i);
        }
      }
      await Future.wait([for (final i in window) run(i)]);
    }
    succeeded.sort((a, b) => a.index.compareTo(b.index));
    failed.sort((a, b) => a.index.compareTo(b.index));
    skipped.sort((a, b) => a.index.compareTo(b.index));

    final rollback = failed.isNotEmpty &&
        (config.failurePolicy == BatchFailurePolicy.allOrNothing ||
            config.failurePolicy == BatchFailurePolicy.failFastRollback);
    if (rollback) {
      final undo = compensate;
      if (undo != null) {
        for (final i in done.keys.toList().reversed) {
          final (item, result) = done[i]!;
          try {
            await undo(item, result);
          } catch (_) {
            // A compensation that fails is reported by the caller's own audit;
            // the remaining ones still run.
          }
        }
      }
      throw BatchRollbackException(
        message: config.failurePolicy == BatchFailurePolicy.allOrNothing
            ? 'Batch failed: ${failed.length} errors'
            : 'Batch aborted and rolled back',
        failedItems: failed,
        rollbackRequired:
            config.failurePolicy == BatchFailurePolicy.failFastRollback,
      );
    }
    final ended = _clock();
    return BatchResult(
      succeeded: succeeded,
      failed: failed,
      skipped: skipped,
      metadata: BatchMetadata(
        totalDuration: ended.difference(started),
        startedAt: started,
        completedAt: ended,
        failurePolicy: config.failurePolicy,
        abortedEarly: aborted,
        abortReason: abortReason,
      ),
    );
  }

  Future<R> _withTimeout(T item, int index) {
    final t = config.perItemTimeout;
    final f = operation(item, index);
    return t == null
        ? f
        : f.timeout(t,
            onTimeout: () => throw TimeoutException('Item $index timed out'));
  }

  BatchItemError _classify(Object e, int index, String id) {
    BatchItemError of(BatchErrorType t, String m,
            {bool retryable = false, Duration? delay}) =>
        BatchItemError(
          index: index,
          itemId: id,
          errorType: t,
          message: m,
          exception: config.collectDetailedErrors ? e : null,
          retryable: retryable,
          retryDelay: delay,
        );
    if (e is DuplicateException) return of(BatchErrorType.duplicate, e.message);
    if (e is NotFoundException) return of(BatchErrorType.notFound, e.message);
    if (e is ConstraintException)
      return of(BatchErrorType.constraint, e.message);
    if (e is TimeoutException) {
      return of(BatchErrorType.timeout, e.toString(),
          retryable: true, delay: const Duration(seconds: 1));
    }
    if (e is ArgumentError)
      return of(BatchErrorType.validation, '${e.message}');
    return of(BatchErrorType.unknown, e.toString(),
        retryable: true, delay: const Duration(seconds: 5));
  }
}

enum UpsertStrategy { updateOnConflict, skipOnConflict, failOnConflict }

/// Batch create / update / delete / upsert over any keyed store, from the
/// store's own get / save / delete. A failed transactional batch undoes what it
/// did: created records are deleted, updated ones restored, deleted ones saved
/// back.
class BatchOperations<T, ID> {
  BatchOperations({
    required this.idOf,
    required this.get,
    required this.save,
    required this.delete,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final ID Function(T entity) idOf;
  final Future<T?> Function(ID id) get;
  final Future<void> Function(T entity) save;
  final Future<void> Function(ID id) delete;
  final DateTime Function() _clock;

  Future<BatchResult<T>> createBatch(List<T> entities,
      {BatchConfig config = BatchConfig.transactional}) {
    return BatchExecutor<T, T>(config, (e, _) async {
      if (await get(idOf(e)) != null)
        throw DuplicateException('record', 'id', idOf(e));
      await save(e);
      return e;
    }, compensate: (e, _) => delete(idOf(e)), clock: _clock)
        .execute(entities, (e) => '${idOf(e)}');
  }

  Future<BatchResult<T>> updateBatch(List<T> entities,
      {BatchConfig config = BatchConfig.transactional}) {
    final before = <ID, T>{};
    return BatchExecutor<T, T>(config, (e, _) async {
      final old = await get(idOf(e));
      if (old == null) throw NotFoundException('record', '${idOf(e)}');
      before[idOf(e)] = old;
      await save(e);
      return e;
    }, compensate: (e, _) async {
      final old = before[idOf(e)];
      if (old != null) await save(old);
    }, clock: _clock)
        .execute(entities, (e) => '${idOf(e)}');
  }

  Future<BatchResult<bool>> deleteBatch(List<ID> ids,
      {BatchConfig config = BatchConfig.transactional}) {
    final removed = <ID, T>{};
    return BatchExecutor<ID, bool>(config, (id, _) async {
      final old = await get(id);
      if (old == null) throw NotFoundException('record', '$id');
      removed[id] = old;
      await delete(id);
      return true;
    }, compensate: (id, _) async {
      final old = removed[id];
      if (old != null) await save(old);
    }, clock: _clock)
        .execute(ids, (id) => '$id');
  }

  Future<BatchResult<T>> upsertBatch(
    List<T> entities, {
    BatchConfig config = BatchConfig.transactional,
    UpsertStrategy strategy = UpsertStrategy.updateOnConflict,
  }) {
    final before = <ID, T?>{};
    return BatchExecutor<T, T>(config, (e, _) async {
      final old = await get(idOf(e));
      if (old != null) {
        if (strategy == UpsertStrategy.failOnConflict) {
          throw DuplicateException('record', 'id', idOf(e));
        }
        if (strategy == UpsertStrategy.skipOnConflict) return old;
      }
      before[idOf(e)] = old;
      await save(e);
      return e;
    }, compensate: (e, _) async {
      if (!before.containsKey(idOf(e))) return;
      final old = before[idOf(e)];
      if (old == null) {
        await delete(idOf(e));
      } else {
        await save(old);
      }
    }, clock: _clock)
        .execute(entities, (e) => '${idOf(e)}');
  }
}
