// Batch operations: undoing deletes and upserts, and how failures are classed.

import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:test/test.dart';

void main() {
  test('a failed delete batch puts back what it removed', () async {
    final store = <String, String>{'a': '1', 'b': '2'};
    final ops = BatchOperations<MapEntry<String, String>, String>(
      idOf: (e) => e.key,
      get: (id) async =>
          store.containsKey(id) ? MapEntry(id, store[id]!) : null,
      save: (e) async => store[e.key] = e.value,
      delete: (id) async => store.remove(id),
    );
    await expectLater(ops.deleteBatch(['a', 'missing']),
        throwsA(isA<BatchRollbackException>()));
    expect(store, {'a': '1', 'b': '2'});
  });

  test('a failed upsert batch undoes both new and replaced records', () async {
    final store = <String, String>{'a': '1'};
    final ops = BatchOperations<MapEntry<String, String>, String>(
      idOf: (e) => e.key,
      get: (id) async =>
          store.containsKey(id) ? MapEntry(id, store[id]!) : null,
      save: (e) async {
        if (e.value == 'bad') throw StateError('disk');
        store[e.key] = e.value;
      },
      delete: (id) async => store.remove(id),
    );
    await expectLater(
        ops.upsertBatch([
          const MapEntry('a', 'changed'),
          const MapEntry('n', 'new'),
          const MapEntry('x', 'bad')
        ]),
        throwsA(isA<BatchRollbackException>()));
    expect(store, {'a': '1'});
  });

  test('failures are classed by their kind', () async {
    const config = BatchConfig(failurePolicy: BatchFailurePolicy.bestEffort);
    final r = await BatchExecutor<int, int>(config, (x, _) async {
      if (x == 1) throw ConstraintException('too long');
      throw StateError('other');
    }).execute([1, 2], (x) => '$x');
    expect(r.failed.map((f) => f.errorType),
        [BatchErrorType.constraint, BatchErrorType.unknown]);
    expect(r.isFullFailure, isTrue);
  });
}
