// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

import 'package:app/core/protocol/mcu/mcu_lcd_state.dart';
import 'package:flutter_test/flutter_test.dart';

List<int> lcdSysEx(int offset, List<int> data, {int deviceId = 0x14}) => [
  0x00,
  0x00,
  0x66,
  deviceId,
  0x12,
  offset,
  ...data,
];

void main() {
  test('validates MCU LCD SysEx payloads', () {
    expect(McuLcdBuffer.isLcdPayload(lcdSysEx(0, [])), isTrue);
    expect(McuLcdBuffer.isLcdPayload(lcdSysEx(0, [], deviceId: 0x15)), isTrue);
    expect(McuLcdBuffer.isLcdPayload(lcdSysEx(0, [], deviceId: 0x10)), isTrue);
    expect(McuLcdBuffer.isLcdPayload([0x00, 0x00, 0x66, 0x14, 0x12]), isFalse);
    expect(
      McuLcdBuffer.isLcdPayload([0x00, 0x00, 0x66, 0x14, 0x13, 0x00]),
      isFalse,
    );
    expect(
      McuLcdBuffer.isLcdPayload([0x00, 0x00, 0x65, 0x14, 0x12, 0x00]),
      isFalse,
    );
  });

  test('offset 54 with 4 chars updates strip 7 row 0 and strip 0 row 1', () {
    final buffer = McuLcdBuffer();
    final dirty = buffer.applySysEx(lcdSysEx(54, 'ABCD'.codeUnits));
    expect(dirty, (1 << 0) | (1 << 7));
    expect(buffer.strip(7)!.row0, '     AB');
    expect(buffer.strip(7)!.row1, '       ');
    expect(buffer.strip(0)!.row0, '       ');
    expect(buffer.strip(0)!.row1, 'CD     ');
    expect(buffer.strip(1), isNull);
  });

  test('clips writes past cell 111 and ignores offset >= 112', () {
    final buffer = McuLcdBuffer();
    final dirty111 = buffer.applySysEx(lcdSysEx(111, 'XY'.codeUnits));
    expect(dirty111, 1 << 7);
    expect(buffer.clippedBytes, 1);
    expect(buffer.strip(7)!.row1, '      X');

    final dirty112 = buffer.applySysEx(lcdSysEx(112, 'Z'.codeUnits));
    expect(dirty112, 0);
    expect(buffer.clippedBytes, 2);
  });

  test('replicating an identical packet produces dirtyMask 0', () {
    final buffer = McuLcdBuffer();
    final packet = lcdSysEx(0, 'Drums  '.codeUnits);
    expect(buffer.applySysEx(packet), 1 << 0);
    expect(buffer.applySysEx(packet), 0);
  });

  test('preserves spaces, partial writes, glyphs, and clear resets', () {
    final buffer = McuLcdBuffer();
    buffer.applySysEx(lcdSysEx(7, [0x41, 0x20, 0x7E, 0x7F, 0x0A, 0x42]));
    final strip1 = buffer.strip(1)!;
    expect(strip1.row0, 'A →← B ');
    expect(strip1.stripLabel, 'A →← B');

    buffer.applySysEx(lcdSysEx(63, 'Pan L12'.codeUnits));
    expect(buffer.strip(1)!.topText, 'A →← B');
    expect(buffer.strip(1)!.bottomText, 'Pan L12');
    expect(buffer.strip(1)!.stripLabel, 'Pan L12');

    buffer.clear();
    expect(buffer.strip(1), isNull);
    expect(buffer.clippedBytes, 0);
  });
}
