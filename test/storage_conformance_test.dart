// The conformance check runs against the in-memory storage, and the storage
// exceptions carry what a caller needs.

import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:mcp_fact_graph/src/ports/storage_port.dart' show FactQuery;
import 'package:test/test.dart';

void main() {
  test('the in-memory storage passes the conformance check', () async {
    final report = await checkStorageConformance(InMemoryStorageContainer());
    expect(report.failed, isEmpty, reason: '$report');
    expect(report.checks.length, greaterThanOrEqualTo(10));
  });

  test('the check reports a storage that breaks the contract', () async {
    final report =
        await checkStorageConformance(_Broken(InMemoryStorageContainer()));
    expect(report.passed, isFalse);
  });

  test('storage exceptions name what failed', () {
    expect(NotFoundException('Fact', 'f1').toString(), contains('f1'));
    expect(DuplicateException('Skill', 'name', 'x').field, 'name');
    expect(ConstraintException('fk').constraint, 'fk');
    expect(NotInitializedException(), isA<StorageException>());
    expect(TransactionException('rolled back'), isA<StorageException>());
  });
}

/// Storage whose facts ignore `asOf`, which the contract forbids.
class _Broken implements FactGraphStorages {
  _Broken(this._base);
  final InMemoryStorageContainer _base;

  @override
  FactStoragePort get facts => _IgnoreAsOf(_base.facts);

  @override
  dynamic noSuchMethod(Invocation i) =>
      Function.apply((_base as dynamic).noSuchMethod, [i]);

  @override
  EvidenceStoragePort get evidence => _base.evidence;
  @override
  CandidateStoragePort get candidates => _base.candidates;
  @override
  EntityStoragePort get entities => _base.entities;
  @override
  ViewStoragePort get views => _base.views;
  @override
  ContextStoragePort get context => _base.context;
  @override
  SkillOpsStoragePort get skillOps => _base.skillOps;
  @override
  RelationStoragePort get relations => _base.relations;
  @override
  RunStoragePort get runs => _base.runs;
  @override
  ArtifactStoragePort get artifacts => _base.artifacts;
  @override
  PolicyStoragePort get policies => _base.policies;
  @override
  ClassificationStoragePort get classifications => _base.classifications;
  @override
  AutomationStoragePort get automations => _base.automations;
  @override
  EdgeStoragePort get edges => _base.edges;
  @override
  FactClusterStoragePort get factClusters => _base.factClusters;
  @override
  ProfileStoragePort get profiles => _base.profiles;
}

class _IgnoreAsOf implements FactStoragePort {
  _IgnoreAsOf(this._i);
  final FactStoragePort _i;

  @override
  Future<List<Fact>> queryFacts(FactQuery q) =>
      _i.queryFacts(FactQuery(workspaceId: q.workspaceId, limit: q.limit));

  @override
  dynamic noSuchMethod(Invocation i) =>
      Function.apply((_i as dynamic).noSuchMethod, [i]);
}
