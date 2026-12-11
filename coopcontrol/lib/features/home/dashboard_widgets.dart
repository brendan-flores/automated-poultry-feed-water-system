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
        border: Border.all(
          color: AppTheme.outlineVariant.withValues(alpha: 0.55),
        ),
        boxShadow: [
          BoxShadow(
            color: AppTheme.onSurface.withValues(alpha: 0.035),
            blurRadius: 10,
            offset: const Offset(0, 3),
          ),
        ],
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
                  fontWeight: FontWeight.w600,
                  color: AppTheme.onSurface,
                ),
              ),
              if (subtitle != null) ...[
                const SizedBox(height: 2),
                _DashboardSingleLineText(
                  text: subtitle!,
                  style: const TextStyle(
                    fontSize: 12,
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
      padding: const EdgeInsets.symmetric(
        horizontal: AppTheme.spaceMd,
        vertical: AppTheme.spaceSm,
      ),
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
              const Divider(height: 1, color: AppTheme.outlineVariant),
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
              color: AppTheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 2),
          _DashboardSingleLineText(
            text: metric.value,
            style: TextStyle(
              fontSize: metric.emphasized ? 18 : 15,
              fontWeight: FontWeight.w600,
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
        borderRadius: BorderRadius.circular(AppTheme.radiusMd),
      ),
      child: Icon(icon, color: AppTheme.primary, size: 22),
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
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                        color: AppTheme.onSurface,
                      ),
                    ),
                    if (subtitle != null) ...[
                      const SizedBox(height: 2),
                      _DashboardSingleLineText(
                        text: subtitle!,
                        style: const TextStyle(
                          fontSize: 11,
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
