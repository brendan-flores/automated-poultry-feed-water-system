import 'dart:async';

import 'package:flutter/material.dart';

import '../../app/theme/app_theme.dart';

/// Unified floating toast notifications (success / error / neutral).
///
/// Rendered via the root [Overlay] as a compact pill floating near the top
/// under the status bar. Only one toast is ever visible — a new call removes
/// the previous [OverlayEntry] before inserting its own.
class AppToast {
  AppToast._();

  static OverlayEntry? _current;
  static Timer? _timer;

  static const Duration _duration = Duration(seconds: 3);

  /// Neutral informational toast (primary accent, info icon).
  static void show(BuildContext context, String message) =>
      _show(context, message, _ToastKind.info);

  static void showSuccess(BuildContext context, String message) =>
      _show(context, message, _ToastKind.success);

  static void showError(BuildContext context, String message) =>
      _show(context, message, _ToastKind.error);

  /// Immediately remove any visible toast (also used by tests).
  static void dismiss() => _dismiss();

  static void _show(BuildContext context, String message, _ToastKind kind) {
    if (!context.mounted) return;
    final overlay = Overlay.of(context, rootOverlay: true);
    _dismiss();

    late final OverlayEntry entry;
    entry = OverlayEntry(
      builder: (_) => _ToastView(
        message: message,
        kind: kind,
        onDismiss: () => _remove(entry),
      ),
    );
    _current = entry;
    overlay.insert(entry);
    _timer = Timer(_duration, () => _remove(entry));
  }

  static void _dismiss() {
    _timer?.cancel();
    _timer = null;
    _current?.remove();
    _current = null;
  }

  static void _remove(OverlayEntry entry) {
    if (_current == entry) {
      _current = null;
      _timer?.cancel();
      _timer = null;
    }
    entry.remove();
  }
}

enum _ToastKind { success, error, info }

class _ToastView extends StatefulWidget {
  final String message;
  final _ToastKind kind;
  final VoidCallback onDismiss;

  const _ToastView({
    required this.message,
    required this.kind,
    required this.onDismiss,
  });

  @override
  State<_ToastView> createState() => _ToastViewState();
}

class _ToastViewState extends State<_ToastView>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;
  late final Animation<Offset> _slide;
  late final Animation<double> _fade;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 250),
    );
    _slide = Tween<Offset>(
      begin: const Offset(0, -0.4),
      end: Offset.zero,
    ).animate(CurvedAnimation(parent: _controller, curve: Curves.easeOutCubic));
    _fade = CurvedAnimation(parent: _controller, curve: Curves.easeOut);
    _controller.forward();
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  (Color accent, IconData icon) get _style => switch (widget.kind) {
    _ToastKind.success => (
      AppTheme.primary,
      Icons.check_circle_outline,
    ),
    _ToastKind.error => (AppTheme.error, Icons.error_outline),
    _ToastKind.info => (AppTheme.secondary, Icons.info_outline),
  };

  @override
  Widget build(BuildContext context) {
    final (accent, icon) = _style;
    final topPadding = MediaQuery.of(context).padding.top;

    return Positioned(
      top: topPadding + 12,
      left: 16,
      right: 16,
      child: FadeTransition(
        opacity: _fade,
        child: SlideTransition(
          position: _slide,
          child: GestureDetector(
            onTap: widget.onDismiss,
            child: Material(
              color: Colors.transparent,
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 12,
                ),
                decoration: BoxDecoration(
                  color: AppTheme.surfaceContainerLowest,
                  borderRadius: BorderRadius.circular(AppTheme.radiusFull),
                  border: Border.all(color: accent.withValues(alpha: 0.5)),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withValues(alpha: 0.12),
                      blurRadius: 12,
                      offset: const Offset(0, 4),
                    ),
                  ],
                ),
                child: Row(
                  children: [
                    Icon(icon, color: accent, size: 20),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        widget.message,
                        style: const TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w500,
                          color: AppTheme.onSurface,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
