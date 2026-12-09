import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/supabase/supabase_client.dart';
import '../../features/auth/auth_screen.dart';
import '../../features/auth/register_screen.dart';
import '../../features/home/home_screen.dart';
import '../../features/schedules/schedules_screen.dart';
import '../../features/alerts/alerts_screen.dart';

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

/// Main scaffold with bottom navigation
class _MainScaffold extends ConsumerWidget {
  final Widget child;

  const _MainScaffold({required this.child});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final location = GoRouterState.of(context).uri.path;

    return Scaffold(
      body: child,
      bottomNavigationBar: NavigationBar(
        destinations: [
          const NavigationDestination(
            icon: Icon(Icons.lunch_dining),
            label: 'Home',
          ),
          const NavigationDestination(
            icon: Icon(Icons.schedule),
            label: 'Schedule',
          ),
          NavigationDestination(icon: _AlertsIcon(), label: 'Alerts'),
        ],
        selectedIndex: _getSelectedIndex(location),
        onDestinationSelected: (index) {
          switch (index) {
            case 0:
              context.go(AppRouter.home);
              break;
            case 1:
              context.go(AppRouter.schedules);
              break;
            case 2:
              context.go(AppRouter.alerts);
              break;
          }
        },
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

class _AlertsIcon extends ConsumerWidget {
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // For now, just show the icon without badge
    // In a real implementation, you'd watch the unread count provider
    return const Icon(Icons.notifications);
  }
}
