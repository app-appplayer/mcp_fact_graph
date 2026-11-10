/// Time and identity as ports (architecture: `ClockPort`, `IdPort`).
///
/// The services read the time and make ids through these, so a host (or a
/// test) can fix the clock and the ids: the same inputs then give the same
/// records, which reproducible results rely on.
library;

import '../services/id_generator.dart';

abstract class ClockPort {
  DateTime now();
}

class WallClock implements ClockPort {
  const WallClock();

  @override
  DateTime now() => DateTime.now();
}

/// A clock that stands still until moved; for tests and replays.
class ManualClock implements ClockPort {
  ManualClock(this._now);

  DateTime _now;

  @override
  DateTime now() => _now;

  void advance(Duration d) => _now = _now.add(d);
  void set(DateTime t) => _now = t;
}

abstract class IdPort {
  /// A new id for a record of kind [prefix] (`cand`, `fact`, ...).
  String generate(String prefix);
}

/// `<prefix>_<microseconds>_<sequence>`, distinct within the process.
class ProcessIdPort implements IdPort {
  const ProcessIdPort();

  @override
  String generate(String prefix) => generateId(prefix);
}

/// `<prefix>_<n>` counting from 1 per prefix: the same run gives the same ids.
class SequentialIdPort implements IdPort {
  final Map<String, int> _n = {};

  @override
  String generate(String prefix) =>
      '${prefix}_${_n[prefix] = (_n[prefix] ?? 0) + 1}';
}
