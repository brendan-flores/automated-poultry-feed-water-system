import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';

import '../../data/models/app_alert.dart';

/// Local notification service for surfacing critical/warning system alerts.
class NotificationService {
  static final NotificationService instance = NotificationService._();

  final FlutterLocalNotificationsPlugin _plugin =
      FlutterLocalNotificationsPlugin();
  bool _initialized = false;
  final Set<String> _notifiedAlertIds = {};

  NotificationService._();

  Future<void> initialize() async {
    if (_initialized || kIsWeb) return;

    const androidSettings = AndroidInitializationSettings(
      '@mipmap/ic_launcher',
    );
    const darwinSettings = DarwinInitializationSettings();
    const initSettings = InitializationSettings(
      android: androidSettings,
      iOS: darwinSettings,
      macOS: darwinSettings,
    );

    try {
      await _plugin.initialize(initSettings);
      _initialized = true;
    } catch (_) {
      // Unsupported platform or missing native setup; fail gracefully.
    }
  }

  Future<void> notifyAlert(AppAlert alert) async {
    if (!_initialized || kIsWeb) return;
    if (alert.read || _notifiedAlertIds.contains(alert.id)) return;
    if (alert.severity == AlertSeverity.info) return;

    _notifiedAlertIds.add(alert.id);

    const androidDetails = AndroidNotificationDetails(
      'coopcontrol_alerts',
      'CoopControl Alerts',
      channelDescription: 'Alerts for feed hopper, water level, and faults',
      importance: Importance.high,
      priority: Priority.high,
    );
    const details = NotificationDetails(
      android: androidDetails,
      iOS: DarwinNotificationDetails(),
    );

    try {
      await _plugin.show(
        alert.id.hashCode,
        _titleForAlert(alert.type),
        alert.message,
        details,
      );
    } catch (_) {}
  }

  String _titleForAlert(AlertType type) {
    switch (type) {
      case AlertType.hopperEmpty:
        return 'Feed Hopper Empty';
      case AlertType.hopperLow:
        return 'Feed Hopper Low';
      case AlertType.reservoirLow:
        return 'Water Reservoir Low';
      case AlertType.feedingFailed:
        return 'Feeding Failed';
      case AlertType.feedingTimeout:
        return 'Feeding Timeout';
      case AlertType.pumpTimeout:
        return 'Water Pump Timeout';
      case AlertType.sensorError:
        return 'Sensor Error';
      case AlertType.deviceOffline:
        return 'Device Offline';
      case AlertType.deviceOnline:
        return 'Device Online';
      case AlertType.feedingCompleted:
        return 'Feeding Completed';
    }
  }
}
