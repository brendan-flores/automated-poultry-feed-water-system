import 'dart:async';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../../core/constants/app_constants.dart';
import '../../models/schedule.dart';
import '../schedule_repository.dart';

/// Supabase Realtime implementation of [ScheduleRepository].
class SupabaseScheduleRepository implements ScheduleRepository {
  final SupabaseClient client;
  final String deviceId;

  SupabaseScheduleRepository({
    required this.client,
    required this.deviceId,
  });

  String _formatTime(Schedule schedule) {
    final h = schedule.time.hour.toString().padLeft(2, '0');
    final m = schedule.time.minute.toString().padLeft(2, '0');
    return '$h:$m';
  }

  void _validateWeight(int targetWeightG) {
    if (targetWeightG < AppConstants.minTargetWeight ||
        targetWeightG > AppConstants.maxTargetWeight) {
      throw ArgumentError(
        'Target weight must be between ${AppConstants.minTargetWeight}g '
        'and ${AppConstants.maxTargetWeight}g.',
      );
    }
  }

  @override
  Stream<List<Schedule>> get schedulesStream {
    return client
        .from(AppConstants.tableSchedules)
        .stream(primaryKey: ['id'])
        .eq('device_id', deviceId)
        .order('time', ascending: true)
        .map((rows) => rows.map(Schedule.fromJson).toList());
  }

  @override
  Future<List<Schedule>> getSchedules() async {
    final rows = await client
        .from(AppConstants.tableSchedules)
        .select()
        .eq('device_id', deviceId)
        .order('time', ascending: true);

    return rows.map(Schedule.fromJson).toList();
  }

  @override
  Future<void> addSchedule(Schedule schedule) async {
    _validateWeight(schedule.targetWeightG);
    await client.from(AppConstants.tableSchedules).insert({
      'device_id': deviceId,
      'time': _formatTime(schedule),
      'target_weight_g': schedule.targetWeightG,
      'enabled': schedule.enabled,
    });
  }

  @override
  Future<void> updateSchedule(Schedule schedule) async {
    _validateWeight(schedule.targetWeightG);
    await client
        .from(AppConstants.tableSchedules)
        .update({
          'time': _formatTime(schedule),
          'target_weight_g': schedule.targetWeightG,
          'enabled': schedule.enabled,
          'updated_at': DateTime.now().toUtc().toIso8601String(),
        })
        .eq('id', schedule.id);
  }

  @override
  Future<void> deleteSchedule(String id) async {
    await client.from(AppConstants.tableSchedules).delete().eq('id', id);
  }

  @override
  Future<void> toggleSchedule(String id, bool enabled) async {
    await client
        .from(AppConstants.tableSchedules)
        .update({
          'enabled': enabled,
          'updated_at': DateTime.now().toUtc().toIso8601String(),
        })
        .eq('id', id);
  }

  @override
  void dispose() {}
}
