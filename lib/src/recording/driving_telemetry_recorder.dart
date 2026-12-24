import 'dart:async';
import 'dart:collection';
import 'dart:math' as math;

import '../aggregation/hourly_aggregator.dart';
import '../aggregation/motion_frame_aggregator.dart';
import '../codec/telemetry_binary_codec.dart';
import '../config/telemetry_configuration.dart';
import '../event/candidate_event_detector.dart';
import '../event/event_evidence_capture.dart';
import '../event/time_ring_buffer.dart';
import '../model/effective_speed_limit.dart';
import '../model/event_candidate.dart';
import '../model/hourly_aggregate.dart';
import '../model/location_sample.dart';
import '../model/motion_frame.dart';
import '../model/osrm_match_result.dart';
import '../model/raw_motion_sample.dart';
import '../model/telemetry_chunk.dart';
import '../model/trip_result.dart';
import '../network/osrm_client.dart';
import '../network/telemetry_synchronizer.dart';
import '../storage/telemetry_store.dart';
import '../utils/id_generator.dart';
import 'location_source.dart';
import 'motion_source.dart';
import 'trip_recovery.dart';

/// Recorder state.
enum TelemetryRecorderState {
  /// Collection is idle. A failed trip save may still need to be retried.
  idle,

  /// A trip is being started.
  starting,

  /// A trip is being recorded.
  recording,

  /// A trip is being stopped and persisted.
  stopping,

  /// The recorder has been disposed and can no longer be used.
  disposed,
}

enum _TripSaveStage {
  writingTelemetry,
  writingManifest,
  closingTrip,
  readingResult,
}

class _TripSave {
  _TripSave(this.endedAtMillis);

  final int endedAtMillis;
  final String manifestChunkId = IdGenerator.create('manifest');
  _TripSaveStage stage = _TripSaveStage.writingTelemetry;
  late final int manifestChunkIndex;
  OsrmMatchResult? route;
  String? routeError;
}

/// Raw telemetry recorder with no scoring logic.
class DrivingTelemetryRecorder {
  /// Creates a recorder.
  DrivingTelemetryRecorder({
    required this.store,
    required this.motionSource,
    required this.locationSource,
    this.configuration = const TelemetryConfiguration(),
    this.osrmClient,
    this.synchronizer,
  })  : _motionAggregator = MotionFrameAggregator(
          configuration: configuration,
        ),
        _detector = CandidateEventDetector(configuration),
        _motionRing = TimeRingBuffer<RawMotionSample>(
          capacity: configuration.motionRingBufferDuration,
          timestampMillis: (value) => value.timestampMicros ~/ 1000,
        ),
        _locationRing = TimeRingBuffer<LocationSample>(
          capacity: configuration.motionRingBufferDuration,
          timestampMillis: (value) => value.timestampMillis,
        ) {
    configuration.validate();
  }

  /// Durable local storage.
  final TelemetryStore store;

  /// High-frequency motion source.
  final MotionSource motionSource;

  /// GPS source.
  final LocationSource locationSource;

  /// Recorder configuration.
  final TelemetryConfiguration configuration;

  /// Optional OSRM client used after a trip.
  final OsrmClient? osrmClient;

  /// Optional backend synchronizer.
  final TelemetrySynchronizer? synchronizer;

  final TelemetryBinaryCodec _codec = TelemetryBinaryCodec();
  final MotionFrameAggregator _motionAggregator;
  final HourlyAggregator _hourlyAggregator = HourlyAggregator();
  final CandidateEventDetector _detector;
  final TimeRingBuffer<RawMotionSample> _motionRing;
  final TimeRingBuffer<LocationSample> _locationRing;

  final StreamController<TelemetryEventCandidate> _eventController =
      StreamController<TelemetryEventCandidate>.broadcast();
  final StreamController<MotionFrame> _frameController =
      StreamController<MotionFrame>.broadcast();
  final StreamController<Object> _errorController =
      StreamController<Object>.broadcast();
  final StreamController<TelemetryRecorderState> _stateController =
      StreamController<TelemetryRecorderState>.broadcast();
  final StreamController<bool> _motionPauseController =
      StreamController<bool>.broadcast();

  StreamSubscription<RawMotionSample>? _motionSubscription;
  StreamSubscription<LocationSample>? _locationSubscription;

  final List<LocationSample> _continuousLocations = <LocationSample>[];
  final List<MotionFrame> _continuousFrames = <MotionFrame>[];
  final List<TelemetryEventCandidate> _continuousEvents =
      <TelemetryEventCandidate>[];
  final List<LocationSample> _completeLocationTrace = <LocationSample>[];
  final List<EventEvidenceCapture> _activeEvidence = <EventEvidenceCapture>[];
  final Queue<TelemetryChunk> _failedChunkWrites = Queue<TelemetryChunk>();

  Future<void> _writeTail = Future<void>.value();
  Future<void> _motionToggle = Future<void>.value();
  Timer? _checkpointTimer;
  bool _motionPaused = false;
  int? _stationarySinceMillis;
  LocationSample? _motionPausedAt;
  String? _startingTripId;
  Future<String>? _starting;
  Future<TelemetryTripResult>? _stopping;
  Future<void>? _disposing;
  _TripSave? _tripSave;
  TelemetryRecorderState _state = TelemetryRecorderState.idle;
  String? _tripId;
  int? _startedAtMillis;
  int? _chunkStartedAtMillis;
  int _chunkIndex = 0;
  int _motionFrameCount = 0;
  int _eventCount = 0;
  int _outOfOrderSampleCount = 0;
  int? _lastLocationTimestampMillis;
  int? _lastMotionTimestampMicros;
  double _rawGpsDistanceMeters = 0;
  LocationSample? _previousValidLocation;

  /// Current lifecycle state.
  TelemetryRecorderState get state => _state;

  /// Lifecycle transitions after subscription. Read [state] for the current value.
  Stream<TelemetryRecorderState> get states => _stateController.stream;

  /// Whether a trip is currently being recorded.
  bool get isRecording => _state == TelemetryRecorderState.recording;

  /// Whether [stopTrip] can retry saving the last trip in this recorder.
  bool get canRetryTripSave =>
      _state == TelemetryRecorderState.idle &&
      _tripSave != null &&
      _disposing == null;

  /// Whether motion sensors are paused because the vehicle is stationary.
  bool get isMotionPaused => _motionPaused;

  /// Emits `true` when motion sensors pause for stationary battery saving and
  /// `false` when they resume or the trip ends.
  Stream<bool> get motionPauseStates => _motionPauseController.stream;

  /// Count of arriving location or motion samples whose timestamps regressed
  /// during the current trip.
  int get outOfOrderSampleCount => _outOfOrderSampleCount;

  /// Trip identifier while a trip is starting, recording, or stopping.
  String? get activeTripId =>
      _state == TelemetryRecorderState.idle ? null : _tripId;

  /// Candidate events, exposed for optional diagnostics only.
  Stream<TelemetryEventCandidate> get candidateEvents =>
      _eventController.stream;

  /// One-second motion frames of the current trip, as they are aggregated.
  /// Useful to stream them live; they are also stored in continuous chunks.
  Stream<MotionFrame> get motionFrames => _frameController.stream;

  /// Non-fatal recorder diagnostics and source stream errors (delivered as data events).
  Stream<Object> get errors => _errorController.stream;

  /// Replaces the active device-to-vehicle axis mapping (for example after
  /// [AxisCalibrator] finishes calibrating a mounted phone).
  void updateAxisMapping(VehicleAxisMapping mapping) {
    _motionAggregator.updateAxisMapping(mapping);
    _detector.updateAxisMapping(mapping);
  }

  /// Starts a telemetry trip.
  Future<String> startTrip({
    required String userId,
    String? tripId,
    Map<String, Object?> metadata = const <String, Object?>{},
  }) async {
    _ensureNotDisposed();
    if (canRetryTripSave) {
      throw StateError(
        'Finish saving the previous trip before starting another.',
      );
    }
    if (_state != TelemetryRecorderState.idle) {
      throw StateError('Recorder must be idle before starting a trip.');
    }

    final resolvedTripId = tripId ?? IdGenerator.create('trip');
    final now = DateTime.now().toUtc().millisecondsSinceEpoch;
    _transitionTo(TelemetryRecorderState.starting);
    _startingTripId = resolvedTripId;
    final starting = Future<String>.microtask(
      () => _startTrip(resolvedTripId, userId, now, metadata),
    );
    _starting = starting;
    return starting;
  }

  Future<String> _startTrip(
    String tripId,
    String userId,
    int startedAtMillis,
    Map<String, Object?> metadata,
  ) async {
    try {
      await store.initialize();
      await store.createTrip(
        tripId: tripId,
        userId: userId,
        startedAtMillis: startedAtMillis,
        schemaVersion: TelemetryBinaryCodec.schemaVersion,
        metadata: metadata,
      );

      _tripId = tripId;
      _startedAtMillis = startedAtMillis;
      _chunkStartedAtMillis = startedAtMillis;
      _resetRuntimeBuffers();

      _motionSubscription = motionSource.samples.listen(
        _handleMotion,
        onError: _handleSourceError,
      );
      _locationSubscription = locationSource.samples.listen(
        _handleLocation,
        onError: _handleSourceError,
      );

      await locationSource.start();
      await motionSource.start();
      _transitionTo(TelemetryRecorderState.recording);
      _checkpointTimer = Timer.periodic(
        configuration.checkpointInterval,
        (_) => _checkpointBuffers(),
      );
      return tripId;
    } catch (_) {
      await _stopSources();
      _clearTrip();
      _transitionTo(TelemetryRecorderState.idle);
      rethrow;
    } finally {
      _starting = null;
      _startingTripId = null;
    }
  }

  /// Cancels subscriptions and stops both sources, reporting rather than
  /// throwing teardown errors so buffered telemetry can still be persisted.
  Future<void> _stopSources() async {
    _checkpointTimer?.cancel();
    _checkpointTimer = null;
    await _motionToggle;
    final subscriptions = <StreamSubscription<Object?>?>[
      _motionSubscription,
      _locationSubscription,
    ];
    _motionSubscription = null;
    _locationSubscription = null;
    for (final subscription in subscriptions) {
      try {
        await subscription?.cancel();
      } catch (error) {
        _reportError(error);
      }
    }
    final wasPaused = _motionPaused;
    _motionPaused = false;
    _motionPausedAt = null;
    _stationarySinceMillis = null;
    if (wasPaused && !_motionPauseController.isClosed) {
      _motionPauseController.add(false);
    }
    try {
      await motionSource.stop();
    } catch (error) {
      _reportError(error);
    }
    try {
      await locationSource.stop();
    } catch (error) {
      _reportError(error);
    }
  }

  void _reportError(Object error) {
    if (!_errorController.isClosed) _errorController.add(error);
  }

  /// Closes trips left open by an earlier process that was killed while
  /// recording, keeping every chunk that reached storage.
  ///
  /// Call at app start, before [startTrip]. The trip owned by this recorder
  /// is never touched. Do not call while another recorder instance, such as
  /// one in a background isolate, may still be writing to an open trip.
  Future<List<RecoveredTrip>> recoverInterruptedTrips() {
    _ensureNotDisposed();
    return TelemetryTripRecovery(store).recover(
      excludeTripIds: <String>{
        if (_tripId != null) _tripId!,
        if (_startingTripId != null) _startingTripId!,
      },
    );
  }

  /// Persists buffered continuous telemetry now and waits for queued writes.
  ///
  /// Call when the app moves to the background so a later kill loses as
  /// little as possible. Recording continues normally.
  Future<void> checkpoint() async {
    _ensureNotDisposed();
    _checkpointBuffers();
    await _writeTail;
  }

  void _checkpointBuffers() {
    if (!isRecording) return;
    while (_failedChunkWrites.isNotEmpty) {
      _enqueueWrite(_failedChunkWrites.removeFirst());
    }
    _enqueueContinuousFlush(
      force: false,
      endedAtMillis: DateTime.now().toUtc().millisecondsSinceEpoch,
    );
  }

  /// Updates the effective limit used only to detect a candidate speeding window.
  void updateEffectiveSpeedLimit(EffectiveSpeedLimit limit) {
    _detector.updateEffectiveSpeedLimit(limit);
  }

  /// Adds a candidate generated by an external road-context component.
  void recordExternalCandidate(TelemetryEventCandidate event) {
    if (!isRecording || _disposing != null) {
      throw StateError('A trip must be active to record a candidate.');
    }
    _registerCandidate(event);
  }

  /// Stops the trip, persists all remaining data, and optionally matches the route.
  /// If local persistence fails, call again to retry the same save.
  Future<TelemetryTripResult> stopTrip() async {
    _ensureNotDisposed();
    if (!isRecording && !canRetryTripSave) {
      throw StateError('No active telemetry trip.');
    }
    return _beginStop();
  }

  Future<TelemetryTripResult> _beginStop() {
    _transitionTo(TelemetryRecorderState.stopping);
    final stopping = Future<TelemetryTripResult>.microtask(() async {
      try {
        final result = await _saveTrip();
        _clearTrip();
        return result;
      } finally {
        _stopping = null;
        _transitionTo(TelemetryRecorderState.idle);
      }
    });
    _stopping = stopping;
    return stopping;
  }

  void _flushTripBuffers(int endedAt) {
    final partialFrame = _motionAggregator.flush();
    if (partialFrame != null) _registerFrame(partialFrame);

    for (final event in _detector.flush(endedAt)) {
      _registerCandidate(event);
    }

    _finalizeAllEvidence(endedAt);
    _enqueueContinuousFlush(force: true, endedAtMillis: endedAt);

    final hourly = _hourlyAggregator.flush();
    if (hourly != null) _enqueueHourly(hourly);
  }

  Future<void> _matchRoute(_TripSave save) async {
    final client = osrmClient;
    if (client == null || _completeLocationTrace.length < 2) return;
    try {
      final route = await client.matchTrace(_completeLocationTrace);
      save.route = route;
      await store.writeJsonArtifact(
        tripId: _tripId!,
        chunkId: IdGenerator.create('route'),
        chunkIndex: _nextChunkIndex(),
        type: TelemetryChunkType.route,
        startedAtMillis: _startedAtMillis!,
        endedAtMillis: save.endedAtMillis,
        schemaVersion: TelemetryBinaryCodec.schemaVersion,
        value: route.toJson().cast<String, Object?>(),
      );
    } catch (error) {
      save.routeError = error.toString();
      _reportError(error);
    }
  }

  Future<TelemetryTripResult> _saveTrip() async {
    if (_tripSave == null) {
      await _stopSources();
      final endedAt = DateTime.now().toUtc().millisecondsSinceEpoch;
      _tripSave = _TripSave(endedAt);
      _flushTripBuffers(endedAt);
    }
    final save = _tripSave!;

    if (save.stage == _TripSaveStage.writingTelemetry) {
      await _writeTail;
      while (_failedChunkWrites.isNotEmpty) {
        await _writeChunk(_failedChunkWrites.first);
        _failedChunkWrites.removeFirst();
      }
      await _matchRoute(save);
      save.manifestChunkIndex = _nextChunkIndex();
      save.stage = _TripSaveStage.writingManifest;
    }

    final tripMetadata = <String, Object?>{
      'rawGpsDistanceMeters': _rawGpsDistanceMeters,
      'locationSampleCount': _completeLocationTrace.length,
      'motionFrameCount': _motionFrameCount,
      'eventCount': _eventCount,
      'outOfOrderSampleCount': _outOfOrderSampleCount,
      'osrmMatchedDistanceMeters': save.route?.totalDistanceMeters,
      'osrmMatchConfidence': save.route?.weightedConfidence,
      'routeProcessingError': save.routeError,
    };

    if (save.stage == _TripSaveStage.writingManifest) {
      await store.writeJsonArtifact(
        tripId: _tripId!,
        chunkId: save.manifestChunkId,
        chunkIndex: save.manifestChunkIndex,
        type: TelemetryChunkType.tripManifest,
        startedAtMillis: _startedAtMillis!,
        endedAtMillis: save.endedAtMillis,
        schemaVersion: TelemetryBinaryCodec.schemaVersion,
        value: <String, Object?>{
          'tripId': _tripId!,
          'startedAtMillis': _startedAtMillis!,
          'endedAtMillis': save.endedAtMillis,
          'schemaVersion': TelemetryBinaryCodec.schemaVersion,
          'status': 'closed',
          'telemetry': tripMetadata,
        },
      );
      save.stage = _TripSaveStage.closingTrip;
    }
    if (save.stage == _TripSaveStage.closingTrip) {
      await store.closeTrip(
        tripId: _tripId!,
        endedAtMillis: save.endedAtMillis,
        metadataUpdates: tripMetadata,
      );
      save.stage = _TripSaveStage.readingResult;
    }

    final manifest = await store.readManifest(_tripId!);
    final pending = await store.pendingChunkCount(_tripId!);
    return TelemetryTripResult(
      tripId: _tripId!,
      startedAtMillis: _startedAtMillis!,
      endedAtMillis: save.endedAtMillis,
      rawGpsDistanceMeters: _rawGpsDistanceMeters,
      locationSampleCount: _completeLocationTrace.length,
      motionFrameCount: _motionFrameCount,
      eventCount: _eventCount,
      chunkCount: manifest.chunks.length,
      pendingUploadCount: pending,
      outOfOrderSampleCount: _outOfOrderSampleCount,
      osrmMatch: save.route,
      routeProcessingError: save.routeError,
    );
  }

  /// Runs one backend synchronization pass.
  ///
  /// Returns null when no [synchronizer] was supplied.
  Future<TelemetrySyncResult?> synchronizePendingData({
    int? maximumChunks,
  }) async {
    return synchronizer?.synchronize(maximumChunks: maximumChunks);
  }

  void _handleMotion(RawMotionSample sample) {
    if (!isRecording) return;
    final previousMicros = _lastMotionTimestampMicros;
    if (previousMicros != null && sample.timestampMicros < previousMicros) {
      _outOfOrderSampleCount++;
    } else {
      _lastMotionTimestampMicros = sample.timestampMicros;
    }
    _motionRing.add(sample);
    for (final capture in _activeEvidence) {
      if (sample.timestampMicros ~/ 1000 <= capture.captureUntilMillis) {
        capture.motionSamples.add(sample);
      }
    }

    final frame = _motionAggregator.add(sample);
    if (frame != null) _registerFrame(frame);

    for (final event in _detector.addMotion(sample)) {
      _registerCandidate(event);
    }
    _finalizeCompletedEvidence(sample.timestampMicros ~/ 1000);
    _checkChunkFlush(sample.timestampMicros ~/ 1000);
  }

  void _handleLocation(LocationSample sample) {
    if (!isRecording) return;
    final previousMillis = _lastLocationTimestampMillis;
    if (previousMillis != null && sample.timestampMillis < previousMillis) {
      _outOfOrderSampleCount++;
    } else {
      _lastLocationTimestampMillis = sample.timestampMillis;
    }
    _locationRing.add(sample);
    for (final capture in _activeEvidence) {
      if (sample.timestampMillis <= capture.captureUntilMillis) {
        capture.locationSamples.add(sample);
      }
    }

    final valid = _isValidLocation(sample);
    final hourly = _hourlyAggregator.addLocation(sample, isValid: valid);
    if (hourly != null) _enqueueHourly(hourly);

    if (valid) {
      _continuousLocations.add(sample);
      _completeLocationTrace.add(sample);
      _accumulateDistance(sample);
    }

    for (final event in _detector.addLocation(sample)) {
      _registerCandidate(event);
    }
    _finalizeCompletedEvidence(sample.timestampMillis);
    _checkChunkFlush(sample.timestampMillis);
    if (valid) _updateStationaryState(sample);
  }

  /// Pauses motion sensors after the vehicle has been stationary for
  /// [TelemetryConfiguration.stationaryDuration] and resumes them once GPS
  /// reports movement again.
  void _updateStationaryState(LocationSample sample) {
    if (!configuration.pauseMotionWhenStationary) return;
    if (_motionPaused) {
      final pausedAt = _motionPausedAt;
      final moved = pausedAt != null &&
          _haversineMeters(pausedAt, sample) > _resumeDistanceMeters;
      if (sample.speedKph >= configuration.resumeMotionSpeedKph || moved) {
        _setMotionPaused(false, sample);
      }
      return;
    }
    if (sample.speedKph > configuration.stationarySpeedKph) {
      _stationarySinceMillis = null;
      return;
    }
    final since = _stationarySinceMillis ??= sample.timestampMillis;
    if (sample.timestampMillis - since >=
        configuration.stationaryDuration.inMilliseconds) {
      _setMotionPaused(true, sample);
    }
  }

  static const double _resumeDistanceMeters = 50;

  // Approximate uncompressed DTL1 record sizes used to flush chunks before
  // they exceed chunkMaximumEstimatedBytes:
  // - LocationSample: 9 varints + 1 mock flag (~28-40 B depending on deltas).
  // - MotionFrame: start/duration + 6 × 6-field axis stats + stability/flag (~150-185 B).
  // - TelemetryEventCandidate: id + type/timing/stats + optional fields (~100-140 B).
  static const int _estimatedBytesPerLocation = 36;
  static const int _estimatedBytesPerMotionFrame = 170;
  static const int _estimatedBytesPerEvent = 120;

  void _setMotionPaused(bool paused, LocationSample at) {
    _motionPaused = paused;
    _motionPausedAt = paused ? at : null;
    _stationarySinceMillis = null;
    if (paused) {
      final frame = _motionAggregator.flush();
      if (frame != null) _registerFrame(frame);
    }
    if (!_motionPauseController.isClosed) {
      _motionPauseController.add(paused);
    }
    _motionToggle = _motionToggle.then((_) async {
      if (!isRecording) return;
      try {
        if (paused) {
          await motionSource.stop();
        } else {
          await motionSource.start();
        }
      } catch (error) {
        _reportError(error);
      }
    });
  }

  void _registerFrame(MotionFrame frame) {
    _continuousFrames.add(frame);
    if (!_frameController.isClosed) _frameController.add(frame);
    _motionFrameCount++;
    final hourly = _hourlyAggregator.addMotionFrame(frame);
    if (hourly != null) _enqueueHourly(hourly);
  }

  void _registerCandidate(TelemetryEventCandidate event) {
    _continuousEvents.add(event);
    _eventCount++;
    if (!_eventController.isClosed) _eventController.add(event);
    final hourly = _hourlyAggregator.addEvent(event);
    if (hourly != null) _enqueueHourly(hourly);

    final evidenceId = IdGenerator.create('evidence');
    final updated = event.withEvidenceChunkId(evidenceId);
    _replaceBufferedEvent(updated);
    final minimumTime = event.startedAtMillis -
        configuration.eventEvidenceBefore.inMilliseconds;
    _activeEvidence.add(
      EventEvidenceCapture(
        event: updated,
        captureUntilMillis: event.endedAtMillis +
            configuration.eventEvidenceAfter.inMilliseconds,
        initialMotion: _motionRing.since(minimumTime),
        initialLocations: _locationRing.since(minimumTime),
      ),
    );
  }

  void _replaceBufferedEvent(TelemetryEventCandidate updated) {
    final index = _continuousEvents.indexWhere((value) => value.id == updated.id);
    if (index >= 0) _continuousEvents[index] = updated;
  }

  void _finalizeCompletedEvidence(int timestampMillis) {
    final completed = _activeEvidence
        .where((capture) => capture.isCompleteAt(timestampMillis))
        .toList(growable: false);
    for (final capture in completed) {
      _activeEvidence.remove(capture);
      _enqueueEvidence(capture);
    }
  }

  void _finalizeAllEvidence(int timestampMillis) {
    final remaining = List<EventEvidenceCapture>.from(_activeEvidence);
    _activeEvidence.clear();
    for (final capture in remaining) {
      _enqueueEvidence(capture, actualEndedAtMillis: timestampMillis);
    }
  }

  void _enqueueEvidence(
    EventEvidenceCapture capture, {
    int? actualEndedAtMillis,
  }) {
    final locations = List<LocationSample>.from(capture.locationSamples)
      ..sort((a, b) => a.timestampMillis.compareTo(b.timestampMillis));
    final motionSamples = List<RawMotionSample>.from(capture.motionSamples)
      ..sort((a, b) => a.timestampMicros.compareTo(b.timestampMicros));

    // The chunk start must not exceed any captured sample timestamp, or the
    // delta encoding would fail. GPS fixes can carry timestamps earlier than
    // the nominal evidence window, for example a cached first fix.
    var start = math.max(
      _startedAtMillis!,
      capture.event.startedAtMillis -
          configuration.eventEvidenceBefore.inMilliseconds,
    );
    if (locations.isNotEmpty) {
      start = math.min(start, locations.first.timestampMillis);
    }
    if (motionSamples.isNotEmpty) {
      start = math.min(start, motionSamples.first.timestampMicros ~/ 1000);
    }

    final chunk = TelemetryChunk(
      schemaVersion: TelemetryBinaryCodec.schemaVersion,
      tripId: _tripId!,
      chunkId: capture.event.evidenceChunkId!,
      chunkIndex: _nextChunkIndex(),
      type: TelemetryChunkType.eventEvidence,
      startedAtMillis: start,
      endedAtMillis: math.max(
        capture.event.endedAtMillis,
        actualEndedAtMillis ?? capture.captureUntilMillis,
      ),
      locations: List<LocationSample>.unmodifiable(locations),
      rawMotionSamples: List<RawMotionSample>.unmodifiable(motionSamples),
      events: <TelemetryEventCandidate>[capture.event],
    );
    _enqueueWrite(chunk);
  }

  void _enqueueHourly(HourlyTelemetryAggregate aggregate) {
    final chunk = TelemetryChunk(
      schemaVersion: TelemetryBinaryCodec.schemaVersion,
      tripId: _tripId!,
      chunkId: IdGenerator.create('hour'),
      chunkIndex: _nextChunkIndex(),
      type: TelemetryChunkType.hourlyAggregate,
      startedAtMillis: aggregate.hourStartedAtMillis,
      endedAtMillis: aggregate.hourEndedAtMillis,
      hourlyAggregate: aggregate,
    );
    _enqueueWrite(chunk);
  }

  void _checkChunkFlush(int timestampMillis) {
    final start = _chunkStartedAtMillis ?? timestampMillis;
    final durationReached = timestampMillis - start >=
        configuration.chunkMaximumDuration.inMilliseconds;
    final estimatedBytes =
        _continuousLocations.length * _estimatedBytesPerLocation +
            _continuousFrames.length * _estimatedBytesPerMotionFrame +
            _continuousEvents.length * _estimatedBytesPerEvent;
    if (durationReached ||
        estimatedBytes >= configuration.chunkMaximumEstimatedBytes) {
      _enqueueContinuousFlush(
        force: false,
        endedAtMillis: timestampMillis,
      );
    }
  }

  void _enqueueContinuousFlush({
    required bool force,
    required int endedAtMillis,
  }) {
    if (_continuousLocations.isEmpty &&
        _continuousFrames.isEmpty &&
        _continuousEvents.isEmpty) {
      if (force) _chunkStartedAtMillis = endedAtMillis;
      return;
    }

    // Sort locations by timestamp so out-of-order fixes preserve their true
    // timestamps instead of being clamped to the preceding fix during delta
    // encoding. Out-of-order occurrences are recorded in outOfOrderSampleCount.
    final locations = List<LocationSample>.from(_continuousLocations)
      ..sort((a, b) => a.timestampMillis.compareTo(b.timestampMillis));
    final frames = List<MotionFrame>.from(_continuousFrames);
    final events = List<TelemetryEventCandidate>.from(_continuousEvents);
    _continuousLocations.clear();
    _continuousFrames.clear();
    _continuousEvents.clear();

    // Scan every element rather than assuming list order matches time order:
    // events complete in end order, not start order, and GPS timestamps can
    // regress. The chunk start must not exceed any contained timestamp, or
    // the delta encoding would fail.
    var start = endedAtMillis;
    var end = endedAtMillis;
    for (final value in locations) {
      start = math.min(start, value.timestampMillis);
      end = math.max(end, value.timestampMillis);
    }
    for (final value in frames) {
      start = math.min(start, value.startedAtMillis);
      end = math.max(end, value.startedAtMillis + value.durationMillis);
    }
    for (final value in events) {
      start = math.min(start, value.startedAtMillis);
      end = math.max(end, value.endedAtMillis);
    }

    final chunk = TelemetryChunk(
      schemaVersion: TelemetryBinaryCodec.schemaVersion,
      tripId: _tripId!,
      chunkId: IdGenerator.create('chunk'),
      chunkIndex: _nextChunkIndex(),
      type: TelemetryChunkType.continuous,
      startedAtMillis: start,
      endedAtMillis: end,
      locations: locations,
      motionFrames: frames,
      events: events,
    );
    _chunkStartedAtMillis = endedAtMillis;
    _enqueueWrite(chunk);
  }

  Future<void> _writeChunk(TelemetryChunk chunk) async {
    await store.writeChunk(chunk, _codec.encode(chunk));
  }

  void _enqueueWrite(TelemetryChunk chunk) {
    _writeTail = _writeTail.then((_) => _writeChunk(chunk)).catchError((
      Object error,
    ) {
      _failedChunkWrites.addLast(chunk);
      _reportError(error);
    });
  }

  int _nextChunkIndex() => _chunkIndex++;

  bool _isValidLocation(LocationSample sample) {
    return !sample.isMocked &&
        sample.accuracyMeters <= configuration.maximumLocationAccuracyMeters &&
        sample.speedKph <= configuration.maximumPlausibleSpeedKph &&
        sample.latitude >= -90 &&
        sample.latitude <= 90 &&
        sample.longitude >= -180 &&
        sample.longitude <= 180;
  }

  void _accumulateDistance(LocationSample sample) {
    final previous = _previousValidLocation;
    if (previous != null) {
      final deltaMillis = sample.timestampMillis - previous.timestampMillis;
      if (deltaMillis > 0 && deltaMillis <= 10000) {
        final distance = _haversineMeters(previous, sample);
        final maximumMeters =
            configuration.maximumPlausibleSpeedKph / 3.6 *
                (deltaMillis / 1000) *
                1.25;
        if (distance <= maximumMeters) _rawGpsDistanceMeters += distance;
      }
    }
    _previousValidLocation = sample;
  }

  double _haversineMeters(LocationSample a, LocationSample b) {
    const earthRadiusMeters = 6371000.0;
    final lat1 = _radians(a.latitude);
    final lat2 = _radians(b.latitude);
    final deltaLat = _radians(b.latitude - a.latitude);
    final deltaLon = _radians(b.longitude - a.longitude);
    final sinLat = math.sin(deltaLat / 2);
    final sinLon = math.sin(deltaLon / 2);
    final h = sinLat * sinLat +
        math.cos(lat1) * math.cos(lat2) * sinLon * sinLon;
    return earthRadiusMeters *
        2 *
        math.atan2(math.sqrt(h), math.sqrt(math.max(0, 1 - h)));
  }

  double _radians(double degrees) => degrees * math.pi / 180;

  void _handleSourceError(Object error, StackTrace stackTrace) {
    _reportError(error);
  }

  void _resetRuntimeBuffers() {
    _continuousLocations.clear();
    _continuousFrames.clear();
    _continuousEvents.clear();
    _completeLocationTrace.clear();
    _activeEvidence.clear();
    _motionRing.clear();
    _locationRing.clear();
    _motionAggregator.reset();
    _hourlyAggregator.reset();
    _detector.reset();
    _chunkIndex = 0;
    _motionFrameCount = 0;
    _eventCount = 0;
    _outOfOrderSampleCount = 0;
    _lastLocationTimestampMillis = null;
    _lastMotionTimestampMicros = null;
    _rawGpsDistanceMeters = 0;
    _previousValidLocation = null;
    _motionPaused = false;
    _motionPausedAt = null;
    _stationarySinceMillis = null;
  }

  void _clearTrip() {
    _tripId = null;
    _startedAtMillis = null;
    _chunkStartedAtMillis = null;
    _tripSave = null;
    _failedChunkWrites.clear();
    _resetRuntimeBuffers();
  }

  void _transitionTo(TelemetryRecorderState state) {
    _state = state;
    _stateController.add(state);
  }

  void _ensureNotDisposed() {
    if (_disposing != null) {
      throw StateError('Recorder has been disposed.');
    }
  }

  /// Waits for trip work, saves an active trip when possible, and closes streams.
  Future<void> dispose() => _disposing ??= Future<void>.microtask(_dispose);

  Future<void> _dispose() async {
    try {
      await _starting;
    } catch (_) {
      // The caller of startTrip receives the startup failure.
    }

    try {
      final stopping = _stopping;
      if (stopping != null) {
        await stopping;
      } else if (isRecording || _tripSave != null) {
        await _beginStop();
      }
    } catch (error) {
      _reportError(error);
    }

    await _writeTail;
    _clearTrip();
    _transitionTo(TelemetryRecorderState.disposed);
    await Future.wait<void>(<Future<void>>[
      _stateController.close(),
      _eventController.close(),
      _frameController.close(),
      _errorController.close(),
      _motionPauseController.close(),
    ]);
  }
}
