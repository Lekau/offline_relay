import 'package:collection/collection.dart';

import 'outbox_operation.dart';
import 'outbox_store.dart';
import 'outbox_strategy.dart';

const _deepEquality = DeepCollectionEquality();

/// Single-isolate in-memory implementation of [OutboxStore].
///
/// Each mutation is performed synchronously before its Future completes, so
/// enqueue, coalescing, and claim acquisition are atomic within one isolate.
/// This store is not durable and does not coordinate across isolates/processes.
final class InMemoryOutboxStore implements OutboxStore {
  final Map<String, OutboxOperation> _operations = {};
  int _nextClaimToken = 0;

  @override
  Future<OutboxEnqueueResult> enqueue(OutboxOperation operation) async {
    if (operation.status != OutboxOperationStatus.pending ||
        operation.attemptCount != 0 ||
        operation.retryableFailureCount != 0 ||
        operation.nextAttemptAt != null ||
        operation.claimToken != null) {
      throw ArgumentError.value(
        operation,
        'operation',
        'new operations must be pending and unattempted',
      );
    }
    if (_operations.containsKey(operation.id)) {
      throw StateError('Operation ${operation.id} already exists');
    }
    for (final dependencyId in operation.dependsOn) {
      if (!_operations.containsKey(dependencyId)) {
        throw ArgumentError.value(
          dependencyId,
          'dependsOn',
          'must refer to an operation already in the outbox',
        );
      }
    }

    final existing = _latestOperationForRecord(operation);
    if (existing != null && !operation.dependsOn.contains(existing.id)) {
      final dependencies = {...existing.dependsOn, ...operation.dependsOn};
      final coalesced = existing.copyWith(
        type: operation.type,
        payload: operation.payload,
        strategy: operation.strategy,
        dependsOn: dependencies,
        updatedAt: operation.updatedAt,
      );
      final prospective = Map<String, OutboxOperation>.of(_operations)
        ..[existing.id] = coalesced;
      // If replacing the old node would introduce a cycle, retain both nodes.
      if (!_containsDependencyCycle(prospective)) {
        _operations[existing.id] = coalesced;
        return OutboxEnqueueResult(
          operation: coalesced,
          disposition: OutboxEnqueueDisposition.coalesced,
        );
      }
    }

    _operations[operation.id] = operation;
    return OutboxEnqueueResult(
      operation: operation,
      disposition: OutboxEnqueueDisposition.inserted,
    );
  }

  OutboxOperation? _latestOperationForRecord(OutboxOperation incoming) {
    OutboxOperation? latest;
    for (final current in _operations.values) {
      if (current.collection == incoming.collection &&
          current.recordId == incoming.recordId) {
        latest = current;
      }
    }
    if (latest == null ||
        incoming.strategy != OutboxStrategy.coalesce ||
        latest.strategy != OutboxStrategy.coalesce ||
        latest.status != OutboxOperationStatus.pending ||
        latest.attemptCount != 0 ||
        latest.retryableFailureCount != 0 ||
        latest.nextAttemptAt != null ||
        latest.claimToken != null) {
      return null;
    }
    return latest;
  }

  bool _containsDependencyCycle(Map<String, OutboxOperation> graph) {
    final visiting = <String>{};
    final visited = <String>{};
    final prerequisites = <String, Set<String>>{
      for (final operation in graph.values)
        operation.id: {...operation.dependsOn.where(graph.containsKey)},
    };

    // Same-record ordering is also a dependency: every later operation waits
    // for earlier unresolved operations in its lane. Include those edges while
    // checking a proposed coalesce, or explicit dependencies can form a cycle
    // through the implicit record ordering.
    final ordered = graph.values.toList(growable: false);
    for (var laterIndex = 0; laterIndex < ordered.length; laterIndex++) {
      final later = ordered[laterIndex];
      for (var earlierIndex = 0; earlierIndex < laterIndex; earlierIndex++) {
        final earlier = ordered[earlierIndex];
        if (_sameRecord(earlier, later) &&
            earlier.status != OutboxOperationStatus.succeeded) {
          prerequisites[later.id]!.add(earlier.id);
        }
      }
    }

    bool visit(String id) {
      if (visiting.contains(id)) return true;
      if (!visited.add(id)) return false;
      visiting.add(id);
      for (final dependencyId in prerequisites[id]!) {
        if (visit(dependencyId)) return true;
      }
      visiting.remove(id);
      return false;
    }

    for (final id in graph.keys) {
      if (visit(id)) return true;
    }
    return false;
  }

  @override
  Future<OutboxOperation?> getOperation(String operationId) async =>
      _operations[operationId];

  @override
  Future<List<OutboxOperation>> getOperations() async =>
      List.unmodifiable(_operations.values);

  @override
  Future<List<OutboxBlockedOperation>> getBlockedOperations({
    required DateTime now,
  }) async {
    final utcNow = now.toUtc();
    final blocked = <OutboxBlockedOperation>[];
    for (final id in _operations.keys) {
      final operation = _operations[id]!;
      if (!_waitingForExecution(operation, utcNow)) continue;

      final blockers = <String>{};
      final reasons = <OutboxBlockReason>{};
      for (final dependencyId in operation.dependsOn) {
        final dependency = _operations[dependencyId]!;
        if (dependency.status == OutboxOperationStatus.succeeded) continue;
        blockers.add(dependencyId);
        reasons.add(
          dependency.status == OutboxOperationStatus.failed
              ? OutboxBlockReason.dependencyFailed
              : OutboxBlockReason.explicitDependency,
        );
      }

      for (final prior in _operations.values) {
        if (prior.id == operation.id) break;
        if (_sameRecord(prior, operation) &&
            prior.status != OutboxOperationStatus.succeeded) {
          blockers.add(prior.id);
          reasons.add(OutboxBlockReason.earlierOperationForRecord);
        }
      }

      if (blockers.isNotEmpty) {
        blocked.add(
          OutboxBlockedOperation(
            operation: operation,
            blockingOperationIds: blockers,
            reasons: reasons,
          ),
        );
      }
    }
    return List.unmodifiable(blocked);
  }

  bool _waitingForExecution(OutboxOperation operation, DateTime now) {
    if (operation.status == OutboxOperationStatus.pending) return true;
    if (operation.status != OutboxOperationStatus.retryScheduled) return false;
    final nextAttemptAt = operation.nextAttemptAt;
    return nextAttemptAt == null || !now.isBefore(nextAttemptAt);
  }

  @override
  Future<List<OutboxClaim>> claimEligible({
    required String ownerId,
    required DateTime now,
    required Duration leaseDuration,
    int limit = 1,
  }) async {
    if (ownerId.trim().isEmpty) {
      throw ArgumentError.value(ownerId, 'ownerId', 'must not be empty');
    }
    if (leaseDuration <= Duration.zero) {
      throw ArgumentError.value(
        leaseDuration,
        'leaseDuration',
        'must be positive',
      );
    }
    if (limit < 1) {
      throw ArgumentError.value(limit, 'limit', 'must be at least 1');
    }

    final utcNow = now.toUtc();
    final expiry = utcNow.add(leaseDuration);
    final claimed = <OutboxClaim>[];
    final claimedLanes = <String>{};

    // Snapshot keys because operation values are replaced during claiming.
    for (final id in _operations.keys.toList(growable: false)) {
      if (claimed.length >= limit) break;
      final operation = _operations[id]!;
      if (!_claimableAt(operation, utcNow)) continue;
      final lane = _laneKey(operation);
      if (claimedLanes.contains(lane) || !_dependenciesSucceeded(operation)) {
        continue;
      }
      if (_hasUnresolvedEarlierOperation(operation)) continue;

      final previousStatus = operation.status == OutboxOperationStatus.inFlight
          ? operation.nextAttemptAt == null
                ? OutboxOperationStatus.pending
                : OutboxOperationStatus.retryScheduled
          : operation.status;
      final token = '${ownerId.trim()}:${++_nextClaimToken}';
      final claimedOperation = operation.copyWith(
        status: OutboxOperationStatus.inFlight,
        claimOwner: ownerId.trim(),
        claimToken: token,
        claimExpiresAt: expiry,
      );
      _operations[id] = claimedOperation;
      claimed.add(
        OutboxClaim(
          operation: claimedOperation,
          token: token,
          previousStatus: previousStatus,
        ),
      );
      claimedLanes.add(lane);
    }
    return List.unmodifiable(claimed);
  }

  bool _claimableAt(OutboxOperation operation, DateTime now) {
    switch (operation.status) {
      case OutboxOperationStatus.pending:
        return true;
      case OutboxOperationStatus.retryScheduled:
        final nextAttemptAt = operation.nextAttemptAt;
        return nextAttemptAt == null || !now.isBefore(nextAttemptAt);
      case OutboxOperationStatus.inFlight:
        final claimExpiresAt = operation.claimExpiresAt;
        return claimExpiresAt != null && !now.isBefore(claimExpiresAt);
      case OutboxOperationStatus.succeeded:
      case OutboxOperationStatus.failed:
      case OutboxOperationStatus.paused:
      case OutboxOperationStatus.blocked:
        return false;
    }
  }

  bool _dependenciesSucceeded(OutboxOperation operation) =>
      operation.dependsOn.every(
        (dependencyId) =>
            _operations[dependencyId]!.status ==
            OutboxOperationStatus.succeeded,
      );

  bool _hasUnresolvedEarlierOperation(OutboxOperation operation) {
    for (final prior in _operations.values) {
      if (prior.id == operation.id) return false;
      if (_sameRecord(prior, operation) &&
          prior.status != OutboxOperationStatus.succeeded) {
        return true;
      }
    }
    return false;
  }

  bool _sameRecord(OutboxOperation left, OutboxOperation right) =>
      left.collection == right.collection && left.recordId == right.recordId;

  String _laneKey(OutboxOperation operation) =>
      '${operation.collection.length}:${operation.collection}${operation.recordId}';

  @override
  Future<bool> updateClaim(OutboxClaim claim, OutboxOperation operation) async {
    final current = _operations[claim.operation.id];
    if (operation.id != claim.operation.id ||
        current == null ||
        current.status != OutboxOperationStatus.inFlight ||
        current.claimToken != claim.token) {
      return false;
    }
    if (operation.collection != current.collection ||
        operation.recordId != current.recordId ||
        operation.idempotencyKey != current.idempotencyKey ||
        operation.type != current.type ||
        operation.strategy != current.strategy ||
        operation.createdAt != current.createdAt ||
        !_deepEquality.equals(operation.payload, current.payload) ||
        !_deepEquality.equals(operation.dependsOn, current.dependsOn)) {
      throw ArgumentError.value(
        operation,
        'operation',
        'immutable operation data cannot change under a claim',
      );
    }

    final updated = operation.status == OutboxOperationStatus.inFlight
        ? operation.copyWith(
            claimOwner: current.claimOwner,
            claimToken: current.claimToken,
            claimExpiresAt: current.claimExpiresAt,
          )
        : operation.copyWith(
            claimOwner: null,
            claimToken: null,
            claimExpiresAt: null,
          );
    _operations[updated.id] = updated;
    return true;
  }

  @override
  Future<bool> resumeOperation(
    String operationId, {
    required DateTime now,
  }) async {
    final operation = _operations[operationId];
    if (operation == null || operation.status != OutboxOperationStatus.paused) {
      return false;
    }
    _operations[operationId] = operation.copyWith(
      status: OutboxOperationStatus.pending,
      updatedAt: now,
      clearNextAttemptAt: true,
      clearFailure: true,
      claimOwner: null,
      claimToken: null,
      claimExpiresAt: null,
    );
    return true;
  }

  @override
  Future<bool> releaseClaim(OutboxClaim claim) async {
    final current = _operations[claim.operation.id];
    if (current == null ||
        current.status != OutboxOperationStatus.inFlight ||
        current.claimToken != claim.token) {
      return false;
    }
    _operations[current.id] = current.copyWith(
      status: claim.previousStatus,
      claimOwner: null,
      claimToken: null,
      claimExpiresAt: null,
    );
    return true;
  }
}
