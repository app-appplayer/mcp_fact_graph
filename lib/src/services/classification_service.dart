/// ClassificationService - operational categories on candidates and facts
/// (FR-CLASS-001).
///
/// A classification places a target in a category of a taxonomy (an expense in
/// `food` of `expense_category`) and carries the policy version it was made
/// under. It is proposed, then confirmed; a changed mind is a reclassification:
/// a new classification that points at the one it replaces, which stays as
/// history. A target with no classification is unclassified, which is allowed.
/// A tag is a different thing: lightweight and for search only, it has no
/// policy version and no history, and is not kept here.
library;

import '../domain/entities/classification.dart';
import '../ports/storage_port.dart';
import 'id_generator.dart';

/// A classification system and the categories in it.
class Taxonomy {
  const Taxonomy({
    required this.taxonomyId,
    required this.categories,
    this.name,
  });

  final String taxonomyId;
  final Set<String> categories;
  final String? name;
}

/// A classification was refused because it breaks an integrity rule.
class ClassificationError extends ArgumentError {
  ClassificationError(this.rule, String message) : super(message);

  /// The rule of the integrity schema that failed (`CL-1` .. `CL-5`).
  final String rule;
}

/// The target types a classification may point at.
const Set<String> classificationTargetTypes = {'candidate', 'fact'};

class ClassificationService {
  /// Told when a classification is proposed (the edge to its policy).
  final Future<void> Function(Classification classification)? onProposed;

  ClassificationService({
    required ClassificationStoragePort storage,
    CandidateStoragePort? candidates,
    FactStoragePort? facts,
    PolicyStoragePort? policies,
    Iterable<Taxonomy> taxonomies = const [],
    this.onProposed,
    DateTime Function()? clock,
  })  : _storage = storage,
        _candidates = candidates,
        _facts = facts,
        _policies = policies,
        _clock = clock ?? DateTime.now {
    for (final t in taxonomies) {
      _taxonomies[t.taxonomyId] = t;
    }
  }

  final ClassificationStoragePort _storage;
  final CandidateStoragePort? _candidates;
  final FactStoragePort? _facts;
  final PolicyStoragePort? _policies;
  final DateTime Function() _clock;
  final Map<String, Taxonomy> _taxonomies = {};

  /// Register a taxonomy (or replace one with the same id).
  void registerTaxonomy(Taxonomy taxonomy) {
    _taxonomies[taxonomy.taxonomyId] = taxonomy;
  }

  Taxonomy? taxonomy(String taxonomyId) => _taxonomies[taxonomyId];

  /// Propose a category for a target. Refused with [ClassificationError] when:
  /// the target does not exist (CL-1), the taxonomy is not registered (CL-2),
  /// the category is not in it (CL-3), the confidence is outside 0..1 (CL-4), or
  /// the policy version is not one of a policy (CL-5).
  Future<Classification> propose({
    required String targetType,
    required String targetId,
    required String taxonomyId,
    required String categoryId,
    required String policyVersion,
    double confidence = 1.0,
    String? rationale,
    List<String> evidenceRefs = const [],
  }) async {
    await _check(
      targetType: targetType,
      targetId: targetId,
      taxonomyId: taxonomyId,
      categoryId: categoryId,
      confidence: confidence,
      policyVersion: policyVersion,
    );
    final c = Classification(
      classificationId: generateId('cls'),
      targetType: targetType,
      targetId: targetId,
      taxonomyId: taxonomyId,
      categoryId: categoryId,
      confidence: confidence,
      rationale: rationale,
      policyVersion: policyVersion,
      evidenceRefs: evidenceRefs,
      createdAt: _clock(),
    );
    await _storage.saveClassification(c);
    await onProposed?.call(c);
    return c;
  }

  /// Confirm a proposed classification. Confirming a confirmed one returns it
  /// unchanged; a reclassified one cannot be confirmed.
  Future<Classification> confirm(String classificationId) async {
    final c = await _require(classificationId);
    if (c.status == ClassificationStatus.confirmed) return c;
    if (c.status == ClassificationStatus.reclassified) {
      throw StateError(
          'Classification $classificationId was reclassified and cannot be confirmed');
    }
    final confirmed =
        c.copyWith(status: ClassificationStatus.confirmed, updatedAt: _clock());
    await _storage.saveClassification(confirmed);
    return confirmed;
  }

  /// Change the category of a classification: the new classification points at
  /// the one it replaces (`previousClassificationId`), which becomes
  /// `reclassified` and stays as history. The new one is `proposed`, or
  /// `confirmed` when [confirmed] is true (a person put it right).
  Future<Classification> reclassify(
    String classificationId, {
    required String categoryId,
    required String policyVersion,
    double confidence = 1.0,
    String? rationale,
    List<String> evidenceRefs = const [],
    bool confirmed = false,
  }) async {
    final previous = await _require(classificationId);
    if (previous.status == ClassificationStatus.reclassified) {
      throw StateError(
          'Classification $classificationId was already reclassified');
    }
    await _check(
      targetType: previous.targetType,
      targetId: previous.targetId,
      taxonomyId: previous.taxonomyId,
      categoryId: categoryId,
      confidence: confidence,
      policyVersion: policyVersion,
    );
    final now = _clock();
    await _storage.saveClassification(previous.copyWith(
      status: ClassificationStatus.reclassified,
      updatedAt: now,
    ));
    final next = Classification(
      classificationId: generateId('cls'),
      targetType: previous.targetType,
      targetId: previous.targetId,
      taxonomyId: previous.taxonomyId,
      categoryId: categoryId,
      status: confirmed
          ? ClassificationStatus.confirmed
          : ClassificationStatus.proposed,
      confidence: confidence,
      rationale: rationale,
      policyVersion: policyVersion,
      evidenceRefs: evidenceRefs,
      createdAt: now,
      previousClassificationId: previous.classificationId,
    );
    await _storage.saveClassification(next);
    return next;
  }

  /// Whether a target has no classification in a taxonomy: an ambiguous item
  /// may stay unclassified (FR-5) and be classified later.
  Future<bool> isUnclassified(
          String targetType, String targetId, String taxonomyId) async =>
      await current(targetType, targetId, taxonomyId) == null;

  /// The classification that stands for a target in a taxonomy: the latest
  /// confirmed one, else the latest proposed one; null when the target is
  /// unclassified there.
  Future<Classification?> current(
    String targetType,
    String targetId,
    String taxonomyId,
  ) async {
    final live = [
      for (final c
          in await _storage.getClassificationsForTarget(targetType, targetId))
        if (c.taxonomyId == taxonomyId &&
            c.status != ClassificationStatus.reclassified)
          c,
    ]..sort((a, b) => a.createdAt.compareTo(b.createdAt));
    for (final wanted in [
      ClassificationStatus.confirmed,
      ClassificationStatus.proposed,
    ]) {
      final match = live.where((c) => c.status == wanted).toList();
      if (match.isNotEmpty) return match.last;
    }
    return null;
  }

  /// Every classification of a target in a taxonomy, oldest first, the
  /// replaced ones included.
  Future<List<Classification>> history(
    String targetType,
    String targetId,
    String taxonomyId,
  ) async {
    return [
      for (final c
          in await _storage.getClassificationsForTarget(targetType, targetId))
        if (c.taxonomyId == taxonomyId) c,
    ]..sort((a, b) => a.createdAt.compareTo(b.createdAt));
  }

  // ---- integrity ------------------------------------------------------------

  Future<Classification> _require(String id) async {
    final c = await _storage.getClassification(id);
    if (c == null) throw ArgumentError('Classification not found: $id');
    return c;
  }

  Future<void> _check({
    required String targetType,
    required String targetId,
    required String taxonomyId,
    required String categoryId,
    required double confidence,
    required String policyVersion,
  }) async {
    if (!classificationTargetTypes.contains(targetType)) {
      throw ClassificationError(
          'CL-1', 'targetType must be candidate or fact, not "$targetType"');
    }
    final exists = targetType == 'candidate'
        ? await _candidates?.getCandidate(targetId) != null
        : await _facts?.getFact(targetId) != null;
    final canCheck =
        targetType == 'candidate' ? _candidates != null : _facts != null;
    if (canCheck && !exists) {
      throw ClassificationError('CL-1', 'No $targetType with id $targetId');
    }
    final taxonomy = _taxonomies[taxonomyId];
    if (taxonomy == null) {
      throw ClassificationError(
          'CL-2', 'Taxonomy "$taxonomyId" is not registered');
    }
    if (!taxonomy.categories.contains(categoryId)) {
      throw ClassificationError(
          'CL-3', 'Category "$categoryId" is not in taxonomy "$taxonomyId"');
    }
    if (confidence < 0.0 || confidence > 1.0) {
      throw ClassificationError(
          'CL-4', 'confidence must be in 0..1: $confidence');
    }
    final policies = _policies;
    if (policies != null) {
      final known = await policies.queryPolicies(const PolicyQuery());
      if (!known.any((p) => p.version == policyVersion)) {
        throw ClassificationError(
            'CL-5', 'No policy has version "$policyVersion"');
      }
    }
  }
}
