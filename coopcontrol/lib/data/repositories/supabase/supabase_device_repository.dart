import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/constants/app_constants.dart';

/// A `public.devices` row owned by the signed-in user: identity + endpoint
/// credentials synced by the ESP32 via the `sync_device_endpoint` RPC.
class OwnedDeviceRecord {
  final String deviceId;
  final String? userId;
  final String name;
  final String? localApiToken;
  final String? lastLocalIp;
  final int lastLocalPort;

  const OwnedDeviceRecord({
    required this.deviceId,
    this.userId,
    this.name = 'CoopControl ESP32',
    this.localApiToken,
    this.lastLocalIp,
    this.lastLocalPort = 80,
  });

  factory OwnedDeviceRecord.fromJson(Map<String, dynamic> json) {
    return OwnedDeviceRecord(
      deviceId: json['id'] as String? ?? '',
      userId: json['user_id'] as String?,
      name: json['name'] as String? ?? 'CoopControl ESP32',
      localApiToken: json['local_api_token'] as String?,
      lastLocalIp: json['last_local_ip'] as String?,
      lastLocalPort: (json['last_local_port'] as num?)?.toInt() ?? 80,
    );
  }
}

/// Backwards-compatible alias: endpoint credentials for the owned device.
typedef SyncedDeviceCredentials = OwnedDeviceRecord;

/// Reads the signed-in user's paired `public.devices` row and mediates the
/// proof-of-proximity pairing RPCs (`claim_paired_device`, `unpair_device`).
/// Returns null when the account has no paired controller.
class SupabaseDeviceRepository {
  final SupabaseClient client;

  SupabaseDeviceRepository({required this.client});

  /// Fetch the most recently updated device owned by the current user.
  /// Returns null when signed out or when the user has 0 paired devices.
  Future<OwnedDeviceRecord?> fetchOwnedDevice() async {
    final user = client.auth.currentUser;
    if (user == null) return null;

    final res = await client
        .from(AppConstants.tableDevices)
        .select('id,user_id,name,local_api_token,last_local_ip,last_local_port')
        .eq('user_id', user.id)
        .order('updated_at', ascending: false)
        .limit(1)
        .maybeSingle();
    if (res == null) return null;
    return OwnedDeviceRecord.fromJson(res);
  }

  /// Bind a physically-paired controller to the signed-in account.
  /// [localApiToken] must be the 32-hex token returned by POST /v1/pair —
  /// the RPC rejects anything else (proof of physical proximity).
  /// Supports initial binding and ownership transfer on re-pair.
  Future<OwnedDeviceRecord?> claimPairedDevice({
    required String deviceId,
    required String localApiToken,
    required String lastLocalIp,
    int lastLocalPort = 80,
    String? name,
  }) async {
    final res = await client.rpc(
      'claim_paired_device',
      params: {
        'p_device_id': deviceId,
        'p_local_api_token': localApiToken,
        'p_last_local_ip': lastLocalIp,
        'p_last_local_port': lastLocalPort,
        'p_name': name,
      },
    );
    // RETURNS SETOF devices — PostgREST returns a list of rows.
    if (res is List && res.isNotEmpty && res.first is Map<String, dynamic>) {
      return OwnedDeviceRecord.fromJson(res.first as Map<String, dynamic>);
    }
    if (res is Map<String, dynamic>) {
      return OwnedDeviceRecord.fromJson(res);
    }
    return null;
  }

  /// Release ownership of a paired controller (sets user_id and
  /// local_api_token to NULL server-side). Returns true when a row was
  /// actually unpaired.
  Future<bool> unpairDevice(String deviceId) async {
    final res = await client.rpc(
      'unpair_device',
      params: {'p_device_id': deviceId},
    );
    return res == true;
  }
}
