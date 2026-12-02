// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

import 'package:app/core/protocol/mcu/mcu_vpot_ring_state.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('decodes boostCut 20B03016 and center LED 20B03056', () {
    final s1 = McuVPotRingState.fromRaw(0, 0x16);
    expect(s1.mode, McuVPotRingMode.boostCut);
    expect(s1.position, 6);
    expect(s1.centerLed, isFalse);
    expect(s1.segmentMask, 1 << 5);

    final s2 = McuVPotRingState.fromRaw(0, 0x56);
    expect(s2.centerLed, isTrue);
    expect(s2.segmentMask, 1 << 5);
  });

  test('decodes all four modes, extremes, and invalid positions', () {
    expect(McuVPotRingState.fromRaw(0, 0x00).segmentMask, 0);
    expect(McuVPotRingState.fromRaw(0, 0x01).segmentMask, 1 << 0);
    expect(McuVPotRingState.fromRaw(0, 0x0B).segmentMask, 1 << 10);
    expect(McuVPotRingState.fromRaw(0, 0x0C).segmentMask, 0);

    // boostCut: left extreme (pos 1 -> bits 0..5), right extreme (pos 11 -> bits 5..10)
    expect(McuVPotRingState.fromRaw(0, 0x11).segmentMask, 0x03F);
    expect(McuVPotRingState.fromRaw(0, 0x1B).segmentMask, 0x7E0);

    // wrap: pos 4 -> bits 0..3
    expect(McuVPotRingState.fromRaw(7, 0x24).segmentMask, 0x00F);

    // spread: pos 1 -> center, pos 2 -> bits 4..6, pos 6 -> all 11, pos 7 -> invalid 0
    expect(McuVPotRingState.fromRaw(0, 0x31).segmentMask, 1 << 5);
    expect(McuVPotRingState.fromRaw(0, 0x32).segmentMask, 0x070);
    expect(McuVPotRingState.fromRaw(0, 0x36).segmentMask, 0x7FF);
    expect(McuVPotRingState.fromRaw(0, 0x37).segmentMask, 0);
  });
}
