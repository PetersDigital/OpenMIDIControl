// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import '../../models/ump_stream_frame.dart';
import '../../protocol/midi_ci/midi_ci_discovery_session.dart';
import '../../protocol/ump/ump_endpoint_responder.dart';
import '../../protocol/ump/ump_endpoint_session.dart';
import 'network_midi2_codec.dart';
import 'network_midi2_session.dart';

typedef NetworkMidi2PortConfig = ({
  NetworkMidi2Identity identity,
  int group,
  String bindAddress,

  /// The UDP port to listen on, or 0 for any. A port in use gives way to any.
  int bindPort,
  String? remoteHost,
  int? remotePort,
});

typedef NetworkMidi2PortStatus = ({
  int generation,
  NetworkMidi2State state,
  NetworkMidi2Identity? peer,
  NetworkMidi2End? end,
});

/// Three Int64 values per UMP. Two hold the words and one holds length and
/// flags. This format preserves complete channel, SysEx and Stream messages.
abstract final class NetworkMidi2Batch {
  static const stride = 3;
  static const continuous = 0x10;
  static const finalValue = 0x20;
  static const momentaryCc = 0x40;

  static void writeVoice(
    Int64List batch,
    int offset,
    int first,
    int? second,
    int flags,
  ) {
    batch[offset] = (first << 32) | (second ?? 0);
    batch[offset + 1] = 0;
    batch[offset + 2] = (second == null ? 1 : 2) | flags;
  }

  static void write(Int64List batch, int offset, List<int> words, int flags) {
    batch[offset] = (words[0] << 32) | (words.length > 1 ? words[1] : 0);
    batch[offset + 1] = words.length > 2
        ? (words[2] << 32) | (words.length > 3 ? words[3] : 0)
        : 0;
    batch[offset + 2] = words.length | flags;
  }

  static int word(Int64List batch, int offset, int index) {
    final pair = batch[offset + (index ~/ 2)];
    return index.isEven ? pair >>> 32 : pair & 0xffffffff;
  }

  static int length(Int64List batch, int offset) => batch[offset + 2] & 7;
}

sealed class NetworkMidi2PortEvent {
  const NetworkMidi2PortEvent();
}

final class NetworkMidi2PortChanged extends NetworkMidi2PortEvent {
  const NetworkMidi2PortChanged(this.status);
  final NetworkMidi2PortStatus status;
}

final class NetworkMidi2PortBatch extends NetworkMidi2PortEvent {
  const NetworkMidi2PortBatch(this.generation, this.data);
  final int generation;
  final TransferableTypedData data;
}

final class NetworkMidi2PortFailed extends NetworkMidi2PortEvent {
  const NetworkMidi2PortFailed(this.message);
  final String message;
}

/// Main-isolate handle. Only the worker opens, reads or writes the socket.
final class NetworkMidi2Port {
  NetworkMidi2Port._();

  final _receive = ReceivePort();
  final _events = StreamController<NetworkMidi2PortEvent>();
  final _ready = Completer<int>();
  late final Isolate _isolate;
  SendPort? _commands;
  Future<void>? _closeFuture;
  final _exited = Completer<void>();

  int get localPort => _localPort;
  late final int _localPort;
  Stream<NetworkMidi2PortEvent> get events => _events.stream;

  static Future<NetworkMidi2Port> open(
    NetworkMidi2PortConfig config, {
    String? expectedProductInstanceId,
  }) async {
    final port = NetworkMidi2Port._();
    // A worker can report a bind failure before Isolate.spawn returns.
    port._ready.future.ignore();
    port._receive.listen(port._handle);
    try {
      port._isolate = await Isolate.spawn(
        _runNetworkMidi2Port,
        (port._receive.sendPort, config, expectedProductInstanceId),
        onExit: port._receive.sendPort,
        debugName: 'NetworkMidi2Port',
      );
    } catch (_) {
      port._receive.close();
      unawaited(port._events.close());
      rethrow;
    }
    try {
      port._localPort = await port._ready.future.timeout(
        const Duration(seconds: 5),
      );
      return port;
    } catch (_) {
      await port.close();
      rethrow;
    }
  }

  void _handle(Object? message) {
    switch (message) {
      case (final SendPort commands, final int port):
        _commands = commands;
        if (!_ready.isCompleted) _ready.complete(port);
      case NetworkMidi2PortFailed():
        if (!_ready.isCompleted) {
          _ready.completeError(StateError(message.message));
        } else {
          _events.add(message);
        }
      case NetworkMidi2PortEvent():
        _events.add(message);
      case null:
        if (!_ready.isCompleted) {
          _ready.completeError(StateError('Network MIDI worker exited'));
        } else if (_closeFuture == null) {
          _events.add(
            const NetworkMidi2PortFailed('Network MIDI worker exited'),
          );
        }
        _commands = null;
        _receive.close();
        unawaited(_events.close());
        _exited.complete();
    }
  }

  void send(int generation, Int64List batch) {
    _commands?.send((generation, TransferableTypedData.fromList([batch])));
  }

  void decide(int generation, {required bool approve}) =>
      _commands?.send((generation, approve));

  void probe(int generation) => _commands?.send((generation, 'probe'));

  void suspend(int generation) => _commands?.send((generation, 'suspend'));

  /// Asks the worker for the counters of its current session.
  Future<NetworkMidi2Stats?> readStats() async {
    final commands = _commands;
    if (commands == null) return null;
    final reply = ReceivePort();
    commands.send(('stats', reply.sendPort));
    try {
      return await reply.first.timeout(const Duration(seconds: 1))
          as NetworkMidi2Stats?;
    } on TimeoutException {
      return null;
    } finally {
      reply.close();
    }
  }

  Future<void> close() => _closeFuture ??= _close();

  Future<void> _close() async {
    if (_exited.isCompleted) return;
    _commands?.send('close');
    try {
      await _exited.future.timeout(const Duration(milliseconds: 1500));
    } on TimeoutException {
      _isolate.kill(priority: Isolate.immediate);
      _receive.close();
      unawaited(_events.close());
    }
    _commands = null;
  }
}

/// Binds [port], or any free port when another socket already holds it.
Future<RawDatagramSocket> _bindSocket(InternetAddress address, int port) async {
  if (port == 0) return RawDatagramSocket.bind(address, 0);
  try {
    // Without address reuse, a socket still holding the port refuses the bind.
    return await RawDatagramSocket.bind(address, port, reuseAddress: false);
  } on SocketException {
    return RawDatagramSocket.bind(address, 0);
  }
}

@pragma('vm:entry-point')
Future<void> _runNetworkMidi2Port(
  (SendPort, NetworkMidi2PortConfig, String?) args,
) async {
  final (output, config, expectedProductInstanceId) = args;
  try {
    final bind = InternetAddress.tryParse(config.bindAddress);
    if (bind == null || bind.type != InternetAddressType.IPv4) {
      throw ArgumentError('Network MIDI 2.0 requires an IPv4 bind address');
    }
    RangeError.checkValueInInterval(config.group, 0, 15, 'group');
    RangeError.checkValueInInterval(config.bindPort, 0, 65535, 'bindPort');
    final host = config.remoteHost;
    final port = config.remotePort;
    if ((host == null) != (port == null)) {
      throw ArgumentError('A remote host and port must be supplied together');
    }
    InternetAddress? remote;
    if (host != null) {
      RangeError.checkValueInInterval(port!, 1, 65535, 'remotePort');
      final addresses = await InternetAddress.lookup(
        host,
        type: InternetAddressType.IPv4,
      );
      if (addresses.isEmpty) throw StateError('No IPv4 address for $host');
      remote = addresses.first;
    }
    final responder = UmpEndpointResponder(
      name: config.identity.name,
      productInstanceId: config.identity.productInstanceId,
      group: config.group,
      identity: midiCiBuildIdentity(),
    );
    final socket = await _bindSocket(bind, config.bindPort);
    _Worker(
      output,
      config,
      socket,
      responder,
      remote,
      expectedProductInstanceId,
    ).start();
  } catch (error) {
    output.send(NetworkMidi2PortFailed(error.toString()));
  }
}

final class _Worker {
  _Worker(
    this.output,
    this.config,
    this.socket,
    this.responder,
    this.clientAddress,
    this.expectedProductInstanceId,
  );

  final SendPort output;
  final NetworkMidi2PortConfig config;
  final RawDatagramSocket socket;
  final UmpEndpointResponder responder;
  final InternetAddress? clientAddress;
  final String? expectedProductInstanceId;
  final _clock = Stopwatch()..start();
  final _commands = ReceivePort();
  final _udpQueue = Queue<Uint8List>();
  final _incoming = Int64List(350 * NetworkMidi2Batch.stride);
  final _outgoingWords = List.generate(4, (index) => Uint32List(index + 1));
  final _activeGates = <int>{};
  final _recentReleases = <int>{};
  final _streamReplies = <UmpStreamPacket>[];
  NetworkMidi2Session? _session;
  UmpEndpointSession? _initiator;
  NetworkMidi2Identity? _lastPeer;
  InternetAddress? _address;
  int? _port;
  int _generation = 0;
  int _incomingLength = 0;
  int? _reconnectAt;
  int _reconnectDelayMs = 1000;
  int? _shutdownAt;
  Timer? _timer;
  NetworkMidi2PortStatus? _published;
  bool _closing = false;
  bool _finished = false;
  bool _suspended = false;
  bool _reset = false;

  void start() {
    socket.writeEventsEnabled = false;
    _commands.listen((message) => _run(() => _handleCommand(message)));
    socket.listen(
      (event) => _run(() => _onSocket(event)),
      onError: (Object error) => _fail(error),
    );
    output.send((_commands.sendPort, socket.port));
    _run(() {
      if (clientAddress != null) _begin(clientAddress!, config.remotePort!);
    });
  }

  void _begin(InternetAddress address, int port) {
    _udpQueue.clear();
    _address = address;
    _port = port;
    _generation++;
    _reset = false;
    _reconnectAt = null;
    _initiator = null;
    responder.reset();
    final session = NetworkMidi2Session(
      role: clientAddress != null
          ? NetworkMidi2Role.client
          : NetworkMidi2Role.host,
      identity: config.identity,
      expectedProductInstanceId: expectedProductInstanceId,
      sendDatagram: _sendUdp,
      onUmpWords: _onWords,
      onReset: () {
        _flushIncoming();
        _generation++;
        _reset = true;
        responder.reset();
        _initiator = null;
      },
    );
    _session = session;
    if (clientAddress != null) session.start(_clock.elapsedMilliseconds);
  }

  void _handleCommand(Object? message) {
    final session = _session;
    switch (message) {
      case 'close':
        _closing = true;
        if (session == null || _suspended) {
          _finish();
        } else {
          final now = _clock.elapsedMilliseconds;
          if (session.state == NetworkMidi2State.established) {
            _restoreGates(now);
          }
          session.close(now);
        }
      case ('stats', final SendPort reply):
        reply.send(session?.stats);
      case (final int generation, final bool approve)
          when generation == _generation &&
              session?.state == NetworkMidi2State.waitingForApproval &&
              session?.role == NetworkMidi2Role.host:
        session!.decideInvitation(approve, _clock.elapsedMilliseconds);
      case (final int generation, 'probe') when generation == _generation:
        if (_suspended) {
          _suspended = false;
          socket.readEventsEnabled = true;
          socket.writeEventsEnabled = _udpQueue.isNotEmpty;
        }
        session?.probeReachability(_clock.elapsedMilliseconds);
      case (final int generation, 'suspend')
          when generation == _generation &&
              session?.state == NetworkMidi2State.established:
        // Android can revoke UDP I/O while the app is away. Dart closes the
        // socket on a send error, so hold the descriptor without doing I/O.
        _suspended = true;
        socket.readEventsEnabled = false;
        socket.writeEventsEnabled = false;
      case (final int generation, final TransferableTypedData data)
          when generation == _generation &&
              session?.state == NetworkMidi2State.established:
        _sendBatch(session!, data.materialize().asInt64List());
    }
  }

  void _sendBatch(NetworkMidi2Session session, Int64List batch) {
    final now = _clock.elapsedMilliseconds;
    for (
      var offset = 0;
      offset < batch.length;
      offset += NetworkMidi2Batch.stride
    ) {
      final length = NetworkMidi2Batch.length(batch, offset);
      final words = _outgoingWords[length - 1];
      for (var index = 0; index < length; index++) {
        words[index] = NetworkMidi2Batch.word(batch, offset, index);
      }
      final flags = batch[offset + 2];
      session.sendUmp(
        words,
        now,
        continuous: flags & NetworkMidi2Batch.continuous != 0,
        isFinal: flags & NetworkMidi2Batch.finalValue != 0,
      );
      _trackGate(words, flags);
    }
  }

  void _trackGate(List<int> words, int flags) {
    final word = words.first;
    final type = word >>> 28;
    if (type != 2 && type != 4) return;
    final status = word >>> 20 & 0xf;
    final value = type == 2 ? word & 0x7f : words[1] >>> 16;
    final cc = status == 0xb && flags & NetworkMidi2Batch.momentaryCc != 0;
    if (!cc && status != 8 && status != 9) return;
    final key = (word & 0xff0fff00) | ((cc ? 0xb : 8) << 20);
    if (status != 8 && value != 0) {
      _activeGates.add(key);
      _recentReleases.remove(key);
    } else {
      _activeGates.remove(key);
      _recentReleases.add(key);
      if (_recentReleases.length > 64) {
        _recentReleases.remove(_recentReleases.first);
      }
    }
  }

  void _restoreGates(int now) {
    for (final word in {..._activeGates, ..._recentReleases}) {
      _session!.sendUmp(word >>> 28 == 2 ? [word] : [word, 0], now);
    }
    _activeGates.clear();
    _recentReleases.clear();
  }

  void _onSocket(RawSocketEvent event) {
    if (_suspended && event != RawSocketEvent.closed) return;
    if (event == RawSocketEvent.read) {
      // Drain a bounded batch to let pending button releases and timers run.
      for (var count = 0; count < 32; count++) {
        final datagram = socket.receive();
        if (datagram == null) break;
        if (_session == null &&
            clientAddress == null &&
            !_closing &&
            _udpQueue.isEmpty) {
          if (!_hasInvitation(datagram.data)) continue;
          _begin(datagram.address, datagram.port);
        }
        if (datagram.address != _address || datagram.port != _port) continue;
        _session?.receive(datagram.data, _clock.elapsedMilliseconds);
        _synchronize();
        if (_finished) return;
      }
    } else if (event == RawSocketEvent.write) {
      while (_udpQueue.isNotEmpty && _tryUdp(_udpQueue.first)) {
        _udpQueue.removeFirst();
      }
      socket.writeEventsEnabled = _udpQueue.isNotEmpty;
      if (_shutdownAt != null && _udpQueue.isEmpty) _finish();
    } else if (event == RawSocketEvent.closed) {
      throw StateError('Network MIDI UDP socket closed');
    }
  }

  static bool _hasInvitation(Uint8List data) {
    try {
      return NetworkMidi2Codec.decode(
        data,
      ).any((command) => command.code == NetworkMidi2Code.invitation);
    } on FormatException {
      return false;
    }
  }

  void _onWords(Uint32List words) {
    for (var offset = 0; offset < words.length;) {
      final length = NetworkMidi2Codec.umpWordCount(words[offset]);
      final packet = Uint32List.sublistView(words, offset, offset + length);
      final type = packet.first >>> 28;
      if (type == 0xf) {
        final stream = UmpStreamPacket(
          packet[0],
          packet[1],
          packet[2],
          packet[3],
        );
        _streamReplies.addAll(responder.receive(stream));
        final initiator = _initiator;
        if (initiator != null &&
            initiator.receive(
              UmpStreamFrame(
                generation: _generation,
                sequence: 1,
                timestampNs: _clock.elapsedMicroseconds * 1000,
                packet: stream,
              ),
            )) {
          _streamReplies.add(UmpEndpointSession.blockDiscovery);
        }
      }
      if (type == 0xf || (packet.first >>> 24 & 0xf) == config.group) {
        if (_incomingLength == _incoming.length) _flushIncoming();
        NetworkMidi2Batch.write(_incoming, _incomingLength, packet, 0);
        _incomingLength += NetworkMidi2Batch.stride;
      }
      offset += length;
    }
  }

  void _flushIncoming() {
    if (_incomingLength == 0) return;
    output.send(
      NetworkMidi2PortBatch(
        _generation,
        TransferableTypedData.fromList([
          Int64List.sublistView(_incoming, 0, _incomingLength),
        ]),
      ),
    );
    _incomingLength = 0;
  }

  void _synchronize() {
    final session = _session;
    if (session == null) return;
    final state = session.state;
    if (state == NetworkMidi2State.established &&
        (_published?.state != state || _reset)) {
      if (_lastPeer != null && _lastPeer != session.peer) {
        _activeGates.clear();
        _recentReleases.clear();
      }
      _restoreGates(_clock.elapsedMilliseconds);
      _lastPeer = session.peer;
      _reconnectDelayMs = 1000;
      _reset = false;
      _initiator = UmpEndpointSession(_generation);
      _streamReplies.add(UmpEndpointSession.discovery);
    }
    final status = (
      generation: _generation,
      state: state,
      peer: session.peer,
      end: session.end,
    );
    if (status != _published) {
      _published = status;
      output.send(NetworkMidi2PortChanged(status));
    }
    if (state == NetworkMidi2State.established) {
      final now = _clock.elapsedMilliseconds;
      for (final reply in _streamReplies) {
        session.sendUmp([
          reply.word0,
          reply.word1,
          reply.word2,
          reply.word3,
        ], now);
      }
    }
    _streamReplies.clear();
    if (state != NetworkMidi2State.closed) return;
    final last = _udpQueue.lastOrNull;
    _udpQueue.clear();
    if (last != null && last[4] == NetworkMidi2Code.byeReply) {
      _udpQueue.add(last);
    }
    _session = null;
    if (_closing) {
      if (_udpQueue.isEmpty) {
        _finish();
      } else {
        _shutdownAt = _clock.elapsedMilliseconds + 100;
      }
    } else if (clientAddress != null &&
        (session.end == NetworkMidi2End.timeout ||
            session.end == NetworkMidi2End.peerClose)) {
      _reconnectAt = _clock.elapsedMilliseconds + _reconnectDelayMs;
      _reconnectDelayMs = (_reconnectDelayMs * 2).clamp(1000, 8000);
    }
  }

  bool _tryUdp(Uint8List data) => socket.send(data, _address!, _port!) != 0;

  void _sendUdp(Uint8List data) {
    if (!_suspended && _udpQueue.isEmpty && _tryUdp(data)) return;
    if (_udpQueue.length >= 32) {
      throw StateError('Network MIDI UDP send queue is full');
    }
    _udpQueue.add(Uint8List.fromList(data));
    if (!_suspended) socket.writeEventsEnabled = true;
  }

  void _run(void Function() action) {
    if (_finished) return;
    try {
      action();
      if (_finished) return;
      _synchronize();
      _flushIncoming();
      _schedule();
    } catch (error) {
      _fail(error);
    }
  }

  void _schedule() {
    _timer?.cancel();
    if (_suspended) return;
    final deadline = _session?.nextWakeMs ?? _reconnectAt ?? _shutdownAt;
    if (deadline == null) return;
    final delay = deadline - _clock.elapsedMilliseconds;
    _timer = Timer(Duration(milliseconds: delay > 0 ? delay : 0), () {
      _run(() {
        if (_shutdownAt != null) {
          _finish();
        } else if (_reconnectAt != null) {
          _begin(clientAddress!, config.remotePort!);
        } else {
          _session?.tick(_clock.elapsedMilliseconds);
        }
      });
    });
  }

  void _fail(Object error) {
    output.send(NetworkMidi2PortFailed(error.toString()));
    _finish();
  }

  void _finish() {
    _finished = true;
    _timer?.cancel();
    _commands.close();
    socket.close();
  }
}
