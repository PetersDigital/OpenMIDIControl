// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

import '../midi_utils.dart';
import '../models/action_payload.dart';
import '../protocol/mcu/mcu_codec.dart';

/// Formats live control readouts to match each assigned MIDI or MCU parameter.
abstract final class ControlValueFormatter {
  static const List<(double, double)> _mcuDbAnchors = [
    (0.0005, -90.0),
    (0.05, -60.0),
    (2806 / 16383, -40.0),
    (4789 / 16383, -30.0),
    (6816 / 16383, -20.0),
    (7693 / 16383, -15.0),
    (8842 / 16383, -10.0),
    (10847 / 16383, -5.0),
    (12864 / 16383, 0.0), // Cubase MCU feedback at unity gain.
    (1.0, 6.02),
  ];

  /// Formats a normalized continuous control position (`0.0..1.0`).
  static String formatContinuous(ActionPayload? payload, double normalized) {
    final n = normalized.clamp(0.0, 1.0).toDouble();
    return switch (payload) {
      McuActionPayload(target: McuTarget.fader) => formatMcuDb(n),
      PitchBendPayload() => _formatSignedPercent(n),
      CcPayload(highResolution: true) ||
      CcPayload(midi2: true) => '${(n * 100).round()}%',
      RelativeCcPayload() => 'REL',
      NotePayload(:final note) => MidiUtils.getNoteName(note),
      _ => '${(n * 127).round()}',
    };
  }

  /// Maps normalized MCU fader position (`0.0..1.0`) to a <=5-char dB string.
  static String formatMcuDb(double normalized) {
    final n = normalized.clamp(0.0, 1.0).toDouble();
    if (n <= _mcuDbAnchors.first.$1) return '-∞';
    final db = _interpolateDb(n);
    if (db <= -9.95) return db.toStringAsFixed(1);
    if (db < -0.005) return db.toStringAsFixed(2);
    if (db <= 0.005) return '0.00';
    return '+${db.toStringAsFixed(2)}';
  }

  /// Formats an encoder readout, preferring MCU V-Pot Pan feedback when active.
  static String formatEncoder(
    ActionPayload? payload,
    int currentValue, {
    McuVPotRingFeedback? vPotRing,
  }) {
    if (payload case McuActionPayload(target: McuTarget.vPot)) {
      final pos = vPotRing?.position;
      if (pos != null && pos >= 1 && pos <= 11) {
        if (vPotRing?.mode != 1) {
          return '${((pos / 11.0) * 100).round()}%';
        }
        if (pos == 1) return 'L';
        if (pos == 11) return 'R';
        if (pos == 6) return 'C';
        return pos < 6 ? 'L${(6 - pos) * 20}' : 'R${(pos - 6) * 20}';
      }
      return 'PAN';
    }
    if (payload is RelativeCcPayload) return '$currentValue';
    return formatContinuous(payload, currentValue / 127.0);
  }

  /// Formats a 14-bit pan position on the host's `L100..C..R100` scale.
  static String formatPan14(int value14) {
    final unit = ((value14.clamp(0, 16383) - 8192) * 100 / 8192).round();
    if (unit == 0) return 'C';
    return unit < 0 ? 'L${-unit}' : 'R$unit';
  }

  static final RegExp _plainPan = RegExp(r'^(C|[LR]\s?\d+)$');

  /// Shows the live [value14], keeping host text that is not a plain position
  /// (for example `Off` on a MIDI track).
  static String formatHostPan(int value14, String hostText) =>
      hostText.isEmpty || _plainPan.hasMatch(hostText)
      ? formatPan14(value14)
      : hostText;

  static const List<String> _mcuMeterDbLadder = [
    '',
    '-60',
    '-48',
    '-36',
    '-24',
    '-18',
    '-12',
    '-9',
    '-6',
    '-4',
    '-2',
    '-1',
    '0.0',
  ];

  /// Maps a 0..12 MCU meter segment level to an approximate dBFS readout.
  static String formatMcuMeterDb(int level, {bool overload = false}) {
    if (overload) return 'CLIP';
    return _mcuMeterDbLadder[level.clamp(0, _mcuMeterDbLadder.length - 1)];
  }

  static double _interpolateDb(double normalized) {
    for (var i = 1; i < _mcuDbAnchors.length; i++) {
      final (x0, y0) = _mcuDbAnchors[i - 1];
      final (x1, y1) = _mcuDbAnchors[i];
      if (normalized <= x1) {
        final t = (normalized - x0) / (x1 - x0);
        return y0 + t * (y1 - y0);
      }
    }
    return _mcuDbAnchors.last.$2;
  }

  static String _formatSignedPercent(double normalized) {
    final pct = ((normalized * 2.0 - 1.0) * 100).round();
    return pct > 0 ? '+$pct%' : '$pct%';
  }
}
