import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../constants/app_constants.dart';

/// User-configurable ESP32 local endpoint. Persisted via shared_preferences;
/// falls back to --dart-define ESP32_HOST / ESP32_PORT, then the last verified
/// bench address. When [autoDiscovery] is enabled the host/port are maintained
/// automatically by LAN discovery (UDP broadcast + mDNS + /health verify)
/// instead of manual entry.
class Esp32Settings {
  final String host;
  final int port;
  final String token;
  final bool autoDiscovery;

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
    this.cloudFallbackHost,
    this.cloudFallbackPort = 80,
  });

  /// Default bench address (verified working); overridable via dart-define.
  static const String _defaultHost = '10.72.70.120';

  static const _hostKey = 'esp32_host';
  static const _portKey = 'esp32_port';
  static const _tokenKey = 'esp32_token';
  static const _autoDiscoveryKey = 'esp32_auto_discovery';
  static const _cloudFallbackHostKey = 'esp32_cloud_fallback_host';
  static const _cloudFallbackPortKey = 'esp32_cloud_fallback_port';

  static String get configuredDefaultHost =>
      const String.fromEnvironment('ESP32_HOST', defaultValue: _defaultHost);

  static int get configuredDefaultPort =>
      const int.fromEnvironment('ESP32_PORT', defaultValue: 80);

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

  Future<Esp32Settings> save({
    String? host,
    int? port,
    String? token,
    bool? autoDiscovery,
    String? cloudFallbackHost,
    int? cloudFallbackPort,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    final newHost = (host ?? this.host).trim();
    final newPort = port ?? this.port;
    final newToken = token ?? this.token;
    final newAutoDiscovery = autoDiscovery ?? this.autoDiscovery;
    final newCloudFallbackHost = cloudFallbackHost ?? this.cloudFallbackHost;
    final newCloudFallbackPort =
        cloudFallbackPort ?? this.cloudFallbackPort;
    await prefs.setString(_hostKey, newHost);
    await prefs.setInt(_portKey, newPort);
    await prefs.setString(_tokenKey, newToken);
    await prefs.setBool(_autoDiscoveryKey, newAutoDiscovery);
    if (newCloudFallbackHost != null) {
      await prefs.setString(_cloudFallbackHostKey, newCloudFallbackHost);
    }
    await prefs.setInt(_cloudFallbackPortKey, newCloudFallbackPort);
    return Esp32Settings(
      host: newHost,
      port: newPort,
      token: newToken,
      autoDiscovery: newAutoDiscovery,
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
  /// token or the autoDiscovery flag. Used when LAN discovery verifies a
  /// new ESP32 address after a DHCP change.
  Future<Esp32Settings> saveDiscovered({
    required String host,
    required int port,
  }) {
    return save(host: host, port: port);
  }

  /// Toggle automatic LAN discovery on/off.
  Future<Esp32Settings> setAutoDiscovery(bool enabled) {
    return save(autoDiscovery: enabled);
  }

  static Future<Esp32Settings> load() async {
    final prefs = await SharedPreferences.getInstance();
    final host = prefs.getString(_hostKey) ?? configuredDefaultHost;
    final port = prefs.getInt(_portKey) ?? configuredDefaultPort;
    final token =
        prefs.getString(_tokenKey) ??
        const String.fromEnvironment(
          AppConstants.localApiTokenKey,
          defaultValue: '',
        );
    final cloudFallbackHost = prefs.getString(_cloudFallbackHostKey);
    final cloudFallbackPort = prefs.getInt(_cloudFallbackPortKey) ?? 80;
    return Esp32Settings(
      host: isValidHost(host) ? host : configuredDefaultHost,
      port: (port >= 1 && port <= 65535) ? port : configuredDefaultPort,
      token: token,
      autoDiscovery: prefs.getBool(_autoDiscoveryKey) ?? true,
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
            const Esp32Settings(host: Esp32Settings._defaultHost))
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
