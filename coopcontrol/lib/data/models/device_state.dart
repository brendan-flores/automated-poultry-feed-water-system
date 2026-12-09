import 'esp32_telemetry.dart';

/// Where the currently displayed telemetry came from.
enum TelemetrySource {
  none, // nothing available — offline
  local, // live ESP32 /telemetry over LAN
  cloud, // Supabase device_state fallback (coarser, possibly stale)
}

enum ReservoirState {
  unknown,
  waterAvailable,
  reservoirEmpty;

  static ReservoirState fromFirmware(String s) => switch (s) {
    'WATER_AVAILABLE' => ReservoirState.waterAvailable,
    'RESERVOIR_EMPTY' => ReservoirState.reservoirEmpty,
    _ => ReservoirState.unknown,
  };

  /// Best-effort mapping from the legacy cloud `reservoir_status` column
  /// ('ok' | 'low' | 'error'). 'low' meant reservoir dry -> treated as empty.
  static ReservoirState fromCloudStatus(String s) => switch (s) {
    'ok' => ReservoirState.waterAvailable,
    'low' => ReservoirState.reservoirEmpty,
    _ => ReservoirState.unknown,
  };

  String get readableLabel => switch (this) {
    ReservoirState.waterAvailable => 'Water Available',
    ReservoirState.reservoirEmpty => 'Reservoir Empty',
    ReservoirState.unknown => 'Unknown',
  };
}

/// Water tray float (P19) — triggers automatic pump refill when low.
enum TrayState {
  unknown,
  waterAvailable,
  low;

  static TrayState fromAvailable(bool? available) => switch (available) {
    true => TrayState.waterAvailable,
    false => TrayState.low,
    null => TrayState.unknown,
  };

  /// Firmware /telemetry tray.state: 'TRAY_LOW' | 'WATER_AVAILABLE'.
  static TrayState fromFirmware(String? s) => switch (s) {
    'TRAY_LOW' => TrayState.low,
    'WATER_AVAILABLE' => TrayState.waterAvailable,
    _ => TrayState.unknown,
  };

  String get readableLabel => switch (this) {
    TrayState.waterAvailable => 'Water Available',
    TrayState.low => 'Low — Refilling',
    TrayState.unknown => 'Unknown',
  };
}

/// Safety interlocks (protection conditions) that are not hardware faults.
enum SafetyInterlock {
  emergencyStop,
  reservoirEmptyLockout;

  String get shortLabel => switch (this) {
    SafetyInterlock.emergencyStop => 'EMERGENCY STOP',
    SafetyInterlock.reservoirEmptyLockout => 'PUMP LOCKED',
  };

  String get description => switch (this) {
    SafetyInterlock.emergencyStop =>
      'Emergency stop is active — all operations are disabled.',
    SafetyInterlock.reservoirEmptyLockout =>
      'The water pump is disabled because the main water reservoir is empty.',
  };

  String get explanation => switch (this) {
    SafetyInterlock.emergencyStop => 'Emergency stop triggered',
    SafetyInterlock.reservoirEmptyLockout => 'Main reservoir empty',
  };
}

/// Helper to convert ESP32 fault codes to readable labels.
String formatFaultCode(String code) {
  return switch (code) {
    'PUMP_TIMEOUT_FAULT' => 'Pump Timeout',
    'FEED_TIMEOUT_FAULT' => 'Feed Timeout',
    'SENSOR_ERROR' => 'Sensor Error',
    'COMMUNICATION_ERROR' => 'Communication Error',
    _ => code.replaceAll('_', ' ').toTitleCase(),
  };
}

extension StringExtension on String {
  String toTitleCase() {
    return split(' ')
        .map(
          (word) => word.isEmpty
              ? ''
              : '${word[0].toUpperCase()}${word.substring(1).toLowerCase()}',
        )
        .join(' ');
  }
}

/// Format ESP32 firmware state identifiers to readable labels.
String formatFirmwareState(String? state) {
  if (state == null || state.isEmpty) return '—';
  return switch (state) {
    'WATER_IDLE' => 'Idle',
    'WATER_AUTO_REFILLING' => 'Auto Refill',
    'WATER_REFILLING' => 'Refilling',
    'WATER_TANK_EMPTY_LOCKOUT' => 'Tank Empty Lockout',
    'WATER_PUMP_TIMEOUT_FAULT' => 'Pump Timeout Fault',
    'FEED_IDLE' => 'Idle',
    'FEED_DISPENSING' => 'Dispensing',
    'FEED_TIMEOUT_FAULT' => 'Feed Timeout Fault',
    _ => state.replaceAll('_', ' ').toTitleCase(),
  };
}

/// Unified dashboard-facing device state. Populated either from the ESP32
/// local /telemetry endpoint (complete data) or from the Supabase
/// device_state row (coarser — fields the cloud schema cannot provide stay
/// null and the UI shows them as unknown rather than fabricated).
class DeviceState {
  final TelemetrySource source;
  final DateTime updatedAt; // when this state was received/built

  // Device identity & connectivity
  final String? deviceId;
  final String? firmware;
  final int? uptimeMs;
  final bool? timeSynced;
  final bool wifiConnected;
  final int? wifiRssi;
  final String? wifiIp;
  final String? esp32Host; // configured local address (local source only)
  final int? esp32Port; // configured local port (local source only)

  // HX711 feed bowl
  final bool? scaleReady;
  final int? scaleRawCounts;
  final double? scaleWeightG;
  final bool? scaleCalibrated;
  final bool? scaleValid;
  final bool? scaleFresh;
  final int? scaleSampleAgeMs;

  // HC-SR04 feed hopper
  final double? hopperDistanceCm;
  final double? hopperPercent;
  final int? hopperValidPings;
  final bool? hopperValid;
  final bool? hopperFresh;
  final int? hopperCycleAgeMs;

  // Main reservoir float (P25) — dry-run safety interlock
  final int? reservoirPin;
  final int? reservoirRaw;
  final int? reservoirDebounced;
  final ReservoirState reservoirState;

  // Water tray float (P19) — automatic refill trigger (null on old firmware)
  final int? trayRaw;
  final int? trayDebounced;
  final TrayState trayState;
  final String? waterMode; // IDLE | AUTO_REFILL | MANUAL_REFILL | ...

  // Water pump — commanded GPIO state, not mechanical confirmation
  final bool? pumpOutput;
  final String? pumpFirmwareState;
  final bool? pumpLockout;
  final bool? pumpFault;

  // Feed auger — commanded GPIO state, not mechanical confirmation
  final bool? augerOutput;
  final String? augerFirmwareState;
  final bool? augerFault;

  // System safety
  final bool? estop;
  final List<String>
  faults; // Hardware/system faults only (RESERVOIR_LOCKOUT excluded)

  // Cloud-only metadata
  final DateTime? cloudLastSeen;

  const DeviceState({
    required this.source,
    required this.updatedAt,
    this.deviceId,
    this.firmware,
    this.uptimeMs,
    this.timeSynced,
    this.wifiConnected = false,
    this.wifiRssi,
    this.wifiIp,
    this.esp32Host,
    this.esp32Port,
    this.scaleReady,
    this.scaleRawCounts,
    this.scaleWeightG,
    this.scaleCalibrated,
    this.scaleValid,
    this.scaleFresh,
    this.scaleSampleAgeMs,
    this.hopperDistanceCm,
    this.hopperPercent,
    this.hopperValidPings,
    this.hopperValid,
    this.hopperFresh,
    this.hopperCycleAgeMs,
    this.reservoirPin,
    this.reservoirRaw,
    this.reservoirDebounced,
    this.reservoirState = ReservoirState.unknown,
    this.trayRaw,
    this.trayDebounced,
    this.trayState = TrayState.unknown,
    this.waterMode,
    this.pumpOutput,
    this.pumpFirmwareState,
    this.pumpLockout,
    this.pumpFault,
    this.augerOutput,
    this.augerFirmwareState,
    this.augerFault,
    this.estop,
    this.faults = const [],
    this.cloudLastSeen,
  });

  /// Build from a live ESP32 /telemetry snapshot.
  factory DeviceState.fromEsp32Telemetry(
    Esp32Telemetry t,
    String host, {
    int? port,
    required DateTime receivedAt,
  }) {
    return DeviceState(
      source: TelemetrySource.local,
      updatedAt: receivedAt,
      deviceId: t.deviceId.isEmpty ? null : t.deviceId,
      firmware: t.firmware.isEmpty ? null : t.firmware,
      uptimeMs: t.uptimeMs,
      timeSynced: t.timeSynced,
      wifiConnected: t.wifi.connected,
      wifiRssi: t.wifi.connected ? t.wifi.rssi : null,
      wifiIp: t.wifi.connected && t.wifi.ip.isNotEmpty ? t.wifi.ip : null,
      esp32Host: host,
      esp32Port: port,
      scaleReady: t.scale.ready,
      scaleRawCounts: t.scale.rawCounts,
      scaleWeightG: t.scale.weightG,
      scaleCalibrated: t.scale.calibrated,
      scaleValid: t.scale.valid,
      scaleFresh: t.scale.fresh,
      scaleSampleAgeMs: t.scale.sampleAgeMs >= 0 ? t.scale.sampleAgeMs : null,
      hopperDistanceCm: t.hopper.distanceCm,
      hopperPercent: t.hopper.percent,
      hopperValidPings: t.hopper.validPings,
      hopperValid: t.hopper.valid,
      hopperFresh: t.hopper.fresh,
      hopperCycleAgeMs: t.hopper.cycleAgeMs >= 0 ? t.hopper.cycleAgeMs : null,
      reservoirPin: t.reservoir.pin,
      reservoirRaw: t.reservoir.raw,
      reservoirDebounced: t.reservoir.debounced,
      reservoirState: ReservoirState.fromFirmware(t.reservoir.state),
      trayRaw: t.trayFloatRaw,
      trayDebounced: t.trayFloatDebounced,
      trayState: TrayState.fromAvailable(t.trayWaterAvailable),
      waterMode: t.waterMode ?? t.pump.mode,
      pumpOutput: t.pump.output == 'ON',
      pumpFirmwareState: t.pump.firmwareState,
      pumpLockout: t.pump.lockout,
      pumpFault: t.pump.fault,
      augerOutput: t.auger.output == 'ON',
      augerFirmwareState: t.auger.firmwareState,
      augerFault: t.auger.fault,
      estop: t.safety.estop,
      faults: t.safety.faults
          .where((f) => f != 'RESERVOIR_LOCKOUT' && f != 'none')
          .toList(),
    );
  }

  /// Build from a Supabase `device_state` row. The cloud schema is coarser:
  /// no raw counts, no per-sample freshness/validity, no actuator GPIO, no
  /// uptime/IP — those stay null and the UI must show them as unknown.
  /// Legacy trough fields are intentionally ignored (switch removed).
  factory DeviceState.fromCloudJson(Map<String, dynamic> json) {
    final reservoirStatus = json['reservoir_status'] as String? ?? 'error';
    final hopperStatus = json['hopper_status'] as String? ?? 'error';
    final systemState = json['system_state'] as String? ?? 'idle';

    DateTime? lastSeen;
    try {
      lastSeen = DateTime.parse(json['last_seen'] as String? ?? '');
    } catch (_) {
      lastSeen = null;
    }

    final scaleOk = json['scale_ok'] as bool?;
    final reservoirDry = json['reservoir_dry'] as bool?;
    final weightG = (json['feed_weight_g'] as num?)?.toDouble();

    return DeviceState(
      source: TelemetrySource.cloud,
      updatedAt: DateTime.now(),
      deviceId: null,
      firmware: null,
      uptimeMs: null,
      timeSynced: null,
      wifiConnected: false, // unknown over cloud path
      wifiRssi: null,
      wifiIp: null,
      esp32Host: null,
      esp32Port: null,
      scaleReady: null,
      scaleRawCounts: null,
      scaleWeightG: weightG,
      scaleCalibrated: null, // unknown — firmware reports uncalibrated anyway
      scaleValid: scaleOk, // cloud 'scale_ok' ~ "responded recently"
      scaleFresh: scaleOk,
      scaleSampleAgeMs: null,
      hopperDistanceCm: (json['hopper_cm'] as num?)?.toDouble(),
      hopperPercent: (json['hopper_percent'] as num?)?.toDouble(),
      hopperValidPings: null,
      hopperValid: hopperStatus != 'error',
      hopperFresh: null,
      hopperCycleAgeMs: null,
      reservoirPin: null,
      reservoirRaw: null,
      reservoirDebounced: null,
      reservoirState: reservoirDry == true
          ? ReservoirState.reservoirEmpty
          : ReservoirState.fromCloudStatus(reservoirStatus),
      // Water tray (P19): prefer the dedicated tray_water_available column;
      // fall back to the repurposed legacy trough columns.
      trayRaw: (json['tray_float_raw'] as num?)?.toInt(),
      trayDebounced: (json['tray_float_debounced'] as num?)?.toInt(),
      trayState: TrayState.fromAvailable(
        json['tray_water_available'] as bool?,
      ) == TrayState.unknown
          ? (json['trough_low'] == true
                ? TrayState.low
                : json['trough_status'] == 'ok'
                ? TrayState.waterAvailable
                : TrayState.unknown)
          : TrayState.fromAvailable(json['tray_water_available'] as bool?),
      waterMode: json['water_mode'] as String?,
      pumpOutput: null,
      pumpFirmwareState: null,
      pumpLockout: null,
      pumpFault: null,
      augerOutput: null,
      augerFirmwareState: systemState == 'feeding' ? 'DISPENSING' : 'FEED_IDLE',
      augerFault: null,
      estop: null,
      faults: const [],
      cloudLastSeen: lastSeen,
    );
  }

  /// Minimal offline placeholder.
  factory DeviceState.offline() => DeviceState(
    source: TelemetrySource.none,
    updatedAt: DateTime.now(),
    wifiConnected: false,
    reservoirState: ReservoirState.unknown,
  );

  /// Feed Now is allowed when the device is online, the auger isn't already
  /// dispensing, and there are no active faults or E-stop lockouts. The HX711
  /// bowl scale does not need to be calibrated or ready — the firmware's
  /// FEED_TIMEOUT_MS cutoff protects bench feed cycles. The ESP32 remains
  /// authoritative — this is a UI-level enablement hint only.
  bool get canFeed {
    if (source == TelemetrySource.none) return false;
    if (estop == true) return false;
    if (augerOutput == true || augerFirmwareState == 'DISPENSING') return false;
    if (faults.isNotEmpty) return false;
    return true;
  }

  /// Refill Water is allowed when the device is online, no refill is already
  /// running, the reservoir isn't empty/locked out, and there are no active
  /// faults or E-stop lockouts. The ESP32 remains authoritative — it re-checks
  /// E-stop, reservoir-empty lockout, pump timeout fault, and in-progress
  /// state, and bounds every manual cycle to PUMP_REFILL_DURATION_MS with the
  /// 30 s PUMP_TIMEOUT_MS dry-run ceiling. UI-level enablement hint only.
  bool get canRefillWater {
    if (source == TelemetrySource.none) return false;
    if (estop == true) return false;
    if (pumpOutput == true ||
        pumpFirmwareState == 'WATER_REFILLING' ||
        pumpFirmwareState == 'WATER_AUTO_REFILLING' ||
        pumpFirmwareState == 'REFILLING') {
      return false;
    }
    if (pumpLockout == true ||
        reservoirState == ReservoirState.reservoirEmpty) {
      return false;
    }
    if (pumpFault == true ||
        faults.contains('PUMP_TIMEOUT_FAULT') ||
        faults.isNotEmpty) {
      return false;
    }
    return true;
  }

  /// True when this state is fresh enough to be called "live".
  /// Local telemetry is polled ~1/s, so 5 s covers a few missed cycles;
  /// cloud data uses its own last_seen via [cloudAge].
  bool get isLiveLocal =>
      source == TelemetrySource.local &&
      DateTime.now().difference(updatedAt) < const Duration(seconds: 5);

  /// Safety interlocks derived from the current state. These are not hardware
  /// faults but protection conditions (e.g., pump locked out due to empty reservoir).
  List<SafetyInterlock> get safetyInterlocks {
    final interlocks = <SafetyInterlock>[];
    if (estop == true) {
      interlocks.add(SafetyInterlock.emergencyStop);
    }
    if (pumpLockout == true &&
        reservoirState == ReservoirState.reservoirEmpty) {
      interlocks.add(SafetyInterlock.reservoirEmptyLockout);
    }
    return interlocks;
  }

  /// Whether there are any active safety interlocks.
  bool get hasSafetyInterlocks => safetyInterlocks.isNotEmpty;

  Duration? get cloudAge =>
      cloudLastSeen == null ? null : DateTime.now().difference(cloudLastSeen!);

  DeviceState copyWith({TelemetrySource? source, DateTime? updatedAt}) {
    return DeviceState(
      source: source ?? this.source,
      updatedAt: updatedAt ?? this.updatedAt,
      deviceId: deviceId,
      firmware: firmware,
      uptimeMs: uptimeMs,
      timeSynced: timeSynced,
      wifiConnected: wifiConnected,
      wifiRssi: wifiRssi,
      wifiIp: wifiIp,
      esp32Host: esp32Host,
      esp32Port: esp32Port,
      scaleReady: scaleReady,
      scaleRawCounts: scaleRawCounts,
      scaleWeightG: scaleWeightG,
      scaleCalibrated: scaleCalibrated,
      scaleValid: scaleValid,
      scaleFresh: scaleFresh,
      scaleSampleAgeMs: scaleSampleAgeMs,
      hopperDistanceCm: hopperDistanceCm,
      hopperPercent: hopperPercent,
      hopperValidPings: hopperValidPings,
      hopperValid: hopperValid,
      hopperFresh: hopperFresh,
      hopperCycleAgeMs: hopperCycleAgeMs,
      reservoirPin: reservoirPin,
      reservoirRaw: reservoirRaw,
      reservoirDebounced: reservoirDebounced,
      reservoirState: reservoirState,
      trayRaw: trayRaw,
      trayDebounced: trayDebounced,
      trayState: trayState,
      waterMode: waterMode,
      pumpOutput: pumpOutput,
      pumpFirmwareState: pumpFirmwareState,
      pumpLockout: pumpLockout,
      pumpFault: pumpFault,
      augerOutput: augerOutput,
      augerFirmwareState: augerFirmwareState,
      augerFault: augerFault,
      estop: estop,
      faults: faults,
      cloudLastSeen: cloudLastSeen,
    );
  }
}
