// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

import '../../models/action_payload.dart';
import '../../models/midi_event.dart';
import 'mcu_lcd_state.dart';
import 'mcu_meter_state.dart';
import 'mcu_timecode_state.dart';
import 'mcu_vpot_ring_state.dart';

enum McuLampState { off, flashing, on }

sealed class McuFeedback {
  const McuFeedback();
}

final class McuFaderFeedback extends McuFeedback {
  const McuFaderFeedback(this.strip, this.value);

  final int strip;
  final int value;
}

final class McuLampFeedback extends McuFeedback {
  const McuLampFeedback(this.note, this.state);

  final int note;
  final McuLampState state;
}

final class McuTimeDigitFeedback extends McuFeedback {
  const McuTimeDigitFeedback(this.digit, this.value);

  final int digit;
  final int value;
}

final class McuVPotRingFeedback extends McuFeedback {
  const McuVPotRingFeedback(this.strip, this.rawValue);

  final int strip;
  final int rawValue;

  bool get indicatorLit => (rawValue & 0x40) != 0;
  int get mode => (rawValue >>> 4) & 0x03;
  int get position => rawValue & 0x0F;
  McuVPotRingState get ringState => McuVPotRingState.fromRaw(strip, rawValue);
}

final class McuTimecodeFeedback extends McuFeedback {
  const McuTimecodeFeedback(this.state);

  final McuTimecodeState state;
}

final class McuLcdFeedback extends McuFeedback {
  const McuLcdFeedback(this.strip, this.lcd);

  final int strip;
  final McuLcdStrip lcd;
}

final class McuMeterFeedback extends McuFeedback {
  const McuMeterFeedback(this.strip, this.code, {this.state});

  final int strip;
  final int code;
  final McuMeterState? state;
}

abstract final class McuCodec {
  static const trackCount = 8;
  static const faderMax = 0x3FFF;
  static const panAssignNote = 0x2A;
  static const pageLeftNote = 0x30;
  static const shiftNote = 0x46;
  static const _touchBase = 0x68;
  static const _vPotTurnBase = 0x10;
  static const _vPotPushBase = 0x20;
  static const _vPotRingBase = 0x30;
  static const _timeDigitBase = 0x40;
  static const _timeDigitCount = 12;

  // Cubase sends this family notification at the start of a surface refresh.
  static bool isStartupNotification(List<int> payload) =>
      payload.length == 6 &&
      payload[0] == 0 &&
      payload[1] == 0 &&
      payload[2] == 0x66 &&
      (payload[3] == 0x14 || payload[3] == 0x15) &&
      payload[4] == 0x1a &&
      payload[5] == 0;

  static const _transportNotes = {
    TransportAction.rewind: 0x5B,
    TransportAction.up: 0x60,
    TransportAction.record: 0x5F,
    TransportAction.left: 0x62,
    TransportAction.stop: 0x5D,
    TransportAction.right: 0x63,
    TransportAction.fastForward: 0x5C,
    TransportAction.down: 0x61,
    TransportAction.play: 0x5E,
    TransportAction.cycle: 0x56,
    TransportAction.bankLeft: 0x2E,
    TransportAction.bankRight: 0x2F,
    TransportAction.channelLeft: 0x30,
    TransportAction.channelRight: 0x31,
  };
  static final _lampNotes = {..._transportNotes.values, panAssignNote};

  static const headerActions = [
    TransportAction.rewind,
    TransportAction.up,
    TransportAction.record,
    TransportAction.left,
    TransportAction.stop,
    TransportAction.right,
    TransportAction.fastForward,
    TransportAction.down,
    TransportAction.play,
  ];

  static int switchNote(McuActionPayload target) => switch (target.target) {
    McuTarget.fader => _touchBase + _strip(target.strip!, allowMaster: true),
    McuTarget.vPot => _vPotPushBase + _strip(target.strip!),
    McuTarget.channelButton =>
      _buttonBase(target.button!) + _strip(target.strip!),
    McuTarget.transport => _transportNotes[target.action]!,
  };

  static MidiEvent switchEvent(
    McuActionPayload target,
    bool pressed, {
    required int timestamp,
    int group = 0,
  }) => _voice(
    pressed ? 0x90 : 0x80,
    switchNote(target),
    pressed ? 127 : 0,
    timestamp,
    group,
    isFinal: true,
  );

  static MidiEvent faderPosition(
    int strip,
    int value, {
    required int timestamp,
    int group = 0,
    bool isFinal = false,
  }) {
    RangeError.checkValueInInterval(value, 0, faderMax, 'value');
    return _voice(
      0xE0 | _strip(strip, allowMaster: true),
      value & 0x7F,
      value >>> 7,
      timestamp,
      group,
      isFinal: isFinal,
    );
  }

  static List<MidiEvent> vPotTurn(
    int strip,
    int delta, {
    required int timestamp,
    int group = 0,
  }) {
    final cc = _vPotTurnBase + _strip(strip);
    final direction = delta.sign;
    var remaining = delta.abs();
    final events = <MidiEvent>[];
    while (remaining > 0) {
      final step = remaining.clamp(1, 63);
      final value = RelativeCcEncoding.signedBit.encodeStep(direction * step);
      events.add(_voice(0xB0, cc, value, timestamp, group, isFinal: true));
      remaining -= step;
    }
    return events;
  }

  static McuFeedback? decode(MidiEvent event) {
    final midi2 = event.messageType == 4;
    if (midi2 ? event.umpWord1 == null : event.messageType != 2) return null;
    final status = event.status;
    if (status == 0xE0 && event.channel <= trackCount) {
      final value = midi2 ? event.pitchBend32! >>> 18 : event.pitchBend14!;
      return McuFaderFeedback(event.channel, value);
    }
    if ((status == 0x80 || status == 0x90) &&
        event.channel == 0 &&
        (event.data1 < 0x20 || _lampNotes.contains(event.data1))) {
      final velocity = midi2 ? event.umpWord1! >>> 25 : event.data2;
      final state = status == 0x80 || velocity == 0
          ? McuLampState.off
          : velocity == 1
          ? McuLampState.flashing
          : McuLampState.on;
      return McuLampFeedback(event.data1, state);
    }
    final digit = event.data1 - _timeDigitBase;
    if (status == 0xB0 &&
        (event.channel == 0 || event.channel == 15) &&
        digit >= 0 &&
        digit < _timeDigitCount) {
      return McuTimeDigitFeedback(
        digit,
        midi2 ? event.umpWord1! >>> 25 : event.data2,
      );
    }
    final ringStrip = event.data1 - _vPotRingBase;
    if (status == 0xB0 &&
        event.channel == 0 &&
        ringStrip >= 0 &&
        ringStrip < trackCount) {
      return McuVPotRingFeedback(
        ringStrip,
        midi2 ? event.umpWord1! >>> 25 : event.data2,
      );
    }
    if (status == 0xD0 && event.channel == 0) {
      final raw = midi2 ? event.umpWord1! >>> 25 : event.data1;
      final strip = raw >>> 4;
      if (strip < trackCount) {
        return McuMeterFeedback(strip, raw & 0x0F);
      }
    }
    return null;
  }

  static int _strip(int strip, {bool allowMaster = false}) =>
      RangeError.checkValueInInterval(
        strip,
        0,
        allowMaster ? trackCount : trackCount - 1,
        'strip',
      );

  static int _buttonBase(McuChannelButton button) => switch (button) {
    McuChannelButton.recordArm => 0x00,
    McuChannelButton.solo => 0x08,
    McuChannelButton.mute => 0x10,
    McuChannelButton.select => 0x18,
  };

  static List<MidiEvent> panAssignTap({
    required int timestamp,
    int group = 0,
  }) => [
    _voice(0x90, panAssignNote, 127, timestamp, group, isFinal: true),
    _voice(0x80, panAssignNote, 0, timestamp, group, isFinal: true),
  ];

  static List<MidiEvent> firstParameterPageChord({
    required int timestamp,
    int group = 0,
  }) => [
    _voice(0x90, shiftNote, 127, timestamp, group, isFinal: true),
    _voice(0x90, pageLeftNote, 127, timestamp, group, isFinal: true),
    _voice(0x80, pageLeftNote, 0, timestamp, group, isFinal: true),
    _voice(0x80, shiftNote, 0, timestamp, group, isFinal: true),
  ];

  static MidiEvent _voice(
    int status,
    int data1,
    int data2,
    int timestamp,
    int group, {
    required bool isFinal,
  }) {
    RangeError.checkValueInInterval(group, 0, 15, 'group');
    return MidiEvent(
      0x20000000 | (group << 24) | (status << 16) | (data1 << 8) | data2,
      timestamp,
      isFinal: isFinal,
      acceptFeedback: true,
    );
  }
}
