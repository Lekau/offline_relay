import 'package:offline_relay_core/offline_relay_core.dart';
import 'package:test/test.dart';

void main() {
  final now = DateTime.utc(2026, 12, 4, 10);

  group('InMemoryOutboxStore.enqueue', () {
    test('append is the default and preserves every operation', () async {
      final store = InMemoryOutboxStore();
      final first = await store.enqueue(_operation(id: 'first'));
      final second = await store.enqueue(_operation(id: 'second'));

      expect(first.disposition, OutboxEnqueueDisposition.inserted);
      expect(second.disposition, OutboxEnqueueDisposition.inserted);
      expect((await store.getOperations()).map((operation) => operation.id), [
        'first',
        'second',
      ]);
    });

    test(
      'coalesces the latest eligible operation and retains its stable ID',
      () async {
        final store = InMemoryOutboxStore();
        final configuration = _coalesceProfiles;
        final original = await store.enqueue(
          _operation(
            id: 'original',
            payload: const {'name': 'Ada'},
            configuration: configuration,
            createdAt: now,
          ),
        );
        final coalesced = await store.enqueue(
          _operation(
            id: 'new-id',
            type: 'replace',
            payload: const {'name': 'Augusta'},
            configuration: configuration,
            createdAt: now.add(const Duration(seconds: 1)),
          ),
        );

        expect(original.disposition, OutboxEnqueueDisposition.inserted);
        expect(coalesced.disposition, OutboxEnqueueDisposition.coalesced);
        expect(coalesced.operation.id, 'original');
        expect(coalesced.operation.type, 'replace');
        expect(coalesced.operation.payload, {'name': 'Augusta'});
        expect(coalesced.operation.createdAt, now);
        expect(
          coalesced.operation.updatedAt,
          now.add(const Duration(seconds: 1)),
        );
        expect((await store.getOperations()).length, 1);
      },
    );

    test('does not coalesce across an intervening append operation', () async {
      final store = InMemoryOutboxStore();
      await store.enqueue(
        _operation(id: 'snapshot-1', configuration: _coalesceProfiles),
      );
      await store.enqueue(
        _operation(id: 'event', strategy: OutboxStrategy.append),
      );
      final latest = await store.enqueue(
        _operation(id: 'snapshot-2', configuration: _coalesceProfiles),
      );

      expect(latest.disposition, OutboxEnqueueDisposition.inserted);
      expect((await store.getOperations()).map((operation) => operation.id), [
        'snapshot-1',
        'event',
        'snapshot-2',
      ]);
    });

    test(
      'coalescing that would create a dependency cycle becomes an insert',
      () async {
        final store = InMemoryOutboxStore();
        await store.enqueue(
          _operation(id: 'snapshot', configuration: _coalesceProfiles),
        );
        await store.enqueue(
          _operation(
            id: 'dependent',
            recordId: 'other',
            dependsOn: {'snapshot'},
          ),
        );

        final result = await store.enqueue(
          _operation(
            id: 'next-snapshot',
            configuration: _coalesceProfiles,
            dependsOn: {'dependent'},
          ),
        );

        expect(result.disposition, OutboxEnqueueDisposition.inserted);
        expect((await store.getOperations()).map((operation) => operation.id), [
          'snapshot',
          'dependent',
          'next-snapshot',
        ]);
      },
    );

    test(
      'does not coalesce an operation into a dependency of itself',
      () async {
        final store = InMemoryOutboxStore();
        await store.enqueue(
          _operation(id: 'first', configuration: _coalesceProfiles),
        );

        final result = await store.enqueue(
          _operation(
            id: 'second',
            configuration: _coalesceProfiles,
            dependsOn: {'first'},
          ),
        );

        expect(result.disposition, OutboxEnqueueDisposition.inserted);
        expect(result.operation.id, 'second');
        expect(result.operation.dependsOn, {'first'});
        expect((await store.getOperations()).map((operation) => operation.id), [
          'first',
          'second',
        ]);
      },
    );

    test('cycle detection includes implicit same-record ordering', () async {
      final store = InMemoryOutboxStore();
      await store.enqueue(
        _operation(id: 'a', recordId: 'a', configuration: _coalesceProfiles),
      );
      await store.enqueue(
        _operation(id: 'b1', recordId: 'b', dependsOn: {'a'}),
      );
      await store.enqueue(_operation(id: 'b2', recordId: 'b'));

      final result = await store.enqueue(
        _operation(
          id: 'a2',
          recordId: 'a',
          configuration: _coalesceProfiles,
          dependsOn: {'b2'},
        ),
      );

      expect(result.disposition, OutboxEnqueueDisposition.inserted);
      expect(result.operation.id, 'a2');
      expect((await store.getOperations()).map((operation) => operation.id), [
        'a',
        'b1',
        'b2',
        'a2',
      ]);
    });

    test(
      'rejects missing dependencies and duplicate IDs without mutation',
      () async {
        final store = InMemoryOutboxStore();
        await expectLater(
          store.enqueue(_operation(id: 'child', dependsOn: {'missing'})),
          throwsArgumentError,
        );
        await store.enqueue(_operation(id: 'first'));
        await expectLater(
          store.enqueue(_operation(id: 'first', recordId: 'different')),
          throwsStateError,
        );
        expect((await store.getOperations()).map((operation) => operation.id), [
          'first',
        ]);
      },
    );
  });

  group('InMemoryOutboxStore claims', () {
    test('claims only the head of each record lane in enqueue order', () async {
      final store = InMemoryOutboxStore();
      await store.enqueue(_operation(id: 'record-a-1', recordId: 'a'));
      await store.enqueue(_operation(id: 'record-a-2', recordId: 'a'));
      await store.enqueue(_operation(id: 'record-b-1', recordId: 'b'));

      final claims = await store.claimEligible(
        ownerId: 'worker-1',
        now: now,
        leaseDuration: const Duration(minutes: 1),
        limit: 3,
      );

      expect(claims.map((claim) => claim.operation.id), [
        'record-a-1',
        'record-b-1',
      ]);
      expect(
        claims.every(
          (claim) => claim.operation.status == OutboxOperationStatus.inFlight,
        ),
        isTrue,
      );
      expect(
        claims.first.operation.claimExpiresAt,
        now.add(const Duration(minutes: 1)),
      );
    });

    test(
      'same-record successor becomes claimable after predecessor succeeds',
      () async {
        final store = InMemoryOutboxStore();
        await store.enqueue(_operation(id: 'first'));
        await store.enqueue(_operation(id: 'second'));
        final firstClaim = (await store.claimEligible(
          ownerId: 'worker',
          now: now,
          leaseDuration: const Duration(minutes: 1),
        )).single;

        expect(
          await store.updateClaim(
            firstClaim,
            firstClaim.operation.copyWith(
              status: OutboxOperationStatus.succeeded,
              attemptCount: 1,
            ),
          ),
          isTrue,
        );
        final next = await store.claimEligible(
          ownerId: 'worker',
          now: now,
          leaseDuration: const Duration(minutes: 1),
        );
        expect(next.map((claim) => claim.operation.id), ['second']);
      },
    );

    test(
      'explicit dependencies wait for success and failed dependencies show',
      () async {
        final store = InMemoryOutboxStore();
        await store.enqueue(_operation(id: 'parent', recordId: 'parent'));
        await store.enqueue(
          _operation(id: 'child', recordId: 'child', dependsOn: {'parent'}),
        );
        await store.enqueue(_operation(id: 'independent', recordId: 'other'));

        final claims = await store.claimEligible(
          ownerId: 'worker',
          now: now,
          leaseDuration: const Duration(minutes: 1),
          limit: 3,
        );
        expect(claims.map((claim) => claim.operation.id), [
          'parent',
          'independent',
        ]);

        final parentClaim = claims.first;
        await store.updateClaim(
          parentClaim,
          parentClaim.operation.copyWith(status: OutboxOperationStatus.failed),
        );
        final blocked = await store.getBlockedOperations(now: now);
        expect(blocked.single.operation.id, 'child');
        expect(blocked.single.blockingOperationIds, {'parent'});
        expect(blocked.single.reasons, {OutboxBlockReason.dependencyFailed});
        expect(
          await store.claimEligible(
            ownerId: 'worker-2',
            now: now,
            leaseDuration: const Duration(minutes: 1),
          ),
          isEmpty,
        );
      },
    );

    test(
      'expired claims can be recovered and stale tokens cannot mutate them',
      () async {
        final store = InMemoryOutboxStore();
        await store.enqueue(_operation(id: 'claimed'));
        final original = (await store.claimEligible(
          ownerId: 'worker-1',
          now: now,
          leaseDuration: const Duration(seconds: 5),
        )).single;
        final recovered = (await store.claimEligible(
          ownerId: 'worker-2',
          now: now.add(const Duration(seconds: 5)),
          leaseDuration: const Duration(seconds: 5),
        )).single;

        expect(recovered.token, isNot(original.token));
        expect(await store.releaseClaim(original), isFalse);
        expect(await store.releaseClaim(recovered), isTrue);
        expect(
          (await store.getOperation('claimed'))!.status,
          OutboxOperationStatus.pending,
        );
      },
    );

    test(
      'retry deadlines gate claims and are restored when released',
      () async {
        final store = InMemoryOutboxStore();
        await store.enqueue(_operation(id: 'retry'));
        final initial = (await store.claimEligible(
          ownerId: 'worker',
          now: now,
          leaseDuration: const Duration(minutes: 1),
        )).single;
        final retryAt = now.add(const Duration(minutes: 2));
        await store.updateClaim(
          initial,
          initial.operation.copyWith(
            status: OutboxOperationStatus.retryScheduled,
            retryableFailureCount: 1,
            nextAttemptAt: retryAt,
          ),
        );

        expect(
          await store.claimEligible(
            ownerId: 'worker',
            now: retryAt.subtract(const Duration(seconds: 1)),
            leaseDuration: const Duration(minutes: 1),
          ),
          isEmpty,
        );
        final due = (await store.claimEligible(
          ownerId: 'worker',
          now: retryAt,
          leaseDuration: const Duration(minutes: 1),
        )).single;
        expect(await store.releaseClaim(due), isTrue);
        final restored = await store.getOperation('retry');
        expect(restored!.status, OutboxOperationStatus.retryScheduled);
        expect(restored.nextAttemptAt, retryAt);
      },
    );
  });
}

final _coalesceProfiles = OutboxConfiguration(
  collectionDefaults: {
    'profiles': const OutboxCollectionDefaults(
      strategy: OutboxStrategy.coalesce,
    ),
  },
);

OutboxOperation _operation({
  required String id,
  String collection = 'profiles',
  String recordId = 'record-1',
  String type = 'update',
  Map<String, Object?> payload = const {'value': 1},
  OutboxConfiguration? configuration,
  OutboxStrategy? strategy,
  Set<String> dependsOn = const {},
  DateTime? createdAt,
}) => OutboxOperation(
  id: id,
  collection: collection,
  recordId: recordId,
  type: type,
  payload: payload,
  configuration: configuration,
  strategy: strategy,
  dependsOn: dependsOn,
  createdAt: createdAt ?? DateTime.utc(2026, 12, 4, 10),
);
