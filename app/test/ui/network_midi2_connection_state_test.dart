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
  final expectedProducts = <String?>[];
  final statuses = StreamController<NetworkMidi2PortStatus?>.broadcast();
  int closes = 0;
  int probes = 0;
  int suspends = 0;

  @override
  Future<int?> openNetworkMidi(
    NetworkMidi2PortConfig config, {
    String? expectedProductInstanceId,
  }) async {
    opened.add(config);
    expectedProducts.add(expectedProductInstanceId);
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
  void suspendNetworkMidi() => suspends++;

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
  late Completer<void> listening;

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

  Future<void> restart() async {
    connection.dispose();
    await Future<void>.delayed(Duration.zero);
    await (await SharedPreferences.getInstance()).reload();
    listening = Completer<void>();
    connection = NetworkMidi2ConnectionController(service);
    await listening.future;
    await initialLan();
  }

  void advertise({
    required String key,
    required String product,
    String address = '192.0.2.20',
    int port = 55040,
  }) {
    platform.success({
      'type': 'peer',
      'key': key,
      'name': 'Studio',
      'productInstanceId': product,
      'addresses': [address],
      'port': port,
    });
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    calls = [];
    observed = StreamController<MethodCall>.broadcast();
    listening = Completer<void>();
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
    'reconnects from the local port it used last, also after a restart',
    () async {
      // Windows names the DAW's port after the phone's address and port, so a
      // new port leaves Cubase holding a port that no longer exists.
      await initialLan();
      await connection.connectManual('studio.local', 55040);
      expect(service.opened.single.bindPort, 0);

      final rebound = see((state) => state.localPort == 55042);
      lan(2, '192.0.2.11');
      await rebound;
      expect(service.opened.last.bindPort, 55041);

      await restart();
      await see((state) => state.localPort == 55043);
      expect(service.opened.last.bindPort, 55042);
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
      advertise(key: 'studio', product: 'peer-id');
      await connection.connectPeer((await listed).peers.single);
      expect(service.opened.single.remoteHost, '192.0.2.20');
      expect(connection.state.connectedPeerKey, isNull);
      final connected = see((state) => state.connectedPeerKey == 'studio');
      service.statuses.add((
        generation: 1,
        state: NetworkMidi2State.established,
        peer: (name: 'Studio', productInstanceId: 'peer-id'),
        end: null,
      ));
      await connection.connectPeer((await connected).peers.single);
      expect(service.opened, hasLength(1));
      final lost = see((state) => state.peers.isEmpty);
      platform.success({'type': 'peerLost', 'key': 'studio'});
      await lost;
      expect(connection.state.localPort, 55041);
      expect(service.closes, 0);

      final reconnected = see((state) => state.localPort == 55042);
      advertise(
        key: 'studio-renamed',
        product: 'peer-id',
        address: '192.0.2.21',
        port: 55042,
      );
      await reconnected;
      expect(service.opened.last.remoteHost, '192.0.2.21');
      expect(service.opened.last.remotePort, 55042);
    },
  );

  for (final hosting in [false, true]) {
    test(
      'keeps an established ${hosting ? 'host' : 'client'} over screen lock',
      () async {
        await initialLan();
        if (hosting) {
          await connection.host();
        } else {
          await connection.connectManual('192.0.2.20', 55040);
        }
        final connected = see(
          (state) => state.phase == NetworkMidi2ConnectionPhase.connected,
        );
        service.statuses.add((
          generation: 1,
          state: NetworkMidi2State.established,
          peer: (name: 'Studio', productInstanceId: 'peer-id'),
          end: null,
        ));
        await connected;

        platform.success({'type': 'lifecycle', 'state': 'inactive'});
        platform.success({'type': 'lifecycle', 'state': 'screenOff'});
        await Future<void>.delayed(Duration.zero);
        expect(service.probes, 1);
        expect(service.closes, 0);
        expect(connection.state.localPort, 55041);
        expect(connection.state.phase, NetworkMidi2ConnectionPhase.connected);

        platform.success({'type': 'lifecycle', 'state': 'foreground'});
        await Future<void>.delayed(Duration.zero);
        expect(service.probes, 2);
        expect(service.opened, hasLength(1));
      },
    );
  }

  Future<void> connectClient() async {
    await initialLan();
    await connection.connectManual('192.0.2.20', 55040);
    final connected = see(
      (state) => state.phase == NetworkMidi2ConnectionPhase.connected,
    );
    service.statuses.add((
      generation: 1,
      state: NetworkMidi2State.established,
      peer: (name: 'Studio', productInstanceId: 'peer-id'),
      end: null,
    ));
    await connected;
  }

  group('staying connected in the background', () {
    test('lasts 15 minutes unless the user picks another limit', () async {
      final told = nextCall('setBackgroundKeepAlive');
      await restart();
      expect((await told).arguments, {'minutes': 15});
      expect(connection.state.backgroundKeepAliveMinutes, 15);

      final changed = nextCall('setBackgroundKeepAlive');
      await connection.setBackgroundKeepAlive(30);
      expect((await changed).arguments, {'minutes': 30});
      await restart();
      expect(connection.state.backgroundKeepAliveMinutes, 30);
    });

    test(
      'keeps the socket working while the phone holds the session',
      () async {
        await connectClient();
        calls.clear();
        platform.success({'type': 'lifecycle', 'state': 'inactive'});
        platform.success({'type': 'lifecycle', 'state': 'backgroundRetained'});
        await Future<void>.delayed(const Duration(milliseconds: 10));
        service.statuses.add((
          generation: 1,
          state: NetworkMidi2State.established,
          peer: (name: 'Studio', productInstanceId: 'peer-id'),
          end: null,
        ));
        await Future<void>.delayed(const Duration(milliseconds: 10));
        expect(service.suspends, 0);
        expect(service.closes, 0);
        expect(
          calls.where((call) => call.method == 'setSessionActive'),
          isEmpty,
          reason: 'the phone keeps its network service while away',
        );

        platform.success({'type': 'lifecycle', 'state': 'foreground'});
        await Future<void>.delayed(Duration.zero);
        expect(service.probes, 1);
        expect(service.opened, hasLength(1));
      },
    );

    test('keeps a hosted session while away', () async {
      await initialLan();
      await connection.host();
      final connected = see(
        (state) => state.phase == NetworkMidi2ConnectionPhase.connected,
      );
      final established = (
        generation: 1,
        state: NetworkMidi2State.established,
        peer: (name: 'Studio', productInstanceId: 'peer-id'),
        end: null,
      );
      service.statuses.add(established);
      await connected;
      platform.success({'type': 'lifecycle', 'state': 'backgroundRetained'});
      await Future<void>.delayed(const Duration(milliseconds: 10));
      service.statuses.add(established);
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(service.closes, 0);
      expect(connection.state.localPort, 55041);
    });

    test('lets go like before once the limit runs out', () async {
      await connectClient();
      platform.success({'type': 'lifecycle', 'state': 'backgroundRetained'});
      final unlocked = nextCall(
        'setSessionActive',
        (call) => call.arguments['active'] == false,
      );
      platform.success({'type': 'lifecycle', 'state': 'background'});
      await unlocked;
      expect(service.suspends, 1);
      expect(service.closes, 0);
    });

    test('Off pauses the socket as soon as the app is left', () async {
      await connectClient();
      await connection.setBackgroundKeepAlive(0);
      platform.success({'type': 'lifecycle', 'state': 'inactive'});
      await Future<void>.delayed(Duration.zero);
      expect(service.suspends, 1);
    });
  });

  test('retains a live client on the same LAN while the app is away', () async {
    await initialLan();
    await connection.connectManual('192.0.2.20', 55040);
    final connected = see(
      (state) => state.phase == NetworkMidi2ConnectionPhase.connected,
    );
    service.statuses.add((
      generation: 1,
      state: NetworkMidi2State.established,
      peer: (name: 'Studio', productInstanceId: 'peer-id'),
      end: null,
    ));
    await connected;
    final unlocked = nextCall(
      'setSessionActive',
      (call) => call.arguments['active'] == false,
    );
    platform.success({'type': 'lifecycle', 'state': 'background'});
    await unlocked;
    expect(service.closes, 0);
    expect(service.suspends, 1);

    final relocked = nextCall(
      'setSessionActive',
      (call) => call.arguments['active'] == true,
    );
    platform.success({'type': 'lifecycle', 'state': 'foreground'});
    await relocked;
    expect(service.probes, 1);
    expect(service.opened, hasLength(1));
    expect(connection.state.localPort, 55041);

    platform.success({'type': 'lifecycle', 'state': 'background'});
    await Future<void>.delayed(Duration.zero);
    final unbound = see((state) => state.localPort == null);
    service.statuses.add((
      generation: 1,
      state: NetworkMidi2State.closed,
      peer: null,
      end: NetworkMidi2End.timeout,
    ));
    await unbound;
    expect(service.closes, 1);
    expect(service.opened, hasLength(1));

    final reconnected = see((state) => state.localPort == 55042);
    platform.success({'type': 'lifecycle', 'state': 'foreground'});
    await reconnected;
  });

  test(
    'rediscovers the remembered host on startup and after LAN loss',
    () async {
      await initialLan();
      final listed = see((state) => state.peers.isNotEmpty);
      advertise(key: 'studio', product: 'peer-id');
      await connection.connectPeer((await listed).peers.single);
      expect(service.expectedProducts.single, 'peer-id');

      await restart();
      expect(connection.state.rememberedHost, 'Studio');
      expect(connection.state.requested, isTrue);
      final impostor = see((state) => state.peers.isNotEmpty);
      advertise(key: 'studio', product: 'different-id');
      await impostor;
      expect(service.opened, hasLength(1));

      final rebound = see((state) => state.localPort == 55042);
      advertise(
        key: 'studio-renamed',
        product: 'peer-id',
        address: '192.0.2.21',
        port: 55042,
      );
      await rebound;
      expect(service.opened.last.remoteHost, '192.0.2.21');
      expect(service.opened.last.remotePort, 55042);

      final offline = see(
        (state) => state.phase == NetworkMidi2ConnectionPhase.offline,
      );
      platform.success({'type': 'lan', 'lan': null});
      await offline;
      final browsing = nextCall('startDiscovery');
      lan(2, '192.0.2.11');
      await browsing;
      expect(service.opened, hasLength(2));
      final recovered = see((state) => state.localPort == 55043);
      advertise(key: 'studio', product: 'peer-id', address: '192.0.2.23');
      await recovered;
      expect(service.opened.last.bindAddress, '192.0.2.11');
      expect(service.opened.last.remoteHost, '192.0.2.23');
    },
  );

  test(
    'Disconnect persists a pause and Resume restores a manual host',
    () async {
      await initialLan();
      await connection.connectManual('studio.local', 55040);
      await connection.stop();
      await restart();
      expect(connection.state.rememberedHost, 'studio.local');
      expect(connection.state.requested, isFalse);
      expect(service.opened, hasLength(1));

      await connection.resumeHost();
      expect(service.opened.last.remoteHost, '192.0.2.20');
      await restart();
      await see((state) => state.localPort == 55043);
      expect(service.opened.last.remotePort, 55040);
      expect(connection.state.requested, isTrue);
    },
  );
}
