import 'dart:async';

import 'package:collection/collection.dart';

import 'outbox/in_memory_outbox_store.dart';
import 'outbox/outbox_operation.dart';
import 'outbox/outbox_store.dart';
import 'relay_records.dart';

/// Storage access requested by a scope. Applications should bind this to
/// their authenticated session and revoke it when that session changes.
abstract interface class RelayAccessProvider {
  bool canRead(String scope);
  bool canWrite(String scope);
  bool canDeliver(String scope);
}

/// Explicit boundary for one account, tenant, public dataset, or installation.
final class RelayScope {
  RelayScope._(this.id, this._storage, this._access);
  final String id;
  final RelayStorage _storage;
  final RelayAccessProvider _access;
  bool _valid = true;

  void _checkRead() {
    if (!_valid || !_access.canRead(id))
      throw StateError('Scope is not authorised for reading');
  }

  void _checkWrite() {
    if (!_valid || !_access.canWrite(id))
      throw StateError('Scope is not authorised for writing');
  }

  void _checkDelivery() {
    if (!_valid || !_access.canDeliver(id))
      throw StateError('Scope is not authorised for delivery');
  }

  /// Revokes this handle and closes its active reactive subscriptions.
  void revoke() {
    if (!_valid) return;
    _valid = false;
    _storage._revokeScope(id);
  }

  Future<RelayRecords?> get(String collection, String id) async {
    _checkRead();
    return _storage.records.get(id, collection: collection, scope: this);
  }

  Future<List<RelayRecords>> query(
    RelayQuery query, {
    RelayRecordPredicate? predicate,
  }) async {
    _checkRead();
    return _storage.records.query(query, scope: this, predicate: predicate);
  }

  Stream<List<RelayRecords>> watch(
    RelayQuery query, {
    RelayRecordPredicate? predicate,
  }) {
    _checkRead();
    return _storage.watch(this, query, predicate: predicate);
  }

  Future<void> save(
    RelayRecords record, {
    bool enqueue = true,
    String? operationId,
  }) async {
    _checkWrite();
    if (enqueue) _checkDelivery();
    await transaction((tx) async {
      await tx.records.save(record);
      if (enqueue) {
        final saved = await tx.records.get(record.collection, record.id);
        if (saved == null)
          throw StateError('Saved record could not be read in its transaction');
        final opId =
            operationId ??
            '${id}:${record.collection}:${record.id}:${saved.localRevision}';
        await tx.outbox.enqueue(
          OutboxOperation(
            id: opId,
            collection: record.collection,
            recordId: record.id,
            type: 'save',
            payload: {
              ...saved.data,
              '_relayLocalRevision': saved.localRevision,
            },
          ),
        );
      }
    });
  }

  Future<T> transaction<T>(Future<T> Function(RelayTransaction tx) action) {
    _checkWrite();
    return _storage.transaction(this, action);
  }

  OutboxStore get outbox {
    _checkDelivery();
    return _storage.outboxFor(this);
  }
}

/// Storage contract: records and outbox share one local commit boundary.
abstract interface class RelayStorage {
  RecordStore get records;
  OutboxStore outboxFor(RelayScope scope);
  RelayScope scope(String id, RelayAccessProvider access);
  Future<T> transaction<T>(
    RelayScope scope,
    Future<T> Function(RelayTransaction tx) action,
  );
  Stream<List<RelayRecords>> watch(
    RelayScope scope,
    RelayQuery query, {
    RelayRecordPredicate? predicate,
  });
  void _revokeScope(String scope);
}

abstract interface class RecordStore {
  Future<RelayRecords?> get(
    String id, {
    required String collection,
    required RelayScope scope,
  });
  Future<List<RelayRecords>> query(
    RelayQuery query, {
    required RelayScope scope,
    RelayRecordPredicate? predicate,
  });
  Stream<RecordChangeSet> watchChanges({required RelayScope scope});
}

/// Optional adapter capability. Implementations must preserve the same query,
/// ordering, pagination and immutable snapshot semantics as the fallback.
abstract interface class OptimizedRecordWatch {
  Stream<List<RelayRecords>> watchQuery(
    RelayQuery query, {
    required RelayScope scope,
  });
}

abstract interface class RelayTransaction {
  RecordTransaction get records;
  OutboxTransaction get outbox;
}

abstract interface class RecordTransaction {
  Future<RelayRecords?> get(String collection, String id);
  Future<void> save(RelayRecords record);
  Future<void> delete(
    String collection,
    String id, {
    required DateTime updatedAt,
  });
  Future<List<RelayRecords>> query(
    RelayQuery query, {
    RelayRecordPredicate? predicate,
  });
}

abstract interface class OutboxTransaction {
  Future<OutboxEnqueueResult> enqueue(OutboxOperation operation);
  Future<OutboxOperation?> getOperation(String id);
}

/// Committed storage revision and affected keys, emitted once per commit.
final class RecordChangeSet {
  RecordChangeSet({
    required this.revision,
    required Iterable<RecordKey> changed,
  }) : changed = Set.unmodifiable(changed);
  final int revision;
  final Set<RecordKey> changed;
}

final class RecordKey {
  const RecordKey(this.scope, this.collection, this.id);
  final String scope;
  final String collection;
  final String id;
  @override
  bool operator ==(Object other) =>
      other is RecordKey &&
      other.scope == scope &&
      other.collection == collection &&
      other.id == id;
  @override
  int get hashCode => Object.hash(scope, collection, id);
}

enum RelayFilterOperator {
  equals,
  notEquals,
  greaterThan,
  greaterThanOrEqual,
  lessThan,
  lessThanOrEqual,
  isNull,
  isMissing,
  inList,
}

final class RelayFilter {
  RelayFilter(this.field, this.operator, [Object? value])
    : value = _freezeQueryValue(value);
  final String field;
  final RelayFilterOperator operator;
  final Object? value;
  @override
  bool operator ==(Object other) =>
      other is RelayFilter &&
      other.field == field &&
      other.operator == operator &&
      const DeepCollectionEquality().equals(other.value, value);
  @override
  int get hashCode =>
      Object.hash(field, operator, const DeepCollectionEquality().hash(value));
}

final class RelayOrder {
  const RelayOrder(this.field, {this.descending = false});
  final String field;
  final bool descending;
  @override
  bool operator ==(Object other) =>
      other is RelayOrder &&
      other.field == field &&
      other.descending == descending;
  @override
  int get hashCode => Object.hash(field, descending);
}

/// Immutable query plan. All filters are ANDed. Pagination follows ordering.
final class RelayQuery {
  RelayQuery({
    required this.collection,
    Iterable<RelayFilter> filters = const [],
    Iterable<RelayOrder> orderBy = const [],
    this.offset = 0,
    this.limit,
    this.includeDeleted = false,
  }) : filters = List.unmodifiable(filters),
       orderBy = List.unmodifiable(orderBy) {
    if (collection.trim().isEmpty ||
        offset < 0 ||
        (limit != null && limit! < 0))
      throw ArgumentError('Invalid query collection or page window');
  }
  final String collection;
  final List<RelayFilter> filters;
  final List<RelayOrder> orderBy;
  final int offset;
  final int? limit;
  final bool includeDeleted;
  @override
  bool operator ==(Object other) =>
      other is RelayQuery &&
      other.collection == collection &&
      other.offset == offset &&
      other.limit == limit &&
      other.includeDeleted == includeDeleted &&
      const ListEquality<RelayFilter>().equals(other.filters, filters) &&
      const ListEquality<RelayOrder>().equals(other.orderBy, orderBy);
  @override
  int get hashCode => Object.hash(
    collection,
    offset,
    limit,
    includeDeleted,
    const ListEquality<RelayFilter>().hash(filters),
    const ListEquality<RelayOrder>().hash(orderBy),
  );
}

typedef RelayRecordPredicate = bool Function(RelayRecords record);

/// Portable deterministic in-memory evaluator used by storage adapters.
List<RelayRecords> evaluateRelayQuery(
  Iterable<RelayRecords> source,
  RelayQuery query, {
  RelayRecordPredicate? predicate,
}) {
  final rows = source
      .where(
        (r) =>
            r.collection == query.collection &&
            (query.includeDeleted || !r.isDeleted) &&
            query.filters.every((f) => _matches(r.data, f)) &&
            (predicate == null || predicate(r)),
      )
      .toList();
  int compareValue(Object? a, Object? b) {
    if (identical(a, _missing)) return identical(b, _missing) ? 0 : -1;
    if (identical(b, _missing)) return 1;
    if (a == null) return b == null ? 0 : -1;
    if (b == null) return 1;
    if (a is num && b is num) return a.compareTo(b);
    if (a is String && b is String) return a.compareTo(b);
    if (a is bool && b is bool) return a == b ? 0 : (a ? 1 : -1);
    final ta = a.runtimeType.toString(), tb = b.runtimeType.toString();
    final type = ta.compareTo(tb);
    if (type != 0) return type;
    return a.toString().compareTo(b.toString());
  }

  rows.sort((a, b) {
    for (final order in query.orderBy) {
      final c = compareValue(
        a.data.containsKey(order.field) ? a.data[order.field] : _missing,
        b.data.containsKey(order.field) ? b.data[order.field] : _missing,
      );
      if (c != 0) return order.descending ? -c : c;
    }
    return a.id.compareTo(b.id);
  });
  final start = query.offset.clamp(0, rows.length);
  final end = query.limit == null
      ? rows.length
      : (start + query.limit!).clamp(start, rows.length);
  return List.unmodifiable(rows.sublist(start, end));
}

const _missing = _Missing();

final class _Missing {
  const _Missing();
}

bool _matches(Map<String, Object?> data, RelayFilter f) {
  final has = data.containsKey(f.field),
      actual = has ? data[f.field] : _missing;
  switch (f.operator) {
    case RelayFilterOperator.isMissing:
      return !has;
    case RelayFilterOperator.isNull:
      return has && actual == null;
    case RelayFilterOperator.equals:
      return has && const DeepCollectionEquality().equals(actual, f.value);
    case RelayFilterOperator.notEquals:
      return !has || !const DeepCollectionEquality().equals(actual, f.value);
    case RelayFilterOperator.inList:
      return f.value is Iterable &&
          (f.value as Iterable).any(
            (v) => const DeepCollectionEquality().equals(actual, v),
          );
    case RelayFilterOperator.greaterThan:
      return has && actual != null && _compare(actual, f.value) > 0;
    case RelayFilterOperator.greaterThanOrEqual:
      return has && actual != null && _compare(actual, f.value) >= 0;
    case RelayFilterOperator.lessThan:
      return has && actual != null && _compare(actual, f.value) < 0;
    case RelayFilterOperator.lessThanOrEqual:
      return has && actual != null && _compare(actual, f.value) <= 0;
  }
}

int _compare(Object? a, Object? b) {
  if (a is num && b is num) return a.compareTo(b);
  if (a is String && b is String) return a.compareTo(b);
  if (a is bool && b is bool) return a == b ? 0 : (a ? 1 : -1);
  throw ArgumentError(
    'Range queries require values of matching number, string, or bool types',
  );
}

Object? _freezeQueryValue(Object? v) => switch (v) {
  Map() => Map.unmodifiable(v.map((k, x) => MapEntry(k, _freezeQueryValue(x)))),
  List() => List.unmodifiable(v.map(_freezeQueryValue)),
  Set() => Set.unmodifiable(v.map(_freezeQueryValue)),
  _ => v,
};

final class _MemoryScopeData {
  final Map<RecordKey, RelayRecords> records = {};
  final InMemoryOutboxStore outbox = InMemoryOutboxStore();
  int revision = 0;
  final StreamController<RecordChangeSet> changes = StreamController.broadcast(
    sync: true,
  );
}

/// In-memory transactional backend for examples and conformance tests.
final class InMemoryRelayStorage implements RelayStorage, RecordStore {
  final Map<String, _MemoryScopeData> _scopes = {};
  final Map<String, Set<_MemoryWatcher>> _watchers = {};
  final Map<_SharedQueryKey, _MemoryWatcher> _sharedWatchers = {};
  Future<void> _tail = Future.value();
  @override
  RecordStore get records => this;
  @override
  OutboxStore outboxFor(RelayScope scope) {
    scope._checkDelivery();
    return _ScopedOutboxStore(
      scope,
      _scopes.putIfAbsent(scope.id, _MemoryScopeData.new).outbox,
    );
  }

  @override
  RelayScope scope(String id, RelayAccessProvider access) {
    if (id.trim().isEmpty)
      throw ArgumentError.value(id, 'id', 'must not be empty');
    if (!access.canRead(id) && !access.canWrite(id) && !access.canDeliver(id))
      throw StateError('Scope is not authorised');
    _scopes.putIfAbsent(id, _MemoryScopeData.new);
    return RelayScope._(id, this, access);
  }

  _MemoryScopeData _data(RelayScope scope) {
    scope._checkRead();
    return _scopes.putIfAbsent(scope.id, _MemoryScopeData.new);
  }

  @override
  Future<RelayRecords?> get(
    String id, {
    required String collection,
    required RelayScope scope,
  }) async => _data(scope).records[RecordKey(scope.id, collection, id)];
  @override
  Future<List<RelayRecords>> query(
    RelayQuery query, {
    required RelayScope scope,
    RelayRecordPredicate? predicate,
  }) async => evaluateRelayQuery(
    _data(scope).records.values,
    query,
    predicate: predicate,
  );
  @override
  Stream<RecordChangeSet> watchChanges({required RelayScope scope}) {
    _data(scope);
    return _scopes[scope.id]!.changes.stream;
  }

  @override
  Stream<List<RelayRecords>> watch(
    RelayScope scope,
    RelayQuery query, {
    RelayRecordPredicate? predicate,
  }) {
    scope._checkRead();
    final key = predicate == null ? _SharedQueryKey(scope.id, query) : null;
    final w = key == null
        ? _MemoryWatcher(this, scope, query, predicate)
        : (_sharedWatchers[key] ??= _MemoryWatcher(
            this,
            scope,
            query,
            null,
            key,
          ));
    (_watchers[scope.id] ??= {}).add(w);
    return w.stream;
  }

  @override
  void _revokeScope(String id) {
    for (final w in _watchers.remove(id) ?? <_MemoryWatcher>{}) {
      w.close();
    }
    _sharedWatchers.removeWhere((key, _) => key.scope == id);
  }

  Future<void> _serial(Future<void> Function() action) {
    final next = _tail.then((_) => action());
    _tail = next.catchError((Object _) {});
    return next;
  }

  @override
  Future<T> transaction<T>(
    RelayScope scope,
    Future<T> Function(RelayTransaction tx) action,
  ) async {
    scope._checkWrite();
    late T result;
    await _serial(() async {
      scope._checkWrite();
      final data = _scopes.putIfAbsent(scope.id, _MemoryScopeData.new);
      final records = Map<RecordKey, RelayRecords>.of(data.records);
      final operations = List<OutboxOperation>.of(
        await data.outbox.getOperations(),
      );
      final tx = _MemoryTransaction(this, scope, records, operations);
      try {
        result = await action(tx);
        tx.check();
        scope._checkWrite();
        final changed = tx.changed;
        final existingOperations = await data.outbox.getOperations();
        if (changed.isNotEmpty ||
            operations.length != existingOperations.length) {
          for (final operation in operations.skip(existingOperations.length)) {
            await data.outbox.enqueue(operation);
          }
          data.records
            ..clear()
            ..addAll(records);
          data.revision++;
          data.changes.add(
            RecordChangeSet(revision: data.revision, changed: changed),
          );
          for (final w
              in (_watchers[scope.id] ?? <_MemoryWatcher>{}).toList()) {
            w.invalidate(data.revision);
          }
        }
      } finally {
        tx.active = false;
      }
    });
    return result;
  }
}

final class _ScopedOutboxStore implements OutboxStore {
  _ScopedOutboxStore(this.scope, this.delegate);
  final RelayScope scope;
  final InMemoryOutboxStore delegate;
  void _check() => scope._checkDelivery();
  @override
  Future<OutboxEnqueueResult> enqueue(OutboxOperation operation) {
    _check();
    return delegate.enqueue(operation);
  }

  @override
  Future<OutboxOperation?> getOperation(String operationId) {
    _check();
    return delegate.getOperation(operationId);
  }

  @override
  Future<List<OutboxOperation>> getOperations() {
    _check();
    return delegate.getOperations();
  }

  @override
  Future<List<OutboxBlockedOperation>> getBlockedOperations({
    required DateTime now,
  }) {
    _check();
    return delegate.getBlockedOperations(now: now);
  }

  @override
  Future<List<OutboxClaim>> claimEligible({
    required String ownerId,
    required DateTime now,
    required Duration leaseDuration,
    int limit = 1,
  }) {
    _check();
    return delegate.claimEligible(
      ownerId: ownerId,
      now: now,
      leaseDuration: leaseDuration,
      limit: limit,
    );
  }

  @override
  Future<bool> updateClaim(OutboxClaim claim, OutboxOperation operation) {
    _check();
    return delegate.updateClaim(claim, operation);
  }

  @override
  Future<bool> resumeOperation(String operationId, {required DateTime now}) {
    _check();
    return delegate.resumeOperation(operationId, now: now);
  }

  @override
  Future<bool> releaseClaim(OutboxClaim claim) {
    _check();
    return delegate.releaseClaim(claim);
  }
}

final class _MemoryTransaction
    implements RelayTransaction, RecordTransaction, OutboxTransaction {
  _MemoryTransaction(this.owner, this.scope, this.snapshot, this.operations);
  final InMemoryRelayStorage owner;
  final RelayScope scope;
  final Map<RecordKey, RelayRecords> snapshot;
  final List<OutboxOperation> operations;
  final Set<RecordKey> changed = {};
  bool active = true;
  void check() {
    if (!active) throw StateError('Transaction handle is no longer active');
  }

  @override
  RecordTransaction get records {
    check();
    return this;
  }

  @override
  OutboxTransaction get outbox {
    check();
    return this;
  }

  @override
  Future<RelayRecords?> get(String collection, String id) async {
    check();
    return snapshot[RecordKey(scope.id, collection, id)];
  }

  @override
  Future<void> save(RelayRecords record) async {
    check();
    final key = RecordKey(scope.id, record.collection, record.id);
    final previous = snapshot[key];
    snapshot[key] = record.copyWith(
      localRevision: previous == null
          ? record.localRevision
          : previous.localRevision + 1,
      remoteVersionToken: previous?.remoteVersionToken,
      lastAcknowledgedLocalRevision: previous?.lastAcknowledgedLocalRevision,
    );
    changed.add(key);
  }

  @override
  Future<void> delete(
    String collection,
    String id, {
    required DateTime updatedAt,
  }) async {
    check();
    final key = RecordKey(scope.id, collection, id);
    final current = snapshot[key];
    if (current == null) return;
    snapshot[key] = current.copyWith(
      isDeleted: true,
      updatedAt: updatedAt,
      version: current.version + 1,
    );
    changed.add(key);
  }

  @override
  Future<List<RelayRecords>> query(
    RelayQuery query, {
    RelayRecordPredicate? predicate,
  }) async {
    check();
    return evaluateRelayQuery(snapshot.values, query, predicate: predicate);
  }

  @override
  Future<OutboxEnqueueResult> enqueue(OutboxOperation operation) async {
    check();
    if (operations.any((o) => o.id == operation.id))
      throw StateError('Duplicate operation id');
    operations.add(operation);
    return OutboxEnqueueResult(
      operation: operation,
      disposition: OutboxEnqueueDisposition.inserted,
    );
  }

  @override
  Future<OutboxOperation?> getOperation(String id) async {
    check();
    return operations.where((o) => o.id == id).firstOrNull;
  }
}

final class _MemoryWatcher {
  _MemoryWatcher(
    this.storage,
    this.scope,
    this.query,
    this.predicate, [
    this.key,
  ]) {
    controller = StreamController<List<RelayRecords>>.broadcast(
      sync: true,
      onListen: () => scheduleMicrotask(start),
      onCancel: () {
        if (!controller.hasListener) close();
      },
    );
  }
  final InMemoryRelayStorage storage;
  final RelayScope scope;
  final RelayQuery query;
  final RelayRecordPredicate? predicate;
  final _SharedQueryKey? key;
  late final StreamController<List<RelayRecords>> controller;
  List<RelayRecords>? latest;
  int revision = -1, generation = 0;
  bool closed = false, running = false, pending = false;
  Stream<List<RelayRecords>> get stream => Stream.multi((multi) {
    final snapshot = latest;
    if (snapshot != null) multi.add(snapshot);
    final subscription = controller.stream.listen(
      multi.add,
      onError: multi.addError,
      onDone: multi.close,
    );
    multi.onCancel = subscription.cancel;
  });
  void start() {
    unawaited(_refresh(++generation));
  }

  void invalidate(int next) {
    if (closed || next <= revision) return;
    unawaited(_refresh(++generation));
  }

  Future<void> _refresh(int g) async {
    if (running) {
      pending = true;
      return;
    }
    running = true;
    try {
      do {
        pending = false;
        final captured = generation;
        final data = storage._scopes[scope.id];
        if (data == null || closed || !scope._valid) return;
        final seen = data.revision;
        // No await between reading revision and the synchronous map snapshot.
        final rows = evaluateRelayQuery(
          data.records.values,
          query,
          predicate: predicate,
        );
        if (captured == generation &&
            !closed &&
            !const ListEquality<RelayRecords>().equals(latest, rows)) {
          latest = rows;
          revision = seen;
          controller.add(rows);
        }
        if (data.revision > seen) pending = true;
      } while (pending && !closed);
    } catch (e, st) {
      if (!closed) controller.addError(e, st);
    } finally {
      running = false;
    }
  }

  Future<void> close() async {
    if (closed) return;
    closed = true;
    generation++;
    storage._watchers[scope.id]?.remove(this);
    if (key != null) storage._sharedWatchers.remove(key);
    await controller.close();
  }
}

final class _SharedQueryKey {
  const _SharedQueryKey(this.scope, this.query);
  final String scope;
  final RelayQuery query;
  @override
  bool operator ==(Object other) =>
      other is _SharedQueryKey && other.scope == scope && other.query == query;
  @override
  int get hashCode => Object.hash(scope, query);
}
