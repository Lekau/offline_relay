/// How Relay should retain operations when new work targets the same record.
enum OutboxStrategy {
  /// Keep every operation. This is the safe default for commands and events.
  append,

  /// Allow storage to replace eligible, not-yet-attempted work for a record.
  coalesce,
}

/// Defaults used when creating operations for one collection.
final class OutboxCollectionDefaults {
  const OutboxCollectionDefaults({this.strategy});

  /// Null inherits [OutboxConfiguration.defaultStrategy].
  final OutboxStrategy? strategy;
}

/// Resolves collection defaults and per-operation strategy overrides.
///
/// Operation creation resolves this configuration once and stores the result
/// on the operation, so later configuration changes do not rewrite queued work.
final class OutboxConfiguration {
  OutboxConfiguration({
    this.defaultStrategy = OutboxStrategy.append,
    Map<String, OutboxCollectionDefaults> collectionDefaults = const {},
  }) : collectionDefaults = Map.unmodifiable(collectionDefaults);

  final OutboxStrategy defaultStrategy;
  final Map<String, OutboxCollectionDefaults> collectionDefaults;

  OutboxStrategy resolveStrategy({
    required String collection,
    OutboxStrategy? operationOverride,
  }) =>
      operationOverride ??
      collectionDefaults[collection]?.strategy ??
      defaultStrategy;
}
