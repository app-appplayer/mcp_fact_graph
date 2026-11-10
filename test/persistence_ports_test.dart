// What a host needs to keep the audit chain and the response validations in
// its own storage.

import 'dart:convert';

import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:test/test.dart';

/// A container whose response validations are kept as JSON text.
class _JsonValidations extends ResponseValidationStore {
  final Map<String, String> rows = {};
  @override
  Future<void> save(ResponseValidation v) async =>
      rows[v.validationId] = jsonEncode(v.toJson());
  @override
  Future<ResponseValidation?> get(String id) async => rows[id] == null
      ? null
      : ResponseValidation.fromJson(
          jsonDecode(rows[id]!) as Map<String, dynamic>);
  @override
  Future<List<ResponseValidation>> list(String workspaceId) async => [
        for (final r in rows.values)
          ResponseValidation.fromJson(jsonDecode(r) as Map<String, dynamic>),
      ].where((v) => v.workspaceId == workspaceId).toList();
}

class _Container extends InMemoryStorageContainer
    implements ResponseValidationStorages {
  @override
  final _JsonValidations responseValidations = _JsonValidations();
}

void main() {
  final t0 = DateTime.utc(2026, 6, 1, 12);

  test('the audit chain verifies the same after every record went through JSON',
      () async {
    final source = InMemoryEvidenceAuditStorage();
    final chain = AuditChain(source, clock: () => t0);
    await chain.append('e1', AuditAction.created,
        newState: const {'status': 'verified'});
    await chain.append('e1', AuditAction.metadataCorrected,
        performedBy: 'kim',
        previousState: const {'a': 1},
        newState: const {'a': 2},
        reason: 'typo',
        metadata: const {'k': 'v'});
    await chain.append('e1', AuditAction.stateChanged);

    final copy = InMemoryEvidenceAuditStorage();
    for (final r in await source.chain('e1')) {
      await copy.append(EvidenceAuditRecord.fromJson(
          jsonDecode(jsonEncode(r.toJson())) as Map<String, dynamic>));
    }
    final verification = await AuditChain(copy, clock: () => t0).verify('e1');
    expect(verification.valid, isTrue);
    expect((await copy.chain('e1')).map((r) => r.auditHash),
        (await source.chain('e1')).map((r) => r.auditHash));
  });

  test(
      'a host that offers a response validation store receives the validations',
      () async {
    final host = _Container();
    await host.facts.saveFact(Fact(
        factId: 'f1',
        workspaceId: 'w1',
        factType: 'expense',
        summary: 'Lunch cost 12000',
        occurredAt: t0,
        candidateId: 'c',
        createdAt: t0));
    final rt = FactGraphRuntime.fromStorages(host,
        defaultWorkspaceId: 'w1', clock: ManualClock(t0));
    final v = await rt.responseValidationService!
        .validate(workspaceId: 'w1', responseText: 'Lunch cost 12000 won.');
    expect(host.responseValidations.rows.keys, [v.validationId]);
    expect(
        (await rt.responseValidationService!.store.get(v.validationId))!
            .workspaceId,
        'w1');
  });

  test('without one, the in-memory container keeps them', () async {
    final host = InMemoryStorageContainer();
    final rt = FactGraphRuntime.fromStorages(host,
        defaultWorkspaceId: 'w1', clock: ManualClock(t0));
    final v = await rt.responseValidationService!.validate(
        workspaceId: 'w1', responseText: 'Nothing is known about this.');
    expect((await host.responseValidations.get(v.validationId))!.validationId,
        v.validationId);
  });
}
