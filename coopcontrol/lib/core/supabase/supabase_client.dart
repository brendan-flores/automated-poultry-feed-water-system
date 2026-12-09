import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../constants/app_constants.dart';

/// Supabase client initialization
/// Loads credentials from --dart-define or uses a null client (for mock mode)
class SupabaseClient {
  static SupabaseClient? _instance;
  static Supabase? _client;

  static String? deviceId;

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
    deviceId = const String.fromEnvironment(
      AppConstants.deviceIdKey,
      defaultValue: '',
    );

    if (supabaseUrl.isEmpty ||
        supabaseAnonKey.isEmpty ||
        (deviceId ?? '').isEmpty) {
      final bundled = await _loadBundledSecrets();
      if (supabaseUrl.isEmpty) {
        supabaseUrl = bundled[AppConstants.supabaseUrlKey] ?? '';
      }
      if (supabaseAnonKey.isEmpty) {
        supabaseAnonKey = bundled[AppConstants.supabaseAnonKeyKey] ?? '';
      }
      if ((deviceId ?? '').isEmpty) {
        deviceId = bundled[AppConstants.deviceIdKey] ?? '';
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

  /// Get the Supabase client (null if not initialized)
  static Supabase? get client => _client;

  /// Check if Supabase is initialized
  static bool get isInitialized => _client != null;
}
