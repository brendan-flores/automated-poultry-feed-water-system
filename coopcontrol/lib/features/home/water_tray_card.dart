import 'package:flutter/material.dart';

import '../../app/theme/app_theme.dart';
import '../../data/models/device_state.dart';

/// "Water Tray — Float P19" card: tray float status, raw GPIO, debounced
/// level, and the pump operating mode. Sits directly below the P25 main
/// reservoir card. All fields degrade to '—' on older firmware.
class WaterTrayCard extends StatelessWidget {
  final DeviceState state;

  const WaterTrayCard({super.key, required this.state});

  @override
  Widget build(BuildContext context) {
    final ts = state.trayState;
    final (label, color) = switch (ts) {
      TrayState.waterAvailable => ('Water Available', AppTheme.primary),
      TrayState.low => ('Low — Refilling', AppTheme.secondary),
      TrayState.unknown => ('Unknown', AppTheme.outline),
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
                  const Icon(
                    Icons.water_drop,
                    color: AppTheme.primary,
                    size: 18,
                  ),
                  const SizedBox(width: 8),
                  const Text(
                    'Water Tray — Float P19',
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: AppTheme.onSurface,
                    ),
                  ),
                ],
              ),
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 8,
                  vertical: 3,
                ),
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
              ),
            ],
          ),
          const SizedBox(height: AppTheme.spaceSm),
          _metricRow('State', label),
          _metricRow('Raw GPIO', '${state.trayRaw ?? '—'}'),
          _metricRow('Debounced', '${state.trayDebounced ?? '—'}'),
          if (state.waterMode != null)
            _metricRow('Pump mode', _modeLabel(state.waterMode!)),
          const Padding(
            padding: EdgeInsets.only(top: 4),
            child: Text(
              'Tray float triggers automatic pump refill; P25 reservoir '
              'float remains the dry-run safety interlock',
              style: TextStyle(fontSize: 11, color: AppTheme.onSurfaceVariant),
            ),
          ),
        ],
      ),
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

  Widget _metricRow(String label, String value) {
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
            style: const TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w600,
              color: AppTheme.onSurface,
            ),
          ),
        ],
      ),
    );
  }
}
