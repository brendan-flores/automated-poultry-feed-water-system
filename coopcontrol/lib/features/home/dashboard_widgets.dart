import 'package:flutter/material.dart';

import '../../app/theme/app_theme.dart';

/// Shared visual primitives for the home dashboard. These widgets standardize
/// card elevation, section rhythm, status chips, and compact metric grids while
/// leaving all telemetry and command logic in the dashboard controller.
class DashboardCard extends StatelessWidget {
  final Widget child;
  final EdgeInsetsGeometry padding;

  const DashboardCard({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(AppTheme.spaceLg),
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: padding,
      decoration: BoxDecoration(
        color: AppTheme.surfaceContainerLowest,
        borderRadius: BorderRadius.circular(AppTheme.radiusLg),
        border: Border.all(color: AppTheme.outlineVariant),
      ),
      child: child,
    );
  }
}

class DashboardSectionHeader extends StatelessWidget {
  final String title;
  final String? subtitle;
  final Widget? trailing;

  const DashboardSectionHeader({
    super.key,
    required this.title,
    this.subtitle,
    this.trailing,
  });

  @override
  Widget build(BuildContext context) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _DashboardSingleLineText(
                text: title,
                style: const TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.w700,
                  height: 24 / 18,
                  color: AppTheme.onSurface,
                ),
              ),
              if (subtitle != null) ...[
                const SizedBox(height: 2),
                _DashboardSingleLineText(
                  text: subtitle!,
                  style: const TextStyle(
                    fontSize: 12,
                    height: 16 / 12,
                    color: AppTheme.onSurfaceVariant,
                  ),
                ),
              ],
            ],
          ),
        ),
        if (trailing != null) ...[
          const SizedBox(width: AppTheme.spaceSm),
          trailing!,
        ],
      ],
    );
  }
}

class DashboardStatusChip extends StatelessWidget {
  final String label;
  final Color color;
  final IconData? icon;

  const DashboardStatusChip({
    super.key,
    required this.label,
    required this.color,
    this.icon,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(AppTheme.radiusFull),
        border: Border.all(color: color.withValues(alpha: 0.22)),
      ),
      child: FittedBox(
        fit: BoxFit.scaleDown,
        alignment: Alignment.centerLeft,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (icon != null) ...[
              Icon(icon, size: 14, color: color),
              const SizedBox(width: 4),
            ],
            Text(
              label,
              maxLines: 1,
              softWrap: false,
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w600,
                letterSpacing: 0.2,
                color: color,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Semantic chip tones matching the reference status-container pairs.
enum AppChipTone { good, warning, critical, cloud, neutral }

/// Pill status chip used across dashboard cards, headers and list rows.
/// [tone] picks the reference container/foreground pair; a custom
/// [color]/[background] pair can still be supplied for one-off cases.
class AppChip extends StatelessWidget {
  final String label;
  final AppChipTone tone;
  final IconData? icon;
  final Color? color;
  final Color? background;

  const AppChip({
    super.key,
    required this.label,
    this.tone = AppChipTone.neutral,
    this.icon,
    this.color,
    this.background,
  });

  (Color fg, Color bg) get _colors => switch (tone) {
    AppChipTone.good => (
      AppTheme.onStatusGoodContainer,
      AppTheme.statusGoodContainer,
    ),
    AppChipTone.warning => (
      AppTheme.onStatusWarningContainer,
      AppTheme.statusWarningContainer,
    ),
    AppChipTone.critical => (
      AppTheme.onStatusCriticalContainer,
      AppTheme.statusCriticalContainer,
    ),
    AppChipTone.cloud => (
      AppTheme.onStatusCloudContainer,
      AppTheme.statusCloudContainer,
    ),
    AppChipTone.neutral => (AppTheme.onSurface, AppTheme.surfaceContainerLow),
  };

  @override
  Widget build(BuildContext context) {
    final (fg, bg) = _colors;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
      decoration: BoxDecoration(
        color: background ?? bg,
        borderRadius: BorderRadius.circular(AppTheme.radiusFull),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            Icon(icon, size: 16, color: color ?? fg),
            const SizedBox(width: 4),
          ],
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12,
                height: 16 / 12,
                fontWeight: FontWeight.w600,
                letterSpacing: 0.1,
                color: color ?? fg,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class DashboardMetric {
  final String label;
  final String value;
  final Color? valueColor;
  final bool emphasized;

  const DashboardMetric({
    required this.label,
    required this.value,
    this.valueColor,
    this.emphasized = false,
  });
}

class DashboardMetricPanel extends StatelessWidget {
  final List<DashboardMetric> metrics;

  const DashboardMetricPanel({super.key, required this.metrics});

  @override
  Widget build(BuildContext context) {
    if (metrics.isEmpty) return const SizedBox.shrink();

    final rows = <List<DashboardMetric?>>[];
    for (var i = 0; i < metrics.length; i += 2) {
      rows.add([metrics[i], i + 1 < metrics.length ? metrics[i + 1] : null]);
    }

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(AppTheme.spaceMd),
      decoration: BoxDecoration(
        color: AppTheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(AppTheme.radiusMd),
      ),
      child: Column(
        children: [
          for (var rowIndex = 0; rowIndex < rows.length; rowIndex++) ...[
            IntrinsicHeight(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Expanded(child: _DashboardMetricTile(rows[rowIndex][0]!)),
                  const SizedBox(width: AppTheme.spaceMd),
                  Expanded(
                    child: rows[rowIndex][1] == null
                        ? const SizedBox.shrink()
                        : _DashboardMetricTile(rows[rowIndex][1]!),
                  ),
                ],
              ),
            ),
            if (rowIndex < rows.length - 1)
              const SizedBox(height: AppTheme.spaceSm),
          ],
        ],
      ),
    );
  }
}

class _DashboardSingleLineText extends StatelessWidget {
  final String text;
  final TextStyle style;

  const _DashboardSingleLineText({required this.text, required this.style});

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: double.infinity,
      child: FittedBox(
        fit: BoxFit.scaleDown,
        alignment: Alignment.centerLeft,
        child: Text(text, maxLines: 1, softWrap: false, style: style),
      ),
    );
  }
}

class _DashboardMetricTile extends StatelessWidget {
  final DashboardMetric metric;

  const _DashboardMetricTile(this.metric);

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: AppTheme.spaceSm),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _DashboardSingleLineText(
            text: metric.label,
            style: const TextStyle(
              fontSize: 12,
              height: 16 / 12,
              color: AppTheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 4),
          _DashboardSingleLineText(
            text: metric.value,
            style: TextStyle(
              fontSize: metric.emphasized ? 18 : 16,
              height: metric.emphasized ? 24 / 18 : 22 / 16,
              fontWeight: metric.emphasized ? FontWeight.w700 : FontWeight.w600,
              color: metric.valueColor ?? AppTheme.onSurface,
            ),
          ),
        ],
      ),
    );
  }
}

class DashboardIconTile extends StatelessWidget {
  final IconData icon;

  const DashboardIconTile({super.key, required this.icon});

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 40,
      height: 40,
      decoration: BoxDecoration(
        color: AppTheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(AppTheme.radiusSm),
      ),
      child: Icon(icon, color: AppTheme.onSurface, size: 20),
    );
  }
}

class DashboardSensorCard extends StatelessWidget {
  final IconData icon;
  final String title;
  final String? subtitle;
  final Widget statusChip;
  final List<DashboardMetric> metrics;
  final List<Widget> footer;

  const DashboardSensorCard({
    super.key,
    required this.icon,
    required this.title,
    required this.statusChip,
    this.subtitle,
    this.metrics = const [],
    this.footer = const [],
  });

  @override
  Widget build(BuildContext context) {
    return DashboardCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              DashboardIconTile(icon: icon),
              const SizedBox(width: AppTheme.spaceSm),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    _DashboardSingleLineText(
                      text: title,
                      style: const TextStyle(
                        fontSize: 16,
                        height: 22 / 16,
                        fontWeight: FontWeight.w700,
                        color: AppTheme.onSurface,
                      ),
                    ),
                    if (subtitle != null) ...[
                      const SizedBox(height: 2),
                      _DashboardSingleLineText(
                        text: subtitle!,
                        style: const TextStyle(
                          fontSize: 12,
                          height: 16 / 12,
                          color: AppTheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(width: AppTheme.spaceSm),
              statusChip,
            ],
          ),
          if (metrics.isNotEmpty) ...[
            const SizedBox(height: AppTheme.spaceMd),
            DashboardMetricPanel(metrics: metrics),
          ],
          if (footer.isNotEmpty) ...[
            const SizedBox(height: AppTheme.spaceSm),
            ...footer,
          ],
        ],
      ),
    );
  }
}
