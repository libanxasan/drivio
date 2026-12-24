import 'package:driving_telemetry/driving_telemetry.dart';
import 'package:driving_telemetry/src/aggregation/hourly_aggregator.dart';
import 'package:driving_telemetry/src/aggregation/motion_frame_aggregator.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('MotionFrameAggregator', () {
    test('aligns 1s frames, projects axes, computes stats and stability', () {
      final aggregator = MotionFrameAggregator(
        configuration: const TelemetryConfiguration(
          motionFrameDuration: Duration(seconds: 1),
        ),
      );

      // Default mapping: forward=-y, lateral=+x, vertical=+z.
      expect(
        aggregator.add(
          const RawMotionSample(
            timestampMicros: 1200 * 1000,
            userAcceleration: Vector3Value(1.0, -2.0, 0.5),
            gyroscope: Vector3Value(0.1, 0.2, 0.5),
          ),
        ),
        isNull,
      );
      expect(
        aggregator.add(
          const RawMotionSample(
            timestampMicros: 1600 * 1000,
            userAcceleration: Vector3Value(3.0, -4.0, 1.5),
            gyroscope: Vector3Value(0.3, 0.4, 1.5),
          ),
        ),
        isNull,
      );

      // Next second boundary triggers completed frame for [1000, 2000).
      final frame = aggregator.add(
        const RawMotionSample(
          timestampMicros: 2100 * 1000,
          userAcceleration: Vector3Value(0, 0, 0),
          gyroscope: Vector3Value.zero,
        ),
      );
      expect(frame, isNotNull);
      expect(frame!.startedAtMillis, 1000);
      expect(frame.durationMillis, 1000);
      expect(frame.longitudinalAcceleration.minimum, closeTo(2.0, 1e-9));
      expect(frame.longitudinalAcceleration.maximum, closeTo(4.0, 1e-9));
      expect(frame.longitudinalAcceleration.mean, closeTo(3.0, 1e-9));
      expect(frame.longitudinalAcceleration.sampleCount, 2);
      expect(frame.lateralAcceleration.mean, closeTo(2.0, 1e-9));
      expect(frame.verticalAcceleration.mean, closeTo(1.0, 1e-9));
      expect(frame.yawRate.mean, closeTo(1.0, 1e-9));
      expect(frame.axisMappingCalibrated, isFalse);
      expect(frame.phoneStability, inInclusiveRange(0.0, 1.0));

      // Flush emits the partial second frame.
      final partial = aggregator.flush();
      expect(partial, isNotNull);
      expect(partial!.startedAtMillis, 2000);
      expect(partial.durationMillis, 101);
      expect(aggregator.flush(), isNull);
    });

    test('applies updateAxisMapping dynamically to subsequent frames', () {
      final aggregator = MotionFrameAggregator(
        configuration: const TelemetryConfiguration(),
      );
      aggregator.updateAxisMapping(
        const VehicleAxisMapping(
          forward: SignedSensorAxis(SensorAxis.x, sign: 1),
          lateral: SignedSensorAxis(SensorAxis.y, sign: 1),
          vertical: SignedSensorAxis(SensorAxis.z, sign: 1),
          isCalibrated: true,
        ),
      );
      aggregator.add(
        const RawMotionSample(
          timestampMicros: 5000 * 1000,
          userAcceleration: Vector3Value(3.5, -1.0, 0.2),
          gyroscope: Vector3Value.zero,
        ),
      );
      final frame = aggregator.flush()!;
      expect(frame.axisMappingCalibrated, isTrue);
      expect(frame.longitudinalAcceleration.mean, closeTo(3.5, 1e-9));
      expect(frame.lateralAcceleration.mean, closeTo(-1.0, 1e-9));
    });
  });

  group('HourlyAggregator', () {
    LocationSample sample(
      int tsMillis,
      double lat,
      double lon,
      double speedMps,
    ) =>
        LocationSample(
          timestampMillis: tsMillis,
          latitude: lat,
          longitude: lon,
          speedMps: speedMps,
          headingDegrees: 90,
          accuracyMeters: 5,
        );

    test('accumulates distance, moving time, invalid fixes, frames, events, and rolls over hours', () {
      final aggregator = HourlyAggregator();
      const hour0 = 3600000 * 10;

      // Valid points ~111 m apart (0.001 deg latitude) over 5 seconds at 10 m/s.
      expect(
        aggregator.addLocation(sample(hour0 + 1000, 11.570, 43.14, 10), isValid: true),
        isNull,
      );
      expect(
        aggregator.addLocation(sample(hour0 + 6000, 11.571, 43.14, 10), isValid: true),
        isNull,
      );
      // Invalid point increments total count only.
      expect(
        aggregator.addLocation(sample(hour0 + 8000, 11.999, 43.14, 50), isValid: false),
        isNull,
      );
      // Large gap (> 10 s) does not add distance or moving duration.
      expect(
        aggregator.addLocation(sample(hour0 + 30000, 11.580, 43.14, 10), isValid: true),
        isNull,
      );

      aggregator.addMotionFrame(
        const MotionFrame(
          startedAtMillis: hour0 + 2000,
          durationMillis: 1000,
          longitudinalAcceleration: AxisStatistics(
            minimum: -1,
            maximum: 2,
            mean: 0.5,
            standardDeviation: 0.5,
            rms: 0.7,
            sampleCount: 25,
          ),
          lateralAcceleration: AxisStatistics.empty,
          verticalAcceleration: AxisStatistics.empty,
          yawRate: AxisStatistics.empty,
          pitchRate: AxisStatistics.empty,
          rollRate: AxisStatistics.empty,
          phoneStability: 0.9,
          axisMappingCalibrated: true,
        ),
      );
      aggregator.addEvent(
        const TelemetryEventCandidate(
          id: 'evt-1',
          type: TelemetryEventType.harshBrakingCandidate,
          startedAtMillis: hour0 + 3000,
          endedAtMillis: hour0 + 4000,
          confidence: 0.85,
          minimumValue: -4.2,
          maximumValue: -3.5,
          meanValue: -3.8,
        ),
      );

      // Crossing into next hour emits completed hour0 aggregate.
      final completed = aggregator.addLocation(
        sample(hour0 + 3600000 + 1000, 11.581, 43.14, 12),
        isValid: true,
      );
      expect(completed, isNotNull);
      expect(completed!.hourStartedAtMillis, hour0);
      expect(completed.hourEndedAtMillis, hour0 + 3600000);
      expect(completed.locationSampleCount, 4);
      expect(completed.validLocationSampleCount, 3);
      expect(completed.movingDurationMillis, 5000);
      expect(completed.distanceMeters, closeTo(111.2, 2.0));
      expect(completed.longitudinalAcceleration.sampleCount, 25);
      expect(
        completed.eventCounts[TelemetryEventType.harshBrakingCandidate],
        1,
      );

      final flushed = aggregator.flush();
      expect(flushed, isNotNull);
      expect(flushed!.hourStartedAtMillis, hour0 + 3600000);
      expect(flushed.locationSampleCount, 1);
      expect(aggregator.flush(), isNull);
    });
  });
}
