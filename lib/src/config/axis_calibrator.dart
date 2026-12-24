import 'dart:math' as math;

import '../model/location_sample.dart';
import '../model/raw_motion_sample.dart';
import '../model/vector3_value.dart';
import 'telemetry_configuration.dart';

/// Output of an [AxisCalibrator] run.
class AxisCalibrationResult {
  /// Creates a calibration result.
  const AxisCalibrationResult({
    required this.mapping,
    required this.verticalConfidence,
    required this.forwardConfidence,
    required this.gravitySampleCount,
    required this.drivingSampleCount,
  });

  /// Calibrated device-to-vehicle mapping (`isCalibrated: true`).
  final VehicleAxisMapping mapping;

  /// Alignment strength of the estimated gravity axis in `[0, 1]`.
  final double verticalConfidence;

  /// Alignment strength of the estimated forward axis in `[0, 1]`.
  final double forwardConfidence;

  /// Gravity samples used to determine the vertical axis.
  final int gravitySampleCount;

  /// Straight-line acceleration/braking samples used for the forward axis.
  final int drivingSampleCount;
}

/// Estimates a mounted phone's [VehicleAxisMapping] automatically.
///
/// Calibration runs in two stages:
/// 1. **Vertical axis from gravity at rest:** feed accelerometer readings that
///    include gravity (e.g. from `accelerometerEventStream()`) while stationary
///    via [addGravitySample]. The dominant stable axis becomes `vertical`.
/// 2. **Forward axis from GPS longitudinal acceleration:** feed paired
///    [RawMotionSample] (user acceleration) and [LocationSample] samples via
///    [addDrivingSample] while accelerating or braking smoothly in a straight
///    line. Correlating non-vertical acceleration with GPS speed changes
///    identifies `forward`.
/// 3. **Lateral axis via right-hand rule:** derived as `vertical × forward`,
///    matching the default [VehicleAxisMapping] convention (`+x` lateral when
///    `forward = -y` and `vertical = +z`).
class AxisCalibrator {
  /// Creates a calibrator.
  AxisCalibrator({
    this.minimumGravitySamples = 20,
    this.minimumDrivingSamples = 15,
    this.minimumDrivingSpeedKph = 10,
    this.maximumHeadingChangeDegrees = 10,
    this.maximumYawRateRadS = 0.25,
    this.minimumGpsAccelerationMps2 = 0.6,
    this.maximumLocationAccuracyMeters = 25,
  });

  /// Minimum stationary gravity samples required to lock the vertical axis.
  final int minimumGravitySamples;

  /// Minimum straight-line acceleration/braking observations required to lock
  /// the forward axis.
  final int minimumDrivingSamples;

  /// Minimum GPS speed for forward-axis correlation.
  final double minimumDrivingSpeedKph;

  /// Maximum GPS heading change between consecutive fixes for straight-line
  /// segments.
  final double maximumHeadingChangeDegrees;

  /// Maximum gyroscope yaw magnitude for straight-line segments.
  final double maximumYawRateRadS;

  /// Minimum `|dv/dt|` from GPS before correlating with user acceleration.
  final double minimumGpsAccelerationMps2;

  /// Maximum GPS accuracy accepted for calibration.
  final double maximumLocationAccuracyMeters;

  final List<Vector3Value> _gravitySamples = <Vector3Value>[];
  SignedSensorAxis? _vertical;
  double _verticalConfidence = 0;

  LocationSample? _previousLocation;
  final Map<SensorAxis, double> _forwardCorrelation = <SensorAxis, double>{
    SensorAxis.x: 0,
    SensorAxis.y: 0,
    SensorAxis.z: 0,
  };
  double _forwardEnergy = 0;
  int _drivingSampleCount = 0;
  AxisCalibrationResult? _result;

  /// Whether calibration has produced a [VehicleAxisMapping].
  bool get isCalibrated => _result != null;

  /// The calibrated vertical axis, once gravity calibration succeeds.
  SignedSensorAxis? get verticalAxis => _vertical;

  /// Completed calibration result, or null until enough samples are collected.
  AxisCalibrationResult? get result => _result;

  /// Feeds a raw accelerometer sample (including gravity, ~9.81 m/s²) taken
  /// while the vehicle and phone are stationary.
  ///
  /// Returns the locked vertical axis once enough stable samples are collected.
  SignedSensorAxis? addGravitySample(Vector3Value accelerometerWithGravity) {
    final mag = accelerometerWithGravity.magnitude;
    if (!mag.isFinite || mag < 7.0 || mag > 12.5) return _vertical;
    _gravitySamples.add(accelerometerWithGravity);
    if (_gravitySamples.length < minimumGravitySamples) return _vertical;

    var sumX = 0.0;
    var sumY = 0.0;
    var sumZ = 0.0;
    for (final s in _gravitySamples) {
      sumX += s.x;
      sumY += s.y;
      sumZ += s.z;
    }
    final n = _gravitySamples.length;
    final mean = Vector3Value(sumX / n, sumY / n, sumZ / n);
    final meanMag = mean.magnitude;
    if (meanMag < 7.0 || meanMag > 12.5) return _vertical;

    // Reject noisy or moving bursts where samples spread far from their mean.
    var sqDist = 0.0;
    for (final s in _gravitySamples) {
      final dx = s.x - mean.x;
      final dy = s.y - mean.y;
      final dz = s.z - mean.z;
      sqDist += dx * dx + dy * dy + dz * dz;
    }
    final rmsSpread = math.sqrt(sqDist / n);
    if (rmsSpread > 0.8) {
      // Drop the oldest half and keep collecting a quieter rest window.
      _gravitySamples.removeRange(0, n ~/ 2);
      return _vertical;
    }

    final components = <(SensorAxis, double)>[
      (SensorAxis.x, mean.x),
      (SensorAxis.y, mean.y),
      (SensorAxis.z, mean.z),
    ]..sort((a, b) => b.$2.abs().compareTo(a.$2.abs()));

    final dominant = components.first;
    final alignment = (dominant.$2.abs() / meanMag).clamp(0.0, 1.0).toDouble();
    if (alignment < 0.75) return _vertical;

    _vertical = SignedSensorAxis(
      dominant.$1,
      sign: dominant.$2 >= 0 ? 1 : -1,
    );
    _verticalConfidence = alignment;
    return _vertical;
  }

  /// Feeds a paired [RawMotionSample] (linear acceleration without gravity)
  /// and [LocationSample] while driving.
  ///
  /// Returns an [AxisCalibrationResult] once the forward and lateral axes are
  /// confidently identified.
  AxisCalibrationResult? addDrivingSample(
    RawMotionSample motion,
    LocationSample location,
  ) {
    if (_result != null) return _result;
    final vertical = _vertical;
    if (vertical == null) return null;
    if (location.isMocked ||
        !location.accuracyMeters.isFinite ||
        location.accuracyMeters > maximumLocationAccuracyMeters ||
        !location.speedMps.isFinite) {
      return null;
    }

    final previous = _previousLocation;
    _previousLocation = location;
    if (previous == null) return null;

    final dtSeconds = (location.timestampMillis - previous.timestampMillis) / 1000.0;
    if (dtSeconds <= 0.2 || dtSeconds > 3.0) return null;
    if (location.speedKph < minimumDrivingSpeedKph ||
        previous.speedKph < minimumDrivingSpeedKph * 0.5) {
      return null;
    }

    final headingDelta = _angularDifferenceDegrees(
      previous.headingDegrees,
      location.headingDegrees,
    );
    if (headingDelta > maximumHeadingChangeDegrees) return null;
    if (vertical.project(motion.gyroscope).abs() > maximumYawRateRadS) {
      return null;
    }

    final gpsAccel = (location.speedMps - previous.speedMps) / dtSeconds;
    if (gpsAccel.abs() < minimumGpsAccelerationMps2 || gpsAccel.abs() > 12.0) {
      return null;
    }

    final accel = motion.userAcceleration;
    for (final axis in SensorAxis.values) {
      if (axis == vertical.axis) continue;
      final reading = _axisValue(accel, axis);
      _forwardCorrelation[axis] = _forwardCorrelation[axis]! + reading * gpsAccel;
    }
    _forwardEnergy += gpsAccel.abs() * accel.magnitude;
    _drivingSampleCount++;

    if (_drivingSampleCount < minimumDrivingSamples || _forwardEnergy <= 0) {
      return null;
    }

    final candidates = SensorAxis.values
        .where((axis) => axis != vertical.axis)
        .map((axis) => (axis, _forwardCorrelation[axis]!))
        .toList()
      ..sort((a, b) => b.$2.abs().compareTo(a.$2.abs()));

    final best = candidates.first;
    final other = candidates.last;
    final total = best.$2.abs() + other.$2.abs();
    if (total <= 0) return null;
    final confidence = (best.$2.abs() / total).clamp(0.0, 1.0).toDouble();
    if (confidence < 0.72) return null;

    final forward = SignedSensorAxis(best.$1, sign: best.$2 >= 0 ? 1 : -1);
    final lateral = _crossProductAxis(vertical, forward);
    _result = AxisCalibrationResult(
      mapping: VehicleAxisMapping(
        forward: forward,
        lateral: lateral,
        vertical: vertical,
        isCalibrated: true,
      ),
      verticalConfidence: _verticalConfidence,
      forwardConfidence: confidence,
      gravitySampleCount: _gravitySamples.length,
      drivingSampleCount: _drivingSampleCount,
    );
    return _result;
  }

  /// Clears collected calibration samples and results.
  void reset() {
    _gravitySamples.clear();
    _vertical = null;
    _verticalConfidence = 0;
    _previousLocation = null;
    _forwardCorrelation.updateAll((_, __) => 0);
    _forwardEnergy = 0;
    _drivingSampleCount = 0;
    _result = null;
  }

  static double _axisValue(Vector3Value value, SensorAxis axis) => switch (axis) {
        SensorAxis.x => value.x,
        SensorAxis.y => value.y,
        SensorAxis.z => value.z,
      };

  static double _angularDifferenceDegrees(double a, double b) {
    final diff = (a - b).abs() % 360.0;
    return diff > 180.0 ? 360.0 - diff : diff;
  }

  /// Computes the basis vector `a × b` for orthogonal signed coordinate axes.
  static SignedSensorAxis _crossProductAxis(
    SignedSensorAxis a,
    SignedSensorAxis b,
  ) {
    final va = _basisVector(a);
    final vb = _basisVector(b);
    final cx = va.$2 * vb.$3 - va.$3 * vb.$2;
    final cy = va.$3 * vb.$1 - va.$1 * vb.$3;
    final cz = va.$1 * vb.$2 - va.$2 * vb.$1;
    if (cx != 0) return SignedSensorAxis(SensorAxis.x, sign: cx > 0 ? 1 : -1);
    if (cy != 0) return SignedSensorAxis(SensorAxis.y, sign: cy > 0 ? 1 : -1);
    return SignedSensorAxis(SensorAxis.z, sign: cz >= 0 ? 1 : -1);
  }

  static (int, int, int) _basisVector(SignedSensorAxis axis) =>
      switch (axis.axis) {
        SensorAxis.x => (axis.sign, 0, 0),
        SensorAxis.y => (0, axis.sign, 0),
        SensorAxis.z => (0, 0, axis.sign),
      };
}
