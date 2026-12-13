// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

import 'dart:async';

import 'package:app/core/models/midi_route_bindings.dart';
import 'package:app/core/transport/network_midi2/network_midi2_session.dart';
import 'package:app/ui/midi_service.dart';
import 'package:flutter/foundation.dart' show debugPrintSynchronously;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

void main() => runApp(const MaterialApp(home: _Gate0Peer()));

class _Gate0Peer extends StatefulWidget {
  const _Gate0Peer();

  @override
  State<_Gate0Peer> createState() => _Gate0PeerState();
}

class _Gate0PeerState extends State<_Gate0Peer> {
  static const _host = String.fromEnvironment('GATE0_MIDI_HOST');
  static const _port = int.fromEnvironment(
    'GATE0_MIDI_PORT',
    defaultValue: 41847,
  );
  static const _bridge = MethodChannel(
    'com.petersdigital.openmidicontrol/network_midi2',
  );
  static const _bridgeEvents = EventChannel(
    'com.petersdigital.openmidicontrol/network_midi2_events',
  );
  static const _fixture = [
    0x41,
    0x6c,
    0x4e,
    0x69,
    0x7c,
    0x49,
    0x7e,
    0x4e,
    0x6e,
    0x50,
    0x40,
    0x79,
  ];

  late final MidiService _midi;
  late final StreamSubscription<dynamic> _input;
  late final StreamSubscription<dynamic> _network;
  late final StreamSubscription<dynamic> _android;
  final _log = <String>[];
  List<int>? _captureReply;
  Completer<void>? _sweepReady;
  bool _busy = false;
  int _snapshotRequest = 0;

  @override
  void initState() {
    super.initState();
    _midi = MidiService();
    _android = _bridgeEvents.receiveBroadcastStream().listen(
      (_) {},
      onError: (Object error) => _record(error.toString()),
    );
    _input = _midi.midiEventsStream.listen((events) {
      for (final event in events) {
        if (event.status != 0xb0 || event.channel != 15) continue;
        final value = event.umpWord1 == null
            ? event.data2
            : event.umpWord1! >>> 25;
        final reply = _captureReply;
        if (reply != null) {
          reply.add((event.data1 << 7) | value);
          final ready = _sweepReady;
          if (event.data1 == 118 &&
              value == 123 &&
              ready != null &&
              !ready.isCompleted) {
            ready.complete();
          }
          continue;
        }
        _record('RX CC ${event.data1} value $value');
      }
    });
    _network = _midi.watchNetworkMidiRoute().listen((status) {
      if (status != null) _record('Network ${status.state.name}');
    });
  }

  void _record(String message) {
    debugPrint('OMC_GATE0_PEER $message');
    if (!mounted) return;
    setState(() {
      _log.insert(0, message);
      if (_log.length > 50) _log.removeLast();
    });
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await action();
    } catch (error) {
      _record(error.toString());
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _connectUsb() async {
    await _midi.closeNetworkMidi();
    await _midi.setRouteBindings(defaultMidiRouteBindings);
    await _midi.setUsbMode('peripheral');
    final devices = await _midi.getAvailableDevices();
    final usb = devices.where(isPeripheralPort).firstOrNull;
    if (usb == null || !await _midi.connectToDevice(usb.id)) {
      throw StateError('Enable USB MIDI in Android and reconnect USB.');
    }
    _record('USB ready');
  }

  Future<void> _connectNetwork() async {
    if (_host.isEmpty) throw StateError('Build with GATE0_MIDI_HOST.');
    final lan = await _bridge.invokeMapMethod<String, Object?>('getLan');
    final address = lan?['address'] as String?;
    if (address == null) throw StateError('No IPv4 LAN is available.');
    await _midi.disconnectDevice();
    await _midi.setRouteBindings((
      generic: GenericMidiRoute.network,
      surface: McuSurfaceRoute.disabled,
    ));
    final localPort = await _midi.openNetworkMidi((
      identity: (name: 'OMC Gate 0 Peer', productInstanceId: 'omc-gate0-peer'),
      group: 0,
      bindAddress: address,
      bindPort: 0,
      remoteHost: _host,
      remotePort: _port,
    ));
    if (localPort == null) {
      throw StateError('Could not open the network route.');
    }
    await _midi
        .watchNetworkMidiRoute()
        .firstWhere((status) => status?.state == NetworkMidi2State.established)
        .timeout(const Duration(seconds: 8));
    _record('Network ready');
  }

  Future<void> _send(int cc, int value, {int channel = 15}) =>
      _midi.sendCC(cc, value, channel: channel, isFinal: true);

  Future<void> _sendSweep(Duration spacing) async {
    final reply = <int>[];
    final ready = Completer<void>();
    _captureReply = reply;
    _sweepReady = ready;
    try {
      await _sendSweepFixture(spacing, ready.future);
      // The longest report is roughly two seconds at four frames per idle.
      await Future<void>.delayed(const Duration(seconds: 5));
    } finally {
      _captureReply = null;
      _sweepReady = null;
      _reportCapture(
        'SWEEP_RX',
        'Sweep reply ${spacing.inMilliseconds} ms',
        reply,
      );
    }
  }

  void _reportCapture(String tag, String label, List<int> reply) {
    _record('$label: ${reply.length} CCs.');
    for (var offset = 0; offset < reply.length; offset += 128) {
      final end = (offset + 128).clamp(0, reply.length);
      debugPrintSynchronously(
        'OMC_GATE0_PEER $tag $offset ${reply.sublist(offset, end).join(',')}',
      );
    }
  }

  Future<void> _requestMixer() async {
    // Use a distinct request before each mixer capture to separate repeats.
    await _send(118, 122);
    await Future<void>.delayed(const Duration(milliseconds: 700));
    final reply = <int>[];
    _captureReply = reply;
    try {
      await _send(118, 121);
      // A maximum-size fixture can span 586 frames at four frames per idle.
      await Future<void>.delayed(const Duration(seconds: 22));
    } finally {
      _captureReply = null;
      _reportCapture('MIXER_RX', 'Mixer reply', reply);
    }
  }

  Future<void> _sendSweepFixture(Duration spacing, Future<void> ready) async {
    await _send(118, 123);
    await ready.timeout(const Duration(seconds: 3));
    for (var value = 0; value < 128; value++) {
      await _send(116, value);
      if (spacing != Duration.zero) await Future<void>.delayed(spacing);
    }
    const tail = [
      (15, 116, 0),
      (15, 116, 0),
      (15, 116, 7),
      (15, 117, 7),
      (14, 116, 7),
      (15, 116, 7),
      (15, 117, 0),
      (14, 116, 0),
      (15, 116, 0),
      (15, 117, 0),
    ];
    for (final (channel, cc, value) in tail) {
      await _send(cc, value, channel: channel);
      if (spacing != Duration.zero) await Future<void>.delayed(spacing);
    }
    await Future<void>.delayed(const Duration(milliseconds: 300));
    await _send(118, 124);
    _record('Requested sweep result at ${spacing.inMilliseconds} ms spacing.');
  }

  Future<void> _sendUnicode() async {
    // An opposite-phase frame primes the receiver's value-change callbacks.
    // Its checksum is intentionally invalid for marker 2.
    for (final marker in [2, 1]) {
      await _send(114, marker);
      await Future<void>.delayed(const Duration(milliseconds: 160));
      for (var index = 0; index < _fixture.length; index++) {
        await _send(102 + index, _fixture[index] & (marker == 1 ? 127 : 63));
      }
      await _send(115, marker);
      await Future<void>.delayed(const Duration(milliseconds: 160));
    }
    _record('Sent Unicode frame. Expected RX CC 116 value 1.');
  }

  Future<void> _requestTitles() async {
    _snapshotRequest = _snapshotRequest >= 120 ? 1 : _snapshotRequest + 1;
    await _send(118, _snapshotRequest);
    _record('Requested titles. Expected CC 114–115 frame boundaries.');
  }

  @override
  void dispose() {
    unawaited(_input.cancel());
    unawaited(_network.cancel());
    unawaited(_android.cancel());
    _midi.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Gate 0 MIDI peer')),
    body: Column(
      children: [
        Wrap(
          spacing: 12,
          children: [
            FilledButton(
              onPressed: _busy ? null : () => _run(_connectUsb),
              child: const Text('USB'),
            ),
            FilledButton(
              onPressed: _busy ? null : () => _run(_connectNetwork),
              child: const Text('Network MIDI'),
            ),
            FilledButton(
              onPressed: _busy ? null : () => _run(_sendUnicode),
              child: const Text('Send Unicode'),
            ),
            FilledButton(
              onPressed: _busy ? null : () => _run(_requestTitles),
              child: const Text('Request titles'),
            ),
            FilledButton(
              onPressed: _busy ? null : () => _run(_requestMixer),
              child: const Text('Request mixer'),
            ),
            FilledButton(
              onPressed: _busy
                  ? null
                  : () => _run(
                      () => _sendSweep(const Duration(milliseconds: 35)),
                    ),
              child: const Text('Sweep 35 ms'),
            ),
            FilledButton(
              onPressed: _busy
                  ? null
                  : () => _run(() => _sendSweep(Duration.zero)),
              child: const Text('Sweep burst'),
            ),
          ],
        ),
        Expanded(
          child: ListView.builder(
            itemCount: _log.length,
            itemBuilder: (context, index) => ListTile(title: Text(_log[index])),
          ),
        ),
      ],
    ),
  );
}
