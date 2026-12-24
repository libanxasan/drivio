import 'dart:async';

import 'package:driving_telemetry/driving_telemetry.dart';

import 'convex_session.dart';

/// Sends the current trip's GPS samples, motion frames and events to DriVio's
/// Convex deployment as they happen (`streams:publish`), in small batches.
///
/// While offline, batches are kept up to a limit and then dropped: the trip is
/// still recorded and archived, and Convex backfills the gap from the archive
/// once the recording is uploaded.
class LiveStreamPublisher {
  /// Creates a publisher for [recorder].
  LiveStreamPublisher({
    required this.recorder,
    required this.session,
    this.flushInterval = const Duration(seconds: 5),
    this.maximumPending = 600,
  });

  /// The recorder whose trips are streamed.
  final DrivingTelemetryRecorder recorder;

  /// The signed-in Convex session.
  final ConvexSession session;

  /// How often batches are sent.
  final Duration flushInterval;

  /// Items kept while sending fails; older ones are dropped (and backfilled).
  final int maximumPending;

  static const kinds = <String>['points', 'frames', 'events'];

  final _points = <Map<String, Object?>>[];
  final _frames = <Map<String, Object?>>[];
  final _events = <Map<String, Object?>>[];
  int _pointsDropped = 0;
  int _framesDropped = 0;
  int _eventsDropped = 0;
  final _subscriptions = <StreamSubscription<Object?>>[];
  Timer? _timer;
  String? _streamId;
  Future<void>? _activeFlush;
  Future<void>? _closing;

  /// Items sent since start.
  int sent = 0;

  /// When the last batch was accepted.
  DateTime? lastSentAt;

  /// The last send error, cleared by a successful send.
  Object? lastError;

  bool get _hasPending =>
      _points.isNotEmpty || _frames.isNotEmpty || _events.isNotEmpty;

  /// Starts listening to the recorder.
  void start() {
    _subscriptions
      ..add(recorder.locationSource.samples
          .listen(_onLocation, onError: (Object _) {}))
      ..add(recorder.motionFrames.listen(_onFrame))
      ..add(recorder.candidateEvents.listen(_onEvent))
      ..add(recorder.states.listen(_onState));
    _timer = Timer.periodic(flushInterval, (_) => unawaited(flush()));
  }

  void _onState(TelemetryRecorderState state) {
    if (state == TelemetryRecorderState.recording) {
      _streamId = recorder.activeTripId;
    } else if (state == TelemetryRecorderState.idle && _streamId != null) {
      final ended = _streamId!;
      _streamId = null;
      _closing = _drainAndClose(ended);
      unawaited(_closing);
    }
  }

  Future<void> _drainAndClose(String streamId) async {
    await flushAll(streamId: streamId);
    try {
      await session.mutation('streams:close', {'streamId': streamId});
    } catch (_) {
      // The deployment closes silent streams on its own.
    }
  }

  void _keep(
    List<Map<String, Object?>> list,
    Map<String, Object?> item,
    void Function() onDrop,
  ) {
    if (_streamId == null || !recorder.isRecording) return;
    list.add(item);
    if (list.length > maximumPending) {
      list.removeAt(0);
      onDrop();
    }
  }

  void _onLocation(LocationSample s) => _keep(
        _points,
        {
          't': s.timestampMillis,
          'latitude': s.latitude,
          'longitude': s.longitude,
          'speedMps': s.speedMps,
          'headingDegrees': s.headingDegrees,
          'accuracyMeters': s.accuracyMeters,
          'altitudeMeters': s.altitudeMeters,
          'speedAccuracyMps': s.speedAccuracyMps,
          'headingAccuracyDegrees': s.headingAccuracyDegrees,
          'isMocked': s.isMocked,
        },
        () => _pointsDropped++,
      );

  static Map<String, Object?> _axis(AxisStatistics a) => {
        'minimum': a.minimum,
        'maximum': a.maximum,
        'mean': a.mean,
        'standardDeviation': a.standardDeviation,
        'rms': a.rms,
        'sampleCount': a.sampleCount,
      };

  void _onFrame(MotionFrame f) => _keep(
        _frames,
        {
          't': f.startedAtMillis,
          'durationMillis': f.durationMillis,
          'longitudinalAcceleration': _axis(f.longitudinalAcceleration),
          'lateralAcceleration': _axis(f.lateralAcceleration),
          'verticalAcceleration': _axis(f.verticalAcceleration),
          'yawRate': _axis(f.yawRate),
          'pitchRate': _axis(f.pitchRate),
          'rollRate': _axis(f.rollRate),
          'phoneStability': f.phoneStability,
          'axisMappingCalibrated': f.axisMappingCalibrated,
        },
        () => _framesDropped++,
      );

  void _onEvent(TelemetryEventCandidate e) => _keep(
        _events,
        {
          't': e.startedAtMillis,
          'endedAt': e.endedAtMillis,
          'eventId': e.id,
          // The enum index, as in archived chunks, so live and backfilled events match.
          'eventType': e.type.index,
          'confidence': e.confidence,
          'minimumValue': e.minimumValue,
          'maximumValue': e.maximumValue,
          'meanValue': e.meanValue,
          if (e.latitude != null) 'latitude': e.latitude,
          if (e.longitude != null) 'longitude': e.longitude,
          if (e.speedBeforeMps != null) 'speedBeforeMps': e.speedBeforeMps,
          if (e.speedAfterMps != null) 'speedAfterMps': e.speedAfterMps,
          if (e.effectiveSpeedLimitKph != null)
            'effectiveSpeedLimitKph': e.effectiveSpeedLimitKph,
        },
        () => _eventsDropped++,
      );

  /// Sends one pending batch.
  Future<void> flush({String? streamId}) async {
    final targetStreamId = streamId ?? _streamId ?? recorder.activeTripId;
    if (_activeFlush != null || targetStreamId == null || !_hasPending) {
      return;
    }
    final task = _flushOnce(targetStreamId);
    _activeFlush = task;
    try {
      await task;
    } finally {
      if (identical(_activeFlush, task)) {
        _activeFlush = null;
      }
    }
  }

  /// Drains all buffered batches until empty or a send error occurs.
  Future<void> flushAll({String? streamId}) async {
    final targetStreamId = streamId ?? _streamId ?? recorder.activeTripId;
    if (targetStreamId == null) return;
    while (true) {
      if (_activeFlush != null) {
        await _activeFlush;
      }
      if (!_hasPending) return;
      final sentBefore = sent;
      await flush(streamId: targetStreamId);
      if (lastError != null || sent == sentBefore) return;
    }
  }

  Future<void> _flushOnce(String streamId) async {
    final points = List.of(_points.take(300));
    final frames = List.of(_frames.take(300));
    final events = List.of(_events.take(100));
    if (points.isEmpty && frames.isEmpty && events.isEmpty) return;
    final pointsDroppedBefore = _pointsDropped;
    final framesDroppedBefore = _framesDropped;
    final eventsDroppedBefore = _eventsDropped;
    try {
      await session.mutation('streams:publish', {
        'streamId': streamId,
        'kinds': kinds,
        'points': points,
        'frames': frames,
        'events': events,
      });
      _removeSent(_points, points.length, _pointsDropped - pointsDroppedBefore);
      _removeSent(_frames, frames.length, _framesDropped - framesDroppedBefore);
      _removeSent(_events, events.length, _eventsDropped - eventsDroppedBefore);
      sent += points.length + frames.length + events.length;
      lastSentAt = DateTime.now();
      lastError = null;
    } catch (error) {
      lastError = error;
    }
  }

  static void _removeSent(
    List<Map<String, Object?>> buffer,
    int sentCount,
    int droppedWhileSending,
  ) {
    final stillInBuffer = (sentCount - droppedWhileSending).clamp(0, buffer.length);
    if (stillInBuffer > 0) {
      buffer.removeRange(0, stillInBuffer);
    }
  }

  /// Stops listening.
  Future<void> stop() async {
    _timer?.cancel();
    for (final subscription in _subscriptions) {
      await subscription.cancel();
    }
    _subscriptions.clear();
    if (_closing != null) {
      await _closing;
    } else if (_activeFlush != null) {
      await _activeFlush;
    }
  }
}
