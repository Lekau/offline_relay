import 'package:offline_relay_core/offline_relay_core.dart';
import 'package:test/test.dart';

void main() {
  group('OutboxStrategy configuration', () {
    test('defaults to append', () {
      expect(OutboxConfiguration().defaultStrategy, OutboxStrategy.append);
      expect(
        OutboxConfiguration().resolveStrategy(collection: 'orders'),
        OutboxStrategy.append,
      );
    });

    test('resolves operation override before collection default', () {
      final configuration = OutboxConfiguration(
        collectionDefaults: {
          'profiles': const OutboxCollectionDefaults(
            strategy: OutboxStrategy.coalesce,
          ),
        },
      );

      expect(
        configuration.resolveStrategy(collection: 'profiles'),
        OutboxStrategy.coalesce,
      );
      expect(
        configuration.resolveStrategy(
          collection: 'profiles',
          operationOverride: OutboxStrategy.append,
        ),
        OutboxStrategy.append,
      );
      expect(
        configuration.resolveStrategy(collection: 'events'),
        OutboxStrategy.append,
      );
    });

    test('operation stores the resolved strategy', () {
      final configuration = OutboxConfiguration(
        collectionDefaults: {
          'profiles': const OutboxCollectionDefaults(
            strategy: OutboxStrategy.coalesce,
          ),
        },
      );
      final operation = buildOperation(configuration: configuration);

      expect(operation.strategy, OutboxStrategy.coalesce);
      expect(
        buildOperation(
          configuration: configuration,
          strategy: OutboxStrategy.append,
        ).strategy,
        OutboxStrategy.append,
      );
    });
  });

  group('OutboxOperation', () {
    test('defensively freezes nested payload values', () {
      final nested = <String, Object?>{
        'labels': <Object?>['local'],
        'nested': <String, Object?>{'value': 1},
      };
      final operation = buildOperation(payload: nested);
      nested['labels'] = <String>['changed'];

      expect(operation.payload['labels'], ['local']);
      expect(
        () => (operation.payload['labels'] as List<Object?>).add('remote'),
        throwsUnsupportedError,
      );
      expect(
        () =>
            (operation.payload['nested'] as Map<String, Object?>)['value'] = 2,
        throwsUnsupportedError,
      );
    });

    test('normalizes timestamps and tracks attempts separately', () {
      final localDate = DateTime(2026, 12, 4, 10);
      final operation = buildOperation(
        createdAt: localDate,
        nextAttemptAt: localDate.add(const Duration(seconds: 30)),
        attemptCount: 4,
        retryableFailureCount: 2,
      );

      expect(operation.createdAt.isUtc, isTrue);
      expect(operation.updatedAt, operation.createdAt);
      expect(operation.nextAttemptAt!.isUtc, isTrue);
      expect(operation.attemptCount, 4);
      expect(operation.retryableFailureCount, 2);
    });

    test('defaults idempotency key to operation ID and keeps overrides', () {
      expect(buildOperation().idempotencyKey, 'operation-1');
      expect(
        OutboxOperation(
          id: 'operation-2',
          idempotencyKey: 'server-key-2',
          collection: 'profiles',
          recordId: 'record-1',
          type: 'update',
          payload: const {},
        ).idempotencyKey,
        'server-key-2',
      );
    });

    test(
      'copyWith creates lifecycle updates and clears retry failure fields',
      () {
        final operation = buildOperation(
          status: OutboxOperationStatus.retryScheduled,
          attemptCount: 2,
          retryableFailureCount: 1,
          nextAttemptAt: DateTime.utc(2026, 12, 4, 12),
          failureReason: OutboxFailureReason.retryableTransportFailure,
          failureMessage: 'temporary outage',
        );

        final inFlight = operation.copyWith(
          status: OutboxOperationStatus.inFlight,
          attemptCount: operation.attemptCount + 1,
          updatedAt: DateTime.utc(2026, 12, 4, 12, 1),
        );
        expect(operation.status, OutboxOperationStatus.retryScheduled);
        expect(inFlight.status, OutboxOperationStatus.inFlight);
        expect(inFlight.attemptCount, 3);
        expect(inFlight.retryableFailureCount, 1);
        expect(inFlight.updatedAt, DateTime.utc(2026, 12, 4, 12, 1));

        final cleared = inFlight.copyWith(
          status: OutboxOperationStatus.pending,
          clearNextAttemptAt: true,
          clearFailure: true,
        );
        expect(cleared.nextAttemptAt, isNull);
        expect(cleared.failureReason, isNull);
        expect(cleared.failureMessage, isNull);
      },
    );

    test('rejects empty identity fields and negative counters', () {
      expect(() => buildOperation(id: ' '), throwsArgumentError);
      expect(() => buildOperation(attemptCount: -1), throwsRangeError);
      expect(() => buildOperation(retryableFailureCount: -1), throwsRangeError);
    });
  });
}

OutboxOperation buildOperation({
  String id = 'operation-1',
  Map<String, Object?>? payload,
  OutboxConfiguration? configuration,
  OutboxStrategy? strategy,
  DateTime? createdAt,
  DateTime? updatedAt,
  OutboxOperationStatus status = OutboxOperationStatus.pending,
  int attemptCount = 0,
  int retryableFailureCount = 0,
  DateTime? nextAttemptAt,
  OutboxFailureReason? failureReason,
  String? failureMessage,
}) => OutboxOperation(
  id: id,
  collection: 'profiles',
  recordId: 'record-1',
  type: 'update',
  payload:
      payload ??
      {
        'name': 'Ada',
        'nested': {'value': 1},
      },
  configuration: configuration,
  strategy: strategy,
  createdAt: createdAt ?? DateTime.utc(2026, 12, 4, 10),
  updatedAt: updatedAt,
  status: status,
  attemptCount: attemptCount,
  retryableFailureCount: retryableFailureCount,
  nextAttemptAt: nextAttemptAt,
  failureReason: failureReason,
  failureMessage: failureMessage,
);
