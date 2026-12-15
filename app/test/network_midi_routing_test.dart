// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:app/core/models/action_payload.dart';
import 'package:app/core/models/midi_route_bindings.dart';
import 'package:app/core/models/ump_stream_frame.dart';
import 'package:app/core/protocol/midi_ci/midi_ci_discovery_session.dart';
import 'package:app/core/protocol/mcu/mcu_codec.dart';
import 'package:app/core/protocol/ump/ump_endpoint_responder.dart';
import 'package:app/core/protocol/ump/ump_endpoint_session.dart';
import 'package:app/core/transport/network_midi2/network_midi2_port.dart';
import 'package:app/core/transport/network_midi2/network_midi2_session.dart';
import 'package:app/ui/midi_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const _surface = (name: 'OMC Surface', productInstanceId: 'omc-surface-test');
const _peer = (name: 'DAW Peer', productInstanceId: 'daw-peer-test');
const _timeout = Duration(seconds: 5);

NetworkMidi2PortConfig _config({
  int? connectPort,
  int group = 0,
  int bindPort = 0,
}) => (
  identity: connectPort == null ? _surface : _peer,
  group: group,
  bindAddress: '127.0.0.1',
  bindPort: bindPort,
  remoteHost: connectPort == null ? null : '127.0.0.1',
  remotePort: connectPort,
);

class _Client {
  _Client(this.port) {
    subscription = port.events.listen((event) {
      switch (event) {
        case NetworkMidi2PortChanged(:final status):
          if (status.state == NetworkMidi2State.established &&
              !connected.isCompleted) {
            connected.complete(status.generation);
          }
        case NetworkMidi2PortBatch(:final data):
          final batch = data.materialize().asInt64List();
          for (
            var offset = 0;
            offset < batch.length;
            offset += NetworkMidi2Batch.stride
          ) {
            final words = [
              for (
                var index = 0;
                index < NetworkMidi2Batch.length(batch, offset);
                index++
              )
                NetworkMidi2Batch.word(batch, offset, index),
            ];
            received.add(words);
            packets.add(words);
          }
        case NetworkMidi2PortFailed(:final message):
          if (!connected.isCompleted) {
            connected.completeError(StateError(message));
          }
      }
    });
  }

  final NetworkMidi2Port port;
  final connected = Completer<int>();
  final packets = StreamController<List<int>>.broadcast();
  final received = <List<int>>[];
  late final StreamSubscription<NetworkMidi2PortEvent> subscription;

  Future<void> send(List<int> words) async {
    final generation = await connected.future.timeout(_timeout);
    final batch = Int64List(NetworkMidi2Batch.stride);
    NetworkMidi2Batch.write(batch, 0, words, 0);
    port.send(generation, batch);
  }

  Future<void> close() async {
    await port.close();
    await subscription.cancel();
    if (!packets.isClosed) await packets.close();
  }

  Future<List<int>> expectPacket(int firstWord) => packets.stream
      .firstWhere((words) => words.first == firstWord)
      .timeout(_timeout);
}

Future<_Client> _connect(MidiService service, int port) async {
  final pending = service
      .watchNetworkMidiRoute()
      .firstWhere(
        (status) => status?.state == NetworkMidi2State.waitingForApproval,
      )
      .timeout(_timeout);
  final client = _Client(
    await NetworkMidi2Port.open(_config(connectPort: port)),
  );
  addTearDown(client.close);
  await pending;
  final established = service
      .watchNetworkMidiRoute()
      .firstWhere((status) => status?.state == NetworkMidi2State.established)
      .timeout(_timeout);
  service.decideNetworkMidiInvitation(true);
  await client.connected.future.timeout(_timeout);
  await established;
  return client;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const nativeChannel = MethodChannel('com.petersdigital.openmidicontrol/midi');
  const eventsChannel = EventChannel(
    'com.petersdigital.openmidicontrol/midi_events',
  );
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  late MockStreamHandlerEventSink native;
  late List<Int64List> usbWrites;
  late MidiService service;

  setUp(() {
    usbWrites = [];
    messenger.setMockMethodCallHandler(nativeChannel, (call) async {
      switch (call.method) {
        case 'connectToDevice':
          return true;
        case 'getMcuRouteGeneration':
          return 42;
        case 'sendMidiCCBatch':
        case 'sendMcuBatch':
          usbWrites.add(
            Int64List.fromList(call.arguments['events'] as Int64List),
          );
      }
      return null;
    });
    messenger.setMockStreamHandler(
      eventsChannel,
      MockStreamHandler.inline(onListen: (_, sink) => native = sink),
    );
    service = MidiService(useBackgroundWorker: false);
  });

  tearDown(() async {
    await service.closeNetworkMidi();
    service.dispose();
    messenger.setMockMethodCallHandler(nativeChannel, null);
    messenger.setMockStreamHandler(eventsChannel, null);
  });

  test(
    'client reconnects on the same socket after the host sends BYE',
    () async {
      final localPort = (await service.openNetworkMidi(_config()))!;
      final client = await NetworkMidi2Port.open(
        _config(connectPort: localPort),
        expectedProductInstanceId: _surface.productInstanceId,
      );
      final events = StreamIterator(client.events);
      addTearDown(() async {
        await events.cancel();
        await client.close();
      });

      Future<NetworkMidi2PortStatus> waitFor(NetworkMidi2State wanted) async {
        while (await events.moveNext().timeout(_timeout)) {
          if (events.current case NetworkMidi2PortChanged(
            :final status,
          ) when status.state == wanted) {
            return status;
          }
        }
        throw StateError('The client exited while waiting for $wanted');
      }

      Future<void> approve() async {
        await service
            .watchNetworkMidiRoute()
            .firstWhere(
              (status) => status?.state == NetworkMidi2State.waitingForApproval,
            )
            .timeout(_timeout);
        service.decideNetworkMidiInvitation(true);
      }

      await approve();
      final first = await waitFor(NetworkMidi2State.established);
      await service.closeNetworkMidi();
      expect(
        (await waitFor(NetworkMidi2State.closed)).end,
        NetworkMidi2End.peerClose,
      );

      await service.openNetworkMidi(_config(bindPort: localPort));
      await approve();
      final second = await waitFor(NetworkMidi2State.established);
      expect(second.generation, greaterThan(first.generation));
      expect(second.peer, first.peer);
    },
  );

  test('a local port in use gives way to a free one', () async {
    final taken = await RawDatagramSocket.bind(
      '127.0.0.1',
      0,
      reuseAddress: false,
    );
    addTearDown(taken.close);

    final localPort = await service.openNetworkMidi(
      _config(bindPort: taken.port),
    );

    expect(localPort, isNotNull);
    expect(localPort, isNot(taken.port));
  });

  test(
    'network and USB isolate overlapping input and output MIDI addresses',
    () async {
      await service.setSurfaceProtocolBindings((
        wired: SurfaceProtocol.mackieControl,
        network: SurfaceProtocol.mackieControl,
      ));
      await service.setRouteBindings((
        generic: GenericMidiRoute.wired,
        surface: McuSurfaceRoute.network,
      ));
      final localPort = (await service.openNetworkMidi(_config()))!;
      final peer = await _connect(service, localPort);
      expect(service.hasMcuRoute, isTrue);

      final usbState = service.uiStateUpdates
          .firstWhere(
            (state) => (state['ccs'] as Map<String, int>?)?['1:74'] == 19,
          )
          .timeout(_timeout);
      native.success(Int64List.fromList([-2, 42, 1, 0x20b14a13, 0, 1000]));
      await usbState;
      final feedback = service.mcuFeedback.first.timeout(_timeout);
      await peer.send([
        0x20b14a7f,
      ]); // Unconsumed on the MCU-only network route.
      await peer.send([0x41e00000, 0xffffffff]); // Wrong UMP group.
      await peer.send([0x40e00000, 0x80000001]);
      await feedback;
      expect(service.mcuFaderValue(0), 8192);
      expect((service.currentState['ccs'] as Map)['1:74'], 19);
      expect(service.currentState['controllers'], isNot(contains('bend:0')));

      final lcd = service.mcuFeedback
          .firstWhere((event) => event is McuLcdFeedback)
          .timeout(_timeout);
      await peer.send([0x30160000, 0x66141200]);
      await peer.send([0x30344b69, 0x636b0000]);
      await lcd;
      expect(service.mcuLcdStrip(0)?.topText, 'Kick');

      final touchOn = peer.expectPacket(0x2090687f);
      final touchOff = peer.expectPacket(0x20806800);
      const fader = McuActionPayload.fader(0);
      final owner = Object();
      expect(service.beginMcuGesture(fader, owner), isTrue);
      service.sendCC(74, 37, channel: 1, isFinal: true);
      service.endMcuGesture(fader, owner);
      await touchOn;
      await touchOff;
      expect(usbWrites.expand((batch) => batch), contains(0x20b14a25));
      expect(usbWrites.expand((batch) => batch), isNot(contains(0x2090687f)));
      expect(
        peer.received.expand((words) => words),
        isNot(contains(0x20b14a25)),
      );

      await service.disconnectDevice();
      expect(service.hasMcuRoute, isTrue);
      await service.closeNetworkMidi();
      expect(service.hasMcuRoute, isFalse);
    },
  );

  test(
    'new network generation restores held touches and rejects old owners',
    () async {
      await service.setSurfaceProtocolBindings((
        wired: SurfaceProtocol.mackieControl,
        network: SurfaceProtocol.mackieControl,
      ));
      await service.setRouteBindings((
        generic: GenericMidiRoute.wired,
        surface: McuSurfaceRoute.network,
      ));
      final localPort = (await service.openNetworkMidi(_config()))!;
      final first = await _connect(service, localPort);
      final touchOn = first.expectPacket(0x2090687f);
      const fader = McuActionPayload.fader(0);
      final owner = Object();
      expect(service.beginMcuGesture(fader, owner), isTrue);
      await touchOn;
      final disconnected = service
          .watchNetworkMidiRoute()
          .firstWhere((status) => status?.state == NetworkMidi2State.closed)
          .timeout(_timeout);
      await first.close();
      await disconnected;
      expect(service.hasMcuRoute, isFalse);
      expect(service.hasHeldMcuFader, isFalse);

      final pending = service
          .watchNetworkMidiRoute()
          .firstWhere(
            (status) => status?.state == NetworkMidi2State.waitingForApproval,
          )
          .timeout(_timeout);
      final second = _Client(
        await NetworkMidi2Port.open(_config(connectPort: localPort)),
      );
      addTearDown(second.close);
      await pending;
      final recovery = second.expectPacket(0x20806800);
      final established = service
          .watchNetworkMidiRoute()
          .firstWhere(
            (status) => status?.state == NetworkMidi2State.established,
          )
          .timeout(_timeout);
      service.decideNetworkMidiInvitation(true);
      await recovery;
      await established;
      expect(service.hasMcuRoute, isTrue);
      service.endMcuGesture(fader, owner);
      expect(service.hasHeldMcuFader, isFalse);
    },
  );

  for (final (protocol, isOwnPacket) in [
    // FRAME_BEGIN on the control channel: the app repeats it until answered.
    (
      SurfaceProtocol.openHostProtocol,
      (int word) => word & 0x00FFFF00 == 0x00BE7200,
    ),
    // Any note, sent by the bank button below.
    (
      SurfaceProtocol.mackieControl,
      (int word) => word & 0x00F00000 == 0x00900000,
    ),
  ]) {
    for (final (event, trigger) in [
      ('connecting', (MidiService s) async => s.connectToDevice('usb')),
      ('disconnecting', (MidiService s) async => s.disconnectDevice()),
    ]) {
      test('$event USB leaves the ${protocol.name} network surface '
          'connected', () async {
        await service.setSurfaceProtocolBindings((
          wired: protocol,
          network: protocol,
        ));
        await service.setRouteBindings((
          generic: GenericMidiRoute.wired,
          surface: McuSurfaceRoute.network,
        ));
        final port = (await service.openNetworkMidi(_config()))!;
        final client = await _connect(service, port);

        await trigger(service);
        await Future<void>.delayed(const Duration(milliseconds: 300));
        final next = client.packets.stream
            .firstWhere((words) => isOwnPacket(words.first))
            .timeout(const Duration(seconds: 3));
        service.navigateMcuBank(TransportAction.bankRight);
        expect(await next, isNotEmpty);
      });
    }
  }

  test('network counters are read on request', () async {
    expect(await service.readNetworkStats(), isNull);
    final port = (await service.openNetworkMidi(_config()))!;
    await _connect(service, port);
    final stats = await service.readNetworkStats();
    expect(stats?.droppedOld, 0);
    expect(stats?.mergedMoves, 0);
  });

  test('header release stays on its original Generic route', () async {
    const note = NotePayload(channel: 0, note: 94);
    final release = service.beginGenericHeaderTransport(note)!;
    await service.setRouteBindings((
      generic: GenericMidiRoute.network,
      surface: McuSurfaceRoute.disabled,
    ));
    release();
    expect(
      usbWrites.expand((batch) => batch),
      containsAllInOrder([0x20905e7f, 0x20805e00]),
    );
  });

  test(
    'worker responds to Stream Endpoint and Function Block Discovery',
    () async {
      final localPort = (await service.openNetworkMidi(_config()))!;
      final client = await _connect(service, localPort);
      final endpoint = client.expectPacket(0xf0010101);
      final name = client.packets.stream
          .firstWhere((words) => words.first >>> 16 == 0xf003)
          .timeout(_timeout);
      await client.send([0xf0000101, 0x1f, 0, 0]);
      expect(await endpoint, [0xf0010101, 0x81000300, 0, 0]);
      expect((await name).first & 0xffff, 0x4f4d);
      final block = client.expectPacket(0xf0118003);
      await client.send([0xf010ff03, 0, 0, 0]);
      expect(await block, [0xf0118003, 0x00010000, 0, 0]);
    },
  );

  test('app endpoint uses the guarded build identity and declares no JR', () {
    UmpEndpointResponder responder({required bool commercial}) =>
        UmpEndpointResponder(
          name: _surface.name,
          productInstanceId: _surface.productInstanceId,
          group: 2,
          identity: midiCiBuildIdentity(
            noncommercial: true,
            commercial: commercial,
          ),
        );
    final development = responder(commercial: false);
    final replies = development.receive(UmpEndpointSession.discovery);
    expect(replies.firstWhere((packet) => packet.status == 2).word1, 0x7c0000);
    expect(
      responder(commercial: true)
          .receive(UmpEndpointSession.discovery)
          .any((packet) => packet.status == 2),
      isFalse,
    );
    expect(
      development
          .receive(const UmpStreamPacket(0xf0050103, 0, 0, 0))
          .single
          .word0,
      0xf0060100,
    );
    expect(
      development.receive(UmpEndpointSession.blockDiscovery).first.word1,
      0x02010000,
    );
  });
}
