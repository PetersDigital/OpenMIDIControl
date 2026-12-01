// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

import 'dart:typed_data';

import 'package:app/core/models/sysex7_frame.dart';
import 'package:app/core/protocol/surface_detector.dart';
import 'package:flutter_test/flutter_test.dart';

SysEx7Frame sysex(
  List<int> bytes, {
  int generation = 7,
  int group = 0,
  int timestampNs = 0,
}) => SysEx7Frame.fromPlatform({
  'type': 'sysex7',
  'generation': generation,
  'sequence': 1,
  'group': group,
  'timestampNs': timestampNs,
  'payload': Uint8List.fromList(bytes),
})!;

void main() {
  test('detects MCU startup notification on matching generation and group', () {
    final detector = SurfaceDetector(7, supportsMcu: true);
    expect(detector.surface, DetectedSurface.generic);

    detector.observeSysEx(sysex([0, 0, 0x66, 0x14, 0x1a, 0]));
    expect(detector.surface, DetectedSurface.mcu);
  });

  test('ignores other routes, groups, or non-MCU hosts', () {
    final detector = SurfaceDetector(7, supportsMcu: true);
    detector.observeSysEx(sysex([0, 0, 0x66, 0x14, 0x1a, 0], generation: 8));
    detector.observeSysEx(sysex([0, 0, 0x66, 0x14, 0x1a, 0], group: 1));
    expect(detector.surface, DetectedSurface.generic);

    final noMcu = SurfaceDetector(7, supportsMcu: false);
    noMcu.observeSysEx(sysex([0, 0, 0x66, 0x14, 0x1a, 0]));
    expect(noMcu.surface, DetectedSurface.generic);
  });
}
