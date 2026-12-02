// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

import 'package:app/core/protocol/mcu/mcu_codec.dart';
import 'package:app/core/protocol/mcu/mcu_surface_controller.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../../fixtures/mcu/cubase_replay_fixtures.dart';

void main() {
  test('replays Cubase 15 MT=0x2 + SysEx7 golden fixture', () {
    final controller = McuSurfaceController();
    controller.handleSysEx(CubaseReplayFixtures.row0BannerSysEx);
    final lcdEvents = controller.handleSysEx(
      CubaseReplayFixtures.row1TracksSysEx,
    );
    expect(lcdEvents, hasLength(8));
    expect(controller.lcdStrip(0)!.stripLabel, 'Audi01');
    expect(controller.lcdStrip(7)!.stripLabel, 'Audi08');

    for (final event in CubaseReplayFixtures.cubase15VoiceEvents) {
      final decoded = McuCodec.decode(event);
      if (decoded != null) {
        controller.handleVoiceFeedback(decoded, event.timestamp);
      }
    }

    expect(controller.faderValue(0), 12864);
    expect(controller.vPotRing(0)!.position, 6);
    expect(controller.meterState(2)!.level, 2);
    expect(controller.meterState(2)!.overload, isFalse);
    expect(controller.timecode!.timecode, '000.00.00.021');
  });

  test('replays Cubase 16 MT=0x4 + SysEx7 golden fixture', () {
    final controller = McuSurfaceController();
    controller.handleSysEx(CubaseReplayFixtures.row1TracksSysEx);

    for (final event in CubaseReplayFixtures.cubase16VoiceEvents) {
      final decoded = McuCodec.decode(event);
      if (decoded != null) {
        controller.handleVoiceFeedback(decoded, event.timestamp);
      }
    }

    expect(controller.faderValue(0), 12864);
    expect(controller.vPotRing(0)!.position, 6);
    expect(controller.meterState(2)!.level, 10);
    expect(controller.meterState(2)!.overload, isTrue);
    expect(controller.timecode!.timecode, '000.00.00.021');
  });

  test(
    'beginBankShift increments generation, scrubs meters, and reconciles',
    () {
      final controller = McuSurfaceController();
      controller.handleVoiceFeedback(const McuMeterFeedback(2, 0xE), 100);
      expect(controller.meterState(2)!.overload, isTrue);

      final scrubEvents = controller.beginBankShift(200);
      expect(controller.bankGeneration, 1);
      expect(controller.pendingBankShifts, 1);
      expect(scrubEvents, hasLength(8));
      expect(controller.meterState(2), isNull);

      controller.handleSysEx(CubaseReplayFixtures.row1TracksSysEx);
      expect(controller.pendingBankShifts, 0);
    },
  );
}
