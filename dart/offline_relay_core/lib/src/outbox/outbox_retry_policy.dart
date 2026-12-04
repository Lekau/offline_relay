/// Calculates a local delay after a retryable transport failure.
///
/// [failureCount] starts at 1 for the first retryable failure.
abstract interface class BackoffStrategy {
  Duration calculateDelay({
    required int failureCount,
    required Duration baseInterval,
  });
}

/// Uses the configured interval for every retry.
final class FixedBackoffStrategy implements BackoffStrategy {
  const FixedBackoffStrategy();

  @override
  Duration calculateDelay({
    required int failureCount,
    required Duration baseInterval,
  }) => baseInterval;
}

/// Doubles the base interval after each retryable failure.
final class ExponentialBackoffStrategy implements BackoffStrategy {
  const ExponentialBackoffStrategy();

  @override
  Duration calculateDelay({
    required int failureCount,
    required Duration baseInterval,
  }) {
    if (failureCount < 1) {
      throw ArgumentError.value(
        failureCount,
        'failureCount',
        'must be at least 1',
      );
    }
    var micros = baseInterval.inMicroseconds;
    if (micros < 0) {
      throw ArgumentError.value(
        baseInterval,
        'baseInterval',
        'must not be negative',
      );
    }
    if (micros == 0) return baseInterval;
    for (var i = 1; i < failureCount && micros < 0x7fffffffffffffff; i++) {
      micros = micros > 0x3fffffffffffffff ? 0x7fffffffffffffff : micros * 2;
    }
    return Duration(microseconds: micros);
  }
}

/// Configures retry timing and retry-budget behavior for an outbox.
///
/// [maxRetries] counts retries after the initial attempt. A null value allows
/// retries without a count limit. [retryableFailureCount] is kept separately
/// from an operation's total transport [attemptCount].
final class OutboxRetryPolicy {
  static const minimumRetryInterval = Duration(seconds: 10);
  static const defaultRetryInterval = Duration(seconds: 30);
  static const defaultMaximumRetryInterval = Duration(minutes: 15);

  OutboxRetryPolicy({
    this.retryInterval = defaultRetryInterval,
    this.maxRetries,
    this.backoffStrategy = const FixedBackoffStrategy(),
    this.maxRetryInterval = defaultMaximumRetryInterval,
  }) {
    if (retryInterval < minimumRetryInterval) {
      throw ArgumentError.value(
        retryInterval,
        'retryInterval',
        'must be at least 10 seconds',
      );
    }
    if (maxRetryInterval < minimumRetryInterval) {
      throw ArgumentError.value(
        maxRetryInterval,
        'maxRetryInterval',
        'must be at least 10 seconds',
      );
    }
    if (maxRetryInterval < retryInterval) {
      throw ArgumentError.value(
        maxRetryInterval,
        'maxRetryInterval',
        'must not be shorter than retryInterval',
      );
    }
    if (maxRetries != null && maxRetries! < 0) {
      throw ArgumentError.value(
        maxRetries,
        'maxRetries',
        'must not be negative',
      );
    }
  }

  final Duration retryInterval;
  final int? maxRetries;
  final BackoffStrategy backoffStrategy;
  final Duration maxRetryInterval;

  /// Whether another retry is allowed after the given retryable failure.
  ///
  /// A budget of 0 disables retries; a budget of 3 allows three retries after
  /// the initial request.
  bool canRetry({required int retryableFailureCount}) {
    if (retryableFailureCount < 1) {
      throw ArgumentError.value(
        retryableFailureCount,
        'retryableFailureCount',
        'must be at least 1',
      );
    }
    return maxRetries == null || retryableFailureCount <= maxRetries!;
  }

  /// Whether the retry budget has been consumed by the observed failures.
  bool isRetryBudgetExhausted({required int retryableFailureCount}) =>
      !canRetry(retryableFailureCount: retryableFailureCount);

  /// Calculates a delay, applying Relay's local limits before server guidance.
  ///
  /// The local backoff is clamped to 10 seconds through [maxRetryInterval]. A
  /// larger server-provided [retryAfter] is honored beyond the local maximum.
  Duration retryDelay({
    required int retryableFailureCount,
    Duration? retryAfter,
  }) {
    if (retryableFailureCount < 1) {
      throw ArgumentError.value(
        retryableFailureCount,
        'retryableFailureCount',
        'must be at least 1',
      );
    }
    if (retryAfter != null && retryAfter.isNegative) {
      throw ArgumentError.value(
        retryAfter,
        'retryAfter',
        'must not be negative',
      );
    }
    final calculated = backoffStrategy.calculateDelay(
      failureCount: retryableFailureCount,
      baseInterval: retryInterval,
    );
    final localDelay = calculated < minimumRetryInterval
        ? minimumRetryInterval
        : calculated > maxRetryInterval
        ? maxRetryInterval
        : calculated;
    return retryAfter != null && retryAfter > localDelay
        ? retryAfter
        : localDelay;
  }

  /// Calculate the next eligible attempt after a failed attempt completes.
  DateTime nextAttemptAt(
    DateTime failedAt, {
    int retryableFailureCount = 1,
    Duration? retryAfter,
  }) => failedAt.toUtc().add(
    retryDelay(
      retryableFailureCount: retryableFailureCount,
      retryAfter: retryAfter,
    ),
  );

  /// A new operation has no retry deadline. A failed operation is eligible
  /// only at or after its persisted deadline, regardless of wake-up source.
  bool isEligible({required DateTime now, required DateTime? nextAttemptAt}) =>
      nextAttemptAt == null || !now.isBefore(nextAttemptAt);
}
