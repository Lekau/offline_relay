import 'outbox_strategy.dart';

/// Current execution lifecycle for an outbox operation.
enum OutboxOperationStatus {
  pending,
  inFlight,
  retryScheduled,
  succeeded,
  failed,
  blocked,
}

/// Why the most recent operation attempt did not succeed.
enum OutboxFailureReason {
  retryableTransportFailure,
  permanentTransportFailure,
  authenticationRequired,
  conflict,
  retryBudgetExhausted,
  unknown,
}

const _unset = Object();

/// Immutable description and lifecycle state for one queued operation.
///
/// Standard nested maps, lists and sets in [payload] are copied and made
/// unmodifiable. Other values are retained as-is and should themselves be
/// immutable. [attemptCount] counts all transport attempts, while
/// [retryableFailureCount] counts only retryable outcomes.
final class OutboxOperation {
  factory OutboxOperation({
    required String id,
    required String collection,
    required String recordId,
    required String type,
    required Map<String, Object?> payload,
    OutboxStrategy? strategy,
    OutboxConfiguration? configuration,
    DateTime? createdAt,
    DateTime? updatedAt,
    OutboxOperationStatus status = OutboxOperationStatus.pending,
    int attemptCount = 0,
    int retryableFailureCount = 0,
    DateTime? nextAttemptAt,
    OutboxFailureReason? failureReason,
    String? failureMessage,
  }) {
    _requireText(id, 'id');
    _requireText(collection, 'collection');
    _requireText(recordId, 'recordId');
    _requireText(type, 'type');
    if (attemptCount < 0) {
      throw RangeError.value(
        attemptCount,
        'attemptCount',
        'must not be negative',
      );
    }
    if (retryableFailureCount < 0) {
      throw RangeError.value(
        retryableFailureCount,
        'retryableFailureCount',
        'must not be negative',
      );
    }
    final created = (createdAt ?? DateTime.now()).toUtc();
    return OutboxOperation._(
      id: id,
      collection: collection,
      recordId: recordId,
      type: type,
      payload: _freezeMap(payload),
      strategy: (configuration ?? OutboxConfiguration()).resolveStrategy(
        collection: collection,
        operationOverride: strategy,
      ),
      createdAt: created,
      updatedAt: (updatedAt ?? created).toUtc(),
      status: status,
      attemptCount: attemptCount,
      retryableFailureCount: retryableFailureCount,
      nextAttemptAt: nextAttemptAt?.toUtc(),
      failureReason: failureReason,
      failureMessage: failureMessage,
    );
  }

  const OutboxOperation._({
    required this.id,
    required this.collection,
    required this.recordId,
    required this.type,
    required this.payload,
    required this.strategy,
    required this.createdAt,
    required this.updatedAt,
    required this.status,
    required this.attemptCount,
    required this.retryableFailureCount,
    required this.nextAttemptAt,
    required this.failureReason,
    required this.failureMessage,
  });

  final String id;
  final String collection;
  final String recordId;

  /// Transport-independent operation name, such as `create` or `awardPunch`.
  final String type;

  final Map<String, Object?> payload;

  /// Strategy resolved at creation time from operation, collection, and SDK
  /// defaults in that order.
  final OutboxStrategy strategy;

  final DateTime createdAt;
  final DateTime updatedAt;
  final OutboxOperationStatus status;
  final int attemptCount;
  final int retryableFailureCount;
  final DateTime? nextAttemptAt;
  final OutboxFailureReason? failureReason;
  final String? failureMessage;

  /// Creates a validated copy, optionally clearing nullable lifecycle fields.
  OutboxOperation copyWith({
    String? id,
    String? collection,
    String? recordId,
    String? type,
    Map<String, Object?>? payload,
    OutboxStrategy? strategy,
    DateTime? createdAt,
    DateTime? updatedAt,
    OutboxOperationStatus? status,
    int? attemptCount,
    int? retryableFailureCount,
    Object? nextAttemptAt = _unset,
    Object? failureReason = _unset,
    Object? failureMessage = _unset,
    bool clearNextAttemptAt = false,
    bool clearFailure = false,
  }) {
    final next = clearNextAttemptAt
        ? null
        : identical(nextAttemptAt, _unset)
        ? this.nextAttemptAt
        : nextAttemptAt as DateTime?;
    final reason = clearFailure
        ? null
        : identical(failureReason, _unset)
        ? this.failureReason
        : failureReason as OutboxFailureReason?;
    final message = clearFailure
        ? null
        : identical(failureMessage, _unset)
        ? this.failureMessage
        : failureMessage as String?;
    return OutboxOperation(
      id: id ?? this.id,
      collection: collection ?? this.collection,
      recordId: recordId ?? this.recordId,
      type: type ?? this.type,
      payload: payload ?? this.payload,
      strategy: strategy ?? this.strategy,
      createdAt: createdAt ?? this.createdAt,
      updatedAt: updatedAt ?? this.updatedAt,
      status: status ?? this.status,
      attemptCount: attemptCount ?? this.attemptCount,
      retryableFailureCount:
          retryableFailureCount ?? this.retryableFailureCount,
      nextAttemptAt: next,
      failureReason: reason,
      failureMessage: message,
    );
  }
}

void _requireText(String value, String name) {
  if (value.trim().isEmpty) {
    throw ArgumentError.value(value, name, 'must not be empty');
  }
}

Map<String, Object?> _freezeMap(Map<String, Object?> source) =>
    Map<String, Object?>.unmodifiable(
      source.map((key, value) => MapEntry(key, _freeze(value))),
    );

Object? _freeze(Object? value) => switch (value) {
  Map<String, Object?>() => _freezeMap(value),
  Map() => Map<Object?, Object?>.unmodifiable(
    value.map((key, nested) => MapEntry(key, _freeze(nested))),
  ),
  List() => List<Object?>.unmodifiable(value.map(_freeze)),
  Set() => Set<Object?>.unmodifiable(value.map(_freeze)),
  _ => value,
};
