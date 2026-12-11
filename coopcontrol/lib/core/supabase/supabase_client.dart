import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../constants/app_constants.dart';

/// Supabase client initialization
/// Loads credentials from --dart-define or uses a null client (for mock mode)
class SupabaseClient {
  static SupabaseClient? _instance;
  static Supabase? _client;

  /// Runtime-bound paired device id. Starts null — populated from
  /// SharedPreferences (offline cache) or SupabaseDeviceRepository after
  /// account sign-in/pairing. DEVICE_ID is deliberately NOT read from
  /// --dart-define or secrets.json anymore (zero-trust pairing model).
  static final ValueNotifier<String?> deviceIdNotifier = ValueNotifier<String?>(
    null,
  );

  static String? get deviceId => deviceIdNotifier.value;

  static void setDeviceId(String? id) {
    deviceIdNotifier.value = id;
  }

  SupabaseClient._();

  static SupabaseClient get instance {
    _instance ??= SupabaseClient._();
    return _instance!;
  }

  /// Bundled runtime config fallback: assets/config/secrets.json (git-ignored;
  /// copy secrets.example.json). --dart-define values always take precedence.
  static Future<Map<String, String>> _loadBundledSecrets() async {
    try {
      final raw = await rootBundle.loadString('assets/config/secrets.json');
      final json = jsonDecode(raw);
      if (json is Map<String, dynamic>) {
        return json.map((k, v) => MapEntry(k, '$v'));
      }
    } catch (_) {
      // File absent or malformed — dart-define/mock mode still works.
    }
    return const {};
  }

  /// Initialize Supabase with credentials from --dart-define, falling back to
  /// the bundled assets/config/secrets.json so plain `flutter run` works.
  /// DEVICE_ID is not required: the app starts unpaired and binds a controller
  /// at runtime via physical pairing + claim_paired_device.
  /// Returns true if initialization succeeded, false if keys are missing
  static Future<bool> initialize() async {
    var supabaseUrl = const String.fromEnvironment(
      AppConstants.supabaseUrlKey,
      defaultValue: '',
    );
    var supabaseAnonKey = const String.fromEnvironment(
      AppConstants.supabaseAnonKeyKey,
      defaultValue: '',
    );

    if (supabaseUrl.isEmpty || supabaseAnonKey.isEmpty) {
      final bundled = await _loadBundledSecrets();
      if (supabaseUrl.isEmpty) {
        supabaseUrl = bundled[AppConstants.supabaseUrlKey] ?? '';
      }
      if (supabaseAnonKey.isEmpty) {
        supabaseAnonKey = bundled[AppConstants.supabaseAnonKeyKey] ?? '';
      }
    }

    if (supabaseUrl.isEmpty || supabaseAnonKey.isEmpty) {
      // Keys not provided - will use mock repositories
      return false;
    }

    await Supabase.initialize(
      url: supabaseUrl,
      anonKey: supabaseAnonKey, // ignore: deprecated_member_use
    );
    _client = Supabase.instance;
    return true;
  }

  /// Test hook: report live mode without a real Supabase instance so widget
  /// and provider tests can exercise the paired/unpaired gates.
  @visibleForTesting
  static bool debugForceLiveMode = false;

  /// Get the Supabase client (null if not initialized)
  static Supabase? get client => _client;

  /// Check if Supabase is initialized
  static bool get isInitialized => _client != null || debugForceLiveMode;
}
