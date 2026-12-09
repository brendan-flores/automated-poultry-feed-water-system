// ignore_for_file: use_super_parameters — FakeLocalTelemetry cannot use a
// super parameter because LocalTelemetryController's ctor param is private.
import 'dart:async';

import 'package:coopcontrol/core/networking/esp32_client.dart';
import 'package:coopcontrol/data/models/device_state.dart';
import 'package:coopcontrol/data/models/esp32_telemetry.dart';
import 'package:coopcontrol/data/models/feed_schedule.dart';
import 'package:coopcontrol/data/repositories/feed_schedule_repository.dart';
import 'package:coopcontrol/features/home/dashboard_controller.dart';
import 'package:coopcontrol/features/schedules/schedules_summary_card.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  group('FeedSchedule JSON contract', () {
    test('toJson/fromJson round-trips firmware field names', () {
      const s = FeedSchedule(
        id: 'sched-001',
        label: 'Morning feed',
        hour: 6,
        minute: 30,
        daysMask: 62, // Mon-Fri
        portionGrams: 75.5,
        enabled: false,
      );
      final json = s.toJson();
      expect(json['id'], 'sched-001');
      expect(json['label'], 'Morning feed');
      expect(json['hour'], 6);
      expect(json['minute'], 30);
      expect(json['days_mask'], 62);
      expect(json['portion_grams'], 75.5);
      expect(json['enabled'], isFalse);

      final back = FeedSchedule.fromJson(json);
      expect(back, s);
    });

    test('fromJson applies firmware defaults', () {
      final s = FeedSchedule.fromJson(const {'id': 'x', 'hour': 7});
      expect(s.daysMask, FeedSchedule.maskEveryDay);
      expect(s.portionGrams, FeedSchedule.defaultPortionGrams);
      expect(s.enabled, isTrue);
      expect(s.minute, 0);
    });

    test('isValid enforces firmware bounds', () {
      FeedSchedule s({
        String id = 'ok',
        double portion = 50,
        int mask = 127,
        int hour = 6,
        int minute = 30,
      }) => FeedSchedule(
        id: id,
        hour: hour,
        minute: minute,
        daysMask: mask,
        portionGrams: portion,
      );
      expect(s().isValid, isTrue);
      expect(s(portion: 9.9).isValid, isFalse);
      expect(s(portion: 1000.1).isValid, isFalse);
      expect(s(mask: 0).isValid, isFalse);
      expect(s(mask: 128).isValid, isFalse);
      expect(s(hour: 24).isValid, isFalse);
      expect(s(minute: 60).isValid, isFalse);
      expect(s(id: '').isValid, isFalse);
      expect(s(id: 'x' * 37).isValid, isFalse);
    });
  });

  group('FeedSchedule helpers', () {
    test('hasDay / withDay toggle weekday bits (0=Sun..6=Sat)', () {
      var s = const FeedSchedule(id: 'a', hour: 6, minute: 0, daysMask: 0);
      // mask 0 is invalid for storage but helpers still work bit-wise
      s = s.withDay(1, true); // Monday
      s = s.withDay(5, true); // Friday
      expect(s.daysMask, 0x22); // bits 1 (Mon) and 5 (Fri)
      expect(s.hasDay(0), isFalse);
      expect(s.hasDay(1), isTrue);
      expect(s.hasDay(5), isTrue);
      expect(s.hasDay(6), isFalse);
      s = s.withDay(1, false);
      expect(s.hasDay(1), isFalse);
      expect(s.daysMask, 0x20); // bit 5 (Fri) only
    });

    test('daysSummary formats presets and day lists', () {
      FeedSchedule s(int mask) =>
          FeedSchedule(id: 'a', hour: 6, minute: 0, daysMask: mask);
      expect(s(127).daysSummary, 'Every day');
      expect(s(62).daysSummary, 'Weekdays');
      expect(s(65).daysSummary, 'Weekend');
      expect(s(0x03).daysSummary, 'Sun, Mon'); // bits 0+1
      expect(s(0).daysSummary, 'No days');
    });

    test('formattedTime renders 12-hour clock', () {
      expect(
        const FeedSchedule(id: 'a', hour: 6, minute: 30).formattedTime,
        '06:30 AM',
      );
      expect(
        const FeedSchedule(id: 'a', hour: 18, minute: 5).formattedTime,
        '06:05 PM',
      );
      expect(
        const FeedSchedule(id: 'a', hour: 0, minute: 0).formattedTime,
        '12:00 AM',
      );
      expect(
        const FeedSchedule(id: 'a', hour: 12, minute: 15).formattedTime,
        '12:15 PM',
      );
    });

    test('nextOccurrence finds the next matching wall-clock time', () {
      // 2025-01-06 is a Monday; 09:00 is after an 08:00 daily schedule.
      final s = const FeedSchedule(id: 'a', hour: 8, minute: 0);
      final next = s.nextOccurrence(DateTime(2025, 1, 6, 9, 0));
      expect(next, DateTime(2025, 1, 7, 8, 0));

      // Same-day occurrence still ahead counts.
      final nextSameDay = s.nextOccurrence(DateTime(2025, 1, 6, 7, 30));
      expect(nextSameDay, DateTime(2025, 1, 6, 8, 0));

      // Disabled schedules never occur.
      const disabled = FeedSchedule(
        id: 'b',
        hour: 8,
        minute: 0,
        enabled: false,
      );
      expect(disabled.nextOccurrence(DateTime(2025)), isNull);

      // Weekday-only mask skips the weekend.
      const weekdays = FeedSchedule(
        id: 'c',
        hour: 8,
        minute: 0,
        daysMask: FeedSchedule.maskWeekdays,
      );
      // 2025-01-04 is a Saturday.
      final monday = weekdays.nextOccurrence(DateTime(2025, 1, 4, 9, 0));
      expect(monday, DateTime(2025, 1, 6, 8, 0));
    });
  });

  group('FeedScheduleRepository', () {
    test('persists schedules and pending flag via SharedPreferences', () async {
      SharedPreferences.setMockInitialValues({});
      final repo = FeedScheduleRepository();
      final schedules = [
        FeedSchedule.create(hour: 6, minute: 30, label: 'AM'),
        FeedSchedule.create(hour: 18, minute: 0),
      ];
      await repo.saveSchedules(schedules);
      expect(await repo.hasPendingSync(), isTrue);
      expect(await repo.load(), schedules);

      await repo.markSynced();
      expect(await repo.hasPendingSync(), isFalse);
      expect(await repo.load(), schedules);
    });

    test('enforces the 8-schedule firmware limit', () async {
      SharedPreferences.setMockInitialValues({});
      final repo = FeedScheduleRepository();
      final eight = List.generate(
        FeedSchedule.maxCount,
        (i) => FeedSchedule.create(hour: i, minute: 0),
      );
      await repo.saveSchedules(eight); // ok
      final nine = [...eight, FeedSchedule.create(hour: 9, minute: 0)];
      expect(() => repo.saveSchedules(nine), throwsA(isA<ArgumentError>()));
    });
  });

  group('FeedScheduleController sync lifecycle', () {
    late FakeEsp32Client fakeClient;
    late ProviderContainer container;
    late FakeLocalTelemetry telemetry;

    DeviceState liveState() => DeviceState.fromEsp32Telemetry(
      Esp32Telemetry.fromJson(const {}),
      '192.0.2.1',
      receivedAt: DateTime.now(),
    );

    setUp(() {
      SharedPreferences.setMockInitialValues({});
      fakeClient = FakeEsp32Client();
      container = ProviderContainer(
        overrides: [
          esp32ClientProvider.overrideWithValue(fakeClient),
          localTelemetryProvider.overrideWith((ref) => FakeLocalTelemetry(ref)),
        ],
      );
      addTearDown(container.dispose);
      // Force creation of the (fake) telemetry notifier and the schedule
      // controller so its live-edge listener is armed before emit().
      telemetry =
          container.read(localTelemetryProvider.notifier) as FakeLocalTelemetry;
      container.read(feedScheduleControllerProvider);
    });

    Future<void> pump() =>
        Future<void>.delayed(const Duration(milliseconds: 50));

    test('offline edit saves locally and marks pendingLanSync', () async {
      final ctrl = container.read(feedScheduleControllerProvider.notifier);
      await ctrl.addSchedule(
        FeedSchedule.create(hour: 6, minute: 30, label: 'AM'),
      );
      await pump();

      final state = container.read(feedScheduleControllerProvider);
      expect(state.schedules, hasLength(1));
      expect(state.syncStatus, FeedScheduleSyncStatus.pendingLanSync);
      expect(fakeClient.pushCount, 0);
      expect(
        await container.read(feedScheduleRepositoryProvider).hasPendingSync(),
        isTrue,
      );
    });

    test('LOCAL LIVE reconnect auto-pushes pending schedules', () async {
      final ctrl = container.read(feedScheduleControllerProvider.notifier);
      await ctrl.addSchedule(
        FeedSchedule.create(hour: 7, minute: 15, label: 'AM feed'),
      );
      await pump();
      expect(fakeClient.pushCount, 0);

      // Simulate fresh local telemetry (LOCAL LIVE edge).
      telemetry.emit(liveState());
      await pump();
      await pump();

      expect(fakeClient.pushCount, 1);
      expect(fakeClient.lastPushed, hasLength(1));
      expect(fakeClient.lastPushed!.single.hour, 7);
      expect(fakeClient.lastPushed!.single.minute, 15);

      final state = container.read(feedScheduleControllerProvider);
      expect(state.syncStatus, FeedScheduleSyncStatus.synced);
      expect(state.esp32TimeSynced, isTrue);
      expect(state.esp32CurrentTime, '06:30:00');
      expect(
        await container.read(feedScheduleRepositoryProvider).hasPendingSync(),
        isFalse,
      );
    });

    test(
      'deleteSchedule removes locally and marks pendingLanSync offline',
      () async {
        final ctrl = container.read(feedScheduleControllerProvider.notifier);
        final keep = FeedSchedule.create(hour: 6, minute: 30, label: 'keep');
        final drop = FeedSchedule.create(hour: 18, minute: 0, label: 'drop');
        await ctrl.addSchedule(keep);
        await ctrl.addSchedule(drop);
        await pump();

        await ctrl.deleteSchedule(drop.id);
        await pump();

        final state = container.read(feedScheduleControllerProvider);
        expect(state.schedules, hasLength(1));
        expect(state.schedules.single.id, keep.id);
        expect(state.syncStatus, FeedScheduleSyncStatus.pendingLanSync);
        expect(
          await container.read(feedScheduleRepositoryProvider).load(),
          hasLength(1),
        );
        expect(
          await container.read(feedScheduleRepositoryProvider).hasPendingSync(),
          isTrue,
        );
      },
    );

    test('deleteSchedule pushes the reduced list when LOCAL LIVE', () async {
      final ctrl = container.read(feedScheduleControllerProvider.notifier);
      final keep = FeedSchedule.create(hour: 6, minute: 30);
      final drop = FeedSchedule.create(hour: 18, minute: 0);
      await ctrl.addSchedule(keep);
      await ctrl.addSchedule(drop);
      await pump();

      telemetry.emit(liveState());
      await pump();
      await pump();
      expect(fakeClient.pushCount, 1);
      expect(fakeClient.lastPushed, hasLength(2));

      await ctrl.deleteSchedule(drop.id);
      await pump();
      await pump();

      expect(fakeClient.pushCount, 2);
      expect(fakeClient.lastPushed, hasLength(1));
      expect(fakeClient.lastPushed!.single.id, keep.id);

      final state = container.read(feedScheduleControllerProvider);
      expect(state.schedules, hasLength(1));
      expect(state.syncStatus, FeedScheduleSyncStatus.synced);
      expect(
        await container.read(feedScheduleRepositoryProvider).hasPendingSync(),
        isFalse,
      );
    });

    test(
      'LOCAL LIVE with empty local storage imports device schedules',
      () async {
        fakeClient.fetchResult = const Esp32SchedulesResult(
          timeSynced: true,
          currentTime: '06:30:00',
          weekday: 3,
          schedules: [
            FeedSchedule(
              id: 'dev-1',
              label: 'Board schedule',
              hour: 5,
              minute: 45,
              daysMask: 127,
              portionGrams: 60,
              enabled: true,
            ),
          ],
        );

        telemetry.emit(liveState());
        await pump();
        await pump();

        expect(fakeClient.fetchCount, 1);
        final state = container.read(feedScheduleControllerProvider);
        expect(state.schedules, hasLength(1));
        expect(state.schedules.single.id, 'dev-1');
        expect(state.syncStatus, FeedScheduleSyncStatus.synced);
        expect(
          await container.read(feedScheduleRepositoryProvider).hasPendingSync(),
          isFalse,
        );
      },
    );

    test('updateSchedule edits in place preserving id (offline)', () async {
      final ctrl = container.read(feedScheduleControllerProvider.notifier);
      final s = FeedSchedule.create(
        hour: 6,
        minute: 30,
        label: 'AM',
        daysMask: FeedSchedule.maskEveryDay,
        portionGrams: 50,
      );
      await ctrl.addSchedule(s);
      await ctrl.addSchedule(
        FeedSchedule.create(hour: 18, minute: 0, label: 'PM'),
      );
      await pump();

      final updated = s.copyWith(
        hour: 7,
        minute: 15,
        daysMask: FeedSchedule.maskWeekdays,
        portionGrams: 80,
        label: 'AM updated',
      );
      await ctrl.updateSchedule(updated);
      await pump();

      final state = container.read(feedScheduleControllerProvider);
      expect(state.schedules, hasLength(2)); // no duplicate, none dropped
      final found = state.schedules.where((e) => e.id == s.id);
      expect(found, hasLength(1));
      expect(found.single, updated);
      expect(state.schedules.map((e) => e.id).toSet(), hasLength(2));

      // Persisted copy matches too.
      final persisted = await container
          .read(feedScheduleRepositoryProvider)
          .load();
      expect(persisted.where((e) => e.id == s.id).single, updated);
      expect(state.syncStatus, FeedScheduleSyncStatus.pendingLanSync);
    });

    test(
      'updateSchedule pushes the edited entry with same id when LIVE',
      () async {
        final ctrl = container.read(feedScheduleControllerProvider.notifier);
        final s = FeedSchedule.create(hour: 6, minute: 30, label: 'AM');
        await ctrl.addSchedule(s);
        await pump();

        telemetry.emit(liveState());
        await pump();
        await pump();
        expect(fakeClient.pushCount, 1);

        await ctrl.updateSchedule(s.copyWith(hour: 9, minute: 45));
        await pump();
        await pump();

        expect(fakeClient.pushCount, 2);
        expect(fakeClient.lastPushed, hasLength(1));
        expect(fakeClient.lastPushed!.single.id, s.id);
        expect(fakeClient.lastPushed!.single.hour, 9);
        expect(fakeClient.lastPushed!.single.minute, 45);

        final state = container.read(feedScheduleControllerProvider);
        expect(state.schedules.single.id, s.id);
        expect(state.schedules.single.hour, 9);
        expect(state.syncStatus, FeedScheduleSyncStatus.synced);
      },
    );

    test('failed PUT keeps the local edit and pendingLanSync', () async {
      final ctrl = container.read(feedScheduleControllerProvider.notifier);
      final s = FeedSchedule.create(hour: 6, minute: 30, label: 'AM');
      await ctrl.addSchedule(s);
      await pump();

      telemetry.emit(liveState());
      await pump();
      await pump();
      expect(fakeClient.pushCount, 1);
      expect(
        await container.read(feedScheduleRepositoryProvider).hasPendingSync(),
        isFalse,
      );

      // ESP32 starts rejecting pushes (e.g. 401 bad token).
      fakeClient.pushError = const Esp32Exception('Invalid device token');
      await ctrl.updateSchedule(s.copyWith(hour: 10, minute: 0));
      await pump();
      await pump();
      await pump();

      final state = container.read(feedScheduleControllerProvider);
      // Local edit is NEVER discarded.
      expect(state.schedules, hasLength(1));
      expect(state.schedules.single.hour, 10);
      expect(state.schedules.single.minute, 0);
      expect(
        state.syncStatus == FeedScheduleSyncStatus.error ||
            state.syncStatus == FeedScheduleSyncStatus.pendingLanSync,
        isTrue,
        reason: 'expected error or pendingLanSync, got ${state.syncStatus}',
      );
      // Pending flag survives so the next LOCAL LIVE retries the push.
      expect(
        await container.read(feedScheduleRepositoryProvider).hasPendingSync(),
        isTrue,
      );
    });

    test('edit landing mid-push is re-pushed by the drain loop', () async {
      final ctrl = container.read(feedScheduleControllerProvider.notifier);
      final s = FeedSchedule.create(hour: 6, minute: 30, label: 'AM');
      await ctrl.addSchedule(s);
      await pump();

      telemetry.emit(liveState());
      await pump();
      await pump();
      expect(fakeClient.pushCount, 1);
      expect(fakeClient.lastPushed!.single.hour, 6);

      // Gate the next push so the edit below lands while it is in flight.
      final gate = Completer<void>();
      fakeClient.pushGate = gate;
      final pushFuture = ctrl.updateSchedule(s.copyWith(hour: 8, minute: 0));
      await pump();
      expect(fakeClient.pushCount, 2); // second PUT is now blocked

      // This edit arrives while push #2 is in flight — its own
      // syncToEsp32() call short-circuits on _syncInFlight.
      final editFuture = ctrl.updateSchedule(s.copyWith(hour: 11, minute: 30));
      await pump();
      gate.complete();
      await pushFuture;
      await editFuture;
      await pump();
      await pump();
      await pump();

      // The drain loop must have pushed the LATEST list, not the stale one.
      expect(fakeClient.pushCount, greaterThanOrEqualTo(3));
      expect(fakeClient.lastPushed, hasLength(1));
      expect(fakeClient.lastPushed!.single.id, s.id);
      expect(fakeClient.lastPushed!.single.hour, 11);
      expect(fakeClient.lastPushed!.single.minute, 30);

      final state = container.read(feedScheduleControllerProvider);
      expect(state.schedules.single.hour, 11);
      expect(state.syncStatus, FeedScheduleSyncStatus.synced);
      expect(
        await container.read(feedScheduleRepositoryProvider).hasPendingSync(),
        isFalse,
      );
    });
  });

  group('SchedulesSummaryCard (home card)', () {
    Widget wrap(FeedScheduleState state) => MaterialApp(
      home: Scaffold(
        body: SchedulesSummaryCard(state: state, onTap: () {}),
      ),
    );

    testWidgets('shows "No schedules set" when empty', (tester) async {
      await tester.pumpWidget(wrap(const FeedScheduleState()));
      expect(find.text('No schedules set'), findsOneWidget);
      expect(find.text('Synced to ESP32'), findsOneWidget);
    });

    testWidgets('shows exact active count for mixed enabled/disabled', (
      tester,
    ) async {
      final state = FeedScheduleState(
        schedules: [
          FeedSchedule.create(hour: 6, minute: 30, label: 'AM'),
          FeedSchedule.create(
            hour: 18,
            minute: 0,
            label: 'PM',
          ).copyWith(enabled: false),
          FeedSchedule.create(hour: 12, minute: 0, label: 'Noon'),
        ],
        syncStatus: FeedScheduleSyncStatus.pendingLanSync,
      );
      await tester.pumpWidget(wrap(state));
      expect(find.text('2 of 3 schedules active'), findsOneWidget);
      expect(find.text('Pending LAN Sync'), findsOneWidget);
    });

    testWidgets('count text updates when a schedule is deleted', (
      tester,
    ) async {
      FeedScheduleState state = FeedScheduleState(
        schedules: [
          FeedSchedule.create(hour: 6, minute: 30),
          FeedSchedule.create(hour: 18, minute: 0),
        ],
      );
      await tester.pumpWidget(wrap(state));
      expect(find.text('2 schedules active'), findsOneWidget);

      state = FeedScheduleState(schedules: state.schedules.sublist(0, 1));
      await tester.pumpWidget(wrap(state));
      expect(find.text('1 schedule active'), findsOneWidget);
    });

    testWidgets('next feed shows time and schedule label', (tester) async {
      final state = FeedScheduleState(
        schedules: [
          FeedSchedule.create(hour: 6, minute: 30, label: 'Morning Feed'),
        ],
      );
      await tester.pumpWidget(wrap(state));
      expect(find.text('1 schedule active'), findsOneWidget);
      expect(find.textContaining('Morning Feed'), findsOneWidget);
    });
  });
}

/// Fake ESP32 client recording schedule sync calls.
class FakeEsp32Client extends Esp32Client {
  FakeEsp32Client() : super(host: '192.0.2.1', token: 'test-token');

  int pushCount = 0;
  int fetchCount = 0;
  List<FeedSchedule>? lastPushed;
  Esp32SchedulesResult fetchResult = const Esp32SchedulesResult(
    timeSynced: true,
    currentTime: '06:30:00',
    weekday: 3,
    schedules: [],
  );

  /// When set, every pushSchedules throws this instead of succeeding.
  Esp32Exception? pushError;

  /// When set, pushSchedules awaits this completer first (simulates a slow
  /// LAN round-trip so tests can land edits mid-flight).
  Completer<void>? pushGate;

  @override
  Future<Esp32SchedulesResult> fetchSchedules() async {
    fetchCount++;
    return fetchResult;
  }

  @override
  Future<Esp32SchedulesResult> pushSchedules(
    List<FeedSchedule> schedules,
  ) async {
    pushCount++;
    lastPushed = List.of(schedules);
    final gate = pushGate;
    pushGate = null; // single-use: only the first push blocks
    if (gate != null) await gate.future;
    final error = pushError;
    if (error != null) throw error;
    return Esp32SchedulesResult(
      timeSynced: true,
      currentTime: '06:30:00',
      weekday: 3,
      schedules: schedules,
    );
  }
}

/// Test double for the local telemetry controller: exposes [emit] so tests
/// can inject fresh local snapshots (LOCAL LIVE edges) without polling.
class FakeLocalTelemetry extends LocalTelemetryController {
  FakeLocalTelemetry(Ref ref) : super(ref);

  void emit(DeviceState state) {
    this.state = AsyncValue.data(state);
  }
}
