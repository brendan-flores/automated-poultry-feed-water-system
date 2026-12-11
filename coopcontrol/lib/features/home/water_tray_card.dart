import 'package:flutter/material.dart';

import '../../app/theme/app_theme.dart';
import '../../data/models/device_state.dart';
import 'dashboard_widgets.dart';

/// "Water Tray — Float P19" card: tray float status, raw GPIO, debounced
/// level, and the pump operating mode. Sits directly below the P25 main
/// reservoir card. All fields degrade to '—' on older firmware.
class WaterTrayCard extends StatelessWidget {
  final DeviceState state;

  const WaterTrayCard({super.key, required this.state});

  @override
  Widget build(BuildContext context) {
    final ts = state.trayState;
    final (label, color, icon) = switch (ts) {
      TrayState.waterAvailable => (
        'Water Available',
        AppTheme.primary,
        Icons.check_circle,
      ),
      TrayState.low => (
        'Low — Refilling',
        AppTheme.secondary,
        Icons.water_drop,
      ),
      TrayState.unknown => ('Unknown', AppTheme.outline, Icons.help_outline),
    };

    return DashboardSensorCard(
      icon: Icons.water_drop,
      title: 'Water Tray — Float P19',
      subtitle: 'Tray float telemetry',
      statusChip: DashboardStatusChip(label: label, color: color, icon: icon),
      metrics: [
        DashboardMetric(label: 'State', value: label, emphasized: true),
        DashboardMetric(label: 'Raw GPIO', value: '${state.trayRaw ?? '—'}'),
        DashboardMetric(
          label: 'Debounced',
          value: '${state.trayDebounced ?? '—'}',
        ),
        if (state.waterMode != null)
          DashboardMetric(
            label: 'Pump mode',
            value: _modeLabel(state.waterMode!),
          ),
      ],
      footer: const [
        Text(
          'Tray float triggers automatic pump refill; P25 reservoir float '
          'remains the dry-run safety interlock',
          style: TextStyle(fontSize: 11, color: AppTheme.onSurfaceVariant),
        ),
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
