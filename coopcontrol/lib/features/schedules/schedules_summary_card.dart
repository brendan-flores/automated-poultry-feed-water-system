import 'package:flutter/material.dart';

import '../../app/theme/app_theme.dart';
import '../../data/models/feed_schedule.dart';
import '../home/dashboard_controller.dart';
import '../home/dashboard_widgets.dart';

/// Home-screen summary of the onboard feeding schedules: the schedule rows
/// (time, label, portion) plus the next upcoming feed and an Edit shortcut.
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

  /// Time-of-day icon matching the reference rows.
  static IconData timeIcon(int hour) {
    if (hour >= 5 && hour < 12) return Icons.wb_sunny;
    if (hour >= 12 && hour < 17) return Icons.light_mode;
    return Icons.nights_stay;
  }

  @override
  Widget build(BuildContext context) {
    final next = nextFeed(state);
    final schedules = state.schedules;

    final enabled = schedules.where((s) => s.enabled).length;

    return DashboardCard(
      padding: const EdgeInsets.all(AppTheme.spaceLg),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  schedules.isEmpty
                      ? 'No schedules set'
                      : enabled == schedules.length
                      ? '$enabled '
                            'schedule${enabled == 1 ? '' : 's'} active'
                      : '$enabled of ${schedules.length} schedules active',
                  style: const TextStyle(
                    fontSize: 14,
                    height: 20 / 14,
                    fontWeight: FontWeight.w600,
                    color: AppTheme.onSurface,
                  ),
                ),
              ),
              _syncChip(state.syncStatus),
            ],
          ),
          if (schedules.isNotEmpty) ...[
            const SizedBox(height: AppTheme.spaceMd),
            ...schedules.map(_buildRow),
          ],
          Container(
            margin: const EdgeInsets.only(top: AppTheme.spaceMd),
            padding: const EdgeInsets.only(top: AppTheme.spaceMd),
            decoration: const BoxDecoration(
              border: Border(top: BorderSide(color: AppTheme.outlineVariant)),
            ),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    next == null
                        ? 'Next: —'
                        : 'Next: ${next.$1.hour % 12 == 0 ? 12 : next.$1.hour % 12}:'
                              '${next.$1.minute.toString().padLeft(2, '0')} '
                              '${next.$1.hour < 12 ? 'AM' : 'PM'} '
                              '(${next.$2.portionLabel})',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 12,
                      height: 16 / 12,
                      color: AppTheme.onSurfaceVariant,
                    ),
                  ),
                ),
                const SizedBox(width: AppTheme.spaceSm),
                OutlinedButton.icon(
                  onPressed: onTap,
                  icon: const Icon(Icons.edit, size: 18),
                  label: const Text('Edit'),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: AppTheme.onSurface,
                    backgroundColor: AppTheme.surface,
                    side: const BorderSide(color: AppTheme.outlineStrong),
                    minimumSize: const Size(0, 40),
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    textStyle: const TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                    ),
                    shape: const StadiumBorder(),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _syncChip(FeedScheduleSyncStatus status) {
    return switch (status) {
      FeedScheduleSyncStatus.pendingLanSync => const AppChip(
        label: 'Pending LAN Sync',
        tone: AppChipTone.warning,
        icon: Icons.cloud_off,
      ),
      FeedScheduleSyncStatus.syncing => const AppChip(
        label: 'Syncing…',
        tone: AppChipTone.cloud,
        icon: Icons.sync,
      ),
      FeedScheduleSyncStatus.error => const AppChip(
        label: 'Sync Error',
        tone: AppChipTone.critical,
        icon: Icons.error_outline,
      ),
      FeedScheduleSyncStatus.synced => const AppChip(
        label: 'Synced to ESP32',
        tone: AppChipTone.good,
        icon: Icons.check_circle_outline,
      ),
    };
  }

  Widget _buildRow(FeedSchedule s) {
    final dimmed = !s.enabled;
    return Container(
      margin: const EdgeInsets.only(bottom: AppTheme.spaceSm),
      padding: const EdgeInsets.symmetric(
        horizontal: AppTheme.spaceMd,
        vertical: AppTheme.spaceMd,
      ),
      decoration: BoxDecoration(
        color: AppTheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(AppTheme.radiusMd),
      ),
      child: Row(
        children: [
          Icon(
            timeIcon(s.hour),
            size: 20,
            color: dimmed ? AppTheme.onSurfaceVariant : AppTheme.primary,
          ),
          const SizedBox(width: AppTheme.spaceSm),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  s.shortTime,
                  style: TextStyle(
                    fontSize: 16,
                    height: 22 / 16,
                    fontWeight: FontWeight.w700,
                    color: dimmed
                        ? AppTheme.onSurfaceVariant
                        : AppTheme.onSurface,
                  ),
                ),
                Text(
                  s.label.isNotEmpty ? s.label : s.daysSummary,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 12,
                    height: 16 / 12,
                    color: AppTheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: AppTheme.spaceSm),
          Container(
            padding: const EdgeInsets.symmetric(
              horizontal: AppTheme.spaceMd,
              vertical: 4,
            ),
            decoration: BoxDecoration(
              color: AppTheme.surface,
              borderRadius: BorderRadius.circular(AppTheme.radiusFull),
              border: Border.all(color: AppTheme.outlineStrong),
            ),
            child: Text(
              _portionKg(s),
              style: TextStyle(
                fontSize: 12,
                height: 16 / 12,
                fontWeight: FontWeight.w600,
                color: dimmed
                    ? AppTheme.onSurfaceVariant
                    : AppTheme.onSurface,
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// "0.12 kg" style portion label (reference uses kg on this card).
  static String _portionKg(FeedSchedule s) {
    final kg = s.portionGrams / 1000;
    final text = kg == kg.roundToDouble()
        ? kg.toStringAsFixed(0)
        : kg.toStringAsFixed(2);
    return '$text kg';
  }
}
