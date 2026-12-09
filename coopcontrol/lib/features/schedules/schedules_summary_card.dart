import 'package:flutter/material.dart';

import '../../app/theme/app_theme.dart';
import '../../data/models/feed_schedule.dart';
import '../home/dashboard_controller.dart';

/// Home-screen summary of the onboard feeding schedules: active count,
/// next upcoming feed (with its label), and the ESP32 sync badge.
/// Pure presentation — the parent watches [feedScheduleControllerProvider]
/// and passes the state in.
class SchedulesSummaryCard extends StatelessWidget {
  final FeedScheduleState state;
  final VoidCallback onTap;

  const SchedulesSummaryCard({
    super.key,
    required this.state,
    required this.onTap,
  });

  /// Earliest upcoming occurrence among enabled schedules, paired with the
  /// schedule that produced it (for the label).
  static (DateTime, FeedSchedule)? nextFeed(FeedScheduleState state) {
    DateTime? best;
    FeedSchedule? bestSchedule;
    for (final s in state.schedules) {
      if (!s.enabled) continue;
      final next = s.nextOccurrence(DateTime.now());
      if (next != null && (best == null || next.isBefore(best))) {
        best = next;
        bestSchedule = s;
      }
    }
    return best == null || bestSchedule == null ? null : (best, bestSchedule);
  }

  /// "2 of 3 schedules active" / "1 schedule active" / "No schedules set".
  static String countLabel(FeedScheduleState state) {
    final total = state.schedules.length;
    if (total == 0) return 'No schedules set';
    final enabled = state.schedules.where((s) => s.enabled).length;
    if (enabled == total) {
      return '$total ${total == 1 ? 'schedule' : 'schedules'} active';
    }
    return '$enabled of $total ${total == 1 ? 'schedule' : 'schedules'} active';
  }

  static String formatFeedTime(DateTime dt) {
    final h12 = dt.hour % 12 == 0 ? 12 : dt.hour % 12;
    final suffix = dt.hour < 12 ? 'AM' : 'PM';
    final mm = dt.minute.toString().padLeft(2, '0');
    final day = FeedSchedule.dayNames[dt.weekday % 7];
    return '$day $h12:$mm $suffix';
  }

  @override
  Widget build(BuildContext context) {
    final schedState = state;
    final next = nextFeed(schedState);

    final (badgeLabel, badgeColor) = switch (schedState.syncStatus) {
      FeedScheduleSyncStatus.synced => ('Synced to ESP32', AppTheme.primary),
      FeedScheduleSyncStatus.pendingLanSync => (
        'Pending LAN Sync',
        AppTheme.secondary,
      ),
      FeedScheduleSyncStatus.syncing => ('Syncing…', AppTheme.primary),
      FeedScheduleSyncStatus.error => ('Sync Error', AppTheme.error),
    };

    final nextText = next == null
        ? '—'
        : '${formatFeedTime(next.$1)}'
              '${next.$2.label.isNotEmpty ? ' • ${next.$2.label}' : ''}';

    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.all(AppTheme.spaceLg),
        decoration: BoxDecoration(
          color: AppTheme.surfaceContainerLowest,
          borderRadius: BorderRadius.circular(AppTheme.radiusLg),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Row(
                  children: [
                    const Icon(
                      Icons.schedule,
                      color: AppTheme.primary,
                      size: 18,
                    ),
                    const SizedBox(width: 8),
                    const Text(
                      'Feeding Schedules',
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: AppTheme.onSurface,
                      ),
                    ),
                  ],
                ),
                _statusChip(badgeLabel, badgeColor),
              ],
            ),
            const SizedBox(height: AppTheme.spaceSm),
            _metricRow('Schedules', countLabel(schedState)),
            _metricRow('Next feed', nextText),
            const Padding(
              padding: EdgeInsets.only(top: 4),
              child: Text(
                'Runs on the ESP32 clock — works without the app',
                style: TextStyle(
                  fontSize: 11,
                  color: AppTheme.onSurfaceVariant,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _metricRow(String label, String value, {Color? valueColor}) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Text(
            label,
            style: const TextStyle(
              fontSize: 12,
              color: AppTheme.onSurfaceVariant,
            ),
          ),
          Text(
            value,
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w600,
              color: valueColor ?? AppTheme.onSurface,
            ),
          ),
        ],
      ),
    );
  }

  Widget _statusChip(String label, Color color) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(AppTheme.radiusFull),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 10,
          fontWeight: FontWeight.w600,
          color: color,
        ),
      ),
    );
  }
}
