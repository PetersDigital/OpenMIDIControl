// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

import '../models/sysex7_frame.dart';
import 'mcu/mcu_codec.dart';

enum DetectedSurface { generic, mcu }

/// Classifies one bidirectional port generation on the selected group.
final class SurfaceDetector {
  SurfaceDetector(this.generation, {required this.supportsMcu})
    : sourceId = 'android:$generation';

  final int generation;
  final bool supportsMcu;
  final String sourceId;
  DetectedSurface _surface = DetectedSurface.generic;
  DetectedSurface get surface => _surface;

  void observeSysEx(SysEx7Frame frame) {
    if (frame.generation != generation || frame.group != 0) return;
    if (supportsMcu && McuCodec.isStartupNotification(frame.payload)) {
      _surface = DetectedSurface.mcu;
    }
  }
}
