// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

import 'package:app/ui/widgets/background_keep_alive_setting.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  Future<List<int>> show(WidgetTester tester, int minutes) async {
    final picked = <int>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: BackgroundKeepAliveSetting(
            minutes: minutes,
            onChanged: picked.add,
          ),
        ),
      ),
    );
    return picked;
  }

  testWidgets('shows the current limit and offers every choice', (
    tester,
  ) async {
    final picked = await show(tester, 15);
    expect(find.text('Stay connected in the background'), findsOneWidget);
    expect(find.text('15 min'), findsOneWidget);

    await tester.tap(find.text('15 min'));
    await tester.pumpAndSettle();
    for (final label in ['Off', '5 min', '30 min', '1 hour']) {
      expect(find.text(label), findsWidgets);
    }
    await tester.tap(find.text('30 min').last);
    await tester.pumpAndSettle();
    expect(picked, [30]);
  });

  testWidgets('Off says the connection ends on leaving', (tester) async {
    await show(tester, 0);
    expect(find.text('Off'), findsOneWidget);
    expect(find.textContaining('ends when you leave'), findsOneWidget);
  });
}
