import 'dart:async';

import 'package:coopcontrol/core/networking/device_discovery_service.dart';
import 'package:coopcontrol/core/networking/esp32_client.dart';
import 'package:coopcontrol/core/networking/esp32_settings.dart';
import 'package:coopcontrol/data/repositories/esp32_telemetry_repository.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('UDP announce parsing', () {
    test('parses coopcontrol_announce JSON', () {
      const payload =
          '{"type":"coopcontrol_announce","device_id":"dev-123",'
          '"ip":"192.168.1.50","port":80,"firmware":"phase2"}';
      final d = DeviceDiscoveryService.parseAnnouncePacket(payload);
      expect(d, isNotNull);
      expect(d!.ip, '192.168.1.50');
      expect(d.port, 80);
      expect(d.deviceId, 'dev-123');
      expect(d.firmware, 'phase2');
    });

    test('rejects non-announce payloads', () {
      expect(
        DeviceDiscoveryService.parseAnnouncePacket('COOPCONTROL_DISCOVER'),
        isNull,
      );
      expect(DeviceDiscoveryService.parseAnnouncePacket(''), isNull);
      expect(DeviceDiscoveryService.parseAnnouncePacket('not json'), isNull);
      expect(
        DeviceDiscoveryService.parseAnnouncePacket('{"type":"other"}'),
        isNull,
      );
      expect(
        DeviceDiscoveryService.parseAnnouncePacket(
          '{"type":"coopcontrol_announce"}',
        ),
        isNull,
      );
    });

    test('device_id filtering via matchesDeviceId', () {
      final service = DeviceDiscoveryService(expectedDeviceId: 'dev-1');
      expect(service.matchesDeviceId('dev-1'), isTrue);
      expect(service.matchesDeviceId('dev-2'), isFalse);
      expect(service.matchesDeviceId(null), isFalse);

      final open = DeviceDiscoveryService();
      expect(open.matchesDeviceId('anything'), isTrue);
      expect(open.matchesDeviceId(null), isTrue);
    });
  });

  group('/health candidate verification', () {
    Esp32Health health(String deviceId) => Esp32Health(
      deviceId: deviceId,
      firmware: 'fw',
      uptimeS: 1,
      wifiConnected: true,
      rssi: -50,
    );

    test('accepts candidate whose /health device_id matches', () async {
      final service = DeviceDiscoveryService(
        expectedDeviceId: 'dev-1',
        scanTimeout: const Duration(milliseconds: 300),
        udpStreamFactory: () => Stream.fromIterable(const [
          DiscoveredDevice(ip: '192.168.1.10', deviceId: 'dev-1'),
        ]),
        healthProbe: (ip, port) async => health('dev-1'),
      );
      final found = await service.discover();
      expect(found, isNotNull);
      expect(found!.host, '192.168.1.10');
      expect(found.port, 80);
      expect(found.deviceId, 'dev-1');
    });

    test('rejects candidate whose /health device_id mismatches', () async {
      var probeCalls = 0;
      final service = DeviceDiscoveryService(
        expectedDeviceId: 'dev-1',
        scanTimeout: const Duration(milliseconds: 200),
        udpStreamFactory: () => Stream.fromIterable(const [
          // Announce claims dev-2 — rejected before probing.
          DiscoveredDevice(ip: '192.168.1.11', deviceId: 'dev-2'),
          // Announce has no id — /health must decide; it reports dev-2.
          DiscoveredDevice(ip: '192.168.1.12'),
        ]),
        healthProbe: (ip, port) async {
          probeCalls++;
          return health('dev-2');
        },
      );
      final found = await service.discover();
      expect(found, isNull);
      // Only the id-less candidate reached /health; the dev-2 announce was
      // filtered up front.
      expect(probeCalls, 1);
    });

    test('unreachable candidates are skipped', () async {
      final service = DeviceDiscoveryService(
        scanTimeout: const Duration(milliseconds: 200),
        udpStreamFactory: () => Stream.fromIterable(const [
          DiscoveredDevice(ip: '192.168.1.99'),
        ]),
        healthProbe: (ip, port) async => null,
      );
      expect(await service.discover(), isNull);
    });

    test('cloud fallback IP is probed when UDP/mDNS find nothing', () async {
      final probed = <String>[];
      final service = DeviceDiscoveryService(
        expectedDeviceId: 'dev-1',
        scanTimeout: const Duration(milliseconds: 300),
        cloudFallbackHost: '192.168.1.200',
        cloudFallbackPort: 8080,
        udpStreamFactory: () => const Stream.empty(),
        healthProbe: (ip, port) async {
          probed.add('$ip:$port');
          return Esp32Health(
            deviceId: 'dev-1',
            firmware: 'fw',
            uptimeS: 1,
            wifiConnected: true,
            rssi: -50,
          );
        },
      );
      final found = await service.discover();
      expect(found, isNotNull);
      expect(found!.host, '192.168.1.200');
      expect(found.port, 8080);
      expect(probed, contains('192.168.1.200:8080'));
    });

    test('cloud fallback still enforces device_id verification', () async {
      final service = DeviceDiscoveryService(
        expectedDeviceId: 'dev-1',
        scanTimeout: const Duration(milliseconds: 200),
        cloudFallbackHost: '192.168.1.200',
        udpStreamFactory: () => const Stream.empty(),
        healthProbe: (ip, port) async => Esp32Health(
          deviceId: 'dev-2',
          firmware: 'fw',
          uptimeS: 1,
          wifiConnected: true,
          rssi: -50,
        ),
      );
      expect(await service.discover(), isNull);
    });
  });

  group('Esp32Settings auto-discovery persistence', () {
    setUp(() {
      SharedPreferences.setMockInitialValues({});
    });

    test('autoDiscovery defaults to true and persists', () async {
      var settings = await Esp32Settings.load();
      expect(settings.autoDiscovery, isTrue);

      settings = await settings.setAutoDiscovery(false);
      expect(settings.autoDiscovery, isFalse);
      expect((await Esp32Settings.load()).autoDiscovery, isFalse);
    });

    test('saveDiscovered persists new host/port (IP change)', () async {
      var settings = await Esp32Settings.load();
      settings = await settings.saveDiscovered(
        host: '192.168.1.200',
        port: 8080,
      );
      final reloaded = await Esp32Settings.load();
      expect(reloaded.host, '192.168.1.200');
      expect(reloaded.port, 8080);
    });

    test('saveSyncedCredentials stores token + cloud fallback IP', () async {
      var settings = await Esp32Settings.load();
      settings = await settings.saveSyncedCredentials(
        token: '0123456789abcdef0123456789abcdef',
        cloudHost: '10.0.0.5',
        cloudPort: 8080,
      );
      final reloaded = await Esp32Settings.load();
      expect(reloaded.token, '0123456789abcdef0123456789abcdef');
      expect(reloaded.cloudFallbackHost, '10.0.0.5');
      expect(reloaded.cloudFallbackPort, 8080);
    });

    test('controller updateDiscoveredEndpoint updates state', () async {
      final controller = Esp32SettingsController();
      for (var i = 0; i < 100 && controller.state == null; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(controller.state, isNotNull);
      await controller.updateDiscoveredEndpoint('192.168.1.77', 80);
      expect(controller.state!.host, '192.168.1.77');
      expect(controller.state!.port, 80);
      controller.dispose();
    });
  });

  group('fast failover trigger', () {
    test('onUnavailable fires after 2 consecutive failures', () async {
      // Port 1 on loopback refuses connections immediately.
      final client = Esp32Client(
        host: '127.0.0.1',
        port: 1,
        timeout: const Duration(milliseconds: 500),
      );
      final repo = Esp32TelemetryRepository(client: client);
      String? unavailableError;
      repo.onUnavailable = (e) => unavailableError = e;

      expect(Esp32TelemetryRepository.maxConsecutiveFailures, 2);

      await repo.fetchOnce();
      expect(repo.consecutiveFailures, 1);
      expect(unavailableError, isNull);

      await repo.fetchOnce();
      expect(repo.consecutiveFailures, 2);
      expect(unavailableError, isNotNull);
    });
  });
}
