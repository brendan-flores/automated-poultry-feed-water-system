// ignore_for_file: use_super_parameters — fakes cannot use a super parameter
// because LocalTelemetryController's ctor param is private.
import 'package:coopcontrol/core/networking/esp32_client.dart';
import 'package:coopcontrol/data/models/device_state.dart';
import 'package:coopcontrol/data/models/feed_schedule.dart';
import 'package:coopcontrol/data/repositories/feed_schedule_repository.dart';
import 'package:coopcontrol/features/home/dashboard_controller.dart';
import 'package:coopcontrol/features/schedules/schedules_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _FakeScheduleClient fakeClient;
  late _FakeScheduleRepo scheduleRepo;
  late ProviderContainer container;

  FeedSchedule sampleSchedule() => FeedSchedule.create(
    hour: 6,
    minute: 30,
    label: 'AM feed',
    daysMask: FeedSchedule.maskEveryDay,
    portionGrams: 50,
  );

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    fakeClient = _FakeScheduleClient();
    scheduleRepo = _FakeScheduleRepo();
    container = ProviderContainer(
      overrides: [
        esp32ClientProvider.overrideWithValue(fakeClient),
        feedScheduleRepositoryProvider.overrideWithValue(scheduleRepo),
        localTelemetryProvider.overrideWith((ref) => _FakeLocalTelemetry(ref)),
        deviceDiscoveryControllerProvider.overrideWith(
          (ref) => _FakeDiscovery(ref),
        ),
      ],
    );
    addTearDown(container.dispose);
    // Force controller creation so _loaded/_load completes.
    container.read(feedScheduleControllerProvider);
  });

  Future<void> pump() => Future<void>.delayed(const Duration(milliseconds: 50));

  FeedScheduleController ctrl() =>
      container.read(feedScheduleControllerProvider.notifier);

  FeedScheduleState state() => container.read(feedScheduleControllerProvider);

  group('FeedScheduleController.refreshFromEsp32', () {
    test('pulls and adopts remote schedules when nothing is pending', () async {
      final remote = sampleSchedule().copyWith(id: 'dev-1', label: 'Board');
      fakeClient.fetchResult = Esp32SchedulesResult(
        timeSynced: true,
        currentTime: '06:30:00',
        weekday: 3,
        schedules: [remote],
      );

      await ctrl().refreshFromEsp32();
      await pump();

      expect(fakeClient.fetchCount, 1);
      expect(fakeClient.pushCount, 0);
      expect(state().schedules, hasLength(1));
      expect(state().schedules.single.id, 'dev-1');
      expect(state().syncStatus, FeedScheduleSyncStatus.synced);
      expect(state().esp32TimeSynced, isTrue);
      expect(state().esp32CurrentTime, '06:30:00');
      expect(
        await container.read(feedScheduleRepositoryProvider).hasPendingSync(),
        isFalse,
      );
    });

    test('pushes pending local edits instead of pulling over them', () async {
      await ctrl().addSchedule(sampleSchedule());
      await pump();
      expect(state().syncStatus, FeedScheduleSyncStatus.pendingLanSync);

      fakeClient.fetchResult = Esp32SchedulesResult(
        timeSynced: true,
        currentTime: '06:30:00',
        weekday: 3,
        schedules: [sampleSchedule().copyWith(id: 'dev-other')],
      );

      await ctrl().refreshFromEsp32();
      await pump();

      expect(fakeClient.pushCount, 1);
      expect(fakeClient.fetchCount, 0);
      // Local edit wins — remote list is never adopted.
      expect(state().schedules.single.label, 'AM feed');
      expect(state().syncStatus, FeedScheduleSyncStatus.synced);
    });

    test('empty device list preserves local schedules', () async {
      // Seed a synced local schedule directly in the repository.
      final repo = container.read(feedScheduleRepositoryProvider);
      await repo.saveSyncedSchedules([sampleSchedule()]);

      fakeClient.fetchResult = const Esp32SchedulesResult(
        timeSynced: true,
        currentTime: '07:00:00',
        weekday: 4,
        schedules: [],
      );

      await ctrl().refreshFromEsp32();
      await pump();

      expect(fakeClient.fetchCount, 1);
      expect(state().schedules, hasLength(1));
      expect(state().schedules.single.label, 'AM feed');
      expect(state().syncStatus, FeedScheduleSyncStatus.synced);
      expect(state().esp32CurrentTime, '07:00:00');
    });

    test('LAN failure preserves schedules and reports error', () async {
      final repo = container.read(feedScheduleRepositoryProvider);
      await repo.saveSyncedSchedules([sampleSchedule()]);
      fakeClient.fetchError = const Esp32Exception('connection refused');

      await ctrl().refreshFromEsp32(); // must not throw
      await pump();

      expect(state().schedules, hasLength(1));
      expect(state().syncStatus, FeedScheduleSyncStatus.error);
      expect(state().syncError, contains('connection refused'));
    });

    test('unreachable client runs discovery then fails cleanly', () async {
      // Simulate "no client": rebuild container with a null client.
      container.dispose();
      container = ProviderContainer(
        overrides: [
          esp32ClientProvider.overrideWithValue(null),
          feedScheduleRepositoryProvider.overrideWithValue(scheduleRepo),
          localTelemetryProvider.overrideWith(
            (ref) => _FakeLocalTelemetry(ref),
          ),
          deviceDiscoveryControllerProvider.overrideWith(
            (ref) => _FakeDiscovery(ref),
          ),
        ],
      );
      addTearDown(container.dispose);
      final discovery = container.read(
        deviceDiscoveryControllerProvider.notifier,
      ) as _FakeDiscovery;
      await ctrl().addSchedule(sampleSchedule());
      await pump();

      await ctrl().refreshFromEsp32(); // must not throw
      await pump();

      expect(discovery.scanCalls, greaterThanOrEqualTo(1));
      expect(state().schedules, hasLength(1));
      expect(state().syncStatus, FeedScheduleSyncStatus.pendingLanSync);
      expect(state().syncError, 'ESP32 not reachable on LAN');
    });
  });

  group('SchedulesScreen pull-to-refresh', () {
    testWidgets('dragging down triggers refreshFromEsp32 (GET /v1/schedules)', (
      tester,
    ) async {
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const MaterialApp(home: SchedulesScreen()),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      // Empty state — still pull-scrollable.
      expect(find.text('No feeding schedules yet'), findsOneWidget);

      await tester.drag(
        find.byType(SingleChildScrollView),
        const Offset(0, 300),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      for (var i = 0; i < 20; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      // The onRefresh async chain crosses zone boundaries — give the real
      // event loop a turn, then flush remaining FakeAsync microtasks.
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }

      expect(fakeClient.fetchCount, greaterThanOrEqualTo(1));
    });
  });
}

/// In-memory [FeedScheduleRepository] — avoids SharedPreferences timing
/// issues inside widget-test FakeAsync zones.
class _FakeScheduleRepo extends FeedScheduleRepository {
  List<FeedSchedule> _list = const [];
  bool _pending = false;

  @override
  Future<List<FeedSchedule>> load() async => List.of(_list);

  @override
  Future<void> saveSchedules(List<FeedSchedule> schedules) async {
    _list = List.of(schedules);
    _pending = true;
  }

  @override
  Future<void> saveSyncedSchedules(List<FeedSchedule> schedules) async {
    _list = List.of(schedules);
    _pending = false;
  }

  @override
  Future<void> markSynced() async {
    _pending = false;
  }

  @override
  Future<bool> hasPendingSync() async => _pending;
}

class _FakeScheduleClient extends Esp32Client {
  _FakeScheduleClient() : super(host: '192.0.2.1', token: 'test-token');

  int fetchCount = 0;
  int pushCount = 0;
  Esp32SchedulesResult fetchResult = const Esp32SchedulesResult(
    timeSynced: true,
    currentTime: '06:30:00',
    weekday: 3,
    schedules: [],
  );
  Object? fetchError;
  Object? pushError;

  @override
  Future<Esp32SchedulesResult> fetchSchedules() async {
    fetchCount++;
    final e = fetchError;
    if (e != null) throw e;
    return fetchResult;
  }

  @override
  Future<Esp32SchedulesResult> pushSchedules(
    List<FeedSchedule> schedules,
  ) async {
    pushCount++;
    final e = pushError;
    if (e != null) throw e;
    return Esp32SchedulesResult(
      timeSynced: true,
      currentTime: '06:30:00',
      weekday: 3,
      schedules: schedules,
    );
  }
}

class _FakeLocalTelemetry extends LocalTelemetryController {
  _FakeLocalTelemetry(Ref ref) : super(ref);

  void emit(DeviceState state) {
    this.state = AsyncValue.data(state);
  }
}

class _FakeDiscovery extends DeviceDiscoveryController {
  _FakeDiscovery(super.ref);

  int scanCalls = 0;

  @override
  Future<void> scanNow() async {
    scanCalls++;
  }

  @override
  Future<void> syncOwnedDevice() async {}
}
