import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../constants/app_constants.dart';

/// User-configurable ESP32 local endpoint. Persisted via shared_preferences;
/// falls back to --dart-define ESP32_HOST / ESP32_PORT, then the last verified
/// bench address. The IP is DHCP — users must update it if the router changes it.
class Esp32Settings {
  final String host;
  final int port;
  final String token;

  const Esp32Settings({
    required this.host,
    this.port = 80,
    this.token = '',
  });

  /// Default bench address (verified working); overridable via dart-define.
  static const String _defaultHost = '10.72.70.120';

  static const _hostKey = 'esp32_host';
  static const _portKey = 'esp32_port';
  static const _tokenKey = 'esp32_token';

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

  Future<Esp32Settings> save({String? host, int? port, String? token}) async {
    final prefs = await SharedPreferences.getInstance();
    final newHost = (host ?? this.host).trim();
    final newPort = port ?? this.port;
    final newToken = token ?? this.token;
    await prefs.setString(_hostKey, newHost);
    await prefs.setInt(_portKey, newPort);
    await prefs.setString(_tokenKey, newToken);
    return Esp32Settings(host: newHost, port: newPort, token: newToken);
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
    return Esp32Settings(
      host: isValidHost(host) ? host : configuredDefaultHost,
      port: (port >= 1 && port <= 65535) ? port : configuredDefaultPort,
      token: token,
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
    ).save();
  }
}

final esp32SettingsProvider =
    StateNotifierProvider<Esp32SettingsController, Esp32Settings?>(
      (ref) => Esp32SettingsController(),
    );
