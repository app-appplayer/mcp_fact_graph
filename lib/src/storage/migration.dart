/// Schema migrations for a storage adapter (storage contract §9).
///
/// The adapter supplies its database handle type [D] and how it reads and
/// writes the schema version; the runner applies the registered migrations in
/// order, each once, and records the version after each one.
library;

import '../exceptions/storage_exceptions.dart';

abstract class Migration<D> {
  /// Upgrade to this migration's version.
  Future<void> up(D db);

  /// Go back from this version (optional; the default refuses).
  Future<void> down(D db) => throw ConstraintException(
      'migration.down', 'This migration cannot be undone');
}

/// A migration made of two functions.
class FunctionMigration<D> extends Migration<D> {
  FunctionMigration(this._up, [this._down]);
  final Future<void> Function(D db) _up;
  final Future<void> Function(D db)? _down;

  @override
  Future<void> up(D db) => _up(db);

  @override
  Future<void> down(D db) {
    final d = _down;
    return d == null ? super.down(db) : d(db);
  }
}

abstract interface class MigrationSupport {
  Future<int> getSchemaVersion();
  Future<void> migrate();
  void registerMigration(int version, Object migration);
}

class MigrationRunner<D> implements MigrationSupport {
  MigrationRunner({
    required this.db,
    required Future<int> Function() readVersion,
    required Future<void> Function(int version) writeVersion,
    Future<T> Function<T>(Future<T> Function() body)? transaction,
  })  : _read = readVersion,
        _write = writeVersion,
        _tx = transaction;

  final D db;
  final Future<int> Function() _read;
  final Future<void> Function(int) _write;
  final Future<T> Function<T>(Future<T> Function() body)? _tx;
  final Map<int, Migration<D>> _migrations = {};

  @override
  Future<int> getSchemaVersion() => _read();

  @override
  void registerMigration(int version, Object migration) {
    if (migration is! Migration<D>) {
      throw ArgumentError('A migration must be a Migration<$D>');
    }
    if (version < 1) throw ArgumentError('A migration version starts at 1');
    if (_migrations.containsKey(version)) {
      throw DuplicateException('migration', 'version', version);
    }
    _migrations[version] = migration;
  }

  Future<T> _inTx<T>(Future<T> Function() body) {
    final tx = _tx;
    return tx == null ? body() : tx<T>(body);
  }

  /// The highest registered version.
  int get latestVersion =>
      _migrations.isEmpty ? 0 : (_migrations.keys.toList()..sort()).last;

  /// Apply every registered migration above the current version, in order. A
  /// migration that throws stops the run; the versions before it stay applied.
  @override
  Future<void> migrate() async {
    final current = await _read();
    for (final v in (_migrations.keys.where((v) => v > current).toList()
      ..sort())) {
      await _inTx(() async {
        await _migrations[v]!.up(db);
        await _write(v);
      });
    }
  }

  /// Go back to [target] (0 = empty), undoing migrations from the top.
  Future<void> migrateDownTo(int target) async {
    var current = await _read();
    for (final v
        in (_migrations.keys.where((v) => v <= current && v > target).toList()
              ..sort())
            .reversed) {
      await _inTx(() async {
        await _migrations[v]!.down(db);
        final below = _migrations.keys.where((k) => k < v).toList()..sort();
        current = below.isEmpty ? 0 : below.last;
        await _write(current < target ? target : current);
      });
    }
  }
}
