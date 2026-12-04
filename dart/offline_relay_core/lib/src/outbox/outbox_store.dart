import 'outbox_operation.dart';

/// Atomic storage boundary required by Relay's outbox coordinator/processor.
abstract interface class OutboxStore {
  /// Inserts an operation or coalesces it with eligible queued work.
  Future<OutboxEnqueueResult> enqueue(OutboxOperation operation);

  /// Reads one operation by its stable id.
  Future<OutboxOperation?> getOperation(String operationId);

  /// Reads operations in enqueue order.
  Future<List<OutboxOperation>> getOperations();

  /// Returns currently blocked operations and the operation IDs blocking them.
  Future<List<OutboxBlockedOperation>> getBlockedOperations({
    required DateTime now,
  });

  /// Claims eligible operations in enqueue order without crossing record lanes.
  Future<List<OutboxClaim>> claimEligible({
    required String ownerId,
    required DateTime now,
    required Duration leaseDuration,
    int limit = 1,
  });

  /// Applies a claimed operation's state transition if its token is current.
  ///
  /// This lets a processor persist an attempt before transport, then persist
  /// success or retry state. A stale worker cannot update a reclaimed item.
  Future<bool> updateClaim(OutboxClaim claim, OutboxOperation operation);

  /// Resumes an operation paused for authentication or conflict handling.
  /// The caller is responsible for resolving the reported condition first.
  Future<bool> resumeOperation(String operationId, {required DateTime now});

  /// Releases a claim if [claim] still owns it. Stale claims return false.
  Future<bool> releaseClaim(OutboxClaim claim);
}

enum OutboxEnqueueDisposition { inserted, coalesced }

final class OutboxEnqueueResult {
  const OutboxEnqueueResult({
    required this.operation,
    required this.disposition,
  });

  /// The persisted operation. For coalescing, this retains the original ID.
  final OutboxOperation operation;
  final OutboxEnqueueDisposition disposition;
}

enum OutboxBlockReason {
  explicitDependency,
  dependencyFailed,
  earlierOperationForRecord,
}

/// A derived view; blocked operations are not changed to a persisted status.
final class OutboxBlockedOperation {
  OutboxBlockedOperation({
    required this.operation,
    required Set<String> blockingOperationIds,
    required Set<OutboxBlockReason> reasons,
  }) : blockingOperationIds = Set.unmodifiable(blockingOperationIds),
       reasons = Set.unmodifiable(reasons);

  final OutboxOperation operation;
  final Set<String> blockingOperationIds;
  final Set<OutboxBlockReason> reasons;
}

/// A temporary claim over one operation, identified by its opaque token.
final class OutboxClaim {
  const OutboxClaim({
    required this.operation,
    required this.token,
    required this.previousStatus,
  });

  /// Operation snapshot with `inFlight` status and lease metadata.
  final OutboxOperation operation;
  final String token;
  final OutboxOperationStatus previousStatus;
}
