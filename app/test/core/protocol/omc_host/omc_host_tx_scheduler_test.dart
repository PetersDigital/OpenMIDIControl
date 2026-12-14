// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

import 'package:app/core/models/midi_event.dart';
import 'package:app/core/protocol/omc_host/omc_host_cc_transport.dart';
import 'package:app/core/protocol/omc_host/omc_host_tx_scheduler.dart';
import 'package:flutter_test/flutter_test.dart';

const _control = OmcHostCcConstants.controlChannel;
const _metadata = OmcHostCcConstants.metadataChannel;

List<List<MidiEvent>> _message(int channel, int startMarker, int frameCount) {
  final encoded = OmcHostCcFraming.encodeEnvelopeFrames(
    List<int>.filled(frameCount * OmcHostCcConstants.frameDataBytes, 1),
    channel: channel,
    startMarker: startMarker,
    txTag3: 0,
  );
  return [
    for (final frame in encoded.frames)
      [for (final word in frame) MidiEvent(word, 0, isFinal: true)],
  ];
}

int _marker(List<MidiEvent> frame) => frame.last.data2;

MidiEvent _note(int channel, int note, bool on) => MidiEvent(
  0x20000000 |
      ((on ? 0x90 : 0x80) << 16) |
      (channel << 16) |
      (note << 8) |
      (on ? 127 : 0),
  0,
);

void main() {
  group('OmcHostFrameTxGate', () {
    testWidgets('sends the next frame only after the previous one is ACKed', (
      tester,
    ) async {
      final sent = <int>[];
      final drained = <int>[];
      final gate = OmcHostFrameTxGate(
        send: (frame) => sent.add(_marker(frame)),
        onLaneDrained: drained.add,
      );
      addTearDown(gate.clear);
      _message(_control, 5, 3).forEach(gate.enqueue);

      expect(sent, [5]);
      gate.acknowledge(_control, 99); // Unrelated marker.
      expect(sent, [5]);
      gate.acknowledge(_control, 5);
      expect(sent, [5, 6]);
      gate.acknowledge(_control, 5); // Duplicate ACK.
      expect(sent, [5, 6]);
      gate.acknowledge(_control, 6);
      gate.acknowledge(_control, 7);
      expect(sent, [5, 6, 7]);
      expect(gate.hasPending, isFalse);
      expect(drained, [_control]);
    });

    testWidgets('a lost ACK costs one timeout and never stalls the lane', (
      tester,
    ) async {
      final sent = <int>[];
      final gate = OmcHostFrameTxGate(
        send: (frame) => sent.add(_marker(frame)),
      );
      addTearDown(gate.clear);
      _message(_control, 5, 3).forEach(gate.enqueue);

      await tester.pump(const Duration(milliseconds: 119));
      expect(sent, [5]);
      await tester.pump(const Duration(milliseconds: 1));
      expect(sent, [5, 6]);
      gate.acknowledge(_control, 5); // Late ACK must not release frame 7.
      expect(sent, [5, 6]);
      await tester.pump(const Duration(milliseconds: 240));
      expect(sent, [5, 6, 7]);
      expect(gate.hasPending, isFalse);
    });

    testWidgets('lanes wait independently', (tester) async {
      final sent = <(int, int)>[];
      final gate = OmcHostFrameTxGate(
        send: (frame) => sent.add((frame.first.channel, _marker(frame))),
      );
      addTearDown(gate.clear);
      _message(_control, 1, 2).forEach(gate.enqueue);
      _message(_metadata, 1, 2).forEach(gate.enqueue);
      expect(sent, [(_control, 1), (_metadata, 1)]);
      gate.acknowledge(_metadata, 1);
      expect(sent.last, (_metadata, 2));
      expect(sent, hasLength(3));
    });

    testWidgets('NACK drops the rest of one message and counts once', (
      tester,
    ) async {
      final sent = <int>[];
      final gate = OmcHostFrameTxGate(
        send: (frame) => sent.add(_marker(frame)),
      );
      addTearDown(gate.clear);
      _message(_control, 1, 4).forEach(gate.enqueue);
      _message(_control, 5, 1).forEach(gate.enqueue);
      gate.acknowledge(_control, 1);

      expect(gate.reject(_control, 2), isTrue);
      expect(sent, [1, 2, 5], reason: 'frames 3 and 4 belong to the NACK');
      expect(gate.reject(_control, 2), isFalse);
      expect(gate.reject(_control, 1), isFalse);
      expect(gate.reject(_control, 90), isFalse);
    });

    test('classifies only framed Ch 15/16 CC 102..115 as gated', () {
      MidiEvent cc(int channel, int controller) =>
          MidiEvent(OmcHostCcFraming.buildCcUmp(channel, controller, 1), 0);
      expect(OmcHostFrameTxGate.isFramedCc(cc(_control, 102)), isTrue);
      expect(OmcHostFrameTxGate.isFramedCc(cc(_metadata, 115)), isTrue);
      for (final raw in [
        cc(_control, OmcHostCcConstants.frameAckCc),
        cc(_metadata, OmcHostCcConstants.frameNackCc),
        cc(0, OmcHostCcConstants.panMsbCc),
        cc(OmcHostCcConstants.eqChannel, 1),
        cc(OmcHostCcConstants.meterChannel, 1),
        _note(0, 2, true),
        MidiEvent(OmcHostCcFraming.buildPitchBendUmp(0, 8192), 0),
      ]) {
        expect(OmcHostFrameTxGate.isFramedCc(raw), isFalse);
      }
    });
  });

  group('OmcHostEdgeSpacer', () {
    testWidgets('spaces edges per address and keeps every edge in order', (
      tester,
    ) async {
      final sent = <(int, int)>[];
      final spacer = OmcHostEdgeSpacer(
        send: (event) => sent.add((event.data1, event.data2)),
      );
      addTearDown(spacer.clear);
      spacer
        ..submit(_note(9, 7, true))
        ..submit(_note(9, 7, false))
        ..submit(_note(9, 7, true))
        ..submit(_note(9, 7, false))
        ..submit(_note(9, 6, true));

      expect(sent, [(7, 127), (6, 127)], reason: 'other notes are not held');
      await tester.pump(const Duration(milliseconds: 44));
      expect(sent, hasLength(2));
      await tester.pump(const Duration(milliseconds: 1));
      expect(sent.last, (7, 0));
      await tester.pump(const Duration(milliseconds: 45));
      expect(sent.last, (7, 127));
      await tester.pump(const Duration(milliseconds: 45));
      expect(sent.last, (7, 0));
      expect(sent, hasLength(5));
      await tester.pump(const Duration(milliseconds: 45));
    });

    testWidgets('teardown releases pressed addresses without waiting', (
      tester,
    ) async {
      final sent = <int>[];
      final spacer = OmcHostEdgeSpacer(send: (event) => sent.add(event.data2));
      spacer
        ..submit(_note(9, 5, true))
        ..submit(_note(9, 5, false))
        ..releaseAll();
      expect(sent, [127, 0]);
      await tester.pump(const Duration(milliseconds: 200));
      expect(sent, [127, 0]);
    });
  });
}
