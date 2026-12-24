import 'dart:math' as math;

import '../model/trip_manifest.dart';

/// Exponential backoff with jitter and retry limits for failed chunk uploads.
///
/// The delay after `n` failures is `baseDelay * 2^(n-1)`, capped at
/// [maximumDelay], then spread by up to ±[jitter] so a fleet of phones that
/// went offline together does not retry together. The jitter for a chunk is
/// derived from its ID, so the same chunk always gets the same delay and
/// [isDue] stays stable between calls.
///
/// Chunks exceeding [maximumAttempts] or [maximumAge] are considered exhausted
/// and transitioned to [ChunkUploadStatus.rejected] by the synchronizer.
class UploadRetryPolicy {
  /// Creates a policy.
  const UploadRetryPolicy({
    this.baseDelay = const Duration(seconds: 30),
    this.maximumDelay = const Duration(hours: 1),
    this.jitter = 0.2,
    this.maximumAttempts = 20,
    this.maximumAge,
  })  : assert(jitter >= 0 && jitter < 1),
        assert(maximumAttempts == null || maximumAttempts > 0);

  /// A policy that retries every failed chunk on every pass with no cap.
  static const UploadRetryPolicy immediate = UploadRetryPolicy(
    baseDelay: Duration.zero,
    maximumDelay: Duration.zero,
    jitter: 0,
    maximumAttempts: null,
    maximumAge: null,
  );

  /// Delay after the first failure.
  final Duration baseDelay;

  /// Upper bound before jitter.
  final Duration maximumDelay;

  /// Fraction of the delay used as random spread.
  final double jitter;

  /// Maximum failed attempts before marking a chunk [ChunkUploadStatus.rejected].
  /// Null disables the attempt cap.
  final int? maximumAttempts;

  /// Optional maximum age since the chunk ended before marking it
  /// [ChunkUploadStatus.rejected]. Null disables the age cap.
  final Duration? maximumAge;

  /// Delay before retrying after [failures] failed attempts.
  Duration delayAfter(int failures, {double spread = 0}) {
    if (failures <= 0) return Duration.zero;
    final exponent = math.min(failures - 1, 30);
    final raw = baseDelay.inMilliseconds * math.pow(2, exponent);
    final capped = math.min(raw, maximumDelay.inMilliseconds.toDouble());
    final jittered = capped * (1 + jitter * spread.clamp(-1.0, 1.0));
    return Duration(milliseconds: jittered.round());
  }

  /// Whether [chunk] has exceeded [maximumAttempts] or [maximumAge] at [nowMillis].
  bool isExhausted(
    StoredTelemetryChunk chunk,
    int nowMillis, {
    int additionalFailures = 0,
  }) {
    final attempts = maximumAttempts;
    if (attempts != null && chunk.retryCount + additionalFailures >= attempts) {
      return true;
    }
    final maxAge = maximumAge;
    if (maxAge != null &&
        chunk.endedAtMillis > 0 &&
        nowMillis - chunk.endedAtMillis >= maxAge.inMilliseconds) {
      return true;
    }
    return false;
  }

  /// Whether [chunk] may be uploaded at [nowMillis].
  bool isDue(StoredTelemetryChunk chunk, int nowMillis) {
    if (chunk.uploadStatus != ChunkUploadStatus.failed) return true;
    final lastAttempt = chunk.lastAttemptAtMillis;
    if (lastAttempt == null) return true;
    final delay = delayAfter(chunk.retryCount, spread: _spreadFor(chunk));
    return nowMillis >= lastAttempt + delay.inMilliseconds;
  }

  /// Stable value in [-1, 1] derived from the chunk ID.
  static double _spreadFor(StoredTelemetryChunk chunk) {
    var hash = 0x811c9dc5;
    for (final unit in chunk.chunkId.codeUnits) {
      hash = ((hash ^ unit) * 0x01000193) & 0xffffffff;
    }
    return hash / 0xffffffff * 2 - 1;
  }
}
