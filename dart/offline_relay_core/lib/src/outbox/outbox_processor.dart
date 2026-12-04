import 'outbox_operation.dart';
import 'outbox_retry_policy.dart';
import 'outbox_store.dart';
import 'relay_transport.dart';

/// Claims eligible work, executes its transport, and persists each outcome.
///
/// Delivery is at least once. A worker can lose its lease after the server has
/// applied an operation but before local success is saved. Transports must
/// therefore send the operation's stable [OutboxOperation.idempotencyKey],
/// and the server must honor that key to deduplicate ambiguous retries.
///
/// A lease should exceed the transport's request timeout. If it expires during
/// a request, another worker may send the same operation concurrently; the
/// idempotency contract is what makes that safe. InMemoryOutboxStore only
/// recovers claims while its process memory survives; durable recovery is the
/// responsibility of a persistent [OutboxStore] implementation.
final class OutboxProcessor {
  OutboxProcessor({
    required this.store,
    required this.transport,
    required String ownerId,
    required Duration claimLeaseDuration,
    OutboxRetryPolicy? retryPolicy,
    DateTime Function()? clock,
  }) : _ownerId = _validateOwnerId(ownerId),
       _claimLeaseDuration = _validateLease(claimLeaseDuration),
       _retryPolicy = retryPolicy ?? OutboxRetryPolicy(),
       _clock = clock ?? DateTime.now;

  final OutboxStore store;
  final RelayTransport transport;
  final String _ownerId;
  final Duration _claimLeaseDuration;
  final OutboxRetryPolicy _retryPolicy;
  final DateTime Function() _clock;

  /// Claims and processes up to [limit] operations eligible at [now].
  Future<OutboxProcessReport> processAvailable({
    DateTime? now,
    int limit = 10,
  }) async {
    if (limit < 1) {
      throw ArgumentError.value(limit, 'limit', 'must be at least 1');
    }
    final outcomes = <String, RelayTransportResult>{};
    final staleClaimIds = <String>[];
    var claimedCount = 0;
    var updatedCount = 0;

    // Claim only the operation about to run. Leasing a whole batch and then
    // processing it serially can let later claims expire while they wait.
    for (var index = 0; index < limit; index++) {
      final claims = await store.claimEligible(
        ownerId: _ownerId,
        now: (now ?? _clock()).toUtc(),
        leaseDuration: _claimLeaseDuration,
        limit: 1,
      );
      if (claims.isEmpty) break;
      final claim = claims.single;
      claimedCount++;
      final attempted = claim.operation.copyWith(
        attemptCount: claim.operation.attemptCount + 1,
        updatedAt: _clock(),
      );
      if (!await store.updateClaim(claim, attempted)) {
        staleClaimIds.add(claim.operation.id);
        continue;
      }

      final result = await _execute(attempted);
      outcomes[attempted.id] = result;
      final next = _applyOutcome(attempted, result, _clock().toUtc());
      if (await store.updateClaim(claim, next)) {
        updatedCount++;
      } else {
        staleClaimIds.add(attempted.id);
      }
    }

    final blocked = await store.getBlockedOperations(now: _clock());
    return OutboxProcessReport(
      claimedCount: claimedCount,
      updatedCount: updatedCount,
      outcomes: outcomes,
      staleClaimOperationIds: staleClaimIds,
      blockedOperations: blocked,
    );
  }

  Future<RelayTransportResult> _execute(OutboxOperation operation) async {
    try {
      return await transport.execute(operation);
    } catch (error) {
      // A thrown adapter error has an ambiguous remote outcome, so treat it as
      // retryable and rely on the same idempotency key on the next attempt.
      return RelayTransportRetryableFailure(
        reason: RelayTransportFailureReason.unknown,
        message: error.toString(),
      );
    }
  }

  OutboxOperation _applyOutcome(
    OutboxOperation operation,
    RelayTransportResult result,
    DateTime completedAt,
  ) => switch (result) {
    RelayTransportSuccess() => operation.copyWith(
      status: OutboxOperationStatus.succeeded,
      updatedAt: completedAt,
      clearNextAttemptAt: true,
      clearFailure: true,
    ),
    RelayTransportRetryableFailure() => _applyRetryableFailure(
      operation,
      result,
      completedAt,
    ),
    RelayTransportPermanentFailure() => operation.copyWith(
      status: OutboxOperationStatus.failed,
      updatedAt: completedAt,
      clearNextAttemptAt: true,
      failureReason: OutboxFailureReason.permanentTransportFailure,
      failureMessage: result.message,
    ),
    RelayTransportAuthenticationRequired() => operation.copyWith(
      status: OutboxOperationStatus.paused,
      updatedAt: completedAt,
      clearNextAttemptAt: true,
      failureReason: OutboxFailureReason.authenticationRequired,
      failureMessage: result.message,
    ),
    RelayTransportConflict() => operation.copyWith(
      status: OutboxOperationStatus.paused,
      updatedAt: completedAt,
      clearNextAttemptAt: true,
      failureReason: OutboxFailureReason.conflict,
      failureMessage: result.message,
    ),
  };

  OutboxOperation _applyRetryableFailure(
    OutboxOperation operation,
    RelayTransportRetryableFailure result,
    DateTime completedAt,
  ) {
    final failureCount = operation.retryableFailureCount + 1;
    if (!_retryPolicy.canRetry(retryableFailureCount: failureCount)) {
      return operation.copyWith(
        status: OutboxOperationStatus.failed,
        retryableFailureCount: failureCount,
        updatedAt: completedAt,
        clearNextAttemptAt: true,
        failureReason: OutboxFailureReason.retryBudgetExhausted,
        failureMessage: result.message,
      );
    }

    final retryAfter = result.retryAfter?.isNegative == true
        ? null
        : result.retryAfter;
    final nextAttemptAt = _retryPolicy.nextAttemptAt(
      completedAt,
      retryableFailureCount: failureCount,
      retryAfter: retryAfter,
    );
    return operation.copyWith(
      status: OutboxOperationStatus.retryScheduled,
      retryableFailureCount: failureCount,
      updatedAt: completedAt,
      nextAttemptAt: nextAttemptAt,
      failureReason: OutboxFailureReason.retryableTransportFailure,
      failureMessage: result.message,
    );
  }

  static String _validateOwnerId(String ownerId) {
    if (ownerId.trim().isEmpty) {
      throw ArgumentError.value(ownerId, 'ownerId', 'must not be empty');
    }
    return ownerId.trim();
  }

  static Duration _validateLease(Duration leaseDuration) {
    if (leaseDuration <= Duration.zero) {
      throw ArgumentError.value(
        leaseDuration,
        'claimLeaseDuration',
        'must be positive',
      );
    }
    return leaseDuration;
  }
}

/// Summary of one processor pass.
final class OutboxProcessReport {
  OutboxProcessReport({
    required this.claimedCount,
    required this.updatedCount,
    required Map<String, RelayTransportResult> outcomes,
    required List<String> staleClaimOperationIds,
    required List<OutboxBlockedOperation> blockedOperations,
  }) : outcomes = Map.unmodifiable(outcomes),
       staleClaimOperationIds = List.unmodifiable(staleClaimOperationIds),
       blockedOperations = List.unmodifiable(blockedOperations);

  final int claimedCount;
  final int updatedCount;
  final Map<String, RelayTransportResult> outcomes;
  final List<String> staleClaimOperationIds;
  final List<OutboxBlockedOperation> blockedOperations;
}
