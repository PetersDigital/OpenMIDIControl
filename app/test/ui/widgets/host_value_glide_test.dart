// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

import 'package:app/ui/widgets/host_value_glide.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  double? shown;

  Future<void> show(
    WidgetTester tester,
    double? value, {
    Object? identity,
    bool snap = false,
  }) => tester.pumpWidget(
    HostValueGlide(
      value: value,
      identity: identity,
      snap: snap,
      builder: (_, v) {
        shown = v;
        return const SizedBox();
      },
    ),
  );

  testWidgets('fills the gaps between slow host updates evenly', (
    tester,
  ) async {
    await show(tester, 0);
    final frames = <double>[];
    for (var update = 1; update <= 8; update++) {
      await show(tester, update * 0.1);
      for (var ms = 0; ms < 110; ms += 10) {
        await tester.pump(const Duration(milliseconds: 10));
        frames.add(shown!);
      }
    }
    final steps = [
      for (var i = 1; i < frames.length; i++) frames[i] - frames[i - 1],
    ];
    expect(steps.every((s) => s > 0), isTrue, reason: '$steps');
    expect(steps.every((s) => s < 0.02), isTrue, reason: '$steps');
  });

  testWidgets('ends exactly on the host value and then rests', (tester) async {
    await show(tester, 0.2);
    await show(tester, 0.7);
    expect(shown, lessThan(0.7));
    await tester.pump(const Duration(milliseconds: 250));
    expect(shown, 0.7);
    await tester.pump(const Duration(milliseconds: 10));
    expect(tester.hasRunningAnimations, isFalse);
  });

  testWidgets('fast updates are not held back', (tester) async {
    await show(tester, 0);
    for (var i = 1; i <= 20; i++) {
      await show(tester, i * 0.04);
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(shown, greaterThan(0.75));
  });

  testWidgets('never glides from nothing, to nothing or between controls', (
    tester,
  ) async {
    await show(tester, null, identity: 1);
    await show(tester, 0.4, identity: 1);
    expect(shown, 0.4);
    await show(tester, 0.9, identity: 2);
    expect(shown, 0.9);
    await show(tester, null, identity: 2);
    expect(shown, isNull);
  });

  testWidgets('can be removed before its value ever moved, or mid-glide', (
    tester,
  ) async {
    await show(tester, 0.5);
    await tester.pumpWidget(const SizedBox());
    await show(tester, 0);
    await show(tester, 1);
    await tester.pumpWidget(const SizedBox());
    expect(tester.hasRunningAnimations, isFalse);
  });

  testWidgets('follows a finger at once, even in the middle of a glide', (
    tester,
  ) async {
    await show(tester, 0);
    await show(tester, 1);
    await tester.pump(const Duration(milliseconds: 30));
    await show(tester, 0.5, snap: true);
    expect(shown, 0.5);
    await tester.pump(const Duration(milliseconds: 30));
    expect(shown, 0.5);
    expect(tester.hasRunningAnimations, isFalse);
  });
}
