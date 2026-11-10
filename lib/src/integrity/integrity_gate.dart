/// Write-time integrity: how strictly a record is checked when it is saved
/// (integrity schema §8.3 and §10).
library;

import 'integrity_model.dart';

/// What to do with a rule that fails.
enum IntegrityMode {
  /// Refuse the write (`IntegrityViolationError`).
  strict,

  /// Save it and report the violation through `IntegrityConfig.onWarning`.
  warn,

  /// Do not check.
  disabled,
}

class IntegrityConfig {
  const IntegrityConfig({
    this.onWrite = IntegrityMode.strict,
    this.references = IntegrityMode.warn,
    this.disabledRules = const {},
    this.registeredObjectTypes,
    this.onWarning,
  });

  /// The record's own rules (required fields, ranges, state, order, ...).
  final IntegrityMode onWrite;

  /// Rules that need another record to exist (evidence, entities, rubrics ...).
  /// `warn` by default: inputs may arrive in any order, and an audit
  /// (`IntegrityService.verify`) finds what never arrived.
  final IntegrityMode references;

  /// Rule ids that are never checked (`{'FR-5'}`).
  final Set<String> disabledRules;

  /// CA-2: the object types a candidate may have. Null: any type (the host
  /// registers its own).
  final Set<String>? registeredObjectTypes;

  /// Receives violations that were allowed through (mode `warn`, and every
  /// warning-severity rule).
  final void Function(List<IntegrityViolation> violations)? onWarning;

  static const off = IntegrityConfig(
      onWrite: IntegrityMode.disabled, references: IntegrityMode.disabled);
}

/// A write was refused because it breaks integrity rules.
class IntegrityViolationError extends StateError {
  IntegrityViolationError(this.violations)
      : super('Integrity violation: '
            '${violations.map((v) => '${v.rule} ${v.entityType}/${v.entityId}: ${v.message}').join('; ')}');

  final List<IntegrityViolation> violations;

  /// The rule ids that failed.
  List<String> get rules => [for (final v in violations) v.rule];
}

/// Applies an [IntegrityConfig] to the violations found for one write.
class IntegrityGate {
  const IntegrityGate(this.config);

  final IntegrityConfig config;

  void _apply(List<IntegrityViolation> found, IntegrityMode mode) {
    if (mode == IntegrityMode.disabled || found.isEmpty) return;
    final active = [
      for (final v in found)
        if (!config.disabledRules.contains(v.rule)) v,
    ];
    final errors =
        active.where((v) => v.severity == IntegritySeverity.error).toList();
    final others =
        active.where((v) => v.severity != IntegritySeverity.error).toList();
    if (errors.isNotEmpty && mode == IntegrityMode.strict) {
      throw IntegrityViolationError(errors);
    }
    final report = mode == IntegrityMode.warn ? active : others;
    if (report.isNotEmpty) config.onWarning?.call(report);
  }

  /// Check a record's own rules.
  void check(List<IntegrityViolation> found) => _apply(found, config.onWrite);

  /// CA-2 the object type of a candidate is a registered one.
  void checkObjectType(String candidateId, String objectType) {
    final allowed = config.registeredObjectTypes;
    if (allowed == null || allowed.contains(objectType)) return;
    check([
      IntegrityViolation(
          rule: 'CA-2',
          entityType: 'candidate',
          entityId: candidateId,
          message: 'object type "$objectType" is not registered'),
    ]);
  }

  /// Check the reference rules.
  void checkReferences(List<IntegrityViolation> found) =>
      _apply(found, config.references);
}
