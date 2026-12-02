// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

import 'dart:typed_data';

import 'package:meta/meta.dart';

/// Immutable 2x7-character MCU scribble-strip snapshot for one strip (0..7).
@immutable
final class McuLcdStrip {
  const McuLcdStrip({
    required this.strip,
    required this.row0,
    required this.row1,
  });

  final int strip;
  final String row0;
  final String row1;

  String get topText => row0.trim();
  String get bottomText => row1.trim();
  String get stripLabel => bottomText.isNotEmpty ? bottomText : topText;
  bool get hasContent => topText.isNotEmpty || bottomText.isNotEmpty;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is McuLcdStrip &&
          strip == other.strip &&
          row0 == other.row0 &&
          row1 == other.row1;

  @override
  int get hashCode => Object.hash(strip, row0, row1);
}

/// Pure-Dart 112-cell (56x2) Mackie Control LCD scribble-strip reducer.
final class McuLcdBuffer {
  static const cellCount = 112;
  static const rowWidth = 56;
  static const stripWidth = 7;
  static const stripCount = 8;

  final Uint8List _cells = Uint8List(cellCount)..fillRange(0, cellCount, 0x20);

  String get fullRow0 => String.fromCharCodes(_cells.sublist(0, rowWidth));

  bool get isNonPrimaryPanPage {
    final row0 = fullRow0;
    if (!row0.contains('Pan')) return false;
    return row0.contains('Front-Rear') ||
        (row0.contains('Page:') && !row0.contains('Page:01/'));
  }

  int _touchedStripMask = 0;
  int _clippedBytes = 0;

  int get clippedBytes => _clippedBytes;

  /// Returns true when [payload] is a valid MCU LCD SysEx body
  /// (`00 00 66 <deviceId> 12 <offset> [data...]`).
  static bool isLcdPayload(List<int> payload) =>
      payload.length >= 6 &&
      payload[0] == 0x00 &&
      payload[1] == 0x00 &&
      payload[2] == 0x66 &&
      (payload[3] == 0x14 || payload[3] == 0x15 || payload[3] == 0x10) &&
      payload[4] == 0x12;

  /// Applies an MCU LCD SysEx payload and returns a bitmask of dirty strips.
  int applySysEx(List<int> payload) {
    if (!isLcdPayload(payload)) return 0;
    final offset = payload[5];
    final dataLength = payload.length - 6;
    if (offset >= cellCount) {
      _clippedBytes += dataLength;
      return 0;
    }

    var dirtyMask = 0;
    for (var i = 0; i < dataLength; i++) {
      final cellIndex = offset + i;
      if (cellIndex >= cellCount) {
        _clippedBytes += dataLength - i;
        break;
      }
      final byte = payload[6 + i] & 0x7F;
      final strip = (cellIndex % rowWidth) ~/ stripWidth;
      final bit = 1 << strip;
      if (_cells[cellIndex] != byte || (_touchedStripMask & bit) == 0) {
        _cells[cellIndex] = byte;
        _touchedStripMask |= bit;
        dirtyMask |= bit;
      }
    }
    return dirtyMask;
  }

  /// Returns the current scribble-strip snapshot for [index] (0..7), or null
  /// if no LCD write has touched that strip in the current session.
  McuLcdStrip? strip(int index) {
    if (index < 0 || index >= stripCount) return null;
    if ((_touchedStripMask & (1 << index)) == 0) return null;
    final start0 = index * stripWidth;
    final start1 = rowWidth + start0;
    return McuLcdStrip(
      strip: index,
      row0: _decodeSlice(start0),
      row1: _decodeSlice(start1),
    );
  }

  void clear() {
    _cells.fillRange(0, cellCount, 0x20);
    _touchedStripMask = 0;
    _clippedBytes = 0;
  }

  String _decodeSlice(int start) {
    final buffer = StringBuffer();
    for (var i = 0; i < stripWidth; i++) {
      buffer.write(_decodeGlyph(_cells[start + i]));
    }
    return buffer.toString();
  }

  static String _decodeGlyph(int byte) {
    if (byte >= 0x20 && byte <= 0x7D) return String.fromCharCode(byte);
    if (byte == 0x7E) return '→';
    if (byte == 0x7F) return '←';
    return ' ';
  }
}
