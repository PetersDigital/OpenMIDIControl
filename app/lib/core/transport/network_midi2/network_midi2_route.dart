// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

import 'dart:async';
import 'dart:typed_data';

import '../../models/midi_event.dart';
import '../../models/sysex7_frame.dart';
import '../../models/ump_stream_frame.dart';
import '../midi_port_backend.dart';
import 'network_midi2_port.dart';
import 'network_midi2_session.dart';

/// Router-facing backend. Worker instance and generation both gate input.
final class NetworkMidi2Route extends MidiPortBackend {
  NetworkMidi2Route({
    required this.onVoice,
    required this.onSysEx,
    required this.onStream,
    required this.onStatus,
  });

  final void Function(List<MidiEvent>) onVoice;
  final void Function(String, SysEx7Frame) onSysEx;
  final void Function(UmpStreamFrame) onStream;
  final void Function(NetworkMidi2PortStatus?) onStatus;
  final _statuses = StreamController<NetworkMidi2PortStatus?>.broadcast();
  final _errors = StreamController<String>.broadcast();
  final _clock = Stopwatch()..start();
  final _sysex = BytesBuilder(copy: false);
  final _singleBatch = Int64List(NetworkMidi2Batch.stride);
  NetworkMidi2Port? _port;
  NetworkMidi2PortStatus? _status;
  StreamSubscription<NetworkMidi2PortEvent>? _subscription;
  Future<void> _opening = Future.value();
  int _request = 0;
  int _sourceEpoch = 0;
  int _sequence = 0;
  bool _assemblingSysEx = false;
  bool _disposed = false;
  int group = 0;

  NetworkMidi2PortStatus? get status => _status;
  Stream<String> get errors => _errors.stream;
  bool get connected => _status?.state == NetworkMidi2State.established;
  String get sourceId => 'network:$_sourceEpoch:${_status?.generation}';
  int? get localPort => _port?.localPort;
  Stream<NetworkMidi2PortStatus?> watchStatus() => Stream.multi((listener) {
    final subscription = _statuses.stream.listen(
      listener.addSync,
      onDone: listener.closeSync,
    );
    listener.onCancel = subscription.cancel;
    listener.addSync(_status);
  });

  Future<int?> open(
    NetworkMidi2PortConfig config, {
    String? expectedProductInstanceId,
  }) {
    if (_disposed) return Future.value(null);
    final request = ++_request;
    final operation = _opening.then((_) async {
      if (_disposed || request != _request) return null;
      await _closePort();
      if (_disposed || request != _request) return null;
      final port = await NetworkMidi2Port.open(
        config,
        expectedProductInstanceId: expectedProductInstanceId,
      );
      if (_disposed || request != _request) {
        await port.close();
        return null;
      }
      group = config.group;
      _sourceEpoch++;
      _port = port;
      _subscription = port.events.listen(
        (event) => _receive(port, event),
        onDone: () {
          if (identical(_port, port)) _update(null);
        },
      );
      return port.localPort;
    });
    _opening = operation.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    return operation;
  }

  Future<void> close() {
    ++_request;
    final operation = _opening.then((_) => _closePort());
    _opening = operation;
    return operation;
  }

  Future<void> _closePort() async {
    final port = _port;
    final subscription = _subscription;
    _port = null;
    _subscription = null;
    _update(null);
    await subscription?.cancel();
    await port?.close();
  }

  void decide(bool approve) {
    final generation = _status?.generation;
    if (generation != null) _port?.decide(generation, approve: approve);
  }

  Future<NetworkMidi2Stats?> readStats() async => _port?.readStats();

  void probe() {
    final generation = _status?.generation;
    if (generation != null) _port?.probe(generation);
  }

  void suspend() {
    final generation = _status?.generation;
    if (generation != null) _port?.suspend(generation);
  }

  void _receive(NetworkMidi2Port port, NetworkMidi2PortEvent event) {
    if (_disposed || !identical(port, _port)) return;
    switch (event) {
      case NetworkMidi2PortChanged(:final status):
        _update(status);
      case NetworkMidi2PortBatch(:final generation, :final data):
        if (!connected || generation != _status?.generation) return;
        _deliver(data.materialize().asInt64List(), generation);
      case NetworkMidi2PortFailed(:final message):
        _errors.add(message);
        _update(null);
    }
  }

  void _update(NetworkMidi2PortStatus? value) {
    final previous = _status;
    if (value == previous) return;
    if (value?.generation != previous?.generation ||
        value?.state != NetworkMidi2State.established) {
      _sysex.clear();
      _assemblingSysEx = false;
      _sequence = 0;
    }
    _status = value;
    if (_disposed) return;
    onStatus(value);
    _statuses.add(value);
  }

  @override
  void executeSingle(MidiEvent event) {
    final status = _status;
    if (status?.state == NetworkMidi2State.established &&
        _writeVoice(_singleBatch, 0, event, false)) {
      _port?.send(status!.generation, _singleBatch);
    }
  }

  @override
  void execute(List<MidiEvent> events) => sendEvents(events);

  void sendEvents(List<MidiEvent> events, {bool momentary = false}) {
    final status = _status;
    if (status?.state != NetworkMidi2State.established || events.isEmpty) {
      return;
    }
    final batch = Int64List(events.length * NetworkMidi2Batch.stride);
    var offset = 0;
    for (final event in events) {
      if (_writeVoice(batch, offset, event, momentary)) {
        offset += NetworkMidi2Batch.stride;
      }
    }
    if (offset == 0) return;
    _port?.send(status!.generation, Int64List.sublistView(batch, 0, offset));
  }

  bool _writeVoice(
    Int64List batch,
    int offset,
    MidiEvent event,
    bool momentary,
  ) {
    final type = event.messageType;
    final second = type == 4 ? event.umpWord1 : null;
    if (type != 2 && (type != 4 || second == null)) return false;
    final isFramingCc =
        (event.channel == 14 || event.channel == 15) &&
        event.status == 0xb0 &&
        event.data1 >= 102 &&
        event.data1 <= 119;
    final flags =
        (event.isFinal ? NetworkMidi2Batch.finalValue : 0) |
        (momentary ? NetworkMidi2Batch.momentaryCc : 0) |
        (!isFramingCc &&
                !momentary &&
                (event.status == 0xe0 || event.status == 0xb0) &&
                !event.acceptFeedback
            ? NetworkMidi2Batch.continuous
            : 0);
    NetworkMidi2Batch.writeVoice(
      batch,
      offset,
      (event.ump & 0xf0ffffff) | (group << 24),
      second,
      flags,
    );
    return true;
  }

  void _deliver(Int64List batch, int generation) {
    final timestamp = _clock.elapsedMicroseconds * 1000;
    var voices = <MidiEvent>[];
    final source = sourceId;
    for (
      var offset = 0;
      offset < batch.length;
      offset += NetworkMidi2Batch.stride
    ) {
      final first = NetworkMidi2Batch.word(batch, offset, 0);
      final type = first >>> 28;
      if (type != 0xf && (first >>> 24 & 0xf) != group) continue;
      final second = NetworkMidi2Batch.word(batch, offset, 1);
      switch (type) {
        case 2:
        case 4:
          voices.add(
            MidiEvent(
              first,
              timestamp ~/ 1000000,
              timestampNs: timestamp,
              umpWord1: type == 4 ? second : null,
              sourceId: source,
            ),
          );
        case 3:
          if (voices.isNotEmpty) {
            onVoice(voices);
            voices = [];
          }
          _sysexPacket(first, second, generation, timestamp);
        case 0xf:
          onStream(
            UmpStreamFrame(
              generation: generation,
              sequence: ++_sequence,
              timestampNs: timestamp,
              packet: UmpStreamPacket(
                first,
                second,
                NetworkMidi2Batch.word(batch, offset, 2),
                NetworkMidi2Batch.word(batch, offset, 3),
              ),
            ),
          );
      }
    }
    if (voices.isNotEmpty) onVoice(voices);
  }

  void _sysexPacket(int first, int second, int generation, int timestamp) {
    final form = first >>> 20 & 0xf;
    final count = first >>> 16 & 0xf;
    if (form > 3 ||
        count > 6 ||
        ((form == 2 || form == 3) && !_assemblingSysEx)) {
      _sysex.clear();
      _assemblingSysEx = false;
      return;
    }
    if (form == 0 || form == 1) _sysex.clear();
    if (_sysex.length + count > SysEx7Frame.maxPayloadLength) {
      _sysex.clear();
      _assemblingSysEx = false;
      return;
    }
    final bytes = [
      first >>> 8 & 0xff,
      first & 0xff,
      second >>> 24,
      second >>> 16 & 0xff,
      second >>> 8 & 0xff,
      second & 0xff,
    ].take(count).toList(growable: false);
    if (bytes.any((byte) => byte > 0x7f)) {
      _sysex.clear();
      _assemblingSysEx = false;
      return;
    }
    _sysex.add(bytes);
    _assemblingSysEx = form == 1 || form == 2;
    if (_assemblingSysEx) return;
    final frame = SysEx7Frame.fromPlatform({
      'type': 'sysex7',
      'generation': generation,
      'sequence': ++_sequence,
      'group': group,
      'timestampNs': timestamp,
      'payload': _sysex.takeBytes(),
    });
    if (frame != null) onSysEx(sourceId, frame);
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    unawaited(close());
    unawaited(_statuses.close());
    unawaited(_errors.close());
  }
}
