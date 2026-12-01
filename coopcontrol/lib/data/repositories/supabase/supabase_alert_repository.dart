import 'dart:async';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../../core/constants/app_constants.dart';
import '../../models/app_alert.dart';
import '../alert_repository.dart';

/// Supabase Realtime implementation of [AlertRepository].
class SupabaseAlertRepository implements AlertRepository {
  final SupabaseClient client;
  final String deviceId;

  SupabaseAlertRepository({
    required this.client,
    required this.deviceId,
  });

  @override
  Stream<List<AppAlert>> get alertsStream {
    return client
        .from(AppConstants.tableAlerts)
        .stream(primaryKey: ['id'])
        .eq('device_id', deviceId)
        .order('created_at', ascending: false)
        .map((rows) => rows.map(AppAlert.fromJson).toList());
  }

  @override
  Future<List<AppAlert>> getAlerts() async {
    final rows = await client
        .from(AppConstants.tableAlerts)
        .select()
        .eq('device_id', deviceId)
        .order('created_at', ascending: false);

    return rows.map(AppAlert.fromJson).toList();
  }

  @override
  Future<void> markAsRead(String id) async {
    await client
        .from(AppConstants.tableAlerts)
        .update({'read': true})
        .eq('id', id);
  }

  @override
  Future<void> markAllAsRead() async {
    await client
        .from(AppConstants.tableAlerts)
        .update({'read': true})
        .eq('device_id', deviceId)
        .eq('read', false);
  }

  @override
  Future<void> deleteAlert(String id) async {
    await client.from(AppConstants.tableAlerts).delete().eq('id', id);
  }

  @override
  Stream<int> get unreadCountStream {
    return alertsStream.map((alerts) => alerts.where((a) => !a.read).length);
  }

  @override
  void dispose() {}
}
