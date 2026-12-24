import 'dart:async';
import 'dart:io';

import 'package:driving_telemetry/driving_telemetry.dart';
import 'package:flutter_test/flutter_test.dart';

LocationSample _fix(int ms, double speedMps, {double heading = 90}) =>
    LocationSample(
      timestampMillis: ms,
      latitude: 11.57,
      longitude: 43.14,
      speedMps: speedMps,
      headingDegrees: heading,
      accuracyMeters: 5,
    );

class _FakeLocation implements LocationSource {
  final controller = StreamController<LocationSample>.broadcast();
  @override
  Stream<LocationSample> get samples => controller.stream;
  @override
  Future<void> start() async {}
  @override
  Future<void> stop() async {}
}

class _FakeMotion implements MotionSource {
  final controller = StreamController<RawMotionSample>.broadcast();
  @override
  Stream<RawMotionSample> get samples => controller.stream;
  @override
  Future<void> start() async {}
  @override
  Future<void> stop() async {}
}

void main() {
  group('AxisCalibrator', () {
    test('calibrates flat dashboard mount (vertical +z, forward -y, lateral +x)', () {
      final calibrator = AxisCalibrator(
        minimumGravitySamples: 10,
        minimumDrivingSamples: 8,
      );

      for (var i = 0; i < 10; i++) {
        calibrator.addGravitySample(const Vector3Value(0.05, -0.04, 9.81));
      }
      expect(calibrator.verticalAxis?.axis, SensorAxis.z);
      expect(calibrator.verticalAxis?.sign, 1);

      AxisCalibrationResult? result;
      var speed = 4.0;
      for (var i = 0; i <= 10; i++) {
        final accelerating = i.isEven;
        final dv = accelerating ? 1.5 : -1.2;
        speed = (speed + dv).clamp(3.5, 25.0);
        // Vehicle forward acceleration is along -y on device.
        final userAccel = Vector3Value(0.05, -dv, 0.02);
        result = calibrator.addDrivingSample(
          RawMotionSample(
            timestampMicros: (1000 + i * 1000) * 1000,
            userAcceleration: userAccel,
            gyroscope: Vector3Value.zero,
          ),
          _fix(1000 + i * 1000, speed),
        );
      }

      expect(result, isNotNull);
      expect(calibrator.isCalibrated, isTrue);
      expect(result!.mapping.isCalibrated, isTrue);
      expect(result.mapping.vertical.axis, SensorAxis.z);
      expect(result.mapping.vertical.sign, 1);
      expect(result.mapping.forward.axis, SensorAxis.y);
      expect(result.mapping.forward.sign, -1);
      expect(result.mapping.lateral.axis, SensorAxis.x);
      expect(result.mapping.lateral.sign, 1);
      expect(result.verticalConfidence, greaterThan(0.95));
      expect(result.forwardConfidence, greaterThan(0.9));
    });

    test('calibrates upright portrait windshield mount (vertical +y, forward -z, lateral -x)', () {
      final calibrator = AxisCalibrator(
        minimumGravitySamples: 10,
        minimumDrivingSamples: 8,
      );

      // Upright mount: gravity along +y, rear camera facing road (-z forward).
      for (var i = 0; i < 10; i++) {
        calibrator.addGravitySample(const Vector3Value(0.02, 9.80, -0.03));
      }
      expect(calibrator.verticalAxis?.axis, SensorAxis.y);
      expect(calibrator.verticalAxis?.sign, 1);

      AxisCalibrationResult? result;
      var speed = 5.0;
      for (var i = 0; i <= 10; i++) {
        final dv = i % 3 == 0 ? -1.4 : 1.3;
        speed = (speed + dv).clamp(4.0, 25.0);
        result = calibrator.addDrivingSample(
          RawMotionSample(
            timestampMicros: (1000 + i * 1000) * 1000,
            userAcceleration: Vector3Value(0.03, 0.01, -dv),
            gyroscope: Vector3Value.zero,
          ),
          _fix(1000 + i * 1000, speed),
        );
      }

      expect(result, isNotNull);
      expect(result!.mapping.vertical.axis, SensorAxis.y);
      expect(result.mapping.vertical.sign, 1);
      expect(result.mapping.forward.axis, SensorAxis.z);
      expect(result.mapping.forward.sign, -1);
      // vertical (+y) × forward (-z) = (-1, 0, 0) => lateral = -x.
      expect(result.mapping.lateral.axis, SensorAxis.x);
      expect(result.mapping.lateral.sign, -1);
      expect(result.mapping.isCalibrated, isTrue);
    });

    test('rejects noisy gravity and turning segments during calibration', () {
      final calibrator = AxisCalibrator(
        minimumGravitySamples: 6,
        minimumDrivingSamples: 4,
      );

      // Noisy alternating samples fail rmsSpread check.
      for (var i = 0; i < 8; i++) {
        calibrator.addGravitySample(
          Vector3Value(i.isEven ? 3.0 : -3.0, 0, 9.3),
        );
      }
      expect(calibrator.verticalAxis, isNull);

      // Now feed quiet rest window.
      for (var i = 0; i < 10; i++) {
        calibrator.addGravitySample(const Vector3Value(0, 0, 9.81));
      }
      expect(calibrator.verticalAxis?.axis, SensorAxis.z);

      // Turning samples (heading delta 35 deg or high yaw) are ignored.
      for (var i = 0; i < 6; i++) {
        final r = calibrator.addDrivingSample(
          RawMotionSample(
            timestampMicros: (1000 + i * 1000) * 1000,
            userAcceleration: const Vector3Value(2.0, -2.0, 0),
            gyroscope: const Vector3Value(0, 0, 0.6),
          ),
          _fix(1000 + i * 1000, 6.0 + i * 1.5, heading: (i * 35.0) % 360),
        );
        expect(r, isNull);
      }
      expect(calibrator.isCalibrated, isFalse);
    });

    test('recorder.updateAxisMapping marks emitted frames calibrated live', () async {
      final root = await Directory.systemTemp.createTemp('axis_live_');
      addTearDown(() => root.delete(recursive: true));
      final location = _FakeLocation();
      final motion = _FakeMotion();
      final recorder = DrivingTelemetryRecorder(
        store: FileTelemetryStore(rootDirectory: root),
        locationSource: location,
        motionSource: motion,
        configuration: const TelemetryConfiguration(
          pauseMotionWhenStationary: false,
        ),
      );

      final frames = <MotionFrame>[];
      recorder.motionFrames.listen(frames.add);
      await recorder.startTrip(userId: 'user-1');

      motion.controller.add(
        const RawMotionSample(
          timestampMicros: 1000 * 1000,
          userAcceleration: Vector3Value(0, -1, 0),
          gyroscope: Vector3Value.zero,
        ),
      );
      motion.controller.add(
        const RawMotionSample(
          timestampMicros: 2000 * 1000,
          userAcceleration: Vector3Value(0, -1, 0),
          gyroscope: Vector3Value.zero,
        ),
      );
      await pumpEventQueue();
      expect(frames, hasLength(1));
      expect(frames.first.axisMappingCalibrated, isFalse);

      recorder.updateAxisMapping(
        const VehicleAxisMapping(
          forward: SignedSensorAxis(SensorAxis.x, sign: 1),
          lateral: SignedSensorAxis(SensorAxis.y, sign: 1),
          vertical: SignedSensorAxis(SensorAxis.z, sign: 1),
          isCalibrated: true,
        ),
      );

      motion.controller.add(
        const RawMotionSample(
          timestampMicros: 3000 * 1000,
          userAcceleration: Vector3Value(2.5, 0, 0),
          gyroscope: Vector3Value.zero,
        ),
      );
      motion.controller.add(
        const RawMotionSample(
          timestampMicros: 4000 * 1000,
          userAcceleration: Vector3Value(2.5, 0, 0),
          gyroscope: Vector3Value.zero,
        ),
      );
      await pumpEventQueue();
      await recorder.stopTrip();
      expect(frames.last.axisMappingCalibrated, isTrue);
      expect(frames.last.longitudinalAcceleration.mean, closeTo(2.5, 1e-9));

      await recorder.dispose();
      await location.controller.close();
      await motion.controller.close();
    });
  });
}
