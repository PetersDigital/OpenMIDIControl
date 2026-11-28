// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

import 'package:app/core/models/midi_event.dart';
import 'package:app/core/protocol/surface_detector.dart';
import 'package:flutter_test/flutter_test.dart';

MidiEvent voice(int word, int timeMs, {String sourceId = 'android:7'}) =>
    MidiEvent(word, timeMs, sourceId: sourceId);

void main() {
  test('detects downconverted HUI pings only after the expected cadence', () {
    final detector = SurfaceDetector(7, supportsMcu: true);

    expect(detector.observeVoice(voice(0x20800040, 0)), isTrue);
    expect(detector.observeVoice(voice(0x20800040, 100)), isTrue);
    expect(detector.observeVoice(voice(0x20800040, 1300)), isTrue);
    expect(detector.surface, DetectedSurface.generic);
    expect(detector.observeVoice(voice(0x20800040, 2500)), isTrue);
    expect(detector.surface, DetectedSurface.hui);

    detector.expireHui();
    expect(detector.surface, DetectedSurface.generic);
  });

  test('ignores other releases and other routes', () {
    final detector = SurfaceDetector(7, supportsMcu: true);
    for (final word in [
      0x20800000,
      0x20800041,
      0x20800140,
      0x20810040,
      0x21800040,
    ]) {
      expect(detector.observeVoice(voice(word, 0)), isFalse);
    }
    expect(
      detector.observeVoice(voice(0x20800040, 0, sourceId: 'android:8')),
      isFalse,
    );
  });
}
