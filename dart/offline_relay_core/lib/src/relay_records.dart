import 'package:collection/collection.dart';

const _deepEquality = DeepCollectionEquality();
const _notProvided = Object();

/// A single record stored and synced by Offline Relay.
///
/// Records are schemaless: their payload is a `Map<String, Object?>` so the
/// SDK can carry any kind of entity without generated or typed models. Each
/// record also carries the metadata an offline-first store needs to sync it.
///
/// Instances are immutable. [data] is deep-copied on construction, so later
/// changes to the map passed in don't leak into the record, and any attempt
/// to modify [data] (at any nesting level) throws an [UnsupportedError].
///
/// This class is `final`: it cannot be extended, implemented or mixed in
/// outside this library.
final class RelayRecords {
  /// Creates a record.
  ///
  /// Throws an [ArgumentError] if [id] or [collection] is empty, or if
  /// [version] is less than 1. [updatedAt] is stored in UTC.
  factory RelayRecords({
    required String id,
    required String collection,
    required Map<String, Object?> data,
    required DateTime updatedAt,
    int version = 1,
    int? localRevision,
    bool isDeleted = false,
    String? remoteVersionToken,
    int? lastAcknowledgedLocalRevision,
  }) {
    if (id.isEmpty) {
      throw ArgumentError.value(id, 'id', 'must not be empty');
    }
    if (collection.isEmpty) {
      throw ArgumentError.value(collection, 'collection', 'must not be empty');
    }
    final resolvedRevision = localRevision ?? version;
    if (resolvedRevision < 1) {
      throw RangeError.value(
        resolvedRevision,
        'localRevision',
        'must be at least 1',
      );
    }
    if (lastAcknowledgedLocalRevision != null &&
        (lastAcknowledgedLocalRevision < 0 ||
            lastAcknowledgedLocalRevision > resolvedRevision)) {
      throw RangeError.value(
        lastAcknowledgedLocalRevision,
        'lastAcknowledgedLocalRevision',
        'must be within the local revision range',
      );
    }

    return RelayRecords._(
      id: id,
      collection: collection,
      data: _freezeMap(data),
      updatedAt: updatedAt.toUtc(),
      localRevision: resolvedRevision,
      isDeleted: isDeleted,
      remoteVersionToken: remoteVersionToken,
      lastAcknowledgedLocalRevision: lastAcknowledgedLocalRevision,
    );
  }

  const RelayRecords._({
    required this.id,
    required this.collection,
    required this.data,
    required this.updatedAt,
    required this.localRevision,
    required this.isDeleted,
    required this.remoteVersionToken,
    required this.lastAcknowledgedLocalRevision,
  });

  /// Identifier of the record, unique within its [collection].
  final String id;

  /// Name of the collection (table, type) this record belongs to, e.g. `todos`.
  final String collection;

  /// The record's payload, deeply unmodifiable. Null values are preserved.
  final Map<String, Object?> data;

  /// When this record was last changed, always in UTC.
  final DateTime updatedAt;

  /// Relay-owned local record revision, starting at 1.
  final int localRevision;

  /// Compatibility alias for [localRevision].
  @Deprecated('Use localRevision')
  int get version => localRevision;

  /// Opaque backend version token; Relay compares equality only.
  final String? remoteVersionToken;

  /// Latest local revision confirmed by a remote acknowledgement.
  final int? lastAcknowledgedLocalRevision;

  /// Whether this record is a tombstone, i.e. it has been deleted but is kept
  /// so the deletion can be synced.
  final bool isDeleted;

  /// Returns a copy of this record with the given fields replaced.
  ///
  /// The copy is validated and deep-copied the same way as the constructor.
  RelayRecords copyWith({
    String? id,
    String? collection,
    Map<String, Object?>? data,
    DateTime? updatedAt,
    int? version,
    int? localRevision,
    bool? isDeleted,
    Object? remoteVersionToken = _notProvided,
    Object? lastAcknowledgedLocalRevision = _notProvided,
  }) {
    return RelayRecords(
      id: id ?? this.id,
      collection: collection ?? this.collection,
      data: data ?? this.data,
      updatedAt: updatedAt ?? this.updatedAt,
      localRevision: localRevision ?? version ?? this.localRevision,
      isDeleted: isDeleted ?? this.isDeleted,
      remoteVersionToken: identical(remoteVersionToken, _notProvided)
          ? this.remoteVersionToken
          : remoteVersionToken as String?,
      lastAcknowledgedLocalRevision:
          identical(lastAcknowledgedLocalRevision, _notProvided)
          ? this.lastAcknowledgedLocalRevision
          : lastAcknowledgedLocalRevision as int?,
    );
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is RelayRecords &&
        other.id == id &&
        other.collection == collection &&
        other.updatedAt == updatedAt &&
        other.localRevision == localRevision &&
        other.isDeleted == isDeleted &&
        other.remoteVersionToken == remoteVersionToken &&
        other.lastAcknowledgedLocalRevision == lastAcknowledgedLocalRevision &&
        _deepEquality.equals(other.data, data);
  }

  @override
  int get hashCode => Object.hash(
    id,
    collection,
    updatedAt,
    localRevision,
    isDeleted,
    remoteVersionToken,
    lastAcknowledgedLocalRevision,
    _deepEquality.hash(data),
  );

  @override
  String toString() =>
      'RelayRecords(id: $id, collection: $collection, '
      'localRevision: $localRevision, isDeleted: $isDeleted, '
      'updatedAt: ${updatedAt.toIso8601String()}, data: $data)';
}

Map<String, Object?> _freezeMap(Map<String, Object?> source) =>
    Map<String, Object?>.unmodifiable(
      source.map((key, value) => MapEntry(key, _freeze(value))),
    );

/// Recursively copies [value], turning maps, lists and sets into
/// unmodifiable collections. Other values are returned as-is.
Object? _freeze(Object? value) {
  return switch (value) {
    Map<String, Object?>() => _freezeMap(value),
    Map() => Map<Object?, Object?>.unmodifiable(
      value.map((key, v) => MapEntry(key, _freeze(v))),
    ),
    List() => List<Object?>.unmodifiable(value.map(_freeze)),
    Set() => Set<Object?>.unmodifiable(value.map(_freeze)),
    _ => value,
  };
}
