import 'dart:async';

import 'package:coopcontrol/core/networking/esp32_client.dart';
import 'package:coopcontrol/data/models/device_command.dart';
import 'package:coopcontrol/data/repositories/command_repository.dart';
import 'package:coopcontrol/data/repositories/esp32_telemetry_repository.dart';
import 'package:coopcontrol/data/repositories/local_first_command_repository.dart';
import 'package:flutter_test/flutter_test.dart';

class FakeFallbackRepository implements CommandRepository {
  int sendCount = 0;
  @override
  Future<DeviceCommand> sendCommand(DeviceCommand command) async {
    sendCount++;
    return command.copyWith(status: CommandStatus.pending);
  }

  @override
  Stream<DeviceCommand> get commandStream => const Stream.empty();

  @override
  void dispose() {}
}

class FakeEsp32Client extends Esp32Client {
  FakeEsp32Client({this.healthError, this.commandError, this.result})
    : super(host: 'coopcontrol.local');

  final Object? healthError;
  final Object? commandError;
  final DeviceCommand? result;
  int postCount = 0;

  @override
  Future<Esp32Health> getHealth() async {
    final error = healthError;
    if (error != null) throw error;
    return const Esp32Health(
      deviceId: 'device',
      firmware: 'test',
      uptimeS: 1,
      wifiConnected: true,
      rssi: -50,
    );
  }

  @override
  Future<DeviceCommand> postCommand({
    required String id,
    required CommandType type,
  }) async {
    postCount++;
    final error = commandError;
    if (error != null) throw error;
    return result!;
  }
}

class FakeTelemetryRepository extends Esp32TelemetryRepository {
  FakeTelemetryRepository() : super(client: FakeEsp32Client());
}

DeviceCommand localCommand(CommandStatus status) => DeviceCommand(
  id: 'local-id',
  type: CommandType.feedNow,
  status: status,
  reason: 'test',
  createdAt: DateTime.now(),
);

void main() {
  test('uses local HTTP only when ESP32 health is reachable', () async {
    final fallback = FakeFallbackRepository();
    final client = FakeEsp32Client(result: localCommand(CommandStatus.executed));
    final repo = LocalFirstCommandRepository(
      esp32Client: client,
      telemetryRepository: FakeTelemetryRepository(),
      fallback: fallback,
    );

    final result = await repo.sendCommand(
      DeviceCommand(
        id: '',
        type: CommandType.feedNow,
        status: CommandStatus.pending,
        createdAt: DateTime.now(),
      ),
    );

    expect(client.postCount, 1);
    expect(fallback.sendCount, 0);
    expect(result.status, CommandStatus.executed);
  });

  test('delegates to fallback when local Wi-Fi is offline', () async {
    final fallback = FakeFallbackRepository();
    final client = FakeEsp32Client(
      healthError: const Esp32Exception('offline'),
    );
    final repo = LocalFirstCommandRepository(
      esp32Client: client,
      telemetryRepository: FakeTelemetryRepository(),
      fallback: fallback,
    );

    await repo.sendCommand(
      DeviceCommand(
        id: '',
        type: CommandType.feedNow,
        status: CommandStatus.pending,
        createdAt: DateTime.now(),
      ),
    );

    expect(client.postCount, 0);
    expect(fallback.sendCount, 1);
  });

  test('returns uncertain and never delegates after local POST failure', () async {
    final fallback = FakeFallbackRepository();
    final client = FakeEsp32Client(
      commandError: TimeoutException('transport timeout'),
    );
    final repo = LocalFirstCommandRepository(
      esp32Client: client,
      telemetryRepository: FakeTelemetryRepository(),
      fallback: fallback,
    );

    final result = await repo.sendCommand(
      DeviceCommand(
        id: '',
        type: CommandType.feedNow,
        status: CommandStatus.pending,
        createdAt: DateTime.now(),
      ),
    );

    expect(client.postCount, 1);
    expect(fallback.sendCount, 0);
    expect(result.status, CommandStatus.uncertain);
  });

  test('propagates HTTP client errors instead of reporting uncertain', () async {
    final fallback = FakeFallbackRepository();
    final client = FakeEsp32Client(
      commandError: const Esp32ClientException(
        statusCode: 422,
        serverError: 'unsupported_command',
        message: 'ESP32 HTTP 422: unsupported_command',
      ),
    );
    final repo = LocalFirstCommandRepository(
      esp32Client: client,
      telemetryRepository: FakeTelemetryRepository(),
      fallback: fallback,
    );

    await expectLater(
      repo.sendCommand(
        DeviceCommand(
          id: '',
          type: CommandType.refillWater,
          status: CommandStatus.pending,
          createdAt: DateTime.now(),
        ),
      ),
      throwsA(isA<Esp32ClientException>()),
    );
    expect(fallback.sendCount, 0);
  });
}
