import 'dart:async';

import '../../data/models/device_state.dart';
import '../../core/networking/esp32_client.dart';

/// Polls the ESP32 /telemetry endpoint ~once per second while active.
/// Emits a new DeviceState on every successful fetch; failures are surfaced
/// via [lastError] and callers fall back to cloud/offline — the last good
/// reading is preserved (and marked stale) by the provider layer.
class Esp32TelemetryRepository {
  static const Duration pollInterval = Duration(seconds: 1);
  static const Duration healthCheckInterval = Duration(seconds: 30);
  // 2 consecutive failures (~2-3 s at 1 s poll + 1.5 s timeout) trigger
  // onUnavailable so a DHCP IP change triggers re-discovery quickly.
  static const int maxConsecutiveFailures = 2;

  final Esp32Client client;
  final String expectedDeviceId;

  Timer? _pollTimer;
  Timer? _healthTimer;
  int _consecutiveFailures = 0;
  String? _lastError;
  bool _stopped = true;

  /// Called with each successful local snapshot.
  void Function(DeviceState state)? onTelemetry;

  /// Called when the device becomes unreachable after having been reachable
  /// (i.e. transition to offline — lets the provider fall back to cloud).
  void Function(String error)? onUnavailable;

  /// Called on the first successful contact after a failure streak.
  void Function()? onRecovered;

  Esp32TelemetryRepository({required this.client, this.expectedDeviceId = ''});

  bool get isRunning => !_stopped;
  int get consecutiveFailures => _consecutiveFailures;
  String? get lastError => _lastError;

  /// Start polling. Safe to call when already running.
  void start() {
    if (!_stopped) return;
    _stopped = false;
    _consecutiveFailures = 0;
    _poll(); // immediate first fetch
    _pollTimer = Timer.periodic(pollInterval, (_) => _poll());
    _healthTimer = Timer.periodic(healthCheckInterval, (_) => _healthCheck());
  }

  /// Stop all timers. Idempotent.
  void stop() {
    _stopped = true;
    _pollTimer?.cancel();
    _healthTimer?.cancel();
    _pollTimer = null;
    _healthTimer = null;
  }

  /// Single fetch (also used by tests/manual refresh).
  Future<DeviceState?> fetchOnce() async {
    try {
      final t = await client.getTelemetry();
      _recordSuccess();
      return DeviceState.fromEsp32Telemetry(
        t,
        client.host,
        port: client.port,
        receivedAt: DateTime.now(),
      );
    } catch (e) {
      _recordFailure(e.toString());
      return null;
    }
  }

  Future<void> _poll() async {
    if (_stopped) return;
    try {
      final t = await client.getTelemetry();
      _recordSuccess();
      onTelemetry?.call(
        DeviceState.fromEsp32Telemetry(
          t,
          client.host,
          port: client.port,
          receivedAt: DateTime.now(),
        ),
      );
    } catch (e) {
      _recordFailure(e.toString());
    }
  }

  Future<void> _healthCheck() async {
    if (_stopped) return;
    try {
      await client.getHealth();
    } catch (_) {
      // /health failures are informational only — /telemetry polling already
      // drives availability. Keep this quiet to avoid log spam.
    }
  }

  void _recordSuccess() {
    final wasFailing = _consecutiveFailures >= maxConsecutiveFailures;
    _consecutiveFailures = 0;
    _lastError = null;
    if (wasFailing) onRecovered?.call();
  }

  void _recordFailure(String error) {
    _consecutiveFailures++;
    _lastError = error;
    if (_consecutiveFailures == maxConsecutiveFailures) {
      onUnavailable?.call(error);
    }
  }
}
