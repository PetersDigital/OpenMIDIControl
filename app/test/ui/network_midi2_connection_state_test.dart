// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

import 'dart:async';

import 'package:app/core/transport/network_midi2/network_midi2_port.dart';
import 'package:app/core/transport/network_midi2/network_midi2_session.dart';
import 'package:app/ui/midi_service.dart';
import 'package:app/ui/network_midi2_connection_state.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

final class _BenchMidiService extends MidiService {
  _BenchMidiService() : super(useBackgroundWorker: false);

  final opened = <NetworkMidi2PortConfig>[];
  final statuses = StreamController<NetworkMidi2PortStatus?>.broadcast();
  int closes = 0;
  int probes = 0;

  @override
  Future<int?> openNetworkMidi(NetworkMidi2PortConfig config) async {
    opened.add(config);
    return 55040 + opened.length;
  }

  @override
  Future<void> closeNetworkMidi() async {
    closes++;
    statuses.add(null);
  }

  @override
  Stream<NetworkMidi2PortStatus?> watchNetworkMidiRoute() => statuses.stream;

  @override
  void probeNetworkMidi() => probes++;

  @override
  void dispose() {
    unawaited(statuses.close());
    super.dispose();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const prefix = 'com.petersdigital.openmidicontrol/network_midi2';
  const channel = MethodChannel(prefix);
  const events = EventChannel('${prefix}_events');
  const midi = MethodChannel('com.petersdigital.openmidicontrol/midi');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  late MockStreamHandlerEventSink platform;
  late _BenchMidiService service;
  late NetworkMidi2ConnectionController connection;
  late List<MethodCall> calls;
  late StreamController<MethodCall> observed;

  Future<MethodCall> nextCall(
    String name, [
    bool Function(MethodCall)? where,
  ]) => observed.stream
      .firstWhere((call) => call.method == name && (where?.call(call) ?? true))
      .timeout(const Duration(seconds: 3));

  void lan(int id, String address) => platform.success({
    'type': 'lan',
    'lan': {'id': id, 'address': address, 'wifi': true},
  });

  Future<NetworkMidi2ConnectionState> see(
    bool Function(NetworkMidi2ConnectionState) where,
  ) => connection.watch().firstWhere(where).timeout(const Duration(seconds: 3));

  Future<void> initialLan() async {
    final ready = see((state) => state.lan?.id == 1);
    lan(1, '192.0.2.10');
    await ready;
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    calls = [];
    observed = StreamController<MethodCall>.broadcast();
    final listening = Completer<void>();
    messenger.setMockStreamHandler(
      events,
      MockStreamHandler.inline(
        onListen: (_, sink) {
          platform = sink;
          if (!listening.isCompleted) listening.complete();
        },
      ),
    );
    messenger.setMockMethodCallHandler(midi, (_) async => null);
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      observed.add(call);
      if (call.method == 'resolveHost') return '192.0.2.20';
      return null;
    });
    service = _BenchMidiService();
    connection = NetworkMidi2ConnectionController(service);
    await listening.future;
  });

  tearDown(() async {
    connection.dispose();
    await Future<void>.delayed(Duration.zero);
    service.dispose();
    await observed.close();
    messenger.setMockStreamHandler(events, null);
    messenger.setMockMethodCallHandler(channel, null);
    messenger.setMockMethodCallHandler(midi, null);
  });

  test(
    'manual fallback resolves on the selected LAN and rebinds after an address change',
    () async {
      await initialLan();
      await connection.connectManual('studio.local', 55040);
      expect(service.opened.single.bindAddress, '192.0.2.10');
      expect(service.opened.single.remoteHost, '192.0.2.20');
      expect(
        calls.singleWhere((call) => call.method == 'resolveHost').arguments,
        {'networkId': 1, 'host': 'studio.local'},
      );

      final lock = nextCall(
        'setSessionActive',
        (call) => call.arguments['active'] == true,
      );
      service.statuses.add((
        generation: 1,
        state: NetworkMidi2State.established,
        peer: null,
        end: null,
      ));
      expect((await lock).arguments, {'networkId': 1, 'active': true});
      final rebound = see((state) => state.localPort == 55042);
      lan(2, '192.0.2.11');
      await rebound;
      expect(service.closes, 1);
      expect(service.opened.last.bindAddress, '192.0.2.11');
      expect(
        calls
            .where((call) => call.method == 'resolveHost')
            .last
            .arguments['networkId'],
        2,
      );
      expect(service.opened.first.identity, service.opened.last.identity);
    },
  );

  test(
    'hosts on the bound socket, probes on resume, and re-advertises after background',
    () async {
      await initialLan();
      final initialAdvertisement = nextCall('advertise');
      await connection.host();
      final first = (await initialAdvertisement).arguments as Map;
      expect(first['port'], 55041);
      expect(first['name'], service.opened.single.identity.name);
      expect(
        first['productInstanceId'],
        service.opened.single.identity.productInstanceId,
      );

      platform.success({'type': 'lifecycle', 'state': 'inactive'});
      platform.success({'type': 'lifecycle', 'state': 'foreground'});
      await Future<void>.delayed(Duration.zero);
      expect(service.probes, 1);
      final suspended = see((state) => state.localPort == null);
      platform.success({'type': 'lifecycle', 'state': 'background'});
      await suspended;
      expect(service.closes, 1);
      expect(connection.state.requested, isTrue);

      final resumed = nextCall('advertise');
      platform.success({'type': 'lifecycle', 'state': 'foreground'});
      final second = (await resumed).arguments as Map;
      expect(second['port'], 55042);
      expect(second['instance'], first['instance']);
      expect(second['request'], isNot(first['request']));
      platform.success({
        'type': 'advertisement',
        'request': first['request'],
        'instance': 'stale',
      });
      platform.success({
        'type': 'advertisement',
        'request': second['request'],
        'instance': 'current',
      });
      await see((state) => state.advertisedInstance == 'current');
    },
  );

  test(
    'discovers IPv4 peers and keeps a live binding when an announcement disappears',
    () async {
      await initialLan();
      final browse = nextCall('startDiscovery');
      connection.setBrowsing(true);
      expect((await browse).arguments, {'networkId': 1});
      final listed = see((state) => state.peers.isNotEmpty);
      platform.success({
        'type': 'peer',
        'key': 'studio',
        'name': 'Studio',
        'productInstanceId': 'peer-id',
        'addresses': ['192.0.2.20'],
        'port': 55040,
      });
      await connection.connectPeer((await listed).peers.single);
      expect(service.opened.single.remoteHost, '192.0.2.20');
      final lost = see((state) => state.peers.isEmpty);
      platform.success({'type': 'peerLost', 'key': 'studio'});
      await lost;
      expect(connection.state.localPort, 55041);
      expect(service.closes, 0);

      final reconnected = see((state) => state.localPort == 55042);
      platform.success({
        'type': 'peer',
        'key': 'studio-renamed',
        'name': 'Studio',
        'productInstanceId': 'peer-id',
        'addresses': ['192.0.2.21'],
        'port': 55042,
      });
      await reconnected;
      expect(service.opened.last.remoteHost, '192.0.2.21');
      expect(service.opened.last.remotePort, 55042);
    },
  );
}
