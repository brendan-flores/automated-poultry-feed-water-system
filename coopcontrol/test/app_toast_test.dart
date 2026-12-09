import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:coopcontrol/core/widgets/app_toast.dart';

void main() {

  Widget host(Widget child) => MaterialApp(home: Scaffold(body: child));

  testWidgets('showSuccess renders message with check icon', (tester) async {
    await tester.pumpWidget(host(const SizedBox()));
    final ctx = tester.element(find.byType(SizedBox));

    AppToast.showSuccess(ctx, 'Schedule saved');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.text('Schedule saved'), findsOneWidget);
    expect(find.byIcon(Icons.check_circle_outline), findsOneWidget);
    AppToast.dismiss();
  });

  testWidgets('showError renders message with error icon', (tester) async {
    await tester.pumpWidget(host(const SizedBox()));
    final ctx = tester.element(find.byType(SizedBox));

    AppToast.showError(ctx, 'Sync failed');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.text('Sync failed'), findsOneWidget);
    expect(find.byIcon(Icons.error_outline), findsOneWidget);
    AppToast.dismiss();
  });

  testWidgets('new toast replaces the previous one', (tester) async {
    await tester.pumpWidget(host(const SizedBox()));
    final ctx = tester.element(find.byType(SizedBox));

    AppToast.showSuccess(ctx, 'First');
    await tester.pump();
    AppToast.showError(ctx, 'Second');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.text('First'), findsNothing);
    expect(find.text('Second'), findsOneWidget);
    AppToast.dismiss();
  });

  testWidgets('toast auto-dismisses after duration', (tester) async {
    await tester.pumpWidget(host(const SizedBox()));
    final ctx = tester.element(find.byType(SizedBox));

    AppToast.show(ctx, 'Transient');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Transient'), findsOneWidget);

    await tester.pump(const Duration(seconds: 3));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Transient'), findsNothing);
  });
}
