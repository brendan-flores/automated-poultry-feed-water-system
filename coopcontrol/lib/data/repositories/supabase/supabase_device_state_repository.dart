import 'dart:async';

import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/constants/app_constants.dart';
import '../../models/device_state.dart';
import '../device_state_repository.dart';

/// Supabase Realtime implementation of [DeviceStateRepository].
/// Secondary/cloud telemetry source — coarser than the ESP32 local endpoint.
class SupabaseDeviceStateRepository implements DeviceStateRepository {
  final SupabaseClient client;
  final String deviceId;

  SupabaseDeviceStateRepository({required this.client, required this.deviceId});

  @override
  Stream<DeviceState> get deviceStateStream {
    return client
        .from(AppConstants.tableDeviceState)
        .stream(primaryKey: ['id'])
        .eq('device_id', deviceId)
        .order('updated_at', ascending: false)
        .limit(1)
        .map((rows) {
          if (rows.isEmpty) return null;
          return DeviceState.fromCloudJson(rows.first);
        })
        .where((state) => state != null)
        .cast<DeviceState>();
  }

  @override
  Future<DeviceState?> getCurrentState() async {
    final rows = await client
        .from(AppConstants.tableDeviceState)
        .select()
        .eq('device_id', deviceId)
        .order('updated_at', ascending: false)
        .limit(1);

    if (rows.isEmpty) return null;
    return DeviceState.fromCloudJson(rows.first);
  }

  @override
  void dispose() {}
}
