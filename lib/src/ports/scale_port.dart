/// Where scales come from (DDD 24 §5).
///
/// The package ships no scale. A host supplies them through a [ScalePort]:
/// the scales its skills define ([InMemoryScales]), the words and examples
/// its workspace has learned as `scale` facts ([FactScalePort]), or both
/// ([CompositeScalePort]).
library;

import '../domain/entities/fact.dart';
import '../domain/entities/scale.dart';
import 'storage_port.dart';

abstract interface class ScalePort {
  /// The scale named [scaleId], or null.
  Future<Scale?> scale(String scaleId);

  /// Every scale, or those of [workspaceId] when the source is per workspace.
  Future<List<Scale>> scales({String? workspaceId});
}

/// Scales the host holds, such as a skill's `scales` section decoded.
class InMemoryScales implements ScalePort {
  InMemoryScales(Iterable<Scale> scales)
      : _scales = {for (final s in scales) s.scaleId: s};

  final Map<String, Scale> _scales;

  @override
  Future<Scale?> scale(String scaleId) async => _scales[scaleId];

  @override
  Future<List<Scale>> scales({String? workspaceId}) async =>
      _scales.values.toList();
}

/// The scales a workspace has learned: its confirmed facts of [factType]
/// whose payload is a `Scale` (`scaleId`, `dimension`, `unit`, `bands`).
/// Several facts may add bands to one scale; they are merged by `scaleId`.
class FactScalePort implements ScalePort {
  FactScalePort(this.facts, this.workspaceId, {this.factType = 'scale'});

  final FactStoragePort facts;
  final String workspaceId;
  final String factType;

  @override
  Future<Scale?> scale(String scaleId) async {
    for (final s in await scales()) {
      if (s.scaleId == scaleId) return s;
    }
    return null;
  }

  @override
  Future<List<Scale>> scales({String? workspaceId}) async {
    final found = await facts.queryFacts(FactQuery(
        workspaceId: this.workspaceId,
        factType: factType,
        status: FactStatus.confirmed));
    return mergeScales([
      for (final f in found)
        if (f.payload['scaleId'] is String && f.payload['bands'] is List)
          Scale.fromJson(f.payload),
    ]);
  }
}

/// The scales of several ports together; scales with one `scaleId` are
/// merged: the first's `dimension` and `unit`, the bands of all.
class CompositeScalePort implements ScalePort {
  CompositeScalePort(this.ports);

  final List<ScalePort> ports;

  @override
  Future<Scale?> scale(String scaleId) async {
    final parts = <Scale>[];
    for (final p in ports) {
      final s = await p.scale(scaleId);
      if (s != null) parts.add(s);
    }
    return parts.isEmpty ? null : mergeScales(parts).single;
  }

  @override
  Future<List<Scale>> scales({String? workspaceId}) async => mergeScales([
        for (final p in ports) ...await p.scales(workspaceId: workspaceId),
      ]);
}

/// [scales] with those of one `scaleId` merged in order: the first's
/// `dimension` and `unit`, the bands of all.
List<Scale> mergeScales(Iterable<Scale> scales) {
  final byId = <String, Scale>{};
  for (final s in scales) {
    final seen = byId[s.scaleId];
    byId[s.scaleId] = seen == null ? s : seen.withBands(s.bands);
  }
  return byId.values.toList();
}
