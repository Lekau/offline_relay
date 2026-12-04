import 'package:offline_relay_core/offline_relay_core.dart';
import 'package:test/test.dart';

void main() {
  group('OutboxRetryPolicy', () {
    test('fixed backoff preserves the configured interval', () {
      final policy = OutboxRetryPolicy(
        retryInterval: const Duration(seconds: 20),
      );

      expect(
        policy.retryDelay(retryableFailureCount: 1),
        const Duration(seconds: 20),
      );
      expect(
        policy.retryDelay(retryableFailureCount: 8),
        const Duration(seconds: 20),
      );
    });

    test('exponential backoff doubles and caps local delay', () {
      final policy = OutboxRetryPolicy(
        retryInterval: const Duration(seconds: 30),
        backoffStrategy: const ExponentialBackoffStrategy(),
        maxRetryInterval: const Duration(minutes: 2),
      );

      expect(
        policy.retryDelay(retryableFailureCount: 1),
        const Duration(seconds: 30),
      );
      expect(
        policy.retryDelay(retryableFailureCount: 2),
        const Duration(seconds: 60),
      );
      expect(
        policy.retryDelay(retryableFailureCount: 3),
        const Duration(minutes: 2),
      );
      expect(
        policy.retryDelay(retryableFailureCount: 5),
        const Duration(minutes: 2),
      );
    });

    test(
      'custom backoff runs through Relay minimum and maximum safeguards',
      () {
        final fastPolicy = OutboxRetryPolicy(
          backoffStrategy: const _CustomBackoff(Duration(seconds: 1)),
        );
        final slowPolicy = OutboxRetryPolicy(
          backoffStrategy: const _CustomBackoff(Duration(hours: 1)),
        );

        expect(
          fastPolicy.retryDelay(retryableFailureCount: 1),
          OutboxRetryPolicy.minimumRetryInterval,
        );
        expect(
          slowPolicy.retryDelay(retryableFailureCount: 1),
          OutboxRetryPolicy.defaultMaximumRetryInterval,
        );
      },
    );

    test('server retryAfter can raise delay above local maximum', () {
      final policy = OutboxRetryPolicy(
        backoffStrategy: const ExponentialBackoffStrategy(),
      );
      const serverDelay = Duration(hours: 2);

      expect(
        policy.retryDelay(retryableFailureCount: 8, retryAfter: serverDelay),
        serverDelay,
      );
      expect(
        OutboxRetryPolicy(retryInterval: const Duration(seconds: 10))
            .retryDelay(
              retryableFailureCount: 1,
              retryAfter: const Duration(seconds: 5),
            ),
        OutboxRetryPolicy.minimumRetryInterval,
      );
    });

    test('retry budget counts retries after the initial attempt', () {
      final noRetries = OutboxRetryPolicy(maxRetries: 0);
      expect(noRetries.canRetry(retryableFailureCount: 1), isFalse);
      expect(
        noRetries.isRetryBudgetExhausted(retryableFailureCount: 1),
        isTrue,
      );

      final threeRetries = OutboxRetryPolicy(maxRetries: 3);
      expect(threeRetries.canRetry(retryableFailureCount: 1), isTrue);
      expect(threeRetries.canRetry(retryableFailureCount: 3), isTrue);
      expect(threeRetries.canRetry(retryableFailureCount: 4), isFalse);
      expect(OutboxRetryPolicy().canRetry(retryableFailureCount: 1000), isTrue);
    });

    test('computes UTC deadlines and preserves eligibility semantics', () {
      final policy = OutboxRetryPolicy(
        retryInterval: const Duration(seconds: 10),
      );
      final failedAt = DateTime(2026, 12, 4, 10);
      final due = policy.nextAttemptAt(failedAt);

      expect(due.isUtc, isTrue);
      expect(due, failedAt.toUtc().add(const Duration(seconds: 10)));
      expect(
        policy.isEligible(
          now: due.subtract(const Duration(milliseconds: 1)),
          nextAttemptAt: due,
        ),
        isFalse,
      );
      expect(policy.isEligible(now: due, nextAttemptAt: due), isTrue);
    });

    test('rejects invalid retry configuration and retryAfter values', () {
      expect(
        () => OutboxRetryPolicy(retryInterval: const Duration(seconds: 9)),
        throwsArgumentError,
      );
      expect(() => OutboxRetryPolicy(maxRetries: -1), throwsArgumentError);
      expect(
        () => OutboxRetryPolicy(maxRetryInterval: const Duration(seconds: 9)),
        throwsArgumentError,
      );
      expect(
        () => OutboxRetryPolicy(
          retryInterval: const Duration(minutes: 20),
          maxRetryInterval: const Duration(minutes: 15),
        ),
        throwsArgumentError,
      );
      expect(
        () => OutboxRetryPolicy().retryDelay(
          retryableFailureCount: 1,
          retryAfter: const Duration(seconds: -1),
        ),
        throwsArgumentError,
      );
    });
  });
}

final class _CustomBackoff implements BackoffStrategy {
  const _CustomBackoff(this.delay);

  final Duration delay;

  @override
  Duration calculateDelay({
    required int failureCount,
    required Duration baseInterval,
  }) => delay;
}
