import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:offline_relay_core/offline_relay_core.dart';
import 'package:test/test.dart';

void main() {
  group('OutboxRetryPolicy', () {
    test('defaults to 30 seconds', () {
      expect(OutboxRetryPolicy().retryInterval, const Duration(seconds: 30));
    });

    test('rejects values below ten seconds', () {
      for (final interval in [
        Duration.zero,
        const Duration(seconds: -1),
        const Duration(milliseconds: 9999),
      ]) {
        expect(
          () => OutboxRetryPolicy(retryInterval: interval),
          throwsArgumentError,
        );
      }
    });

    test('accepts exactly ten seconds and longer intervals', () {
      for (final interval in [
        const Duration(seconds: 10),
        const Duration(minutes: 2),
      ]) {
        expect(
          OutboxRetryPolicy(retryInterval: interval).retryInterval,
          interval,
        );
      }
    });

    test('a wake-up cannot bypass the retry deadline', () {
      final policy = OutboxRetryPolicy(
        retryInterval: const Duration(seconds: 10),
      );
      final failedAt = DateTime.utc(2026, 12, 3);
      final due = policy.nextAttemptAt(failedAt);
      expect(due, failedAt.add(const Duration(seconds: 10)));
      expect(policy.isEligible(now: failedAt, nextAttemptAt: null), isTrue);
      expect(
        policy.isEligible(
          now: due.subtract(const Duration(milliseconds: 1)),
          nextAttemptAt: due,
        ),
        isFalse,
      );
      expect(policy.isEligible(now: due, nextAttemptAt: due), isTrue);
    });
  });

  group('OutboxCoordinator', () {
    test('coalesces concurrent events without overlapping drains', () async {
      final firstPass = Completer<void>();
      var calls = 0;
      var running = 0;
      var maxRunning = 0;
      final coordinator = OutboxCoordinator(
        drain: (_) async {
          calls++;
          running++;
          if (running > maxRunning) maxRunning = running;
          if (calls == 1) await firstPass.future;
          running--;
        },
        onBackgroundError: (error, _) => fail(error.toString()),
      );
      addTearDown(coordinator.close);

      final first = coordinator.requestDrain();
      final second = coordinator.requestDrain();
      final third = coordinator.requestDrain();

      expect(identical(first, second), isTrue);
      expect(identical(second, third), isTrue);
      expect(calls, 1);
      expect(coordinator.isRunning, isTrue);

      firstPass.complete();
      await Future.wait([first, second, third]);
      expect(calls, 2);
      expect(maxRunning, 1);
      expect(coordinator.isRunning, isFalse);
    });

    test('releases the gate after a drain fails', () async {
      var calls = 0;
      final coordinator = OutboxCoordinator(
        drain: (_) async {
          if (++calls == 1) throw StateError('transport unavailable');
        },
        onBackgroundError: (error, _) => fail(error.toString()),
      );
      addTearDown(coordinator.close);

      await expectLater(coordinator.requestDrain(), throwsStateError);
      expect(coordinator.isRunning, isFalse);
      await coordinator.requestDrain();
      expect(calls, 2);
    });

    test('start reconciles once and repeated start is idempotent', () async {
      var calls = 0;
      final coordinator = OutboxCoordinator(
        drain: (_) async {
          calls++;
        },
        onBackgroundError: (error, _) => fail(error.toString()),
      );
      addTearDown(coordinator.close);

      await coordinator.start();
      await coordinator.start();
      expect(calls, 1);
    });

    test('poll ticks during a drain are skipped', () {
      fakeAsync((async) {
        final release = Completer<void>();
        var calls = 0;
        final coordinator = OutboxCoordinator(
          retryPolicy: OutboxRetryPolicy(
            retryInterval: const Duration(seconds: 10),
          ),
          drain: (_) async {
            calls++;
            if (calls == 1) await release.future;
          },
          onBackgroundError: (error, _) => fail(error.toString()),
        );

        unawaited(coordinator.start());
        async.flushMicrotasks();
        expect(calls, 1);

        async.elapse(const Duration(seconds: 10));
        expect(calls, 1);

        release.complete();
        async.flushMicrotasks();
        expect(calls, 1);

        unawaited(coordinator.close());
        async.flushMicrotasks();
      });
    });

    test(
      'close lets an active drain finish but discards queued wake-ups',
      () async {
        final release = Completer<void>();
        var calls = 0;
        final coordinator = OutboxCoordinator(
          drain: (_) async {
            calls++;
            await release.future;
          },
          onBackgroundError: (error, _) => fail(error.toString()),
        );
        final first = coordinator.requestDrain();
        final second = coordinator.requestDrain();
        final closed = coordinator.close();
        release.complete();
        await Future.wait([first, second, closed]);
        expect(calls, 1);
        await expectLater(coordinator.requestDrain(), throwsStateError);
      },
    );
  });
}
