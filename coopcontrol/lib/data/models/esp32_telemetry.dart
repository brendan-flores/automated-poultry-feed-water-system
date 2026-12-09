/// Typed DTO for the ESP32 `GET /telemetry` response (firmware
/// phase2-single-float-manual-pump). Mirrors the actual JSON contract —
/// all measurement fields are nullable because invalid/unavailable sensors
/// report null rather than fabricated values.
library;

class Esp32Telemetry {
  final String apiVersion;
  final String deviceId;
  final String firmware;
  final int uptimeMs;
  final bool timeSynced;

  final WifiInfo wifi;
  final ScaleInfo scale;
  final HopperInfo hopper;
  final ReservoirInfo reservoir;

  /// Water tray float (P19) — flat fields; all null on older firmware.
  final bool? trayWaterAvailable;
  final int? trayFloatRaw;
  final int? trayFloatDebounced;

  /// Pump operating mode: IDLE | AUTO_REFILL | MANUAL_REFILL |
  /// RESERVOIR_LOCKOUT | FAULT (null on older firmware).
  final String? waterMode;

  final PumpInfo pump;
  final AugerInfo auger;
  final SafetyInfo safety;

  const Esp32Telemetry({
    required this.apiVersion,
    required this.deviceId,
    required this.firmware,
    required this.uptimeMs,
    required this.timeSynced,
    required this.wifi,
    required this.scale,
    required this.hopper,
    required this.reservoir,
    this.trayWaterAvailable,
    this.trayFloatRaw,
    this.trayFloatDebounced,
    this.waterMode,
    required this.pump,
    required this.auger,
    required this.safety,
  });

  factory Esp32Telemetry.fromJson(Map<String, dynamic> json) {
    return Esp32Telemetry(
      apiVersion: json['api_version'] as String? ?? '',
      deviceId: json['device_id'] as String? ?? '',
      firmware: json['firmware'] as String? ?? '',
      uptimeMs: (json['uptime_ms'] as num?)?.toInt() ?? 0,
      timeSynced: json['time_synced'] as bool? ?? false,
      wifi: WifiInfo.fromJson(json['wifi'] as Map<String, dynamic>? ?? {}),
      scale: ScaleInfo.fromJson(json['scale'] as Map<String, dynamic>? ?? {}),
      hopper: HopperInfo.fromJson(
        json['hopper'] as Map<String, dynamic>? ?? {},
      ),
      reservoir: ReservoirInfo.fromJson(
        json['reservoir'] as Map<String, dynamic>? ?? {},
      ),
      trayWaterAvailable: json['tray_water_available'] as bool?,
      trayFloatRaw: (json['tray_float_raw'] as num?)?.toInt(),
      trayFloatDebounced: (json['tray_float_debounced'] as num?)?.toInt(),
      waterMode: json['water_mode'] as String?,
      pump: PumpInfo.fromJson(json['pump'] as Map<String, dynamic>? ?? {}),
      auger: AugerInfo.fromJson(json['auger'] as Map<String, dynamic>? ?? {}),
      safety: SafetyInfo.fromJson(
        json['safety'] as Map<String, dynamic>? ?? {},
      ),
    );
  }
}

class WifiInfo {
  final bool connected;
  final int rssi;
  final String ip;

  const WifiInfo({
    required this.connected,
    required this.rssi,
    required this.ip,
  });

  factory WifiInfo.fromJson(Map<String, dynamic> json) => WifiInfo(
    connected: json['connected'] as bool? ?? false,
    rssi: (json['rssi'] as num?)?.toInt() ?? 0,
    ip: json['ip'] as String? ?? '',
  );
}

class ScaleInfo {
  final bool ready;
  final int rawCounts;
  final double? weightG;
  final bool calibrated;
  final bool fresh;
  final bool valid;
  final int sampleAgeMs;

  const ScaleInfo({
    required this.ready,
    required this.rawCounts,
    required this.weightG,
    required this.calibrated,
    required this.fresh,
    required this.valid,
    required this.sampleAgeMs,
  });

  factory ScaleInfo.fromJson(Map<String, dynamic> json) => ScaleInfo(
    ready: json['ready'] as bool? ?? false,
    rawCounts: (json['raw_counts'] as num?)?.toInt() ?? 0,
    weightG: (json['weight_g'] as num?)?.toDouble(),
    calibrated: json['calibrated'] as bool? ?? false,
    fresh: json['fresh'] as bool? ?? false,
    valid: json['valid'] as bool? ?? false,
    sampleAgeMs: (json['sample_age_ms'] as num?)?.toInt() ?? -1,
  );
}

class HopperInfo {
  final double? distanceCm;
  final double? percent;
  final int validPings;
  final bool valid;
  final bool fresh;
  final int cycleAgeMs;

  const HopperInfo({
    required this.distanceCm,
    required this.percent,
    required this.validPings,
    required this.valid,
    required this.fresh,
    required this.cycleAgeMs,
  });

  factory HopperInfo.fromJson(Map<String, dynamic> json) => HopperInfo(
    distanceCm: (json['distance_cm'] as num?)?.toDouble(),
    percent: (json['percent'] as num?)?.toDouble(),
    validPings: (json['valid_pings'] as num?)?.toInt() ?? 0,
    valid: json['valid'] as bool? ?? false,
    fresh: json['fresh'] as bool? ?? false,
    cycleAgeMs: (json['cycle_age_ms'] as num?)?.toInt() ?? -1,
  );
}

class ReservoirInfo {
  final int pin;
  final int raw;
  final int debounced;
  final String state; // "WATER_AVAILABLE" | "RESERVOIR_EMPTY"

  const ReservoirInfo({
    required this.pin,
    required this.raw,
    required this.debounced,
    required this.state,
  });

  factory ReservoirInfo.fromJson(Map<String, dynamic> json) => ReservoirInfo(
    pin: (json['pin'] as num?)?.toInt() ?? 0,
    raw: (json['raw'] as num?)?.toInt() ?? 0,
    debounced: (json['debounced'] as num?)?.toInt() ?? 0,
    state: json['state'] as String? ?? 'UNKNOWN',
  );
}

class PumpInfo {
  final String
  output; // "ON" | "OFF" — commanded GPIO latch, not mechanical proof
  final String firmwareState;

  /// Pump operating mode: IDLE | AUTO_REFILL | MANUAL_REFILL |
  /// RESERVOIR_LOCKOUT | FAULT (null on older firmware).
  final String? mode;
  final bool lockout;
  final bool fault;

  const PumpInfo({
    required this.output,
    required this.firmwareState,
    this.mode,
    required this.lockout,
    required this.fault,
  });

  factory PumpInfo.fromJson(Map<String, dynamic> json) => PumpInfo(
    output: json['output'] as String? ?? 'OFF',
    firmwareState: json['firmware_state'] as String? ?? 'UNKNOWN',
    mode: json['mode'] as String?,
    lockout: json['lockout'] as bool? ?? false,
    fault: json['fault'] as bool? ?? false,
  );
}

class AugerInfo {
  final String
  output; // "ON" | "OFF" — commanded GPIO latch, not mechanical proof
  final String firmwareState;
  final bool fault;

  const AugerInfo({
    required this.output,
    required this.firmwareState,
    required this.fault,
  });

  factory AugerInfo.fromJson(Map<String, dynamic> json) => AugerInfo(
    output: json['output'] as String? ?? 'OFF',
    firmwareState: json['firmware_state'] as String? ?? 'UNKNOWN',
    fault: json['fault'] as bool? ?? false,
  );
}

class SafetyInfo {
  final bool estop;
  final List<String> faults;

  const SafetyInfo({required this.estop, required this.faults});

  factory SafetyInfo.fromJson(Map<String, dynamic> json) => SafetyInfo(
    estop: json['estop'] as bool? ?? false,
    faults:
        (json['faults'] as List?)?.map((e) => e.toString()).toList() ??
        const [],
  );
}
