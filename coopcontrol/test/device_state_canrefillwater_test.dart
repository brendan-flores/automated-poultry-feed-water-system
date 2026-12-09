import 'package:coopcontrol/data/models/device_state.dart';
import 'package:coopcontrol/data/models/esp32_telemetry.dart';
import 'package:flutter_test/flutter_test.dart';

/// Minimal /telemetry-shaped JSON; individual tests override the pump,
/// reservoir, and safety fields that matter for the canRefillWater gate.
Map<String, dynamic> telemetryJson({
  Map<String, dynamic>? reservoir,
  Map<String, dynamic>? pump,
  Map<String, dynamic>? safety,
}) {
  return {
    'api_version': 'v1',
    'device_id': 'device-1',
    'firmware': 'test',
    'uptime_ms': 1000,
    'time_synced': true,
    'wifi': {'connected': true, 'rssi': -50, 'ip': '10.0.0.2'},
    'scale': {
      'ready': true,
      'raw_counts': 1000,
      'calibrated': true,
      'fresh': true,
      'valid': true,
      'sample_age_ms': 50,
      'weight_g': 12.0,
    },
    'hopper': {
      'distance_cm': 500.0,
      'percent': 0,
      'valid_pings': 1,
      'valid': true,
      'fresh': true,
      'cycle_age_ms': 1000,
    },
    'reservoir': reservoir ??
        {'pin': 25, 'raw': 1, 'debounced': 1, 'state': 'WATER_AVAILABLE'},
    'pump': pump ??
        {
          'output': 'OFF',
          'firmware_state': 'IDLE',
          'lockout': false,
          'fault': false,
        },
    'auger': {'output': 'OFF', 'firmware_state': 'FEED_IDLE', 'fault': false},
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
  group('DeviceState.canRefillWater', () {
    test('enabled when online, water available, idle, and fault-free', () {
      final state = localState(telemetryJson());
      expect(state.reservoirState, ReservoirState.waterAvailable);
      expect(state.canRefillWater, isTrue);
    });

    test('disabled when offline', () {
      expect(DeviceState.offline().canRefillWater, isFalse);
    });

    test('disabled while a refill is in progress (pump ON)', () {
      final state = localState(
        telemetryJson(
          pump: {
            'output': 'ON',
            'firmware_state': 'REFILLING',
            'lockout': false,
            'fault': false,
          },
        ),
      );
      expect(state.pumpOutput, isTrue);
      expect(state.canRefillWater, isFalse);
    });

    test('disabled when firmware reports WATER_REFILLING state', () {
      final state = localState(
        telemetryJson(
          pump: {
            'output': 'OFF',
            'firmware_state': 'WATER_REFILLING',
            'lockout': false,
            'fault': false,
          },
        ),
      );
      expect(state.canRefillWater, isFalse);
    });

    test('disabled when reservoir is empty / pump locked out', () {
      final json = telemetryJson(
        reservoir: {
          'pin': 25,
          'raw': 0,
          'debounced': 0,
          'state': 'RESERVOIR_EMPTY',
        },
        pump: {
          'output': 'OFF',
          'firmware_state': 'TANK_EMPTY_LOCKOUT',
          'lockout': true,
          'fault': false,
        },
        safety: {'estop': false, 'faults': ['RESERVOIR_LOCKOUT']},
      );
      final state = localState(json);
      expect(state.reservoirState, ReservoirState.reservoirEmpty);
      expect(state.pumpLockout, isTrue);
      expect(state.faults, isEmpty); // RESERVOIR_LOCKOUT filtered as interlock
      expect(state.canRefillWater, isFalse);
    });

    test('disabled when pump reports timeout fault', () {
      final state = localState(
        telemetryJson(
          pump: {
            'output': 'OFF',
            'firmware_state': 'PUMP_TIMEOUT_FAULT',
            'lockout': false,
            'fault': true,
          },
          safety: {'estop': false, 'faults': ['PUMP_TIMEOUT_FAULT']},
        ),
      );
      expect(state.pumpFault, isTrue);
      expect(state.faults, contains('PUMP_TIMEOUT_FAULT'));
      expect(state.canRefillWater, isFalse);
    });

    test('disabled when estop is latched', () {
      final state = localState(
        telemetryJson(safety: {'estop': true, 'faults': ['E-STOP']}),
      );
      expect(state.estop, isTrue);
      expect(state.canRefillWater, isFalse);
    });

    test('disabled when any other system fault is active', () {
      final state = localState(
        telemetryJson(safety: {
          'estop': false,
          'faults': ['FEED_TIMEOUT_FAULT'],
        }),
      );
      expect(state.faults, contains('FEED_TIMEOUT_FAULT'));
      expect(state.canRefillWater, isFalse);
    });
  });
}
