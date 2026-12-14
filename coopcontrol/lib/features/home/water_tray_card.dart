import 'package:flutter/material.dart';

import '../../app/theme/app_theme.dart';
import '../../data/models/device_state.dart';
import 'dashboard_widgets.dart';

/// Water Tray (P19) float block — rendered inside [WaterSectionCard] below
/// the Main Reservoir block. Block-level widget (no card chrome).
class WaterTrayCard extends StatelessWidget {
  final DeviceState state;

  const WaterTrayCard({super.key, required this.state});

  @override
  Widget build(BuildContext context) {
    final ts = state.trayState;
    final (label, tone, icon) = switch (ts) {
      TrayState.waterAvailable => (
        'Water Available',
        AppChipTone.good,
        Icons.check_circle,
      ),
      TrayState.low => (
        'Low — Refilling',
        AppChipTone.warning,
        Icons.water_drop,
      ),
      TrayState.unknown => ('Unknown', AppChipTone.neutral, Icons.help_outline),
    };

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            const DashboardIconTile(icon: Icons.local_drink_outlined),
            const SizedBox(width: AppTheme.spaceSm),
            const Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Water Tray',
                    style: TextStyle(
                      fontSize: 16,
                      height: 22 / 16,
                      fontWeight: FontWeight.w700,
                      color: AppTheme.onSurface,
                    ),
                  ),
                  SizedBox(height: 2),
                  Text(
                    'Float Switch P19',
                    style: TextStyle(
                      fontSize: 12,
                      height: 16 / 12,
                      color: AppTheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: AppTheme.spaceSm),
            AppChip(label: label, tone: tone, icon: icon),
          ],
        ),
        const SizedBox(height: AppTheme.spaceSm),
        Container(
          width: double.infinity,
          padding: const EdgeInsets.symmetric(
            horizontal: AppTheme.spaceMd,
            vertical: AppTheme.spaceSm,
          ),
          decoration: BoxDecoration(
            color: AppTheme.surfaceContainerLow,
            borderRadius: BorderRadius.circular(AppTheme.radiusMd),
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(
                'Raw GPIO: ${state.trayRaw ?? '—'}',
                style: const TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w500,
                  color: AppTheme.onSurfaceVariant,
                ),
              ),
              Text(
                'Debounced: ${state.trayDebounced ?? '—'}',
                style: const TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w500,
                  color: AppTheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
        if (state.waterMode != null) ...[
          const SizedBox(height: AppTheme.spaceSm),
          Row(
            children: [
              const Icon(
                Icons.info_outline,
                size: 16,
                color: AppTheme.onSurfaceVariant,
              ),
              const SizedBox(width: 4),
              Expanded(
                child: Text(
                  'Pump mode: ${_modeLabel(state.waterMode!)}',
                  style: const TextStyle(
                    fontSize: 12,
                    height: 16 / 12,
                    color: AppTheme.onSurfaceVariant,
                  ),
                ),
              ),
            ],
          ),
        ],
      ],
    );
  }

  String _modeLabel(String mode) => switch (mode) {
    'IDLE' => 'Idle',
    'AUTO_REFILL' => 'Auto Refill',
    'MANUAL_REFILL' => 'Manual Refill',
    'RESERVOIR_LOCKOUT' => 'Reservoir Lockout',
    'FAULT' => 'Fault',
    _ => mode,
  };
}
