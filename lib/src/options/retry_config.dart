/// Configuration for progress-aware retry behavior on a [Task].
///
/// Attach to [TaskOptions.retryConfig] (or use [TransferHint.unreliableNetwork])
/// to enable progress-aware retry refills and configurable backoff for long
/// resumable downloads over flaky or unreliable connections.
final class const RetryConfig({
  /// Whether to refill consecutive retries back to [Task.retries] (and reset
  /// backoff to [firstRetryDelay]) when a failed resumable download added at
  /// least [minProgressBytes] of verified durable bytes past its previous
  /// high-water mark.
  ///
  /// Never overrides `task.retries == 0`.
  final bool resetRetriesOnProgress = true,

  /// Minimum net new durable bytes required beyond the previous high-water mark
  /// to trigger a retry refill.
  final int minProgressBytes = 1 << 20, // 1 MB

  /// Hard cap on total retries for a single task across all refills.
  final int maxTotalRetries = 25,

  /// Delay before the first retry (and after any progress-triggered refill).
  final Duration firstRetryDelay = const Duration(seconds: 2),

  /// Maximum backoff delay cap for consecutive failures without progress.
  final Duration maxRetryDelay = const Duration(seconds: 512),

  /// Jitter fraction in `[0.0, 0.5]` applied to backoff delays (`±jitter`).
  final double jitter = 0.0,
}) {
  this
    : assert(minProgressBytes >= 0, 'minProgressBytes must be >= 0'),
      assert(maxTotalRetries >= 1, 'maxTotalRetries must be >= 1'),
      assert(
        jitter >= 0.0 && jitter <= 0.5,
        'jitter must be between 0.0 and 0.5',
      );

  /// Preset tuned for long downloads over unreliable/flaky connections
  /// (e.g. in-flight Wi-Fi or congested cellular links).
  const RetryConfig.unreliableNetwork()
    : this(
        resetRetriesOnProgress: true,
        minProgressBytes: 1 << 20,
        maxTotalRetries: 30,
        firstRetryDelay: const Duration(seconds: 2),
        maxRetryDelay: const Duration(seconds: 512),
        jitter: 0.2,
      );

  /// Create [RetryConfig] from JSON.
  factory RetryConfig.fromJson(Map<String, dynamic> json) => RetryConfig(
    resetRetriesOnProgress: json['resetRetriesOnProgress'] as bool? ?? true,
    minProgressBytes: (json['minProgressBytes'] as num?)?.toInt() ?? (1 << 20),
    maxTotalRetries: (json['maxTotalRetries'] as num?)?.toInt() ?? 25,
    firstRetryDelay: Duration(
      milliseconds: (json['firstRetryDelayMs'] as num?)?.toInt() ?? 2000,
    ),
    maxRetryDelay: Duration(
      milliseconds: (json['maxRetryDelayMs'] as num?)?.toInt() ?? 512000,
    ),
    jitter: (json['jitter'] as num?)?.toDouble() ?? 0.0,
  );

  /// Creates JSON map of this object, omitting default values to keep
  /// MethodChannel payloads compact.
  Map<String, dynamic> toJson() => {
    if (!resetRetriesOnProgress) 'resetRetriesOnProgress': false,
    if (minProgressBytes != (1 << 20)) 'minProgressBytes': minProgressBytes,
    if (maxTotalRetries != 25) 'maxTotalRetries': maxTotalRetries,
    if (firstRetryDelay != const Duration(seconds: 2))
      'firstRetryDelayMs': firstRetryDelay.inMilliseconds,
    if (maxRetryDelay != const Duration(seconds: 512))
      'maxRetryDelayMs': maxRetryDelay.inMilliseconds,
    if (jitter != 0.0) 'jitter': jitter,
  };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is RetryConfig &&
          runtimeType == other.runtimeType &&
          resetRetriesOnProgress == other.resetRetriesOnProgress &&
          minProgressBytes == other.minProgressBytes &&
          maxTotalRetries == other.maxTotalRetries &&
          firstRetryDelay == other.firstRetryDelay &&
          maxRetryDelay == other.maxRetryDelay &&
          jitter == other.jitter;

  @override
  int get hashCode => Object.hash(
    resetRetriesOnProgress,
    minProgressBytes,
    maxTotalRetries,
    firstRetryDelay,
    maxRetryDelay,
    jitter,
  );

  @override
  String toString() =>
      'RetryConfig(resetRetriesOnProgress: $resetRetriesOnProgress, '
      'minProgressBytes: $minProgressBytes, maxTotalRetries: $maxTotalRetries, '
      'firstRetryDelay: $firstRetryDelay, maxRetryDelay: $maxRetryDelay, '
      'jitter: $jitter)';
}
