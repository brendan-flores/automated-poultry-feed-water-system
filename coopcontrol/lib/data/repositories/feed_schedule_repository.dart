import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/feed_schedule.dart';

/// Local persistence for onboard feeding schedules.
///
/// Schedules are stored on the phone as JSON strings plus a
/// `hasPendingSync` flag, so edits made while away from the coop Wi-Fi are
/// saved immediately and queued for the next LAN connection. The flag is
/// cleared only after the ESP32 confirms a successful PUT /v1/schedules.
class FeedScheduleRepository {
  static const String _schedulesKey = 'feed_schedules_v1';
  static const String _pendingSyncKey = 'feed_schedules_pending_sync';

  /// Load persisted schedules. Malformed entries are skipped individually.
  Future<List<FeedSchedule>> load() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getStringList(_schedulesKey) ?? const <String>[];
    final schedules = <FeedSchedule>[];
    for (final entry in raw) {
      try {
        final decoded = jsonDecode(entry);
        if (decoded is Map<String, dynamic>) {
          final s = FeedSchedule.fromJson(decoded);
          if (s.isValid) schedules.add(s);
        }
      } catch (_) {
        // Corrupt entry — drop it rather than failing the whole list.
      }
    }
    return schedules;
  }

  /// Persist [schedules] and mark them as needing an ESP32 sync.
  /// Enforces the firmware limit of [FeedSchedule.maxCount] entries.
  Future<void> saveSchedules(List<FeedSchedule> schedules) async {
    if (schedules.length > FeedSchedule.maxCount) {
      throw ArgumentError(
        'too many schedules (${schedules.length} > ${FeedSchedule.maxCount})',
      );
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(
      _schedulesKey,
      schedules.map((s) => jsonEncode(s.toJson())).toList(),
    );
    await prefs.setBool(_pendingSyncKey, true);
  }

  /// Persist schedules that are already confirmed on the ESP32 (e.g. a list
  /// imported via GET /v1/schedules, or a confirmed push).
  Future<void> saveSyncedSchedules(List<FeedSchedule> schedules) async {
    if (schedules.length > FeedSchedule.maxCount) {
      throw ArgumentError(
        'too many schedules (${schedules.length} > ${FeedSchedule.maxCount})',
      );
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(
      _schedulesKey,
      schedules.map((s) => jsonEncode(s.toJson())).toList(),
    );
    await prefs.setBool(_pendingSyncKey, false);
  }

  /// Clear the pending-sync flag after a successful PUT /v1/schedules.
  Future<void> markSynced() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_pendingSyncKey, false);
  }

  /// True when local edits have not yet been confirmed on the ESP32.
  Future<bool> hasPendingSync() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(_pendingSyncKey) ?? false;
  }
}

final feedScheduleRepositoryProvider = Provider<FeedScheduleRepository>(
  (ref) => FeedScheduleRepository(),
);
