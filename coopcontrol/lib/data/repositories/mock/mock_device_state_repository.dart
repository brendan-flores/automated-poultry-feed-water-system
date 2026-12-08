import 'dart:async';

import '../../models/device_state.dart';
import '../device_state_repository.dart';

/// Mock implementation of DeviceStateRepository.
/// Returns simulated data for UI testing — shaped like a local ESP32
/// telemetry snapshot so the dashboard exercises the full field set.
class MockDeviceStateRepository implements DeviceStateRepository {
  final _controller = StreamController<DeviceState>.broadcast();
  Timer? _timer;

  MockDeviceStateRepository() {
    Future.microtask(() {
      _startSimulation();
      _controller.add(_generateMockState());
    });
  }

  void _startSimulation() {
    _timer = Timer.periodic(const Duration(seconds: 10), (_) {
      _updateState();
    });
  }

  void _updateState() {
    _controller.add(_generateMockState());
  }

  DeviceState _generateMockState() {
    return DeviceState(
      source: TelemetrySource.local,
      updatedAt: DateTime.now(),
      deviceId: 'mock-device',
      firmware: 'mock',
      wifiConnected: true,
      wifiRssi: -55,
      wifiIp: '192.168.1.99',
      esp32Host: '192.168.1.99',
      scaleReady: true,
      scaleRawCounts: 884512,
      scaleWeightG: 250,
      scaleCalibrated: false,
      scaleValid: true,
      scaleFresh: true,
      scaleSampleAgeMs: 40,
      hopperDistanceCm: 42.5,
      hopperPercent: 68,
      hopperValidPings: 3,
      hopperValid: true,
      hopperFresh: true,
      hopperCycleAgeMs: 900,
      reservoirPin: 25,
      reservoirRaw: 1,
      reservoirDebounced: 1,
      reservoirState: ReservoirState.waterAvailable,
      pumpOutput: false,
      pumpFirmwareState: 'IDLE',
      pumpLockout: false,
      pumpFault: false,
      augerOutput: false,
      augerFirmwareState: 'FEED_IDLE',
      augerFault: false,
      estop: false,
      faults: const [],
    );
  }

  @override
  Stream<DeviceState> get deviceStateStream {
    return _controller.stream;
  }

  @override
  Future<DeviceState?> getCurrentState() async {
    return _generateMockState();
  }

  @override
  void dispose() {
    _timer?.cancel();
    _controller.close();
  }
}
