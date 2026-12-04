import 'package:offline_relay_core/offline_relay_core.dart';
import 'package:test/test.dart';

void main() {
  final remoteRecord = RelayRecords(
    id: 'record-1',
    collection: 'profiles',
    data: const {'name': 'Ada'},
    updatedAt: DateTime.utc(2026, 12, 4),
  );

  test('transport interface accepts a typed success result', () async {
    final transport = _FakeTransport(const RelayTransportSuccess());

    final result = await transport.execute(_operation());

    expect(result, isA<RelayTransportSuccess>());
    expect(transport.received!.id, 'operation-1');
  });

  test('success may include the acknowledged remote record', () {
    final result = RelayTransportSuccess(remoteRecord: remoteRecord);

    expect(result.remoteRecord, same(remoteRecord));
  });

  test('retryable failure exposes standardized reason and retryAfter', () {
    const result = RelayTransportRetryableFailure(
      reason: RelayTransportFailureReason.rateLimited,
      message: 'Please retry later',
      retryAfter: Duration(minutes: 2),
    );

    expect(result.reason, RelayTransportFailureReason.rateLimited);
    expect(result.message, 'Please retry later');
    expect(result.retryAfter, const Duration(minutes: 2));
  });

  test('permanent failure carries a non-retryable reason', () {
    const result = RelayTransportPermanentFailure(
      reason: RelayTransportFailureReason.invalidRequest,
      message: 'The payload is invalid',
    );

    expect(result.reason, RelayTransportFailureReason.invalidRequest);
    expect(result.message, 'The payload is invalid');
  });

  test('authentication and conflict are distinct typed outcomes', () {
    const authentication = RelayTransportAuthenticationRequired(
      message: 'Sign in again',
    );
    final conflict = RelayTransportConflict(
      remoteRecord: remoteRecord,
      message: 'Remote version changed',
    );

    expect(authentication, isA<RelayTransportResult>());
    expect(authentication.message, 'Sign in again');
    expect(conflict.remoteRecord, same(remoteRecord));
    expect(conflict.message, 'Remote version changed');
  });
}

final class _FakeTransport implements RelayTransport {
  _FakeTransport(this.result);

  final RelayTransportResult result;
  OutboxOperation? received;

  @override
  Future<RelayTransportResult> execute(OutboxOperation operation) async {
    received = operation;
    return result;
  }
}

OutboxOperation _operation() => OutboxOperation(
  id: 'operation-1',
  collection: 'profiles',
  recordId: 'record-1',
  type: 'update',
  payload: const {'name': 'Ada'},
);
