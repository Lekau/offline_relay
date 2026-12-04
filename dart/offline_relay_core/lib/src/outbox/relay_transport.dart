import 'outbox_operation.dart';
import '../relay_records.dart';

/// Protocol-neutral adapter used by Relay's outbox processor.
///
/// Implementations should send [OutboxOperation.idempotencyKey] unchanged on
/// every invocation. Remote deduplication is guaranteed only when the server
/// honors that key; a local timeout cannot prove whether the server applied
/// the operation. Adapters should return a typed result for protocol outcomes.
abstract interface class RelayTransport {
  Future<RelayTransportResult> execute(OutboxOperation operation);
}

/// Standardized result returned by a [RelayTransport].
sealed class RelayTransportResult {
  const RelayTransportResult();
}

/// The remote service accepted the operation.
final class RelayTransportSuccess extends RelayTransportResult {
  const RelayTransportSuccess({this.remoteRecord});

  final RelayRecords? remoteRecord;
}

/// The operation may succeed if Relay retries it later.
final class RelayTransportRetryableFailure extends RelayTransportResult {
  const RelayTransportRetryableFailure({
    required this.reason,
    required this.message,
    this.retryAfter,
  });

  final RelayTransportFailureReason reason;
  final String message;

  /// Server-requested minimum wait before another attempt.
  final Duration? retryAfter;
}

/// The remote service rejected the operation in a way that should not retry.
final class RelayTransportPermanentFailure extends RelayTransportResult {
  const RelayTransportPermanentFailure({
    required this.reason,
    required this.message,
  });

  final RelayTransportFailureReason reason;
  final String message;
}

/// Execution requires the application to restore or refresh authentication.
final class RelayTransportAuthenticationRequired extends RelayTransportResult {
  const RelayTransportAuthenticationRequired({this.message});

  final String? message;
}

/// The server reports that the operation conflicts with remote state.
final class RelayTransportConflict extends RelayTransportResult {
  const RelayTransportConflict({this.remoteRecord, this.message});

  final RelayRecords? remoteRecord;
  final String? message;
}

/// Protocol-neutral reason reported by a transport adapter.
enum RelayTransportFailureReason {
  unknown,
  networkUnavailable,
  timeout,
  serverUnavailable,
  rateLimited,
  invalidRequest,
  notFound,
  rejected,
}
