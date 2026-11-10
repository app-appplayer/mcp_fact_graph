/// Storage of claim signals, the input of pattern mining (spec 05 §3.29).
library;

import '../domain/entities/claim_signal.dart';

abstract class ClaimSignalStoragePort {
  Future<void> saveSignal(String workspaceId, ClaimSignal signal);

  /// Signals of the workspace at or after [since], oldest first.
  Future<List<ClaimSignal>> querySignals(String workspaceId,
      {DateTime? since, ClaimSignalType? type});
}

class InMemoryClaimSignalStorage implements ClaimSignalStoragePort {
  final Map<String, List<ClaimSignal>> _byWorkspace = {};

  @override
  Future<void> saveSignal(String workspaceId, ClaimSignal signal) async {
    final list = _byWorkspace.putIfAbsent(workspaceId, () => []);
    list.removeWhere((s) => s.signalId == signal.signalId);
    list.add(signal);
  }

  @override
  Future<List<ClaimSignal>> querySignals(String workspaceId,
      {DateTime? since, ClaimSignalType? type}) async {
    return [
      for (final s in _byWorkspace[workspaceId] ?? const <ClaimSignal>[])
        if ((since == null || !s.timestamp.isBefore(since)) &&
            (type == null || s.type == type))
          s,
    ]..sort((a, b) => a.timestamp.compareTo(b.timestamp));
  }
}

/// XL-5 a signal must reference an existing claim: refuses a signal whose claim
/// is not stored.
class ClaimCheckingSignalStorage implements ClaimSignalStoragePort {
  ClaimCheckingSignalStorage(this._inner, this._claimExists);

  final ClaimSignalStoragePort _inner;
  final Future<bool> Function(String claimId) _claimExists;

  @override
  Future<void> saveSignal(String workspaceId, ClaimSignal signal) async {
    if (!await _claimExists(signal.claimId)) {
      throw StateError(
          'XL-5: signal ${signal.signalId} references claim ${signal.claimId}, which does not exist');
    }
    return _inner.saveSignal(workspaceId, signal);
  }

  @override
  Future<List<ClaimSignal>> querySignals(String workspaceId,
          {DateTime? since, ClaimSignalType? type}) =>
      _inner.querySignals(workspaceId, since: since, type: type);
}
