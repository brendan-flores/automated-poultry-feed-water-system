import 'dart:async';

import 'package:coopcontrol/data/models/app_alert.dart';
import 'package:coopcontrol/data/models/device_state.dart';
import 'package:coopcontrol/data/repositories/alert_repository.dart';
import 'package:coopcontrol/data/repositories/device_state_repository.dart';
import 'package:coopcontrol/features/alerts/alerts_screen.dart';
import 'package:coopcontrol/features/home/dashboard_controller.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _FakeAlertRepo repo;
  late ProviderContainer container;

  AppAlert alert(String id, {bool read = false}) => AppAlert(
    id: id,
    type: AlertType.hopperLow,
    message: 'Alert message $id',
    severity: AlertSeverity.warning,
    createdAt: DateTime.now(),
    read: read,
  );

  setUp(() {
    // autoDiscovery off so DeviceDiscoveryController never launches a real
    // LAN scan (UDP socket + 4 s timeout timer) inside widget tests.
    SharedPreferences.setMockInitialValues({'esp32_auto_discovery': false});
    repo = _FakeAlertRepo();
    container = ProviderContainer(
      overrides: [
        alertRepositoryProvider.overrideWithValue(repo),
        // Avoid MockDeviceStateRepository's 10 s simulation timer, which is
        // pulled in via dashboardStateProvider inside the empty-state strip.
        deviceStateRepositoryProvider.overrideWithValue(_FakeDeviceStateRepo()),
      ],
    );
    addTearDown(container.dispose);
  });

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  Future<void> pumpScreen(WidgetTester tester) async {
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: AlertsScreen()),
      ),
    );
    await settle(tester);
  }

  Future<void> dragRefresh(WidgetTester tester) async {
    await tester.drag(
      find.byType(SingleChildScrollView).first,
      const Offset(0, 300),
    );
    await settle(tester);
    // _handleRefresh's async chain crosses zone boundaries — let the real
    // event loop turn so getAlerts()/timeout resolve, then flush FakeAsync.
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await settle(tester);
  }

  group('AlertsScreen pull-to-refresh', () {
    testWidgets('populated list: refresh calls getAlerts and shows new data', (
      tester,
    ) async {
      await pumpScreen(tester);
      repo.emit([alert('a1')]);
      await settle(tester);
      expect(find.text('Alert message a1'), findsOneWidget);

      repo.getAlertsResult = [alert('a1'), alert('a2')];
      await dragRefresh(tester);

      expect(repo.getAlertsCalls, 1);
      expect(find.text('Alert message a2'), findsOneWidget);
    });

    testWidgets('empty state is pull-scrollable and triggers getAlerts', (
      tester,
    ) async {
      await pumpScreen(tester);
      repo.emit(const []);
      await settle(tester);
      expect(find.text('All good! No alerts.'), findsOneWidget);

      await dragRefresh(tester);
      expect(repo.getAlertsCalls, 1);
    });

    testWidgets('stream error branch stays scrollable and refreshes', (
      tester,
    ) async {
      await pumpScreen(tester);
      repo.emitError(StateError('realtime down'));
      await settle(tester);
      expect(find.textContaining('Error:'), findsOneWidget);

      await dragRefresh(tester);
      expect(repo.getAlertsCalls, 1);
    });

    testWidgets('offline fetch failure preserves cached alerts', (
      tester,
    ) async {
      await pumpScreen(tester);
      repo.emit([alert('cached-1')]);
      await settle(tester);
      expect(find.text('Alert message cached-1'), findsOneWidget);

      repo.getAlertsError = StateError('offline');
      await dragRefresh(tester);

      expect(repo.getAlertsCalls, 1);
      expect(find.text('Alert message cached-1'), findsOneWidget);
    });

    testWidgets('loading branch is pull-scrollable', (tester) async {
      // Never emit — stream stays in loading state.
      await pumpScreen(tester);
      expect(find.byType(CircularProgressIndicator), findsOneWidget);

      await dragRefresh(tester);
      expect(repo.getAlertsCalls, 1);
    });
  });
}

class _FakeDeviceStateRepo implements DeviceStateRepository {
  @override
  Stream<DeviceState> get deviceStateStream => const Stream.empty();

  @override
  Future<DeviceState?> getCurrentState() async => null;

  @override
  void dispose() {}
}

class _FakeAlertRepo implements AlertRepository {
  final _alertsController = StreamController<List<AppAlert>>.broadcast();
  final _unreadController = StreamController<int>.broadcast();

  int getAlertsCalls = 0;
  List<AppAlert> getAlertsResult = const [];
  Object? getAlertsError;

  void emit(List<AppAlert> alerts) {
    _alertsController.add(alerts);
    _unreadController.add(alerts.where((a) => !a.read).length);
  }

  void emitError(Object error) {
    _alertsController.addError(error);
  }

  @override
  Stream<List<AppAlert>> get alertsStream => _alertsController.stream;

  @override
  Stream<int> get unreadCountStream => _unreadController.stream;

  @override
  Future<List<AppAlert>> getAlerts() async {
    getAlertsCalls++;
    final e = getAlertsError;
    if (e != null) throw e;
    return getAlertsResult;
  }

  @override
  Future<void> markAsRead(String id) async {}

  @override
  Future<void> markAllAsRead() async {}

  @override
  Future<void> deleteAlert(String id) async {}

  @override
  void dispose() {
    _alertsController.close();
    _unreadController.close();
  }
}
