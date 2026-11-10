/// Evidence Service - L0 Layer operations.
///
/// Handles evidence ingestion, fragment extraction, and evidence management.
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../domain/entities/evidence.dart';
import '../domain/entities/fragment.dart';
import '../ports/storage_port.dart';
import 'image_metadata.dart';
import 'ingestion_source.dart';
import '../state/lifecycles.dart';
import '../state/state_machine.dart';
import '../state/transitions.dart';
import '../ports/clock_id_ports.dart';

/// Service for L0 Evidence Layer operations.
class EvidenceService {
  /// Evidence storage port.
  final EvidenceStoragePort _storage;

  /// Fragment extractor port.
  final FragmentExtractorPort? _extractor;

  /// Called after evidence is saved; the runtime uses it to open the evidence's
  /// audit chain.
  final Future<void> Function(Evidence evidence)? _onIngested;
  final ClockPort _clock;
  final IdPort _ids;

  EvidenceService({
    required EvidenceStoragePort storage,
    FragmentExtractorPort? extractor,
    Future<void> Function(Evidence evidence)? onIngested,
    Future<void> Function(
            String workspaceId, String evidenceId, List<String> fragmentIds)?
        onFragments,
    ClockPort clock = const WallClock(),
    IdPort ids = const ProcessIdPort(),
  })  : _clock = clock,
        _ids = ids,
        _storage = storage,
        _extractor = extractor,
        _onIngested = onIngested,
        _onFragments = onFragments;

  /// Told when fragments are saved for evidence (`extractedFrom` edges).
  final Future<void> Function(
          String workspaceId, String evidenceId, List<String> fragmentIds)?
      _onFragments;

  /// Ingest new evidence.
  Future<Evidence> ingestEvidence(IngestionInput input) async {
    final evidenceId = _generateId('ev');
    final contentHash = _computeHash(input.content);

    final now = _clock.now();
    // An image is saved with what its bytes say about it (FR-1).
    final image = input.sourceType == EvidenceSourceType.image
        ? imageFactsOf(input.content)
        : null;
    final metadata = {
      ...input.metadata,
      if (image != null) 'image': image.toJson(),
    };
    final evidence = Evidence(
      evidenceId: evidenceId,
      workspaceId: input.workspaceId,
      sourceType: input.sourceType,
      content: input.content,
      contentHash: contentHash,
      source: SourceInfo(
        name: input.sourceId,
        attributes: metadata,
      ),
      createdAt: input.capturedAt ?? now,
      ingestedAt: now,
      status: EvidenceStatus.pending,
      fragmentIds: const [],
      author: input.author,
      metadata: metadata,
    );

    await _storage.saveEvidence(evidence);
    await _onIngested?.call(evidence);
    return evidence;
  }

  /// Take in evidence (and its fragments) that a pipeline outside this
  /// package produced, for example `mcp_ingest`: they are saved through the
  /// checking storage, the evidence lists its fragments, and what
  /// [ingestEvidence] and [extractFragments] would have done around them
  /// (the audit chain, the `extractedFrom` edges) is done here too, so
  /// evidence entering this way is no different from evidence the service
  /// ingested itself. Returns the evidence as saved.
  Future<Evidence> adoptEvidence(
    Evidence evidence, {
    List<Fragment> fragments = const [],
  }) async {
    for (final f in fragments) {
      if (f.evidenceId != evidence.evidenceId) {
        throw ArgumentError(
            'Fragment ${f.fragmentId} belongs to evidence ${f.evidenceId}, '
            'not ${evidence.evidenceId}');
      }
      if (f.workspaceId != evidence.workspaceId) {
        throw ArgumentError(
            'XL-1: fragment ${f.fragmentId} belongs to workspace '
            '${f.workspaceId}, the evidence to ${evidence.workspaceId}');
      }
    }
    final ids = {
      ...evidence.fragmentIds,
      for (final f in fragments) f.fragmentId,
    }.toList();
    final adopted = evidence.copyWith(fragmentIds: ids);
    await _storage.saveEvidence(adopted);
    await _onIngested?.call(adopted);
    if (fragments.isNotEmpty) {
      await _storage.saveFragments(fragments);
      await _onFragments?.call(adopted.workspaceId, adopted.evidenceId,
          [for (final f in fragments) f.fragmentId]);
    }
    return adopted;
  }

  /// Extract fragments from evidence.
  Future<List<Fragment>> extractFragments(
    String evidenceId, {
    ExtractionConfig? config,
  }) async {
    if (_extractor == null) {
      throw StateError('Fragment extractor not configured');
    }

    final evidence = await _storage.getEvidence(evidenceId);
    if (evidence == null) {
      throw ArgumentError('Evidence not found: $evidenceId');
    }

    final extractionConfig = config ?? const ExtractionConfig();
    final fragments = await _extractor!.extract(evidence, extractionConfig);

    await _storage.saveFragments(fragments);

    // Update evidence with fragment IDs
    final updatedEvidence = evidence.copyWith(
      fragmentIds: fragments.map((f) => f.fragmentId).toList(),
      status: EvidenceStatus.extracted,
    );
    await _storage.saveEvidence(updatedEvidence);
    await _onFragments?.call(evidence.workspaceId, evidenceId,
        [for (final f in fragments) f.fragmentId]);

    return fragments;
  }

  /// Add a fragment by hand (`fragment.add`): fields a person read from the
  /// evidence. It is `proposed`, extracted by `manual`, and listed on the
  /// evidence.
  Future<Fragment> addFragment(
    String evidenceId,
    Map<String, dynamic> fields, {
    double confidence = 1.0,
    Map<String, dynamic> metadata = const {},
    ExtractorType extractor = ExtractorType.manual,
  }) async {
    final evidence = await _storage.getEvidence(evidenceId);
    if (evidence == null)
      throw ArgumentError('Evidence not found: $evidenceId');
    final fragment = Fragment(
      fragmentId: _generateId('frag'),
      workspaceId: evidence.workspaceId,
      evidenceId: evidenceId,
      fields: fields,
      confidence: confidence,
      extractor: extractor,
      status: FragmentStatus.proposed,
      createdAt: _clock.now(),
      metadata: metadata,
    );
    await _storage.saveFragments([fragment]);
    await _storage.saveEvidence(evidence
        .copyWith(fragmentIds: [...evidence.fragmentIds, fragment.fragmentId]));
    await _onFragments
        ?.call(evidence.workspaceId, evidenceId, [fragment.fragmentId]);
    return fragment;
  }

  /// Get evidence by ID.
  Future<Evidence?> getEvidence(String evidenceId) {
    return _storage.getEvidence(evidenceId);
  }

  /// Query evidence.
  Future<List<Evidence>> queryEvidence(EvidenceQuery query) {
    return _storage.queryEvidence(query);
  }

  /// Get fragments for evidence.
  Future<List<Fragment>> getFragments(String evidenceId) {
    return _storage.getFragments(evidenceId);
  }

  /// Confirm a fragment.
  Future<Fragment> confirmFragment(
    String evidenceId,
    String fragmentId,
  ) async {
    final fragments = await _storage.getFragments(evidenceId);
    final fragment = fragments.firstWhere(
      (f) => f.fragmentId == fragmentId,
      orElse: () => throw ArgumentError('Fragment not found: $fragmentId'),
    );

    final confirmedFragment = fragment.copyWith(
      status: FragmentStatus.confirmed,
    );

    await _storage.saveFragments([confirmedFragment]);
    return confirmedFragment;
  }

  /// Reject a fragment.
  Future<Fragment> rejectFragment(
    String evidenceId,
    String fragmentId,
  ) async {
    final fragments = await _storage.getFragments(evidenceId);
    final fragment = fragments.firstWhere(
      (f) => f.fragmentId == fragmentId,
      orElse: () => throw ArgumentError('Fragment not found: $fragmentId'),
    );

    final rejectedFragment = fragment.copyWith(
      status: FragmentStatus.rejected,
    );

    await _storage.saveFragments([rejectedFragment]);
    return rejectedFragment;
  }

  /// Move evidence along its lifecycle (`evidenceLifecycle`): apply [trigger]
  /// in its current state. A status written before the lifecycle existed is read
  /// as the state it stands for (`legacyStates`). The change is appended to the
  /// evidence's `stateHistory`; the original (content, hash, source) is never
  /// touched. Throws [InvalidTransitionError] when the lifecycle refuses it.
  Future<Evidence> transitionEvidence(
    String evidenceId,
    String trigger, {
    bool? guardHolds,
    String? reason,
  }) async {
    final evidence = await _storage.getEvidence(evidenceId);
    if (evidence == null) {
      throw ArgumentError('Evidence not found: $evidenceId');
    }
    final move = applyLifecycle(
      definition: evidenceLifecycle,
      values: EvidenceStatus.values,
      id: evidenceId,
      current: evidence.status,
      trigger: trigger,
      guardHolds: guardHolds,
    );
    final updated = evidence.copyWith(
      status: move.status,
      metadata: withStateChange(
        evidence.metadata,
        StateChange(
          from: move.from,
          to: move.to,
          trigger: trigger,
          at: _clock.now(),
          reason: reason,
        ),
      ),
    );
    await _storage.saveEvidence(updated);
    return updated;
  }

  /// Move a fragment along its lifecycle (`fragmentLifecycle`), recording the
  /// change in its `stateHistory`. Throws [InvalidTransitionError] when the
  /// lifecycle refuses it.
  Future<Fragment> transitionFragment(
    String evidenceId,
    String fragmentId,
    String trigger, {
    bool? guardHolds,
    String? reason,
  }) async {
    final fragments = await _storage.getFragments(evidenceId);
    final fragment =
        fragments.where((f) => f.fragmentId == fragmentId).firstOrNull;
    if (fragment == null) {
      throw ArgumentError('Fragment not found: $fragmentId');
    }
    final move = applyLifecycle(
      definition: fragmentLifecycle,
      values: FragmentStatus.values,
      id: fragmentId,
      current: fragment.status,
      trigger: trigger,
      guardHolds: guardHolds,
    );
    final updated = fragment.copyWith(
      status: move.status,
      metadata: withStateChange(
        fragment.metadata,
        StateChange(
          from: move.from,
          to: move.to,
          trigger: trigger,
          at: _clock.now(),
          reason: reason,
        ),
      ),
    );
    await _storage.saveFragments([updated]);
    return updated;
  }

  /// Delete evidence and associated fragments.
  Future<void> deleteEvidence(String evidenceId) async {
    await _storage.deleteEvidence(evidenceId);
  }

  String _generateId(String prefix) => _ids.generate(prefix);

  /// SHA-256 of the UTF-8 content, lower-case hex: stable across runs and
  /// platforms, so it can verify that the original is unchanged.
  String _computeHash(String content) =>
      sha256.convert(utf8.encode(content)).toString();
}
