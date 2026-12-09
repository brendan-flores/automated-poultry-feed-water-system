/// Onboard feeding schedule managed locally on the phone and synced to the
/// ESP32's NVS-backed scheduler (`GET`/`PUT /v1/schedules`).
///
/// The JSON contract mirrors the firmware `FeedSchedule` struct exactly:
/// `id`, `label`, `hour`, `minute`, `days_mask`, `portion_grams`, `enabled`.
/// Times are Philippine local time (UTC+8) — the ESP32's NTP-synced clock.
class FeedSchedule {
  /// Maximum schedules the ESP32 firmware accepts per PUT.
  static const int maxCount = 8;

  /// Firmware validation bounds for portion_grams.
  static const double minPortionGrams = 10.0;
  static const double maxPortionGrams = 1000.0;
  static const double defaultPortionGrams = 50.0;

  /// Weekday bit order used by `days_mask`: bit0=Sun .. bit6=Sat.
  /// `DateTime.weekday` is Mon=1..Sun=7, so convert with `weekday % 7`.
  static const List<String> dayLetters = ['S', 'M', 'T', 'W', 'T', 'F', 'S'];
  static const List<String> dayNames = [
    'Sun',
    'Mon',
    'Tue',
    'Wed',
    'Thu',
    'Fri',
    'Sat',
  ];

  /// days_mask values for common presets.
  static const int maskEveryDay = 0x7F; // 127
  static const int maskWeekdays = 0x3E; // Mon-Fri (bits 1-5)
  static const int maskWeekend = 0x41; // Sun + Sat (bits 0 and 6)

  final String id;
  final String label;
  final int hour; // 0-23
  final int minute; // 0-59
  final int daysMask; // 1-127, bit wday = weekday
  final double portionGrams; // 10.0-1000.0
  final bool enabled;

  const FeedSchedule({
    required this.id,
    this.label = '',
    required this.hour,
    required this.minute,
    this.daysMask = maskEveryDay,
    this.portionGrams = defaultPortionGrams,
    this.enabled = true,
  });

  static int _idCounter = 0;

  /// Create a schedule with a generated unique id (<= 36 chars).
  factory FeedSchedule.create({
    String label = '',
    required int hour,
    required int minute,
    int daysMask = maskEveryDay,
    double portionGrams = defaultPortionGrams,
    bool enabled = true,
  }) {
    final now = DateTime.now().microsecondsSinceEpoch;
    return FeedSchedule(
      id: 'fs-$now-${_idCounter++ % 1000}',
      label: label,
      hour: hour,
      minute: minute,
      daysMask: daysMask,
      portionGrams: portionGrams,
      enabled: enabled,
    );
  }

  /// Convert a [DateTime.weekday] (Mon=1..Sun=7) to the firmware wday
  /// (Sun=0..Sat=6).
  static int firmwareWeekday(DateTime dt) => dt.weekday % 7;

  factory FeedSchedule.fromJson(Map<String, dynamic> json) {
    return FeedSchedule(
      id: json['id'] as String? ?? '',
      label: json['label'] as String? ?? '',
      hour: (json['hour'] as num?)?.toInt() ?? 0,
      minute: (json['minute'] as num?)?.toInt() ?? 0,
      daysMask: (json['days_mask'] as num?)?.toInt() ?? maskEveryDay,
      portionGrams:
          (json['portion_grams'] as num?)?.toDouble() ??
          defaultPortionGrams,
      enabled: json['enabled'] as bool? ?? true,
    );
  }

  /// Serialize using the exact firmware field names.
  Map<String, dynamic> toJson() {
    return {
      'id': id,
      'label': label,
      'hour': hour,
      'minute': minute,
      'days_mask': daysMask,
      'portion_grams': portionGrams,
      'enabled': enabled,
    };
  }

  FeedSchedule copyWith({
    String? id,
    String? label,
    int? hour,
    int? minute,
    int? daysMask,
    double? portionGrams,
    bool? enabled,
  }) {
    return FeedSchedule(
      id: id ?? this.id,
      label: label ?? this.label,
      hour: hour ?? this.hour,
      minute: minute ?? this.minute,
      daysMask: daysMask ?? this.daysMask,
      portionGrams: portionGrams ?? this.portionGrams,
      enabled: enabled ?? this.enabled,
    );
  }

  /// Whether this schedule fires on firmware weekday [wday] (0=Sun..6=Sat).
  bool hasDay(int wday) => wday >= 0 && wday <= 6 && (daysMask & (1 << wday)) != 0;

  /// Return a copy with weekday [wday] enabled/disabled in the mask.
  FeedSchedule withDay(int wday, bool on) {
    var mask = daysMask;
    if (on) {
      mask |= 1 << wday;
    } else {
      mask &= ~(1 << wday);
    }
    return copyWith(daysMask: mask & 0x7F);
  }

  /// Weekdays (0=Sun..6=Sat) this schedule fires on, in order.
  List<int> get activeWeekdays =>
      List.generate(7, (i) => i).where(hasDay).toList();

  /// "06:30 AM" style 12-hour clock label.
  String get formattedTime {
    final h12 = hour % 12 == 0 ? 12 : hour % 12;
    final suffix = hour < 12 ? 'AM' : 'PM';
    return '${h12.toString().padLeft(2, '0')}:${minute.toString().padLeft(2, '0')} $suffix';
  }

  /// Compact "6:30 AM" label (no leading zero on hour).
  String get shortTime {
    final h12 = hour % 12 == 0 ? 12 : hour % 12;
    final suffix = hour < 12 ? 'AM' : 'PM';
    return '$h12:${minute.toString().padLeft(2, '0')} $suffix';
  }

  /// Human-readable day summary: "Every day", "Weekdays", "Weekend", or a
  /// comma-separated list of day abbreviations ("Sun, Mon").
  String get daysSummary {
    if (daysMask == maskEveryDay) return 'Every day';
    if (daysMask == maskWeekdays) return 'Weekdays';
    if (daysMask == maskWeekend) return 'Weekend';
    final names = activeWeekdays.map((d) => dayNames[d]).join(', ');
    return names.isEmpty ? 'No days' : names;
  }

  /// Portion label like "50 g" (whole grams when integral).
  String get portionLabel =>
      portionGrams == portionGrams.roundToDouble()
      ? '${portionGrams.round()} g'
      : '${portionGrams.toStringAsFixed(1)} g';

  /// Firmware contract validation.
  bool get isValid =>
      id.isNotEmpty &&
      id.length <= 36 &&
      label.length <= 32 &&
      hour >= 0 &&
      hour <= 23 &&
      minute >= 0 &&
      minute <= 59 &&
      daysMask >= 1 &&
      daysMask <= 127 &&
      portionGrams >= minPortionGrams &&
      portionGrams <= maxPortionGrams;

  /// Next wall-clock occurrence strictly after [from], or null when the
  /// schedule is disabled or has no days selected. Searches up to 8 days.
  DateTime? nextOccurrence(DateTime from) {
    if (!enabled || daysMask == 0) return null;
    for (var offset = 0; offset <= 7; offset++) {
      final day = DateTime(from.year, from.month, from.day + offset);
      final wday = firmwareWeekday(day);
      if (!hasDay(wday)) continue;
      final candidate = DateTime(
        day.year,
        day.month,
        day.day,
        hour,
        minute,
      );
      if (candidate.isAfter(from)) return candidate;
    }
    return null;
  }

  /// Earliest next occurrence across a list of schedules (for the home card).
  static DateTime? nextOccurrenceAmong(
    Iterable<FeedSchedule> schedules,
    DateTime from,
  ) {
    DateTime? best;
    for (final s in schedules) {
      final next = s.nextOccurrence(from);
      if (next != null && (best == null || next.isBefore(best))) {
        best = next;
      }
    }
    return best;
  }

  @override
  bool operator ==(Object other) =>
      other is FeedSchedule &&
      other.id == id &&
      other.label == label &&
      other.hour == hour &&
      other.minute == minute &&
      other.daysMask == daysMask &&
      other.portionGrams == portionGrams &&
      other.enabled == enabled;

  @override
  int get hashCode => Object.hash(
    id,
    label,
    hour,
    minute,
    daysMask,
    portionGrams,
    enabled,
  );

  @override
  String toString() =>
      'FeedSchedule($id, $formattedTime, mask=$daysMask, '
      '${portionGrams}g, enabled=$enabled)';
}
