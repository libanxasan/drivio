import 'package:driving_telemetry/driving_telemetry.dart';
import 'package:driving_telemetry/src/event/candidate_event_detector.dart';
import 'package:driving_telemetry/src/event/event_evidence_capture.dart';
import 'package:flutter_test/flutter_test.dart';

RawMotionSample _motion(
  int ms, {
  Vector3Value accel = Vector3Value.zero,
  Vector3Value gyro = Vector3Value.zero,
}) =>
    RawMotionSample(
      timestampMicros: ms * 1000,
      userAcceleration: accel,
      gyroscope: gyro,
    );

LocationSample _loc(
  int ms, {
  double speedMps = 15,
  double accuracy = 5,
  bool mocked = false,
}) =>
    LocationSample(
      timestampMillis: ms,
      latitude: 11.57,
      longitude: 43.14,
      speedMps: speedMps,
      headingDegrees: 90,
      accuracyMeters: accuracy,
      isMocked: mocked,
    );

void main() {
  group('CandidateEventDetector', () {
    test('detects harsh braking, enforces minimum duration and cooldown, and reflects calibration confidence', () {
      final detector = CandidateEventDetector(
        const TelemetryConfiguration(
          minimumEventDuration: Duration(milliseconds: 300),
          eventCooldown: Duration(seconds: 4),
        ),
      );

      detector.addLocation(_loc(1000, speedMps: 20));

      // Too short (100ms) -> ignored.
      expect(
        detector.addMotion(_motion(1000, accel: const Vector3Value(0, 4.5, 0))),
        isEmpty,
      );
      expect(
        detector.addMotion(_motion(1100, accel: const Vector3Value(0, 4.5, 0))),
        isEmpty,
      );
      expect(detector.addMotion(_motion(1200)), isEmpty);

      // Long enough (400ms): forward = -y, so +4.5 on y = -4.5 m/s² longitudinal (braking).
      expect(
        detector.addMotion(_motion(2000, accel: const Vector3Value(0, 4.5, 0))),
        isEmpty,
      );
      expect(
        detector.addMotion(_motion(2400, accel: const Vector3Value(0, 5.0, 0))),
        isEmpty,
      );
      final braking = detector.addMotion(_motion(2500));
      expect(braking, hasLength(1));
      expect(braking.single.type, TelemetryEventType.harshBrakingCandidate);
      expect(braking.single.confidence, closeTo(0.58, 1e-9));
      expect(braking.single.metadata['axisMappingCalibrated'], isFalse);

      // Within 4 s cooldown -> suppressed.
      detector.addMotion(_motion(3000, accel: const Vector3Value(0, 4.5, 0)));
      detector.addMotion(_motion(3500, accel: const Vector3Value(0, 4.5, 0)));
      expect(detector.addMotion(_motion(3600)), isEmpty);

      // Update axis mapping to calibrated and trigger after cooldown.
      detector.updateAxisMapping(
        const VehicleAxisMapping(
          forward: SignedSensorAxis(SensorAxis.y, sign: -1),
          lateral: SignedSensorAxis(SensorAxis.x),
          vertical: SignedSensorAxis(SensorAxis.z),
          isCalibrated: true,
        ),
      );
      detector.addMotion(_motion(7000, accel: const Vector3Value(0, 4.5, 0)));
      detector.addMotion(_motion(7500, accel: const Vector3Value(0, 4.5, 0)));
      final calibratedBraking = detector.addMotion(_motion(7600));
      expect(calibratedBraking, hasLength(1));
      expect(calibratedBraking.single.confidence, closeTo(0.88, 1e-9));
      expect(calibratedBraking.single.metadata['axisMappingCalibrated'], isTrue);
    });

    test('detects swerving, speeding, gps quality loss, phone movement, and flushes active events', () {
      final detector = CandidateEventDetector(
        const TelemetryConfiguration(
          minimumEventDuration: Duration(milliseconds: 300),
          minimumSpeedingDuration: Duration(seconds: 2),
          speedingToleranceKph: 5,
        ),
      );
      detector.updateEffectiveSpeedLimit(
        const EffectiveSpeedLimit(
          speedKph: 50,
          source: SpeedLimitSource.openStreetMap,
          confidence: 0.9,
        ),
      );

      // Speeding at 72 km/h (20 m/s) for 3 seconds.
      detector.addLocation(_loc(1000, speedMps: 20));
      detector.addLocation(_loc(4000, speedMps: 20));
      final speeding = detector.addLocation(_loc(5000, speedMps: 12));
      expect(
        speeding.map((e) => e.type),
        contains(TelemetryEventType.speedingCandidate),
      );
      expect(speeding.single.effectiveSpeedLimitKph, 50);

      // Swerving while moving above minimum maneuver speed (12 m/s = 43.2 km/h).
      detector.addMotion(
        _motion(
          6000,
          accel: const Vector3Value(4.2, 0, 0),
          gyro: const Vector3Value(0, 0, 0.9),
        ),
      );
      detector.addMotion(
        _motion(
          6400,
          accel: const Vector3Value(4.5, 0, 0),
          gyro: const Vector3Value(0, 0, 1.0),
        ),
      );
      final swerve = detector.addMotion(_motion(6500));
      expect(
        swerve.map((e) => e.type),
        contains(TelemetryEventType.swervingCandidate),
      );

      // Phone movement when nearly stopped.
      detector.addLocation(_loc(8000, speedMps: 0.5));
      detector.addMotion(_motion(8100, gyro: const Vector3Value(3.0, 0, 0)));
      detector.addMotion(_motion(8400, gyro: const Vector3Value(3.0, 0, 0)));
      final phone = detector.addMotion(_motion(8500));
      expect(
        phone.map((e) => e.type),
        contains(TelemetryEventType.phoneMovement),
      );

      // GPS quality loss flushed when trip ends.
      detector.addLocation(_loc(10000, speedMps: 10, accuracy: 80));
      detector.addLocation(_loc(16000, speedMps: 10, accuracy: 90));
      final flushed = detector.flush(16500);
      expect(
        flushed.map((e) => e.type),
        contains(TelemetryEventType.gpsQualityLoss),
      );
    });
  });

  group('EventEvidenceCapture', () {
    test('copies initial buffers and completes at captureUntilMillis', () {
      final initialMotion = <RawMotionSample>[_motion(1000)];
      final initialLocations = <LocationSample>[_loc(1000)];
      final capture = EventEvidenceCapture(
        event: const TelemetryEventCandidate(
          id: 'evt-1',
          type: TelemetryEventType.harshAccelerationCandidate,
          startedAtMillis: 1000,
          endedAtMillis: 1400,
          confidence: 0.8,
          minimumValue: 3.1,
          maximumValue: 3.8,
          meanValue: 3.5,
        ),
        captureUntilMillis: 6400,
        initialMotion: initialMotion,
        initialLocations: initialLocations,
      );

      initialMotion.clear();
      initialLocations.clear();
      expect(capture.motionSamples, hasLength(1));
      expect(capture.locationSamples, hasLength(1));
      expect(capture.isCompleteAt(6399), isFalse);
      expect(capture.isCompleteAt(6400), isTrue);
    });
  });
}
