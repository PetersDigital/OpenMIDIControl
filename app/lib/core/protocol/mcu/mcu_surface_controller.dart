// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

import 'mcu_codec.dart';
import 'mcu_lcd_state.dart';
import 'mcu_meter_state.dart';
import 'mcu_timecode_state.dart';

/// Owns per-session MCU surface feedback state, bank generation, and scrubbing.
final class McuSurfaceController {
  final Map<int, int> _faders = <int, int>{};
  final Map<int, McuLampState> _lamps = <int, McuLampState>{};
  final Map<int, int> _timeDigits = <int, int>{};
  final Map<int, McuVPotRingFeedback> _vPotRings = <int, McuVPotRingFeedback>{};
  final McuLcdBuffer _lcd = McuLcdBuffer();
  final McuMeterBuffer _meters = McuMeterBuffer();
  final McuTimecodeBuffer _timecode = McuTimecodeBuffer();

  int _bankGeneration = 0;
  int _pendingBankShifts = 0;

  int? faderValue(int strip) => _faders[strip];
  McuLampState? lampState(int note) => _lamps[note];
  int? timeDigit(int digit) => _timeDigits[digit];
  McuVPotRingFeedback? vPotRing(int strip) => _vPotRings[strip];
  McuLcdStrip? lcdStrip(int strip) => _lcd.strip(strip);
  McuMeterState? meterState(int strip) => _meters.strip(strip);
  McuTimecodeState? get timecode => _timecode.snapshot();
  bool get isNonPrimaryPanPage => _lcd.isNonPrimaryPanPage;
  int get bankGeneration => _bankGeneration;
  int get pendingBankShifts => _pendingBankShifts;

  /// Applies a decoded voice-channel [McuFeedback] and returns the events to
  /// publish to UI listeners.
  List<McuFeedback> handleVoiceFeedback(McuFeedback feedback, int nowMs) {
    switch (feedback) {
      case McuFaderFeedback(:final strip, :final value):
        _faders[strip] = value;
        return [feedback];
      case McuLampFeedback(:final note, :final state):
        _lamps[note] = state;
        return [feedback];
      case McuTimeDigitFeedback(:final digit, :final value):
        _timeDigits[digit] = value;
        if (_timecode.apply(digit, value)) {
          final snapshot = _timecode.snapshot();
          if (snapshot != null) {
            return [feedback, McuTimecodeFeedback(snapshot)];
          }
        }
        return [feedback];
      case McuVPotRingFeedback(:final strip):
        _vPotRings[strip] = feedback;
        return [feedback];
      case McuMeterFeedback(:final strip, :final code):
        final updated = _meters.apply(strip, code, nowMs);
        if (updated == null) return const [];
        return [McuMeterFeedback(strip, code, state: updated)];
      case McuLcdFeedback():
      case McuTimecodeFeedback():
        return const [];
    }
  }

  /// Applies an inbound SysEx7 [payload] and returns dirty [McuLcdFeedback]s.
  List<McuFeedback> handleSysEx(List<int> payload) {
    if (!McuLcdBuffer.isLcdPayload(payload)) return const [];
    _pendingBankShifts = 0;
    final dirtyMask = _lcd.applySysEx(payload);
    if (dirtyMask == 0) return const [];
    return [
      for (var strip = 0; strip < McuLcdBuffer.stripCount; strip++)
        if ((dirtyMask & (1 << strip)) != 0)
          McuLcdFeedback(strip, _lcd.strip(strip)!),
    ];
  }

  /// Advances bank generation and immediately scrubs all meter peaks/overloads.
  List<McuFeedback> beginBankShift(int nowMs) {
    _bankGeneration++;
    _pendingBankShifts++;
    _meters.clear();
    return [
      for (var strip = 0; strip < McuMeterBuffer.stripCount; strip++)
        McuMeterFeedback(
          strip,
          0xF,
          state: McuMeterState(
            strip: strip,
            level: 0,
            aboveRange: false,
            overload: false,
            updatedAtMs: nowMs,
          ),
        ),
    ];
  }

  void clear() {
    _faders.clear();
    _lamps.clear();
    _timeDigits.clear();
    _vPotRings.clear();
    _lcd.clear();
    _meters.clear();
    _timecode.clear();
    _pendingBankShifts = 0;
  }
}
