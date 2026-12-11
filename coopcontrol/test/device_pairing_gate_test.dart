import 'dart:convert';

import 'package:coopcontrol/core/networking/device_discovery_service.dart';
import 'package:coopcontrol/core/networking/esp32_client.dart';
import 'package:coopcontrol/core/networking/esp32_settings.dart';
import 'package:coopcontrol/core/supabase/supabase_client.dart';
import 'package:coopcontrol/data/models/device_state.dart';
import 'package:coopcontrol/data/repositories/supabase/supabase_device_repository.dart';
import 'package:coopcontrol/features/home/dashboard_controller.dart';
import 'package:coopcontrol/features/home/home_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _pairToken = '0123456789abcdef0123456789abcdef';

/// Fake SupabaseDeviceRepository — records RPC calls, returns canned rows.
class _FakeDeviceRepository extends Fake implements SupabaseDeviceRepository {
  int fetchOwnedCalls = 0;
  int claimCalls = 0;
  int unpairCalls = 0;
  String? lastClaimDeviceId;
  String? lastClaimToken;

  @override
  Future<OwnedDeviceRecord?> fetchOwnedDevice() async {
    fetchOwnedCalls++;
    return null; // account has no paired device by default
  }

  @override
  Future<OwnedDeviceRecord?> claimPairedDevice({
    required String deviceId,
    required String localApiToken,
    required String lastLocalIp,
    int lastLocalPort = 80,
    String? name,
  }) async {
    claimCalls++;
    lastClaimDeviceId = deviceId;
    lastClaimToken = localApiToken;
    return OwnedDeviceRecord(
      deviceId: deviceId,
      name: name ?? 'CoopControl ESP32',
      localApiToken: localApiToken,
      lastLocalIp: lastLocalIp,
      lastLocalPort: lastLocalPort,
    );
  }

  @override
  Future<bool> unpairDevice(String deviceId) async {
    unpairCalls++;
    return true;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    SupabaseClient.debugForceLiveMode = true;
    SupabaseClient.setDeviceId(null);
  });

  tearDown(() {
    SupabaseClient.debugForceLiveMode = false;
    SupabaseClient.setDeviceId(null);
  });

  group('unpaired gate', () {
    testWidgets('HomeScreen shows pairing prompt when unpaired', (
      tester,
    ) async {
      final container = ProviderContainer(
        overrides: [
          supabaseDeviceRepositoryProvider.overrideWithValue(
            _FakeDeviceRepository(),
          ),
        ],
      );
      addTearDown(container.dispose);

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const MaterialApp(home: HomeScreen()),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('No Coop Controller Paired'), findsOneWidget);
      expect(find.text('Pair Controller'), findsWidgets);
    });

    test('pairedDeviceIdProvider is null and deviceState is offline', () async {
      final container = ProviderContainer(
        overrides: [
          supabaseDeviceRepositoryProvider.overrideWithValue(
            _FakeDeviceRepository(),
          ),
        ],
      );
      addTearDown(container.dispose);

      // Wait for esp32SettingsProvider to finish loading.
      container.read(esp32SettingsProvider.notifier);
      for (var i = 0; i < 100 && container.read(esp32SettingsProvider) == null; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }

      expect(container.read(pairedDeviceIdProvider), isNull);
      expect(container.read(esp32ClientProvider), isNull);

      final state = await container.read(deviceStateProvider.future);
      expect(state.source, TelemetrySource.none);
    });
  });

  group('DevicePairingController', () {
    test('scan -> pairDevice -> claimPairedDevice -> persists pairing', () async {
      final fakeRepo = _FakeDeviceRepository();
      final discovery = DeviceDiscoveryService(
        scanTimeout: const Duration(milliseconds: 50),
        udpStreamFactory: () => Stream.fromIterable(const [
          DiscoveredDevice(
            ip: '192.168.1.50',
            deviceId: 'dev-1',
            pairingOpen: true,
          ),
        ]),
        healthProbe: (ip, port) async => const Esp32Health(
          deviceId: 'dev-1',
          firmware: 'fw',
          uptimeS: 1,
          wifiConnected: true,
          rssi: -50,
          pairingOpen: true,
        ),
      );

      final container = ProviderContainer(
        overrides: [
          supabaseDeviceRepositoryProvider.overrideWithValue(fakeRepo),
          devicePairingControllerProvider.overrideWith(
            (ref) => DevicePairingController(ref, discoveryService: discovery),
          ),
          deviceDiscoveryControllerProvider.overrideWith(
            (ref) => _FakeDiscoveryController(ref),
          ),
        ],
      );
      addTearDown(container.dispose);

      await http.runWithClient(() async {
        final notifier = container.read(
          devicePairingControllerProvider.notifier,
        );
        DevicePairingState state() =>
            container.read(devicePairingControllerProvider);

        // Step 1: scan finds the pairable controller.
        await notifier.scan();
        expect(state().status, DevicePairingStatus.selectingDevice);
        expect(state().candidates, hasLength(1));
        expect(state().candidates.first.host, '192.168.1.50');
        expect(state().candidates.first.deviceId, 'dev-1');

        // Steps 2-4: local pair + cloud claim + persist.
        await notifier.pairWith(state().candidates.first);
        expect(state().status, DevicePairingStatus.success);

        expect(fakeRepo.claimCalls, 1);
        expect(fakeRepo.lastClaimDeviceId, 'dev-1');
        expect(fakeRepo.lastClaimToken, _pairToken);
        expect(SupabaseClient.deviceId, 'dev-1');

        final settings = await Esp32Settings.load();
        expect(settings.pairedDeviceId, 'dev-1');
        expect(settings.host, '192.168.1.50');
        expect(settings.token, _pairToken);
        expect(settings.isPaired, isTrue);
        expect(container.read(pairedDeviceIdProvider), 'dev-1');
      }, () => MockClient((request) async {
        if (request.url.path == '/v1/pair') {
          expect(request.method, 'POST');
          return http.Response(
            jsonEncode({
              'api_version': 'v1',
              'paired': true,
              'device_id': 'dev-1',
              'token': _pairToken,
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        return http.Response('{}', 404);
      }));

      // Stop any telemetry timers started after pairing persisted.
      container
          .read(localTelemetryProvider.notifier)
          .setActive(false);
    });
  });
}

/// Discovery controller stub — pairing tests never need real LAN scans.
class _FakeDiscoveryController extends DeviceDiscoveryController {
  _FakeDiscoveryController(super.ref);

  @override
  Future<void> scanNow() async {}
}
