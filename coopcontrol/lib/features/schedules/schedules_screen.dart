import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/theme/app_theme.dart';
import '../../core/widgets/app_toast.dart';
import '../../data/models/feed_schedule.dart';
import '../home/dashboard_controller.dart';
import '../home/dashboard_widgets.dart';

/// Onboard feeding schedules: view/edit the up-to-8 schedule list stored on
/// the phone and synced to the ESP32 over LAN (`/v1/schedules`). Schedules
/// fire autonomously on the board's NTP-synced clock even when the app is
/// disconnected. UI follows the reference Schedules / Add Schedule designs.
class SchedulesScreen extends ConsumerWidget {
  const SchedulesScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final state = ref.watch(feedScheduleControllerProvider);
    final hasBanner =
        state.esp32TimeSynced == false ||
        state.syncStatus != FeedScheduleSyncStatus.synced;

    return Scaffold(
      body: SafeArea(
        child: Column(
          children: [
            _buildHeader(state),
            Expanded(
              child: RefreshIndicator(
                onRefresh: () => ref
                    .read(feedScheduleControllerProvider.notifier)
                    .refreshFromEsp32(),
                child: SingleChildScrollView(
                  physics: const AlwaysScrollableScrollPhysics(),
                  padding: const EdgeInsets.fromLTRB(16, 16, 16, 24),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (hasBanner) ...[
                        _buildStatusBanner(state),
                        const SizedBox(height: 12),
                      ],
                      if (state.schedules.isEmpty)
                        _buildEmptyState()
                      else
                        _buildScheduleListCard(context, ref, state),
                      const SizedBox(height: 16),
                      _buildAddButton(context, ref, state),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  // ------------------------------------------------------------------
  // Header: title + sync chip + metadata strip (reference layout)
  // ------------------------------------------------------------------

  Widget _buildHeader(FeedScheduleState state) {
    final (chipLabel, chipTone, chipIcon) = state.esp32TimeSynced == false
        ? ('Clock Unsynced', AppChipTone.warning, Icons.schedule)
        : switch (state.syncStatus) {
            FeedScheduleSyncStatus.synced => (
              'Synced',
              AppChipTone.good,
              Icons.cloud_done,
            ),
            FeedScheduleSyncStatus.pendingLanSync => (
              'Pending Sync',
              AppChipTone.warning,
              Icons.cloud_off,
            ),
            FeedScheduleSyncStatus.syncing => (
              'Syncing…',
              AppChipTone.cloud,
              Icons.sync,
            ),
            FeedScheduleSyncStatus.error => (
              'Sync Error',
              AppChipTone.critical,
              Icons.error_outline,
            ),
          };

    final now = TimeOfDay.now();
    final h12 = now.hour % 12 == 0 ? 12 : now.hour % 12;
    final mm = now.minute.toString().padLeft(2, '0');
    final localTime = '$h12:$mm ${now.hour < 12 ? 'AM' : 'PM'} PHT';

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
                  'Feeding Schedules',
                  style: TextStyle(
                    fontSize: 22,
                    height: 28 / 22,
                    fontWeight: FontWeight.w700,
                    color: AppTheme.onSurface,
                  ),
                ),
              ),
              AppChip(label: chipLabel, tone: chipTone, icon: chipIcon),
            ],
          ),
          const SizedBox(height: AppTheme.spaceMd),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(
              horizontal: AppTheme.spaceMd,
              vertical: AppTheme.spaceSm,
            ),
            decoration: BoxDecoration(
              color: AppTheme.surfaceContainerLow,
              borderRadius: BorderRadius.circular(AppTheme.radiusMd),
              border: Border.all(color: AppTheme.outlineVariant),
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(
                  'Local Time · $localTime',
                  style: const TextStyle(
                    fontSize: 12,
                    height: 16 / 12,
                    color: AppTheme.onSurfaceVariant,
                  ),
                ),
                Text(
                  '${state.schedules.length} of ${FeedSchedule.maxCount} '
                  'slots used',
                  style: const TextStyle(
                    fontSize: 12,
                    height: 16 / 12,
                    fontWeight: FontWeight.w600,
                    color: AppTheme.onSurface,
                  ),
                ),
              ],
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
        border: Border.all(color: AppTheme.outlineVariant),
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
            'Tap Add Schedule below. Schedules run on the ESP32 clock even '
            'when this app is closed.',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 12, color: AppTheme.onSurfaceVariant),
          ),
        ],
      ),
    );
  }

  Widget _buildAddButton(
    BuildContext context,
    WidgetRef ref,
    FeedScheduleState state,
  ) {
    return SizedBox(
      width: double.infinity,
      height: 48,
      child: ElevatedButton.icon(
        onPressed: state.schedules.length >= FeedSchedule.maxCount
            ? () => AppToast.showError(
                context,
                'Maximum of ${FeedSchedule.maxCount} schedules reached',
              )
            : () => _showEditSheet(context, ref, null),
        icon: const Icon(Icons.add, size: 20),
        label: const Text('Add Schedule'),
        style: ElevatedButton.styleFrom(
          backgroundColor: AppTheme.primary,
          foregroundColor: AppTheme.onPrimary,
          elevation: 0,
          textStyle: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
          shape: const StadiumBorder(),
        ),
      ),
    );
  }

  // ------------------------------------------------------------------
  // Status banners (ESP32 clock + LAN sync)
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
  // Schedule list card (single card, 1px dividers — reference layout)
  // ------------------------------------------------------------------

  Widget _buildScheduleListCard(
    BuildContext context,
    WidgetRef ref,
    FeedScheduleState state,
  ) {
    final schedules = state.schedules;
    return Container(
      decoration: BoxDecoration(
        color: AppTheme.surface,
        borderRadius: BorderRadius.circular(AppTheme.radiusLg),
        border: Border.all(color: AppTheme.outlineVariant),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        children: [
          for (var i = 0; i < schedules.length; i++) ...[
            if (i > 0) const Divider(height: 1),
            _ScheduleRow(
              schedule: schedules[i],
              onTap: () => _showEditSheet(context, ref, schedules[i]),
              onToggle: (value) => ref
                  .read(feedScheduleControllerProvider.notifier)
                  .setScheduleEnabled(schedules[i].id, value),
            ),
          ],
        ],
      ),
    );
  }

  // ------------------------------------------------------------------
  // Edit sheet + sync outcome (unchanged business logic)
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
}

/// One row of the divided schedule list card.
class _ScheduleRow extends StatelessWidget {
  final FeedSchedule schedule;
  final VoidCallback onTap;
  final ValueChanged<bool> onToggle;

  const _ScheduleRow({
    required this.schedule,
    required this.onTap,
    required this.onToggle,
  });

  @override
  Widget build(BuildContext context) {
    final s = schedule;
    final dimmed = !s.enabled;
    final label = s.label.isNotEmpty ? s.label : s.daysSummary;

    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.all(AppTheme.spaceLg),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.baseline,
                    textBaseline: TextBaseline.alphabetic,
                    children: [
                      Text(
                        s.shortTime,
                        style: TextStyle(
                          fontSize: 18,
                          height: 24 / 18,
                          fontWeight: FontWeight.w700,
                          color: dimmed
                              ? AppTheme.onSurfaceVariant
                              : AppTheme.onSurface,
                        ),
                      ),
                      const SizedBox(width: 4),
                      Flexible(
                        child: Text(
                          '· $label',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 14,
                            height: 20 / 14,
                            color: AppTheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                Switch(value: s.enabled, onChanged: onToggle),
              ],
            ),
            const SizedBox(height: AppTheme.spaceMd),
            Row(
              children: [
                for (var d = 0; d < 7; d++)
                  Padding(
                    padding: const EdgeInsets.only(right: 4),
                    child: _DayCircle(
                      letter: FeedSchedule.dayLetters[d],
                      active: s.hasDay(d) && s.enabled,
                    ),
                  ),
                const Spacer(),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: AppTheme.spaceMd,
                    vertical: 4,
                  ),
                  decoration: BoxDecoration(
                    color: AppTheme.surfaceContainerLow,
                    borderRadius: BorderRadius.circular(AppTheme.radiusFull),
                  ),
                  child: Text(
                    s.portionLabel,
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
                const SizedBox(width: 4),
                SizedBox(
                  width: 32,
                  height: 32,
                  child: IconButton(
                    padding: EdgeInsets.zero,
                    icon: const Icon(
                      Icons.more_vert,
                      size: 18,
                      color: AppTheme.onSurfaceVariant,
                    ),
                    onPressed: onTap,
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _DayCircle extends StatelessWidget {
  final String letter;
  final bool active;

  const _DayCircle({required this.letter, required this.active});

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 24,
      height: 24,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: active ? AppTheme.primary : AppTheme.surfaceContainerLow,
        shape: BoxShape.circle,
      ),
      child: Text(
        letter,
        style: TextStyle(
          fontSize: 12,
          height: 16 / 12,
          fontWeight: FontWeight.w600,
          color: active ? AppTheme.onPrimary : AppTheme.onSurfaceVariant,
        ),
      ),
    );
  }
}

// ===========================================================================
// Add/Edit Schedule bottom sheet (reference "Add Schedule" design)
// ===========================================================================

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
  late int _portion; // grams, firmware range 10-1000
  String? _error;

  static const int _minPortion = 10;
  static const int _maxPortion = 1000;
  static const int _step = 50; // 0.05 kg
  static const List<int> _presets = [50, 100, 250, 500]; // 0.05-0.50 kg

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

  String _timeLabel() {
    final h12 = _time.hour % 12 == 0 ? 12 : _time.hour % 12;
    final mm = _time.minute.toString().padLeft(2, '0');
    return '$h12:$mm ${_time.hour >= 12 ? 'PM' : 'AM'}';
  }

  String get _portionKg => (_portion / 1000).toStringAsFixed(2);

  Future<void> _pickTime() async {
    final picked = await showModalBottomSheet<TimeOfDay>(
      context: context,
      backgroundColor: AppTheme.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(
          top: Radius.circular(AppTheme.radiusXl),
        ),
      ),
      builder: (sheetContext) => _TimePickerSheet(initial: _time),
    );
    if (picked != null) {
      setState(() => _time = picked);
    }
  }

  Future<void> _enterPortion() async {
    final grams = await showDialog<int>(
      context: context,
      builder: (_) => _PortionKeypadDialog(initialGrams: _portion),
    );
    if (grams != null) {
      setState(() => _portion = grams);
    }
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
          decoration: const BoxDecoration(
            color: AppTheme.surface,
            borderRadius: BorderRadius.vertical(
              top: Radius.circular(AppTheme.radiusXl),
            ),
          ),
          child: SingleChildScrollView(
            padding: EdgeInsets.fromLTRB(
              16,
              12,
              16,
              24 + bottomInset,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Center(
                  child: Container(
                    width: 36,
                    height: 4,
                    decoration: BoxDecoration(
                      color: AppTheme.outlineStrong,
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ),
                const SizedBox(height: AppTheme.spaceMd),
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        isEdit ? 'Edit Schedule' : 'Add Schedule',
                        style: const TextStyle(
                          fontSize: 18,
                          height: 24 / 18,
                          fontWeight: FontWeight.w700,
                          color: AppTheme.onSurface,
                        ),
                      ),
                    ),
                    SizedBox(
                      width: 36,
                      height: 36,
                      child: IconButton(
                        padding: EdgeInsets.zero,
                        icon: const Icon(
                          Icons.close,
                          color: AppTheme.onSurfaceVariant,
                        ),
                        onPressed: () => Navigator.pop(context),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: AppTheme.spaceMd),

                // Feed Time card → opens the rolling-wheel picker sheet
                InkWell(
                  borderRadius: BorderRadius.circular(AppTheme.radiusMd),
                  onTap: _pickTime,
                  child: Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(AppTheme.spaceMd),
                    decoration: BoxDecoration(
                      color: AppTheme.surfaceContainerLow,
                      borderRadius: BorderRadius.circular(AppTheme.radiusMd),
                    ),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Text(
                              'Feed Time',
                              style: TextStyle(
                                fontSize: 12,
                                height: 16 / 12,
                                fontWeight: FontWeight.w600,
                                color: AppTheme.onSurfaceVariant,
                              ),
                            ),
                            const SizedBox(height: 4),
                            Text(
                              _timeLabel(),
                              style: const TextStyle(
                                fontSize: 28,
                                height: 34 / 28,
                                fontWeight: FontWeight.w700,
                                color: AppTheme.onSurface,
                              ),
                            ),
                          ],
                        ),
                        Container(
                          width: 44,
                          height: 44,
                          decoration: BoxDecoration(
                            color: AppTheme.surface,
                            shape: BoxShape.circle,
                            border: Border.all(
                              color: AppTheme.outlineStrong,
                            ),
                          ),
                          child: const Icon(
                            Icons.schedule,
                            size: 22,
                            color: AppTheme.primary,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: AppTheme.spaceMd),

                // Label input
                TextField(
                  controller: _labelController,
                  maxLength: 32,
                  decoration: const InputDecoration(
                    labelText: 'Label',
                    hintText: 'e.g. Morning feed',
                    counterText: '',
                  ),
                ),
                const SizedBox(height: AppTheme.spaceMd),

                // Portion Weight (kg): stepper + presets + keypad entry
                Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(AppTheme.spaceMd),
                      decoration: BoxDecoration(
                        color: AppTheme.surfaceContainerLow,
                        borderRadius: BorderRadius.circular(AppTheme.radiusMd),
                      ),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          const Text(
                            'Portion Weight (kg)',
                            style: TextStyle(
                              fontSize: 12,
                              height: 16 / 12,
                              fontWeight: FontWeight.w600,
                              color: AppTheme.onSurfaceVariant,
                            ),
                          ),
                          Row(
                            children: [
                              _portionButton(
                                icon: Icons.remove,
                                onTap: () => setState(() {
                                  _portion = (_portion - _step).clamp(
                                    _minPortion,
                                    _maxPortion,
                                  );
                                }),
                              ),
                              const SizedBox(width: AppTheme.spaceSm),
                              InkWell(
                                borderRadius: BorderRadius.circular(
                                  AppTheme.radiusSm,
                                ),
                                onTap: _enterPortion,
                                child: Container(
                                  constraints: const BoxConstraints(
                                    minHeight: 36,
                                  ),
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: AppTheme.spaceMd,
                                  ),
                                  decoration: BoxDecoration(
                                    color: AppTheme.surface,
                                    borderRadius: BorderRadius.circular(
                                      AppTheme.radiusSm,
                                    ),
                                    border: Border.all(
                                      color: AppTheme.outlineStrong,
                                    ),
                                  ),
                                  child: Center(
                                    child: Text(
                                      '$_portionKg kg',
                                      style: const TextStyle(
                                        fontSize: 16,
                                        height: 22 / 16,
                                        fontWeight: FontWeight.w700,
                                        color: AppTheme.onSurface,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                              const SizedBox(width: AppTheme.spaceSm),
                              _portionButton(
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
                        ],
                      ),
                    ),
                    const SizedBox(height: AppTheme.spaceSm),
                    Row(
                      children: _presets.map((preset) {
                        final selected = _portion == preset;
                        return Expanded(
                          child: Padding(
                            padding: const EdgeInsets.only(
                              right: AppTheme.spaceSm,
                            ),
                            child: _presetChip(
                              '${(preset / 1000).toStringAsFixed(2)} kg',
                              selected: selected,
                              onTap: () =>
                                  setState(() => _portion = preset),
                            ),
                          ),
                        );
                      }).toList(),
                    ),
                  ],
                ),
                const SizedBox(height: AppTheme.spaceMd),

                // Repeat Days — S M T W T F S circles
                Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      'Repeat Days',
                      style: TextStyle(
                        fontSize: 12,
                        height: 16 / 12,
                        fontWeight: FontWeight.w600,
                        color: AppTheme.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(height: AppTheme.spaceSm),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        for (var d = 0; d < 7; d++)
                          _DayToggle(
                            letter: FeedSchedule.dayLetters[d],
                            active: (_daysMask & (1 << d)) != 0,
                            onTap: () => setState(() {
                              if ((_daysMask & (1 << d)) != 0) {
                                _daysMask &= ~(1 << d);
                              } else {
                                _daysMask |= 1 << d;
                              }
                            }),
                          ),
                      ],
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
                const SizedBox(height: AppTheme.spaceMd),

                // Footer: Cancel + Save
                Row(
                  children: [
                    Expanded(
                      child: OutlinedButton(
                        onPressed: () => Navigator.pop(context),
                        style: OutlinedButton.styleFrom(
                          foregroundColor: AppTheme.onSurface,
                          backgroundColor: AppTheme.surface,
                          side: const BorderSide(
                            color: AppTheme.outlineStrong,
                          ),
                          minimumSize: const Size(0, 48),
                          textStyle: const TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                          ),
                          shape: const StadiumBorder(),
                        ),
                        child: const Text('Cancel'),
                      ),
                    ),
                    const SizedBox(width: AppTheme.spaceMd),
                    Expanded(
                      child: ElevatedButton(
                        onPressed: _save,
                        style: ElevatedButton.styleFrom(
                          backgroundColor: AppTheme.primary,
                          foregroundColor: AppTheme.onPrimary,
                          elevation: 0,
                          minimumSize: const Size(0, 48),
                          textStyle: const TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                          ),
                          shape: const StadiumBorder(),
                        ),
                        child: Text(isEdit ? 'Save Changes' : 'Save Schedule'),
                      ),
                    ),
                  ],
                ),
                if (isEdit && widget.onDelete != null) ...[
                  const SizedBox(height: AppTheme.spaceSm),
                  SizedBox(
                    width: double.infinity,
                    child: TextButton.icon(
                      onPressed: widget.onDelete,
                      icon: const Icon(
                        Icons.delete_outline,
                        size: 18,
                        color: AppTheme.error,
                      ),
                      label: const Text(
                        'Delete Schedule',
                        style: TextStyle(color: AppTheme.error),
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

  Widget _portionButton({required IconData icon, required VoidCallback onTap}) {
    return SizedBox(
      width: 36,
      height: 36,
      child: OutlinedButton(
        onPressed: onTap,
        style: OutlinedButton.styleFrom(
          foregroundColor: AppTheme.onSurface,
          backgroundColor: AppTheme.surface,
          side: const BorderSide(color: AppTheme.outlineStrong),
          padding: EdgeInsets.zero,
          minimumSize: const Size(36, 36),
          shape: const CircleBorder(),
        ),
        child: Icon(icon, size: 18),
      ),
    );
  }

  Widget _presetChip(
    String label, {
    required bool selected,
    required VoidCallback onTap,
  }) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        height: 36,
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
}

class _DayToggle extends StatelessWidget {
  final String letter;
  final bool active;
  final VoidCallback onTap;

  const _DayToggle({
    required this.letter,
    required this.active,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        width: 36,
        height: 36,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: active ? AppTheme.primary : AppTheme.surfaceContainerLow,
          shape: BoxShape.circle,
        ),
        child: Text(
          letter,
          style: TextStyle(
            fontSize: 12,
            height: 16 / 12,
            fontWeight: FontWeight.w600,
            color: active ? AppTheme.onPrimary : AppTheme.onSurfaceVariant,
          ),
        ),
      ),
    );
  }
}

// ===========================================================================
// Feed Time picker sheet (reference "Select Feed Time" rolling wheel)
// ===========================================================================

class _TimePickerSheet extends StatefulWidget {
  final TimeOfDay initial;

  const _TimePickerSheet({required this.initial});

  @override
  State<_TimePickerSheet> createState() => _TimePickerSheetState();
}

class _TimePickerSheetState extends State<_TimePickerSheet> {
  late TimeOfDay _time = widget.initial;

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                const Expanded(
                  child: Text(
                    'Select Feed Time',
                    style: TextStyle(
                      fontSize: 16,
                      height: 22 / 16,
                      fontWeight: FontWeight.w700,
                      color: AppTheme.onSurface,
                    ),
                  ),
                ),
                TextButton(
                  onPressed: () => Navigator.pop(context),
                  child: const Text('Cancel'),
                ),
                TextButton(
                  onPressed: () => Navigator.pop(context, _time),
                  child: const Text(
                    'Done',
                    style: TextStyle(color: AppTheme.primary),
                  ),
                ),
              ],
            ),
            SizedBox(
              height: 200,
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
    );
  }
}

// ===========================================================================
// Portion Weight keypad dialog (reference "Enter Portion Weight" design)
// ===========================================================================

class _PortionKeypadDialog extends StatefulWidget {
  final int initialGrams;

  const _PortionKeypadDialog({required this.initialGrams});

  @override
  State<_PortionKeypadDialog> createState() => _PortionKeypadDialogState();
}

class _PortionKeypadDialogState extends State<_PortionKeypadDialog> {
  static const double _minKg = 0.01;
  static const double _maxKg = 1.00;
  static const List<double> _presets = [0.05, 0.10, 0.25, 0.50];

  late String _text;
  String? _error;

  @override
  void initState() {
    super.initState();
    _text = (widget.initialGrams / 1000).toStringAsFixed(2);
  }

  void _press(String key) {
    setState(() {
      _error = null;
      if (key == 'back') {
        if (_text.isNotEmpty) _text = _text.substring(0, _text.length - 1);
        if (_text.isEmpty) _text = '0';
        return;
      }
      if (key == '.') {
        if (_text.contains('.')) return;
        if (_text == '0') {
          _text = '0.';
        } else {
          _text += '.';
        }
        return;
      }
      // digit
      if (_text == '0') {
        _text = key;
      } else {
        // cap at 4 significant chars (e.g. "1.00")
        if (_text.replaceAll('.', '').length >= 4) return;
        _text += key;
      }
    });
  }

  void _done() {
    final kg = double.tryParse(_text);
    if (kg == null || kg < _minKg || kg > _maxKg) {
      setState(() => _error = 'Enter a value between 0.01 kg and 1.00 kg');
      return;
    }
    Navigator.pop(context, (kg * 1000).round());
  }

  @override
  Widget build(BuildContext context) {
    return Dialog(
      backgroundColor: AppTheme.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppTheme.radiusLg),
        side: const BorderSide(color: AppTheme.outlineVariant),
      ),
      insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 340),
        child: Padding(
          padding: const EdgeInsets.all(AppTheme.spaceLg),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'Portion Weight',
                style: TextStyle(
                  fontSize: 16,
                  height: 22 / 16,
                  fontWeight: FontWeight.w700,
                  color: AppTheme.onSurface,
                ),
              ),
              const SizedBox(height: 4),
              const Text(
                'Enter target feed amount in kilograms',
                style: TextStyle(
                  fontSize: 12,
                  height: 16 / 12,
                  color: AppTheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: AppTheme.spaceMd),
              Container(
                height: 56,
                padding: const EdgeInsets.symmetric(
                  horizontal: AppTheme.spaceLg,
                ),
                decoration: BoxDecoration(
                  color: AppTheme.background,
                  borderRadius: BorderRadius.circular(AppTheme.radiusMd),
                  border: Border.all(color: AppTheme.primary, width: 2),
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        _text,
                        style: const TextStyle(
                          fontSize: 28,
                          height: 34 / 28,
                          fontWeight: FontWeight.w700,
                          color: AppTheme.onSurface,
                        ),
                      ),
                    ),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 4,
                      ),
                      decoration: BoxDecoration(
                        color: AppTheme.statusGoodContainer,
                        borderRadius: BorderRadius.circular(
                          AppTheme.radiusFull,
                        ),
                      ),
                      child: const Text(
                        'kg',
                        style: TextStyle(
                          fontSize: 12,
                          height: 16 / 12,
                          fontWeight: FontWeight.w600,
                          color: AppTheme.onStatusGoodContainer,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 4),
              const Text(
                'Range: 0.01 kg – 1.00 kg',
                style: TextStyle(
                  fontSize: 12,
                  height: 16 / 12,
                  color: AppTheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: AppTheme.spaceMd),
              Row(
                children: _presets.map((preset) {
                  final selected =
                      (double.tryParse(_text) ?? -1) == preset;
                  return Expanded(
                    child: Padding(
                      padding: const EdgeInsets.only(right: 4),
                      child: GestureDetector(
                        onTap: () =>
                            setState(() => _text = preset.toStringAsFixed(2)),
                        child: Container(
                          height: 36,
                          alignment: Alignment.center,
                          decoration: BoxDecoration(
                            color: selected
                                ? AppTheme.primary
                                : AppTheme.surfaceContainerLow,
                            borderRadius: BorderRadius.circular(
                              AppTheme.radiusFull,
                            ),
                          ),
                          child: Text(
                            '${preset.toStringAsFixed(2)} kg',
                            style: TextStyle(
                              fontSize: 12,
                              height: 16 / 12,
                              fontWeight: FontWeight.w600,
                              color: selected
                                  ? AppTheme.onPrimary
                                  : AppTheme.onSurface,
                            ),
                          ),
                        ),
                      ),
                    ),
                  );
                }).toList(),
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
              const SizedBox(height: AppTheme.spaceMd),
              // Decimal keypad: 1-9, ., 0, backspace
              GridView.count(
                crossAxisCount: 3,
                shrinkWrap: true,
                physics: const NeverScrollableScrollPhysics(),
                mainAxisSpacing: 8,
                crossAxisSpacing: 8,
                childAspectRatio: 2.2,
                children: [
                  for (final k in ['1', '2', '3', '4', '5', '6', '7', '8', '9', '.', '0'])
                    _keypadKey(k),
                  _keypadKey(
                    'back',
                    icon: Icons.backspace_outlined,
                    semanticLabel: 'Backspace',
                  ),
                ],
              ),
              const SizedBox(height: AppTheme.spaceMd),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton(
                    onPressed: () => Navigator.pop(context),
                    child: const Text(
                      'Cancel',
                      style: TextStyle(color: AppTheme.onSurfaceVariant),
                    ),
                  ),
                  const SizedBox(width: AppTheme.spaceSm),
                  ElevatedButton(
                    onPressed: _done,
                    style: ElevatedButton.styleFrom(
                      backgroundColor: AppTheme.primary,
                      foregroundColor: AppTheme.onPrimary,
                      elevation: 0,
                      minimumSize: const Size(0, 40),
                      padding: const EdgeInsets.symmetric(horizontal: 24),
                      textStyle: const TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                      ),
                      shape: const StadiumBorder(),
                    ),
                    child: const Text('Done'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _keypadKey(String key, {IconData? icon, String? semanticLabel}) {
    return Material(
      color: AppTheme.surface,
      borderRadius: BorderRadius.circular(AppTheme.radiusSm),
      elevation: 1,
      child: InkWell(
        borderRadius: BorderRadius.circular(AppTheme.radiusSm),
        onTap: () => _press(key),
        child: Center(
          child: icon != null
              ? Icon(icon, size: 22, color: AppTheme.onSurface)
              : Text(
                  key,
                  style: const TextStyle(
                    fontSize: 20,
                    fontWeight: FontWeight.w700,
                    color: AppTheme.onSurface,
                  ),
                ),
        ),
      ),
    );
  }
}
