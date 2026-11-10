/// An attempt to change what evidence says it never changes.
library;

/// Thrown when a save would change a field the evidence policy keeps fixed
/// (tier 0: identity, content, hash, capture time, source, type, capturer) or
/// remove or rewrite an entry of an append-only list (tier 1: corrections,
/// state history, annotations).
class ImmutabilityViolationError extends StateError {
  ImmutabilityViolationError(this.evidenceId, this.violatedFields)
      : super(
          'Evidence $evidenceId is immutable: '
          '${violatedFields.join(', ')} cannot change',
        );

  final String evidenceId;

  /// The fields that would have changed, by the names the policy uses
  /// (`content`, `contentHash`, `capturedAt`, `sourceUri`, `type`,
  /// `capturedBy`, `corrections`, ...).
  final List<String> violatedFields;
}
