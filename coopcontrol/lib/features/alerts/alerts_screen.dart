import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/theme/app_theme.dart';
import '../../core/notifications/notification_service.dart';
import '../../core/supabase/supabase_client.dart';
import '../../data/models/app_alert.dart';
import '../../data/repositories/alert_repository.dart';
import '../../data/repositories/mock/mock_alert_repository.dart';
import '../../data/repositories/supabase/supabase_alert_repository.dart';
import '../../data/models/device_state.dart';
import '../../data/models/feed_schedule.dart';
import '../home/dashboard_controller.dart';
import '../home/dashboard_widgets.dart';

// Providers
final alertRepositoryProvider = Provider<AlertRepository>((ref) {
  final supabase = SupabaseClient.client;
  final deviceId = ref.watch(pairedDeviceIdProvider);
  if (supabase != null && deviceId != null && deviceId.isNotEmpty) {
    final repo = SupabaseAlertRepository(
      client: supabase.client,
      deviceId: deviceId,
    );
    ref.onDispose(repo.dispose);
    return repo;
  }
  final repo = MockAlertRepository();
  ref.onDispose(repo.dispose);
  return repo;
});

final alertsProvider = StreamProvider<List<AppAlert>>((ref) {
  final repository = ref.watch(alertRepositoryProvider);
  return repository.alertsStream.map((alerts) {
    for (final alert in alerts) {
      NotificationService.instance.notifyAlert(alert);
    }
    return alerts;
  });
});

final unreadCountProvider = StreamProvider<int>((ref) {
  final repository = ref.watch(alertRepositoryProvider);
  return repository.unreadCountStream;
});

class AlertsScreen extends ConsumerStatefulWidget {
  const AlertsScreen({super.key});

  @override
  ConsumerState<AlertsScreen> createState() => _AlertsScreenState();
}

class _AlertsScreenState extends ConsumerState<AlertsScreen> {
  /// Filter values: all | unread | critical | warning
  String _filter = 'all';

  /// Last alert list seen from the Realtime stream or a successful manual
  /// refresh — keeps alerts visible if the stream disconnects or a pull
  /// fails while offline.
  List<AppAlert>? _cachedAlerts;

  @override
  Widget build(BuildContext context) {
    final alertsAsync = ref.watch(alertsProvider);
    final unreadCountAsync = ref.watch(unreadCountProvider);

    // Mirror each new stream emission into the cache so it survives stream
    // errors/disconnects. Manual refreshes update the same cache, so the
    // freshest source wins without a stale retained stream value masking it.
    ref.listen(alertsProvider, (_, next) {
      next.whenData((alerts) => _cachedAlerts = alerts);
    });
    final visibleAlerts = _cachedAlerts ?? alertsAsync.valueOrNull;
    final unread = unreadCountAsync.valueOrNull ?? 0;

    return Scaffold(
      body: SafeArea(
        child: Column(
          children: [
            _buildHeader(unread),
            Expanded(
              child: RefreshIndicator(
                onRefresh: _handleRefresh,
                child: _buildRefreshableBody(
                  context,
                  ref,
                  alertsAsync,
                  visibleAlerts,
                  unreadCountAsync,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  // ------------------------------------------------------------------
  // Header: title + unread chip + mark-all-read + filter pills
  // ------------------------------------------------------------------

  Widget _buildHeader(int unread) {
    return Container(
      decoration: const BoxDecoration(
        color: AppTheme.surface,
        border: Border(bottom: BorderSide(color: AppTheme.outlineVariant)),
      ),
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 12),
      child: Column(
        children: [
          Row(
            children: [
              const Expanded(
                child: Text(
                  'Alerts',
                  style: TextStyle(
                    fontSize: 22,
                    height: 28 / 22,
                    fontWeight: FontWeight.w700,
                    color: AppTheme.onSurface,
                  ),
                ),
              ),
              if (unread > 0)
                Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: AppChip(
                    label: '$unread unread',
                    tone: AppChipTone.critical,
                  ),
                ),
              TextButton(
                onPressed: () {
                  ref.read(alertRepositoryProvider).markAllAsRead();
                },
                style: TextButton.styleFrom(
                  foregroundColor: AppTheme.primary,
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  minimumSize: const Size(0, 36),
                  textStyle: const TextStyle(
                    fontSize: 12,
                    height: 16 / 12,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                child: const Text('Mark all read'),
              ),
            ],
          ),
          const SizedBox(height: AppTheme.spaceSm),
          Row(
            children: [
              _filterPill('All', 'all'),
              const SizedBox(width: 8),
              _filterPill('Unread', 'unread'),
              const SizedBox(width: 8),
              _filterPill('Critical', 'critical'),
              const SizedBox(width: 8),
              _filterPill('Warnings', 'warning'),
            ],
          ),
        ],
      ),
    );
  }

  Widget _filterPill(String label, String value) {
    final selected = _filter == value;
    return GestureDetector(
      onTap: () => setState(() => _filter = value),
      child: Container(
        height: 36,
        padding: const EdgeInsets.symmetric(horizontal: 16),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: selected ? AppTheme.primary : AppTheme.surface,
          borderRadius: BorderRadius.circular(AppTheme.radiusFull),
          border: Border.all(
            color: selected ? AppTheme.primary : AppTheme.outlineStrong,
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 12,
            height: 16 / 12,
            fontWeight: FontWeight.w600,
            color: selected ? AppTheme.onPrimary : AppTheme.onSurface,
          ),
        ),
      ),
    );
  }

  /// Pull-to-refresh: one-shot REST fetch of the alerts table. On success
  /// the cached list updates immediately (notifications dedupe by id) and an
  /// errored Realtime stream is re-subscribed. Offline/timeout failures are
  /// swallowed — cached alerts remain visible.
  Future<void> _handleRefresh() async {
    try {
      final fresh = await ref
          .read(alertRepositoryProvider)
          .getAlerts()
          .timeout(const Duration(seconds: 6));
      if (!mounted) return;
      for (final alert in fresh) {
        NotificationService.instance.notifyAlert(alert);
      }
      setState(() => _cachedAlerts = fresh);
      if (ref.read(alertsProvider).hasError) {
        ref.invalidate(alertsProvider);
      }
    } catch (_) {}
  }

  /// Every branch renders inside a scrollable so pull-to-refresh works in
  /// loading, error, empty, and populated states alike.
  Widget _buildRefreshableBody(
    BuildContext context,
    WidgetRef ref,
    AsyncValue<List<AppAlert>> alertsAsync,
    List<AppAlert>? alerts,
    AsyncValue<int> unreadCountAsync,
  ) {
    if (alerts != null) {
      return _buildContent(context, ref, alerts, unreadCountAsync);
    }
    return LayoutBuilder(
      builder: (context, constraints) {
        return SingleChildScrollView(
          physics: const AlwaysScrollableScrollPhysics(),
          child: ConstrainedBox(
            constraints: BoxConstraints(minHeight: constraints.maxHeight),
            child: Center(
              child: alertsAsync.isLoading
                  ? const CircularProgressIndicator()
                  : Text('Error: ${alertsAsync.error}'),
            ),
          ),
        );
      },
    );
  }

  Widget _buildContent(
    BuildContext context,
    WidgetRef ref,
    List<AppAlert> alerts,
    AsyncValue<int> unreadCountAsync,
  ) {
    final filteredAlerts = _filterAlerts(alerts);

    return SingleChildScrollView(
      physics: const AlwaysScrollableScrollPhysics(),
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 24),
      child: filteredAlerts.isEmpty
          ? _buildEmptyState(context)
          : _buildAlertListCard(context, ref, filteredAlerts),
    );
  }

  List<AppAlert> _filterAlerts(List<AppAlert> alerts) {
    switch (_filter) {
      case 'unread':
        return alerts.where((a) => !a.read).toList();
      case 'critical':
        return alerts.where((a) => a.severity == AlertSeverity.critical).toList();
      case 'warning':
        return alerts
            .where((a) => a.severity == AlertSeverity.warning)
            .toList();
      default:
        return alerts;
    }
  }

  // ------------------------------------------------------------------
  // Alert list: single white card, 1px dividers (reference layout)
  // ------------------------------------------------------------------

  Widget _buildAlertListCard(
    BuildContext context,
    WidgetRef ref,
    List<AppAlert> alerts,
  ) {
    return Container(
      decoration: BoxDecoration(
        color: AppTheme.surface,
        borderRadius: BorderRadius.circular(AppTheme.radiusLg),
        border: Border.all(color: AppTheme.outlineVariant),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        children: [
          for (var i = 0; i < alerts.length; i++) ...[
            if (i > 0) const Divider(height: 1),
            _AlertRow(alert: alerts[i]),
          ],
        ],
      ),
    );
  }

  Widget _buildEmptyState(BuildContext context) {
    final deviceState = ref.watch(dashboardStateProvider);
    final schedules = ref.watch(feedScheduleControllerProvider).schedules;

    final feedSiloText = deviceState.hopperPercent != null
        ? '${deviceState.hopperPercent!.clamp(0, 100).round()}%'
        : (deviceState.hopperValid == false ? 'ERROR' : '--');

    final waterTankText = switch (deviceState.reservoirState) {
      ReservoirState.waterAvailable => 'OK',
      ReservoirState.reservoirEmpty => 'EMPTY',
      ReservoirState.unknown => '--',
    };

    final enabledSchedules = schedules.where((s) => s.enabled).toList();
    String nextFeedText = 'None';
    if (enabledSchedules.isNotEmpty) {
      final next = FeedSchedule.nextOccurrenceAmong(
        enabledSchedules,
        DateTime.now(),
      );
      if (next != null) {
        nextFeedText =
            '${next.hour.toString().padLeft(2, '0')}:${next.minute.toString().padLeft(2, '0')}';
      }
    }

    return Container(
      padding: const EdgeInsets.all(AppTheme.spaceXl),
      decoration: BoxDecoration(
        color: AppTheme.surface,
        borderRadius: BorderRadius.circular(AppTheme.radiusLg),
        border: Border.all(color: AppTheme.outlineVariant),
      ),
      child: Column(
        children: [
          Stack(
            alignment: Alignment.center,
            children: [
              Container(
                width: 112,
                height: 112,
                decoration: BoxDecoration(
                  color: AppTheme.primaryFixed.withValues(alpha: 0.3),
                  shape: BoxShape.circle,
                ),
              ),
              Container(
                width: 80,
                height: 80,
                decoration: BoxDecoration(
                  color: AppTheme.primaryContainer,
                  shape: BoxShape.circle,
                ),
                child: const Icon(
                  Icons.check,
                  color: AppTheme.onPrimary,
                  size: 40,
                ),
              ),
              Positioned(
                top: -4,
                right: -4,
                child: Container(
                  width: 32,
                  height: 32,
                  decoration: BoxDecoration(
                    color: AppTheme.tertiaryFixed,
                    borderRadius: BorderRadius.circular(AppTheme.radiusFull),
                  ),
                  child: const Icon(
                    Icons.eco,
                    color: AppTheme.tertiary,
                    size: 18,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: AppTheme.spaceMd),
          Container(
            padding: const EdgeInsets.symmetric(
              horizontal: AppTheme.spaceSm,
              vertical: 4,
            ),
            decoration: BoxDecoration(
              color: AppTheme.onPrimaryContainer.withValues(alpha: 0.4),
              borderRadius: BorderRadius.circular(AppTheme.radiusFull),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 6,
                  height: 6,
                  decoration: BoxDecoration(
                    color: AppTheme.primary,
                    shape: BoxShape.circle,
                  ),
                ),
                const SizedBox(width: 6),
                const Text(
                  'Coop Tranquil & Balanced',
                  style: TextStyle(
                    fontSize: 10,
                    fontWeight: FontWeight.w500,
                    letterSpacing: 1.0,
                    color: AppTheme.primary,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: AppTheme.spaceSm),
          const Text(
            'All good! No alerts.',
            style: TextStyle(
              fontSize: 20,
              fontWeight: FontWeight.w400,
              color: AppTheme.onSurface,
            ),
          ),
          const SizedBox(height: 4),
          const Text(
            'Your feed hopper, water reservoir, and automated schedules are running smoothly.',
            style: TextStyle(fontSize: 14, color: AppTheme.onSurfaceVariant),
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: AppTheme.spaceLg),
          Container(
            padding: const EdgeInsets.all(AppTheme.spaceMd),
            decoration: BoxDecoration(
              color: AppTheme.surfaceContainerLow,
              borderRadius: BorderRadius.circular(AppTheme.radiusMd),
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceAround,
              children: [
                Column(
                  children: [
                    Text(
                      feedSiloText,
                      style: const TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w400,
                        color: AppTheme.primary,
                      ),
                    ),
                    const Text(
                      'Feed Silo',
                      style: TextStyle(
                        fontSize: 10,
                        fontWeight: FontWeight.w500,
                        letterSpacing: 1.0,
                        color: AppTheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
                Container(width: 1, height: 32, color: AppTheme.outlineVariant),
                Column(
                  children: [
                    Text(
                      waterTankText,
                      style: const TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w400,
                        color: AppTheme.secondary,
                      ),
                    ),
                    const Text(
                      'Water Tank',
                      style: TextStyle(
                        fontSize: 10,
                        fontWeight: FontWeight.w500,
                        letterSpacing: 1.0,
                        color: AppTheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
                Container(width: 1, height: 32, color: AppTheme.outlineVariant),
                Column(
                  children: [
                    Text(
                      nextFeedText,
                      style: const TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w400,
                        color: AppTheme.onSurface,
                      ),
                    ),
                    const Text(
                      'Next Feed',
                      style: TextStyle(
                        fontSize: 10,
                        fontWeight: FontWeight.w500,
                        letterSpacing: 1.0,
                        color: AppTheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// One alert row inside the divided list card. Unread rows sit on the card
/// surface with semibold titles; read rows drop to the page background with
/// muted text — matching the reference read/unread treatment.
class _AlertRow extends ConsumerWidget {
  final AppAlert alert;

  const _AlertRow({required this.alert});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final a = alert;
    final (chipLabel, chipTone) = switch (a.severity) {
      AlertSeverity.critical => ('CRITICAL', AppChipTone.critical),
      AlertSeverity.warning => ('WARNING', AppChipTone.warning),
      AlertSeverity.info => ('INFO', AppChipTone.cloud),
    };
    final dotColor = switch (a.severity) {
      AlertSeverity.critical => AppTheme.error,
      AlertSeverity.warning => AppTheme.primary,
      AlertSeverity.info => AppTheme.secondary,
    };

    return Container(
      color: a.read ? AppTheme.background : AppTheme.surface,
      padding: const EdgeInsets.all(AppTheme.spaceLg),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Text(
                  _alertTitle(a.type),
                  style: TextStyle(
                    fontSize: 16,
                    height: 22 / 16,
                    fontWeight: a.read ? FontWeight.w500 : FontWeight.w700,
                    color: a.read
                        ? AppTheme.onSurfaceVariant
                        : AppTheme.onSurface,
                  ),
                ),
              ),
              const SizedBox(width: AppTheme.spaceSm),
              AppChip(label: chipLabel, tone: chipTone),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            a.message,
            style: const TextStyle(
              fontSize: 14,
              height: 20 / 14,
              color: AppTheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: AppTheme.spaceXs),
          Row(
            children: [
              if (!a.read)
                Container(
                  width: 6,
                  height: 6,
                  margin: const EdgeInsets.only(right: 6),
                  decoration: BoxDecoration(
                    color: dotColor,
                    shape: BoxShape.circle,
                  ),
                ),
              Expanded(
                child: Text(
                  '${_formatStamp(a.createdAt)} · ${_alertCategory(a.type)}',
                  style: const TextStyle(
                    fontSize: 12,
                    height: 16 / 12,
                    color: AppTheme.onSurfaceVariant,
                  ),
                ),
              ),
              if (!a.read)
                TextButton(
                  onPressed: () {
                    ref.read(alertRepositoryProvider).markAsRead(a.id);
                  },
                  style: TextButton.styleFrom(
                    foregroundColor: AppTheme.primary,
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    minimumSize: const Size(0, 32),
                    textStyle: const TextStyle(
                      fontSize: 12,
                      height: 16 / 12,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  child: const Text('Acknowledge'),
                ),
            ],
          ),
        ],
      ),
    );
  }

  static String _alertTitle(AlertType type) => switch (type) {
    AlertType.hopperLow => 'Low Hopper Feed Level',
    AlertType.hopperEmpty => 'Feed Hopper Empty',
    AlertType.reservoirLow => 'Reservoir Low',
    AlertType.feedingCompleted => 'Feeding Completed',
    AlertType.feedingFailed => 'Feeding Failed',
    AlertType.feedingTimeout => 'Feeding Timeout',
    AlertType.pumpTimeout => 'Pump Timeout',
    AlertType.sensorError => 'Sensor Error',
    AlertType.deviceOffline => 'Device Offline',
    AlertType.deviceOnline => 'Device Online',
  };

  static String _alertCategory(AlertType type) => switch (type) {
    AlertType.hopperLow ||
    AlertType.hopperEmpty => 'Feed Hopper',
    AlertType.reservoirLow => 'Main Reservoir',
    AlertType.feedingCompleted ||
    AlertType.feedingFailed ||
    AlertType.feedingTimeout => 'Feed Auger',
    AlertType.pumpTimeout => 'Water Pump',
    AlertType.sensorError => 'Sensors',
    AlertType.deviceOffline ||
    AlertType.deviceOnline => 'Device',
  };

  /// "Today, 6:42 PM" / "Yesterday, 7:30 AM" / "Dec 10, 6:42 PM".
  static String _formatStamp(DateTime dt) {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final day = DateTime(dt.year, dt.month, dt.day);
    final h12 = dt.hour % 12 == 0 ? 12 : dt.hour % 12;
    final mm = dt.minute.toString().padLeft(2, '0');
    final time = '$h12:$mm ${dt.hour < 12 ? 'AM' : 'PM'}';
    final diff = today.difference(day).inDays;
    if (diff == 0) return 'Today, $time';
    if (diff == 1) return 'Yesterday, $time';
    const months = [
      'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
      'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
    ];
    return '${months[dt.month - 1]} ${dt.day}, $time';
  }
}
