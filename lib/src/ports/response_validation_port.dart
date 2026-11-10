/// Where the validations of a model's answer are kept.
library;

import '../domain/entities/response_validation.dart';

/// The store of response validations. A host that wants them to outlive the
/// process implements this and offers it through [ResponseValidationStorages].
abstract interface class ResponseValidationStoragePort {
  Future<void> save(ResponseValidation validation);
  Future<ResponseValidation?> get(String validationId);

  /// The validations of a workspace, oldest first.
  Future<List<ResponseValidation>> list(String workspaceId);
}

/// In-memory response validations, also the base to subclass for persistence.
class ResponseValidationStore implements ResponseValidationStoragePort {
  final Map<String, ResponseValidation> _byId = {};

  @override
  Future<void> save(ResponseValidation v) async => _byId[v.validationId] = v;

  @override
  Future<ResponseValidation?> get(String id) async => _byId[id];

  @override
  Future<List<ResponseValidation>> list(String workspaceId) async => [
        for (final v in _byId.values)
          if (v.workspaceId == workspaceId) v,
      ]..sort((a, b) => a.createdAt.compareTo(b.createdAt));
}
