import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/theme/app_theme.dart';
import '../../core/widgets/app_toast.dart';
import '../../data/models/feed_schedule.dart';
import '../home/dashboard_controller.dart';

/// Onboard feeding schedules: view/edit the up-to-8 schedule list stored on
/// the phone and synced to the ESP32 over LAN (`/v1/schedules`). Schedules
/// fire autonomously on the board's NTP-synced clock even when the app is
/// disconnected. UI follows the legacy Schedule screen design.
class SchedulesScreen extends ConsumerWidget {
  const SchedulesScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final state = ref.watch(feedScheduleControllerProvider);

    return Scaffold(
      body: SafeArea(
        child: RefreshIndicator(
          onRefresh: () => ref
              .read(feedScheduleControllerProvider.notifier)
              .refreshFromEsp32(),
          child: SingleChildScrollView(
            physics: const AlwaysScrollableScrollPhysics(),
            padding: const EdgeInsets.all(AppTheme.spaceMd),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _buildStatusBanner(state),
                if (state.esp32TimeSynced == false ||
                    state.syncStatus != FeedScheduleSyncStatus.synced)
                  const SizedBox(height: AppTheme.spaceSm),
                const SizedBox(height: AppTheme.spaceMd),
                _buildHeader(context, state),
                const SizedBox(height: AppTheme.spaceMd),
                _buildSummaryBanner(state),
                const SizedBox(height: AppTheme.spaceLg),
                if (state.schedules.isEmpty)
                  _buildEmptyState()
                else
                  ...state.schedules.map(
                    (s) => _buildScheduleCard(context, ref, s),
                  ),
                const SizedBox(height: 100), // room for FAB
              ],
            ),
          ),
        ),
      ),
      floatingActionButton: FloatingActionButton(
        onPressed: state.schedules.length >= FeedSchedule.maxCount
            ? () => AppToast.showError(
                context,
                'Maximum of ${FeedSchedule.maxCount} schedules reached',
              )
            : () => _showEditSheet(context, ref, null),
        backgroundColor: AppTheme.primaryContainer,
        foregroundColor: AppTheme.onPrimary,
        tooltip: 'Add Schedule',
        child: const Icon(Icons.add),
      ),
    );
  }

  // ------------------------------------------------------------------
  // Header + summary banner (legacy Schedule screen layout)
  // ------------------------------------------------------------------

  Widget _buildHeader(BuildContext context, FeedScheduleState state) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Feeding Schedule',
              style: TextStyle(
                fontSize: 24,
                fontWeight: FontWeight.w400,
                color: AppTheme.onSurface,
              ),
            ),
          ],
        ),
        Container(
          width: 40,
          height: 40,
          decoration: BoxDecoration(
            color: AppTheme.surfaceContainerHigh,
            borderRadius: BorderRadius.circular(AppTheme.radiusFull),
          ),
          child: Icon(
            state.esp32TimeSynced == true ? Icons.cloud_done : Icons.cloud_off,
            color: state.esp32TimeSynced == true
                ? AppTheme.primary
                : AppTheme.onSurfaceVariant,
            size: 24,
          ),
        ),
      ],
    );
  }

  Widget _buildSummaryBanner(FeedScheduleState state) {
    final enabled = state.schedules.where((s) => s.enabled).toList();
    // Sum the portion of every enabled schedule — an approximation since
    // days_mask may not fire every day, but matches the legacy banner.
    final totalPortion = enabled.fold<double>(
      0,
      (sum, s) => sum + s.portionGrams,
    );
    final portionText = totalPortion == totalPortion.roundToDouble()
        ? '${totalPortion.round()}'
        : totalPortion.toStringAsFixed(1);

    return Container(
      padding: const EdgeInsets.all(AppTheme.spaceMd),
      decoration: BoxDecoration(
        color: AppTheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(AppTheme.radiusMd),
      ),
      child: Row(
        children: [
          Container(
            width: 32,
            height: 32,
            decoration: BoxDecoration(
              color: AppTheme.primary.withValues(alpha: 0.1),
              borderRadius: BorderRadius.circular(AppTheme.radiusSm),
            ),
            child: const Icon(Icons.grain, color: AppTheme.primary, size: 20),
          ),
          const SizedBox(width: AppTheme.spaceSm),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Daily Allocation',
                  style: TextStyle(
                    fontSize: 10,
                    fontWeight: FontWeight.w500,
                    letterSpacing: 1.0,
                    color: AppTheme.onSurfaceVariant,
                  ),
                ),
                Text(
                  'Total: $portionText g / feed • ${enabled.length} feedings',
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    color: AppTheme.onSurface,
                  ),
                ),
              ],
            ),
          ),
          Container(
            padding: const EdgeInsets.symmetric(
              horizontal: AppTheme.spaceSm,
              vertical: 4,
            ),
            decoration: BoxDecoration(
              color: AppTheme.primaryFixed,
              borderRadius: BorderRadius.circular(AppTheme.radiusFull),
            ),
            child: Text(
              '${enabled.length} Active',
              style: TextStyle(fontSize: 12, color: AppTheme.onPrimaryFixed),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildEmptyState() {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(AppTheme.spaceLg),
      decoration: BoxDecoration(
        color: AppTheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(AppTheme.radiusLg),
      ),
      child: const Column(
        children: [
          Icon(Icons.schedule, size: 40, color: AppTheme.onSurfaceVariant),
          SizedBox(height: AppTheme.spaceSm),
          Text(
            'No feeding schedules yet',
            style: TextStyle(fontWeight: FontWeight.w600),
          ),
          SizedBox(height: 4),
          Text(
            'Tap + to add one. Schedules run on the ESP32 clock even '
            'when this app is closed.',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 12, color: AppTheme.onSurfaceVariant),
          ),
        ],
      ),
    );
  }

  // ------------------------------------------------------------------
  // Status banners + sync bar
  // ------------------------------------------------------------------

  Widget _buildStatusBanner(FeedScheduleState state) {
    // ESP32 NTP clock warning — schedules cannot fire without synced time.
    if (state.esp32TimeSynced == false) {
      return _banner(
        icon: Icons.schedule,
        color: AppTheme.error,
        title: 'ESP32 clock not synced',
        body:
            'The board has not received NTP time${state.esp32CurrentTime != null && state.esp32CurrentTime!.isNotEmpty ? ' (last seen ${state.esp32CurrentTime})' : ''}. '
            'Schedules are stored but will not fire until Wi-Fi/NTP sync completes.',
      );
    }

    switch (state.syncStatus) {
      case FeedScheduleSyncStatus.pendingLanSync:
        return _banner(
          icon: Icons.cloud_off,
          color: AppTheme.secondary,
          title: 'Pending LAN Sync',
          body:
              'Changes are saved on this phone and will upload automatically '
              'the next time the ESP32 is reachable on Wi-Fi.',
        );
      case FeedScheduleSyncStatus.syncing:
        return _banner(
          icon: Icons.sync,
          color: AppTheme.primary,
          title: 'Syncing to ESP32…',
          body: 'Uploading the schedule list over LAN.',
        );
      case FeedScheduleSyncStatus.error:
        return _banner(
          icon: Icons.error_outline,
          color: AppTheme.error,
          title: 'Sync failed',
          body: state.syncError ?? 'Unknown error — will retry on reconnect.',
        );
      case FeedScheduleSyncStatus.synced:
        return const SizedBox.shrink();
    }
  }

  Widget _banner({
    required IconData icon,
    required Color color,
    required String title,
    required String body,
  }) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(AppTheme.spaceMd),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(AppTheme.radiusLg),
        border: Border.all(color: color.withValues(alpha: 0.35)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, color: color, size: 22),
          const SizedBox(width: AppTheme.spaceSm),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: color,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  body,
                  style: const TextStyle(
                    fontSize: 12,
                    color: AppTheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  // ------------------------------------------------------------------
  // Schedule cards (legacy design)
  // ------------------------------------------------------------------

  Widget _buildScheduleCard(
    BuildContext context,
    WidgetRef ref,
    FeedSchedule s,
  ) {
    final dimmed = !s.enabled;
    return GestureDetector(
      onTap: () => _showEditSheet(context, ref, s),
      child: Container(
        margin: const EdgeInsets.only(bottom: AppTheme.spaceMd),
        padding: const EdgeInsets.all(AppTheme.spaceLg),
        decoration: BoxDecoration(
          color: AppTheme.surfaceContainerLowest,
          borderRadius: BorderRadius.circular(AppTheme.radiusLg),
        ),
        child: Column(
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Icon(
                          _getTimeIcon(s.hour),
                          color: dimmed
                              ? AppTheme.onSurfaceVariant
                              : _getTimeIconColor(s.hour),
                          size: 18,
                        ),
                        const SizedBox(width: 4),
                        Text(
                          s.label.isNotEmpty ? s.label : _getTimeLabel(s.hour),
                          style: TextStyle(
                            fontSize: 10,
                            fontWeight: FontWeight.w500,
                            letterSpacing: 1.0,
                            color: AppTheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.baseline,
                      textBaseline: TextBaseline.alphabetic,
                      children: [
                        Text(
                          s.hour % 12 == 0 ? '12' : '${s.hour % 12}',
                          style: TextStyle(
                            fontSize: 32,
                            fontWeight: FontWeight.w400,
                            color: dimmed
                                ? AppTheme.onSurfaceVariant
                                : AppTheme.onSurface,
                          ),
                        ),
                        Text(
                          ':${s.minute.toString().padLeft(2, '0')} '
                          '${s.hour >= 12 ? 'PM' : 'AM'}',
                          style: TextStyle(
                            fontSize: 16,
                            color: AppTheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
                Switch(
                  value: s.enabled,
                  onChanged: (value) => ref
                      .read(feedScheduleControllerProvider.notifier)
                      .setScheduleEnabled(s.id, value),
                ),
              ],
            ),
            const SizedBox(height: AppTheme.spaceSm),
            // Weekday pills S M T W T F S
            Row(
              children: [
                for (var d = 0; d < 7; d++)
                  Padding(
                    padding: const EdgeInsets.only(right: 6),
                    child: _dayPill(d, s.hasDay(d), s.enabled),
                  ),
              ],
            ),
            const SizedBox(height: AppTheme.spaceMd),
            Padding(
              padding: const EdgeInsets.only(top: AppTheme.spaceSm),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: AppTheme.spaceSm,
                      vertical: 6,
                    ),
                    decoration: BoxDecoration(
                      color: AppTheme.primary.withValues(alpha: 0.1),
                      borderRadius: BorderRadius.circular(AppTheme.radiusFull),
                    ),
                    child: Row(
                      children: [
                        const Icon(
                          Icons.scale,
                          color: AppTheme.primary,
                          size: 16,
                        ),
                        const SizedBox(width: 6),
                        Text(
                          'Portion: ${s.portionLabel}',
                          style: const TextStyle(
                            fontSize: 12,
                            color: AppTheme.primary,
                          ),
                        ),
                      ],
                    ),
                  ),
                  Row(
                    children: [
                      Text(
                        'Tap to adjust',
                        style: TextStyle(
                          fontSize: 12,
                          color: AppTheme.onSurfaceVariant,
                        ),
                      ),
                      const SizedBox(width: 4),
                      const Icon(
                        Icons.chevron_right,
                        color: AppTheme.onSurfaceVariant,
                        size: 16,
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _dayPill(int wday, bool active, bool enabled) {
    final color = active && enabled ? AppTheme.primary : AppTheme.outline;
    return Container(
      width: 30,
      height: 30,
      decoration: BoxDecoration(
        color: active && enabled
            ? AppTheme.primary.withValues(alpha: 0.15)
            : AppTheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(AppTheme.radiusSm),
      ),
      alignment: Alignment.center,
      child: Text(
        FeedSchedule.dayLetters[wday],
        style: TextStyle(
          fontSize: 12,
          fontWeight: FontWeight.w600,
          color: color,
        ),
      ),
    );
  }

  // ------------------------------------------------------------------
  // Edit sheet (legacy design, FeedSchedule-backed)
  // ------------------------------------------------------------------

  void _showEditSheet(BuildContext context, WidgetRef ref, FeedSchedule? s) {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (sheetContext) => _FeedScheduleEditSheet(
        schedule: s,
        onSave: (saved) async {
          final ctrl = ref.read(feedScheduleControllerProvider.notifier);
          try {
            if (s == null) {
              await ctrl.addSchedule(saved);
            } else {
              await ctrl.updateSchedule(saved);
            }
            if (!context.mounted) return;
            _showSyncOutcome(context, ref, 'Schedule saved');
            if (sheetContext.mounted) Navigator.pop(sheetContext);
          } catch (e) {
            if (context.mounted) {
              AppToast.showError(context, 'Failed to save schedule: $e');
            }
          }
        },
        onDelete: s == null
            ? null
            : () async {
                try {
                  await ref
                      .read(feedScheduleControllerProvider.notifier)
                      .deleteSchedule(s.id);
                  if (!context.mounted) return;
                  _showSyncOutcome(context, ref, 'Schedule deleted');
                  if (sheetContext.mounted) Navigator.pop(sheetContext);
                } catch (e) {
                  if (context.mounted) {
                    AppToast.showError(context, 'Failed to delete: $e');
                  }
                }
              },
      ),
    );
  }

  /// Toast reflecting the post-edit sync outcome: the local edit is
  /// always kept — a failed PUT only means it stays queued for LAN sync.
  void _showSyncOutcome(BuildContext context, WidgetRef ref, String action) {
    if (!context.mounted) return;
    final s = ref.read(feedScheduleControllerProvider);
    switch (s.syncStatus) {
      case FeedScheduleSyncStatus.error:
        AppToast.showError(
          context,
          '$action on this phone — ESP32 sync failed: '
          '${s.syncError ?? 'unknown error'}. Will retry on reconnect.',
        );
      case FeedScheduleSyncStatus.pendingLanSync:
        AppToast.show(
          context,
          '$action on this phone — will sync to the ESP32 on next LAN connect.',
        );
      case FeedScheduleSyncStatus.syncing:
        AppToast.show(context, '$action — syncing to ESP32…');
      case FeedScheduleSyncStatus.synced:
        AppToast.showSuccess(context, '$action and synced to ESP32');
    }
  }

  IconData _getTimeIcon(int hour) {
    if (hour >= 5 && hour < 12) return Icons.wb_twilight;
    if (hour >= 12 && hour < 17) return Icons.wb_sunny;
    return Icons.bedtime;
  }

  Color _getTimeIconColor(int hour) {
    if (hour >= 5 && hour < 12) return AppTheme.tertiary;
    if (hour >= 12 && hour < 17) return AppTheme.secondary;
    return AppTheme.primary;
  }

  String _getTimeLabel(int hour) {
    if (hour >= 5 && hour < 12) return 'Morning feed';
    if (hour >= 12 && hour < 17) return 'Midday snack';
    return 'Evening meal';
  }
}

class _FeedScheduleEditSheet extends StatefulWidget {
  final FeedSchedule? schedule;
  final Future<void> Function(FeedSchedule) onSave;
  final Future<void> Function()? onDelete;

  const _FeedScheduleEditSheet({
    required this.schedule,
    required this.onSave,
    this.onDelete,
  });

  @override
  State<_FeedScheduleEditSheet> createState() => _FeedScheduleEditSheetState();
}

class _FeedScheduleEditSheetState extends State<_FeedScheduleEditSheet> {
  late final TextEditingController _labelController;
  late TimeOfDay _time;
  late int _daysMask;
  late int _portion;
  String? _error;

  static const int _minPortion = 10;
  static const int _maxPortion = 1000;
  static const int _step = 25;
  static const List<int> _presets = [50, 150, 250, 400];

  @override
  void initState() {
    super.initState();
    final s = widget.schedule;
    _labelController = TextEditingController(text: s?.label ?? '');
    _time = TimeOfDay(hour: s?.hour ?? 6, minute: s?.minute ?? 30);
    _daysMask = s?.daysMask ?? FeedSchedule.maskEveryDay;
    _portion = (s?.portionGrams ?? FeedSchedule.defaultPortionGrams).round();
  }

  @override
  void dispose() {
    _labelController.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (_daysMask == 0) {
      setState(() => _error = 'Select at least one day');
      return;
    }
    final existing = widget.schedule;
    final saved = existing == null
        ? FeedSchedule.create(
            label: _labelController.text.trim(),
            hour: _time.hour,
            minute: _time.minute,
            daysMask: _daysMask,
            portionGrams: _portion.toDouble(),
          )
        : FeedSchedule(
            id: existing.id,
            label: _labelController.text.trim(),
            hour: _time.hour,
            minute: _time.minute,
            daysMask: _daysMask,
            portionGrams: _portion.toDouble(),
            enabled: existing.enabled,
          );
    setState(() => _error = null);
    await widget.onSave(saved);
  }

  String _timeLabel(int hour) {
    if (hour >= 5 && hour < 12) return 'Morning feed';
    if (hour >= 12 && hour < 17) return 'Midday snack';
    return 'Evening meal';
  }

  @override
  Widget build(BuildContext context) {
    final maxHeight = MediaQuery.sizeOf(context).height * 0.9;
    final bottomInset = MediaQuery.viewInsetsOf(context).bottom;
    final isEdit = widget.schedule != null;

    return SafeArea(
      top: false,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: maxHeight),
        child: Container(
          decoration: BoxDecoration(
            color: AppTheme.surfaceContainerLowest,
            borderRadius: const BorderRadius.vertical(
              top: Radius.circular(AppTheme.radiusXl),
            ),
          ),
          child: SingleChildScrollView(
            padding: EdgeInsets.fromLTRB(
              AppTheme.spaceLg,
              AppTheme.spaceLg,
              AppTheme.spaceLg,
              AppTheme.spaceLg + bottomInset,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 48,
                  height: 6,
                  margin: const EdgeInsets.only(bottom: AppTheme.spaceMd),
                  decoration: BoxDecoration(
                    color: AppTheme.surfaceContainerHighest,
                    borderRadius: BorderRadius.circular(AppTheme.radiusFull),
                  ),
                ),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          isEdit ? _timeLabel(_time.hour) : 'New schedule',
                          style: TextStyle(
                            fontSize: 10,
                            fontWeight: FontWeight.w500,
                            letterSpacing: 1.0,
                            color: AppTheme.onSurfaceVariant,
                          ),
                        ),
                        Text(
                          isEdit ? 'Edit Feeding Time' : 'Add Feeding Time',
                          style: TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w400,
                            color: AppTheme.onSurface,
                          ),
                        ),
                      ],
                    ),
                    IconButton(
                      icon: const Icon(Icons.close),
                      onPressed: () => Navigator.pop(context),
                    ),
                  ],
                ),
                const SizedBox(height: AppTheme.spaceLg),

                // Label (optional)
                TextField(
                  controller: _labelController,
                  maxLength: 32,
                  decoration: const InputDecoration(
                    labelText: 'Label (optional)',
                    hintText: 'e.g. Morning feed',
                    border: OutlineInputBorder(),
                    counterText: '',
                  ),
                ),
                const SizedBox(height: AppTheme.spaceMd),

                // Time picker (legacy Cupertino wheel)
                Container(
                  padding: const EdgeInsets.all(AppTheme.spaceMd),
                  decoration: BoxDecoration(
                    color: AppTheme.surfaceContainerLow,
                    borderRadius: BorderRadius.circular(AppTheme.radiusLg),
                  ),
                  child: Column(
                    children: [
                      Text(
                        'Scheduled Dispense',
                        style: TextStyle(
                          fontSize: 10,
                          fontWeight: FontWeight.w500,
                          letterSpacing: 1.0,
                          color: AppTheme.onSurfaceVariant,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          const Icon(
                            Icons.schedule,
                            color: AppTheme.primary,
                            size: 28,
                          ),
                          const SizedBox(width: AppTheme.spaceSm),
                          Text(
                            '${_time.hour % 12 == 0 ? 12 : _time.hour % 12}:'
                            '${_time.minute.toString().padLeft(2, '0')} '
                            '${_time.hour >= 12 ? 'PM' : 'AM'}',
                            style: TextStyle(
                              fontSize: 32,
                              fontWeight: FontWeight.w600,
                              color: AppTheme.onSurface,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: AppTheme.spaceSm),
                      SizedBox(
                        height: 150,
                        child: CupertinoDatePicker(
                          mode: CupertinoDatePickerMode.time,
                          use24hFormat: false,
                          initialDateTime: DateTime(
                            2026,
                            1,
                            1,
                            _time.hour,
                            _time.minute,
                          ),
                          onDateTimeChanged: (dateTime) {
                            setState(() {
                              _time = TimeOfDay(
                                hour: dateTime.hour,
                                minute: dateTime.minute,
                              );
                            });
                          },
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: AppTheme.spaceLg),

                // Days of week
                Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Days',
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w500,
                        color: AppTheme.onSurface,
                      ),
                    ),
                    const SizedBox(height: AppTheme.spaceSm),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        FilterChip(
                          label: const Text('Every Day'),
                          selected: _daysMask == FeedSchedule.maskEveryDay,
                          onSelected: (_) => setState(
                            () => _daysMask = FeedSchedule.maskEveryDay,
                          ),
                        ),
                        FilterChip(
                          label: const Text('Weekdays'),
                          selected: _daysMask == FeedSchedule.maskWeekdays,
                          onSelected: (_) => setState(
                            () => _daysMask = FeedSchedule.maskWeekdays,
                          ),
                        ),
                        for (var d = 0; d < 7; d++)
                          FilterChip(
                            label: Text(FeedSchedule.dayNames[d]),
                            selected: (_daysMask & (1 << d)) != 0,
                            onSelected: (on) => setState(() {
                              if (on) {
                                _daysMask |= 1 << d;
                              } else {
                                _daysMask &= ~(1 << d);
                              }
                            }),
                          ),
                      ],
                    ),
                  ],
                ),
                const SizedBox(height: AppTheme.spaceLg),

                // Portion stepper (legacy design, firmware 10-1000 g range)
                Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Text(
                          'Dispense Quantity',
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w500,
                            color: AppTheme.onSurface,
                          ),
                        ),
                        Text(
                          'ESP32 Schedule',
                          style: TextStyle(
                            fontSize: 10,
                            fontWeight: FontWeight.w500,
                            letterSpacing: 1.0,
                            color: AppTheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: AppTheme.spaceSm),
                    Container(
                      padding: const EdgeInsets.all(8),
                      decoration: BoxDecoration(
                        color: AppTheme.surfaceContainerLow,
                        borderRadius: BorderRadius.circular(AppTheme.radiusLg),
                      ),
                      child: Row(
                        children: [
                          _stepButton(
                            icon: Icons.remove,
                            onTap: () => setState(() {
                              _portion = (_portion - _step).clamp(
                                _minPortion,
                                _maxPortion,
                              );
                            }),
                          ),
                          Expanded(
                            child: Column(
                              children: [
                                Text(
                                  '$_portion',
                                  style: TextStyle(
                                    fontSize: 32,
                                    fontWeight: FontWeight.w600,
                                    color: AppTheme.onSurface,
                                  ),
                                ),
                                Text(
                                  'GRAMS',
                                  style: TextStyle(
                                    fontSize: 10,
                                    fontWeight: FontWeight.w600,
                                    letterSpacing: 1.0,
                                    color: AppTheme.onSurfaceVariant,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          _stepButton(
                            icon: Icons.add,
                            onTap: () => setState(() {
                              _portion = (_portion + _step).clamp(
                                _minPortion,
                                _maxPortion,
                              );
                            }),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: AppTheme.spaceLg),

                // Preset chips
                Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Portion Presets',
                      style: TextStyle(
                        fontSize: 10,
                        fontWeight: FontWeight.w500,
                        letterSpacing: 1.0,
                        color: AppTheme.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(height: AppTheme.spaceSm),
                    Row(
                      children: _presets.map((preset) {
                        final isSelected = _portion == preset;
                        return Expanded(
                          child: Padding(
                            padding: const EdgeInsets.only(
                              right: AppTheme.spaceSm,
                            ),
                            child: GestureDetector(
                              onTap: () {
                                setState(() {
                                  _portion = preset;
                                });
                              },
                              child: Container(
                                padding: const EdgeInsets.symmetric(
                                  vertical: 10,
                                ),
                                decoration: BoxDecoration(
                                  color: isSelected
                                      ? AppTheme.primaryFixed
                                      : AppTheme.surfaceContainerLow,
                                  borderRadius: BorderRadius.circular(
                                    AppTheme.radiusMd,
                                  ),
                                ),
                                child: Text(
                                  '${preset}g',
                                  textAlign: TextAlign.center,
                                  style: TextStyle(
                                    fontSize: 14,
                                    fontWeight: isSelected
                                        ? FontWeight.w600
                                        : FontWeight.w400,
                                    color: isSelected
                                        ? AppTheme.onPrimaryFixed
                                        : AppTheme.onSurface,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        );
                      }).toList(),
                    ),
                  ],
                ),
                if (_error != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Text(
                      _error!,
                      style: const TextStyle(
                        fontSize: 12,
                        color: AppTheme.error,
                      ),
                    ),
                  ),
                const SizedBox(height: AppTheme.spaceXl),

                // Action buttons
                SizedBox(
                  width: double.infinity,
                  height: 56,
                  child: ElevatedButton(
                    onPressed: _save,
                    style: ElevatedButton.styleFrom(
                      backgroundColor: AppTheme.primaryContainer,
                      foregroundColor: AppTheme.onPrimary,
                    ),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        const Icon(Icons.check, size: 20),
                        const SizedBox(width: 8),
                        Text(isEdit ? 'Save Changes' : 'Add Schedule'),
                      ],
                    ),
                  ),
                ),
                if (isEdit && widget.onDelete != null) ...[
                  const SizedBox(height: AppTheme.spaceSm),
                  SizedBox(
                    width: double.infinity,
                    height: 48,
                    child: ElevatedButton(
                      onPressed: widget.onDelete,
                      style: ElevatedButton.styleFrom(
                        backgroundColor: AppTheme.errorContainer,
                        foregroundColor: AppTheme.onErrorContainer,
                      ),
                      child: const Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Icon(Icons.delete, size: 20),
                          SizedBox(width: 8),
                          Text('Delete Schedule'),
                        ],
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _stepButton({required IconData icon, required VoidCallback onTap}) {
    return Container(
      width: 56,
      height: 56,
      decoration: BoxDecoration(
        color: AppTheme.surfaceContainerLowest,
        borderRadius: BorderRadius.circular(AppTheme.radiusMd),
      ),
      child: IconButton(icon: Icon(icon, size: 28), onPressed: onTap),
    );
  }
}
