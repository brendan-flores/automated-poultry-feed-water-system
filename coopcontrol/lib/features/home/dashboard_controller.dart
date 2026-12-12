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

/// Reactive paired-device binding. Mirrors [SupabaseClient.deviceId], which is
/// kept in sync with `esp32SettingsProvider.pairedDeviceId` by
/// savePairedDevice / clearPairing / load — watching settings here makes the
/// binding rebuild on pair, unpair, and account sign-out.
final pairedDeviceIdProvider = Provider<String?>((ref) {
  final settings = ref.watch(esp32SettingsProvider);
  final id = SupabaseClient.deviceId;
  if (id != null && id.isNotEmpty) return id;
  final cached = settings?.pairedDeviceId ?? '';
  return cached.isEmpty ? null : cached;
});

/// Cloud (Supabase) device-state repository — secondary telemetry source.
final deviceStateRepositoryProvider = Provider<DeviceStateRepository>((ref) {
  final pairedId = ref.watch(pairedDeviceIdProvider);
  final supabase = SupabaseClient.client;
  if (supabase != null && pairedId != null && pairedId.isNotEmpty) {
    final repo = SupabaseDeviceStateRepository(
      client: supabase.client,
      deviceId: pairedId,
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
/// Emits offline immediately while the account has no paired controller.
final deviceStateProvider = StreamProvider<DeviceState>((ref) {
  final pairedId = ref.watch(pairedDeviceIdProvider);
  if (SupabaseClient.isInitialized && (pairedId == null || pairedId.isEmpty)) {
    return Stream.value(DeviceState.offline());
  }
  final repository = ref.watch(deviceStateRepositoryProvider);
  return repository.deviceStateStream;
});

/// Builds the ESP32 HTTP client from persisted settings. Returns null while
/// the account is unpaired (Supabase mode) or no endpoint is configured, so
/// all LAN polling/commands stay inert until pairing completes.
final esp32ClientProvider = Provider<Esp32Client?>((ref) {
  final settings = ref.watch(esp32SettingsProvider);
  final pairedId = ref.watch(pairedDeviceIdProvider);
  if (settings == null) return null;
  if (SupabaseClient.isInitialized && (pairedId == null || pairedId.isEmpty)) {
    return null;
  }
  if (settings.host.isEmpty) return null;
  final expectedId = pairedId ?? SupabaseClient.deviceId ?? '';
  return Esp32Client(
    host: settings.host,
    port: settings.port,
    token: settings.token,
    expectedDeviceId: expectedId.isNotEmpty ? expectedId : null,
  );
});

/// Reads the signed-in user's paired `devices` row (identity + endpoint
/// credentials). Null when Supabase isn't initialized.
final supabaseDeviceRepositoryProvider = Provider<SupabaseDeviceRepository?>((
  ref,
) {
  final supabase = SupabaseClient.client;
  if (supabase == null) {
    return null;
  }
  return SupabaseDeviceRepository(client: supabase.client);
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
    // Auto-scan once settings load, autoDiscovery is enabled, AND a device
    // is paired; also reconcile the account's owned device once per session.
    _ref.listen<Esp32Settings?>(esp32SettingsProvider, (_, next) {
      if (next == null) return;
      unawaited(_syncOwnedDevice());
      if (next.autoDiscovery == true) unawaited(_autoScan());
    }, fireImmediately: true);

    // Re-sync the owned device the moment a user signs in — the devices row
    // is only readable with an authenticated session, so the startup sync
    // above may have run before login and found nothing. On sign-out, drop
    // the local pairing cache so the next account starts clean.
    final supabase = SupabaseClient.client;
    if (supabase != null) {
      _authSub = supabase.client.auth.onAuthStateChange.listen((state) {
        if (state.event == AuthChangeEvent.signedIn ||
            state.event == AuthChangeEvent.initialSession) {
          _ownedSyncDone = false;
          unawaited(_syncOwnedDevice());
        } else if (state.event == AuthChangeEvent.signedOut) {
          _ownedSyncDone = false;
          unawaited(_ref.read(esp32SettingsProvider.notifier).clearPairing());
        }
      });
    }
  }

  final Ref _ref;
  StreamSubscription<AuthState>? _authSub;
  bool _scanInFlight = false;
  Future<void>? _activeScanFuture;
  bool _autoScanDone = false;
  bool _ownedSyncDone = false;
  bool _disposed = false;
  int _lastAutoScanMs = 0;

  /// Minimum gap between automatic (non-user-initiated) scans so a flapping
  /// link doesn't spam the LAN with probes.
  static const int _autoScanCooldownMs = 15000;

  /// True when LAN discovery may run: always in mock mode; in Supabase mode
  /// only after a controller is paired to the signed-in account.
  bool get _discoveryAllowed {
    if (!SupabaseClient.isInitialized) return true;
    final id = _ref.read(pairedDeviceIdProvider);
    return id != null && id.isNotEmpty;
  }

  /// Explicit user request — always runs (unless one is in flight).
  Future<void> scanNow() => _scan();

  /// Re-run the owned-device reconciliation on demand (e.g. pull-to-refresh
  /// while the account gate shows "no controller paired").
  Future<void> syncOwnedDevice() => _syncOwnedDevice();

  /// Triggered by the telemetry repository after maxConsecutiveFailures.
  void onDeviceUnavailable() {
    if (!_discoveryAllowed) return;
    final settings = _ref.read(esp32SettingsProvider);
    if (settings?.autoDiscovery != true) return;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    if (nowMs - _lastAutoScanMs < _autoScanCooldownMs) return;
    unawaited(_scan());
  }

  Future<void> _autoScan() async {
    if (_autoScanDone) return;
    if (!_discoveryAllowed) return;
    final settings = _ref.read(esp32SettingsProvider);
    if (settings?.autoDiscovery != true) return;
    _autoScanDone = true;
    await _scan();
  }

  /// Reconcile the signed-in account's paired device once per session:
  ///   - owned row found  -> persist identity + endpoint via savePairedDevice
  ///     and kick a LAN discovery scan;
  ///   - no owned row     -> clear any stale local pairing (fresh account or
  ///     ownership transferred to another user).
  /// In mock mode (no Supabase) this is a no-op.
  Future<void> _syncOwnedDevice() async {
    if (_ownedSyncDone || _disposed) return;
    _ownedSyncDone = true;
    final repo = _ref.read(supabaseDeviceRepositoryProvider);
    if (repo == null) return; // mock mode — nothing to reconcile
    try {
      final owned = await repo.fetchOwnedDevice();
      if (_disposed) return;
      final settings = _ref.read(esp32SettingsProvider);
      if (owned == null || owned.deviceId.isEmpty) {
        if (settings?.isPaired == true) {
          await _ref.read(esp32SettingsProvider.notifier).clearPairing();
        }
        return;
      }
      await _ref
          .read(esp32SettingsProvider.notifier)
          .savePairedDevice(
            deviceId: owned.deviceId,
            deviceName: owned.name,
            token: owned.localApiToken ?? settings?.token ?? '',
            host: owned.lastLocalIp ?? settings?.host ?? '',
            port: owned.lastLocalPort,
          );
      // Endpoint/token may have changed — refresh LAN discovery so the
      // telemetry client reconnects to the paired controller.
      if (_ref.read(esp32SettingsProvider)?.autoDiscovery == true) {
        unawaited(_scan());
      }
    } catch (_) {
      // Cloud sync is best-effort — LAN discovery still works without it.
    }
  }

  /// Returns the in-flight scan's future when one is already running so
  /// callers (e.g. pull-to-refresh) can await the active scan instead of
  /// returning immediately.
  Future<void> _scan() {
    final active = _activeScanFuture;
    if (_scanInFlight && active != null) return active;
    final future = _performScan();
    _activeScanFuture = future;
    return future;
  }

  Future<void> _performScan() async {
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
      final expectedId = _ref.read(pairedDeviceIdProvider) ?? '';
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
      _activeScanFuture = null;
      if (!_disposed && state.isDiscovering) {
        state = DeviceDiscoveryState(
          isDiscovering: false,
          lastVerified: state.lastVerified,
          lastError: state.lastError,
        );
      }
    }
  }

  bool _disposedFlag = false;

  @override
  void dispose() {
    // Guard against double dispose (provider auto-dispose + ref.onDispose).
    if (_disposedFlag) return;
    _disposedFlag = true;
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

  /// Single on-demand fetch (pull-to-refresh). Uses the repository's
  /// [Esp32TelemetryRepository.fetchOnce] so the result flows through the
  /// same [_onTelemetry] path as a regular poll — updating `_lastLocal`,
  /// clearing `_error`, adopting the device id, and emitting new state.
  /// A failed fetch preserves the last good snapshot; it never throws.
  Future<void> refreshNow() async {
    final repo = _repo;
    if (repo == null) return;
    final snap = await repo.fetchOnce();
    if (!mounted) return;
    if (snap != null) {
      _onTelemetry(snap);
    } else {
      // Keep the last-known reading (marked stale by its age) rather than
      // surfacing an error state over cached telemetry.
      state = AsyncValue.data(_lastLocal);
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

  bool _disposedFlag = false;

  @override
  void dispose() {
    // StateNotifierProvider may dispose the notifier itself in addition to
    // the ref.onDispose callback — guard against a double dispose.
    if (_disposedFlag) return;
    _disposedFlag = true;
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

/// Latest cloud (Supabase) device-state snapshot fetched on demand via
/// pull-to-refresh. The Realtime [deviceStateProvider] stream remains the
/// primary cloud source; this holds a manual REST snapshot used as a
/// fallback/comparison when the stream is quiet, errored, or stale.
final refreshedCloudDeviceStateProvider = StateProvider<DeviceState?>(
  (ref) => null,
);

/// Manual cloud-state refresh: one-shot `GET` of the device_state row via
/// [DeviceStateRepository.getCurrentState]. Never throws — offline/timeout
/// failures preserve the previously cached snapshot. When the Realtime
/// [deviceStateProvider] stream has errored, a successful fetch also
/// re-subscribes it via [WidgetRef.invalidate].
Future<void> refreshCloudDeviceState(WidgetRef ref) async {
  try {
    final fresh = await ref
        .read(deviceStateRepositoryProvider)
        .getCurrentState()
        .timeout(const Duration(seconds: 6));
    if (fresh == null) return;
    ref.read(refreshedCloudDeviceStateProvider.notifier).state = fresh;
    if (ref.read(deviceStateProvider).hasError) {
      ref.invalidate(deviceStateProvider);
    }
  } catch (_) {
    // Offline, timeout, or Supabase error — keep cached cloud state.
  }
}

/// Resolved dashboard state: fresh local telemetry wins; otherwise the latest
/// cloud (Supabase) snapshot — the fresher of the Realtime stream value and
/// the manually refreshed [refreshedCloudDeviceStateProvider] snapshot;
/// otherwise the last-known local reading marked stale by its age; otherwise
/// offline.
final dashboardStateProvider = Provider<DeviceState>((ref) {
  final localAsync = ref.watch(localTelemetryProvider);
  final cloudAsync = ref.watch(deviceStateProvider);
  final refreshedCloud = ref.watch(refreshedCloudDeviceStateProvider);

  final local = localAsync.valueOrNull;
  var cloud = cloudAsync.valueOrNull;
  if (refreshedCloud != null &&
      (cloud == null || refreshedCloud.updatedAt.isAfter(cloud.updatedAt))) {
    cloud = refreshedCloud;
  }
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

  /// Pull-to-refresh entry point: reconcile with the ESP32's stored schedule
  /// list over LAN. Unlike [syncToEsp32] (push-only, gated on LOCAL LIVE),
  /// this attempts a LAN scan when no client exists and pulls the device
  /// list whenever no local edits are pending — covering external schedule
  /// changes made on the board or another device.
  ///
  /// Safety rules:
  /// - pending local edits (`hasPendingSync`) are never overwritten — the
  ///   local list is pushed instead of pulling;
  /// - an empty device list never wipes local schedules (guards against a
  ///   rebooted/cleared ESP32 NVS);
  /// - every failure path preserves [state.schedules] and returns cleanly.
  Future<void> refreshFromEsp32() async {
    await _loaded;
    if (!mounted) return;
    if (_syncInFlight) return;

    final repo = _ref.read(feedScheduleRepositoryProvider);

    // Reload from disk when the in-memory list is empty so a pull reflects
    // persisted state rather than the constructor-time snapshot.
    if (state.schedules.isEmpty) {
      final list = await repo.load();
      final pending = await repo.hasPendingSync();
      if (!mounted) return;
      if (list.isNotEmpty || pending) {
        state = state.copyWith(
          schedules: list,
          syncStatus: pending
              ? FeedScheduleSyncStatus.pendingLanSync
              : state.syncStatus,
        );
      }
    }

    var client = _ref.read(esp32ClientProvider);
    if (client == null) {
      // No endpoint configured/reachable — run a bounded discovery scan and
      // re-check; scanNow() awaits any already-running scan.
      await _ref.read(deviceDiscoveryControllerProvider.notifier).scanNow();
      client = _ref.read(esp32ClientProvider);
    }
    if (client == null) {
      final pending = await repo.hasPendingSync();
      if (!mounted) return;
      state = state.copyWith(
        syncStatus: pending
            ? FeedScheduleSyncStatus.pendingLanSync
            : state.syncStatus,
        syncError: 'ESP32 not reachable on LAN',
      );
      return;
    }

    _syncInFlight = true;
    try {
      if (await repo.hasPendingSync()) {
        // Unsynced local edits win — push them rather than pulling over them.
        await _push(client);
        return;
      }

      state = state.copyWith(
        syncStatus: FeedScheduleSyncStatus.syncing,
        clearSyncError: true,
      );
      final result = await client.fetchSchedules();
      if (!mounted) return;
      if (result.schedules.isNotEmpty) {
        await repo.saveSyncedSchedules(result.schedules);
        if (!mounted) return;
        state = state.copyWith(
          schedules: result.schedules,
          syncStatus: FeedScheduleSyncStatus.synced,
          esp32TimeSynced: result.timeSynced,
          esp32CurrentTime: result.currentTime,
          clearSyncError: true,
        );
      } else {
        // Empty device list — keep local schedules (rebooted/cleared NVS
        // must not wipe the phone's copy) and just adopt clock context.
        state = state.copyWith(
          syncStatus: FeedScheduleSyncStatus.synced,
          esp32TimeSynced: result.timeSynced,
          esp32CurrentTime: result.currentTime,
          clearSyncError: true,
        );
      }
    } on Esp32Exception catch (e) {
      if (!mounted) return;
      final pending = await repo.hasPendingSync();
      if (!mounted) return;
      state = pending
          ? state.copyWith(
              syncStatus: FeedScheduleSyncStatus.pendingLanSync,
              syncError: e.message,
            )
          : state.copyWith(
              syncStatus: FeedScheduleSyncStatus.error,
              syncError: e.message,
            );
    } catch (e) {
      if (!mounted) return;
      final pending = await repo.hasPendingSync();
      if (!mounted) return;
      state = pending
          ? state.copyWith(
              syncStatus: FeedScheduleSyncStatus.pendingLanSync,
              syncError: '$e',
            )
          : state.copyWith(
              syncStatus: FeedScheduleSyncStatus.error,
              syncError: '$e',
            );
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

// ============================================================================
// DEVICE PAIRING (physical trigger -> LAN pair -> cloud account binding)
// ============================================================================

/// Pairing flow stages surfaced to the UI.
enum DevicePairingStatus {
  idle,
  scanning,
  selectingDevice,
  pairingLocal,
  bindingCloud,
  success,
  error,
}

class DevicePairingState {
  final DevicePairingStatus status;

  /// Controllers discovered with an open pairing window (selectingDevice).
  final List<VerifiedEndpoint> candidates;
  final String? error;
  final String? pairedDeviceName;

  const DevicePairingState({
    this.status = DevicePairingStatus.idle,
    this.candidates = const [],
    this.error,
    this.pairedDeviceName,
  });

  DevicePairingState copyWith({
    DevicePairingStatus? status,
    List<VerifiedEndpoint>? candidates,
    String? error,
    bool clearError = false,
    String? pairedDeviceName,
  }) {
    return DevicePairingState(
      status: status ?? this.status,
      candidates: candidates ?? this.candidates,
      error: clearError ? null : (error ?? this.error),
      pairedDeviceName: pairedDeviceName ?? this.pairedDeviceName,
    );
  }
}

/// Orchestrates zero-trust pairing:
///   1. scan LAN for ESP32s with `pairing_open == true`
///   2. POST /v1/pair  -> fresh 32-hex local token + device_id
///   3. claim_paired_device RPC -> bind devices.id to auth.uid()
///   4. persist identity/endpoint/token via savePairedDevice and resume
///      telemetry + bound discovery.
class DevicePairingController extends StateNotifier<DevicePairingState> {
  DevicePairingController(this._ref, {this._discoveryService})
    : super(const DevicePairingState());

  final Ref _ref;
  final DeviceDiscoveryService? _discoveryService;
  bool _disposed = false;

  bool get isBusy =>
      state.status == DevicePairingStatus.scanning ||
      state.status == DevicePairingStatus.pairingLocal ||
      state.status == DevicePairingStatus.bindingCloud;

  /// Step 1: scan the LAN for controllers whose pairing window is open.
  Future<void> scan() async {
    if (isBusy) return;
    state = state.copyWith(
      status: DevicePairingStatus.scanning,
      clearError: true,
    );
    try {
      final service = _discoveryService ?? DeviceDiscoveryService();
      final found = await service.discoverPairableDevices();
      if (_disposed) return;
      if (found.isEmpty) {
        state = state.copyWith(
          status: DevicePairingStatus.selectingDevice,
          candidates: const [],
          error:
              'No controller found. Press the Pair button on the ESP32 so '
              'the blue LED blinks rapidly, and make sure your phone is on '
              'the same 2.4 GHz Wi-Fi.',
        );
      } else {
        state = state.copyWith(
          status: DevicePairingStatus.selectingDevice,
          candidates: found,
          clearError: true,
        );
      }
    } catch (e) {
      if (!_disposed) {
        state = state.copyWith(
          status: DevicePairingStatus.error,
          error: _friendlyError(e),
        );
      }
    }
  }

  /// Steps 2-4 for one discovered controller. On success the app is paired:
  /// pairedDeviceIdProvider goes live, telemetry resumes, and the dashboard
  /// gate clears.
  Future<void> pairWith(VerifiedEndpoint endpoint) async {
    if (_disposed || isBusy) return;
    state = state.copyWith(status: DevicePairingStatus.pairingLocal);
    try {
      // Step 2: local pairing — rotates the device token, returns device_id.
      final client = Esp32Client(host: endpoint.host, port: endpoint.port);
      final pair = await client.pairDevice();
      if (_disposed) return;

      // Step 3: proof-of-proximity account binding.
      state = state.copyWith(status: DevicePairingStatus.bindingCloud);
      final repo = _ref.read(supabaseDeviceRepositoryProvider);
      if (repo == null) {
        throw StateError('Supabase is not configured — cannot bind account');
      }
      final owned = await repo.claimPairedDevice(
        deviceId: pair.deviceId,
        localApiToken: pair.token,
        lastLocalIp: endpoint.host,
        lastLocalPort: endpoint.port,
      );
      if (owned == null) {
        throw StateError(
          'Account binding failed — this controller may be bound to '
          'another account',
        );
      }

      // Step 4: persist identity + endpoint + token; publishes deviceId.
      await _ref
          .read(esp32SettingsProvider.notifier)
          .savePairedDevice(
            deviceId: pair.deviceId,
            deviceName: owned.name.isNotEmpty
                ? owned.name
                : 'CoopControl ESP32',
            token: pair.token,
            host: endpoint.host,
            port: endpoint.port,
          );

      // Resume local telemetry and refresh bound discovery immediately.
      _ref.read(localTelemetryProvider.notifier).setActive(true);
      unawaited(
        _ref.read(deviceDiscoveryControllerProvider.notifier).scanNow(),
      );

      if (!_disposed) {
        state = state.copyWith(
          status: DevicePairingStatus.success,
          pairedDeviceName: owned.name,
          clearError: true,
        );
      }
    } catch (e) {
      if (!_disposed) {
        state = state.copyWith(
          status: DevicePairingStatus.error,
          error: _friendlyError(e),
        );
      }
    }
  }

  /// Return to idle (e.g. after the success sheet is dismissed).
  void reset() {
    if (_disposed) return;
    state = const DevicePairingState();
  }

  static String _friendlyError(Object e) {
    if (e is Esp32ClientException && e.statusCode == 403) {
      return 'Pairing window closed — press the Pair button on the ESP32 '
          'again and retry within 30 seconds';
    }
    final msg = e.toString().replaceFirst('Esp32Exception: ', '');
    if (msg.contains('Pairing window closed')) return msg;
    return msg;
  }

  bool _disposedFlag = false;

  @override
  void dispose() {
    if (_disposedFlag) return;
    _disposedFlag = true;
    _disposed = true;
    super.dispose();
  }
}

final devicePairingControllerProvider =
    StateNotifierProvider<DevicePairingController, DevicePairingState>((ref) {
      final controller = DevicePairingController(ref);
      ref.onDispose(controller.dispose);
      return controller;
    });
