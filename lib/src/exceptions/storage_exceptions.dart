/// The errors a storage adapter raises (storage contract §8).
///
/// Adapters throw these so callers can tell a missing record from a duplicate
/// or a failed transaction without parsing messages. The engine's services keep
/// their own `ArgumentError` / `StateError` for the cases they check themselves.
library;

abstract class StorageException implements Exception {
  StorageException(this.message, [this.cause]);

  final String message;
  final Object? cause;

  @override
  String toString() => '$runtimeType: $message';
}

/// A record that was asked for does not exist.
class NotFoundException extends StorageException {
  NotFoundException(this.entityType, this.entityId)
      : super('$entityType not found: $entityId');

  final String entityType, entityId;
}

/// A unique constraint was violated.
class DuplicateException extends StorageException {
  DuplicateException(this.entityType, this.field, this.value)
      : super('Duplicate $entityType.$field: $value');

  final String entityType, field;
  final Object? value;
}

/// A transaction failed and was rolled back.
class TransactionException extends StorageException {
  TransactionException(super.message, [super.cause]);
}

/// The storage was used before it was ready.
class NotInitializedException extends StorageException {
  NotInitializedException() : super('Storage not initialized');
}

/// A constraint of the store was violated.
class ConstraintException extends StorageException {
  ConstraintException(this.constraint, [String? message])
      : super(message ?? 'Constraint violated: $constraint');

  final String constraint;
}
