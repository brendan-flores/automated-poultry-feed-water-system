import 'dart:async';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../../core/constants/app_constants.dart';
import '../../models/device_command.dart';
import '../command_repository.dart';

/// Supabase Realtime implementation of [CommandRepository].
class SupabaseCommandRepository implements CommandRepository {
  final SupabaseClient client;
  final String deviceId;

  SupabaseCommandRepository({
    required this.client,
    required this.deviceId,
  });

  @override
  Future<DeviceCommand> sendCommand(DeviceCommand command) async {
    final row = await client
        .from(AppConstants.tableCommands)
        .insert({
          'device_id': deviceId,
          'type': command.type.value,
          'status': CommandStatus.pending.value,
        })
        .select()
        .single();

    return DeviceCommand.fromJson(row);
  }

  @override
  Stream<DeviceCommand> get commandStream {
    return client
        .from(AppConstants.tableCommands)
        .stream(primaryKey: ['id'])
        .eq('device_id', deviceId)
        .order('created_at', ascending: false)
        .limit(10)
        .expand((rows) => rows.map(DeviceCommand.fromJson));
  }

  @override
  void dispose() {}
}
