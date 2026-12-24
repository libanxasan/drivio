import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:driving_telemetry/driving_telemetry.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/stores.dart';

Future<StoredTelemetryChunk> _writeChunk(
  TelemetryStore store, {
  required String tripId,
  required String chunkId,
  required int index,
  required TelemetryChunkType type,
  required int startMs,
  required int endMs,
  int payloadBytes = 256,
}) {
  final chunk = TelemetryChunk(
    schemaVersion: TelemetryBinaryCodec.schemaVersion,
    tripId: tripId,
    chunkId: chunkId,
    chunkIndex: index,
    type: type,
    startedAtMillis: startMs,
    endedAtMillis: endMs,
  );
  // Incompressible-ish bytes so gzipped sizes are predictable and distinct.
  final raw = Uint8List.fromList(
    List<int>.generate(payloadBytes, (i) => (i * 37 + index * 13) & 0xff),
  );
  return store.writeChunk(chunk, raw);
}

void main() {
  for (final entry in storeFactories.entries) {
    group('${entry.key} retention, deletion & export', () {
      test('deletes expired trips, clears aged uploaded payloads, and evicts continuous before evidence while protecting active trips', () async {
        final root = await temporaryDirectory(addTearDown);
        final store = entry.value(root);
        await store.initialize();

        const dayMs = 24 * 60 * 60 * 1000;
        const now = 100 * dayMs;

        // 1. Old closed trip (> 30 days) -> should be deleted completely.
        await store.createTrip(
          tripId: 'old-trip',
          userId: 'user-1',
          startedAtMillis: now - 40 * dayMs,
          schemaVersion: TelemetryBinaryCodec.schemaVersion,
        );
        await _writeChunk(
          store,
          tripId: 'old-trip',
          chunkId: 'old-c0',
          index: 0,
          type: TelemetryChunkType.continuous,
          startMs: now - 40 * dayMs,
          endMs: now - 40 * dayMs + 1000,
        );
        await store.closeTrip(
          tripId: 'old-trip',
          endedAtMillis: now - 40 * dayMs + 1000,
        );

        // 2. Active recording trip -> protected even if old or over budget.
        await store.createTrip(
          tripId: 'active-trip',
          userId: 'user-1',
          startedAtMillis: now - 50 * dayMs,
          schemaVersion: TelemetryBinaryCodec.schemaVersion,
        );
        final activeChunk = await _writeChunk(
          store,
          tripId: 'active-trip',
          chunkId: 'active-c0',
          index: 0,
          type: TelemetryChunkType.continuous,
          startMs: now - 50 * dayMs,
          endMs: now - 50 * dayMs + 1000,
        );

        // 3. Recent closed trip with uploaded, rejected, continuous, and evidence chunks.
        await store.createTrip(
          tripId: 'recent-trip',
          userId: 'user-1',
          startedAtMillis: now - 2 * dayMs,
          schemaVersion: TelemetryBinaryCodec.schemaVersion,
        );
        await _writeChunk(
          store,
          tripId: 'recent-trip',
          chunkId: 'up-0',
          index: 0,
          type: TelemetryChunkType.continuous,
          startMs: now - 2 * dayMs,
          endMs: now - 2 * dayMs + 1000,
        );
        await store.markUploaded('recent-trip', 'up-0');

        await _writeChunk(
          store,
          tripId: 'recent-trip',
          chunkId: 'rej-1',
          index: 1,
          type: TelemetryChunkType.continuous,
          startMs: now - 2 * dayMs + 1000,
          endMs: now - 2 * dayMs + 2000,
        );
        await store.markRejected('recent-trip', 'rej-1', '400 bad payload');

        await _writeChunk(
          store,
          tripId: 'recent-trip',
          chunkId: 'cont-2',
          index: 2,
          type: TelemetryChunkType.continuous,
          startMs: now - 2 * dayMs + 2000,
          endMs: now - 2 * dayMs + 3000,
        );
        final evidence = await _writeChunk(
          store,
          tripId: 'recent-trip',
          chunkId: 'ev-3',
          index: 3,
          type: TelemetryChunkType.eventEvidence,
          startMs: now - 2 * dayMs + 3000,
          endMs: now - 2 * dayMs + 4000,
        );
        await store.closeTrip(
          tripId: 'recent-trip',
          endedAtMillis: now - 2 * dayMs + 4000,
        );

        // Keep at most 2 chunks total (active-c0 is protected + ev-3 must survive!).
        final manager = TelemetryRetentionManager(
          store: store,
          policy: const TelemetryRetentionPolicy(
            uploadedPayloadMaxAge: Duration(hours: 12),
            tripMaxAge: Duration(days: 30),
            maximumStorageBytes: null,
            maximumStoredChunks: 2,
            evictEvidenceLast: true,
          ),
          clock: () => now,
        );

        final result = await manager.enforce();
        expect(result.deletedTrips, 1);
        expect(result.deletedPayloads, 3); // up-0, rej-1, cont-2
        expect(result.reclaimedBytes, greaterThan(0));

        final trips = await store.listTrips();
        expect(trips.map((t) => t.tripId), isNot(contains('old-trip')));
        expect(trips.map((t) => t.tripId), containsAll(['active-trip', 'recent-trip']));

        // Active chunk and evidence chunk payloads remain readable.
        expect(await store.readStoredChunk(activeChunk), isNotEmpty);
        expect(await store.readStoredChunk(evidence), isNotEmpty);

        // Evicted chunks are marked payloadDeleted.
        final recent = await store.readManifest('recent-trip');
        final byId = {for (final c in recent.chunks) c.chunkId: c};
        expect(byId['up-0']!.payloadDeleted, isTrue);
        expect(byId['rej-1']!.payloadDeleted, isTrue);
        expect(byId['cont-2']!.payloadDeleted, isTrue);
        expect(byId['ev-3']!.payloadDeleted, isFalse);
      });

      test('deleteTripsForUser removes only matching user trips and exportTripArchive writes manifest + chunks', () async {
        final root = await temporaryDirectory(addTearDown);
        final store = entry.value(root);
        await store.initialize();

        await store.createTrip(
          tripId: 'u1-trip',
          userId: 'user-1',
          startedAtMillis: 1000,
          schemaVersion: TelemetryBinaryCodec.schemaVersion,
        );
        await _writeChunk(
          store,
          tripId: 'u1-trip',
          chunkId: 'c0',
          index: 0,
          type: TelemetryChunkType.continuous,
          startMs: 1000,
          endMs: 2000,
        );
        await store.createTrip(
          tripId: 'u2-trip',
          userId: 'user-2',
          startedAtMillis: 2000,
          schemaVersion: TelemetryBinaryCodec.schemaVersion,
        );
        await _writeChunk(
          store,
          tripId: 'u2-trip',
          chunkId: 'c0',
          index: 0,
          type: TelemetryChunkType.continuous,
          startMs: 2000,
          endMs: 3000,
        );

        final exportRoot = await temporaryDirectory(addTearDown);
        final exportedManifest = await exportTripArchive(
          store,
          'u1-trip',
          exportRoot,
        );
        expect(await exportedManifest.exists(), isTrue);
        final parsed = jsonDecode(await exportedManifest.readAsString())
            as Map<String, dynamic>;
        expect(parsed['tripId'], 'u1-trip');
        expect(
          await File('${exportRoot.path}/u1-trip/chunks/0-c0.dtl.gz').exists(),
          isTrue,
        );

        final removed = await store.deleteTripsForUser('user-1');
        expect(removed, 1);
        final remaining = await store.listTrips();
        expect(remaining.map((t) => t.tripId), ['u2-trip']);
      });
    });
  }
}
