import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart' hide SupabaseClient;

import '../../core/networking/device_discovery_service.dart';
import '../../core/networking/esp32_client.dart';
import '../../core/networking/esp32_settings.dart';
import '../../core/supabase/supabase_client.dart';
import '../../data/models/device_state.dart';
import '../../data/models/feed_schedule.dart';
import '../../data/repositories/device_state_repository.dart';
import '../../data/repositories/feed_schedule_repository.dart';
import '../../data/repositories/esp32_telemetry_repository.dart';
import '../../data/repositories/mock/mock_device_state_repository.dart';
import '../../data/repositories/supabase/supabase_device_repository.dart';
import '../../data/repositories/supabase/supabase_device_state_repository.dart';

/// How recent a local snapshot must be to count as "live".
const Duration kLocalLiveWindow = Duration(seconds: 5);

/// Cloud (Supabase) device-state repository — secondary telemetry source.
final deviceStateRepositoryProvider = Provider<DeviceStateRepository>((ref) {
  final supabase = SupabaseClient.client;
  final deviceId = SupabaseClient.deviceId;
  if (supabase != null && deviceId != null && deviceId.isNotEmpty) {
    final repo = SupabaseDeviceStateRepository(
      client: supabase.client,
      deviceId: deviceId,
    );
    ref.onDispose(repo.dispose);
    return repo;
  }
  final repo = MockDeviceStateRepository();
  ref.onDispose(repo.dispose);
  return repo;
});

/// Cloud device-state stream (Realtime). Renamed semantics: this is now the
/// SECONDARY source; local ESP32 telemetry takes precedence when live.
final deviceStateProvider = StreamProvider<DeviceState>((ref) {
  final repository = ref.watch(deviceStateRepositoryProvider);
  return repository.deviceStateStream;
});

/// Builds the ESP32 HTTP client from persisted settings.
final esp32ClientProvider = Provider<Esp32Client?>((ref) {
  final settings = ref.watch(esp32SettingsProvider);
  if (settings == null) return null;
  final expectedId = SupabaseClient.deviceId ?? '';
  return Esp32Client(
    host: settings.host,
    port: settings.port,
    token: settings.token,
    expectedDeviceId: expectedId.isNotEmpty ? expectedId : null,
  );
});

/// Reads endpoint credentials (local_api_token, last_local_ip/port) from the
/// Supabase `devices` row. Null when Supabase or DEVICE_ID isn't configured.
final supabaseDeviceRepositoryProvider = Provider<SupabaseDeviceRepository?>((
  ref,
) {
  final supabase = SupabaseClient.client;
  final deviceId = SupabaseClient.deviceId;
  if (supabase == null || deviceId == null || deviceId.isEmpty) {
    return null;
  }
  return SupabaseDeviceRepository(client: supabase.client, deviceId: deviceId);
});

/// UI-facing discovery scan state.
class DeviceDiscoveryState {
  final bool isDiscovering;
  final VerifiedEndpoint? lastVerified;
  final String? lastError;

  const DeviceDiscoveryState({
    this.isDiscovering = false,
    this.lastVerified,
    this.lastError,
  });
}

/// Drives automatic ESP32 LAN discovery: scans on startup (when
/// autoDiscovery is enabled), whenever telemetry reports the device
/// unavailable, and on explicit Scan Now requests. A verified endpoint is
/// persisted via esp32SettingsProvider so esp32ClientProvider reconnects
/// without user input.
class DeviceDiscoveryController extends StateNotifier<DeviceDiscoveryState> {
  DeviceDiscoveryController(this._ref) : super(const DeviceDiscoveryState()) {
    // Auto-scan once settings load and autoDiscovery is enabled; also pull
    // cloud-synced credentials (token + last known LAN IP) once per session.
    _ref.listen<Esp32Settings?>(esp32SettingsProvider, (_, next) {
      if (next == null) return;
      unawaited(_syncCloudCredentials());
      if (next.autoDiscovery == true) unawaited(_autoScan());
    }, fireImmediately: true);

    // Re-sync credentials the moment a user signs in — the devices row is
    // only readable/claimable with an authenticated session, so the startup
    // sync above may have run before login and found nothing.
    final supabase = SupabaseClient.client;
    if (supabase != null) {
      _authSub = supabase.client.auth.onAuthStateChange.listen((state) {
        if (state.event == AuthChangeEvent.signedIn ||
            state.event == AuthChangeEvent.initialSession) {
          _cloudSyncDone = false;
          unawaited(_syncCloudCredentials());
        }
      });
    }
  }

  final Ref _ref;
  StreamSubscription<AuthState>? _authSub;
  bool _scanInFlight = false;
  bool _autoScanDone = false;
  bool _cloudSyncDone = false;
  bool _disposed = false;
  int _lastAutoScanMs = 0;

  /// Minimum gap between automatic (non-user-initiated) scans so a flapping
  /// link doesn't spam the LAN with probes.
  static const int _autoScanCooldownMs = 15000;

  /// Explicit user request — always runs (unless one is in flight).
  Future<void> scanNow() => _scan();

  /// Triggered by the telemetry repository after maxConsecutiveFailures.
  void onDeviceUnavailable() {
    final settings = _ref.read(esp32SettingsProvider);
    if (settings?.autoDiscovery != true) return;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    if (nowMs - _lastAutoScanMs < _autoScanCooldownMs) return;
    unawaited(_scan());
  }

  Future<void> _autoScan() async {
    if (_autoScanDone) return;
    final settings = _ref.read(esp32SettingsProvider);
    if (settings?.autoDiscovery != true) return;
    _autoScanDone = true;
    await _scan();
  }

  /// Pull local_api_token + last_local_ip/port from the Supabase `devices`
  /// row once per session. The token replaces the dart-define fallback and
  /// the IP becomes the tertiary discovery candidate (cloud fallback).
  Future<void> _syncCloudCredentials() async {
    if (_cloudSyncDone || _disposed) return;
    _cloudSyncDone = true;
    final repo = _ref.read(supabaseDeviceRepositoryProvider);
    if (repo == null) return;
    try {
      final creds = await repo.fetchCredentials();
      if (creds == null || _disposed) return;
      await _ref
          .read(esp32SettingsProvider.notifier)
          .applySyncedCredentials(
            token: creds.localApiToken,
            cloudHost: creds.lastLocalIp,
            cloudPort: creds.lastLocalPort,
          );
    } catch (_) {
      // Cloud sync is best-effort — LAN discovery still works without it.
    }
  }

  Future<void> _scan() async {
    if (_scanInFlight) return;
    _scanInFlight = true;
    _lastAutoScanMs = DateTime.now().millisecondsSinceEpoch;
    state = DeviceDiscoveryState(
      isDiscovering: true,
      lastVerified: state.lastVerified,
      lastError: state.lastError,
    );
    try {
      final settings = _ref.read(esp32SettingsProvider);
      final expectedId = SupabaseClient.deviceId ?? '';
      final service = DeviceDiscoveryService(
        expectedDeviceId: expectedId.isNotEmpty ? expectedId : null,
        cloudFallbackHost: settings?.cloudFallbackHost,
        cloudFallbackPort: settings?.cloudFallbackPort ?? 80,
      );
      final found = await service.discover();
      if (_disposed) return;
      if (found != null) {
        state = DeviceDiscoveryState(
          isDiscovering: false,
          lastVerified: found,
          lastError: null,
        );
        // Persist immediately — esp32ClientProvider rebuilds and the
        // telemetry repository reconnects to the new address.
        await _ref
            .read(esp32SettingsProvider.notifier)
            .updateDiscoveredEndpoint(found.host, found.port);
      } else {
        state = DeviceDiscoveryState(
          isDiscovering: false,
          lastVerified: state.lastVerified,
          lastError: 'No ESP32 found on LAN',
        );
      }
    } catch (e) {
      if (!_disposed) {
        state = DeviceDiscoveryState(
          isDiscovering: false,
          lastVerified: state.lastVerified,
          lastError: '$e',
        );
      }
    } finally {
      _scanInFlight = false;
      if (!_disposed && state.isDiscovering) {
        state = DeviceDiscoveryState(
          isDiscovering: false,
          lastVerified: state.lastVerified,
          lastError: state.lastError,
        );
      }
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _authSub?.cancel();
    super.dispose();
  }
}

final deviceDiscoveryControllerProvider =
    StateNotifierProvider<DeviceDiscoveryController, DeviceDiscoveryState>((
      ref,
    ) {
      final controller = DeviceDiscoveryController(ref);
      ref.onDispose(controller.dispose);
      return controller;
    });

/// Convenience: whether a LAN discovery scan is currently running.
final isDiscoveringProvider = Provider<bool>(
  (ref) => ref.watch(deviceDiscoveryControllerProvider).isDiscovering,
);

/// Local ESP32 telemetry monitor. Polls /telemetry ~1/s while the dashboard
/// is active; owns the repository lifecycle and device-id adoption.
class LocalTelemetryController extends StateNotifier<AsyncValue<DeviceState?>> {
  LocalTelemetryController(this._ref) : super(const AsyncValue.data(null)) {
    _clientSub = _ref.listen<Esp32Client?>(esp32ClientProvider, (_, next) {
      _restart(next);
    }, fireImmediately: true);
  }

  final Ref _ref;
  late final ProviderSubscription<Esp32Client?> _clientSub;

  Esp32TelemetryRepository? _repo;
  DeviceState? _lastLocal;

  Esp32TelemetryRepository? get telemetryRepository => _repo;
  String? _error;
  bool _active = false;
  bool _deviceIdAdopted = false;

  bool get isActive => _active;
  String? get lastError => _error;

  /// Start/stop polling. Called by the dashboard based on visibility +
  /// app lifecycle. Idempotent.
  void setActive(bool active) {
    _active = active;
    if (active) {
      _repo?.start();
    } else {
      _repo?.stop();
    }
  }

  void _restart(Esp32Client? client) {
    _repo?.stop();
    _repo = null;
    _lastLocal = null;
    _error = null;
    _deviceIdAdopted = false;
    state = const AsyncValue.data(null);

    if (client == null) return;
    final repo = Esp32TelemetryRepository(
      client: client,
      expectedDeviceId: client.expectedDeviceId ?? '',
    );
    repo.onTelemetry = _onTelemetry;
    repo.onUnavailable = (e) {
      _error = e;
      state = AsyncValue.data(_lastLocal);
      _ref
          .read(deviceDiscoveryControllerProvider.notifier)
          .onDeviceUnavailable();
    };
    repo.onRecovered = () {
      _error = null;
    };
    _repo = repo;
    if (_active) repo.start();
  }

  void _onTelemetry(DeviceState state) {
    _lastLocal = state;
    _error = null;
    // Adopt the device_id learned from the first good response so later
    // responses are verified even without a Supabase-configured id.
    final client = _ref.read(esp32ClientProvider);
    if (!_deviceIdAdopted &&
        (client?.expectedDeviceId == null ||
            client!.expectedDeviceId!.isEmpty) &&
        state.deviceId != null &&
        state.deviceId!.isNotEmpty) {
      client?.expectedDeviceId = state.deviceId;
      _deviceIdAdopted = true;
    }
    this.state = AsyncValue.data(state);
  }

  @override
  void dispose() {
    _clientSub.close();
    _repo?.stop();
    super.dispose();
  }
}

final localTelemetryProvider =
    StateNotifierProvider<LocalTelemetryController, AsyncValue<DeviceState?>>((
      ref,
    ) {
      final controller = LocalTelemetryController(ref);
      ref.onDispose(controller.dispose);
      return controller;
    });

/// Resolved dashboard state: fresh local telemetry wins; otherwise the latest
/// cloud (Supabase) snapshot; otherwise the last-known local reading marked
/// stale by its age; otherwise offline.
final dashboardStateProvider = Provider<DeviceState>((ref) {
  final localAsync = ref.watch(localTelemetryProvider);
  final cloudAsync = ref.watch(deviceStateProvider);

  final local = localAsync.valueOrNull;
  final cloud = cloudAsync.valueOrNull;
  final now = DateTime.now();

  if (local != null && now.difference(local.updatedAt) < kLocalLiveWindow) {
    return local;
  }
  if (cloud != null) {
    return cloud;
  }
  if (local != null) {
    return local; // stale — UI marks it via updatedAt age
  }
  return DeviceState.offline();
});

// ============================================================================
// ONBOARD FEEDING SCHEDULES (local persistence + LAN auto-sync to ESP32)
// ============================================================================

/// Sync state of the local schedule list vs. the ESP32's NVS store.
enum FeedScheduleSyncStatus {
  synced, // local list confirmed on the ESP32 (or nothing to push)
  pendingLanSync, // local edits saved; ESP32 not reachable yet
  syncing, // a GET/PUT /v1/schedules exchange is in flight
  error, // last sync attempt failed (see [FeedScheduleState.syncError])
}

class FeedScheduleState {
  final List<FeedSchedule> schedules;
  final FeedScheduleSyncStatus syncStatus;
  final String? syncError;

  /// ESP32-reported NTP clock state from the last /v1/schedules exchange.
  /// null = never fetched this session.
  final bool? esp32TimeSynced;
  final String? esp32CurrentTime; // "HH:MM:SS" while synced

  const FeedScheduleState({
    this.schedules = const [],
    this.syncStatus = FeedScheduleSyncStatus.synced,
    this.syncError,
    this.esp32TimeSynced,
    this.esp32CurrentTime,
  });

  FeedScheduleState copyWith({
    List<FeedSchedule>? schedules,
    FeedScheduleSyncStatus? syncStatus,
    String? syncError,
    bool? esp32TimeSynced,
    String? esp32CurrentTime,
    bool clearSyncError = false,
    bool clearEsp32Clock = false,
  }) {
    return FeedScheduleState(
      schedules: schedules ?? this.schedules,
      syncStatus: syncStatus ?? this.syncStatus,
      syncError: clearSyncError ? null : (syncError ?? this.syncError),
      esp32TimeSynced: clearEsp32Clock
          ? null
          : (esp32TimeSynced ?? this.esp32TimeSynced),
      esp32CurrentTime: clearEsp32Clock
          ? null
          : (esp32CurrentTime ?? this.esp32CurrentTime),
    );
  }
}

/// Owns the phone-side schedule list and its sync lifecycle:
///
/// - Edits are persisted to SharedPreferences immediately; when LOCAL LIVE
///   telemetry is fresh the new list is pushed via PUT /v1/schedules right
///   away, otherwise `hasPendingSync` stays set.
/// - On every LOCAL LIVE (re)connect — detected as a transition of the local
///   telemetry snapshot to fresh — pending edits are pushed; when nothing is
///   pending the device list is fetched instead, and imported when local
///   storage is empty (e.g. fresh install or re-paired device).
class FeedScheduleController extends StateNotifier<FeedScheduleState> {
  FeedScheduleController(this._ref) : super(const FeedScheduleState()) {
    _loaded = _load();
    // A client (re)build means the endpoint may have changed — force the
    // live-edge detector to re-arm so the next fresh telemetry re-syncs.
    _clientSub = _ref.listen<Esp32Client?>(esp32ClientProvider, (_, _) {
      _wasLive = false;
      _evaluateLive();
    });
    _telemetrySub = _ref.listen<AsyncValue<DeviceState?>>(
      localTelemetryProvider,
      (_, _) => _evaluateLive(),
      fireImmediately: true,
    );
  }

  final Ref _ref;
  late final Future<void> _loaded;
  late final ProviderSubscription<Esp32Client?> _clientSub;
  late final ProviderSubscription<AsyncValue<DeviceState?>> _telemetrySub;

  bool _wasLive = false;
  bool _syncInFlight = false;

  /// Set whenever a local edit is persisted or a push finishes with a
  /// newer local list than the one it sent. [_drainPendingSync] only runs
  /// while this is true, so a persistently failing PUT can't retry-loop.
  bool _redrainPending = false;

  /// Same freshness rule as the dashboard: a local snapshot counts as LIVE
  /// only while it is younger than [kLocalLiveWindow].
  bool _isLocalLive() {
    final s = _ref.read(localTelemetryProvider).valueOrNull;
    if (s == null || s.source != TelemetrySource.local) return false;
    return DateTime.now().difference(s.updatedAt) < kLocalLiveWindow;
  }

  void _evaluateLive() {
    final live = _isLocalLive();
    if (live && !_wasLive) {
      _wasLive = true;
      unawaited(_syncOnLocalLive());
    } else if (!live) {
      _wasLive = false;
    }
  }

  Future<void> _load() async {
    final repo = _ref.read(feedScheduleRepositoryProvider);
    final list = await repo.load();
    final pending = await repo.hasPendingSync();
    if (!mounted) return;
    state = FeedScheduleState(
      schedules: list,
      syncStatus: pending
          ? FeedScheduleSyncStatus.pendingLanSync
          : FeedScheduleSyncStatus.synced,
    );
  }

  /// LOCAL LIVE (re)connect handler: push pending edits, otherwise pull the
  /// board's list so the app reflects what the ESP32 actually stores.
  Future<void> _syncOnLocalLive() async {
    await _loaded;
    if (_syncInFlight || !mounted) return;
    final client = _ref.read(esp32ClientProvider);
    if (client == null) return;
    _syncInFlight = true;
    try {
      final repo = _ref.read(feedScheduleRepositoryProvider);
      if (await repo.hasPendingSync()) {
        await _push(client);
      } else {
        await _pull(client);
      }
    } finally {
      _syncInFlight = false;
      // Local edits may have landed while the request was in flight.
      unawaited(_drainPendingSync());
    }
  }

  /// GET /v1/schedules. Adopts the device list only when local storage is
  /// empty; otherwise local wins (it was previously synced or is pending).
  Future<void> _pull(Esp32Client client) async {
    if (!mounted) return;
    state = state.copyWith(
      syncStatus: FeedScheduleSyncStatus.syncing,
      clearSyncError: true,
    );
    try {
      final result = await client.fetchSchedules();
      if (!mounted) return;
      final repo = _ref.read(feedScheduleRepositoryProvider);
      if (state.schedules.isEmpty && result.schedules.isNotEmpty) {
        await repo.saveSyncedSchedules(result.schedules);
        if (!mounted) return;
        state = state.copyWith(
          schedules: result.schedules,
          syncStatus: FeedScheduleSyncStatus.synced,
          esp32TimeSynced: result.timeSynced,
          esp32CurrentTime: result.currentTime,
        );
      } else {
        state = state.copyWith(
          syncStatus: FeedScheduleSyncStatus.synced,
          esp32TimeSynced: result.timeSynced,
          esp32CurrentTime: result.currentTime,
        );
      }
    } on Esp32Exception catch (e) {
      if (!mounted) return;
      // A failed pull doesn't corrupt local state — restore the badge from
      // the persisted pending flag instead of showing a spurious error.
      final pending = await _ref
          .read(feedScheduleRepositoryProvider)
          .hasPendingSync();
      if (!mounted) return;
      state = state.copyWith(
        syncStatus: pending
            ? FeedScheduleSyncStatus.pendingLanSync
            : FeedScheduleSyncStatus.synced,
        syncError: pending ? e.message : null,
        clearSyncError: !pending,
      );
    }
  }

  /// PUT /v1/schedules with the current local list. On success the pending
  /// flag is cleared — but only when the pushed list is still the current
  /// one. Edits that land mid-flight keep `hasPendingSync` set so the
  /// drain loop pushes the newer list next.
  Future<void> _push(Esp32Client client) async {
    if (!mounted) return;
    state = state.copyWith(
      syncStatus: FeedScheduleSyncStatus.syncing,
      clearSyncError: true,
    );
    final pushed = List.of(state.schedules);
    try {
      final result = await client.pushSchedules(pushed);
      final repo = _ref.read(feedScheduleRepositoryProvider);
      if (_sameScheduleList(state.schedules, pushed)) {
        await repo.markSynced();
        if (!mounted) return;
        state = state.copyWith(
          syncStatus: FeedScheduleSyncStatus.synced,
          esp32TimeSynced: result.timeSynced,
          esp32CurrentTime: result.currentTime,
        );
      } else {
        // Local edits arrived while the PUT was in flight — they are still
        // pending; _drainPendingSync will push them.
        _redrainPending = true;
        if (!mounted) return;
        state = state.copyWith(
          syncStatus: FeedScheduleSyncStatus.pendingLanSync,
          esp32TimeSynced: result.timeSynced,
          esp32CurrentTime: result.currentTime,
        );
      }
    } on Esp32Exception catch (e) {
      if (!mounted) return;
      // hasPendingSync stays true — the next LOCAL LIVE reconnect retries.
      state = state.copyWith(
        syncStatus: FeedScheduleSyncStatus.error,
        syncError: e.message,
      );
    }
  }

  static bool _sameScheduleList(List<FeedSchedule> a, List<FeedSchedule> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  /// After any sync attempt finishes, push again if local edits arrived
  /// while a request was in flight. Gated on [_redrainPending] so a failed
  /// PUT (which also leaves the pending flag set) does not retry-loop —
  /// the next LOCAL LIVE edge or manual sync retries instead.
  Future<void> _drainPendingSync() async {
    if (_syncInFlight || !mounted || !_redrainPending) return;
    _redrainPending = false;
    final repo = _ref.read(feedScheduleRepositoryProvider);
    if (!await repo.hasPendingSync()) return;
    if (!mounted) return;
    if (!_isLocalLive()) {
      state = state.copyWith(
        syncStatus: FeedScheduleSyncStatus.pendingLanSync,
        clearSyncError: true,
      );
      return;
    }
    final client = _ref.read(esp32ClientProvider);
    if (client == null) return;
    _syncInFlight = true;
    try {
      await _push(client);
    } finally {
      _syncInFlight = false;
      // Edits could have landed during this push too — chain once more.
      unawaited(_drainPendingSync());
    }
  }

  /// Manual "Sync to ESP32" — always pushes the local list. When another
  /// sync is already in flight the pending flag stays set and the drain
  /// loop retries with the latest list once it finishes.
  Future<void> syncToEsp32() async {
    await _loaded;
    if (_syncInFlight || !mounted) return;
    final client = _ref.read(esp32ClientProvider);
    if (client == null || !_isLocalLive()) {
      state = state.copyWith(
        syncStatus: FeedScheduleSyncStatus.pendingLanSync,
        syncError: 'ESP32 not reachable on LAN',
      );
      return;
    }
    _syncInFlight = true;
    try {
      await _push(client);
    } finally {
      _syncInFlight = false;
      unawaited(_drainPendingSync());
    }
  }

  /// Persist [next] locally, then push immediately when LOCAL LIVE is
  /// active — otherwise the pending-sync flag queues it for reconnect.
  Future<void> _applyLocalEdit(
    List<FeedSchedule> Function(List<FeedSchedule> current) update,
  ) async {
    await _loaded;
    if (!mounted) return;
    final next = update(List.of(state.schedules));
    final repo = _ref.read(feedScheduleRepositoryProvider);
    await repo.saveSchedules(next); // persists + sets hasPendingSync
    if (!mounted) return;
    state = state.copyWith(schedules: next);
    // Ensure the post-sync drain pushes this edit even if another request
    // (push or pull) is currently in flight.
    _redrainPending = true;
    if (_isLocalLive()) {
      await syncToEsp32();
    } else {
      state = state.copyWith(
        syncStatus: FeedScheduleSyncStatus.pendingLanSync,
        clearSyncError: true,
      );
    }
  }

  Future<void> addSchedule(FeedSchedule schedule) {
    return _applyLocalEdit((current) {
      if (current.length >= FeedSchedule.maxCount) {
        throw StateError(
          'Maximum of ${FeedSchedule.maxCount} schedules reached',
        );
      }
      if (current.any((s) => s.id == schedule.id)) {
        throw StateError('Schedule id already exists');
      }
      return [...current, schedule];
    });
  }

  Future<void> updateSchedule(FeedSchedule schedule) {
    return _applyLocalEdit((current) {
      final index = current.indexWhere((s) => s.id == schedule.id);
      if (index < 0) throw StateError('Schedule not found');
      final next = List.of(current)..[index] = schedule;
      return next;
    });
  }

  Future<void> deleteSchedule(String id) {
    return _applyLocalEdit(
      (current) => current.where((s) => s.id != id).toList(),
    );
  }

  Future<void> setScheduleEnabled(String id, bool enabled) {
    return _applyLocalEdit((current) {
      return current
          .map((s) => s.id == id ? s.copyWith(enabled: enabled) : s)
          .toList();
    });
  }

  bool _disposedFlag = false;

  @override
  void dispose() {
    // StateNotifierProvider may dispose the notifier itself in addition to
    // the ref.onDispose callback — guard against a double dispose.
    if (_disposedFlag) return;
    _disposedFlag = true;
    _clientSub.close();
    _telemetrySub.close();
    super.dispose();
  }
}

final feedScheduleControllerProvider =
    StateNotifierProvider<FeedScheduleController, FeedScheduleState>((ref) {
      final controller = FeedScheduleController(ref);
      ref.onDispose(controller.dispose);
      return controller;
    });
