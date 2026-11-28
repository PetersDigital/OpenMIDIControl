// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

import 'dart:typed_data';

import 'package:app/core/models/sysex7_frame.dart';
import 'package:app/core/protocol/midi_ci/midi_ci_codec.dart';
import 'package:app/core/protocol/midi_ci/midi_ci_discovery_session.dart';
import 'package:flutter_test/flutter_test.dart';

const localIdentity = (
  manufacturer: 0x7c0000,
  family: 1,
  model: 2,
  revision: 3,
);
const peerIdentity = (
  manufacturer: 0x410000,
  family: 127,
  model: 128,
  revision: 2,
);

SysEx7Frame wrap(Uint8List payload, {int generation = 5, int group = 0}) =>
    SysEx7Frame.fromPlatform({
      'type': 'sysex7',
      'generation': generation,
      'group': group,
      'sequence': 1,
      'timestampNs': 0,
      'payload': payload,
    })!;

MidiCiDiscoverySession makeSession() {
  var muid = 0x812341;
  return MidiCiDiscoverySession(
    generation: 5,
    group: 0,
    identity: localIdentity,
    nextMuid: () => muid++,
  );
}

Uint8List peer(int muid, {int? to, int path = 0}) => MidiCiCodec.announcement(
  source: muid,
  identity: peerIdentity,
  receiveSize: 1024,
  replyTo: to,
  outputPath: path,
);

void main() {
  test('v2 discovery and reply use seven-bit little-endian fields', () {
    final bytes = MidiCiCodec.announcement(
      source: 0x02040608,
      identity: peerIdentity,
      receiveSize: 512,
      replyTo: 0x81,
      outputPath: 23,
    );
    expect(bytes, [
      0x7e,
      0x7f,
      0x0d,
      0x71,
      2,
      8,
      12,
      16,
      16,
      1,
      1,
      0,
      0,
      0x41,
      0,
      0,
      127,
      0,
      0,
      1,
      2,
      0,
      0,
      0,
      0,
      0,
      4,
      0,
      0,
      23,
      0x7f,
    ]);
    final result = MidiCiCodec.decode(bytes)! as MidiCiAnnouncement;
    expect(result.identity, peerIdentity);
    expect(result.source, 0x02040608);
    expect(result.destination, 0x81);
    expect(result.receiveSize, 512);
    expect(result.categories, 0);
    expect(result.outputPath, 23);
    expect(result.functionBlock, 0x7f);
  });

  test('handles v1 and compatible appended fields, rejects malformed data', () {
    final bytes = peer(6);
    final legacy = Uint8List.fromList(bytes.take(29).toList())..[4] = 1;
    expect(
      (MidiCiCodec.decode(legacy)! as MidiCiAnnouncement).outputPath,
      isNull,
    );
    final future = Uint8List.fromList([...bytes, 0x23])..[4] = 3;
    expect(MidiCiCodec.decode(future), isA<MidiCiAnnouncement>());
    expect(MidiCiCodec.decode(Uint8List.fromList([...bytes, 0])), isNull);
    expect(MidiCiCodec.decode(bytes.sublist(0, 29)), isNull);
    expect(MidiCiCodec.decode(Uint8List.fromList(bytes)..[4] = 0x10), isNull);
    expect(MidiCiCodec.decode(Uint8List.fromList(bytes)..[13] = 0x80), isNull);
    expect(MidiCiCodec.decode(peer(0x0fffff00)), isNull);
    expect(MidiCiCodec.decode(peer(6, to: MidiCiCodec.broadcast)), isNull);
  });

  test(
    'identity is disabled by default and reserved IDs cannot leak into builds',
    () {
      expect(midiCiBuildIdentity(), isNull);
      expect(midiCiBuildIdentity(assignedId: '41')?.manufacturer, 0x410000);
      expect(midiCiBuildIdentity(assignedId: '002021')?.manufacturer, 0x002021);
      expect(midiCiBuildIdentity(noncommercial: true)?.manufacturer, 0x7c0000);
      expect(
        midiCiBuildIdentity(noncommercial: true, commercial: true),
        isNull,
      );
      expect(
        midiCiBuildIdentity(noncommercial: true, assignedId: '41'),
        isNull,
      );
      for (final id in ['7C', '7D', '7E', '7F', '00', '000000', '008021']) {
        expect(midiCiBuildIdentity(assignedId: id), isNull, reason: id);
      }
    },
  );

  test('replies to broadcast and echoes the output path on the same route', () {
    final session = makeSession();
    final request = peer(17, path: 0x25);
    expect(session.receive(wrap(request, generation: 4), 1), isEmpty);
    expect(session.receive(wrap(request, group: 1), 1), isEmpty);
    final reply =
        MidiCiCodec.decode(session.receive(wrap(request), 1).single)
            as MidiCiAnnouncement;
    expect(reply.isReply, isTrue);
    expect(reply.destination, 17);
    expect(reply.outputPath, 0x25);
    expect(reply.receiveSize, 512);
  });

  test(
    'discovers two peers and ignores duplicates, wrong paths and late replies',
    () {
      final session = makeSession();
      final own = MidiCiCodec.decode(session.discover(20))!.source;
      session.receive(wrap(peer(17, to: own)), 30);
      session.receive(wrap(peer(18, to: own, path: 1)), 30);
      session.receive(wrap(peer(18, to: own + 1)), 30);
      session.receive(wrap(peer(17, to: own)), 40);
      session.receive(wrap(peer(18, to: own)), 3000019);
      session.receive(wrap(peer(19, to: own)), 3000020);
      expect(session.peers.map((p) => p.source), [17, 18]);
      session.receive(wrap(MidiCiCodec.invalidate(18, 17)), 3000021);
      expect(session.peers.single.source, 18);
    },
  );

  test(
    'invalidates conflicting peer MUIDs and rediscovery stays on the route',
    () {
      final session = makeSession();
      final own = MidiCiCodec.decode(session.discover(20))!.source;
      session.receive(wrap(peer(17, to: own)), 30);
      final second = MidiCiCodec.announcement(
        source: 17,
        identity: localIdentity,
        receiveSize: 128,
        replyTo: own,
      );
      final tx = session
          .receive(wrap(second), 40)
          .map(MidiCiCodec.decode)
          .toList();
      expect((tx.first! as MidiCiInvalidate).target, 17);
      expect((tx.last! as MidiCiAnnouncement).isReply, isFalse);
      expect(tx.last!.source, own);
      expect(session.peers, isEmpty);
    },
  );

  test(
    'ignores a reflected inquiry and replaces a collided or invalidated local MUID',
    () {
      final session = makeSession();
      final own = session.discover(20);
      final original = MidiCiCodec.decode(own)!.source;
      expect(session.receive(wrap(own), 30), isEmpty);
      final tx = session
          .receive(wrap(peer(original)), 40)
          .map(MidiCiCodec.decode)
          .toList();
      expect((tx.first! as MidiCiInvalidate).target, original);
      final replacement = tx.last!.source;
      expect(replacement, isNot(original));
      final invalidation = MidiCiCodec.invalidate(18, replacement);
      final rediscovery = MidiCiCodec.decode(
        session.receive(wrap(invalidation), 50).single,
      )!;
      expect(rediscovery.source, isNot(replacement));
      expect(rediscovery.destination, MidiCiCodec.broadcast);
    },
  );
}
