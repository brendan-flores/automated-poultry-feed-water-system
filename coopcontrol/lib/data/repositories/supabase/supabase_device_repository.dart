import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/constants/app_constants.dart';

/// Endpoint credentials synced from the `devices` row: the ESP32 pushes its
/// local API token + last-known LAN IP via the `sync_device_endpoint` RPC,
/// and the app reads them back here (authenticated users only — RLS).
class SyncedDeviceCredentials {
  final String? localApiToken;
  final String? lastLocalIp;
  final int lastLocalPort;

  const SyncedDeviceCredentials({
    this.localApiToken,
    this.lastLocalIp,
    this.lastLocalPort = 80,
  });
}

/// Reads device endpoint credentials from `public.devices`. When the row is
/// unclaimed (`user_id IS NULL`) and a user is signed in, the row is claimed
/// first (RLS "Users can claim unclaimed devices" policy) so subsequent reads
/// of owned data (device_state, commands, ...) work normally.
class SupabaseDeviceRepository {
  final SupabaseClient client;
  final String deviceId;

  SupabaseDeviceRepository({required this.client, required this.deviceId});

  /// Fetch local_api_token / last_local_ip / last_local_port for [deviceId].
  /// Returns null when the device row doesn't exist or isn't visible/claimable.
  Future<SyncedDeviceCredentials?> fetchCredentials() async {
    var row = await _selectEndpointRow();

    // Unclaimed rows are invisible to SELECT under RLS — try claiming first,
    // then re-read. The UPDATE policy only permits user_id NULL -> caller.
    if (row == null) {
      final user = client.auth.currentUser;
      if (user == null) return null;
      await client
          .from(AppConstants.tableDevices)
          .update({'user_id': user.id})
          .eq('id', deviceId);
      row = await _selectEndpointRow();
      if (row == null) return null;
    }

    return SyncedDeviceCredentials(
      localApiToken: row['local_api_token'] as String?,
      lastLocalIp: row['last_local_ip'] as String?,
      lastLocalPort: (row['last_local_port'] as num?)?.toInt() ?? 80,
    );
  }

  Future<Map<String, dynamic>?> _selectEndpointRow() async {
    final res = await client
        .from(AppConstants.tableDevices)
        .select('user_id,local_api_token,last_local_ip,last_local_port')
        .eq('id', deviceId)
        .maybeSingle();
    return res;
  }
}
