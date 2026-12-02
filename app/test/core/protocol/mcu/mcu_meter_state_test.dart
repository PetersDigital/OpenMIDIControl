// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

import 'package:app/core/models/midi_event.dart';
import 'package:app/core/protocol/mcu/mcu_codec.dart';
import 'package:app/core/protocol/mcu/mcu_meter_state.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('decodes strip 3 fixture with latched overload and clear', () {
    final buffer = McuMeterBuffer();

    final s1 = buffer.apply(2, 0xA, 100)!;
    expect(s1.level, 10);
    expect(s1.aboveRange, isFalse);
    expect(s1.overload, isFalse);

    final s2 = buffer.apply(2, 0xE, 200)!;
    expect(s2.level, 10);
    expect(s2.overload, isTrue);

    final s3 = buffer.apply(2, 0x2, 300)!;
    expect(s3.level, 2);
    expect(s3.overload, isTrue);

    final s4 = buffer.apply(2, 0xF, 400)!;
    expect(s4.level, 2);
    expect(s4.overload, isFalse);
  });

  test('0xD sets aboveRange and maxLevel, and decay steps every 300ms', () {
    final buffer = McuMeterBuffer();
    final state = buffer.apply(0, 0xD, 1000)!;
    expect(state.level, 12);
    expect(state.aboveRange, isTrue);
    expect(state.decayedLevel(1000), 12);
    expect(state.decayedLevel(1299), 12);
    expect(state.decayedLevel(1300), 11);
    expect(state.decayedLevel(4600), 0);
  });

  test('ignores out-of-range strips/codes and clear resets all strips', () {
    final buffer = McuMeterBuffer();
    expect(buffer.apply(-1, 0x5, 0), isNull);
    expect(buffer.apply(8, 0x5, 0), isNull);
    expect(buffer.apply(0, 0x10, 0), isNull);

    buffer.apply(0, 0x8, 0);
    expect(buffer.strip(0), isNotNull);
    buffer.clear();
    expect(buffer.strip(0), isNull);
  });

  test('decodes MT=0x4 Channel Pressure with bit-repeated lower 25 bits', () {
    final feedback = McuCodec.decode(
      MidiEvent(0x40D00000, 1, umpWord1: (0x2A << 25) | 0x01ABCDEF),
    );
    expect(feedback, isA<McuMeterFeedback>());
    final meter = feedback as McuMeterFeedback;
    expect(meter.strip, 2);
    expect(meter.code, 0xA);
  });
}
