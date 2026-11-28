// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial
import 'dart:convert';
import 'dart:typed_data';

import 'package:app/core/models/ump_stream_frame.dart';
import 'package:app/core/protocol/ump/ump_endpoint_session.dart';
import 'package:flutter_test/flutter_test.dart';

UmpStreamFrame frame(UmpStreamPacket packet, {int generation = 7}) =>
    UmpStreamFrame(
      generation: generation,
      sequence: 1,
      timestampNs: 1,
      packet: packet,
    );

UmpStreamPacket text(int status, int format, List<int> bytes, {int? block}) {
  final packet = Uint8List(16);
  packet[0] = 0xf0 | (format << 2);
  packet[1] = status;
  if (block != null) packet[2] = block;
  packet.setAll(block == null ? 2 : 3, bytes);
  final data = ByteData.sublistView(packet);
  return UmpStreamPacket(
    data.getUint32(0),
    data.getUint32(4),
    data.getUint32(8),
    data.getUint32(12),
  );
}

void main() {
  const info = UmpStreamPacket(0xf0010101, 0x82000300, 0, 0);

  test(
    'requests all metadata and discovers the declared static blocks once',
    () {
      final session = UmpEndpointSession(7);
      expect(UmpEndpointSession.discovery.word0, 0xf0000101);
      expect(UmpEndpointSession.discovery.word1, 0x1f);
      expect(UmpEndpointSession.blockDiscovery.word0, 0xf010ff03);
      expect(session.receive(frame(info, generation: 6)), isFalse);
      expect(session.info, isNull);
      expect(session.receive(frame(info)), isTrue);
      expect(session.info?.blockCount, 2);
      expect(session.info?.staticBlocks, isTrue);
      expect(session.info?.supportsMidi1, isTrue);
      expect(session.info?.supportsMidi2, isTrue);
      expect(session.receive(frame(info)), isFalse);

      session.receive(
        frame(const UmpStreamPacket(0xf0118003, 0x02030200, 0, 0)),
      );
      session.receive(
        frame(const UmpStreamPacket(0xf0118107, 0x0f020000, 0, 0)),
      );
      session.receive(
        frame(const UmpStreamPacket(0xf0118203, 0x01010200, 0, 0)),
      );
      expect(session.blocks.keys, [0]);
      expect(session.blocks[0]?.firstGroup, 2);
      expect(session.blocks[0]?.groupCount, 3);
      expect(
        session.blocks[0]?.direction,
        UmpFunctionBlockDirection.bidirectional,
      );
      session.receive(
        frame(const UmpStreamPacket(0xf0118001, 0x00010200, 0, 0)),
      );
      expect(session.blocks[0]?.firstGroup, 2);
    },
  );

  test('assembles interleaved UTF-8 names and reads device identity', () {
    final session = UmpEndpointSession(7)..receive(frame(info));
    final endpoint = utf8.encode('1234567890123é endpoint');
    final block = utf8.encode('Control block A');
    session.receive(frame(text(0x03, 1, endpoint.take(14).toList())));
    session.receive(frame(text(0x12, 1, block.take(13).toList(), block: 0)));
    session.receive(frame(text(0x12, 0, utf8.encode('Keys'), block: 1)));
    session.receive(frame(text(0x03, 3, endpoint.skip(14).toList())));
    session.receive(frame(text(0x12, 3, block.skip(13).toList(), block: 0)));
    session.receive(frame(text(0x04, 0, ascii.encode('SN-123'))));
    session.receive(
      frame(
        const UmpStreamPacket(0xf0020000, 0x007d0000, 0x01000200, 0x03040506),
      ),
    );
    expect(session.name, utf8.decode(endpoint));
    expect(session.blockNames, {0: 'Control block A', 1: 'Keys'});
    expect(session.productInstanceId, 'SN-123');
    expect(session.identity, [0x7d, 0, 0, 1, 0, 2, 0, 3, 4, 5, 6]);
  });

  test('times out, clears incomplete strings, and can accept a late reply', () {
    final session = UmpEndpointSession(7);
    session.receive(frame(text(0x03, 1, ascii.encode('A partial name'))));
    session.discoveryTimedOut();
    expect(session.status, UmpDiscoveryStatus.timedOut);
    session.receive(frame(text(0x03, 3, ascii.encode(' late'))));
    expect(session.name, isNull);
    expect(session.receive(frame(info)), isTrue);
    expect(session.status, UmpDiscoveryStatus.responding);
    session.receive(frame(text(0x03, 0, ascii.encode('Good name'))));
    session.receive(frame(text(0x03, 0, [0xc3, 0x20])));
    expect(session.name, 'Good name');
  });

  test('uses only configuration notifications and requests JR off once', () {
    final session = UmpEndpointSession(7, canConfigure: true)
      ..receive(frame(info));
    session.receive(frame(const UmpStreamPacket(0xf0050200, 0, 0, 0)));
    expect(session.configuration, isNull);
    session.receive(frame(const UmpStreamPacket(0xf0060203, 0, 0, 0)));
    expect(session.configuration?.sendsJr, isTrue);
    expect(session.requestWithoutJr(UmpMidiProtocol.midi1), isNull);
    expect(session.requestWithoutJr(UmpMidiProtocol.midi2)?.word0, 0xf0050200);
    expect(session.configuration?.sendsJr, isTrue);
    expect(session.requestWithoutJr(UmpMidiProtocol.midi2), isNull);
    session.receive(frame(const UmpStreamPacket(0xf0060200, 0, 0, 0)));
    expect(session.configuration?.protocol, UmpMidiProtocol.midi2);
    expect(session.configuration?.sendsJr, isFalse);
    expect(session.configuration?.receivesJr, isFalse);
  });

  test('leaves configuration to the owner of a platform-managed endpoint', () {
    final session = UmpEndpointSession(7)..receive(frame(info));
    session.receive(frame(const UmpStreamPacket(0xf0060203, 0, 0, 0)));
    expect(session.configuration?.protocol, UmpMidiProtocol.midi2);
    expect(session.requestWithoutJr(UmpMidiProtocol.midi2), isNull);
  });
}
