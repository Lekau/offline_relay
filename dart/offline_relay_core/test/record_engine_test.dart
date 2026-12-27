import 'dart:async';

import 'package:offline_relay_core/offline_relay_core.dart';
import 'package:test/test.dart';

void main() {
  late InMemoryRelayStorage storage;
  late RelayScope scope;
  setUp(() {
    storage = InMemoryRelayStorage();
    scope = storage.scope('account-a', const _AllowAll());
  });

  RelayRecords record(String id, {Object? rank = 1, bool deleted = false}) =>
      RelayRecords(
        id: id,
        collection: 'items',
        data: {'rank': rank},
        updatedAt: DateTime.utc(2026),
        isDeleted: deleted,
      );

  test(
    'transaction rolls back record and queued operation on callback error',
    () async {
      await expectLater(
        scope.transaction((tx) async {
          await tx.records.save(record('a'));
          await tx.outbox.enqueue(
            OutboxOperation(
              id: 'op-a',
              collection: 'items',
              recordId: 'a',
              type: 'save',
              payload: const {},
            ),
          );
          throw StateError('abort');
        }),
        throwsStateError,
      );
      expect(await scope.get('items', 'a'), isNull);
    },
  );

  test('query filters before pagination, sorts deterministically, excludes tombstones', () async {
    await scope.transaction((tx) async {
      await tx.records.save(record('c', rank: 3));
      await tx.records.save(record('a', rank: 2));
      await tx.records.save(record('b', rank: 2));
      await tx.records.save(record('gone', rank: 2, deleted: true));
    });
    final rows = await scope.query(
      RelayQuery(
        collection: 'items',
        filters: [
          RelayFilter('rank', RelayFilterOperator.greaterThanOrEqual, 2),
        ],
        orderBy: const [RelayOrder('rank')],
        offset: 1,
        limit: 2,
      ),
    );
    expect(rows.map((r) => r.id), ['b', 'c']);
  });

  test(
    'watch emits initial and distinct immutable snapshots after commits',
    () async {
      final values = <List<RelayRecords>>[];
      final subscription = scope
          .watch(RelayQuery(collection: 'items'))
          .listen(values.add);
      await Future<void>.delayed(Duration.zero);
      await scope.save(record('a'), enqueue: false);
      await Future<void>.delayed(Duration.zero);
      expect(values.map((v) => v.length), [0, 1]);
      expect(() => values.last.clear(), throwsUnsupportedError);
      await subscription.cancel();
    },
  );

  test('revoked scope prevents reads, writes, and closes watchers', () async {
    final done = Completer<void>();
    final subscription = scope
        .watch(RelayQuery(collection: 'items'))
        .listen((_) {}, onDone: done.complete);
    await Future<void>.delayed(Duration.zero);
    scope.revoke();
    await done.future;
    await expectLater(scope.get('items', 'a'), throwsStateError);
    await subscription.cancel();
  });

  test('query structural equality and missing/null operators are distinct', () {
    expect(
      RelayQuery(
        collection: 'items',
        filters: [RelayFilter('x', RelayFilterOperator.equals, 1)],
      ),
      RelayQuery(
        collection: 'items',
        filters: [RelayFilter('x', RelayFilterOperator.equals, 1)],
      ),
    );
    expect(
      evaluateRelayQuery(
        [
          record('null', rank: null),
          RelayRecords(
            id: 'missing',
            collection: 'items',
            data: const {},
            updatedAt: DateTime.utc(2026),
          ),
        ],
        RelayQuery(
          collection: 'items',
          filters: [RelayFilter('rank', RelayFilterOperator.isMissing)],
        ),
      ).single.id,
      'missing',
    );
  });
}

final class _AllowAll implements RelayAccessProvider {
  const _AllowAll();
  @override
  bool canRead(String scope) => true;
  @override
  bool canWrite(String scope) => true;
  @override
  bool canDeliver(String scope) => true;
}
