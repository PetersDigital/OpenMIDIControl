// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

import '../../models/midi_event.dart';
import '../../router/nodes/sink_node.dart';
import 'omc_host_cc_transport.dart';
import 'omc_host_message.dart';

sealed class OmcHostRouterFeedback {
  const OmcHostRouterFeedback();
}

final class OmcHostMeterFeedback extends OmcHostRouterFeedback {
  const OmcHostMeterFeedback({required this.strip, required this.level7});

  final int strip;
  final int level7;
}

final class OmcHostClipFeedback extends OmcHostRouterFeedback {
  const OmcHostClipFeedback({required this.strip, required this.clipped});

  final int strip;
  final bool clipped;
}

final class OmcHostFaderFeedback extends OmcHostRouterFeedback {
  const OmcHostFaderFeedback({required this.strip, required this.value14});

  final int strip;
  final int value14;
}

final class OmcHostPanFeedback extends OmcHostRouterFeedback {
  const OmcHostPanFeedback({required this.strip, required this.value14});

  final int strip;
  final int value14;
}

final class OmcHostStripButtonFeedback extends OmcHostRouterFeedback {
  const OmcHostStripButtonFeedback({
    required this.strip,
    required this.note,
    required this.lit,
  });

  final int strip;
  final int note;
  final bool lit;
}

final class OmcHostTransportLedFeedback extends OmcHostRouterFeedback {
  const OmcHostTransportLedFeedback({required this.note, required this.lit});

  final int note;
  final bool lit;
}

/// Live Quick Control, EQ, or Send value.
final class OmcHostParameterFeedback extends OmcHostRouterFeedback {
  const OmcHostParameterFeedback({
    required this.domain,
    required this.slot,
    required this.paramIndex,
    required this.value14,
  });

  final OmcHostDomain domain;
  final int slot;
  final int paramIndex;
  final int value14;
}

/// Checks whether a `(channel, status, data1)` address is reserved when OMC-HP
/// shares a single physical endpoint with Generic MIDI.
bool isReservedOmcHostAddress({
  required int channel,
  required int status,
  required int data1,
}) {
  if (channel == OmcHostCcConstants.controlChannel ||
      channel == OmcHostCcConstants.metadataChannel) {
    return status == 0xB0 &&
        data1 >= OmcHostCcConstants.reservedCcMin &&
        data1 <= OmcHostCcConstants.reservedCcMax;
  }
  if (channel == OmcHostCcConstants.meterChannel && status == 0xB0) {
    return data1 >= 1 && data1 <= 18;
  }
  if (channel >= 0 && channel <= OmcHostCcConstants.masterChannel) {
    if (status == 0xE0 || status == 0x90 || status == 0x80) return true;
    if (status == 0xB0 &&
        (data1 == OmcHostCcConstants.panMsbCc ||
            data1 == OmcHostCcConstants.panLsbCc)) {
      return true;
    }
  }
  if (channel == OmcHostCcConstants.transportChannel &&
      (status == 0x90 || status == 0x80)) {
    return true;
  }
  if (channel >= OmcHostCcConstants.quickControlChannel &&
      channel <= OmcHostCcConstants.sendChannel &&
      status == 0xB0) {
    return true;
  }
  return false;
}

/// `MidiRouter` sink node isolating OMC-HP traffic for one port & UMP group.
final class OmcHostProtocolNode extends SinkNode {
  OmcHostProtocolNode({
    required this.sourceId,
    required this.group,
    required this.onLaneEvent,
    required this.onFeedback,
    required this.onGenericEvents,
  }) : _controlReceiver = OmcHostCcLaneReceiver(
         channel: OmcHostCcConstants.controlChannel,
         group: group,
       ),
       _metadataReceiver = OmcHostCcLaneReceiver(
         channel: OmcHostCcConstants.metadataChannel,
         group: group,
       );

  final String sourceId;
  final int group;
  final void Function(OmcHostLaneEvent) onLaneEvent;
  final void Function(OmcHostRouterFeedback) onFeedback;
  final void Function(List<MidiEvent>) onGenericEvents;

  final OmcHostCcLaneReceiver _controlReceiver;
  final OmcHostCcLaneReceiver _metadataReceiver;
  final OmcHostHighResCcPairTracker _pairTracker =
      OmcHostHighResCcPairTracker();

  void reset() {
    _controlReceiver.reset();
    _metadataReceiver.reset();
    _pairTracker.reset();
  }

  @override
  void execute(List<MidiEvent> events) {
    List<MidiEvent>? genericEvents;
    for (final event in events) {
      if (event.sourceId != sourceId || event.group != group) {
        (genericEvents ??= <MidiEvent>[]).add(event);
        continue;
      }
      if (!_consumeEvent(event)) {
        (genericEvents ??= <MidiEvent>[]).add(event);
      }
    }
    if (genericEvents != null) {
      onGenericEvents(genericEvents);
    }
  }

  bool _consumeEvent(MidiEvent event) {
    final ch = event.channel;
    final st = event.status;
    final d1 = event.data1;
    final d2 = _ccValue7(event);

    if (st == 0xB0 &&
        (ch == OmcHostCcConstants.controlChannel ||
            ch == OmcHostCcConstants.metadataChannel) &&
        d1 >= OmcHostCcConstants.reservedCcMin &&
        d1 <= OmcHostCcConstants.reservedCcMax) {
      final receiver = ch == OmcHostCcConstants.controlChannel
          ? _controlReceiver
          : _metadataReceiver;
      final laneEvent = receiver.handleCc(d1, d2);
      if (laneEvent != null) onLaneEvent(laneEvent);
      return true;
    }

    if (st == 0xB0 && ch == OmcHostCcConstants.meterChannel) {
      if (d1 >= 1 && d1 <= 9) {
        onFeedback(OmcHostMeterFeedback(strip: d1 - 1, level7: d2));
        return true;
      }
      if (d1 >= 10 && d1 <= 18) {
        onFeedback(OmcHostClipFeedback(strip: d1 - 10, clipped: d2 >= 64));
        return true;
      }
    }

    if (st == 0xB0) {
      final target = OmcHostCcConstants.extendedTarget(
        ch,
        d1 % OmcHostCcConstants.extendedLsbOffset,
      );
      if (target != null && d1 < OmcHostCcConstants.extendedLsbOffset * 2) {
        final value14 = _pairTracker.consume(
          channel: ch,
          cc: d1,
          value7: d2,
          nowMs: event.timestamp,
        );
        if (value14 != null) {
          onFeedback(
            OmcHostParameterFeedback(
              domain: target.domain,
              slot: target.slot,
              paramIndex: target.paramIndex,
              value14: value14,
            ),
          );
        }
        return true;
      }
    }

    if (ch >= 0 && ch <= OmcHostCcConstants.masterChannel) {
      if (st == 0xE0) {
        final value14 =
            event.pitchBend14 ??
            ((event.pitchBend32 != null) ? (event.pitchBend32! >>> 18) : null);
        if (value14 != null) {
          onFeedback(OmcHostFaderFeedback(strip: ch, value14: value14));
          return true;
        }
      }
      if (st == 0xB0 &&
          (d1 == OmcHostCcConstants.panMsbCc ||
              d1 == OmcHostCcConstants.panLsbCc)) {
        final pan14 = _pairTracker.consume(
          channel: ch,
          cc: d1,
          value7: d2,
          nowMs: event.timestamp,
        );
        if (pan14 != null) {
          onFeedback(OmcHostPanFeedback(strip: ch, value14: pan14));
        }
        return true;
      }
      if ((st == 0x90 || st == 0x80) && d1 >= 0 && d1 <= 10) {
        onFeedback(
          OmcHostStripButtonFeedback(
            strip: ch,
            note: d1,
            lit: _isNoteLit(event),
          ),
        );
        return true;
      }
    }

    if (ch == OmcHostCcConstants.transportChannel &&
        (st == 0x90 || st == 0x80) &&
        d1 >= 0 &&
        d1 <= 13) {
      onFeedback(OmcHostTransportLedFeedback(note: d1, lit: _isNoteLit(event)));
      return true;
    }

    return false;
  }

  /// MIDI 2.0 notes carry velocity in the second word, not in `data2`.
  static bool _isNoteLit(MidiEvent event) =>
      event.status == 0x90 && (event.noteVelocity16 ?? event.data2) > 0;

  static int _ccValue7(MidiEvent event) {
    final word1 = event.ccValue32;
    return word1 == null ? event.data2 : (word1 >>> 25) & 0x7F;
  }
}
