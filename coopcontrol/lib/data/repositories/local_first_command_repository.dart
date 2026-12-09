import 'dart:async';
import 'dart:math';

import '../../core/networking/esp32_client.dart';
import '../../features/home/dashboard_controller.dart';
import '../models/device_command.dart';
import '../models/device_state.dart';
import 'command_repository.dart';
import 'esp32_telemetry_repository.dart';

class LocalFirstCommandRepository implements CommandRepository {
  LocalFirstCommandRepository({
    required this.esp32Client,
    required this.telemetryRepository,
    required this.fallback,
    this.localTelemetryProvider,
  });

  final Esp32Client? esp32Client;
  final Esp32TelemetryRepository? telemetryRepository;
  final CommandRepository fallback;
  final DeviceState? Function()? localTelemetryProvider;
  final _controller = StreamController<DeviceCommand>.broadcast();
  final _random = Random.secure();

  @override
  Stream<DeviceCommand> get commandStream => _controller.stream;

  @override
  Future<DeviceCommand> sendCommand(DeviceCommand command) async {
    final client = esp32Client;
    if (client == null || !await _localWiFiReachable(client)) {
      return fallback.sendCommand(command);
    }

    final id = _newCommandId();
    try {
      final result = await client.postCommand(id: id, type: command.type);
      _controller.add(result);
      return result;
    } on Esp32Exception {
      // Auth failures and HTTP 4xx rejections are definitive — surface them
      // instead of reporting an uncertain outcome.
      rethrow;
    } catch (_) {
      return DeviceCommand(
        id: id,
        type: command.type,
        status: CommandStatus.uncertain,
        reason: 'No confirmation from ESP32 — check live telemetry before retrying',
        createdAt: DateTime.now(),
      );
    }
  }

  Future<bool> _localWiFiReachable(Esp32Client client) async {
    final local = localTelemetryProvider?.call();
    if (local != null &&
        DateTime.now().difference(local.updatedAt) < kLocalLiveWindow) {
      return true;
    }
    try {
      await client.getHealth();
      return true;
    } catch (_) {
      return false;
    }
  }

  String _newCommandId() {
    final bytes = List<int>.generate(16, (_) => _random.nextInt(256));
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    final hex = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-'
        '${hex.substring(12, 16)}-${hex.substring(16, 20)}-${hex.substring(20)}';
  }

  @override
  void dispose() {
    _controller.close();
    fallback.dispose();
  }
}
