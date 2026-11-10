/// Storage of skill runs (storage contract §3.24).
library;

import '../domain/entities/skill_run.dart';

class SkillRunQuery {
  const SkillRunQuery({
    this.workspaceId,
    this.skillId,
    this.status,
    this.since,
    this.until,
    this.newestFirst = true,
    this.limit = 50,
    this.offset = 0,
  });

  final String? workspaceId, skillId;
  final SkillRunStatus? status;
  final DateTime? since, until;
  final bool newestFirst;
  final int limit, offset;
}

abstract class SkillRunStoragePort {
  Future<void> saveRun(SkillRun run);
  Future<SkillRun?> getRun(String runId);
  Future<List<SkillRun>> queryRuns(SkillRunQuery query);
}

/// The stores of skill runs. A host that wants recorded skill runs implements
/// this beside `FactGraphStorages` (the in-memory container does).
abstract interface class SkillRunStorages {
  SkillRunStoragePort get skillRuns;
}

class InMemorySkillRunStorage implements SkillRunStoragePort {
  final Map<String, SkillRun> _runs = {};

  @override
  Future<void> saveRun(SkillRun run) async => _runs[run.runId] = run;

  @override
  Future<SkillRun?> getRun(String runId) async => _runs[runId];

  @override
  Future<List<SkillRun>> queryRuns(SkillRunQuery q) async {
    final out = [
      for (final r in _runs.values)
        if ((q.workspaceId == null || r.workspaceId == q.workspaceId) &&
            (q.skillId == null || r.skillId == q.skillId) &&
            (q.status == null || r.status == q.status) &&
            (q.since == null || !r.startedAt.isBefore(q.since!)) &&
            (q.until == null || r.startedAt.isBefore(q.until!)))
          r,
    ]..sort((a, b) {
        final c = a.startedAt.compareTo(b.startedAt);
        final d = c != 0 ? c : a.runId.compareTo(b.runId);
        return q.newestFirst ? -d : d;
      });
    return out.skip(q.offset).take(q.limit).toList();
  }
}
