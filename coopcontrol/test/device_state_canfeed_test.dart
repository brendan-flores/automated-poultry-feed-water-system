import 'package:coopcontrol/data/models/device_state.dart';
import 'package:coopcontrol/data/models/esp32_telemetry.dart';
import 'package:flutter_test/flutter_test.dart';

/// Minimal /telemetry-shaped JSON; individual tests override the fields that
/// matter for the canFeed gate.
Map<String, dynamic> telemetryJson({
  Map<String, dynamic>? scale,
  Map<String, dynamic>? hopper,
  Map<String, dynamic>? auger,
  Map<String, dynamic>? safety,
}) {
  return {
    'api_version': 'v1',
    'device_id': 'device-1',
    'firmware': 'test',
    'uptime_ms': 1000,
    'time_synced': true,
    'wifi': {'connected': true, 'rssi': -50, 'ip': '10.0.0.2'},
    'scale': scale ??
        {
          'ready': false,
          'raw_counts': -1,
          'calibrated': false, // HX711 uncalibrated — must NOT block Feed Now
          'fresh': true,
          'valid': true,
          'sample_age_ms': 50,
          'weight_g': null,
        },
    'hopper': hopper ??
        {
          'distance_cm': 500.0,
          'percent': 0, // empty hopper — must NOT block bench feed testing
          'valid_pings': 1,
          'valid': true,
          'fresh': true,
          'cycle_age_ms': 1000,
        },
    'reservoir': {'pin': 25, 'raw': 1, 'debounced': 1, 'state': 'WATER_AVAILABLE'},
    'pump': {
      'output': 'OFF',
      'firmware_state': 'IDLE',
      'lockout': false,
      'fault': false,
    },
    'auger': auger ??
        {'output': 'OFF', 'firmware_state': 'FEED_IDLE', 'fault': false},
    'safety': safety ?? {'estop': false, 'faults': ['none']},
  };
}

DeviceState localState(Map<String, dynamic> json) {
  final t = Esp32Telemetry.fromJson(json);
  return DeviceState.fromEsp32Telemetry(
    t,
    '10.0.0.2',
    receivedAt: DateTime.now(),
  );
}

void main() {
  group('DeviceState.canFeed', () {
    test('enabled when online and fault-free with uncalibrated scale', () {
      final state = localState(telemetryJson());
      expect(state.scaleCalibrated, isFalse);
      expect(state.scaleReady, isFalse);
      expect(state.hopperPercent, 0);
      expect(state.canFeed, isTrue);
    });

    test('disabled when offline', () {
      expect(DeviceState.offline().canFeed, isFalse);
    });

    test('disabled while auger is dispensing', () {
      final state = localState(
        telemetryJson(
          auger: {
            'output': 'ON',
            'firmware_state': 'DISPENSING',
            'fault': false,
          },
        ),
      );
      expect(state.canFeed, isFalse);
    });

    test('disabled when estop is latched', () {
      final state = localState(
        telemetryJson(safety: {'estop': true, 'faults': ['E-STOP']}),
      );
      expect(state.canFeed, isFalse);
    });

    test('disabled when a system fault is active', () {
      final state = localState(
        telemetryJson(safety: {
          'estop': false,
          'faults': ['FEED_TIMEOUT_FAULT'],
        }),
      );
      expect(state.faults, contains('FEED_TIMEOUT_FAULT'));
      expect(state.canFeed, isFalse);
    });

    test('RESERVOIR_LOCKOUT alone does not disable Feed Now', () {
      final json = telemetryJson();
      json['reservoir'] = {
        'pin': 25,
        'raw': 0,
        'debounced': 0,
        'state': 'RESERVOIR_EMPTY',
      };
      json['pump'] = {
        'output': 'OFF',
        'firmware_state': 'TANK_EMPTY_LOCKOUT',
        'lockout': true,
        'fault': false,
      };
      json['safety'] = {
        'estop': false,
        'faults': ['RESERVOIR_LOCKOUT'],
      };
      final state = localState(json);
      expect(state.faults, isEmpty); // filtered as safety interlock
      expect(state.canFeed, isTrue);
    });
  });
}
