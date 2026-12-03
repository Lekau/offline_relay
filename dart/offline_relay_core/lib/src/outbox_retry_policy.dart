/// Defines the minimum delay between attempts of a failed outbox operation.
final class OutboxRetryPolicy {
  static const minimumRetryInterval = Duration(seconds: 10);
  static const defaultRetryInterval = Duration(seconds: 30);

  OutboxRetryPolicy({
    this.retryInterval = defaultRetryInterval,
  }) {
    if (retryInterval < minimumRetryInterval) {
      throw ArgumentError.value(
        retryInterval,
        'retryInterval',
        'must be at least 10 seconds',
      );
    }
  }

  final Duration retryInterval;

  /// Calculate the next eligible attempt after a failed attempt completes.
  DateTime nextAttemptAt(DateTime failedAt) =>
      failedAt.toUtc().add(retryInterval);

  /// A new operation has no retry deadline. A failed operation is eligible
  /// only at or after its persisted deadline, regardless of wake-up source.
  bool isEligible({
    required DateTime now,
    required DateTime? nextAttemptAt,
  }) => nextAttemptAt == null || !now.isBefore(nextAttemptAt);
}
