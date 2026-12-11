import 'package:flutter/material.dart';

import '../../app/theme/app_theme.dart';
import '../../data/models/feed_schedule.dart';
import '../home/dashboard_controller.dart';
import '../home/dashboard_widgets.dart';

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
    final nextLabel = next?.$2.label.trim() ?? '';

    final (badgeLabel, badgeColor, badgeIcon) = switch (schedState.syncStatus) {
      FeedScheduleSyncStatus.synced => (
        'Synced to ESP32',
        AppTheme.primary,
        Icons.cloud_done,
      ),
      FeedScheduleSyncStatus.pendingLanSync => (
        'Pending LAN Sync',
        AppTheme.secondary,
        Icons.cloud_off,
      ),
      FeedScheduleSyncStatus.syncing => (
        'Syncing…',
        AppTheme.primary,
        Icons.sync,
      ),
      FeedScheduleSyncStatus.error => (
        'Sync Error',
        AppTheme.error,
        Icons.error_outline,
      ),
    };

    return Material(
      color: Colors.transparent,
      child: InkWell(
        borderRadius: BorderRadius.circular(AppTheme.radiusLg),
        onTap: onTap,
        child: DashboardSensorCard(
          icon: Icons.schedule,
          title: 'Feeding Schedules',
          subtitle: 'ESP32 onboard scheduler',
          statusChip: DashboardStatusChip(
            label: badgeLabel,
            color: badgeColor,
            icon: badgeIcon,
          ),
          metrics: [
            DashboardMetric(
              label: 'Schedules',
              value: countLabel(schedState),
              emphasized: true,
            ),
            DashboardMetric(
              label: 'Next feed',
              value: next == null ? '—' : formatFeedTime(next.$1),
            ),
            if (next != null)
              DashboardMetric(
                label: 'Next portion',
                value: next.$2.portionLabel,
              ),
            if (nextLabel.isNotEmpty)
              DashboardMetric(label: 'Feed label', value: nextLabel),
          ],
          footer: const [
            Text(
              'Runs on the ESP32 clock — works without the app',
              style: TextStyle(fontSize: 11, color: AppTheme.onSurfaceVariant),
            ),
          ],
        ),
      ),
    );
  }
}
