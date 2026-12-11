import 'dart:async';
import 'dart:convert';

import 'package:coopcontrol/core/networking/device_discovery_service.dart';
import 'package:coopcontrol/core/networking/esp32_client.dart';
import 'package:coopcontrol/core/networking/esp32_settings.dart';
import 'package:coopcontrol/core/supabase/supabase_client.dart';
import 'package:coopcontrol/data/repositories/esp32_telemetry_repository.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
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

    test('parses pairing_open flag from announce payloads', () {
      final open = DeviceDiscoveryService.parseAnnouncePacket(
        '{"type":"coopcontrol_announce","device_id":"dev-1",'
        '"ip":"192.168.1.10","port":80,"firmware":"fw",'
        '"pairing_open":true}',
      );
      expect(open, isNotNull);
      expect(open!.pairingOpen, isTrue);

      final closed = DeviceDiscoveryService.parseAnnouncePacket(
        '{"type":"coopcontrol_announce","device_id":"dev-1",'
        '"ip":"192.168.1.10","port":80,"firmware":"fw",'
        '"pairing_open":false}',
      );
      expect(closed!.pairingOpen, isFalse);

      // Older firmware without the field parses as closed.
      final legacy = DeviceDiscoveryService.parseAnnouncePacket(
        '{"type":"coopcontrol_announce","device_id":"dev-1",'
        '"ip":"192.168.1.10","port":80,"firmware":"fw"}',
      );
      expect(legacy!.pairingOpen, isFalse);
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

    test('discover() returns null when expectedDeviceId is empty', () async {
      // Unpaired accounts must never auto-connect to an arbitrary controller.
      var probeCalls = 0;
      for (final expected in [null, '']) {
        final service = DeviceDiscoveryService(
          expectedDeviceId: expected,
          scanTimeout: const Duration(milliseconds: 200),
          udpStreamFactory: () => Stream.fromIterable(const [
            DiscoveredDevice(ip: '192.168.1.10', deviceId: 'dev-1'),
          ]),
          healthProbe: (ip, port) async {
            probeCalls++;
            return Esp32Health(
              deviceId: 'dev-1',
              firmware: 'fw',
              uptimeS: 1,
              wifiConnected: true,
              rssi: -50,
            );
          },
        );
        expect(await service.discover(), isNull);
      }
      expect(probeCalls, 0);
    });

    test('VerifiedEndpoint carries pairing_open from /health', () async {
      final service = DeviceDiscoveryService(
        expectedDeviceId: 'dev-1',
        scanTimeout: const Duration(milliseconds: 300),
        udpStreamFactory: () => Stream.fromIterable(const [
          DiscoveredDevice(ip: '192.168.1.10', deviceId: 'dev-1'),
        ]),
        healthProbe: (ip, port) async => Esp32Health(
          deviceId: 'dev-1',
          firmware: 'fw',
          uptimeS: 1,
          wifiConnected: true,
          rssi: -50,
          pairingOpen: true,
        ),
      );
      final found = await service.discover();
      expect(found, isNotNull);
      expect(found!.pairingOpen, isTrue);
    });
  });

  group('discoverPairableDevices', () {
    Esp32Health pairHealth(String deviceId, {required bool pairingOpen}) =>
        Esp32Health(
          deviceId: deviceId,
          firmware: 'fw',
          uptimeS: 1,
          wifiConnected: true,
          rssi: -50,
          pairingOpen: pairingOpen,
        );

    test('returns only endpoints with pairing_open == true', () async {
      final service = DeviceDiscoveryService(
        scanTimeout: const Duration(milliseconds: 200),
        udpStreamFactory: () => Stream.fromIterable(const [
          DiscoveredDevice(ip: '192.168.1.10', deviceId: 'dev-a'),
          DiscoveredDevice(ip: '192.168.1.11', deviceId: 'dev-b'),
          DiscoveredDevice(ip: '192.168.1.12', deviceId: 'dev-c'),
        ]),
        healthProbe: (ip, port) async {
          switch (ip) {
            case '192.168.1.10':
              return pairHealth('dev-a', pairingOpen: true);
            case '192.168.1.11':
              return pairHealth('dev-b', pairingOpen: false);
            case '192.168.1.12':
              return pairHealth('dev-c', pairingOpen: true);
          }
          return null;
        },
      );
      final found = await service.discoverPairableDevices();
      expect(found, hasLength(2));
      expect(found.map((e) => e.deviceId), containsAll(['dev-a', 'dev-c']));
      expect(found.every((e) => e.pairingOpen), isTrue);
    });

    test('excludes pairing-open health with empty device_id', () async {
      final service = DeviceDiscoveryService(
        scanTimeout: const Duration(milliseconds: 200),
        udpStreamFactory: () => Stream.fromIterable(const [
          DiscoveredDevice(ip: '192.168.1.10'),
        ]),
        healthProbe: (ip, port) async =>
            pairHealth('', pairingOpen: true),
      );
      expect(await service.discoverPairableDevices(), isEmpty);
    });

    test('unreachable candidates are skipped', () async {
      final service = DeviceDiscoveryService(
        scanTimeout: const Duration(milliseconds: 200),
        udpStreamFactory: () => Stream.fromIterable(const [
          DiscoveredDevice(ip: '192.168.1.99', deviceId: 'dev-x'),
        ]),
        healthProbe: (ip, port) async => null,
      );
      expect(await service.discoverPairableDevices(), isEmpty);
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

  group('Esp32Client.pairDevice', () {
    const token = '0123456789abcdef0123456789abcdef';

    test('parses successful pair response', () async {
      final client = Esp32Client(host: '192.168.1.50');
      await http.runWithClient(() async {
        final result = await client.pairDevice();
        expect(result.paired, isTrue);
        expect(result.deviceId, 'dev-1');
        expect(result.token, token);
      }, () => MockClient((request) async {
        expect(request.method, 'POST');
        expect(request.url.path, '/v1/pair');
        expect(jsonDecode(request.body), isEmpty);
        return http.Response(
          jsonEncode({
            'api_version': 'v1',
            'paired': true,
            'device_id': 'dev-1',
            'token': token,
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }));
    });

    test('maps 403 pairing_closed to a descriptive error', () async {
      final client = Esp32Client(host: '192.168.1.50');
      await http.runWithClient(() async {
        expect(
          () => client.pairDevice(),
          throwsA(
            isA<Esp32ClientException>()
                .having((e) => e.statusCode, 'statusCode', 403)
                .having(
                  (e) => e.message,
                  'message',
                  contains('Pairing window closed'),
                ),
          ),
        );
      }, () => MockClient(
        (request) async => http.Response(
          jsonEncode({'error': 'pairing_closed'}),
          403,
          headers: {'content-type': 'application/json'},
        ),
      ));
    });

    test('rejects malformed pair responses', () async {
      final client = Esp32Client(host: '192.168.1.50');
      await http.runWithClient(() async {
        expect(
          () => client.pairDevice(),
          throwsA(isA<Esp32Exception>()),
        );
      }, () => MockClient(
        (request) async => http.Response(
          jsonEncode({'paired': true, 'device_id': 'dev-1', 'token': 'short'}),
          200,
          headers: {'content-type': 'application/json'},
        ),
      ));
    });
  });

  group('Esp32Settings pairing persistence', () {
    setUp(() {
      SharedPreferences.setMockInitialValues({});
      SupabaseClient.setDeviceId(null);
    });

    test('savePairedDevice persists identity, endpoint, token, fallback', () async {
      var settings = await Esp32Settings.load();
      settings = await settings.savePairedDevice(
        deviceId: 'dev-1',
        deviceName: 'Coop One',
        token: '0123456789abcdef0123456789abcdef',
        host: '192.168.1.50',
        port: 80,
      );

      expect(settings.pairedDeviceId, 'dev-1');
      expect(settings.pairedDeviceName, 'Coop One');
      expect(settings.isPaired, isTrue);
      expect(SupabaseClient.deviceId, 'dev-1');

      final reloaded = await Esp32Settings.load();
      expect(reloaded.pairedDeviceId, 'dev-1');
      expect(reloaded.pairedDeviceName, 'Coop One');
      expect(reloaded.host, '192.168.1.50');
      expect(reloaded.token, '0123456789abcdef0123456789abcdef');
      expect(reloaded.cloudFallbackHost, '192.168.1.50');
      expect(reloaded.cloudFallbackPort, 80);
      expect(reloaded.autoDiscovery, isTrue);
    });

    test('clearPairing wipes identity, endpoint, token, fallback', () async {
      var settings = await Esp32Settings.load();
      settings = await settings.savePairedDevice(
        deviceId: 'dev-1',
        token: '0123456789abcdef0123456789abcdef',
        host: '192.168.1.50',
      );
      settings = await settings.clearPairing();

      expect(settings.pairedDeviceId, '');
      expect(settings.pairedDeviceName, '');
      expect(settings.isPaired, isFalse);
      expect(settings.host, '');
      expect(settings.token, '');
      expect(settings.cloudFallbackHost, isNull);
      expect(SupabaseClient.deviceId, isNull);

      final reloaded = await Esp32Settings.load();
      expect(reloaded.pairedDeviceId, '');
      expect(reloaded.cloudFallbackHost, isNull);
    });
  });
}
