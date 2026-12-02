// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

import 'package:app/core/models/midi_event.dart';

/// Compact golden Cubase 15 (MT=0x2) and Cubase 16 (MT=0x4) MCU replay fixtures.
abstract final class CubaseReplayFixtures {
  static const List<int> startupSysEx = [0x00, 0x00, 0x66, 0x14, 0x1A, 0x00];

  static final List<int> row0BannerSysEx = [
    0x00,
    0x00,
    0x66,
    0x14,
    0x12,
    0x00,
    ...'Pan    Left-  Right  Page   :01/02 '.codeUnits,
  ];

  static final List<int> row1TracksSysEx = [
    0x00,
    0x00,
    0x66,
    0x14,
    0x12,
    56,
    ...'Audi01 Audi02 Audi03 Audi04 Audi05 Audi06 Audi07 Audi08 '.codeUnits,
  ];

  static final List<MidiEvent> cubase15VoiceEvents = [
    // Strip 0 unity gain (12864 = 0x3240 -> LSB 0x40, MSB 0x64)
    MidiEvent(0x20E04064, 10),
    // Strip 0 V-Pot boost/cut pos 6 (center)
    MidiEvent(0x20B03016, 20),
    // Strip 2 meter: level 10 -> overload -> level 2 -> clear
    MidiEvent(0x20D02A00, 30),
    MidiEvent(0x20D02E00, 40),
    MidiEvent(0x20D02200, 50),
    MidiEvent(0x20D02F00, 60),
    // Ch 16 timecode: '21.'
    MidiEvent(0x20BF4071, 70),
    MidiEvent(0x20BF4132, 80),
  ];

  static final List<MidiEvent> cubase16VoiceEvents = [
    // Strip 0 unity gain (12864 << 18)
    MidiEvent(0x40E00000, 10, umpWord1: 12864 << 18),
    // Strip 0 V-Pot boost/cut pos 6 (0x16 << 25)
    MidiEvent(0x40B03000, 20, umpWord1: (0x16 << 25) | 0x00ABCDEF),
    // Strip 2 meter with bit-repeated lower 25 bits
    MidiEvent(0x40D00000, 30, umpWord1: (0x2A << 25) | 0x01ABCDEF),
    MidiEvent(0x40D00000, 40, umpWord1: (0x2E << 25) | 0x01ABCDEF),
    // Ch 16 timecode: '21.'
    MidiEvent(0x40BF4000, 50, umpWord1: 0x71 << 25),
    MidiEvent(0x40BF4100, 60, umpWord1: 0x32 << 25),
  ];
}
