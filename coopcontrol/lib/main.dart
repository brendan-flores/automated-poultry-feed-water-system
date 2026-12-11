import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart' hide SupabaseClient;

import 'app/theme/app_theme.dart';
import 'app/router/app_router.dart';
import 'core/notifications/notification_service.dart';
import 'core/supabase/supabase_client.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // Initialize Supabase (returns false if keys not provided)
  final supabaseInitialized = await SupabaseClient.initialize();
  if (supabaseInitialized) {
    // Re-evaluate the router redirect on every auth event (session restore
    // after hot restart, sign-out, token refresh) so the account state the
    // user sees always matches the persisted Supabase session.
    SupabaseClient.client!.client.auth.onAuthStateChange.listen((state) {
      if (state.event == AuthChangeEvent.signedOut) {
        // Drop the runtime device binding — the paired-device cache in
        // esp32Settings is cleared by DeviceDiscoveryController.
        SupabaseClient.setDeviceId(null);
      }
      AppRouter.notifyAuthStateChanged();
    });
  }
  await NotificationService.instance.initialize();

  runApp(ProviderScope(child: MyApp(useSupabase: supabaseInitialized)));
}

class MyApp extends StatelessWidget {
  final bool useSupabase;

  const MyApp({super.key, required this.useSupabase});

  @override
  Widget build(BuildContext context) {
    return MaterialApp.router(
      title: 'CoopControl',
      debugShowCheckedModeBanner: false,
      theme: AppTheme.lightTheme,
      routerConfig: AppRouter.router,
    );
  }
}
