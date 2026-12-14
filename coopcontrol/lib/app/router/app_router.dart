import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/supabase/supabase_client.dart';
import '../../app/theme/app_theme.dart';
import '../../features/alerts/alerts_screen.dart';
import '../../features/auth/auth_screen.dart';
import '../../features/auth/register_screen.dart';
import '../../features/home/home_screen.dart';
import '../../features/schedules/schedules_screen.dart';

/// App router configuration
/// Uses go_router for navigation
class AppRouter {
  static const String home = '/home';

  /// Single source of truth for feeding schedules — the ESP32-backed
  /// [SchedulesScreen]. The legacy `/schedule` path redirects here.
  static const String schedules = '/schedules';
  static const String legacySchedule = '/schedule';
  static const String alerts = '/alerts';
  static const String auth = '/auth';
  static const String register = '/register';

  /// Bumped on every Supabase auth-state change so [router] re-evaluates its
  /// redirect (session restored on hot restart, sign-out, token refresh).
  static final ValueNotifier<int> _authVersion = ValueNotifier<int>(0);

  static void notifyAuthStateChanged() {
    _authVersion.value++;
  }

  /// Session-aware redirect: a persisted Supabase session (restored by
  /// Supabase.initialize on cold start AND hot restart) always lands on
  /// /home; signed-out users are kept on the auth pages. Mock mode (no
  /// Supabase) skips gating entirely.
  static String? _authRedirect(BuildContext context, GoRouterState state) {
    if (!SupabaseClient.isInitialized) return null;
    final hasSession =
        SupabaseClient.client?.client.auth.currentSession != null;
    final location = state.matchedLocation;
    final onAuthPage = location == auth || location == register;
    if (hasSession && onAuthPage) return home;
    if (!hasSession && !onAuthPage) return auth;
    return null;
  }

  /// Legacy `/schedule` (Supabase-backed screen) is retired — every entry
  /// point lands on the single ESP32-backed [SchedulesScreen] at `/schedules`.
  static String? _legacyScheduleRedirect(
    BuildContext context,
    GoRouterState state,
  ) {
    if (state.matchedLocation == legacySchedule) return schedules;
    return null;
  }

  static final GoRouter router = GoRouter(
    initialLocation: auth,
    refreshListenable: _authVersion,
    redirect: (context, state) =>
        _authRedirect(context, state) ??
        _legacyScheduleRedirect(context, state),
    routes: [
      GoRoute(
        path: auth,
        name: 'auth',
        builder: (context, state) => const AuthScreen(),
      ),
      GoRoute(
        path: register,
        name: 'register',
        builder: (context, state) => const RegisterScreen(),
      ),
      ShellRoute(
        builder: (context, state, child) {
          return _MainScaffold(child: child);
        },
        routes: [
          GoRoute(
            path: home,
            name: 'home',
            builder: (context, state) => const HomeScreen(),
          ),
          // Onboard ESP32 feeding schedules — the Schedule bottom-nav tab.
          GoRoute(
            path: schedules,
            name: 'schedules',
            builder: (context, state) => const SchedulesScreen(),
          ),
          GoRoute(
            path: alerts,
            name: 'alerts',
            builder: (context, state) => const AlertsScreen(),
          ),
        ],
      ),
    ],
  );
}

/// Main scaffold with bottom navigation — reference pill-style nav:
/// active tab = primary label + filled icon on a good-container pill.
class _MainScaffold extends ConsumerWidget {
  final Widget child;

  const _MainScaffold({required this.child});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final location = GoRouterState.of(context).uri.path;
    final selected = _getSelectedIndex(location);
    final unread = ref.watch(unreadCountProvider).valueOrNull ?? 0;

    return Scaffold(
      body: child,
      bottomNavigationBar: Container(
        decoration: const BoxDecoration(
          color: AppTheme.surface,
          border: Border(top: BorderSide(color: AppTheme.outlineVariant)),
        ),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        child: Row(
          children: [
            _navItem(
              context,
              index: 0,
              selected: selected,
              icon: Icons.home,
              label: 'Home',
              onTap: () => context.go(AppRouter.home),
            ),
            _navItem(
              context,
              index: 1,
              selected: selected,
              icon: Icons.calendar_month,
              label: 'Schedules',
              onTap: () => context.go(AppRouter.schedules),
            ),
            _navItem(
              context,
              index: 2,
              selected: selected,
              icon: Icons.notifications,
              label: 'Alerts',
              badge: unread > 0,
              onTap: () => context.go(AppRouter.alerts),
            ),
          ],
        ),
      ),
    );
  }

  Widget _navItem(
    BuildContext context, {
    required int index,
    required int selected,
    required IconData icon,
    required String label,
    required VoidCallback onTap,
    bool badge = false,
  }) {
    final active = selected == index;
    final color = active ? AppTheme.primary : AppTheme.onSurfaceVariant;
    return Expanded(
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Stack(
                clipBehavior: Clip.none,
                children: [
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 24,
                      vertical: 4,
                    ),
                    decoration: BoxDecoration(
                      color: active
                          ? AppTheme.statusGoodContainer
                          : Colors.transparent,
                      borderRadius: BorderRadius.circular(AppTheme.radiusFull),
                    ),
                    child: Icon(
                      icon,
                      size: 20,
                      color: color,
                    ),
                  ),
                  if (badge)
                    Positioned(
                      top: 0,
                      right: 8,
                      child: Container(
                        width: 8,
                        height: 8,
                        decoration: const BoxDecoration(
                          color: AppTheme.error,
                          shape: BoxShape.circle,
                        ),
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 4),
              Text(
                label,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: active ? FontWeight.w600 : FontWeight.w400,
                  color: color,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  int _getSelectedIndex(String location) {
    if (location.startsWith(AppRouter.home)) return 0;
    if (location.startsWith(AppRouter.schedules)) return 1;
    if (location.startsWith(AppRouter.alerts)) return 2;
    return 0;
  }
}
