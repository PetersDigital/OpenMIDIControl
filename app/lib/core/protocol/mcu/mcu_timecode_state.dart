// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

import 'dart:typed_data';

import 'package:meta/meta.dart';

/// Immutable MCU 10-digit timecode + 2-character assignment snapshot.
@immutable
final class McuTimecodeState {
  const McuTimecodeState({
    required this.timecode,
    required this.assignment,
    required this.hasTimecode,
    required this.hasAssignment,
  });

  final String timecode;
  final String assignment;
  final bool hasTimecode;
  final bool hasAssignment;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is McuTimecodeState &&
          timecode == other.timecode &&
          assignment == other.assignment;

  @override
  int get hashCode => Object.hash(timecode, assignment);
}

/// Pure-Dart reducer for MCU CC 0x40..0x49 (timecode) and 0x4A..0x4B (assignment).
final class McuTimecodeBuffer {
  static const int timeDigitCount = 10;
  static const int assignmentCount = 2;
  static const int totalCells = 12;

  final Uint8List _cells = Uint8List(totalCells);
  int _touchedMask = 0;

  bool apply(int cellIndex, int rawValue) {
    if (cellIndex < 0 || cellIndex >= totalCells) return false;
    final byte = rawValue & 0x7F;
    final bit = 1 << cellIndex;
    if ((_touchedMask & bit) != 0 && _cells[cellIndex] == byte) {
      return false;
    }
    _cells[cellIndex] = byte;
    _touchedMask |= bit;
    return true;
  }

  McuTimecodeState? snapshot() {
    if (_touchedMask == 0) return null;
    final hasTc = (_touchedMask & 0x3FF) != 0;
    final tcBuffer = StringBuffer();
    if (hasTc) {
      for (var i = timeDigitCount - 1; i >= 0; i--) {
        final raw = _cells[i];
        final glyph = _decodeGlyph(raw & 0x3F);
        tcBuffer.write(glyph == ' ' ? '0' : glyph);
        if (i == 7 || i == 5 || i == 3) {
          tcBuffer.write('.');
        }
      }
    }
    final tc = tcBuffer.toString();

    final asgBuffer = StringBuffer()
      ..write(_decodeGlyph(_cells[11] & 0x3F))
      ..write(_decodeGlyph(_cells[10] & 0x3F));
    final asg = asgBuffer.toString().trim();

    return McuTimecodeState(
      timecode: tc,
      assignment: asg,
      hasTimecode: hasTc,
      hasAssignment: asg.isNotEmpty,
    );
  }

  void clear() {
    _cells.fillRange(0, totalCells, 0);
    _touchedMask = 0;
  }

  static String _decodeGlyph(int code) {
    if (code == 0 || code == 0x20) return ' ';
    if (code >= 0x01 && code <= 0x1A) return String.fromCharCode(0x40 + code);
    if (code >= 0x21 && code <= 0x3F) return String.fromCharCode(code);
    return ' ';
  }
}
