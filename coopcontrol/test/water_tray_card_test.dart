import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:coopcontrol/data/models/device_state.dart';
import 'package:coopcontrol/features/home/water_tray_card.dart';

DeviceState _state({
  TrayState trayState = TrayState.unknown,
  int? trayRaw,
  int? trayDebounced,
  String? waterMode,
}) {
  return DeviceState(
    source: TelemetrySource.local,
    updatedAt: DateTime(2025, 1, 1),
    trayRaw: trayRaw,
    trayDebounced: trayDebounced,
    trayState: trayState,
    waterMode: waterMode,
  );
}

void main() {
  group('WaterTrayCard', () {
    testWidgets('renders title and water-available status', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: WaterTrayCard(
              state: _state(
                trayState: TrayState.waterAvailable,
                trayRaw: 1,
                trayDebounced: 1,
                waterMode: 'IDLE',
              ),
            ),
          ),
        ),
      );

      expect(find.text('Water Tray — Float P19'), findsOneWidget);
      expect(find.text('Water Available'), findsNWidgets(2)); // chip + row
      expect(find.text('1'), findsNWidgets(2)); // raw + debounced
      expect(find.text('Pump mode'), findsOneWidget);
      expect(find.text('Idle'), findsOneWidget);
    });

    testWidgets('renders low/refilling status and pump mode label', (
      tester,
    ) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: WaterTrayCard(
              state: _state(
                trayState: TrayState.low,
                trayRaw: 0,
                trayDebounced: 0,
                waterMode: 'AUTO_REFILL',
              ),
            ),
          ),
        ),
      );

      expect(find.text('Low — Refilling'), findsNWidgets(2));
      expect(find.text('Auto Refill'), findsOneWidget);
    });

    testWidgets('degrades to dashes on old firmware (no tray fields)', (
      tester,
    ) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: WaterTrayCard(state: _state())),
        ),
      );

      expect(find.text('Unknown'), findsNWidgets(2));
      expect(find.text('—'), findsNWidgets(2)); // raw + debounced
      expect(find.text('Pump mode'), findsNothing);
    });
  });
}
