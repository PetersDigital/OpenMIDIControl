// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

import '../models/midi_event.dart';
import '../models/sysex7_frame.dart';
import 'mcu/mcu_codec.dart';

enum DetectedSurface { generic, mcu, hui }

/// Classifies one bidirectional port generation on the selected group.
final class SurfaceDetector {
  SurfaceDetector(this.generation, {required this.supportsMcu})
    : sourceId = 'android:$generation';

  final int generation;
  final bool supportsMcu;
  final String sourceId;
  int? _lastPingNs;
  int? _huiEvidenceNs;
  int _consecutive = 0;
  DetectedSurface _surface = DetectedSurface.generic;
  DetectedSurface get surface => _surface;

  static const huiSilence = Duration(milliseconds: 3600);

  void observeSysEx(SysEx7Frame frame) {
    if (frame.generation != generation || frame.group != 0) return;
    final payload = frame.payload;
    if (supportsMcu && McuCodec.isStartupNotification(payload)) {
      _surface = DetectedSurface.mcu;
      _resetHuiEvidence();
    } else if (payload.length >= 6 &&
        payload[0] == 0 &&
        payload[1] == 0 &&
        payload[2] == 0x66 &&
        payload[3] == 0x05 &&
        payload[4] == 0) {
      _huiEvidenceNs = frame.timestampNs;
    }
  }

  /// Returns true for a ping on this route, including during observation.
  bool observeVoice(MidiEvent event) {
    if (!isPing(event)) return false;
    final now = event.timestampNs ?? event.timestamp * 1000000;
    final last = _lastPingNs;
    final gap = last == null ? 0 : now - last;
    _lastPingNs = now;
    _consecutive = gap >= 900000000 && gap <= 1500000000 ? _consecutive + 1 : 1;
    final evidence = _huiEvidenceNs;
    final corroborated =
        evidence != null &&
        (now - evidence).abs() <= huiSilence.inMicroseconds * 1000;
    if ((_consecutive >= 3 && surface != DetectedSurface.mcu) ||
        (_consecutive >= 2 && corroborated)) {
      _surface = DetectedSurface.hui;
    }
    return true;
  }

  bool isPing(MidiEvent event) =>
      event.sourceId == sourceId &&
      (event.ump == 0x20900000 ||
          event.ump == 0x20800040 ||
          (event.ump == 0x40800000 && event.umpWord1 == 0x80000000));

  void expireHui() {
    if (surface == DetectedSurface.hui) _surface = DetectedSurface.generic;
    _resetHuiEvidence();
  }

  void _resetHuiEvidence() {
    _lastPingNs = null;
    _huiEvidenceNs = null;
    _consecutive = 0;
  }
}
