// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

import 'package:app/core/models/midi_event.dart';
import 'package:app/core/protocol/hui/hui_header_session.dart';
import 'package:flutter_test/flutter_test.dart';

MidiEvent cc(int number, int value, {int generation = 7, int group = 0}) =>
    MidiEvent(
      0x20b00000 | (group << 24) | (number << 8) | value,
      0,
      sourceId: 'android:$generation',
    );

void main() {
  test('combines Cubase 15 Track 8 and Cubase 16 fader captures', () {
    final session = HuiHeaderSession(7);
    final values = <(int, int)>[];
    void receive(MidiEvent event) {
      expect(session.consumeFader(event, (s, v) => values.add((s, v))), isTrue);
    }

    receive(cc(7, 79));
    receive(cc(0, 0x64));
    expect(values, isEmpty);
    receive(cc(39, 10));
    receive(cc(32, 0x67));
    expect(values, [(7, 10122), (0, 0x3267)]);
    expect(session.faderValue(7), 10122);
    expect(session.faderValue(8), isNull);
    receive(cc(39, 12));
    expect(values, hasLength(2));
  });

  test('isolates generations and groups and accepts MIDI 2.0 CC', () {
    final session = HuiHeaderSession(7);
    final values = <(int, int)>[];
    void record(int strip, int value) => values.add((strip, value));
    expect(session.consumeFader(cc(0, 99, generation: 6), record), isFalse);
    expect(session.consumeFader(cc(0, 99, group: 1), record), isFalse);
    expect(session.consumeFader(cc(12, 0x0e), record), isFalse);
    session.consumeFader(cc(32, 1), record);
    expect(values, isEmpty);
    session.consumeFader(
      const MidiEvent(
        0x40b00000,
        0,
        umpWord1: 0xc8000000,
        sourceId: 'android:7',
      ),
      record,
    );
    final reopened = HuiHeaderSession(8);
    reopened.consumeFader(cc(32, 1, generation: 8), record);
    expect(values, isEmpty);
    session.consumeFader(cc(32, 0x67), record);
    expect(values, [(0, 0x3267)]);
  });
}
