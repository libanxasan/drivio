import 'dart:convert';
import 'dart:io';

import '../model/telemetry_chunk.dart';
import '../model/trip_manifest.dart';
import 'telemetry_store.dart';

/// Retention and backpressure bounds for locally persisted telemetry.
class TelemetryRetentionPolicy {
  /// Creates a retention policy.
  ///
  /// Defaults remove uploaded chunk payloads after 24 hours, delete closed
  /// trips after 30 days, and cap total stored payload bytes at 200 MiB,
  /// evicting continuous chunks before event evidence when over budget.
  const TelemetryRetentionPolicy({
    this.uploadedPayloadMaxAge = const Duration(hours: 24),
    this.tripMaxAge = const Duration(days: 30),
    this.maximumStorageBytes = 200 * 1024 * 1024,
    this.maximumStoredChunks,
    this.evictEvidenceLast = true,
  })  : assert(maximumStorageBytes == null || maximumStorageBytes > 0),
        assert(maximumStoredChunks == null || maximumStoredChunks > 0);

  /// Age after which already-uploaded local chunk payloads are cleared.
  final Duration? uploadedPayloadMaxAge;

  /// Maximum age for closed trips (and rejected/unsent data) before deletion.
  final Duration? tripMaxAge;

  /// Upper bound on total local compressed chunk bytes across all trips.
  final int? maximumStorageBytes;

  /// Optional upper bound on total chunks with local payloads across all trips.
  final int? maximumStoredChunks;

  /// When evicting unsent chunks for backpressure, evict continuous/other
  /// chunks before [TelemetryChunkType.eventEvidence].
  final bool evictEvidenceLast;
}

/// Summary of one retention pass.
class TelemetryRetentionResult {
  /// Creates a retention summary.
  const TelemetryRetentionResult({
    required this.deletedPayloads,
    required this.deletedTrips,
    required this.reclaimedBytes,
    required this.remainingBytes,
  });

  /// Individual chunk payloads deleted locally.
  final int deletedPayloads;

  /// Whole trips removed locally.
  final int deletedTrips;

  /// Compressed payload bytes freed.
  final int reclaimedBytes;

  /// Remaining stored payload bytes after enforcement.
  final int remainingBytes;
}

class _EvictionCandidate {
  _EvictionCandidate({
    required this.tripId,
    required this.chunk,
    required this.priority,
  });

  final String tripId;
  final StoredTelemetryChunk chunk;
  final int priority;
}

/// Enforces local storage bounds and age-based cleanup on a [TelemetryStore].
class TelemetryRetentionManager {
  /// Creates a retention manager.
  const TelemetryRetentionManager({
    required this.store,
    this.policy = const TelemetryRetentionPolicy(),
    this.clock = _systemMillis,
  });

  static int _systemMillis() => DateTime.now().millisecondsSinceEpoch;

  /// Target telemetry store.
  final TelemetryStore store;

  /// Active retention bounds.
  final TelemetryRetentionPolicy policy;

  /// Wall clock in milliseconds, replaceable in tests.
  final int Function() clock;

  /// Applies age limits and storage caps, skipping any active recording trip.
  Future<TelemetryRetentionResult> enforce({
    Set<String> activeTripIds = const <String>{},
  }) async {
    await store.initialize();
    final now = clock();
    final trips = await store.listTrips();

    var deletedPayloads = 0;
    var deletedTrips = 0;
    var reclaimedBytes = 0;
    final keptTrips = <TripManifest>[];

    // 1. Delete closed trips older than tripMaxAge.
    final tripMaxAgeMs = policy.tripMaxAge?.inMilliseconds;
    for (final trip in trips) {
      final isProtected =
          trip.status == 'recording' || activeTripIds.contains(trip.tripId);
      final referenceTime = trip.endedAtMillis ?? trip.startedAtMillis;
      if (!isProtected &&
          tripMaxAgeMs != null &&
          now - referenceTime >= tripMaxAgeMs) {
        final tripBytes = trip.chunks
            .where((chunk) => !chunk.payloadDeleted)
            .fold<int>(0, (sum, chunk) => sum + chunk.byteSize);
        await store.deleteTrip(trip.tripId);
        deletedTrips++;
        reclaimedBytes += tripBytes;
        continue;
      }
      keptTrips.add(trip);
    }

    // 2. Clear local payloads for uploaded chunks past uploadedPayloadMaxAge.
    final uploadedMaxAgeMs = policy.uploadedPayloadMaxAge?.inMilliseconds;
    final candidates = <_EvictionCandidate>[];
    var remainingBytes = 0;
    var remainingChunks = 0;

    for (final trip in keptTrips) {
      final isProtected =
          trip.status == 'recording' || activeTripIds.contains(trip.tripId);
      for (final chunk in trip.chunks) {
        if (chunk.payloadDeleted) continue;
        final chunkTime = chunk.lastAttemptAtMillis ?? chunk.endedAtMillis;
        if (!isProtected &&
            uploadedMaxAgeMs != null &&
            chunk.uploadStatus == ChunkUploadStatus.uploaded &&
            now - chunkTime >= uploadedMaxAgeMs) {
          await store.deleteChunkFile(trip.tripId, chunk.chunkId);
          deletedPayloads++;
          reclaimedBytes += chunk.byteSize;
          continue;
        }
        remainingBytes += chunk.byteSize;
        remainingChunks++;
        if (!isProtected) {
          candidates.add(
            _EvictionCandidate(
              tripId: trip.tripId,
              chunk: chunk,
              priority: _evictionPriority(chunk),
            ),
          );
        }
      }
    }

    // 3. Enforce maximumStorageBytes and maximumStoredChunks caps.
    final maxBytes = policy.maximumStorageBytes;
    final maxChunks = policy.maximumStoredChunks;
    bool overBudget() =>
        (maxBytes != null && remainingBytes > maxBytes) ||
        (maxChunks != null && remainingChunks > maxChunks);

    if (overBudget() && candidates.isNotEmpty) {
      candidates.sort((a, b) {
        final p = a.priority.compareTo(b.priority);
        if (p != 0) return p;
        final t = a.chunk.endedAtMillis.compareTo(b.chunk.endedAtMillis);
        if (t != 0) return t;
        return a.chunk.chunkIndex.compareTo(b.chunk.chunkIndex);
      });

      for (final item in candidates) {
        if (!overBudget()) break;
        await store.deleteChunkFile(item.tripId, item.chunk.chunkId);
        deletedPayloads++;
        reclaimedBytes += item.chunk.byteSize;
        remainingBytes -= item.chunk.byteSize;
        remainingChunks--;
      }
    }

    return TelemetryRetentionResult(
      deletedPayloads: deletedPayloads,
      deletedTrips: deletedTrips,
      reclaimedBytes: reclaimedBytes,
      remainingBytes: remainingBytes,
    );
  }

  int _evictionPriority(StoredTelemetryChunk chunk) {
    if (chunk.uploadStatus == ChunkUploadStatus.uploaded) return 0;
    if (chunk.uploadStatus == ChunkUploadStatus.rejected) return 1;
    if (policy.evictEvidenceLast &&
        chunk.type == TelemetryChunkType.eventEvidence) {
      return 3;
    }
    return 2;
  }
}

/// Exports a stored trip's manifest and available compressed chunk files into
/// [outputDirectory] for diagnostics or manual support transfer.
///
/// Returns the exported `manifest.json` file.
Future<File> exportTripArchive(
  TelemetryStore store,
  String tripId,
  Directory outputDirectory,
) async {
  await store.initialize();
  final manifest = await store.readManifest(tripId);
  final tripDir = Directory('${outputDirectory.path}/$tripId');
  final chunksDir = Directory('${tripDir.path}/chunks');
  await chunksDir.create(recursive: true);

  for (final chunk in manifest.chunks) {
    if (chunk.payloadDeleted) continue;
    try {
      final bytes = await store.readStoredChunk(chunk);
      final extension = chunk.payloadFormat == 'json' ? 'json.gz' : 'dtl.gz';
      final output = File(
        '${chunksDir.path}/${chunk.chunkIndex}-${chunk.chunkId}.$extension',
      );
      await output.writeAsBytes(bytes, flush: true);
    } on FileSystemException {
      // Skip payloads already removed on disk.
    }
  }

  final manifestFile = File('${tripDir.path}/manifest.json');
  await manifestFile.writeAsString(
    const JsonEncoder.withIndent('  ').convert(manifest.toJson()),
    flush: true,
  );
  return manifestFile;
}
