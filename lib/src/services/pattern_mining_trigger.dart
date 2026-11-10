/// When pattern mining is due (spec 07 §3.2): once a day, when 100 facts have
/// come since the last mining, or when 50 classifications have.
library;

import '../ports/storage_port.dart';

class PatternMiningTrigger {
  PatternMiningTrigger({
    required FactStoragePort facts,
    ClassificationStoragePort? classifications,
    this.scheduled = const Duration(days: 1),
    this.factThreshold = 100,
    this.classificationThreshold = 50,
    DateTime Function()? clock,
  })  : _facts = facts,
        _classifications = classifications,
        _clock = clock ?? DateTime.now;

  final FactStoragePort _facts;
  final ClassificationStoragePort? _classifications;
  final Duration scheduled;
  final int factThreshold, classificationThreshold;
  final DateTime Function() _clock;
  final Map<String, DateTime> _lastMined = {};

  /// When the workspace was last mined (null: never).
  DateTime? lastMinedAt(String workspaceId) => _lastMined[workspaceId];

  /// Record that mining ran now (the host persists this if it must outlive the
  /// process, and restores it with [restore]).
  void markMined(String workspaceId) => _lastMined[workspaceId] = _clock();
  void restore(String workspaceId, DateTime lastMined) =>
      _lastMined[workspaceId] = lastMined;

  /// Why mining is due, or null: `scheduled`, `factThreshold` or
  /// `classificationThreshold`.
  Future<String?> due(String workspaceId) async {
    final now = _clock();
    final last = _lastMined[workspaceId];
    if (last == null || now.difference(last) >= scheduled) {
      return 'scheduled';
    }
    // The newest [factThreshold] facts decide: when the oldest of them was
    // still recorded after the last mining, the threshold is reached. A store
    // that cannot order or limit returns more facts; counting what came back
    // gives the same answer.
    final facts = await _facts.queryFacts(FactQuery(
        workspaceId: workspaceId, newestFirst: true, limit: factThreshold));
    if (facts.where((f) => f.createdAt.isAfter(last)).length >= factThreshold) {
      return 'factThreshold';
    }
    final store = _classifications;
    if (store != null) {
      final cls = await store
          .queryClassifications(ClassificationQuery(workspaceId: workspaceId));
      if (cls.where((c) => c.createdAt.isAfter(last)).length >=
          classificationThreshold) {
        return 'classificationThreshold';
      }
    }
    return null;
  }

  /// Run [mine] when it is due; returns why it ran, or null when it did not.
  Future<String?> runIfDue(
      String workspaceId, Future<void> Function() mine) async {
    final why = await due(workspaceId);
    if (why == null) return null;
    await mine();
    markMined(workspaceId);
    return why;
  }
}
