import 'dart:async';

import 'outbox_retry_policy.dart';

/// Performs one pass over eligible operations. Implementations must persist
/// retry deadlines and respect them for every wake-up source.
typedef OutboxDrain = Future<void> Function(OutboxRetryPolicy retryPolicy);

/// Coordinates event-driven wake-ups and periodic outbox reconciliation.
///
/// One instance owns one drain at a time in a single Dart isolate. This does
/// not replace durable operation claims across processes or isolates.
final class OutboxCoordinator {
  OutboxCoordinator({
    required OutboxDrain drain,
    required void Function(Object, StackTrace) onBackgroundError,
    OutboxRetryPolicy? retryPolicy,
  }) : _drain = drain,
       _onBackgroundError = onBackgroundError,
       retryPolicy = retryPolicy ?? OutboxRetryPolicy();

  final OutboxRetryPolicy retryPolicy;
  final OutboxDrain _drain;
  final void Function(Object, StackTrace) _onBackgroundError;
  Timer? _timer;
  Completer<void>? _active;
  bool _pending = false;
  bool _closed = false;

  bool get isRunning => _active != null;

  /// Starts polling and performs startup reconciliation. Repeated starts
  /// do not create additional timers.
  Future<void> start() {
    if (_closed) return Future.error(StateError('Outbox coordinator closed'));
    if (_timer != null) return _active?.future ?? Future<void>.value();
    _timer = Timer.periodic(retryPolicy.retryInterval, (_) {
      // Polls during an active pass are redundant. Explicit events, unlike
      // polls, can signal newly persisted work and must be remembered.
      if (isRunning || _closed) return;
      unawaited(
        requestDrain().then<void>(
          (_) {},
          onError: _onBackgroundError,
        ),
      );
    });
    return requestDrain();
  }

  /// Wake the engine after enqueue, connectivity restoration or app resume.
  /// Concurrent callers share one future; events arriving during a pass
  /// coalesce into a follow-up pass, never a parallel drain.
  Future<void> requestDrain() {
    if (_closed) return Future.error(StateError('Outbox coordinator closed'));
    final current = _active;
    if (current != null) {
      _pending = true;
      return current.future;
    }

    final completion = Completer<void>();
    // Acquire the gate synchronously, before invoking any asynchronous work.
    _active = completion;
    unawaited(_run(completion));
    return completion.future;
  }

  Future<void> _run(Completer<void> completion) async {
    Object? firstError;
    StackTrace? firstStackTrace;
    do {
      _pending = false;
      try {
        await _drain(retryPolicy);
      } catch (error, stackTrace) {
        firstError ??= error;
        firstStackTrace ??= stackTrace;
      }
    } while (_pending && !_closed);

    // No await between checking pending work and releasing the gate.
    _pending = false;
    _active = null;
    if (firstError == null) {
      completion.complete();
    } else {
      completion.completeError(firstError, firstStackTrace);
    }
  }

  /// Cancels polling and lets the current pass finish. No new pass is
  /// started after close. Do not await close from inside the drain callback.
  Future<void> close() {
    _closed = true;
    _pending = false;
    _timer?.cancel();
    _timer = null;
    return _active?.future ?? Future<void>.value();
  }
}
