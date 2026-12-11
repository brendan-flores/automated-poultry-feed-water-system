import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../supabase/supabase_client.dart';

/// User-configurable ESP32 local endpoint. Persisted via shared_preferences;
/// falls back to --dart-define ESP32_HOST / ESP32_PORT. When [autoDiscovery]
/// is enabled the host/port are maintained automatically by LAN discovery
/// (UDP broadcast + /health verify) instead of manual entry.
///
/// Pairing state ([pairedDeviceId] / [pairedDeviceName]) identifies the
/// controller bound to the signed-in Supabase account; it is populated by
/// physical pairing (POST /v1/pair + claim_paired_device) or restored from
/// SharedPreferences on cold start.
class Esp32Settings {
  final String host;
  final int port;
  final String token;
  final bool autoDiscovery;

  /// devices.id of the controller bound to the current account ('' = unpaired).
  final String pairedDeviceId;

  /// Display name of the bound controller ('' when unpaired).
  final String pairedDeviceName;

  /// Last LAN endpoint the ESP32 reported to Supabase (`devices.last_local_ip`
  /// / `last_local_port`). Used as a tertiary discovery candidate when UDP
  /// and mDNS both fail (e.g. multicast-blocked hotspot).
  final String? cloudFallbackHost;
  final int cloudFallbackPort;

  const Esp32Settings({
    required this.host,
    this.port = 80,
    this.token = '',
    this.autoDiscovery = true,
    this.pairedDeviceId = '',
    this.pairedDeviceName = '',
    this.cloudFallbackHost,
    this.cloudFallbackPort = 80,
  });

  /// Default host: only an explicit ESP32_HOST --dart-define supplies a
  /// fallback; unpaired installs start with no endpoint at all.
  static String get configuredDefaultHost =>
      const String.fromEnvironment('ESP32_HOST', defaultValue: '');

  static int get configuredDefaultPort =>
      const int.fromEnvironment('ESP32_PORT', defaultValue: 80);

  static const _hostKey = 'esp32_host';
  static const _portKey = 'esp32_port';
  static const _tokenKey = 'esp32_token';
  static const _autoDiscoveryKey = 'esp32_auto_discovery';
  static const _pairedDeviceIdKey = 'esp32_paired_device_id';
  static const _pairedDeviceNameKey = 'esp32_paired_device_name';
  static const _cloudFallbackHostKey = 'esp32_cloud_fallback_host';
  static const _cloudFallbackPortKey = 'esp32_cloud_fallback_port';

  /// Basic host validation: hostname or dotted IPv4. Rejects empty input and
  /// obvious junk without silently substituting another address.
  static bool isValidHost(String host) {
    final h = host.trim();
    if (h.isEmpty || h.length > 253) return false;
    if (h.contains(' ')) return false;
    // Dotted IPv4 quick check
    final ipv4 = RegExp(r'^(\d{1,3}\.){3}\d{1,3}$');
    if (ipv4.hasMatch(h)) {
      return h.split('.').every((o) => int.parse(o) <= 255);
    }
    // Otherwise accept a plausible hostname (labels of letters/digits/hyphen)
    return RegExp(
      r'^[A-Za-z0-9]([A-Za-z0-9\-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9\-]*[A-Za-z0-9])?)*$',
    ).hasMatch(h);
  }

  String get baseUrl => 'http://$host:$port';

  bool get isPaired => pairedDeviceId.isNotEmpty;

  Future<Esp32Settings> save({
    String? host,
    int? port,
    String? token,
    bool? autoDiscovery,
    String? pairedDeviceId,
    String? pairedDeviceName,
    String? cloudFallbackHost,
    int? cloudFallbackPort,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    final newHost = (host ?? this.host).trim();
    final newPort = port ?? this.port;
    final newToken = token ?? this.token;
    final newAutoDiscovery = autoDiscovery ?? this.autoDiscovery;
    final newPairedDeviceId = pairedDeviceId ?? this.pairedDeviceId;
    final newPairedDeviceName = pairedDeviceName ?? this.pairedDeviceName;
    final newCloudFallbackHost = cloudFallbackHost ?? this.cloudFallbackHost;
    final newCloudFallbackPort =
        cloudFallbackPort ?? this.cloudFallbackPort;
    await prefs.setString(_hostKey, newHost);
    await prefs.setInt(_portKey, newPort);
    await prefs.setString(_tokenKey, newToken);
    await prefs.setBool(_autoDiscoveryKey, newAutoDiscovery);
    await prefs.setString(_pairedDeviceIdKey, newPairedDeviceId);
    await prefs.setString(_pairedDeviceNameKey, newPairedDeviceName);
    if (newCloudFallbackHost != null) {
      await prefs.setString(_cloudFallbackHostKey, newCloudFallbackHost);
    }
    await prefs.setInt(_cloudFallbackPortKey, newCloudFallbackPort);
    return Esp32Settings(
      host: newHost,
      port: newPort,
      token: newToken,
      autoDiscovery: newAutoDiscovery,
      pairedDeviceId: newPairedDeviceId,
      pairedDeviceName: newPairedDeviceName,
      cloudFallbackHost: newCloudFallbackHost,
      cloudFallbackPort: newCloudFallbackPort,
    );
  }

  /// Apply credentials synced from the Supabase `devices` row: the local API
  /// token and the last-known LAN endpoint used as a discovery fallback.
  /// Invalid/empty values are ignored so a partial row never clobbers config.
  Future<Esp32Settings> saveSyncedCredentials({
    String? token,
    String? cloudHost,
    int? cloudPort,
  }) {
    return save(
      token: (token == null || token.isEmpty) ? this.token : token,
      cloudFallbackHost:
          (cloudHost != null && isValidHost(cloudHost))
          ? cloudHost.trim()
          : cloudFallbackHost,
      cloudFallbackPort:
          (cloudPort != null && cloudPort >= 1 && cloudPort <= 65535)
          ? cloudPort
          : cloudFallbackPort,
    );
  }

  /// Persist an auto-discovered endpoint (host/port) without touching the
  /// token, pairing identity, or the autoDiscovery flag. Used when LAN
  /// discovery verifies a new ESP32 address after a DHCP change.
  Future<Esp32Settings> saveDiscovered({
    required String host,
    required int port,
  }) {
    return save(host: host, port: port);
  }

  /// Persist a freshly paired controller: device identity, LAN endpoint,
  /// pairing token, and cloud fallback in one shot. Enables auto-discovery
  /// and publishes the device id to [SupabaseClient] so all cloud providers
  /// (device_state stream, commands, schedules) target the bound device.
  Future<Esp32Settings> savePairedDevice({
    required String deviceId,
    String deviceName = 'CoopControl ESP32',
    required String token,
    required String host,
    int port = 80,
  }) async {
    final newHost = host.trim();
    final result = await save(
      host: newHost,
      port: port,
      token: token,
      autoDiscovery: true,
      pairedDeviceId: deviceId,
      pairedDeviceName: deviceName,
      cloudFallbackHost: newHost,
      cloudFallbackPort: port,
    );
    SupabaseClient.setDeviceId(deviceId);
    return result;
  }

  /// Clear all pairing state: device identity, endpoint, token, and cloud
  /// fallback. The app returns to the unpaired gate.
  Future<Esp32Settings> clearPairing() async {
    final result = await save(
      host: '',
      port: 80,
      token: '',
      autoDiscovery: true,
      pairedDeviceId: '',
      pairedDeviceName: '',
      cloudFallbackPort: 80,
    );
    // save() can't express "clear cloudFallbackHost" (null means "keep"),
    // so remove the persisted key after writing the reset fields.
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_cloudFallbackHostKey);
    SupabaseClient.setDeviceId(null);
    return Esp32Settings(
      host: result.host,
      port: result.port,
      token: result.token,
      autoDiscovery: result.autoDiscovery,
      pairedDeviceId: '',
      pairedDeviceName: '',
      cloudFallbackHost: null,
      cloudFallbackPort: result.cloudFallbackPort,
    );
  }

  /// Toggle automatic LAN discovery on/off.
  Future<Esp32Settings> setAutoDiscovery(bool enabled) {
    return save(autoDiscovery: enabled);
  }

  static Future<Esp32Settings> load() async {
    final prefs = await SharedPreferences.getInstance();
    final host = prefs.getString(_hostKey) ?? configuredDefaultHost;
    final port = prefs.getInt(_portKey) ?? configuredDefaultPort;
    final token = prefs.getString(_tokenKey) ?? '';
    final pairedDeviceId = prefs.getString(_pairedDeviceIdKey) ?? '';
    final pairedDeviceName = prefs.getString(_pairedDeviceNameKey) ?? '';
    final cloudFallbackHost = prefs.getString(_cloudFallbackHostKey);
    final cloudFallbackPort = prefs.getInt(_cloudFallbackPortKey) ?? 80;
    // Restore the runtime device binding from the offline cache so cloud
    // providers work before the first fetchOwnedDevice() round-trip.
    SupabaseClient.setDeviceId(pairedDeviceId.isEmpty ? null : pairedDeviceId);
    return Esp32Settings(
      host: (host.isNotEmpty && isValidHost(host)) ? host : configuredDefaultHost,
      port: (port >= 1 && port <= 65535) ? port : configuredDefaultPort,
      token: token,
      autoDiscovery: prefs.getBool(_autoDiscoveryKey) ?? true,
      pairedDeviceId: pairedDeviceId,
      pairedDeviceName: pairedDeviceName,
      cloudFallbackHost:
          (cloudFallbackHost != null && isValidHost(cloudFallbackHost))
          ? cloudFallbackHost
          : null,
      cloudFallbackPort:
          (cloudFallbackPort >= 1 && cloudFallbackPort <= 65535)
          ? cloudFallbackPort
          : 80,
    );
  }
}

/// Holds the current ESP32 endpoint; loaded asynchronously at startup.
class Esp32SettingsController extends StateNotifier<Esp32Settings?> {
  Esp32SettingsController() : super(null) {
    _load();
  }

  Future<void> _load() async {
    state = await Esp32Settings.load();
  }

  Future<void> update({
    required String host,
    required int port,
    String? token,
    bool? autoDiscovery,
  }) async {
    if (!Esp32Settings.isValidHost(host)) {
      throw ArgumentError('Invalid ESP32 host: $host');
    }
    if (port < 1 || port > 65535) {
      throw ArgumentError('Invalid port: $port');
    }
    state = await Esp32Settings(
      host: host.trim(),
      port: port,
      token: token ?? state?.token ?? '',
      autoDiscovery: autoDiscovery ?? state?.autoDiscovery ?? true,
      pairedDeviceId: state?.pairedDeviceId ?? '',
      pairedDeviceName: state?.pairedDeviceName ?? '',
      cloudFallbackHost: state?.cloudFallbackHost,
      cloudFallbackPort: state?.cloudFallbackPort ?? 80,
    ).save();
  }

  /// Apply credentials synced from Supabase (local_api_token + last known
  /// LAN endpoint). Safe to call repeatedly — invalid values are ignored.
  Future<void> applySyncedCredentials({
    String? token,
    String? cloudHost,
    int? cloudPort,
  }) async {
    final current = state;
    if (current == null) return;
    state = await current.saveSyncedCredentials(
      token: token,
      cloudHost: cloudHost,
      cloudPort: cloudPort,
    );
  }

  /// Persist a freshly paired controller (see [Esp32Settings.savePairedDevice]).
  Future<void> savePairedDevice({
    required String deviceId,
    String deviceName = 'CoopControl ESP32',
    required String token,
    required String host,
    int port = 80,
  }) async {
    final current = state ?? const Esp32Settings(host: '');
    state = await current.savePairedDevice(
      deviceId: deviceId,
      deviceName: deviceName,
      token: token,
      host: host,
      port: port,
    );
  }

  /// Clear pairing state (see [Esp32Settings.clearPairing]).
  Future<void> clearPairing() async {
    final current = state ?? const Esp32Settings(host: '');
    state = await current.clearPairing();
  }

  /// Persist an auto-discovered host/port. Rebuilds esp32ClientProvider so
  /// the telemetry repository reconnects without user input.
  Future<void> updateDiscoveredEndpoint(String host, int port) async {
    if (!Esp32Settings.isValidHost(host)) return;
    if (port < 1 || port > 65535) return;
    final current = state;
    if (current != null &&
        current.host == host.trim() &&
        current.port == port) {
      return;
    }
    state = await (current ??
            const Esp32Settings(host: ''))
        .saveDiscovered(host: host, port: port);
  }

  /// Toggle automatic LAN discovery and persist the flag.
  Future<void> setAutoDiscovery(bool enabled) async {
    final current = state;
    if (current == null) return;
    state = await current.setAutoDiscovery(enabled);
  }
}

final esp32SettingsProvider =
    StateNotifierProvider<Esp32SettingsController, Esp32Settings?>(
      (ref) => Esp32SettingsController(),
    );
