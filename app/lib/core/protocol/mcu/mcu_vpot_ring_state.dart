// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

import 'dart:math' as math;

import 'package:meta/meta.dart';

enum McuVPotRingMode { dot, boostCut, wrap, spread }

/// Immutable 11-segment MCU V-Pot LED ring state for one strip (0..7).
@immutable
final class McuVPotRingState {
  const McuVPotRingState({
    required this.strip,
    required this.rawValue,
    required this.mode,
    required this.position,
    required this.centerLed,
    required this.segmentMask,
  });

  factory McuVPotRingState.fromRaw(int strip, int rawValue) {
    final mode = McuVPotRingMode.values[(rawValue >>> 4) & 0x03];
    final position = rawValue & 0x0F;
    final centerLed = (rawValue & 0x40) != 0;
    return McuVPotRingState(
      strip: strip,
      rawValue: rawValue,
      mode: mode,
      position: position,
      centerLed: centerLed,
      segmentMask: _computeMask(mode, position),
    );
  }

  final int strip;
  final int rawValue;
  final McuVPotRingMode mode;
  final int position;
  final bool centerLed;
  final int segmentMask;

  static int _computeMask(McuVPotRingMode mode, int position) {
    if (position == 0) return 0;
    switch (mode) {
      case McuVPotRingMode.dot:
        if (position < 1 || position > 11) return 0;
        return 1 << (position - 1);
      case McuVPotRingMode.boostCut:
        if (position < 1 || position > 11) return 0;
        final lo = math.min(5, position - 1);
        final hi = math.max(5, position - 1);
        var mask = 0;
        for (var i = lo; i <= hi; i++) {
          mask |= 1 << i;
        }
        return mask;
      case McuVPotRingMode.wrap:
        if (position < 1 || position > 11) return 0;
        return (1 << position) - 1;
      case McuVPotRingMode.spread:
        if (position < 1 || position > 6) return 0;
        var mask = 0;
        for (var i = 0; i < position; i++) {
          mask |= (1 << (5 - i)) | (1 << (5 + i));
        }
        return mask;
    }
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is McuVPotRingState &&
          strip == other.strip &&
          rawValue == other.rawValue;

  @override
  int get hashCode => Object.hash(strip, rawValue);
}
