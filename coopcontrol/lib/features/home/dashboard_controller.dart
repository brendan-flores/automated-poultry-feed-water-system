import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/networking/esp32_client.dart';
import '../../core/networking/esp32_settings.dart';
import '../../core/supabase/supabase_client.dart';
import '../../data/models/device_state.dart';
import '../../data/repositories/device_state_repository.dart';
import '../../data/repositories/esp32_telemetry_repository.dart';
import '../../data/repositories/mock/mock_device_state_repository.dart';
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
