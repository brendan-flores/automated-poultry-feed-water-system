import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart'
    hide SupabaseClient;

import '../../core/networking/device_discovery_service.dart';
import '../../core/networking/esp32_client.dart';
import '../../core/networking/esp32_settings.dart';
import '../../core/supabase/supabase_client.dart';
import '../../data/models/device_state.dart';
import '../../data/repositories/device_state_repository.dart';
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
final supabaseDeviceRepositoryProvider =
    Provider<SupabaseDeviceRepository?>((ref) {
      final supabase = SupabaseClient.client;
      final deviceId = SupabaseClient.deviceId;
      if (supabase == null || deviceId == null || deviceId.isEmpty) {
        return null;
      }
      return SupabaseDeviceRepository(
        client: supabase.client,
        deviceId: deviceId,
      );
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
  DeviceDiscoveryController(this._ref)
    : super(const DeviceDiscoveryState()) {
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
