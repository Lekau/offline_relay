import 'dart:async';

import 'package:offline_relay_core/offline_relay_core.dart';
import 'package:test/test.dart';

final start = DateTime.utc(2026, 12, 4, 10);

void main() {
  test(
    'retry scheduling honors retryAfter and reuses idempotency key',
    () async {
      final store = InMemoryOutboxStore();
      final transport = _ScriptedTransport([
        const RelayTransportRetryableFailure(
          reason: RelayTransportFailureReason.rateLimited,
          message: 'Slow down',
          retryAfter: Duration(minutes: 2),
        ),
        const RelayTransportSuccess(),
      ]);
      var clock = start;
      final processor = _processor(
        store: store,
        transport: transport,
        retryPolicy: OutboxRetryPolicy(
          retryInterval: const Duration(seconds: 10),
          maxRetries: 1,
        ),
        clock: () => clock,
      );
      await store.enqueue(
        _operation(id: 'retry-me', idempotencyKey: 'stable-key'),
      );

      final first = await processor.processAvailable(now: start);
      final scheduled = (await store.getOperation('retry-me'))!;
      expect(first.claimedCount, 1);
      expect(scheduled.status, OutboxOperationStatus.retryScheduled);
      expect(scheduled.attemptCount, 1);
      expect(scheduled.retryableFailureCount, 1);
      expect(scheduled.nextAttemptAt, start.add(const Duration(minutes: 2)));

      final early = await processor.processAvailable(
        now: start.add(
          const Duration(minutes: 2) - const Duration(microseconds: 1),
        ),
      );
      expect(early.claimedCount, 0);
      expect(transport.keys, ['stable-key']);

      clock = scheduled.nextAttemptAt!;
      final second = await processor.processAvailable(now: clock);
      final succeeded = (await store.getOperation('retry-me'))!;
      expect(second.updatedCount, 1);
      expect(succeeded.status, OutboxOperationStatus.succeeded);
      expect(succeeded.attemptCount, 2);
      expect(succeeded.retryableFailureCount, 1);
      expect(transport.keys, ['stable-key', 'stable-key']);
    },
  );

  test(
    'retry budget exhaustion fails while retaining separate counters',
    () async {
      final store = InMemoryOutboxStore();
      final transport = _ScriptedTransport([
        const RelayTransportRetryableFailure(
          reason: RelayTransportFailureReason.serverUnavailable,
          message: 'Service unavailable',
        ),
      ]);
      final processor = _processor(
        store: store,
        transport: transport,
        retryPolicy: OutboxRetryPolicy(maxRetries: 0),
        clock: () => start,
      );
      await store.enqueue(_operation(id: 'exhausted'));

      await processor.processAvailable(now: start);
      final operation = (await store.getOperation('exhausted'))!;
      expect(operation.status, OutboxOperationStatus.failed);
      expect(operation.failureReason, OutboxFailureReason.retryBudgetExhausted);
      expect(operation.attemptCount, 1);
      expect(operation.retryableFailureCount, 1);
      expect(operation.nextAttemptAt, isNull);
    },
  );

  test('permanent failure is exposed and blocks dependent work', () async {
    final store = InMemoryOutboxStore();
    final transport = _ScriptedTransport([
      const RelayTransportPermanentFailure(
        reason: RelayTransportFailureReason.invalidRequest,
        message: 'Invalid record',
      ),
      const RelayTransportSuccess(),
    ]);
    final processor = _processor(
      store: store,
      transport: transport,
      clock: () => start,
    );
    await store.enqueue(_operation(id: 'create-parent', recordId: 'parent'));
    await store.enqueue(
      _operation(
        id: 'update-child',
        recordId: 'child',
        dependsOn: {'create-parent'},
      ),
    );
    await store.enqueue(_operation(id: 'independent', recordId: 'independent'));

    final report = await processor.processAvailable(now: start, limit: 3);
    expect(report.claimedCount, 2);
    expect(report.updatedCount, 2);
    expect(report.outcomes.keys, {'create-parent', 'independent'});
    expect(report.blockedOperations.single.operation.id, 'update-child');
    expect(report.blockedOperations.single.reasons, {
      OutboxBlockReason.dependencyFailed,
    });
    final failed = (await store.getOperation('create-parent'))!;
    expect(failed.status, OutboxOperationStatus.failed);
    expect(failed.failureReason, OutboxFailureReason.permanentTransportFailure);
    expect(
      (await store.getOperation('independent'))!.status,
      OutboxOperationStatus.succeeded,
    );
  });

  test('claims each operation just before its serial transport call', () async {
    final store = InMemoryOutboxStore();
    var clock = start;
    OutboxOperationStatus? secondStatusDuringFirstRequest;
    DateTime? secondClaimExpiry;
    final transport = _CallbackTransport((operation) async {
      if (operation.id == 'first') {
        secondStatusDuringFirstRequest = (await store.getOperation('second'))!
            .status;
        // Model a first request that takes longer than the claim lease.
        clock = clock.add(const Duration(seconds: 20));
      } else {
        secondClaimExpiry = operation.claimExpiresAt;
      }
      return const RelayTransportSuccess();
    });
    final processor = _processor(
      store: store,
      transport: transport,
      lease: const Duration(seconds: 10),
      clock: () => clock,
    );
    await store.enqueue(_operation(id: 'first', recordId: 'first-record'));
    await store.enqueue(_operation(id: 'second', recordId: 'second-record'));

    final report = await processor.processAvailable(limit: 2);

    expect(secondStatusDuringFirstRequest, OutboxOperationStatus.pending);
    expect(secondClaimExpiry, clock.add(const Duration(seconds: 10)));
    expect(report.claimedCount, 2);
    expect(report.updatedCount, 2);
  });

  test('authentication pauses work until the application resumes it', () async {
    final store = InMemoryOutboxStore();
    final transport = _ScriptedTransport([
      const RelayTransportAuthenticationRequired(message: 'Sign in'),
      const RelayTransportSuccess(),
    ]);
    final processor = _processor(
      store: store,
      transport: transport,
      clock: () => start,
    );
    await store.enqueue(_operation(id: 'auth-needed'));

    await processor.processAvailable(now: start);
    final paused = (await store.getOperation('auth-needed'))!;
    expect(paused.status, OutboxOperationStatus.paused);
    expect(paused.failureReason, OutboxFailureReason.authenticationRequired);
    expect((await processor.processAvailable(now: start)).claimedCount, 0);

    expect(
      await store.resumeOperation(
        'auth-needed',
        now: start.add(const Duration(minutes: 1)),
      ),
      isTrue,
    );
    final resumed = (await store.getOperation('auth-needed'))!;
    expect(resumed.status, OutboxOperationStatus.pending);
    expect(resumed.failureReason, isNull);
    await processor.processAvailable(
      now: start.add(const Duration(minutes: 1)),
    );
    expect(
      (await store.getOperation('auth-needed'))!.status,
      OutboxOperationStatus.succeeded,
    );
  });

  test(
    'conflicts pause work and expose the remote record for resolution',
    () async {
      final store = InMemoryOutboxStore();
      final remoteRecord = RelayRecords(
        id: 'record-1',
        collection: 'records',
        data: const {'value': 'server'},
        updatedAt: start,
      );
      final transport = _ScriptedTransport([
        RelayTransportConflict(
          remoteRecord: remoteRecord,
          message: 'Remote version changed',
        ),
      ]);
      final processor = _processor(
        store: store,
        transport: transport,
        clock: () => start,
      );
      await store.enqueue(_operation(id: 'conflicted'));

      final report = await processor.processAvailable(now: start);
      final operation = (await store.getOperation('conflicted'))!;
      final outcome = report.outcomes['conflicted'] as RelayTransportConflict;

      expect(operation.status, OutboxOperationStatus.paused);
      expect(operation.failureReason, OutboxFailureReason.conflict);
      expect(outcome.remoteRecord, same(remoteRecord));
      expect(outcome.message, 'Remote version changed');
    },
  );

  test('lease recovery repeats an ambiguous send with the same key', () async {
    final store = InMemoryOutboxStore();
    final transport = _IdempotentTransport();
    var clock = start;
    final processor = _processor(
      store: store,
      transport: transport,
      lease: const Duration(seconds: 5),
      clock: () => clock,
    );
    await store.enqueue(
      _operation(id: 'ambiguous-send', idempotencyKey: 'idempotency-42'),
    );

    final firstRun = processor.processAvailable(now: start);
    await transport.firstRequestStarted.future;
    clock = start.add(const Duration(seconds: 5));
    final recoveredRun = await processor.processAvailable(now: clock);

    transport.releaseFirstRequest.complete();
    final staleRun = await firstRun;
    final finalOperation = (await store.getOperation('ambiguous-send'))!;

    expect(recoveredRun.updatedCount, 1);
    expect(staleRun.staleClaimOperationIds, ['ambiguous-send']);
    expect(transport.requestCount, 2);
    expect(transport.keys, ['idempotency-42', 'idempotency-42']);
    expect(transport.appliedKeys, {'idempotency-42'});
    expect(transport.effectCount, 1);
    expect(finalOperation.status, OutboxOperationStatus.succeeded);
    expect(finalOperation.attemptCount, 2);
    expect(finalOperation.idempotencyKey, 'idempotency-42');
  });

  test(
    'a thrown transport error is treated as an ambiguous retryable outcome',
    () async {
      final store = InMemoryOutboxStore();
      final transport = _ScriptedTransport(
        [],
        throwNext: StateError('lost response'),
      );
      final processor = _processor(
        store: store,
        transport: transport,
        retryPolicy: OutboxRetryPolicy(
          retryInterval: const Duration(seconds: 10),
        ),
        clock: () => start,
      );
      await store.enqueue(_operation(id: 'lost-response'));

      await processor.processAvailable(now: start);
      final operation = (await store.getOperation('lost-response'))!;
      expect(operation.status, OutboxOperationStatus.retryScheduled);
      expect(
        operation.failureReason,
        OutboxFailureReason.retryableTransportFailure,
      );
      expect(operation.failureMessage, contains('lost response'));
      expect(operation.retryableFailureCount, 1);
    },
  );
}

OutboxProcessor _processor({
  required InMemoryOutboxStore store,
  required RelayTransport transport,
  OutboxRetryPolicy? retryPolicy,
  Duration lease = const Duration(minutes: 1),
  required DateTime Function() clock,
}) => OutboxProcessor(
  store: store,
  transport: transport,
  ownerId: 'test-worker',
  claimLeaseDuration: lease,
  retryPolicy: retryPolicy,
  clock: clock,
);

OutboxOperation _operation({
  required String id,
  String recordId = 'record-1',
  String? idempotencyKey,
  Set<String> dependsOn = const {},
}) => OutboxOperation(
  id: id,
  idempotencyKey: idempotencyKey,
  collection: 'records',
  recordId: recordId,
  type: 'update',
  payload: const {'value': 1},
  dependsOn: dependsOn,
  createdAt: start,
);

final class _ScriptedTransport implements RelayTransport {
  _ScriptedTransport(this._responses, {this.throwNext});

  final List<RelayTransportResult> _responses;
  final Object? throwNext;
  final List<String> keys = [];

  @override
  Future<RelayTransportResult> execute(OutboxOperation operation) async {
    keys.add(operation.idempotencyKey);
    if (throwNext != null) throw throwNext!;
    return _responses.removeAt(0);
  }
}

final class _IdempotentTransport implements RelayTransport {
  final firstRequestStarted = Completer<void>();
  final releaseFirstRequest = Completer<void>();
  final List<String> keys = [];
  final Set<String> appliedKeys = {};
  int requestCount = 0;
  int effectCount = 0;

  @override
  Future<RelayTransportResult> execute(OutboxOperation operation) async {
    requestCount++;
    keys.add(operation.idempotencyKey);
    if (appliedKeys.add(operation.idempotencyKey)) effectCount++;
    if (requestCount == 1) {
      firstRequestStarted.complete();
      await releaseFirstRequest.future;
    }
    return const RelayTransportSuccess();
  }
}

final class _CallbackTransport implements RelayTransport {
  _CallbackTransport(this.onExecute);

  final Future<RelayTransportResult> Function(OutboxOperation) onExecute;

  @override
  Future<RelayTransportResult> execute(OutboxOperation operation) =>
      onExecute(operation);
}
