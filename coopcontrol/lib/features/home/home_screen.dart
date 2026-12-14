import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/router/app_router.dart';
import '../../app/theme/app_theme.dart';
import '../../core/networking/esp32_settings.dart';
import '../../core/widgets/app_toast.dart';
import '../../core/supabase/supabase_client.dart';
import '../../data/models/device_command.dart';
import '../../data/models/device_state.dart';
import '../../data/repositories/local_first_command_repository.dart';
import '../../data/repositories/command_repository.dart';
import '../../data/repositories/mock/mock_command_repository.dart';
import '../../data/repositories/supabase/supabase_command_repository.dart';
import 'dashboard_controller.dart';
import 'dashboard_widgets.dart';
import '../auth/auth_screen.dart';
import '../schedules/schedules_summary_card.dart';
import 'water_section_card.dart';

final commandRepositoryProvider = Provider<CommandRepository>((ref) {
  final supabase = SupabaseClient.client;
  final deviceId = ref.watch(pairedDeviceIdProvider);
  final CommandRepository fallback;
  if (supabase != null && deviceId != null && deviceId.isNotEmpty) {
    final repo = SupabaseCommandRepository(
      client: supabase.client,
      deviceId: deviceId,
    );
    fallback = repo;
  } else {
    fallback = MockCommandRepository();
  }

  final localCtrl = ref.watch(localTelemetryProvider.notifier);
  final repo = LocalFirstCommandRepository(
    esp32Client: ref.watch(esp32ClientProvider),
    telemetryRepository: localCtrl.telemetryRepository,
    fallback: fallback,
    localTelemetryProvider: () => ref.read(localTelemetryProvider).valueOrNull,
  );
  ref.onDispose(repo.dispose);
  return repo;
});

class HomeScreen extends ConsumerStatefulWidget {
  const HomeScreen({super.key});

  @override
  ConsumerState<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends ConsumerState<HomeScreen>
    with WidgetsBindingObserver {
  bool _appActive = true;
  int _tabIndex = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // Start local polling once settings have loaded.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _syncPolling();
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    // LocalTelemetryController dispose() will stop the repo automatically.
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (!mounted) return;
    _appActive = state == AppLifecycleState.resumed;
    _syncPolling();
  }

  /// Poll only while the dashboard is visible AND the app is foregrounded —
  /// and never while the account has no paired controller (Supabase mode).
  void _syncPolling() {
    final pairedId = ref.read(pairedDeviceIdProvider);
    final unpaired =
        SupabaseClient.isInitialized && (pairedId == null || pairedId.isEmpty);
    ref
        .read(localTelemetryProvider.notifier)
        .setActive(_appActive && mounted && !unpaired);
  }

  @override
  Widget build(BuildContext context) {
    // Watch settings so polling (re)starts once the persisted IP loads.
    ref.watch(esp32SettingsProvider);
    // Restore the account profile after hot restart / cold start.
    ref.watch(userProfileBootstrapProvider);
    // Eagerly load persisted feeding schedules so the summary card below
    // shows the real count immediately on home build (not only after the
    // Schedules screen has been opened once).
    ref.watch(feedScheduleControllerProvider);
    final state = ref.watch(dashboardStateProvider);
    final localCtrl = ref.watch(localTelemetryProvider.notifier);
    final pairedId = ref.watch(pairedDeviceIdProvider);
    final unpaired =
        SupabaseClient.isInitialized && (pairedId == null || pairedId.isEmpty);

    return Scaffold(
      body: SafeArea(
        child: unpaired
            ? const _UnpairedGate()
            : Column(
                children: [
                  _buildHeader(context, ref, state),
                  Expanded(
                    child: IndexedStack(
                      index: _tabIndex,
                      children: [
                        _dashboardPanel(context, ref, state, localCtrl),
                        _diagnosticsPanel(context, ref, state, localCtrl),
                      ],
                    ),
                  ),
                ],
              ),
      ),
    );
  }

  // ------------------------------------------------------------------
  // Header: app bar + device strip + Dashboard/Diagnostics switcher
  // ------------------------------------------------------------------

  Widget _buildHeader(
    BuildContext context,
    WidgetRef ref,
    DeviceState state,
  ) {
    final now = DateTime.now();
    final age = now.difference(state.updatedAt);
    final isLiveLocal =
        state.source == TelemetrySource.local && age < kLocalLiveWindow;

    final (chipLabel, chipTone, chipIcon) = switch (state.source) {
      TelemetrySource.local when isLiveLocal => (
        'LOCAL LIVE',
        AppChipTone.good,
        Icons.wifi,
      ),
      TelemetrySource.local => ('LOCAL (STALE)', AppChipTone.warning, Icons.wifi_off),
      TelemetrySource.cloud => ('CLOUD', AppChipTone.cloud, Icons.cloud),
      TelemetrySource.none => ('OFFLINE', AppChipTone.critical, Icons.wifi_off),
    };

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
              Container(
                width: 40,
                height: 40,
                decoration: BoxDecoration(
                  color: AppTheme.primary,
                  borderRadius: BorderRadius.circular(AppTheme.radiusSm),
                ),
                child: const Icon(
                  Icons.agriculture,
                  color: AppTheme.onPrimary,
                  size: 22,
                ),
              ),
              const SizedBox(width: AppTheme.spaceSm),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      'CoopControl',
                      style: TextStyle(
                        fontSize: 18,
                        height: 24 / 18,
                        fontWeight: FontWeight.w700,
                        color: AppTheme.onSurface,
                      ),
                    ),
                    Text(
                      'Last update: ${_formatClock(state.updatedAt)} '
                      '(${_formatAge(age)} ago)',
                      style: const TextStyle(
                        fontSize: 12,
                        height: 16 / 12,
                        color: AppTheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              IconButton(
                tooltip: 'ESP32 Connection',
                icon: const Icon(Icons.settings_ethernet, size: 22),
                color: AppTheme.onSurfaceVariant,
                visualDensity: VisualDensity.compact,
                onPressed: () => _showEsp32Settings(context),
              ),
              _buildAccountMenu(ref),
              const SizedBox(width: 4),
              AppChip(label: chipLabel, tone: chipTone, icon: chipIcon),
            ],
          ),
          const SizedBox(height: AppTheme.spaceMd),
          _buildDeviceStrip(context, ref, state),
          const SizedBox(height: AppTheme.spaceMd),
          _buildTabSwitcher(),
        ],
      ),
    );
  }

  Widget _buildAccountMenu(WidgetRef ref) {
    return PopupMenuButton<String>(
      tooltip: 'Account',
      onSelected: (value) async {
        if (value == 'logout') {
          final supabase = SupabaseClient.client;
          if (supabase != null) {
            await supabase.client.auth.signOut();
          }
          ref.read(currentUserProfileProvider.notifier).state = null;
          if (mounted) {
            context.go(AppRouter.auth);
          }
        }
      },
      itemBuilder: (context) {
        final profile = ref.read(currentUserProfileProvider);
        final name = (profile?['full_name'] as String?)?.trim();
        final email = (profile?['email'] as String?)?.trim();
        return [
          if (name != null && name.isNotEmpty)
            PopupMenuItem<String>(
              enabled: false,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    name,
                    style: const TextStyle(
                      fontWeight: FontWeight.w600,
                      color: AppTheme.onSurface,
                    ),
                  ),
                  if (email != null && email.isNotEmpty)
                    Text(
                      email,
                      style: const TextStyle(
                        fontSize: 12,
                        color: AppTheme.onSurfaceVariant,
                      ),
                    ),
                ],
              ),
            ),
          const PopupMenuItem<String>(
            value: 'logout',
            child: Row(
              children: [
                Icon(Icons.logout, size: 18, color: AppTheme.error),
                SizedBox(width: 8),
                Text('Log Out', style: TextStyle(color: AppTheme.error)),
              ],
            ),
          ),
        ];
      },
      child: Container(
        margin: const EdgeInsets.all(8),
        padding: const EdgeInsets.all(8),
        decoration: const BoxDecoration(
          color: AppTheme.primary,
          shape: BoxShape.circle,
        ),
        child: const Icon(
          Icons.person,
          color: AppTheme.onPrimary,
          size: 18,
        ),
      ),
    );
  }

  Widget _buildDeviceStrip(
    BuildContext context,
    WidgetRef ref,
    DeviceState state,
  ) {
    final settings = ref.watch(esp32SettingsProvider);
    final host = state.esp32Host ?? settings?.host ?? '—';
    final port = state.esp32Port ?? settings?.port ?? 80;
    final wifiText = state.source == TelemetrySource.cloud
        ? 'unknown (cloud)'
        : state.wifiRssi != null
        ? 'Wi-Fi ${state.wifiRssi} dBm'
        : state.wifiConnected
        ? 'Wi-Fi connected'
        : 'Wi-Fi disconnected';
    final firmware = state.firmware ?? '—';
    final uptime = state.uptimeMs != null
        ? _formatDuration(state.uptimeMs!)
        : '—';

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(AppTheme.spaceMd),
      decoration: BoxDecoration(
        color: AppTheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(AppTheme.radiusMd),
        border: Border.all(color: AppTheme.outlineVariant),
      ),
      child: Column(
        children: [
          Row(
            children: [
              _stripItem(Icons.lan, '$host:$port'),
              const Spacer(),
              _stripItem(
                Icons.signal_wifi_4_bar,
                wifiText,
                iconColor: AppTheme.primary,
              ),
            ],
          ),
          const SizedBox(height: AppTheme.spaceSm),
          Row(
            children: [
              _stripItem(Icons.memory, firmware),
              const Spacer(),
              _stripItem(Icons.schedule, uptime),
            ],
          ),
        ],
      ),
    );
  }

  Widget _stripItem(IconData icon, String text, {Color? iconColor}) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 16, color: iconColor ?? AppTheme.onSurfaceVariant),
        const SizedBox(width: 4),
        Flexible(
          child: Text(
            text,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w500,
              color: AppTheme.onSurface,
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildTabSwitcher() {
    return Container(
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(
        color: AppTheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(AppTheme.radiusFull),
        border: Border.all(color: AppTheme.outlineVariant),
      ),
      child: Row(
        children: [
          _tabButton(0, 'Dashboard', Icons.dashboard),
          _tabButton(1, 'Diagnostics', Icons.terminal),
        ],
      ),
    );
  }

  Widget _tabButton(int index, String label, IconData icon) {
    final selected = _tabIndex == index;
    return Expanded(
      child: GestureDetector(
        onTap: () => setState(() => _tabIndex = index),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 100),
          height: 40,
          decoration: BoxDecoration(
            color: selected ? AppTheme.primary : Colors.transparent,
            borderRadius: BorderRadius.circular(AppTheme.radiusFull),
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(
                icon,
                size: 18,
                color: selected
                    ? AppTheme.onPrimary
                    : AppTheme.onSurfaceVariant,
              ),
              const SizedBox(width: 6),
              Text(
                label,
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                  color: selected
                      ? AppTheme.onPrimary
                      : AppTheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  // ------------------------------------------------------------------
  // Dashboard panel (reference "panel-dashboard")
  // ------------------------------------------------------------------

  Widget _dashboardPanel(
    BuildContext context,
    WidgetRef ref,
    DeviceState state,
    LocalTelemetryController localCtrl,
  ) {
    final pumpOn = state.pumpOutput == true;
    final schedState = ref.watch(feedScheduleControllerProvider);
    final schedCount = schedState.schedules.length;

    return RefreshIndicator(
      onRefresh: () => _refreshDashboard(localCtrl),
      child: SingleChildScrollView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 24),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (state.hasSafetyInterlocks || state.faults.isNotEmpty) ...[
              _buildSafetyBanner(context, state),
              const SizedBox(height: 20),
            ],

            // SECTION: FEED — hopper first, then bowl (reference order)
            const DashboardSectionHeader(
              title: 'Feed',
              subtitle: 'Hopper & Bowl',
            ),
            const SizedBox(height: 12),
            _buildHopperCard(context, state),
            const SizedBox(height: 12),
            _buildScaleCard(context, state),

            const SizedBox(height: 20),

            // SECTION: WATER — reservoir + tray in one card; pump chip in header
            DashboardSectionHeader(
              title: 'Water',
              trailing: AppChip(
                label: 'Pump: ${pumpOn ? 'On' : 'Idle'}',
                tone: AppChipTone.neutral,
                icon: Icons.water_drop,
              ),
            ),
            const SizedBox(height: 12),
            WaterSectionCard(state: state),

            const SizedBox(height: 20),

            // SECTION: FEEDING SCHEDULES
            DashboardSectionHeader(
              title: 'Feeding Schedules',
              trailing: AppChip(
                label: '$schedCount ${schedCount == 1 ? 'schedule' : 'schedules'}',
              ),
            ),
            const SizedBox(height: 12),
            SchedulesSummaryCard(
              state: schedState,
              onTap: () => context.push(AppRouter.schedules),
            ),

            const SizedBox(height: 20),

            // SECTION: MANUAL CONTROLS
            _buildActionButtons(context, ref, state),
          ],
        ),
      ),
    );
  }

  // ------------------------------------------------------------------
  // Diagnostics panel (reference "panel-diagnostics")
  // ------------------------------------------------------------------

  Widget _diagnosticsPanel(
    BuildContext context,
    WidgetRef ref,
    DeviceState state,
    LocalTelemetryController localCtrl,
  ) {
    return RefreshIndicator(
      onRefresh: () => _refreshDashboard(localCtrl),
      child: SingleChildScrollView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 24),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const DashboardSectionHeader(
              title: 'ESP32 Hardware Diagnostics',
            ),
            const SizedBox(height: 12),
            _buildConnectionCard(context, ref, state, localCtrl),
            const SizedBox(height: 12),
            _buildPumpCard(context, state),
            const SizedBox(height: 12),
            _buildAugerCard(context, state),
          ],
        ),
      ),
    );
  }

  /// Pull-to-refresh for the paired dashboard: one-shot local telemetry
  /// fetch, a discovery scan when no ESP32 client exists, and a manual
  /// cloud-state refresh. All failures are swallowed — cached state stays.
  Future<void> _refreshDashboard(LocalTelemetryController localCtrl) async {
    try {
      await localCtrl.refreshNow();
      if (ref.read(esp32ClientProvider) == null) {
        await ref.read(deviceDiscoveryControllerProvider.notifier).scanNow();
      }
      await refreshCloudDeviceState(ref);
    } catch (_) {}
  }

  // ------------------------------------------------------------------
  // A. Connection card
  // ------------------------------------------------------------------

  Widget _buildConnectionCard(
    BuildContext context,
    WidgetRef ref,
    DeviceState state,
    LocalTelemetryController localCtrl,
  ) {
    final now = DateTime.now();
    final age = now.difference(state.updatedAt);
    final isLiveLocal =
        state.source == TelemetrySource.local && age < kLocalLiveWindow;
    final settings = ref.watch(esp32SettingsProvider);
    final discovery = ref.watch(deviceDiscoveryControllerProvider);
    final autoDiscovery = settings?.autoDiscovery ?? true;
    final localAsync = ref.watch(localTelemetryProvider);
    final local = localAsync.valueOrNull;
    final localStale =
        local != null &&
        DateTime.now().difference(local.updatedAt) >= kLocalLiveWindow;
    final searching = autoDiscovery && (discovery.isDiscovering || localStale);
    final sourceLabel = switch (state.source) {
      TelemetrySource.local when isLiveLocal => 'LOCAL LIVE',
      TelemetrySource.local => 'LOCAL (STALE)',
      TelemetrySource.cloud => 'CLOUD',
      TelemetrySource.none => 'OFFLINE',
    };
    final (chipTone, chipIcon) = switch (state.source) {
      TelemetrySource.local when isLiveLocal => (
        AppChipTone.good,
        Icons.wifi,
      ),
      TelemetrySource.local => (AppChipTone.warning, Icons.wifi_off),
      TelemetrySource.cloud => (AppChipTone.cloud, Icons.cloud),
      TelemetrySource.none => (AppChipTone.critical, Icons.wifi_off),
    };
    final endpoint = searching
        ? 'Searching for ESP32…'
        : state.esp32Host != null
        ? '${state.esp32Host}:${state.esp32Port ?? settings?.port ?? 80}'
        : settings != null
        ? '${settings.host}:${settings.port}'
        : 'not configured';
    final metrics = <DashboardMetric>[
      DashboardMetric(label: 'ESP32 IP', value: endpoint),
      DashboardMetric(
        label: 'Discovery',
        value: autoDiscovery ? 'Auto LAN' : 'Manual',
      ),
      DashboardMetric(
        label: 'Wi-Fi',
        value: state.source == TelemetrySource.cloud
            ? 'unknown (cloud)'
            : (state.wifiConnected ? 'connected' : 'disconnected'),
      ),
      if (state.wifiRssi != null)
        DashboardMetric(label: 'RSSI', value: '${state.wifiRssi} dBm'),
      if (state.firmware != null)
        DashboardMetric(label: 'Firmware', value: state.firmware!),
      if (state.uptimeMs != null)
        DashboardMetric(
          label: 'Uptime',
          value: _formatDuration(state.uptimeMs!),
        ),
    ];

    return DashboardCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Device Connection',
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                        color: AppTheme.onSurface,
                      ),
                    ),
                    SizedBox(height: 2),
                    Text(
                      'ESP32 telemetry source',
                      style: TextStyle(
                        fontSize: 11,
                        color: AppTheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: AppTheme.spaceSm),
              AppChip(label: sourceLabel, tone: chipTone, icon: chipIcon),
            ],
          ),
          const SizedBox(height: 2),
          Align(
            alignment: Alignment.centerRight,
            child: Text(
              'updated ${_formatAge(age)} ago',
              style: const TextStyle(
                fontSize: 11,
                color: AppTheme.onSurfaceVariant,
              ),
            ),
          ),
          const SizedBox(height: AppTheme.spaceMd),
          DashboardMetricPanel(metrics: metrics),
          if (localCtrl.lastError != null &&
              state.source != TelemetrySource.local)
            Padding(
              padding: const EdgeInsets.only(top: AppTheme.spaceSm),
              child: Text(
                'Last local error: ${localCtrl.lastError}',
                softWrap: true,
                style: const TextStyle(fontSize: 11, color: AppTheme.error),
              ),
            ),
        ],
      ),
    );
  }

  // ------------------------------------------------------------------
  // B. HX711 feed bowl
  // ------------------------------------------------------------------

  Widget _buildScaleCard(BuildContext context, DeviceState state) {
    final weightText = state.scaleWeightG == null
        ? '—'
        : '${state.scaleWeightG!.toStringAsFixed(1)} g';
    final calibrated = state.scaleCalibrated == true;

    return DashboardSensorCard(
      icon: Icons.scale,
      title: 'Feed Bowl',
      subtitle: 'HX711 Load Cell',
      statusChip: _statusChip(
        state.scaleReady == true ? 'READY' : 'NOT READY',
        state.scaleReady == true ? AppTheme.primary : AppTheme.outline,
        icon: state.scaleReady == true
            ? Icons.check_circle
            : Icons.cancel_outlined,
      ),
      metrics: [
        DashboardMetric(
          label: 'Raw counts',
          value: '${state.scaleRawCounts ?? '—'}',
        ),
        DashboardMetric(
          label: 'Weight',
          value: calibrated ? weightText : '$weightText (uncalibrated)',
          emphasized: true,
        ),
        DashboardMetric(
          label: 'Calibration',
          value: calibrated ? 'Calibrated' : 'Uncalibrated',
          valueColor: calibrated ? AppTheme.primary : AppTheme.secondary,
        ),
        DashboardMetric(
          label: 'Validity',
          value: _boolLabel(state.scaleValid),
          valueColor: _validColor(state.scaleValid),
        ),
        DashboardMetric(
          label: 'Freshness',
          value: _boolLabel(state.scaleFresh),
          valueColor: _validColor(state.scaleFresh),
        ),
        if (state.scaleSampleAgeMs != null)
          DashboardMetric(
            label: 'Sample age',
            value: '${state.scaleSampleAgeMs} ms',
          ),
      ],
      footer: state.scaleValid == false
          ? const [
              Text(
                'Invalid sample — value shown is raw/uncalibrated only',
                style: TextStyle(fontSize: 11, color: AppTheme.error),
              ),
            ]
          : const [],
    );
  }

  // ------------------------------------------------------------------
  // C. HC-SR04 feed hopper
  // ------------------------------------------------------------------

  Widget _buildHopperCard(BuildContext context, DeviceState state) {
    final pct = state.hopperPercent;
    return DashboardSensorCard(
      icon: Icons.grain,
      title: 'Feed Hopper',
      subtitle: 'HC-SR04 Ultrasonic',
      statusChip: pct == null
          ? const AppChip(
              label: 'NO DATA',
              tone: AppChipTone.neutral,
              icon: Icons.help_outline,
            )
          : AppChip(
              label: '${pct.clamp(0, 100).round()}%',
              tone: AppChipTone.good,
              icon: Icons.check_circle,
            ),
      metrics: [
        DashboardMetric(
          label: 'Distance',
          value: state.hopperDistanceCm == null
              ? '—'
              : '${state.hopperDistanceCm!.toStringAsFixed(1)} cm',
          emphasized: true,
        ),
        DashboardMetric(
          label: 'Fill',
          value: pct == null ? '—' : '${pct.clamp(0, 100).round()}%',
          emphasized: true,
        ),
        if (state.hopperValidPings != null)
          DashboardMetric(
            label: 'Valid pings',
            value: '${state.hopperValidPings}',
          ),
        DashboardMetric(
          label: 'Validity',
          value: _boolLabel(state.hopperValid),
          valueColor: _validColor(state.hopperValid),
        ),
        DashboardMetric(
          label: 'Freshness',
          value: _boolLabel(state.hopperFresh),
          valueColor: _validColor(state.hopperFresh),
        ),
        if (state.hopperCycleAgeMs != null)
          DashboardMetric(
            label: 'Cycle age',
            value: '${state.hopperCycleAgeMs} ms',
          ),
      ],
      footer: const [
        Text(
          'Echo response valid ≠ physically verified fill level',
          style: TextStyle(fontSize: 11, color: AppTheme.onSurfaceVariant),
        ),
      ],
    );
  }

  // ------------------------------------------------------------------
  // E. Water pump (display + manual refill control) — Diagnostics panel
  // ------------------------------------------------------------------

  Widget _buildPumpCard(BuildContext context, DeviceState state) {
    final outputOn = state.pumpOutput == true;
    return DashboardSensorCard(
      icon: Icons.opacity,
      title: 'Water Pump',
      subtitle: 'Commanded GPIO output',
      statusChip: _statusChip(
        outputOn ? 'ON' : 'OFF',
        outputOn ? AppTheme.primary : AppTheme.outline,
        icon: outputOn ? Icons.power_settings_new : Icons.power_off,
      ),
      metrics: [
        DashboardMetric(
          label: 'Output',
          value: outputOn ? 'ON' : 'OFF',
          emphasized: true,
        ),
        DashboardMetric(
          label: 'Firmware state',
          value: formatFirmwareState(state.pumpFirmwareState),
        ),
        DashboardMetric(
          label: 'Reservoir lockout',
          value: _boolLabel(state.pumpLockout),
          valueColor: state.pumpLockout == true ? AppTheme.error : null,
        ),
        DashboardMetric(
          label: 'Fault',
          value: _boolLabel(state.pumpFault),
          valueColor: state.pumpFault == true ? AppTheme.error : null,
        ),
      ],
      footer: [
        Padding(
          padding: const EdgeInsets.only(top: 2),
          child: Row(
            children: [
              const Icon(
                Icons.lock_outline,
                size: 14,
                color: AppTheme.onSurfaceVariant,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  'Auto-refills the tray when P19 reads low; manual Refill '
                  'Water runs a bounded 5 s cycle. Both are guarded by the '
                  'P25 reservoir interlock, P19 full shutoff, and a 30 s '
                  'dry-run cutoff. Output is the commanded GPIO latch, not '
                  'motor confirmation.',
                  style: const TextStyle(
                    fontSize: 11,
                    color: AppTheme.onSurfaceVariant,
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  // ------------------------------------------------------------------
  // F. Feed auger
  // ------------------------------------------------------------------

  Widget _buildAugerCard(BuildContext context, DeviceState state) {
    final outputOn = state.augerOutput == true;
    return DashboardSensorCard(
      icon: Icons.settings_input_component,
      title: 'Feed Auger',
      subtitle: 'Commanded GPIO output',
      statusChip: _statusChip(
        outputOn ? 'ON' : 'OFF',
        outputOn ? AppTheme.primary : AppTheme.outline,
        icon: outputOn ? Icons.power_settings_new : Icons.power_off,
      ),
      metrics: [
        DashboardMetric(
          label: 'Output',
          value: outputOn ? 'ON' : 'OFF',
          emphasized: true,
        ),
        DashboardMetric(
          label: 'Firmware state',
          value: formatFirmwareState(state.augerFirmwareState),
        ),
        DashboardMetric(
          label: 'Fault',
          value: _boolLabel(state.augerFault),
          valueColor: state.augerFault == true ? AppTheme.error : null,
        ),
      ],
    );
  }

  // ------------------------------------------------------------------
  // G. Safety banner
  // ------------------------------------------------------------------

  Widget _buildSafetyBanner(BuildContext context, DeviceState state) {
    final interlocks = state.safetyInterlocks;
    final faults = state.faults;

    return Container(
      padding: const EdgeInsets.all(AppTheme.spaceMd),
      decoration: BoxDecoration(
        color: AppTheme.errorContainer,
        borderRadius: BorderRadius.circular(AppTheme.radiusLg),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Safety interlocks (protection conditions)
          if (interlocks.isNotEmpty) ...[
            Row(
              children: [
                const Icon(Icons.lock, color: AppTheme.error, size: 20),
                const SizedBox(width: AppTheme.spaceSm),
                const Text(
                  'Safety Status',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: AppTheme.error,
                  ),
                ),
              ],
            ),
            const SizedBox(height: AppTheme.spaceSm),
            ...interlocks.map(
              (interlock) => Padding(
                padding: const EdgeInsets.only(bottom: 6),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Container(
                      width: 6,
                      height: 6,
                      margin: const EdgeInsets.only(top: 6),
                      decoration: const BoxDecoration(
                        color: AppTheme.error,
                        shape: BoxShape.circle,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            interlock.shortLabel,
                            style: const TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                              color: AppTheme.error,
                            ),
                          ),
                          Text(
                            interlock.explanation,
                            style: const TextStyle(
                              fontSize: 12,
                              color: AppTheme.onErrorContainer,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
            if (faults.isNotEmpty) const SizedBox(height: AppTheme.spaceMd),
          ],
          // Hardware/system faults
          if (faults.isNotEmpty) ...[
            Row(
              children: [
                const Icon(
                  Icons.warning_amber,
                  color: AppTheme.error,
                  size: 20,
                ),
                const SizedBox(width: AppTheme.spaceSm),
                const Text(
                  'System Faults',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: AppTheme.error,
                  ),
                ),
              ],
            ),
            const SizedBox(height: AppTheme.spaceSm),
            Wrap(
              spacing: AppTheme.spaceSm,
              runSpacing: AppTheme.spaceSm,
              children: faults
                  .map(
                    (f) => Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: AppTheme.spaceSm,
                        vertical: 4,
                      ),
                      decoration: BoxDecoration(
                        color: AppTheme.error.withValues(alpha: 0.15),
                        borderRadius: BorderRadius.circular(AppTheme.radiusSm),
                      ),
                      child: Text(
                        formatFaultCode(f),
                        style: const TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w500,
                          color: AppTheme.error,
                        ),
                      ),
                    ),
                  )
                  .toList(),
            ),
          ],
        ],
      ),
    );
  }

  // ------------------------------------------------------------------
  // Action buttons (Feed Now, Refill Water, E-stop, Reset, Tare)
  // ------------------------------------------------------------------

  Widget _buildActionButtons(
    BuildContext context,
    WidgetRef ref,
    DeviceState state,
  ) {
    final canFeed = state.canFeed;
    final canRefill = state.canRefillWater;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const DashboardSectionHeader(
          title: 'Manual Controls',
          subtitle: 'Confirmation required',
        ),
        const SizedBox(height: AppTheme.spaceMd),
        SizedBox(
          width: double.infinity,
          child: ElevatedButton.icon(
            onPressed: canFeed
                ? () => _showFeedConfirmation(context, ref)
                : null,
            icon: const Icon(Icons.agriculture, size: 20),
            label: const Text('Feed Now'),
            style: ElevatedButton.styleFrom(
              backgroundColor: AppTheme.primary,
              foregroundColor: AppTheme.onPrimary,
              disabledBackgroundColor: AppTheme.surfaceContainerHigh,
              disabledForegroundColor: AppTheme.onSurfaceVariant,
              elevation: 0,
              minimumSize: const Size(0, 50),
              padding: const EdgeInsets.symmetric(
                horizontal: AppTheme.spaceXl,
                vertical: AppTheme.spaceMd,
              ),
              textStyle: const TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.w600,
              ),
              shape: const StadiumBorder(),
            ),
          ),
        ),
        const SizedBox(height: AppTheme.spaceMd),
        Row(
          children: [
            Expanded(
              child: _secondaryActionButton(
                icon: Icons.water_drop,
                label: 'Refill Water',
                onPressed: canRefill
                    ? () => _sendCommand(context, ref, CommandType.refillWater)
                    : null,
              ),
            ),
            const SizedBox(width: AppTheme.spaceMd),
            Expanded(
              child: _secondaryActionButton(
                icon: Icons.straighten,
                label: 'Tare Scale',
                onPressed: () =>
                    _sendCommand(context, ref, CommandType.tareScale),
              ),
            ),
          ],
        ),
        const SizedBox(height: AppTheme.spaceMd),
        Row(
          children: [
            Expanded(
              child: _secondaryActionButton(
                icon: Icons.restart_alt,
                label: 'Reset Faults',
                onPressed: () =>
                    _sendCommand(context, ref, CommandType.resetFaults),
              ),
            ),
            const SizedBox(width: AppTheme.spaceMd),
            Expanded(
              child: _destructiveActionButton(
                icon: Icons.warning_amber,
                label: 'Emergency Stop',
                onPressed: () =>
                    _sendCommand(context, ref, CommandType.emergencyStop),
              ),
            ),
          ],
        ),
        if (!canRefill)
          _actionDisabledNotice(_refillWaterDisabledReason(state)),
        if (!canFeed)
          _actionDisabledNotice(
            'Feed disabled — check connection, E-stop, and fault status',
          ),
      ],
    );
  }

  Widget _secondaryActionButton({
    required IconData icon,
    required String label,
    required VoidCallback? onPressed,
  }) {
    return OutlinedButton(
      onPressed: onPressed,
      style: OutlinedButton.styleFrom(
        foregroundColor: AppTheme.onSurface,
        disabledForegroundColor: AppTheme.onSurfaceVariant,
        backgroundColor: AppTheme.surface,
        side: const BorderSide(color: AppTheme.outlineStrong),
        minimumSize: const Size(0, 48),
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 10),
        textStyle: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
        shape: const StadiumBorder(),
      ),
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 18, color: AppTheme.primary),
            const SizedBox(width: 4),
            Text(label, softWrap: false),
          ],
        ),
      ),
    );
  }

  Widget _destructiveActionButton({
    required IconData icon,
    required String label,
    required VoidCallback onPressed,
  }) {
    return ElevatedButton(
      onPressed: onPressed,
      style: ElevatedButton.styleFrom(
        backgroundColor: AppTheme.error,
        foregroundColor: AppTheme.onError,
        disabledBackgroundColor: AppTheme.surfaceContainerHigh,
        disabledForegroundColor: AppTheme.onSurfaceVariant,
        elevation: 0,
        minimumSize: const Size(0, 48),
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 10),
        textStyle: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
        shape: const StadiumBorder(),
      ),
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 18),
            const SizedBox(width: 4),
            Text(label, softWrap: false),
          ],
        ),
      ),
    );
  }

  Widget _actionDisabledNotice(String message) {
    return Container(
      margin: const EdgeInsets.only(top: AppTheme.spaceSm),
      padding: const EdgeInsets.symmetric(
        horizontal: AppTheme.spaceMd,
        vertical: 10,
      ),
      decoration: BoxDecoration(
        color: AppTheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(AppTheme.radiusLg),
      ),
      child: Row(
        children: [
          const Icon(Icons.lock_clock, color: AppTheme.outline, size: 20),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              message,
              style: const TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w500,
                color: AppTheme.onSurfaceVariant,
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// Human-readable reason Refill Water is disabled, mirroring the
  /// [DeviceState.canRefillWater] gate. Returns a generic fallback if the
  /// state changed between build and tap.
  String _refillWaterDisabledReason(DeviceState state) {
    if (state.source == TelemetrySource.none) {
      return 'Refill disabled — device offline';
    }
    if (state.estop == true) {
      return 'Refill disabled — emergency stop active';
    }
    if (state.pumpOutput == true ||
        state.pumpFirmwareState == 'WATER_REFILLING' ||
        state.pumpFirmwareState == 'REFILLING') {
      return 'Refill disabled — refill already in progress';
    }
    if (state.pumpLockout == true ||
        state.reservoirState == ReservoirState.reservoirEmpty) {
      return 'Refill disabled — reservoir empty, pump locked out';
    }
    if (state.pumpFault == true || state.faults.isNotEmpty) {
      return 'Refill disabled — pump fault active, reset required';
    }
    return 'Refill disabled — check connection, E-stop, and fault status';
  }

  // ------------------------------------------------------------------
  // ESP32 settings dialog
  // ------------------------------------------------------------------

  void _showEsp32Settings(BuildContext context) {
    showDialog(context: context, builder: (_) => const _Esp32SettingsDialog());
  }

  void _showFeedConfirmation(BuildContext context, WidgetRef ref) {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (sheetContext) => _FeedConfirmationSheet(
        onConfirm: () {
          Navigator.pop(sheetContext);
          _sendCommand(context, ref, CommandType.feedNow);
        },
      ),
    );
  }

  /// Submit a command via [CommandRepository] and wait for ESP32 acknowledgement.
  Future<void> _sendCommand(
    BuildContext context,
    WidgetRef ref,
    CommandType type,
  ) async {
    final repo = ref.read(commandRepositoryProvider);

    AppToast.show(context, 'Sending ${type.value} — awaiting confirmation...');

    try {
      final sent = await repo.sendCommand(
        DeviceCommand(
          id: '',
          type: type,
          status: CommandStatus.pending,
          createdAt: DateTime.now(),
        ),
      );

      if (!context.mounted) return;
      final result = sent.isTerminal
          ? sent
          : await repo.commandStream
                .firstWhere(
                  (cmd) =>
                      cmd.id == sent.id && cmd.status != CommandStatus.pending,
                )
                .timeout(const Duration(seconds: 15));

      if (!context.mounted) return;
      final detail = (result.reason != null && result.reason!.isNotEmpty)
          ? ' (${result.reason})'
          : '';
      final (message, isError) = switch (result.status) {
        CommandStatus.executed => ('${type.value}: executed$detail', false),
        CommandStatus.accepted => (
          '${type.value}: queued on device$detail',
          false,
        ),
        CommandStatus.rejected => ('${type.value}: rejected$detail', true),
        CommandStatus.uncertain => (
          '${type.value}: outcome uncertain — verify live telemetry before retrying',
          true,
        ),
        CommandStatus.done => ('${type.value}: done$detail', false),
        CommandStatus.failed => ('${type.value}: failed$detail', true),
        CommandStatus.pending => (
          '${type.value}: submitted — waiting for device response',
          false,
        ),
      };
      if (isError) {
        AppToast.showError(context, message);
      } else {
        AppToast.showSuccess(context, message);
      }
    } on TimeoutException {
      if (!context.mounted) return;
      AppToast.show(
        context,
        '${type.value} submitted — waiting for device response',
      );
    } catch (e) {
      if (!context.mounted) return;
      AppToast.showError(context, 'Failed to send ${type.value}: $e');
    }
  }

  // ------------------------------------------------------------------
  // Shared widgets / formatting
  // ------------------------------------------------------------------

  Widget _statusChip(String label, Color color, {IconData? icon}) {
    return AppChip(
      label: label,
      tone: AppChipTone.neutral,
      color: color,
      icon: icon,
    );
  }

  String _boolLabel(bool? v) => v == null ? 'unknown' : (v ? 'yes' : 'no');

  Color? _validColor(bool? v) {
    if (v == null) return AppTheme.onSurfaceVariant;
    return v ? AppTheme.primary : AppTheme.error;
  }

  String _formatAge(Duration d) {
    if (d.inSeconds < 60) return '${d.inSeconds}s';
    if (d.inMinutes < 60) return '${d.inMinutes}m ${d.inSeconds % 60}s';
    return '${d.inHours}h ${d.inMinutes % 60}m';
  }

  String _formatClock(DateTime dt) {
    final h = dt.hour % 12 == 0 ? 12 : dt.hour % 12;
    final mm = dt.minute.toString().padLeft(2, '0');
    return '$h:$mm ${dt.hour < 12 ? 'AM' : 'PM'}';
  }

  String _formatDuration(int ms) {
    final d = Duration(milliseconds: ms);
    if (d.inDays > 0) {
      return '${d.inDays}d ${d.inHours % 24}h ${d.inMinutes % 60}m';
    }
    if (d.inHours > 0) return '${d.inHours}h ${d.inMinutes % 60}m';
    if (d.inMinutes > 0) return '${d.inMinutes}m ${d.inSeconds % 60}s';
    return '${d.inSeconds}s';
  }
}

/// Shown when Supabase mode is active but no controller is bound to the
/// signed-in account. Replaces the live dashboard until pairing completes.
class _UnpairedGate extends ConsumerWidget {
  const _UnpairedGate();

  Future<void> _signOut(BuildContext context, WidgetRef ref) async {
    final supabase = SupabaseClient.client;
    if (supabase != null) {
      await supabase.client.auth.signOut();
    }
    ref.read(currentUserProfileProvider.notifier).state = null;
    if (context.mounted) {
      context.go(AppRouter.auth);
    }
  }

  /// Pull-to-refresh while unpaired: re-check the account's owned device in
  /// Supabase and run a LAN discovery scan. Errors are swallowed so the
  /// indicator always dismisses cleanly.
  Future<void> _refreshPairing(WidgetRef ref) async {
    try {
      final discovery = ref.read(deviceDiscoveryControllerProvider.notifier);
      await Future.wait([discovery.syncOwnedDevice(), discovery.scanNow()]);
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return LayoutBuilder(
      builder: (context, constraints) {
        return RefreshIndicator(
          onRefresh: () => _refreshPairing(ref),
          child: SingleChildScrollView(
            physics: const AlwaysScrollableScrollPhysics(),
            padding: const EdgeInsets.all(AppTheme.spaceXl),
            child: ConstrainedBox(
              constraints: BoxConstraints(
                minHeight: constraints.maxHeight - AppTheme.spaceXl * 2,
              ),
              child: Center(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Container(
                      width: 72,
                      height: 72,
                      decoration: BoxDecoration(
                        color: AppTheme.primaryContainer,
                        borderRadius: BorderRadius.circular(AppTheme.radiusXl),
                      ),
                      child: const Icon(
                        Icons.sensors,
                        color: AppTheme.onPrimary,
                        size: 40,
                      ),
                    ),
                    const SizedBox(height: AppTheme.spaceLg),
                    Text(
                      'No Coop Controller Paired',
                      style: Theme.of(context).textTheme.titleLarge
                          ?.copyWith(fontWeight: FontWeight.w600),
                      textAlign: TextAlign.center,
                    ),
                    const SizedBox(height: AppTheme.spaceMd),
                    const Text(
                      '1. Press the Pair button on the ESP32 controller so the blue '
                      'LED blinks rapidly for 30 seconds.\n\n'
                      '2. Make sure your phone is on the same 2.4 GHz Wi-Fi network '
                      'as the controller.\n\n'
                      '3. Tap Pair Controller below and select your device.',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 14,
                        color: AppTheme.onSurfaceVariant,
                        height: 1.5,
                      ),
                    ),
                    const SizedBox(height: AppTheme.spaceXl),
                    SizedBox(
                      width: double.infinity,
                      child: ElevatedButton.icon(
                        onPressed: () => showPairControllerSheet(context),
                        icon: const Icon(Icons.link),
                        label: const Text('Pair Controller'),
                      ),
                    ),
                    const SizedBox(height: AppTheme.spaceSm),
                    TextButton.icon(
                      onPressed: () => _signOut(context, ref),
                      icon: const Icon(Icons.logout, size: 18),
                      label: const Text('Sign Out'),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

/// Bottom sheet driving [DevicePairingController]: LAN scan for controllers
/// with an open pairing window, then pair + account binding.
class PairControllerSheet extends ConsumerStatefulWidget {
  const PairControllerSheet({super.key});

  @override
  ConsumerState<PairControllerSheet> createState() =>
      _PairControllerSheetState();
}

class _PairControllerSheetState extends ConsumerState<PairControllerSheet> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      ref.read(devicePairingControllerProvider.notifier).scan();
    });
  }

  @override
  Widget build(BuildContext context) {
    final pairing = ref.watch(devicePairingControllerProvider);
    final controller = ref.read(devicePairingControllerProvider.notifier);

    ref.listen<DevicePairingState>(devicePairingControllerProvider, (
      prev,
      next,
    ) {
      if (next.status == DevicePairingStatus.success && mounted) {
        AppToast.showSuccess(
          context,
          'Controller paired'
          '${next.pairedDeviceName != null ? ': ${next.pairedDeviceName}' : ''}',
        );
        Navigator.of(context).pop();
        controller.reset();
      }
    });

    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(
          AppTheme.spaceLg,
          AppTheme.spaceMd,
          AppTheme.spaceLg,
          AppTheme.spaceLg,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Center(
              child: Container(
                width: 40,
                height: 4,
                decoration: BoxDecoration(
                  color: AppTheme.surfaceContainerHighest,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
            const SizedBox(height: AppTheme.spaceMd),
            Text(
              'Pair Controller',
              style: Theme.of(context).textTheme.titleMedium
                  ?.copyWith(fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: AppTheme.spaceSm),
            _buildBody(context, ref, pairing, controller),
          ],
        ),
      ),
    );
  }

  Widget _buildBody(
    BuildContext context,
    WidgetRef ref,
    DevicePairingState pairing,
    DevicePairingController controller,
  ) {
    switch (pairing.status) {
      case DevicePairingStatus.scanning:
        return const _PairingProgress(
          icon: Icons.wifi_find,
          title: 'Scanning for controllers…',
          subtitle:
              'Press the Pair button on the ESP32 so the blue LED blinks.',
        );
      case DevicePairingStatus.pairingLocal:
        return const _PairingProgress(
          icon: Icons.sync,
          title: 'Connecting to controller…',
          subtitle: 'Requesting a fresh pairing token over LAN.',
        );
      case DevicePairingStatus.bindingCloud:
        return const _PairingProgress(
          icon: Icons.cloud_upload_outlined,
          title: 'Binding to your account…',
          subtitle: 'Securing the controller to your CoopControl account.',
        );
      case DevicePairingStatus.selectingDevice:
      case DevicePairingStatus.idle:
      case DevicePairingStatus.error:
      case DevicePairingStatus.success:
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (pairing.candidates.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: AppTheme.spaceMd),
                child: Text(
                  pairing.error ??
                      'No controllers with an open pairing window were found.',
                  style: const TextStyle(
                    fontSize: 13,
                    color: AppTheme.onSurfaceVariant,
                  ),
                ),
              )
            else ...[
              const Text(
                'Select the controller to pair:',
                style: TextStyle(
                  fontSize: 13,
                  color: AppTheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: AppTheme.spaceSm),
              ...pairing.candidates.map(
                (c) => ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.memory),
                  title: Text('${c.host}:${c.port}'),
                  subtitle: Text(
                    c.deviceId.isNotEmpty ? c.deviceId : 'Unknown device',
                    style: const TextStyle(fontSize: 11),
                  ),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => controller.pairWith(c),
                ),
              ),
            ],
            if (pairing.status == DevicePairingStatus.error &&
                pairing.error != null)
              Padding(
                padding: const EdgeInsets.only(top: AppTheme.spaceSm),
                child: Text(
                  pairing.error!,
                  style: const TextStyle(fontSize: 12, color: AppTheme.error),
                ),
              ),
            const SizedBox(height: AppTheme.spaceMd),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: controller.isBusy
                        ? null
                        : () => controller.scan(),
                    icon: const Icon(Icons.refresh, size: 18),
                    label: const Text('Scan Again'),
                  ),
                ),
                const SizedBox(width: AppTheme.spaceSm),
                Expanded(
                  child: TextButton(
                    onPressed: () => Navigator.of(context).pop(),
                    child: const Text('Close'),
                  ),
                ),
              ],
            ),
          ],
        );
    }
  }
}

class _PairingProgress extends StatelessWidget {
  final IconData icon;
  final String title;
  final String subtitle;

  const _PairingProgress({
    required this.icon,
    required this.title,
    required this.subtitle,
  });

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: AppTheme.spaceLg),
      child: Column(
        children: [
          const SizedBox(
            width: 28,
            height: 28,
            child: CircularProgressIndicator(strokeWidth: 3),
          ),
          const SizedBox(height: AppTheme.spaceMd),
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(icon, size: 18, color: AppTheme.primary),
              const SizedBox(width: 8),
              Flexible(
                child: Text(
                  title,
                  style: const TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            subtitle,
            textAlign: TextAlign.center,
            style: const TextStyle(
              fontSize: 12,
              color: AppTheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }
}

/// Opens the controller pairing bottom sheet.
Future<void> showPairControllerSheet(BuildContext context) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    builder: (_) => const PairControllerSheet(),
  );
}

/// Dialog for configuring the ESP32 local IP/port (persisted).
class _Esp32SettingsDialog extends ConsumerStatefulWidget {
  const _Esp32SettingsDialog();

  @override
  ConsumerState<_Esp32SettingsDialog> createState() =>
      _Esp32SettingsDialogState();
}

class _Esp32SettingsDialogState extends ConsumerState<_Esp32SettingsDialog> {
  final _hostController = TextEditingController();
  final _portController = TextEditingController();
  final _tokenController = TextEditingController();
  String? _error;

  @override
  void initState() {
    super.initState();
    final settings = ref.read(esp32SettingsProvider);
    if (settings != null) {
      _hostController.text = settings.host;
      _portController.text = '${settings.port}';
      _tokenController.text = settings.token;
    } else {
      _hostController.text = Esp32Settings.configuredDefaultHost;
      _portController.text = '${Esp32Settings.configuredDefaultPort}';
      _tokenController.text = '';
    }
  }

  @override
  void dispose() {
    _hostController.dispose();
    _portController.dispose();
    _tokenController.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final settings = ref.read(esp32SettingsProvider);
    final autoDiscovery = settings?.autoDiscovery ?? true;
    final String host;
    final int port;
    if (autoDiscovery) {
      // Auto mode: keep the last discovered endpoint; fields are hidden.
      host = settings?.host ?? _hostController.text.trim();
      port =
          settings?.port ??
          int.tryParse(_portController.text.trim()) ??
          Esp32Settings.configuredDefaultPort;
    } else {
      host = _hostController.text.trim();
      port = int.tryParse(_portController.text.trim()) ?? 0;
      if (!Esp32Settings.isValidHost(host)) {
        setState(() => _error = 'Invalid host address');
        return;
      }
      if (port < 1 || port > 65535) {
        setState(() => _error = 'Port must be 1–65535');
        return;
      }
    }
    try {
      await ref
          .read(esp32SettingsProvider.notifier)
          .update(
            host: host,
            port: port,
            token: _tokenController.text,
            autoDiscovery: autoDiscovery,
          );
      if (mounted) {
        AppToast.showSuccess(context, 'ESP32 connection saved');
        Navigator.pop(context);
      }
    } catch (e) {
      setState(() => _error = '$e');
    }
  }

  Future<void> _unpair() async {
    final settings = ref.read(esp32SettingsProvider);
    final deviceId = settings?.pairedDeviceId ?? '';
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Unpair Controller?'),
        content: Text(
          'This removes the controller binding from your account'
          '${settings?.pairedDeviceName.isNotEmpty == true ? ' (${settings!.pairedDeviceName})' : ''}.'
          '\n\nThe controller stays on your Wi-Fi; you can pair it again '
          'later with the physical Pair button.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: AppTheme.error),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Unpair'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    try {
      final repo = ref.read(supabaseDeviceRepositoryProvider);
      if (repo != null && deviceId.isNotEmpty) {
        await repo.unpairDevice(deviceId);
      }
    } catch (_) {
      // Cloud unpair is best-effort — local state is cleared regardless.
    }
    await ref.read(esp32SettingsProvider.notifier).clearPairing();
    ref.read(localTelemetryProvider.notifier).setActive(false);
    if (mounted) {
      AppToast.showSuccess(context, 'Controller unpaired');
      Navigator.pop(context);
    }
  }

  @override
  Widget build(BuildContext context) {
    final settings = ref.watch(esp32SettingsProvider);
    final autoDiscovery = settings?.autoDiscovery ?? true;
    final discovery = ref.watch(deviceDiscoveryControllerProvider);
    final paired = settings?.isPaired == true;
    return AlertDialog(
      title: const Text('ESP32 Connection'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (paired) ...[
            const Text(
              'Paired Controller',
              style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 4),
            Text(
              settings?.pairedDeviceName.isNotEmpty == true
                  ? settings!.pairedDeviceName
                  : 'CoopControl ESP32',
              style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
            ),
            Text(
              settings?.pairedDeviceId ?? '',
              style: const TextStyle(
                fontSize: 11,
                color: AppTheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: AppTheme.spaceSm),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: () => showPairControllerSheet(context),
                    icon: const Icon(Icons.link, size: 18),
                    label: const Text('Re-pair Controller'),
                  ),
                ),
                const SizedBox(width: AppTheme.spaceSm),
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: _unpair,
                    icon: const Icon(
                      Icons.link_off,
                      size: 18,
                      color: AppTheme.error,
                    ),
                    label: const Text(
                      'Unpair',
                      style: TextStyle(color: AppTheme.error),
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: AppTheme.spaceMd),
            const Divider(height: 1),
            const SizedBox(height: AppTheme.spaceMd),
          ],
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text(
              'Automatic LAN Discovery',
              style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
            ),
            subtitle: const Text(
              'Find the ESP32 on the local network automatically',
              style: TextStyle(fontSize: 12),
            ),
            value: autoDiscovery,
            onChanged: (v) =>
                ref.read(esp32SettingsProvider.notifier).setAutoDiscovery(v),
          ),
          if (autoDiscovery) ...[
            Row(
              children: [
                Expanded(
                  child: Text(
                    'Discovered: ${settings?.host ?? '—'}'
                    ':${settings?.port ?? 80}',
                    style: const TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: AppTheme.onSurface,
                    ),
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                TextButton.icon(
                  onPressed: discovery.isDiscovering
                      ? null
                      : () => ref
                            .read(deviceDiscoveryControllerProvider.notifier)
                            .scanNow(),
                  icon: const Icon(Icons.wifi_find, size: 18),
                  label: Text(
                    discovery.isDiscovering ? 'Scanning…' : 'Scan Now',
                  ),
                ),
              ],
            ),
            if (discovery.lastError != null)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                  discovery.lastError!,
                  style: const TextStyle(fontSize: 11, color: AppTheme.error),
                ),
              ),
            const SizedBox(height: 8),
          ] else ...[
            const Text(
              'Enter the ESP32 local IP address. It may change when the '
              'router reassigns DHCP leases.',
              style: TextStyle(fontSize: 12, color: AppTheme.onSurfaceVariant),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _hostController,
              decoration: const InputDecoration(
                labelText: 'ESP32 IP / hostname',
                hintText: '192.168.1.50',
                border: OutlineInputBorder(),
              ),
              keyboardType: TextInputType.url,
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _portController,
              decoration: const InputDecoration(
                labelText: 'Port',
                border: OutlineInputBorder(),
              ),
              keyboardType: TextInputType.number,
            ),
            const SizedBox(height: 8),
          ],
          TextField(
            controller: _tokenController,
            obscureText: true,
            decoration: const InputDecoration(
              labelText: 'Device Token',
              hintText: 'LOCAL_API_TOKEN from secrets.h',
              helperText:
                  'Use coopcontrol.local or your ESP32 LAN IP for Host.',
              border: OutlineInputBorder(),
            ),
          ),
          if (_error != null)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(
                _error!,
                style: const TextStyle(fontSize: 12, color: AppTheme.error),
              ),
            ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        ElevatedButton(onPressed: _save, child: const Text('Save')),
      ],
    );
  }
}

class _FeedConfirmationSheet extends StatelessWidget {
  final VoidCallback onConfirm;

  const _FeedConfirmationSheet({required this.onConfirm});

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.only(top: 100),
      decoration: const BoxDecoration(
        color: AppTheme.surface,
        borderRadius: BorderRadius.vertical(
          top: Radius.circular(AppTheme.radiusXl),
        ),
      ),
      padding: const EdgeInsets.all(AppTheme.spaceXl),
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
              const Icon(
                Icons.warning_amber,
                color: AppTheme.primary,
                size: 24,
              ),
              const SizedBox(width: AppTheme.spaceSm),
              const Expanded(
                child: Text(
                  'Dispense Feed Now?',
                  style: TextStyle(
                    fontSize: 18,
                    height: 24 / 18,
                    fontWeight: FontWeight.w700,
                    color: AppTheme.onSurface,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: AppTheme.spaceSm),
          const Text(
            'This will activate the feed auger immediately and dispense a '
            'portion into the feed bowl. The ESP32 re-checks E-stop, faults, '
            'and hopper state before running.',
            style: TextStyle(
              fontSize: 14,
              height: 20 / 14,
              color: AppTheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: AppTheme.spaceXl),
          Row(
            children: [
              Expanded(
                child: OutlinedButton(
                  onPressed: () => Navigator.pop(context),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: AppTheme.onSurface,
                    backgroundColor: AppTheme.surface,
                    side: const BorderSide(color: AppTheme.outlineStrong),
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
                  onPressed: onConfirm,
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
                  child: const Text('Confirm'),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
