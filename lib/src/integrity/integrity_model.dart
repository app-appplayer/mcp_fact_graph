/// The result types of integrity checks.
library;

enum IntegritySeverity { error, warning }

/// One broken rule on one record.
class IntegrityViolation {
  const IntegrityViolation({
    required this.rule,
    required this.entityType,
    required this.entityId,
    required this.message,
    this.severity = IntegritySeverity.error,
  });

  /// Rule id of the schema (`EV-2`, `FT-1`, ...).
  final String rule;
  final String entityType;
  final String entityId;
  final String message;
  final IntegritySeverity severity;

  @override
  String toString() => '$rule $entityType/$entityId: $message';
}

/// The result of one verification pass.
class IntegrityReport {
  const IntegrityReport({required this.violations, required this.checked});

  final List<IntegrityViolation> violations;

  /// Records examined, by entity type.
  final Map<String, int> checked;

  bool get isValid =>
      !violations.any((v) => v.severity == IntegritySeverity.error);

  List<IntegrityViolation> byRule(String rule) => [
        for (final v in violations)
          if (v.rule == rule) v
      ];

  Map<String, int> get countsByRule {
    final out = <String, int>{};
    for (final v in violations) {
      out[v.rule] = (out[v.rule] ?? 0) + 1;
    }
    return out;
  }
}

/// What [IntegrityService.audit] did about the violations it found.
class RepairReport {
  const RepairReport({
    required this.report,
    this.quarantined = const [],
    this.removed = const [],
    this.unrepaired = const [],
  });

  /// The violations found (before repair).
  final IntegrityReport report;

  /// Evidence marked `quarantined` (a hash that no longer matches its content
  /// cannot be repaired, only isolated).
  final List<String> quarantined;

  /// Records deleted because they only existed as orphans (relations whose
  /// entity is gone).
  final List<String> removed;

  /// Violations that need a person.
  final List<IntegrityViolation> unrepaired;
}
