// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

import 'package:app/core/models/midi_event.dart';
import 'package:app/core/protocol/mcu/mcu_codec.dart';
import 'package:app/core/protocol/mcu/mcu_timecode_state.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('decodes timecode on both Ch 1 and Ch 16, MT=0x2 and MT=0x4', () {
    final buffer = McuTimecodeBuffer();
    expect(buffer.snapshot(), isNull);

    final f1 =
        McuCodec.decode(MidiEvent(0x20B04071, 1)) as McuTimeDigitFeedback;
    final f2 =
        McuCodec.decode(MidiEvent(0x20BF4132, 2)) as McuTimeDigitFeedback;
    final f3 =
        McuCodec.decode(MidiEvent(0x40BF4A00, 3, umpWord1: 0x01 << 25))
            as McuTimeDigitFeedback;

    expect(buffer.apply(f1.digit, f1.value), isTrue);
    expect(buffer.apply(f1.digit, f1.value), isFalse); // duplicate suppressed
    expect(buffer.apply(f2.digit, f2.value), isTrue);
    expect(buffer.apply(f3.digit, f3.value), isTrue);

    final snap = buffer.snapshot()!;
    expect(snap.timecode, '000.00.00.021');
    expect(snap.assignment, 'A');
    expect(snap.hasTimecode, isTrue);
    expect(snap.hasAssignment, isTrue);

    buffer.clear();
    expect(buffer.snapshot(), isNull);
  });

  test('zero-pads internal blank spaces for steady double-digit display', () {
    final buffer = McuTimecodeBuffer();
    buffer.apply(4, 0x71); // '1.'
    buffer.apply(3, 0x20); // ' '
    buffer.apply(2, 0x72); // '2.'
    buffer.apply(1, 0x20); // ' '
    buffer.apply(0, 0x33); // '3'
    expect(buffer.snapshot()!.timecode, '000.00.10.203');
  });
}
