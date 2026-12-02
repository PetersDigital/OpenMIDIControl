// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

import 'package:meta/meta.dart';

/// Immutable MCU channel meter snapshot for one strip (0..7).
@immutable
final class McuMeterState {
  const McuMeterState({
    required this.strip,
    required this.level,
    required this.aboveRange,
    required this.overload,
    required this.updatedAtMs,
  });

  static const int maxLevel = 12;
  static const int defaultDecayMsPerSegment = 300;

  final int strip;
  final int level;
  final bool aboveRange;
  final bool overload;
  final int updatedAtMs;

  int decayedLevel(
    int nowMs, {
    int decayMsPerSegment = defaultDecayMsPerSegment,
  }) {
    if (level <= 0) return 0;
    final elapsed = nowMs - updatedAtMs;
    if (elapsed <= 0) return level;
    return (level - (elapsed ~/ decayMsPerSegment)).clamp(0, maxLevel);
  }

  double decayedLevelDouble(
    int nowMs, {
    int decayMsPerSegment = defaultDecayMsPerSegment,
  }) {
    if (level <= 0) return 0.0;
    final elapsed = nowMs - updatedAtMs;
    if (elapsed <= 0) return level.toDouble();
    return (level - (elapsed / decayMsPerSegment)).clamp(
      0.0,
      maxLevel.toDouble(),
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is McuMeterState &&
          strip == other.strip &&
          level == other.level &&
          aboveRange == other.aboveRange &&
          overload == other.overload &&
          updatedAtMs == other.updatedAtMs;

  @override
  int get hashCode =>
      Object.hash(strip, level, aboveRange, overload, updatedAtMs);
}

/// Pure-Dart 8-strip MCU Channel Pressure meter reducer.
final class McuMeterBuffer {
  static const int stripCount = 8;

  final List<McuMeterState?> _strips = List<McuMeterState?>.filled(
    stripCount,
    null,
  );

  McuMeterState? apply(int strip, int code, int nowMs) {
    if (strip < 0 || strip >= stripCount || code < 0 || code > 0xF) {
      return null;
    }
    final prev = _strips[strip];
    final McuMeterState next;
    if (code <= 0xC) {
      next = McuMeterState(
        strip: strip,
        level: code,
        aboveRange: false,
        overload: prev?.overload ?? false,
        updatedAtMs: nowMs,
      );
    } else if (code == 0xD) {
      next = McuMeterState(
        strip: strip,
        level: McuMeterState.maxLevel,
        aboveRange: true,
        overload: prev?.overload ?? false,
        updatedAtMs: nowMs,
      );
    } else if (code == 0xE) {
      next = McuMeterState(
        strip: strip,
        level: prev?.level ?? 0,
        aboveRange: prev?.aboveRange ?? false,
        overload: true,
        updatedAtMs: prev?.updatedAtMs ?? nowMs,
      );
    } else {
      next = McuMeterState(
        strip: strip,
        level: prev?.level ?? 0,
        aboveRange: prev?.aboveRange ?? false,
        overload: false,
        updatedAtMs: prev?.updatedAtMs ?? nowMs,
      );
    }
    _strips[strip] = next;
    return next;
  }

  McuMeterState? strip(int index) {
    if (index < 0 || index >= stripCount) return null;
    return _strips[index];
  }

  void clear() {
    _strips.fillRange(0, stripCount, null);
  }
}
