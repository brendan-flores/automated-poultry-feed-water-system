// ignore_for_file: use_super_parameters — fakes cannot use a super parameter
// because LocalTelemetryController's ctor param is private.
import 'dart:async';

import 'package:coopcontrol/core/networking/esp32_client.dart';
import 'package:coopcontrol/core/supabase/supabase_client.dart';
import 'package:coopcontrol/data/models/device_state.dart';
import 'package:coopcontrol/data/models/esp32_telemetry.dart';
import 'package:coopcontrol/data/repositories/device_state_repository.dart';
import 'package:coopcontrol/data/repositories/supabase/supabase_device_repository.dart';
import 'package:coopcontrol/features/home/dashboard_controller.dart';
import 'package:coopcontrol/features/home/home_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    // autoDiscovery off so DeviceDiscoveryController never launches a real
    // LAN scan (UDP socket + 4 s timeout timer) inside widget tests.
    SharedPreferences.setMockInitialValues({'esp32_auto_discovery': false});
    SupabaseClient.debugForceLiveMode = true;
    SupabaseClient.setDeviceId(null);
  });

  tearDown(() {
    SupabaseClient.debugForceLiveMode = false;
    SupabaseClient.setDeviceId(null);
  });

  DeviceState telemetryState({Duration age = Duration.zero}) =>
      DeviceState.fromEsp32Telemetry(
        Esp32Telemetry.fromJson(const {}),
        '192.0.2.1',
        receivedAt: DateTime.now().subtract(age),
      );

  group('LocalTelemetryController.refreshNow', () {
    test('emits fetched snapshot through the normal telemetry path', () async {
      final client = _FakeTelemetryClient();
      final container = ProviderContainer(
        overrides: [
          esp32ClientProvider.overrideWithValue(client),
          localTelemetryProvider.overrideWith(
            (ref) => _FakeLocalTelemetry(ref),
          ),
        ],
      );
      addTearDown(container.dispose);

      final ctrl = container.read(
        localTelemetryProvider.notifier,
      ) as _FakeLocalTelemetry;
      await ctrl.refreshNow();

      expect(client.telemetryCalls, 1);
      expect(ctrl.state.valueOrNull, isNotNull);
      expect(ctrl.lastError, isNull);
      container.read(localTelemetryProvider.notifier).setActive(false);
    });

    test('failed fetch preserves the last good snapshot', () async {
      final client = _FakeTelemetryClient();
      final container = ProviderContainer(
        overrides: [
          esp32ClientProvider.overrideWithValue(client),
          localTelemetryProvider.overrideWith(
            (ref) => _FakeLocalTelemetry(ref),
          ),
        ],
      );
      addTearDown(container.dispose);

      final ctrl = container.read(
        localTelemetryProvider.notifier,
      ) as _FakeLocalTelemetry;

      // A successful refresh populates _lastLocal via the real _onTelemetry
      // path; the next failed fetch must preserve that snapshot.
      await ctrl.refreshNow();
      final cached = ctrl.state.valueOrNull;
      expect(cached, isNotNull);

      client.telemetryError = StateError('lan down');
      await ctrl.refreshNow(); // must not throw

      expect(client.telemetryCalls, 2);
      expect(ctrl.state.valueOrNull, same(cached));
      container.read(localTelemetryProvider.notifier).setActive(false);
    });
  });

  group('dashboardStateProvider cloud fallback', () {
    test('uses the fresher of stream vs manually refreshed cloud state', () {
      final repo = _FakeDeviceStateRepo();
      final container = ProviderContainer(
        overrides: [
          deviceStateRepositoryProvider.overrideWithValue(repo),
          localTelemetryProvider.overrideWith(
            (ref) => _FakeLocalTelemetry(ref),
          ),
        ],
      );
      addTearDown(container.dispose);
      container.read(localTelemetryProvider); // instantiate

      // No local, no stream data -> offline.
      expect(
        container.read(dashboardStateProvider).source,
        TelemetrySource.none,
      );

      // Stale local snapshot loses to a fresher manual cloud snapshot.
      final telemetry = container.read(
        localTelemetryProvider.notifier,
      ) as _FakeLocalTelemetry;
      telemetry.emit(telemetryState(age: const Duration(seconds: 30)));
      final manualCloud = telemetryState();
      container.read(refreshedCloudDeviceStateProvider.notifier).state =
          manualCloud;
      expect(container.read(dashboardStateProvider), same(manualCloud));

      // A fresher local reading still wins over cloud.
      final freshLocal = telemetryState();
      telemetry.emit(freshLocal);
      expect(container.read(dashboardStateProvider), same(freshLocal));
      container.read(localTelemetryProvider.notifier).setActive(false);
    });
  });

  group('HomeScreen pull-to-refresh', () {
    testWidgets('unpaired gate refresh runs owned-device sync + LAN scan', (
      tester,
    ) async {
      final deviceRepo = _FakeSupabaseDeviceRepo();
      final container = ProviderContainer(
        overrides: [
          supabaseDeviceRepositoryProvider.overrideWithValue(deviceRepo),
          deviceDiscoveryControllerProvider.overrideWith(
            (ref) => _FakeDiscovery(ref),
          ),
        ],
      );
      addTearDown(container.dispose);
      final fakeDiscovery = container.read(
        deviceDiscoveryControllerProvider.notifier,
      ) as _FakeDiscovery;

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const MaterialApp(home: HomeScreen()),
        ),
      );
      await _settle(tester);

      expect(find.text('No Coop Controller Paired'), findsOneWidget);

      await tester.drag(
        find.byType(SingleChildScrollView),
        const Offset(0, 300),
      );
      await _settle(tester);

      expect(fakeDiscovery.syncOwnedCalls, greaterThanOrEqualTo(1));
      expect(fakeDiscovery.scanCalls, greaterThanOrEqualTo(1));
    });

    testWidgets(
      'paired dashboard refresh hits telemetry, discovery and cloud',
      (tester) async {
        final client = _FakeTelemetryClient();
        final cloudRepo = _FakeDeviceStateRepo()..nextState = telemetryState();
        final container = ProviderContainer(
          overrides: [
            pairedDeviceIdProvider.overrideWithValue('dev-1'),
            esp32ClientProvider.overrideWithValue(client),
            localTelemetryProvider.overrideWith(
              (ref) => _FakeLocalTelemetry(ref),
            ),
            deviceStateRepositoryProvider.overrideWithValue(cloudRepo),
            deviceDiscoveryControllerProvider.overrideWith(
              (ref) => _FakeDiscovery(ref),
            ),
            supabaseDeviceRepositoryProvider.overrideWithValue(
              _FakeSupabaseDeviceRepo(),
            ),
          ],
        );
        addTearDown(container.dispose);
        final telemetry = container.read(
          localTelemetryProvider.notifier,
        ) as _FakeLocalTelemetry;
        telemetry.emit(telemetryState());

        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: const MaterialApp(home: HomeScreen()),
          ),
        );
        await _settle(tester);

        // The connection card now lives on the Diagnostics tab.
        await tester.tap(find.text('Diagnostics'));
        await _settle(tester);
        expect(find.text('Device Connection'), findsOneWidget);
        final callsBefore = client.telemetryCalls;
        final cloudCallsBefore = cloudRepo.getCurrentStateCalls;

        await tester.drag(
          find.byType(SingleChildScrollView).first,
          const Offset(0, 300),
        );
        await _settle(tester);

        expect(telemetry.refreshCalls, greaterThanOrEqualTo(1));
        expect(client.telemetryCalls, greaterThan(callsBefore));
        expect(cloudRepo.getCurrentStateCalls, greaterThan(cloudCallsBefore));

        container.read(localTelemetryProvider.notifier).setActive(false);
      },
    );

    testWidgets('paired refresh preserves cached telemetry when LAN is down', (
      tester,
    ) async {
      final client = _FakeTelemetryClient();
      final container = ProviderContainer(
        overrides: [
          pairedDeviceIdProvider.overrideWithValue('dev-1'),
          esp32ClientProvider.overrideWithValue(client),
          localTelemetryProvider.overrideWith(
            (ref) => _FakeLocalTelemetry(ref),
          ),
          deviceStateRepositoryProvider.overrideWithValue(
            _FakeDeviceStateRepo(),
          ),
          deviceDiscoveryControllerProvider.overrideWith(
            (ref) => _FakeDiscovery(ref),
          ),
          supabaseDeviceRepositoryProvider.overrideWithValue(
            _FakeSupabaseDeviceRepo(),
          ),
        ],
      );
      addTearDown(container.dispose);
      final telemetry = container.read(
        localTelemetryProvider.notifier,
      ) as _FakeLocalTelemetry;

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const MaterialApp(home: HomeScreen()),
        ),
      );
      await _settle(tester);

      // The immediate poll on repo.start() populated _lastLocal through the
      // real _onTelemetry path.
      expect(telemetry.state.valueOrNull, isNotNull);
      final cached = telemetry.state.valueOrNull!;

      // LAN goes down — every subsequent fetch (poll + manual) fails.
      client.telemetryError = StateError('down');

      await tester.drag(
        find.byType(SingleChildScrollView).first,
        const Offset(0, 300),
      );
      await _settle(tester);

      // Cached snapshot survives the failed refresh — no error state.
      expect(telemetry.state.valueOrNull, same(cached));
      expect(telemetry.state.valueOrNull!.source, TelemetrySource.local);

      container.read(localTelemetryProvider.notifier).setActive(false);
    });
  });
}

/// Bounded pump loop — avoids pumpAndSettle, which would never settle while
/// the 1 s telemetry poll keeps producing state updates.
Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 10; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

class _FakeTelemetryClient extends Esp32Client {
  _FakeTelemetryClient() : super(host: '192.0.2.1', token: 'test-token');

  int telemetryCalls = 0;
  Object? telemetryError;

  @override
  Future<Esp32Telemetry> getTelemetry() async {
    telemetryCalls++;
    final e = telemetryError;
    if (e != null) throw e;
    return Esp32Telemetry.fromJson(const {});
  }
}

class _FakeLocalTelemetry extends LocalTelemetryController {
  _FakeLocalTelemetry(Ref ref) : super(ref);

  int refreshCalls = 0;

  void emit(DeviceState state) {
    this.state = AsyncValue.data(state);
  }

  @override
  Future<void> refreshNow() async {
    refreshCalls++;
    await super.refreshNow();
  }
}

class _FakeDeviceStateRepo implements DeviceStateRepository {
  final _controller = StreamController<DeviceState>.broadcast();
  int getCurrentStateCalls = 0;
  DeviceState? nextState;
  Object? error;

  @override
  Stream<DeviceState> get deviceStateStream => _controller.stream;

  @override
  Future<DeviceState?> getCurrentState() async {
    getCurrentStateCalls++;
    final e = error;
    if (e != null) throw e;
    return nextState;
  }

  @override
  void dispose() {
    _controller.close();
  }
}

class _FakeSupabaseDeviceRepo extends Fake implements SupabaseDeviceRepository {
  int fetchOwnedCalls = 0;

  @override
  Future<OwnedDeviceRecord?> fetchOwnedDevice() async {
    fetchOwnedCalls++;
    return null;
  }
}

class _FakeDiscovery extends DeviceDiscoveryController {
  _FakeDiscovery(super.ref);

  int scanCalls = 0;
  int syncOwnedCalls = 0;

  @override
  Future<void> scanNow() async {
    scanCalls++;
  }

  @override
  Future<void> syncOwnedDevice() async {
    syncOwnedCalls++;
  }
}
