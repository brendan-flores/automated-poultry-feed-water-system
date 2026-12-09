import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import '../../data/models/device_command.dart';
import '../../data/models/esp32_telemetry.dart';
import '../../data/models/feed_schedule.dart';

/// Errors raised by [Esp32Client].
class Esp32Exception implements Exception {
  final String message;
  const Esp32Exception(this.message);
  @override
  String toString() => 'Esp32Exception: $message';
}

/// Exception raised when the ESP32 returns an HTTP client/server error.
class Esp32ClientException extends Esp32Exception {
  final int statusCode;
  final String? serverError;

  const Esp32ClientException({
    required this.statusCode,
    this.serverError,
    String? message,
  }) : super(message ?? 'HTTP $statusCode');

  @override
  String toString() => 'Esp32ClientException: $message';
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

/// Result of GET/PUT /v1/schedules: the ESP32's clock context plus its
/// stored schedule list.
class Esp32SchedulesResult {
  final bool timeSynced;
  final String currentTime; // "HH:MM:SS" while synced, "" otherwise
  final int weekday; // 0=Sun..6=Sat, -1 while unsynced
  final List<FeedSchedule> schedules;

  const Esp32SchedulesResult({
    required this.timeSynced,
    required this.currentTime,
    required this.weekday,
    required this.schedules,
  });
}

/// Thin HTTP client for the ESP32 local server (GET /health, GET /telemetry).
/// Stateless — the polling repository owns timing/lifecycle.
class Esp32Client {
  final String host; // e.g. "10.72.70.120" or "coopcontrol.local"
  final int port;
  final Duration timeout;
  final String token;

  /// Optional expected device_id. When set, responses whose device_id does not
  /// match are rejected so a stale DHCP address can't silently show another
  /// device's data. Mutable so the monitor can adopt the id learned from the
  /// first successful response when no Supabase device id is configured.
  String? expectedDeviceId;

  Esp32Client({
    required this.host,
    this.port = 80,
    this.timeout = const Duration(milliseconds: 1500),
    this.token = '',
    this.expectedDeviceId,
  });

  Uri _uri(String path, [Map<String, String>? query]) => Uri(
    scheme: 'http',
    host: host,
    port: port,
    path: path,
    queryParameters: query,
  );

  Map<String, String> get _authHeaders =>
      token.isEmpty ? const {} : {'X-Device-Token': token};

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
        .get(_uri('/telemetry'), headers: _authHeaders)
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

  /// GET /v1/schedules — unauthenticated read of the ESP32's stored
  /// schedules plus its NTP clock context.
  Future<Esp32SchedulesResult> fetchSchedules() async {
    final res = await http
        .get(_uri('/v1/schedules'))
        .timeout(timeout)
        .onError(
          (e, _) => throw Esp32Exception('schedules request failed: $e'),
        );

    if (res.statusCode != 200) {
      throw Esp32Exception('schedules HTTP ${res.statusCode}');
    }
    final json = _decode(res.body);
    _verifyDevice(json['device_id'] as String?);
    return _parseSchedulesResult(json);
  }

  /// PUT /v1/schedules — replace the ESP32's schedule list. Requires the
  /// X-Device-Token header; the firmware validates every entry and persists
  /// to NVS, so schedules fire autonomously without the phone.
  Future<Esp32SchedulesResult> pushSchedules(
    List<FeedSchedule> schedules,
  ) async {
    if (schedules.length > FeedSchedule.maxCount) {
      throw Esp32Exception(
        'too many schedules (${schedules.length} > ${FeedSchedule.maxCount})',
      );
    }
    final body = jsonEncode({
      'schedules': schedules.map((s) => s.toJson()).toList(),
    });
    http.Response res;
    try {
      res = await http
          .put(
            _uri('/v1/schedules'),
            headers: {
              'Content-Type': 'application/json',
              ..._authHeaders,
            },
            body: body,
          )
          .timeout(const Duration(seconds: 4));
    } on TimeoutException {
      throw const Esp32Exception('schedules push timed out');
    } on SocketException catch (e) {
      throw Esp32Exception('schedules push failed: $e');
    } on http.ClientException catch (e) {
      throw Esp32Exception('schedules push failed: $e');
    }

    if (res.statusCode == 401) {
      throw const Esp32Exception('Invalid or missing local device token');
    }
    if (res.statusCode != 200) {
      Map<String, dynamic>? json;
      try {
        final decoded = jsonDecode(res.body);
        if (decoded is Map<String, dynamic>) json = decoded;
      } catch (_) {}
      final serverError = json?['error'] as String?;
      throw Esp32ClientException(
        statusCode: res.statusCode,
        serverError: serverError,
        message: 'ESP32 schedules HTTP ${res.statusCode}'
            '${serverError != null ? ': $serverError' : ''}',
      );
    }
    final json = _decode(res.body);
    _verifyDevice(json['device_id'] as String?);
    return _parseSchedulesResult(json);
  }

  Esp32SchedulesResult _parseSchedulesResult(Map<String, dynamic> json) {
    final raw = json['schedules'];
    final schedules = <FeedSchedule>[];
    if (raw is List) {
      for (final entry in raw) {
        if (entry is Map<String, dynamic>) {
          try {
            schedules.add(FeedSchedule.fromJson(entry));
          } catch (_) {
            // Skip malformed entries rather than failing the whole sync.
          }
        }
      }
    }
    return Esp32SchedulesResult(
      timeSynced: json['time_synced'] as bool? ?? false,
      currentTime: json['current_time'] as String? ?? '',
      weekday: (json['weekday'] as num?)?.toInt() ?? -1,
      schedules: schedules,
    );
  }

  Future<DeviceCommand> postCommand({
    required String id,
    required CommandType type,
  }) async {
    final body = jsonEncode({'id': id, 'type': type.value});
    http.Response res;
    try {
      res = await http
          .post(
            _uri('/v1/commands'),
            headers: {
              'Content-Type': 'application/json',
              ..._authHeaders,
            },
            body: body,
          )
          .timeout(const Duration(seconds: 4));
    } on TimeoutException {
      return _uncertainAfterPostFailure(id, type);
    } on SocketException {
      return _uncertainAfterPostFailure(id, type);
    } on http.ClientException {
      return _uncertainAfterPostFailure(id, type);
    }

    if (res.statusCode == 401) {
      throw const Esp32Exception('Invalid or missing local device token');
    }
    if (res.statusCode != 200 && res.statusCode != 202) {
      Map<String, dynamic>? json;
      try {
        final decoded = jsonDecode(res.body);
        if (decoded is Map<String, dynamic>) json = decoded;
      } catch (_) {}
      final serverError = json?['error'] as String?;
      // 5xx means the device may have received but failed to confirm the
      // command — recover via GET /v1/commands?id=... before reporting.
      if (res.statusCode >= 500) {
        return _uncertainAfterPostFailure(id, type);
      }
      throw Esp32ClientException(
        statusCode: res.statusCode,
        serverError: serverError,
        message: 'ESP32 HTTP ${res.statusCode}'
            '${serverError != null ? ': $serverError' : ''}',
      );
    }

    final json = _decode(res.body);
    return DeviceCommand(
      id: json['id'] as String? ?? id,
      type: CommandType.fromString(json['type'] as String? ?? type.value),
      status: CommandStatus.fromString(json['state'] as String? ?? 'accepted'),
      reason: json['reason'] as String?,
      createdAt: DateTime.now(),
    );
  }

  Future<DeviceCommand> getCommandStatus(String id) async {
    final res = await http
        .get(_uri('/v1/commands', {'id': id}), headers: _authHeaders)
        .timeout(const Duration(seconds: 2))
        .onError(
          (e, _) => throw Esp32Exception('command status request failed: $e'),
        );
    if (res.statusCode == 401) {
      throw const Esp32Exception('Invalid or missing local device token');
    }
    if (res.statusCode == 404) {
      return DeviceCommand(
        id: id,
        type: CommandType.feedNow,
        status: CommandStatus.uncertain,
        reason: 'No confirmation from ESP32 — check live telemetry before retrying',
        createdAt: DateTime.now(),
      );
    }
    if (res.statusCode != 200) {
      throw Esp32Exception('command status HTTP ${res.statusCode}');
    }
    final json = _decode(res.body);
    return DeviceCommand(
      id: json['id'] as String? ?? id,
      type: CommandType.fromString(json['type'] as String? ?? ''),
      status: CommandStatus.fromString(json['state'] as String? ?? 'accepted'),
      reason: json['reason'] as String?,
      createdAt: DateTime.now(),
    );
  }

  Future<DeviceCommand> _uncertainAfterPostFailure(
    String id,
    CommandType type,
  ) async {
    try {
      final status = await getCommandStatus(id);
      if (status.status != CommandStatus.uncertain || status.type != type) {
        return status;
      }
    } catch (_) {}
    return DeviceCommand(
      id: id,
      type: type,
      status: CommandStatus.uncertain,
      reason: 'No confirmation from ESP32 — check live telemetry before retrying',
      createdAt: DateTime.now(),
    );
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
