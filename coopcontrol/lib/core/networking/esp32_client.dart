import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import '../../data/models/esp32_telemetry.dart';

/// Errors raised by [Esp32Client].
class Esp32Exception implements Exception {
  final String message;
  const Esp32Exception(this.message);
  @override
  String toString() => 'Esp32Exception: $message';
}

/// Minimal health snapshot from GET /health.
class Esp32Health {
  final String deviceId;
  final String firmware;
  final int uptimeS;
  final bool wifiConnected;
  final int rssi;

  const Esp32Health({
    required this.deviceId,
    required this.firmware,
    required this.uptimeS,
    required this.wifiConnected,
    required this.rssi,
  });
}

/// Thin HTTP client for the ESP32 local server (GET /health, GET /telemetry).
/// Stateless — the polling repository owns timing/lifecycle.
class Esp32Client {
  final String host; // e.g. "10.72.70.120" or "esp32.local"
  final int port;
  final Duration timeout;

  /// Optional expected device_id. When set, responses whose device_id does not
  /// match are rejected so a stale DHCP address can't silently show another
  /// device's data. Mutable so the monitor can adopt the id learned from the
  /// first successful response when no Supabase device id is configured.
  String? expectedDeviceId;

  Esp32Client({
    required this.host,
    this.port = 80,
    this.timeout = const Duration(seconds: 3),
    this.expectedDeviceId,
  });

  Uri _uri(String path) =>
      Uri(scheme: 'http', host: host, port: port, path: path);

  /// GET /health — connectivity + identity check.
  Future<Esp32Health> getHealth() async {
    final res = await http
        .get(_uri('/health'))
        .timeout(timeout)
        .onError((e, _) => throw Esp32Exception('health request failed: $e'));

    if (res.statusCode != 200) {
      throw Esp32Exception('health HTTP ${res.statusCode}');
    }
    final json = _decode(res.body);
    _verifyDevice(json['device_id'] as String?);
    return Esp32Health(
      deviceId: json['device_id'] as String? ?? '',
      firmware: json['firmware'] as String? ?? '',
      uptimeS: (json['uptime_s'] as num?)?.toInt() ?? 0,
      wifiConnected: json['wifi'] == 'connected',
      rssi: (json['rssi'] as num?)?.toInt() ?? 0,
    );
  }

  /// GET /telemetry — full hardware snapshot.
  Future<Esp32Telemetry> getTelemetry() async {
    final res = await http
        .get(_uri('/telemetry'))
        .timeout(timeout)
        .onError(
          (e, _) => throw Esp32Exception('telemetry request failed: $e'),
        );

    if (res.statusCode != 200) {
      throw Esp32Exception('telemetry HTTP ${res.statusCode}');
    }
    final json = _decode(res.body);
    _verifyDevice(json['device_id'] as String?);
    return Esp32Telemetry.fromJson(json);
  }

  Map<String, dynamic> _decode(String body) {
    try {
      final decoded = jsonDecode(body);
      if (decoded is Map<String, dynamic>) return decoded;
      throw const FormatException('not a JSON object');
    } on FormatException catch (e) {
      throw Esp32Exception('malformed JSON: ${e.message}');
    }
  }

  void _verifyDevice(String? deviceId) {
    final expected = expectedDeviceId;
    if (expected != null &&
        expected.isNotEmpty &&
        deviceId != null &&
        deviceId.isNotEmpty &&
        deviceId != expected) {
      throw Esp32Exception(
        'unexpected device_id "$deviceId" (expected "$expected")',
      );
    }
  }
}
