import 'package:flutter/material.dart';

import '../../app/theme/app_theme.dart';
import '../../data/models/device_state.dart';
import 'dashboard_widgets.dart';
import 'water_tray_card.dart';

/// Combined "Water" card matching the reference layout: a Main Reservoir
/// (P25) float block, a divider, and a Water Tray (P19) float block inside
/// a single elevated card. All values come from [DeviceState].
class WaterSectionCard extends StatelessWidget {
  final DeviceState state;

  const WaterSectionCard({super.key, required this.state});

  @override
  Widget build(BuildContext context) {
    return DashboardCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _ReservoirBlock(state: state),
          const Divider(height: 25),
          WaterTrayCard(state: state),
        ],
      ),
    );
  }
}

/// Main Reservoir (P25) float block — icon, title, status chip, and the
/// raw/debounced GPIO strip.
class _ReservoirBlock extends StatelessWidget {
  final DeviceState state;

  const _ReservoirBlock({required this.state});

  @override
  Widget build(BuildContext context) {
    final rs = state.reservoirState;
    final (label, tone, icon) = switch (rs) {
      ReservoirState.waterAvailable => (
        'Water Available',
        AppChipTone.good,
        Icons.check_circle,
      ),
      ReservoirState.reservoirEmpty => (
        'Reservoir Empty',
        AppChipTone.critical,
        Icons.error_outline,
      ),
      ReservoirState.unknown => ('Unknown', AppChipTone.neutral, Icons.help_outline),
    };

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            const DashboardIconTile(icon: Icons.water_drop),
            const SizedBox(width: AppTheme.spaceSm),
            const Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Main Reservoir',
                    style: TextStyle(
                      fontSize: 16,
                      height: 22 / 16,
                      fontWeight: FontWeight.w700,
                      color: AppTheme.onSurface,
                    ),
                  ),
                  SizedBox(height: 2),
                  Text(
                    'Float Switch P25',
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
                'Raw GPIO: ${state.reservoirRaw ?? '—'}',
                style: const TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w500,
                  color: AppTheme.onSurfaceVariant,
                ),
              ),
              Text(
                'Debounced: ${state.reservoirDebounced ?? '—'}',
                style: const TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w500,
                  color: AppTheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: AppTheme.spaceSm),
        const Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(
              Icons.info_outline,
              size: 16,
              color: AppTheme.onSurfaceVariant,
            ),
            SizedBox(width: 4),
            Expanded(
              child: Text(
                'Main reservoir safety interlock — empty locks out the pump',
                style: TextStyle(
                  fontSize: 12,
                  height: 16 / 12,
                  color: AppTheme.onSurfaceVariant,
                ),
              ),
            ),
          ],
        ),
      ],
    );
  }
}
