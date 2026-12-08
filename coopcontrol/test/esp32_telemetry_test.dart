import 'dart:convert';

import 'package:coopcontrol/data/models/device_state.dart';
import 'package:coopcontrol/data/models/esp32_telemetry.dart';
import 'package:flutter_test/flutter_test.dart';

/// Actual captured GET /telemetry response from the bench ESP32
/// (firmware phase2-single-float-manual-pump).
const String capturedTelemetryJson = '''
{
  "api_version": "v1",
  "device_id": "1a52b674-9446-4a40-a055-edfb0b80d18d",
  "firmware": "phase2-single-float-manual-pump",
  "uptime_ms": 28458,
  "time_synced": true,
  "wifi": { "connected": true, "rssi": -72, "ip": "10.72.70.120" },
  "scale": {
    "ready": false, "raw_counts": -12417, "calibrated": false,
    "fresh": true, "valid": true, "sample_age_ms": 51,
    "weight_g": -0.607143
  },
  "hopper": {
    "distance_cm": 212.6428, "percent": 0, "valid_pings": 3,
    "valid": true, "fresh": true, "cycle_age_ms": 1866
  },
  "reservoir": { "pin": 25, "raw": 0, "debounced": 0, "state": "RESERVOIR_EMPTY" },
  "pump": { "output": "OFF", "firmware_state": "TANK_EMPTY_LOCKOUT", "lockout": true, "fault": false },
  "auger": { "output": "OFF", "firmware_state": "FEED_IDLE", "fault": false },
  "safety": { "estop": false, "faults": ["RESERVOIR_LOCKOUT"] }
}
''';

Esp32Telemetry parseCaptured() => Esp32Telemetry.fromJson(
  jsonDecode(capturedTelemetryJson) as Map<String, dynamic>,
);

void main() {
  group('Esp32Telemetry parsing', () {
    test('parses the captured contract', () {
      final t = parseCaptured();
      expect(t.apiVersion, 'v1');
      expect(t.deviceId, '1a52b674-9446-4a40-a055-edfb0b80d18d');
      expect(t.firmware, 'phase2-single-float-manual-pump');
      expect(t.uptimeMs, 28458);
      expect(t.timeSynced, isTrue);
      expect(t.wifi.rssi, -72);
      expect(t.wifi.ip, '10.72.70.120');
    });

    test('scale preserves raw counts and uncalibrated weight', () {
      final s = parseCaptured().scale;
      expect(s.ready, isFalse);
      expect(s.rawCounts, -12417);
      expect(s.calibrated, isFalse);
      expect(s.fresh, isTrue);
      expect(s.valid, isTrue);
      expect(s.sampleAgeMs, 51);
      expect(s.weightG, closeTo(-0.607143, 0.0001));
    });

    test('hopper parses distance/percent/pings without recompute', () {
      final h = parseCaptured().hopper;
      expect(h.distanceCm, closeTo(212.6428, 0.001));
      expect(h.percent, 0);
      expect(h.validPings, 3);
      expect(h.valid, isTrue);
      expect(h.fresh, isTrue);
      expect(h.cycleAgeMs, 1866);
    });

    test('reservoir reports single float state', () {
      final r = parseCaptured().reservoir;
      expect(r.pin, 25);
      expect(r.raw, 0);
      expect(r.debounced, 0);
      expect(r.state, 'RESERVOIR_EMPTY');
    });

    test('pump reports commanded OFF + lockout, auger OFF', () {
      final p = parseCaptured().pump;
      expect(p.output, 'OFF');
      expect(p.firmwareState, 'TANK_EMPTY_LOCKOUT');
      expect(p.lockout, isTrue);
      expect(p.fault, isFalse);
      expect(parseCaptured().auger.output, 'OFF');
      expect(parseCaptured().auger.firmwareState, 'FEED_IDLE');
    });

    test('safety exposes estop and faults list', () {
      final s = parseCaptured().safety;
      expect(s.estop, isFalse);
      expect(s.faults, ['RESERVOIR_LOCKOUT']);
    });

    test('missing sections degrade to safe defaults', () {
      final t = Esp32Telemetry.fromJson(const {});
      expect(t.deviceId, '');
      expect(t.scale.weightG, isNull);
      expect(t.scale.valid, isFalse);
      expect(t.hopper.distanceCm, isNull);
      expect(t.reservoir.state, 'UNKNOWN');
      expect(t.pump.output, 'OFF');
      expect(t.safety.faults, isEmpty);
    });
  });

  group('DeviceState mapping', () {
    test('local telemetry maps to unified model', () {
      final state = DeviceState.fromEsp32Telemetry(
        parseCaptured(),
        '10.72.70.120',
        receivedAt: DateTime(2025, 1, 1),
      );
      expect(state.source, TelemetrySource.local);
      expect(state.deviceId, '1a52b674-9446-4a40-a055-edfb0b80d18d');
      expect(state.firmware, 'phase2-single-float-manual-pump');
      expect(state.wifiRssi, -72);
      expect(state.esp32Host, '10.72.70.120');
      expect(state.scaleRawCounts, -12417);
      expect(state.scaleCalibrated, isFalse);
      expect(state.hopperPercent, 0);
      expect(state.reservoirState, ReservoirState.reservoirEmpty);
      expect(state.reservoirPin, 25);
      expect(state.pumpOutput, isFalse);
      expect(state.pumpLockout, isTrue);
      expect(state.augerOutput, isFalse);
      expect(
        state.faults,
        isEmpty,
      ); // RESERVOIR_LOCKOUT filtered to safety interlock
      expect(state.safetyInterlocks, [SafetyInterlock.reservoirEmptyLockout]);
    });

    test('empty reservoir does not fabricate pump state', () {
      final state = DeviceState.fromEsp32Telemetry(
        parseCaptured(),
        '10.72.70.120',
        receivedAt: DateTime.now(),
      );
      expect(state.pumpOutput, isFalse);
      expect(state.pumpFirmwareState, 'TANK_EMPTY_LOCKOUT');
    });

    test('cloud mapping ignores trough fields and marks source cloud', () {
      final state = DeviceState.fromCloudJson({
        'feed_weight_g': 250,
        'hopper_percent': 55.0,
        'hopper_status': 'ok',
        'reservoir_status': 'low',
        'trough_status': 'ok', // legacy — must be ignored
        'trough_low': false,
        'system_state': 'idle',
        'scale_ok': true,
        'reservoir_dry': true,
        'last_seen': DateTime.now().toIso8601String(),
      });
      expect(state.source, TelemetrySource.cloud);
      expect(state.reservoirState, ReservoirState.reservoirEmpty);
      expect(state.hopperPercent, 55.0);
      expect(state.scaleWeightG, 250);
      expect(state.scaleRawCounts, isNull); // not in cloud schema
      expect(state.pumpOutput, isNull);
    });

    test('readable labels convert technical identifiers', () {
      expect(ReservoirState.waterAvailable.readableLabel, 'Water Available');
      expect(ReservoirState.reservoirEmpty.readableLabel, 'Reservoir Empty');
      expect(ReservoirState.unknown.readableLabel, 'Unknown');

      expect(SafetyInterlock.emergencyStop.shortLabel, 'EMERGENCY STOP');
      expect(SafetyInterlock.reservoirEmptyLockout.shortLabel, 'PUMP LOCKED');
      expect(
        SafetyInterlock.reservoirEmptyLockout.description,
        'The water pump is disabled because the main water reservoir is empty.',
      );

      expect(formatFaultCode('PUMP_TIMEOUT_FAULT'), 'Pump Timeout');
      expect(formatFaultCode('FEED_TIMEOUT_FAULT'), 'Feed Timeout');
      expect(formatFaultCode('SENSOR_ERROR'), 'Sensor Error');
      expect(formatFaultCode('SOME_CUSTOM_FAULT'), 'Some Custom Fault');

      expect(formatFirmwareState('WATER_IDLE'), 'Idle');
      expect(
        formatFirmwareState('WATER_TANK_EMPTY_LOCKOUT'),
        'Tank Empty Lockout',
      );
      expect(formatFirmwareState('FEED_DISPENSING'), 'Dispensing');
      expect(formatFirmwareState(null), '—');
    });
  });
}
