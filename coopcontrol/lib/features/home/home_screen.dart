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
import '../auth/auth_screen.dart';
import '../schedules/schedules_summary_card.dart';
import 'water_tray_card.dart';

final commandRepositoryProvider = Provider<CommandRepository>((ref) {
  final supabase = SupabaseClient.client;
  final deviceId = SupabaseClient.deviceId;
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

  /// Poll only while the dashboard is visible AND the app is foregrounded.
  void _syncPolling() {
    ref.read(localTelemetryProvider.notifier).setActive(_appActive && mounted);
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

    return Scaffold(
      appBar: AppBar(
        title: const Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'CoopControl',
              style: TextStyle(
                fontSize: 10,
                fontWeight: FontWeight.w500,
                letterSpacing: 1.0,
              ),
            ),
            Text(
              'Home',
              style: TextStyle(fontSize: 20, fontWeight: FontWeight.w400),
            ),
          ],
        ),
        leading: Container(
          margin: const EdgeInsets.all(8),
          decoration: BoxDecoration(
            color: AppTheme.primaryContainer,
            borderRadius: BorderRadius.circular(AppTheme.radiusMd),
          ),
          child: const Icon(Icons.eco, color: AppTheme.onPrimary),
        ),
        actions: [
          IconButton(
            tooltip: 'ESP32 Connection',
            icon: const Icon(Icons.settings_ethernet),
            onPressed: () => _showEsp32Settings(context),
          ),
          PopupMenuButton<String>(
            tooltip: 'Account',
            onSelected: (value) async {
              if (value == 'logout') {
                final supabase = SupabaseClient.client;
                if (supabase != null) {
                  await supabase.client.auth.signOut();
                }
                ref.read(currentUserProfileProvider.notifier).state = null;
                if (context.mounted) {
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
          ),
        ],
      ),
      body: _buildContent(context, ref, state, localCtrl),
    );
  }

  Widget _buildContent(
    BuildContext context,
    WidgetRef ref,
    DeviceState state,
    LocalTelemetryController localCtrl,
  ) {
    final now = DateTime.now();
    final age = now.difference(state.updatedAt);
    final isLiveLocal =
        state.source == TelemetrySource.local && age < kLocalLiveWindow;
    final isStale = state.source == TelemetrySource.local && !isLiveLocal;

    return SingleChildScrollView(
      padding: const EdgeInsets.all(AppTheme.spaceMd),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // A. ESP32 connection
          _buildConnectionCard(
            context,
            ref,
            state,
            isLiveLocal,
            isStale,
            age,
            localCtrl,
          ),

          const SizedBox(height: AppTheme.spaceMd),

          // Safety banner (interlocks / faults)
          if (state.hasSafetyInterlocks || state.faults.isNotEmpty)
            _buildSafetyBanner(context, state),

          // B. Feed bowl (HX711)
          _buildScaleCard(context, state),
          const SizedBox(height: AppTheme.spaceMd),

          // C. Feed hopper (HC-SR04)
          _buildHopperCard(context, state),
          const SizedBox(height: AppTheme.spaceMd),

          // D + D2. Main reservoir (P25 safety) + water tray (P19 refill)
          _buildReservoirCard(context, state),
          const SizedBox(height: AppTheme.spaceMd),
          WaterTrayCard(state: state),
          const SizedBox(height: AppTheme.spaceMd),
          _buildPumpCard(context, state),
          const SizedBox(height: AppTheme.spaceMd),
          _buildAugerCard(context, state),
          const SizedBox(height: AppTheme.spaceMd),

          // H. Onboard feeding schedules (ESP32 NVS + LAN sync)
          _buildSchedulesCard(context, ref),
          const SizedBox(height: AppTheme.spaceMd),

          // Action buttons (Feed Now / Emergency Stop / Reset / Tare)
          _buildActionButtons(context, ref, state),
        ],
      ),
    );
  }

  // ------------------------------------------------------------------
  // A. Connection card
  // ------------------------------------------------------------------

  Widget _buildConnectionCard(
    BuildContext context,
    WidgetRef ref,
    DeviceState state,
    bool isLiveLocal,
    bool isStale,
    Duration age,
    LocalTelemetryController localCtrl,
  ) {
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
    final sourceColor = switch (state.source) {
      TelemetrySource.local when isLiveLocal => AppTheme.primary,
      TelemetrySource.local => AppTheme.secondary,
      TelemetrySource.cloud => AppTheme.secondary,
      TelemetrySource.none => AppTheme.outline,
    };

    return Container(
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
                  Container(
                    width: 10,
                    height: 10,
                    decoration: BoxDecoration(
                      color: sourceColor,
                      shape: BoxShape.circle,
                    ),
                  ),
                  const SizedBox(width: AppTheme.spaceSm),
                  Text(
                    sourceLabel,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      letterSpacing: 1.0,
                      color: sourceColor,
                    ),
                  ),
                ],
              ),
              Text(
                'updated ${_formatAge(age)} ago',
                style: TextStyle(
                  fontSize: 11,
                  color: AppTheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
          const SizedBox(height: AppTheme.spaceSm),
          if (searching)
            _infoRow('ESP32 IP', 'Searching for ESP32 on LAN...')
          else
            _infoRowWithBadge(
              'ESP32 IP',
              state.esp32Host != null
                  ? '${state.esp32Host}:${state.esp32Port ?? settings?.port ?? 80}'
                  : (settings != null
                        ? '${settings.host}:${settings.port}'
                        : 'not configured'),
              autoDiscovery ? 'AUTO (LAN)' : 'MANUAL',
              autoDiscovery ? AppTheme.primary : AppTheme.secondary,
            ),
          _infoRow(
            'Wi-Fi',
            state.source == TelemetrySource.cloud
                ? 'unknown (cloud)'
                : (state.wifiConnected ? 'connected' : 'disconnected'),
          ),
          if (state.wifiRssi != null) _infoRow('RSSI', '${state.wifiRssi} dBm'),
          if (state.firmware != null) _infoRow('Firmware', state.firmware!),
          if (state.uptimeMs != null)
            _infoRow('Uptime', _formatDuration(state.uptimeMs!)),
          if (localCtrl.lastError != null &&
              state.source != TelemetrySource.local)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                'Last local error: ${localCtrl.lastError}',
                style: const TextStyle(fontSize: 11, color: AppTheme.error),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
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

    return _SensorCard(
      icon: Icons.scale,
      title: 'Feed Bowl — HX711',
      statusChip: _statusChip(
        state.scaleReady == true ? 'READY' : 'NOT READY',
        state.scaleReady == true ? AppTheme.primary : AppTheme.outline,
      ),
      children: [
        _metricRow('Raw counts', '${state.scaleRawCounts ?? '—'}'),
        _metricRow(
          'Weight',
          calibrated ? weightText : '$weightText (uncalibrated)',
        ),
        _metricRow('Calibration', calibrated ? 'calibrated' : 'UNCALIBRATED'),
        _metricRow(
          'Validity',
          _boolLabel(state.scaleValid),
          valueColor: _validColor(state.scaleValid),
        ),
        _metricRow(
          'Freshness',
          _boolLabel(state.scaleFresh),
          valueColor: _validColor(state.scaleFresh),
        ),
        if (state.scaleSampleAgeMs != null)
          _metricRow('Sample age', '${state.scaleSampleAgeMs} ms'),
        if (state.scaleValid == false)
          const Padding(
            padding: EdgeInsets.only(top: 4),
            child: Text(
              'Invalid sample — value shown is raw/uncalibrated only',
              style: TextStyle(fontSize: 11, color: AppTheme.error),
            ),
          ),
      ],
    );
  }

  // ------------------------------------------------------------------
  // C. HC-SR04 feed hopper
  // ------------------------------------------------------------------

  Widget _buildHopperCard(BuildContext context, DeviceState state) {
    final pct = state.hopperPercent;
    return _SensorCard(
      icon: Icons.grain,
      title: 'Feed Hopper — HC-SR04',
      statusChip: _statusChip(
        pct == null ? 'NO DATA' : '${pct.clamp(0, 100).round()}%',
        pct == null ? AppTheme.outline : AppTheme.primary,
      ),
      children: [
        _metricRow(
          'Distance',
          state.hopperDistanceCm == null
              ? '—'
              : '${state.hopperDistanceCm!.toStringAsFixed(1)} cm',
        ),
        _metricRow('Fill', pct == null ? '—' : '${pct.clamp(0, 100).round()}%'),
        if (state.hopperValidPings != null)
          _metricRow('Valid pings', '${state.hopperValidPings}'),
        _metricRow(
          'Validity',
          _boolLabel(state.hopperValid),
          valueColor: _validColor(state.hopperValid),
        ),
        _metricRow(
          'Freshness',
          _boolLabel(state.hopperFresh),
          valueColor: _validColor(state.hopperFresh),
        ),
        if (state.hopperCycleAgeMs != null)
          _metricRow('Cycle age', '${state.hopperCycleAgeMs} ms'),
        const Padding(
          padding: EdgeInsets.only(top: 4),
          child: Text(
            'Echo response valid ≠ physically verified fill level',
            style: TextStyle(fontSize: 11, color: AppTheme.onSurfaceVariant),
          ),
        ),
      ],
    );
  }

  // ------------------------------------------------------------------
  // D. Main reservoir (single float, P25)
  // ------------------------------------------------------------------

  Widget _buildReservoirCard(BuildContext context, DeviceState state) {
    final rs = state.reservoirState;
    final label = rs.readableLabel;
    final color = switch (rs) {
      ReservoirState.waterAvailable => AppTheme.primary,
      ReservoirState.reservoirEmpty => AppTheme.error,
      ReservoirState.unknown => AppTheme.outline,
    };
    return _SensorCard(
      icon: Icons.water_drop,
      title: 'Main Reservoir — Float P${state.reservoirPin ?? 25}',
      statusChip: _statusChip(label, color),
      children: [
        _metricRow('State', label),
        _metricRow('Raw GPIO', '${state.reservoirRaw ?? '—'}'),
        _metricRow('Debounced', '${state.reservoirDebounced ?? '—'}'),
        const Padding(
          padding: EdgeInsets.only(top: 4),
          child: Text(
            'Main reservoir safety interlock — empty locks out the pump',
            style: TextStyle(fontSize: 11, color: AppTheme.onSurfaceVariant),
          ),
        ),
      ],
    );
  }

  // ------------------------------------------------------------------
  // E. Water pump (display + manual refill control)
  // ------------------------------------------------------------------

  Widget _buildPumpCard(BuildContext context, DeviceState state) {
    final outputOn = state.pumpOutput == true;
    return _SensorCard(
      icon: Icons.opacity,
      title: 'Water Pump',
      statusChip: _statusChip(
        outputOn ? 'ON' : 'OFF',
        outputOn ? AppTheme.primary : AppTheme.outline,
      ),
      children: [
        _metricRow('Output (commanded)', outputOn ? 'ON' : 'OFF'),
        _metricRow(
          'Firmware state',
          formatFirmwareState(state.pumpFirmwareState),
        ),
        _metricRow(
          'Reservoir lockout',
          _boolLabel(state.pumpLockout),
          valueColor: state.pumpLockout == true ? AppTheme.error : null,
        ),
        _metricRow(
          'Fault',
          _boolLabel(state.pumpFault),
          valueColor: state.pumpFault == true ? AppTheme.error : null,
        ),
        const Padding(
          padding: EdgeInsets.only(top: 6),
          child: Row(
            children: [
              Icon(
                Icons.lock_outline,
                size: 14,
                color: AppTheme.onSurfaceVariant,
              ),
              SizedBox(width: 6),
              Expanded(
                child: Text(
                  'Auto-refills the tray when P19 reads low; manual Refill '
                  'Water runs a bounded 5 s cycle. Both are guarded by the '
                  'P25 reservoir interlock, P19 full shutoff, and a 30 s '
                  'dry-run cutoff. Output is the commanded GPIO latch, not '
                  'motor confirmation.',
                  style: TextStyle(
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
    return _SensorCard(
      icon: Icons.settings_input_component,
      title: 'Feed Auger',
      statusChip: _statusChip(
        outputOn ? 'ON' : 'OFF',
        outputOn ? AppTheme.primary : AppTheme.outline,
      ),
      children: [
        _metricRow('Output (commanded)', outputOn ? 'ON' : 'OFF'),
        _metricRow(
          'Firmware state',
          formatFirmwareState(state.augerFirmwareState),
        ),
        _metricRow(
          'Fault',
          _boolLabel(state.augerFault),
          valueColor: state.augerFault == true ? AppTheme.error : null,
        ),
      ],
    );
  }

  // ------------------------------------------------------------------
  // H. Feeding schedules summary (ESP32 onboard scheduler)
  // ------------------------------------------------------------------

  Widget _buildSchedulesCard(BuildContext context, WidgetRef ref) {
    final schedState = ref.watch(feedScheduleControllerProvider);
    return SchedulesSummaryCard(
      state: schedState,
      onTap: () => context.push(AppRouter.schedules),
    );
  }

  // ------------------------------------------------------------------
  // G. Safety banner
  // ------------------------------------------------------------------

  Widget _buildSafetyBanner(BuildContext context, DeviceState state) {
    final interlocks = state.safetyInterlocks;
    final faults = state.faults;

    return Container(
      margin: const EdgeInsets.only(bottom: AppTheme.spaceMd),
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
      children: [
        SizedBox(
          width: double.infinity,
          child: ElevatedButton(
            onPressed: canFeed
                ? () => _showFeedConfirmation(context, ref)
                : null,
            style: ElevatedButton.styleFrom(
              backgroundColor: AppTheme.primaryContainer,
              foregroundColor: AppTheme.onPrimary,
              minimumSize: const Size(0, 54),
            ),
            child: const Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(Icons.set_meal, size: 20),
                SizedBox(width: 8),
                Text('Feed Now'),
              ],
            ),
          ),
        ),
        const SizedBox(height: AppTheme.spaceSm),
        SizedBox(
          width: double.infinity,
          child: ElevatedButton(
            onPressed: canRefill
                ? () => _sendCommand(context, ref, CommandType.refillWater)
                : null,
            style: ElevatedButton.styleFrom(
              backgroundColor: AppTheme.secondaryContainer,
              foregroundColor: AppTheme.onSecondary,
              minimumSize: const Size(0, 54),
            ),
            child: const Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(Icons.water_drop, size: 20),
                SizedBox(width: 8),
                Text('Refill Water'),
              ],
            ),
          ),
        ),
        if (!canRefill)
          Container(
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
                Icon(Icons.lock_clock, color: AppTheme.outline, size: 20),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    _refillWaterDisabledReason(state),
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w500,
                      color: AppTheme.onSurfaceVariant,
                    ),
                  ),
                ),
              ],
            ),
          ),
        const SizedBox(height: AppTheme.spaceSm),
        Row(
          children: [
            Expanded(
              child: OutlinedButton(
                onPressed: () =>
                    _sendCommand(context, ref, CommandType.emergencyStop),
                style: OutlinedButton.styleFrom(
                  foregroundColor: AppTheme.error,
                  minimumSize: const Size(0, 48),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 10,
                  ),
                ),
                child: const FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.power, size: 18),
                      SizedBox(width: 4),
                      Text('Emergency Stop', softWrap: false),
                    ],
                  ),
                ),
              ),
            ),
            const SizedBox(width: AppTheme.spaceSm),
            Expanded(
              child: OutlinedButton(
                onPressed: () =>
                    _sendCommand(context, ref, CommandType.resetFaults),
                style: OutlinedButton.styleFrom(
                  foregroundColor: AppTheme.primary,
                  minimumSize: const Size(0, 48),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 10,
                  ),
                ),
                child: const FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.refresh, size: 18),
                      SizedBox(width: 4),
                      Text('Reset Faults', softWrap: false),
                    ],
                  ),
                ),
              ),
            ),
            const SizedBox(width: AppTheme.spaceSm),
            Expanded(
              child: OutlinedButton(
                onPressed: () =>
                    _sendCommand(context, ref, CommandType.tareScale),
                style: OutlinedButton.styleFrom(
                  foregroundColor: AppTheme.secondary,
                  minimumSize: const Size(0, 48),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 10,
                  ),
                ),
                child: const FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.scale, size: 18),
                      SizedBox(width: 4),
                      Text('Tare Scale', softWrap: false),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
        if (!canFeed)
          Container(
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
                Icon(Icons.lock_clock, color: AppTheme.outline, size: 20),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'Feed disabled — check connection, E-stop, and fault status',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w500,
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

  Widget _infoRow(String label, String value) {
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
          Flexible(
            child: Text(
              value,
              style: const TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: AppTheme.onSurface,
              ),
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      ),
    );
  }

  Widget _infoRowWithBadge(
    String label,
    String value,
    String badge,
    Color badgeColor,
  ) {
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
          Flexible(
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Flexible(
                  child: Text(
                    value,
                    style: const TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: AppTheme.onSurface,
                    ),
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                const SizedBox(width: 6),
                _statusChip(badge, badgeColor),
              ],
            ),
          ),
        ],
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
              fontSize: 12,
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
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.15),
        borderRadius: BorderRadius.circular(AppTheme.radiusFull),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 10,
          fontWeight: FontWeight.w600,
          letterSpacing: 0.8,
          color: color,
        ),
      ),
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

  String _formatDuration(int ms) {
    final d = Duration(milliseconds: ms);
    if (d.inHours > 0) return '${d.inHours}h ${d.inMinutes % 60}m';
    if (d.inMinutes > 0) return '${d.inMinutes}m ${d.inSeconds % 60}s';
    return '${d.inSeconds}s';
  }
}

/// Reusable card shell for sensor/actuator sections.
class _SensorCard extends StatelessWidget {
  final IconData icon;
  final String title;
  final Widget statusChip;
  final List<Widget> children;

  const _SensorCard({
    required this.icon,
    required this.title,
    required this.statusChip,
    required this.children,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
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
                  Icon(icon, color: AppTheme.primary, size: 18),
                  const SizedBox(width: 8),
                  Text(
                    title,
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: AppTheme.onSurface,
                    ),
                  ),
                ],
              ),
              statusChip,
            ],
          ),
          const SizedBox(height: AppTheme.spaceSm),
          ...children,
        ],
      ),
    );
  }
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

  @override
  Widget build(BuildContext context) {
    final settings = ref.watch(esp32SettingsProvider);
    final autoDiscovery = settings?.autoDiscovery ?? true;
    final discovery = ref.watch(deviceDiscoveryControllerProvider);
    return AlertDialog(
      title: const Text('ESP32 Connection'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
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
      decoration: BoxDecoration(
        color: AppTheme.surfaceContainerLowest,
        borderRadius: BorderRadius.circular(AppTheme.radiusXl),
      ),
      padding: const EdgeInsets.all(AppTheme.spaceLg),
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
            children: [
              Container(
                width: 48,
                height: 48,
                decoration: BoxDecoration(
                  color: AppTheme.primaryFixed,
                  borderRadius: BorderRadius.circular(AppTheme.radiusLg),
                ),
                child: const Icon(
                  Icons.lunch_dining,
                  color: AppTheme.onPrimaryFixed,
                  size: 28,
                ),
              ),
              const SizedBox(width: AppTheme.spaceMd),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Dispense Feed Now?',
                      style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w400,
                        color: AppTheme.onSurface,
                      ),
                    ),
                    Text(
                      'Will activate the auger motor',
                      style: TextStyle(
                        fontSize: 14,
                        color: AppTheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: AppTheme.spaceMd),
          Container(
            padding: const EdgeInsets.all(AppTheme.spaceMd),
            decoration: BoxDecoration(
              color: AppTheme.surfaceContainerLow,
              borderRadius: BorderRadius.circular(AppTheme.radiusLg),
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(
                  'Target Batch:',
                  style: TextStyle(
                    fontSize: 14,
                    color: AppTheme.onSurfaceVariant,
                  ),
                ),
                Text(
                  '250 g',
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                    color: AppTheme.primary,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: AppTheme.spaceMd),
          SizedBox(
            width: double.infinity,
            height: 52,
            child: ElevatedButton(
              onPressed: onConfirm,
              style: ElevatedButton.styleFrom(
                backgroundColor: AppTheme.primaryContainer,
                foregroundColor: AppTheme.onPrimary,
              ),
              child: const Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(Icons.check_circle, size: 20),
                  SizedBox(width: 8),
                  Text('Confirm Dispense'),
                ],
              ),
            ),
          ),
          const SizedBox(height: AppTheme.spaceSm),
          SizedBox(
            width: double.infinity,
            height: 48,
            child: TextButton(
              onPressed: () => Navigator.pop(context),
              style: TextButton.styleFrom(
                backgroundColor: AppTheme.surfaceContainer,
                foregroundColor: AppTheme.onSurface,
              ),
              child: const Text('Cancel'),
            ),
          ),
        ],
      ),
    );
  }
}
