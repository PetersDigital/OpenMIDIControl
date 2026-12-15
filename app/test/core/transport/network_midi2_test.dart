// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:app/core/transport/network_midi2/network_midi2_codec.dart';
import 'package:app/core/transport/network_midi2/network_midi2_session.dart';
import 'package:flutter_test/flutter_test.dart';

const _client = (name: 'Client', productInstanceId: 'client-1');
const _host = (name: 'Surface', productInstanceId: 'surface-1');
const _pitch = [0x40e00000, 0x80000001];
const _nextPitch = [0x40e00000, 0x80000002];
const _release = [0x20806800];
const _codes = <String, int>{
  'invitation': NetworkMidi2Code.invitation,
  'pending': NetworkMidi2Code.pending,
  'accepted': NetworkMidi2Code.accepted,
  'ump-data': NetworkMidi2Code.ump,
  'ping-reply': NetworkMidi2Code.pong,
  'retransmit-request': NetworkMidi2Code.retransmitRequest,
  'bye': NetworkMidi2Code.bye,
  'bye-reply': NetworkMidi2Code.byeReply,
};

Uint8List _hex(String hex) {
  final digits = hex.replaceAll(' ', '');
  return Uint8List.fromList([
    for (var i = 0; i < digits.length; i += 2)
      int.parse(digits.substring(i, i + 2), radix: 16),
  ]);
}

Uint8List _words(List<int> words) {
  final data = ByteData(words.length * 4);
  for (var index = 0; index < words.length; index++) {
    data.setUint32(index * 4, words[index]);
  }
  return data.buffer.asUint8List();
}

Uint8List _datagram(int code, [int specific = 0, List<int> words = const []]) =>
    NetworkMidi2Codec.encode([
      NetworkMidi2Command(code, specific, _words(words)),
    ]);

List<int> _umpWords(NetworkMidi2Command command) => [
  for (var offset = 0; offset < command.payload.length; offset += 4)
    command.wordAt(offset),
];

class _Peer {
  _Peer(
    NetworkMidi2Role role, {
    bool requireApproval = false,
    String? expectedProductInstanceId,
  }) {
    session = NetworkMidi2Session(
      role: role,
      identity: role == NetworkMidi2Role.client ? _client : _host,
      requireApproval: requireApproval,
      expectedProductInstanceId: expectedProductInstanceId,
      sendDatagram: (data) => sent.add(Uint8List.fromList(data)),
      onUmpWords: received.add,
      onReset: () => resets++,
    );
  }

  late final NetworkMidi2Session session;
  final sent = <Uint8List>[];
  final received = <Uint32List>[];
  int resets = 0;

  NetworkMidi2Command get last => NetworkMidi2Codec.decode(sent.last).last;

  void deliverTo(_Peer other, int now) {
    for (final packet in sent) {
      expect(other.session.receive(packet, now), isTrue);
    }
    sent.clear();
  }
}

({_Peer host, _Peer client}) _connected() {
  final host = _Peer(NetworkMidi2Role.host);
  final client = _Peer(NetworkMidi2Role.client);
  client.session.start(0);
  client.deliverTo(host, 0);
  host.deliverTo(client, 0);
  return (host: host, client: client);
}

void main() {
  group('Network MIDI 2.0 codec', () {
    test('decodes and reproduces every captured Windows datagram', () {
      final fixture =
          jsonDecode(
                File(
                  '../docs/fixtures/network_midi2_gate0_windows.json',
                ).readAsStringSync(),
              )
              as Map<String, dynamic>;
      for (final entry in fixture['datagrams'] as List<dynamic>) {
        final scenario = entry as Map<String, dynamic>;
        final raw = _hex(scenario['hex'] as String);
        final commands = NetworkMidi2Codec.decode(raw);
        final expected = scenario['expected'] as List<dynamic>;
        expect(
          commands,
          hasLength(expected.length),
          reason: scenario['scenario'] as String,
        );
        for (var index = 0; index < commands.length; index++) {
          final reference = expected[index] as Map<String, dynamic>;
          final command = commands[index];
          expect(command.code, _codes[reference['type']]);
          expect(
            command.specific,
            int.parse(reference['specific'] as String, radix: 16),
          );
          expect(
            _umpWords(command),
            (reference['words'] as List<dynamic>).map(
              (value) => int.parse(value as String, radix: 16),
            ),
          );
        }
        expect(NetworkMidi2Codec.encode(commands), raw);
      }
    });

    test('identity keeps UTF-8 bytes and pads both fields to words', () {
      const identity = (name: 'Écho', productInstanceId: 'ID-7');
      final packet = NetworkMidi2Codec.encode([
        NetworkMidi2Codec.identityCommand(
          NetworkMidi2Code.invitation,
          identity,
        ),
      ]);
      expect(packet, _hex('4d494449 01030200 c3896368 6f000000 49442d37'));
      expect(NetworkMidi2Codec.decode(packet).single.identity, identity);
    });

    test(
      'rejects malformed headers, lengths, incomplete UMP and identities',
      () {
        for (final invalid in [
          '58494449 f1000000', // Magic
          '4d494449', // No command
          '4d494449 f100000000', // Alignment
          '4d494449 20010000', // Missing Ping Id
          '4d494449 20000000', // Wrong Ping length
          '4d494449 ff010000 40e00000', // Half a MIDI 2.0 message
          '4d494449 ff030000 f0000101 0000001f 00000000', // Partial Stream
          '4d494449 01020100 ff000000 4f4d4300', // Invalid UTF-8
          '4d494449 01020100 41004200 4f4d4300', // Nonzero padding
        ]) {
          expect(
            () => NetworkMidi2Codec.decode(_hex(invalid)),
            throwsFormatException,
            reason: invalid,
          );
        }
        final tooLarge = Uint8List(1404);
        expect(() => NetworkMidi2Codec.decode(tooLarge), throwsFormatException);
        expect(
          () => _datagram(NetworkMidi2Code.ump, 0, List.filled(65, 0x20b00140)),
          throwsFormatException,
        );
      },
    );
  });

  group('Network MIDI 2.0 session', () {
    test(
      'retries invitations, waits for approval and preserves peer identities',
      () {
        final client = _Peer(NetworkMidi2Role.client);
        final host = _Peer(NetworkMidi2Role.host, requireApproval: true);
        client.session.start(0);
        client.session.tick(1000);
        expect(client.sent, hasLength(2));
        client.deliverTo(host, 1000);
        expect(host.session.peer, _client);
        expect(host.session.state, NetworkMidi2State.waitingForApproval);
        expect(host.last.code, NetworkMidi2Code.pending);
        host.deliverTo(client, 1000);
        expect(client.session.peer, _host);
        client.session.tick(2000);
        expect(client.sent, isEmpty);
        host.session.decideInvitation(true, 2000);
        host.deliverTo(client, 2000);
        expect(client.session.state, NetworkMidi2State.established);
        expect(host.session.state, NetworkMidi2State.established);
      },
    );

    test('refusal closes with BYE and authentication demands are surfaced', () {
      final client = _Peer(NetworkMidi2Role.client);
      final host = _Peer(NetworkMidi2Role.host, requireApproval: true);
      client.session.start(0);
      client.deliverTo(host, 0);
      host.deliverTo(client, 0);
      host.session.decideInvitation(false, 1);
      expect(host.last.reason, 0x42);
      host.deliverTo(client, 1);
      expect(client.session.end, NetworkMidi2End.declined);
      client.deliverTo(host, 1);
      expect(host.session.state, NetworkMidi2State.closed);

      final authPeer = _Peer(NetworkMidi2Role.client);
      authPeer.session.start(0);
      authPeer.session.receive(
        _datagram(NetworkMidi2Code.authRequired, 0x0100, List.filled(6, 0)),
        1,
      );
      expect(authPeer.session.end, NetworkMidi2End.authenticationRequired);
      expect(authPeer.last.code, NetworkMidi2Code.bye);
      expect(authPeer.last.reason, 0x80);
    });

    test('a discovered identity gates Pending and Accepted replies', () {
      for (final requireApproval in [true, false]) {
        final host = _Peer(
          NetworkMidi2Role.host,
          requireApproval: requireApproval,
        );
        final client = _Peer(
          NetworkMidi2Role.client,
          expectedProductInstanceId: 'another-host',
        );
        client.session.start(0);
        client.deliverTo(host, 0);
        host.deliverTo(client, 0);
        expect(client.session.state, NetworkMidi2State.closing);
        expect(client.session.end, NetworkMidi2End.unexpectedPeer);
        expect(client.last.code, NetworkMidi2Code.bye);
        expect(client.session.peer, isNull);
      }
    });

    test('host repeats a lost Accepted reply after user approval', () {
      final client = _Peer(NetworkMidi2Role.client);
      final host = _Peer(NetworkMidi2Role.host, requireApproval: true);
      client.session.start(0);
      client.deliverTo(host, 0);
      host.deliverTo(client, 0);
      host.session.decideInvitation(true, 1);
      host.sent.clear();
      host.session.tick(1001);
      expect(host.last.code, NetworkMidi2Code.accepted);
      host.deliverTo(client, 1001);
      client.session.sendUmp(_pitch, 1002);
      client.deliverTo(host, 1002);
      host.session.tick(2001);
      expect(
        host.sent
            .expand(NetworkMidi2Codec.decode)
            .map((command) => command.code),
        isNot(contains(NetworkMidi2Code.accepted)),
      );
    });

    test('preserves exact MT 2, MT 4 and MT F words and deduplicates FEC', () {
      final pair = _connected();
      const stream = [0xf0000101, 0x1f, 0, 0];
      pair.client.session.sendUmp(_pitch, 1);
      pair.client.session.sendUmp(_nextPitch, 2);
      pair.client.session.sendUmp(stream, 3);
      pair.client.session.sendUmp(_release, 4);
      pair.client.deliverTo(pair.host, 4);
      expect(pair.host.received, [_pitch, _nextPitch, stream, _release]);
    });

    test('buffers reordering across wrap and releases in sequence order', () {
      final peer = _connected().client;
      final session = peer.session;
      final packet = _datagram(NetworkMidi2Code.ump);
      final bytes = ByteData.sublistView(packet);
      for (var sequence = 0; sequence < 0xffff; sequence++) {
        bytes.setUint16(6, sequence);
        session.receive(packet, 1);
      }
      session.receive(_datagram(NetworkMidi2Code.ump, 0, _nextPitch), 2);
      expect(peer.received, isEmpty);
      session.receive(_datagram(NetworkMidi2Code.ump, 0xffff, _pitch), 3);
      session.receive(_datagram(NetworkMidi2Code.ump, 0, _nextPitch), 4);
      expect(peer.received, [_pitch, _nextPitch]);
    });

    test(
      'asks for a missing command and does not hold fresh outgoing data',
      () {
        final pair = _connected();
        for (var i = 0; i < 4; i++) {
          pair.client.session.sendUmp([0x20b04a00 + i], 1);
        }
        // The fourth datagram repeats sequences 1 and 2 but cannot recover 0.
        pair.host.session.receive(pair.client.sent.last, 2);
        pair.client.sent.clear();
        pair.host.session.tick(11);
        expect(pair.host.sent, isEmpty);
        pair.host.session.tick(12);
        expect(pair.host.last.code, NetworkMidi2Code.retransmitRequest);
        expect(pair.host.last.specific, 0);
        pair.host.session.sendUmp(_release, 12);
        expect(pair.host.last.code, NetworkMidi2Code.ump);
        pair.host.deliverTo(pair.client, 12);
        pair.client.deliverTo(pair.host, 12);
        expect(pair.host.received, [
          [0x20b04a00],
          [0x20b04a01],
          [0x20b04a02],
          [0x20b04a03],
        ]);
        expect(pair.client.received, [_release]);
      },
    );

    test('evicted sequence returns error and peers complete a reset', () {
      final pair = _connected();
      for (var i = 0; i < 516; i++) {
        pair.client.session.sendUmp(_pitch, 1);
      }
      // Keep within the receive window while asking for evicted sequence zero.
      pair.host.session.receive(pair.client.sent[3], 2);
      pair.client.sent.clear();
      pair.host.session.tick(12);
      pair.host.deliverTo(pair.client, 12);
      expect(pair.client.last.code, NetworkMidi2Code.retransmitError);
      expect(pair.client.last.wordAt(0), 4 << 16);
      pair.client.deliverTo(pair.host, 12);
      expect(pair.host.session.state, NetworkMidi2State.resetting);
      expect(pair.host.session.sendUmp(_release, 12), isFalse);
      pair.host.deliverTo(pair.client, 12);
      pair.client.deliverTo(pair.host, 12);
      expect(pair.host.resets, 1);
      expect(pair.client.resets, 1);
      pair.client.session.sendUmp(_nextPitch, 13);
      expect(pair.client.last.specific, 0);
      pair.client.deliverTo(pair.host, 13);
      expect(pair.host.received, [_nextPitch]);
    });

    test(
      'bounds replay datagrams and retains consecutive historical sequences',
      () {
        final peer = _connected().client;
        for (var batch = 0; batch < 518; batch++) {
          for (var index = 0; index < 32; index++) {
            final address =
                0x40e00000 | ((index >> 4) << 24) | ((index & 0xf) << 16);
            peer.session.sendUmp(
              [address, batch],
              batch * 16,
              continuous: true,
            );
          }
          peer.session.tick((batch + 1) * 16);
        }
        // Request the full retained window of 64-word commands.
        peer.sent.clear();
        peer.session.receive(
          _datagram(NetworkMidi2Code.retransmitRequest, 6, [0]),
          8288,
        );
        expect(peer.sent, hasLength(1));
        peer.session.sendUmp(_release, 8289);
        expect(peer.last.specific, 518);
        expect(_umpWords(peer.last), _release);
        final releaseDatagram = peer.sent.removeAt(1);
        expect(releaseDatagram.length, lessThanOrEqualTo(1400));
        peer.session.receive(
          _datagram(NetworkMidi2Code.retransmitRequest, 7, [510 << 16]),
          8290,
        );
        for (var time = 8291; time < 8500; time++) {
          peer.session.tick(time);
        }
        final commands = peer.sent.expand(NetworkMidi2Codec.decode).toList();
        expect(peer.sent.every((packet) => packet.length <= 1400), isTrue);
        expect(
          commands.map((command) => command.specific),
          containsAll(List.generate(512, (index) => 6 + index)),
        );
        expect(
          commands
              .where((c) => c.specific <= 517)
              .every((command) => command.payload.length == 256),
          isTrue,
        );
      },
    );

    test(
      'flushes latest continuous values before Note Off or zero velocity',
      () {
        final pair = _connected();
        const cc74 = [0x40b04a00, 0x80000002];
        const zeroVelocityTouch = [0x40907000, 0];
        pair.client.session.sendUmp(_pitch, 1, continuous: true);
        pair.client.session.sendUmp(cc74, 2, continuous: true);
        pair.client.session.sendUmp(_nextPitch, 3, continuous: true);
        expect(pair.client.sent, isEmpty);
        pair.client.session.sendUmp(zeroVelocityTouch, 4, continuous: true);
        expect(pair.client.sent, hasLength(2));
        pair.client.deliverTo(pair.host, 4);
        expect(pair.host.received, [
          [..._nextPitch, ...cc74],
          zeroVelocityTouch,
        ]);
        pair.client.session.sendUmp(_pitch, 5, continuous: true);
        pair.client.session.sendUmp(_release, 6, continuous: true);
        pair.client.deliverTo(pair.host, 6);
        expect(pair.host.received.skip(2), [_pitch, _release]);
      },
    );

    test('continuous window flushes at 16 ms and final values bypass it', () {
      final peer = _connected().client;
      peer.session.sendUmp(_pitch, 0, continuous: true);
      peer.session.sendUmp(_nextPitch, 15, continuous: true);
      peer.session.tick(15);
      expect(peer.sent, isEmpty);
      peer.session.tick(16);
      expect(_umpWords(peer.last), _nextPitch);
      expect(peer.session.mergedMoves, 1);
      peer.session.sendUmp(_pitch, 17, continuous: true, isFinal: true);
      expect(peer.session.mergedMoves, 1);
      expect(_umpWords(peer.last), _pitch);
      peer.session.tick(217);
      expect(peer.last.code, NetworkMidi2Code.ump);
      expect(peer.last.payload, isEmpty);
    });

    test('matches Ping IDs, retries close and bounds silent peer lifetime', () {
      final peer = _connected().client;
      peer.session.tick(2000);
      expect(peer.last.code, NetworkMidi2Code.ping);
      peer.session.receive(
        _datagram(NetworkMidi2Code.pong, 0, [peer.last.wordAt(0)]),
        2001,
      );
      peer.session.tick(14000);
      expect(peer.session.state, NetworkMidi2State.established);
      peer.session.tick(14001);
      expect(peer.session.state, NetworkMidi2State.closing);
      expect(peer.last.code, NetworkMidi2Code.bye);
      expect(peer.last.reason, 4);
      final count = peer.sent.length;
      peer.session.tick(14251);
      expect(peer.sent, hasLength(count + 1));
      peer.session.tick(15001);
      expect(peer.session.state, NetworkMidi2State.closed);
      expect(peer.session.end, NetworkMidi2End.timeout);
    });

    test(
      'resume pings immediately and times out within one second without Pong',
      () {
        final peer = _connected().client;
        peer.session.probeReachability(20);
        expect(peer.last.code, NetworkMidi2Code.ping);
        peer.session.receive(
          _datagram(NetworkMidi2Code.pong, 0, [peer.last.wordAt(0) + 1]),
          25,
        );
        peer.session.tick(1019);
        expect(peer.session.state, NetworkMidi2State.established);
        peer.session.tick(1020);
        expect(peer.session.state, NetworkMidi2State.closing);
        expect(peer.session.end, NetworkMidi2End.timeout);

        final responding = _connected().client;
        // Even after the old idle deadline, give the resumed probe its window.
        responding.session.probeReachability(15000);
        responding.session.tick(15001);
        expect(responding.session.state, NetworkMidi2State.established);
        responding.session.receive(
          _datagram(NetworkMidi2Code.pong, 0, [responding.last.wordAt(0)]),
          15050,
        );
        responding.session.tick(16000);
        expect(responding.session.state, NetworkMidi2State.established);
      },
    );

    test('counts what arrives, what is too old and every repair', () {
      final peer = _connected().client;
      final session = peer.session;
      session.receive(_datagram(NetworkMidi2Code.ump, 0, _pitch), 1);
      // A repeat of a delivered command is normal redundancy, not too old.
      session.receive(_datagram(NetworkMidi2Code.ump, 0, _nextPitch), 2);
      expect(session.stats.droppedOld, 0);
      session.receive(_datagram(NetworkMidi2Code.ump, 3, _release), 3);
      expect(session.stats.received, 3);
      session.tick(13);
      expect(peer.last.code, NetworkMidi2Code.retransmitRequest);
      expect(session.stats.retransmitRequests, 1);
      session.tick(253);
      expect(peer.last.code, NetworkMidi2Code.reset);
      expect(session.stats.resets, 1);
      expect(peer.received, [_pitch]);
    });

    test('a peer still counting from an old session is reset at once', () {
      // Windows accepts a client that invites again from the same port, as the
      // app does after it was killed, and keeps the old session's numbers.
      final pair = _connected();
      final session = pair.client.session;
      session.receive(_datagram(NetworkMidi2Code.ump, 0x9000, _pitch), 1);
      expect(session.stats.droppedOld, 1);
      expect(pair.client.last.code, NetworkMidi2Code.reset);
      expect(session.stats.resets, 1);
      expect(pair.client.received, isEmpty);

      pair.client.deliverTo(pair.host, 2);
      pair.host.deliverTo(pair.client, 2);
      expect(session.state, NetworkMidi2State.established);
      // Packets already in flight before the reset are not a new loss of step.
      session.receive(_datagram(NetworkMidi2Code.ump, 0x9001, _pitch), 2);
      expect(session.state, NetworkMidi2State.established);
      pair.host.session.sendUmp(_release, 3);
      pair.host.deliverTo(pair.client, 3);
      expect(pair.client.received, [_release]);
    });

    test('unrecoverable gap and missing reset reply end cleanly', () {
      final peer = _connected().client;
      peer.session.receive(_datagram(NetworkMidi2Code.ump, 1, _release), 1);
      peer.session.tick(11);
      expect(peer.last.code, NetworkMidi2Code.retransmitRequest);
      peer.session.tick(251);
      expect(peer.last.code, NetworkMidi2Code.reset);
      peer.session.tick(501);
      expect(peer.last.code, NetworkMidi2Code.reset);
      peer.session.tick(2251);
      expect(peer.last.code, NetworkMidi2Code.bye);
      expect(peer.last.reason, 4);
      expect(peer.received, isEmpty);
    });

    test('rejects an entire datagram before delivering a valid prefix', () {
      final peer = _connected().client;
      final packet = _hex('4d494449 ff010000 20806800 ff010001');
      expect(peer.session.receive(packet, 1), isFalse);
      expect(peer.received, isEmpty);
      peer.session.receive(_datagram(NetworkMidi2Code.ump, 0, _release), 2);
      expect(peer.received, [_release]);
    });
  });
}
