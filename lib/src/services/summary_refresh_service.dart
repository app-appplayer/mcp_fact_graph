/// SummaryRefreshService - when a summary goes stale and the order in which
/// stale summaries are rebuilt (spec 09).
///
/// A summary is `active` until its sources change or its time to live runs out;
/// it is then `stale`, queued, rebuilt by a worker of the host's, and `active`
/// again. After three failed attempts it is `refreshFail` until someone approves
/// a retry or archives it. The queue is kept in the summary itself
/// (`metadata['refresh']`) and its state is the summary lifecycle, so it needs
/// only the summary storage and survives a restart.
///
/// Rebuilding the text (usually with a model) is the host's; the service says
/// what to rebuild, how, in what order, and records the outcome.
library;

import 'dart:math' as math;

import '../domain/entities/summary_node.dart';
import '../ports/storage_port.dart';
import 'context_service.dart';

/// How to rebuild a stale summary.
enum RefreshStrategy {
  /// Add only the new or changed sources.
  incremental,

  /// Rebuild from all sources.
  full,

  /// Merge several queued incremental changes into one refresh.
  merge,

  /// Keep the text, extend the time to live.
  extend,
}

/// How much a refreshed summary changed, which decides whether summaries built
/// on it are refreshed too.
enum ChangeType { minor, major }

/// How urgently a refresh is wanted; scales the computed priority.
enum RefreshModifier { urgent, high, normal, low, deferred }

/// Choose a strategy from what changed: a full rebuild when 20% or more of the
/// sources changed or any change contradicts the summary; `extend` when every
/// change is metadata only; otherwise incremental.
RefreshStrategy selectRefreshStrategy({
  required int totalSources,
  required int changedSources,
  bool anyContradiction = false,
  bool allMetadataOnly = false,
}) {
  final ratio = totalSources == 0 ? 1.0 : changedSources / totalSources;
  if (ratio >= 0.2 || anyContradiction) return RefreshStrategy.full;
  if (changedSources > 0 && allMetadataOnly) return RefreshStrategy.extend;
  return RefreshStrategy.incremental;
}

/// What a worker produced for a stale summary.
class RefreshOutcome {
  const RefreshOutcome({
    required this.summaryText,
    this.coversFactIds,
    this.changeType = ChangeType.minor,
    this.strategy = RefreshStrategy.full,
  });

  final String summaryText;

  /// The facts the rebuilt summary covers; null keeps the current list.
  final List<String>? coversFactIds;
  final ChangeType changeType;
  final RefreshStrategy strategy;
}

/// A summary waiting to be rebuilt.
class RefreshTask {
  const RefreshTask({
    required this.summaryId,
    required this.priority,
    required this.enqueuedAt,
    required this.attempts,
    this.scheduledFor,
    this.triggerEvent,
    this.triggeredBy,
  });

  final String summaryId;

  /// 1..1000; lower is more urgent.
  final int priority;
  final DateTime enqueuedAt;
  final DateTime? scheduledFor;
  final int attempts;
  final String? triggerEvent;
  final String? triggeredBy;
}

class RefreshQueueStats {
  const RefreshQueueStats({
    required this.pending,
    required this.inProgress,
    required this.retrying,
    required this.failed,
    this.oldestWait,
  });

  /// Queued and ready or scheduled.
  final int pending;
  final int inProgress;

  /// Queued with at least one failed attempt.
  final int retrying;

  /// In `refreshFail`.
  final int failed;
  final Duration? oldestWait;
}

/// One summary reached by a cascade.
class SummaryCascadeEntry {
  const SummaryCascadeEntry(
      this.summaryId, this.depth, this.previousState, this.reason);
  final String summaryId, previousState, reason;
  final int depth;
}

class SummaryCascade {
  const SummaryCascade(this.affected, this.tree);
  final List<SummaryCascadeEntry> affected;
  final Map<String, Object?> tree;
}

class SummaryRefreshService {
  SummaryRefreshService({
    required ContextStoragePort storage,
    required ContextService context,
    FactStoragePort? facts,
    this.concurrency = 10,
    this.maxQueueSize = 10000,
    this.taskTimeout = const Duration(minutes: 5),
    this.maxAttempts = 3,
    this.initialDelay = const Duration(seconds: 30),
    this.backoffMultiplier = 2.0,
    this.maxDelay = const Duration(hours: 1),
    this.maxCascadeDepth = 5,
    this.cascadeStep = 10,
    this.relianceThreshold = 0.3,
    this.ttlByType = const {
      'aggregation': Duration(hours: 24),
      'synthesis': Duration(hours: 48),
      'analysis': Duration(hours: 72),
      'report': Duration(hours: 168),
    },
    this.defaultTtl = const Duration(hours: 48),
    DateTime Function()? clock,
  })  : _storage = storage,
        _context = context,
        _facts = facts,
        _clock = clock ?? DateTime.now;

  final FactStoragePort? _facts;
  final ContextStoragePort _storage;
  final ContextService _context;
  final DateTime Function() _clock;

  /// Refreshes in progress at once.
  final int concurrency;

  /// Waiting summaries beyond which [enqueue] refuses (back pressure).
  final int maxQueueSize;

  /// How long a worker may hold a task before [reclaimTimedOut] takes it back.
  final Duration taskTimeout;

  /// Failed attempts after which a summary becomes `refreshFail`.
  final int maxAttempts;
  final Duration initialDelay;
  final double backoffMultiplier;
  final Duration maxDelay;

  /// How many summaries deep a refresh cascades, and how much later (priority
  /// number) each level queues than its parent.
  final int maxCascadeDepth;
  final int cascadeStep;

  /// Share of a dependent's content that must come from the refreshed summary
  /// for a minor change to refresh it too.
  final double relianceThreshold;

  /// Time to live by `metadata['summaryType']`.
  final Map<String, Duration> ttlByType;
  final Duration defaultTtl;

  static const _key = 'refresh';

  Map<String, dynamic> _meta(SummaryNode n) =>
      Map<String, dynamic>.from((n.metadata?[_key] as Map?) ?? const {});

  Future<SummaryNode> _require(String id) async {
    final n = await _storage.getSummaryNode(id);
    if (n == null) throw ArgumentError('Summary not found: $id');
    return n;
  }

  Future<SummaryNode> _save(SummaryNode n, Map<String, dynamic> meta) async {
    final updated = n.copyWith(metadata: {...?n.metadata, _key: meta});
    await _storage.saveSummaryNode(updated);
    return updated;
  }

  // ---- priority and time to live ---------------------------------------------------

  /// Time to live of [node]: by type (default 48 h), halved for important
  /// summaries (`importance` ≥ 0.8), ×0.75 for user-facing ones, doubled for
  /// stable contexts (`lowActivity`).
  Duration ttlOf(SummaryNode node) {
    final m = node.metadata ?? const {};
    var seconds =
        (ttlByType[m['summaryType']] ?? defaultTtl).inSeconds.toDouble();
    if (((m['importance'] as num?) ?? 0.5) >= 0.8) seconds *= 0.5;
    if (m['userFacing'] == true) seconds *= 0.75;
    if (m['lowActivity'] == true) seconds *= 2.0;
    return Duration(seconds: seconds.round());
  }

  /// Queue priority 1..1000, lower first. Scales `(1 - importance)` by: user
  /// facing ×0.8; recently read (1 h ×0.5, 24 h ×0.7, 7 d ×0.9); more
  /// dependents (`1 / (1 + 0.1·n)`); longer stale (`1 / (1 + 0.05·hours)`);
  /// earlier failures ×0.9. A [modifier] then applies: urgent = 1, high ×0.5,
  /// normal ×1, low ×2, deferred = 999.
  int refreshPriority(
    SummaryNode node, {
    int dependentCount = 0,
    DateTime? staleAt,
    int attempts = 0,
    RefreshModifier modifier = RefreshModifier.normal,
  }) {
    if (modifier == RefreshModifier.urgent) return 1;
    if (modifier == RefreshModifier.deferred) return 999;
    final now = _clock();
    final m = node.metadata ?? const {};
    final importance = ((m['importance'] as num?) ?? 0.5).toDouble();
    final accessed = DateTime.tryParse('${m['lastAccessedAt']}');
    final recency = accessed == null
        ? 1.0
        : () {
            final age = now.difference(accessed);
            return age < const Duration(hours: 1)
                ? 0.5
                : age < const Duration(hours: 24)
                    ? 0.7
                    : age < const Duration(days: 7)
                        ? 0.9
                        : 1.0;
          }();
    final staleHours = staleAt == null ? 0 : now.difference(staleAt).inHours;
    var p = math.max(1.0 - importance, 0.01) *
        (m['userFacing'] == true ? 0.8 : 1.0) *
        recency *
        (1.0 / (1.0 + dependentCount * 0.1)) *
        (1.0 / (1.0 + staleHours * 0.05)) *
        (attempts > 0 ? 0.9 : 1.0);
    p *= switch (modifier) {
      RefreshModifier.high => 0.5,
      RefreshModifier.low => 2.0,
      _ => 1.0,
    };
    return (p * 1000).round().clamp(1, 998);
  }

  // ---- staleness triggers -------------------------------------------------------------

  /// Sources changed (`evidence.created/updated/deleted/contradicted`, a fact
  /// retracted, ...): every active summary that covers one of [factIds] goes
  /// stale and is queued. Returns the ids marked.
  Future<List<String>> onSourceChanged(
    String workspaceId,
    Iterable<String> factIds, {
    String event = 'source.changed',
    RefreshModifier modifier = RefreshModifier.normal,
  }) async {
    final changed = factIds.toSet();
    final nodes = await _storage.querySummaryNodes(SummaryNodeQuery(
        workspaceId: workspaceId, status: SummaryStatus.active));
    final marked = <String>[];
    for (final n in nodes) {
      if (!n.coversFactIds.any(changed.contains)) continue;
      await markStale(n.summaryId,
          trigger: 'source.changed', event: event, modifier: modifier);
      marked.add(n.summaryId);
    }
    return marked;
  }

  /// Active summaries past their time to live go stale and are queued. Returns
  /// the ids marked.
  Future<List<String>> expireTtl(String workspaceId) async {
    final now = _clock();
    final nodes = await _storage.querySummaryNodes(SummaryNodeQuery(
        workspaceId: workspaceId, status: SummaryStatus.active));
    final marked = <String>[];
    for (final n in nodes) {
      if (now.difference(n.updatedAt) < ttlOf(n)) continue;
      await markStale(n.summaryId,
          trigger: 'ttl.expired', event: 'ttl.expired');
      marked.add(n.summaryId);
    }
    return marked;
  }

  /// Rebuild one summary now (`incrementalRefresh`): mark it stale when it is
  /// active, write its new text with the strategy the changes call for, and
  /// finish it (`complete`, which also queues the summaries built on it).
  /// Returns the refreshed summary and the strategy used.
  Future<(SummaryNode, RefreshStrategy)> refreshNow(
    String summaryId, {
    RefreshStrategy? strategy,
    String event = 'manual.refresh',
  }) async {
    var node = await _require(summaryId);
    if (node.status == SummaryStatus.active) {
      await markStale(summaryId, event: event);
      node = await _require(summaryId);
    }
    final produced = await _context.regenerate(node, strategy: strategy);
    // The summary is taken out of the queue by the worker that refreshes it.
    await _storage.saveSummaryNode(node.copyWith(metadata: {
      ...?node.metadata,
      _key: {..._meta(node), 'inProgress': true}
    }));
    await complete(
      summaryId,
      RefreshOutcome(
        summaryText: produced.text,
        coversFactIds: produced.coversFactIds,
        strategy: produced.strategy,
        changeType: produced.changed * 5 >= node.coversFactIds.length
            ? ChangeType.major
            : ChangeType.minor,
      ),
    );
    return (await _require(summaryId), produced.strategy);
  }

  /// Staleness from a changed source (`summary.cascade`): the summaries that
  /// cover the source (an `evidence` through the facts that cite it, a `fact`,
  /// or a `summary` itself) go stale, then the summaries that depend on those,
  /// down to [maxDepth] levels. With [dryRun] nothing changes. Returns each
  /// affected summary with its depth, previous state and reason, and the tree.
  Future<SummaryCascade> cascadeFromSource(
    String workspaceId,
    String sourceId,
    String sourceType, {
    int maxDepth = 5,
    bool dryRun = false,
  }) async {
    final all = await _storage
        .querySummaryNodes(SummaryNodeQuery(workspaceId: workspaceId));
    final byId = {for (final n in all) n.summaryId: n};
    final roots = <String>[];
    switch (sourceType) {
      case 'summary':
        if (byId.containsKey(sourceId)) roots.add(sourceId);
      case 'fact':
        roots.addAll([
          for (final n in all)
            if (n.coversFactIds.contains(sourceId)) n.summaryId
        ]);
      case 'evidence':
        final facts = _facts;
        // The facts that cite the evidence, from the store's evidence index.
        final cited = facts == null
            ? <String>{}
            : {
                for (final f in await facts.queryFacts(FactQuery(
                    workspaceId: workspaceId, evidenceIds: [sourceId])))
                  if (f.evidenceRefs.contains(sourceId)) f.factId,
              };
        roots.addAll([
          for (final n in all)
            if (n.coversFactIds.any(cited.contains)) n.summaryId
        ]);
      default:
        throw ArgumentError('sourceType must be evidence, fact or summary');
    }
    final affected = <SummaryCascadeEntry>[];
    final seen = <String>{};
    final tree = <String, Object?>{
      'id': sourceId,
      'type': sourceType,
      'children': <Object?>[]
    };
    Future<void> visit(
        String id, int depth, List<Object?> into, String reason) async {
      if (!seen.add(id) || depth > maxDepth) return;
      final n = byId[id];
      if (n == null) return;
      affected.add(SummaryCascadeEntry(id, depth, n.status.name, reason));
      if (!dryRun &&
          (n.status == SummaryStatus.active ||
              n.status == SummaryStatus.stale)) {
        await markStale(id,
            trigger: 'source.changed',
            event: reason,
            priority: depth <= 1
                ? null
                : (500 + cascadeStep * (depth - 1)).clamp(1, 998),
            depth: depth - 1);
      }
      final node = <String, Object?>{
        'id': id,
        'depth': depth,
        'children': <Object?>[]
      };
      into.add(node);
      for (final dep in all) {
        final on = (dep.metadata?['dependsOn'] as List?)?.cast<String>() ??
            const <String>[];
        if (on.contains(id)) {
          await visit(dep.summaryId, depth + 1,
              node['children'] as List<Object?>, 'depends on $id');
        }
      }
    }

    for (final root in roots) {
      await visit(root, 1, tree['children'] as List<Object?>,
          '$sourceType $sourceId changed');
    }
    return SummaryCascade(affected, tree);
  }

  /// Batch staleness propagation (`summary.cascade`): mark each of
  /// [summaryIds] stale and, from them, every summary that depends on one
  /// (`metadata['dependsOn']`) up to [maxDepth], each queued a step later than
  /// its source. Summaries already stale keep their place. Returns the ids
  /// marked, sources first.
  Future<List<String>> cascadeStale(
    String workspaceId,
    Iterable<String> summaryIds, {
    String event = 'summary.stale',
    int? maxDepth,
  }) async {
    final limit = maxDepth ?? maxCascadeDepth;
    final all = await _storage
        .querySummaryNodes(SummaryNodeQuery(workspaceId: workspaceId));
    final marked = <String>[];
    final seen = <String>{};
    var frontier = [...summaryIds];
    for (var depth = 0; frontier.isNotEmpty && depth <= limit; depth++) {
      final next = <String>[];
      for (final id in frontier) {
        if (!seen.add(id)) continue;
        final node = await _storage.getSummaryNode(id);
        if (node == null) continue;
        if (node.status == SummaryStatus.active ||
            node.status == SummaryStatus.stale) {
          await markStale(id,
              event: event,
              priority:
                  depth == 0 ? null : (500 + cascadeStep * depth).clamp(1, 998),
              depth: depth);
          marked.add(id);
        }
        for (final dep in all) {
          final on = (dep.metadata?['dependsOn'] as List?)?.cast<String>() ??
              const <String>[];
          if (on.contains(id)) next.add(dep.summaryId);
        }
      }
      frontier = next;
    }
    return marked;
  }

  /// Mark an active summary stale (`source.changed` or `ttl.expired`) and queue
  /// it. A summary that is already stale keeps its place.
  Future<SummaryNode> markStale(
    String summaryId, {
    String trigger = 'source.changed',
    String event = 'source.changed',
    String? triggeredBy,
    RefreshModifier modifier = RefreshModifier.normal,
    int? priority,
    int depth = 0,
  }) async {
    final node = await _require(summaryId);
    if (node.status == SummaryStatus.active) {
      await _context.transitionSummary(summaryId, trigger,
          guardHolds: true, reason: event);
      final fresh = await _require(summaryId);
      await _save(fresh, {
        ..._meta(fresh),
        'staleAt': _clock().toIso8601String(),
      });
    } else if (node.status != SummaryStatus.stale) {
      throw StateError(
          'Summary $summaryId is ${node.status.name}; only an active summary goes stale');
    }
    return enqueue(summaryId,
        triggerEvent: event,
        triggeredBy: triggeredBy,
        modifier: modifier,
        priority: priority,
        depth: depth);
  }

  // ---- the queue ------------------------------------------------------------------------

  /// Queue a stale summary. [priority] overrides the computed one;
  /// [scheduledFor] holds it back until then. Queuing a summary that is already
  /// queued keeps the more urgent priority. Throws [StateError] when the queue
  /// is full.
  Future<SummaryNode> enqueue(
    String summaryId, {
    int? priority,
    RefreshModifier modifier = RefreshModifier.normal,
    DateTime? scheduledFor,
    String? triggerEvent,
    String? triggeredBy,
    int depth = 0,
  }) async {
    final node = await _require(summaryId);
    if (node.status != SummaryStatus.stale) {
      throw StateError(
          'Summary $summaryId is ${node.status.name}; only a stale summary is queued');
    }
    final meta = _meta(node);
    final alreadyQueued = meta['enqueuedAt'] != null;
    if (!alreadyQueued) {
      final waiting = (await _storage.querySummaryNodes(SummaryNodeQuery(
              workspaceId: node.workspaceId, status: SummaryStatus.stale)))
          .where((n) => _meta(n)['enqueuedAt'] != null)
          .length;
      if (waiting >= maxQueueSize) {
        throw StateError('Refresh queue is full ($maxQueueSize)');
      }
    }
    final staleAt = DateTime.tryParse('${meta['staleAt']}');
    final computed = priority ??
        refreshPriority(node,
            staleAt: staleAt,
            attempts: (meta['attempts'] as num?)?.toInt() ?? 0,
            modifier: modifier);
    final existing = (meta['priority'] as num?)?.toInt();
    return _save(node, {
      ...meta,
      'priority': existing == null ? computed : math.min(existing, computed),
      'enqueuedAt':
          (meta['enqueuedAt'] as String?) ?? _clock().toIso8601String(),
      'staleAt': (meta['staleAt'] as String?) ?? _clock().toIso8601String(),
      if (scheduledFor != null) 'scheduledFor': scheduledFor.toIso8601String(),
      if (triggerEvent != null) 'triggerEvent': triggerEvent,
      if (triggeredBy != null) 'triggeredBy': triggeredBy,
      'attempts': (meta['attempts'] as num?)?.toInt() ?? 0,
      'depth': depth,
      'inProgress': false,
    });
  }

  Future<void> enqueueBatch(
    String workspaceId,
    Iterable<String> summaryIds, {
    RefreshModifier modifier = RefreshModifier.normal,
    String? triggerEvent,
  }) async {
    for (final id in summaryIds) {
      await enqueue(id, modifier: modifier, triggerEvent: triggerEvent);
    }
  }

  RefreshTask _task(SummaryNode n) {
    final m = _meta(n);
    return RefreshTask(
      summaryId: n.summaryId,
      priority: (m['priority'] as num).toInt(),
      enqueuedAt: DateTime.parse(m['enqueuedAt'] as String),
      scheduledFor: DateTime.tryParse('${m['scheduledFor']}'),
      attempts: (m['attempts'] as num?)?.toInt() ?? 0,
      triggerEvent: m['triggerEvent'] as String?,
      triggeredBy: m['triggeredBy'] as String?,
    );
  }

  Future<List<SummaryNode>> _stale(String ws) => _storage.querySummaryNodes(
      SummaryNodeQuery(workspaceId: ws, status: SummaryStatus.stale));

  /// Take the most urgent task that is due, up to [concurrency] at once. The
  /// summary is held until [complete] or [fail]. Null when nothing is due or
  /// the worker limit is reached.
  Future<RefreshTask?> dequeue(String workspaceId) async {
    final now = _clock();
    final stale = (await _stale(workspaceId))
        .where((n) => _meta(n)['enqueuedAt'] != null)
        .toList();
    if (stale.where((n) => _meta(n)['inProgress'] == true).length >=
        concurrency) {
      return null;
    }
    final due = stale.where((n) {
      if (_meta(n)['inProgress'] == true) return false;
      final at = DateTime.tryParse('${_meta(n)['scheduledFor']}');
      return at == null || !at.isAfter(now);
    }).toList()
      ..sort((a, b) {
        final byPriority = ((_meta(a)['priority'] as num).toInt())
            .compareTo((_meta(b)['priority'] as num).toInt());
        if (byPriority != 0) return byPriority;
        return DateTime.parse(_meta(a)['enqueuedAt'] as String)
            .compareTo(DateTime.parse(_meta(b)['enqueuedAt'] as String));
      });
    if (due.isEmpty) return null;
    final next = due.first;
    final held = await _save(next, {
      ..._meta(next),
      'inProgress': true,
      'startedAt': now.toIso8601String(),
    });
    return _task(held);
  }

  /// Record a finished rebuild: the new text and facts are saved, the summary
  /// is `active` again, and summaries built on it are refreshed when the change
  /// was major or they rely on it for over 30% of their content (priority
  /// number +10 per level, to `maxCascadeDepth`). Returns the ids of the
  /// dependents queued.
  Future<List<String>> complete(
      String summaryId, RefreshOutcome outcome) async {
    final node = await _require(summaryId);
    if (node.status != SummaryStatus.stale) {
      throw StateError('Summary $summaryId is ${node.status.name}, not stale');
    }
    final meta = _meta(node);
    final now = _clock();
    await _storage.saveSummaryNode(node.copyWith(
      summaryText: outcome.summaryText,
      coversFactIds: outcome.coversFactIds ?? node.coversFactIds,
      asOf: now,
      metadata: {
        ...?node.metadata,
        _key: {
          'lastRefreshedAt': now.toIso8601String(),
          'lastStrategy': outcome.strategy.name,
          'lastChange': outcome.changeType.name,
        },
      },
    ));
    await _context.transitionSummary(summaryId, 'refresh.complete',
        guardHolds: true, reason: outcome.strategy.name);
    final depth = (meta['depth'] as num?)?.toInt() ?? 0;
    final priority = (meta['priority'] as num?)?.toInt() ?? 500;
    return _cascade(node.workspaceId, summaryId, outcome.changeType, priority,
        depth, {summaryId});
  }

  Future<List<String>> _cascade(String ws, String source, ChangeType change,
      int priority, int depth, Set<String> seen) async {
    if (depth >= maxCascadeDepth) return const [];
    final queued = <String>[];
    final all =
        await _storage.querySummaryNodes(SummaryNodeQuery(workspaceId: ws));
    for (final dep in all) {
      final dependsOn = (dep.metadata?['dependsOn'] as List?)?.cast<String>() ??
          const <String>[];
      if (!dependsOn.contains(source) || seen.contains(dep.summaryId)) continue;
      final reliance =
          ((dep.metadata?['reliance'] as Map?)?[source] as num?)?.toDouble() ??
              1.0 / dependsOn.length;
      if (change != ChangeType.major && reliance <= relianceThreshold) continue;
      if (dep.status != SummaryStatus.active &&
          dep.status != SummaryStatus.stale) {
        continue;
      }
      seen.add(dep.summaryId);
      await markStale(dep.summaryId,
          trigger: 'source.changed',
          event: 'cascade:$source',
          triggeredBy: source,
          priority: math.min(priority + cascadeStep, 998),
          depth: depth + 1);
      queued.add(dep.summaryId);
    }
    return queued;
  }

  /// Record a failed attempt. Under the limit the task is queued again after a
  /// backoff (`initialDelay × multiplier^(attempts-1)`, up to `maxDelay`); at
  /// the limit the summary becomes `refreshFail`. Returns the new status.
  Future<SummaryStatus> fail(String summaryId, String reason) async {
    final node = await _require(summaryId);
    final meta = _meta(node);
    final attempts = ((meta['attempts'] as num?)?.toInt() ?? 0) + 1;
    final updated = {
      ...meta,
      'attempts': attempts,
      'inProgress': false,
      'lastError': reason,
    };
    if (attempts >= maxAttempts) {
      await _save(node, updated);
      final failed = await _context.transitionSummary(
          summaryId, 'refresh.failed',
          guardHolds: true, reason: reason);
      return failed.status;
    }
    final seconds = math.min(
        initialDelay.inSeconds * math.pow(backoffMultiplier, attempts - 1),
        maxDelay.inSeconds.toDouble());
    await _save(node, {
      ...updated,
      'scheduledFor':
          _clock().add(Duration(seconds: seconds.round())).toIso8601String(),
    });
    return SummaryStatus.stale;
  }

  /// Take back tasks a worker has held past [taskTimeout], counting each as a
  /// failed attempt. Returns the ids reclaimed.
  Future<List<String>> reclaimTimedOut(String workspaceId) async {
    final now = _clock();
    final out = <String>[];
    for (final n in await _stale(workspaceId)) {
      final m = _meta(n);
      if (m['inProgress'] != true) continue;
      final started = DateTime.tryParse('${m['startedAt']}');
      if (started == null || now.difference(started) < taskTimeout) continue;
      await fail(n.summaryId, 'timed out after ${taskTimeout.inSeconds}s');
      out.add(n.summaryId);
    }
    return out;
  }

  /// A person approves another try for a `refreshFail` summary: attempts reset,
  /// stale again, queued.
  Future<SummaryNode> retryFailed(String summaryId) async {
    final node = await _require(summaryId);
    await _save(node, {
      ..._meta(node)
        ..remove('enqueuedAt')
        ..remove('scheduledFor'),
      'attempts': 0,
      'inProgress': false
    });
    await _context.transitionSummary(summaryId, 'retry.requested',
        guardHolds: true, reason: 'retry approved');
    return enqueue(summaryId, triggerEvent: 'retry.requested');
  }

  /// A person gives up on a `refreshFail` summary.
  Future<SummaryNode> archive(String summaryId) =>
      _context.transitionSummary(summaryId, 'archival.requested',
          guardHolds: true, reason: 'archival approved');

  Future<RefreshQueueStats> stats(String workspaceId) async {
    final now = _clock();
    var pending = 0, inProgress = 0, retrying = 0;
    Duration? oldest;
    for (final n in await _stale(workspaceId)) {
      final m = _meta(n);
      if (m['enqueuedAt'] == null) continue;
      if (m['inProgress'] == true) {
        inProgress++;
        continue;
      }
      pending++;
      if (((m['attempts'] as num?)?.toInt() ?? 0) > 0) retrying++;
      final wait = now.difference(DateTime.parse(m['enqueuedAt'] as String));
      if (oldest == null || wait > oldest) oldest = wait;
    }
    final failed = (await _storage.querySummaryNodes(SummaryNodeQuery(
            workspaceId: workspaceId, status: SummaryStatus.refreshFail)))
        .length;
    return RefreshQueueStats(
      pending: pending,
      inProgress: inProgress,
      retrying: retrying,
      failed: failed,
      oldestWait: oldest,
    );
  }

  /// Place of [summaryId] among the waiting tasks (1 = next), or null when it
  /// is not waiting.
  Future<int?> position(String workspaceId, String summaryId) async {
    final waiting = (await _stale(workspaceId))
        .where((n) =>
            _meta(n)['enqueuedAt'] != null && _meta(n)['inProgress'] != true)
        .toList()
      ..sort((a, b) {
        final byPriority = ((_meta(a)['priority'] as num).toInt())
            .compareTo((_meta(b)['priority'] as num).toInt());
        if (byPriority != 0) return byPriority;
        return DateTime.parse(_meta(a)['enqueuedAt'] as String)
            .compareTo(DateTime.parse(_meta(b)['enqueuedAt'] as String));
      });
    final i = waiting.indexWhere((n) => n.summaryId == summaryId);
    return i < 0 ? null : i + 1;
  }
}
