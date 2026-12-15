// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

import 'dart:typed_data';

import 'network_midi2_codec.dart';

enum NetworkMidi2Role { host, client }

/// Session counters: commands received, those dropped as far behind the
/// window, repair requests sent, resets, and outgoing moves merged.
typedef NetworkMidi2Stats = ({
  int received,
  int droppedOld,
  int retransmitRequests,
  int resets,
  int mergedMoves,
});

enum NetworkMidi2State {
  idle,
  inviting,
  waitingForApproval,
  established,
  resetting,
  closing,
  closed,
}

enum NetworkMidi2End {
  localClose,
  peerClose,
  declined,
  authenticationRequired,
  unexpectedPeer,
  timeout,
}

/// M2-124-UM session for one remote UDP address/port. The worker owns peer
/// selection and calls [tick] using a monotonic elapsed-millisecond clock.
///
/// Callbacks are synchronous and must not call back into this session.
/// [sendDatagram] must consume the bytes before returning or copy them.
final class NetworkMidi2Session {
  NetworkMidi2Session({
    required this.role,
    required NetworkMidi2Identity identity,
    required this.sendDatagram,
    required this.onUmpWords,
    this.requireApproval = true,
    this.onReset,
    this.expectedProductInstanceId,
  }) : _identity = _encodeIdentity(identity) {
    _datagramBytes.setUint32(0, NetworkMidi2Codec.magic);
  }

  final NetworkMidi2Role role;
  final bool requireApproval;
  final String? expectedProductInstanceId;
  final void Function(Uint8List) sendDatagram;
  final void Function(Uint32List) onUmpWords;
  final void Function()? onReset;
  final NetworkMidi2Command _identity;
  static const _slots = 512;
  static const _mask = 0xffff;
  static const _slotMask = _slots - 1;
  static const _inviteRetryMs = 1000;
  static const _approvalTimeoutMs = 120000;
  static const _pingIntervalMs = 2000;
  static const _peerTimeoutMs = 12000;
  static const _resetTimeoutMs = 2000;
  static const _closeTimeoutMs = 1000;
  static const _controlRetryMs = 250;
  static const _gapDelayMs = 10;
  static const _gapTimeoutMs = 250;
  static const _coalesceMs = 16;
  static const _idleMs = 200;
  static const _idleRepeats = 4;
  static const _maxWords = NetworkMidi2Codec.maxUmpWords;

  // Every fresh UMP datagram contributes one original command. Store that
  // command once and reconstruct datagrams with FEC or retransmit as needed.
  final _outbound = List.generate(
    _slots,
    (_) => Uint8List(NetworkMidi2Codec.maxUmpCommandBytes),
    growable: false,
  );
  final _outboundLengths = Uint16List(_slots);
  late final _outboundBytes = _outbound
      .map(ByteData.sublistView)
      .toList(growable: false);
  final _reorder = List<Uint8List?>.filled(_slots, null);
  final _datagram = Uint8List(NetworkMidi2Codec.maxDatagramBytes);
  late final _datagramBytes = ByteData.sublistView(_datagram);
  final _motion = Uint32List(_maxWords);
  final _motionOffsets = <int, int>{};
  static const _noWords = <int>[];

  NetworkMidi2State _state = NetworkMidi2State.idle;
  NetworkMidi2State get state => _state;
  NetworkMidi2Identity? _peer;
  NetworkMidi2Identity? get peer => _peer;
  NetworkMidi2End? _end;
  NetworkMidi2End? get end => _end;
  int? _peerByeReason;
  int? get peerByeReason => _peerByeReason;

  /// Earliest timer deadline on the worker's monotonic time base.
  int? get nextWakeMs => switch (_state) {
    NetworkMidi2State.idle || NetworkMidi2State.closed => null,
    NetworkMidi2State.waitingForApproval => _deadline,
    NetworkMidi2State.inviting ||
    NetworkMidi2State.resetting ||
    NetworkMidi2State.closing => _retryAt < _deadline ? _retryAt : _deadline,
    NetworkMidi2State.established => _establishedWake(),
  };

  int _establishedWake() {
    var next = _probeDeadline ?? _lastPeerActivity + _peerTimeoutMs;
    void consider(int? deadline) {
      if (deadline != null && deadline < next) next = deadline;
    }

    consider(_pingAt);
    consider(_acceptRetryAt);
    consider(_requestAt);
    if (_motionLength != 0) consider(_motionAt);
    if (_emptyRemaining != 0) consider(_emptyAt);
    if (_retryCount != 0) consider(_lastTick);
    return next;
  }

  int _lastTick = 0;
  int _deadline = 0;
  int _retryAt = 0;
  int _lastPeerActivity = 0;
  int? _acceptRetryAt;
  int _acceptRetryUntil = 0;
  int _pingAt = 0;
  int _pingId = 0;
  int? _probeDeadline;
  int _byeReason = 0;
  int _sendSequence = 0;
  int _receiveSequence = 0;
  int _historyCount = 0;
  int _buffered = 0;
  int _retrySequence = 0;
  int _retryCount = 0;
  int? _requestAt;
  int _requestDeadline = 0;
  int _requestDelay = _gapDelayMs;
  bool _awaitingResetZero = false;
  int _motionLength = 0;

  /// Moves replaced by a newer value before they were sent.
  int get mergedMoves => _mergedMoves;
  int _mergedMoves = 0;

  /// Counters for the diagnostics card; they cover the whole session.
  NetworkMidi2Stats get stats => (
    received: _receivedCommands,
    droppedOld: _droppedOld,
    retransmitRequests: _retransmitRequests,
    resets: _resets,
    mergedMoves: _mergedMoves,
  );
  int _receivedCommands = 0;
  int _droppedOld = 0;
  int _retransmitRequests = 0;
  int _resets = 0;
  int _motionAt = 0;
  int _emptyRemaining = 0;
  int _emptyAt = 0;
  int _emptyDelay = _idleMs;

  static NetworkMidi2Command _encodeIdentity(NetworkMidi2Identity identity) =>
      NetworkMidi2Codec.identityCommand(NetworkMidi2Code.invitation, identity);

  void start(int nowMs) {
    _checkClock(nowMs);
    if (role != NetworkMidi2Role.client || _state != NetworkMidi2State.idle) {
      throw StateError('Only an idle client can start an invitation');
    }
    _state = NetworkMidi2State.inviting;
    _deadline = nowMs + _approvalTimeoutMs;
    _retryAt = nowMs + _inviteRetryMs;
    _sendIdentity(NetworkMidi2Code.invitation);
  }

  void decideInvitation(bool approve, int nowMs) {
    _checkClock(nowMs);
    if (role != NetworkMidi2Role.host ||
        _state != NetworkMidi2State.waitingForApproval) {
      throw StateError('There is no incoming invitation to decide');
    }
    if (nowMs >= _deadline) {
      _beginClose(NetworkMidi2End.timeout, 0x04, nowMs);
    } else if (approve) {
      _acceptInvitation(nowMs);
    } else {
      _beginClose(NetworkMidi2End.declined, 0x42, nowMs);
    }
  }

  void close(int nowMs) {
    _checkClock(nowMs);
    switch (_state) {
      case NetworkMidi2State.idle:
        _finish(NetworkMidi2End.localClose);
      case NetworkMidi2State.inviting:
      case NetworkMidi2State.waitingForApproval:
        _beginClose(
          NetworkMidi2End.localClose,
          role == NetworkMidi2Role.client ? 0x80 : 0x42,
          nowMs,
        );
      case NetworkMidi2State.established:
        _flushMotion(nowMs);
        _beginClose(NetworkMidi2End.localClose, 0x01, nowMs);
      case NetworkMidi2State.resetting:
        _beginClose(NetworkMidi2End.localClose, 0x01, nowMs);
      case NetworkMidi2State.closing:
      case NetworkMidi2State.closed:
        break;
    }
  }

  /// Consumes one complete datagram. Malformed datagrams have no side effects.
  bool receive(Uint8List datagram, int nowMs) {
    final List<NetworkMidi2Command> commands;
    try {
      commands = NetworkMidi2Codec.decode(datagram);
    } on FormatException {
      return false;
    }
    _checkClock(nowMs);
    for (final command in commands) {
      _handle(command, nowMs);
    }
    // Replay at most one datagram here. A larger replay continues on tick.
    if (_state == NetworkMidi2State.established) _flushRetransmit();
    return true;
  }

  /// Submits one complete UMP. Only explicitly marked absolute controls can
  /// coalesce. Edges and final values flush pending motion and send immediately.
  bool sendUmp(
    List<int> words,
    int nowMs, {
    bool continuous = false,
    bool isFinal = false,
  }) {
    _checkClock(nowMs);
    if (words.isEmpty ||
        words.length != NetworkMidi2Codec.umpWordCount(words.first) ||
        words.any((word) => word < 0 || word > 0xffffffff)) {
      throw ArgumentError('Expected one complete unsigned UMP');
    }
    if (_state != NetworkMidi2State.established) return false;
    if (_motionLength != 0 && nowMs >= _motionAt) _flushMotion(nowMs);
    final key = continuous && !isFinal ? _continuousAddress(words.first) : null;
    if (key == null) {
      _flushMotion(nowMs);
      _sendFresh(words, words.length, nowMs);
      return true;
    }
    var offset = _motionOffsets[key];
    if (offset == null) {
      if (_motionLength + words.length > _maxWords) _flushMotion(nowMs);
      if (_motionLength == 0) _motionAt = nowMs + _coalesceMs;
      offset = _motionLength;
      _motionOffsets[key] = offset;
      _motionLength += words.length;
    } else {
      _mergedMoves++;
    }
    _motion.setRange(offset, offset + words.length, words);
    return true;
  }

  static int? _continuousAddress(int word) {
    final type = word >>> 28;
    if (type != 2 && type != 4) return null;
    final status = word >>> 20 & 0xf;
    if (status == 0xe) return word & 0xffff0000;
    final controller = word >>> 8 & 0xff;
    // Avoid bank/data entry, switches, parameter selectors and channel mode.
    if (status == 0xb &&
        ((controller >= 1 && controller <= 31 && controller != 6) ||
            (controller >= 70 &&
                controller <= 119 &&
                (controller < 96 || controller > 101)))) {
      return word & 0xffffff00;
    }
    return null;
  }

  void tick(int nowMs) {
    _checkClock(nowMs);
    switch (_state) {
      case NetworkMidi2State.inviting:
      case NetworkMidi2State.waitingForApproval:
        if (nowMs >= _deadline) {
          _beginClose(NetworkMidi2End.timeout, 0x04, nowMs);
        } else if (_state == NetworkMidi2State.inviting && nowMs >= _retryAt) {
          _retryAt = nowMs + _inviteRetryMs;
          _sendIdentity(NetworkMidi2Code.invitation);
        }
      case NetworkMidi2State.established:
        _tickEstablished(nowMs);
      case NetworkMidi2State.resetting:
        if (nowMs >= _deadline) {
          _beginClose(NetworkMidi2End.timeout, 0x04, nowMs);
        } else if (nowMs >= _retryAt) {
          _retryAt = nowMs + _controlRetryMs;
          _sendControl(NetworkMidi2Code.reset);
        }
      case NetworkMidi2State.closing:
        if (nowMs >= _deadline) {
          _finish(_end!);
        } else if (nowMs >= _retryAt) {
          _retryAt = nowMs + _controlRetryMs;
          _sendControl(NetworkMidi2Code.bye, _byeReason << 8);
        }
      case NetworkMidi2State.idle:
      case NetworkMidi2State.closed:
        break;
    }
  }

  /// Check a retained foreground session immediately after resuming.
  void probeReachability(int nowMs) {
    _checkClock(nowMs);
    if (_state != NetworkMidi2State.established) return;
    _probeDeadline = nowMs + 1000;
    _ping(nowMs);
  }

  void _tickEstablished(int nowMs) {
    final probeDeadline = _probeDeadline;
    if (nowMs >= (probeDeadline ?? _lastPeerActivity + _peerTimeoutMs)) {
      _beginClose(NetworkMidi2End.timeout, 0x04, nowMs);
      return;
    }
    if (_motionLength != 0 && nowMs >= _motionAt) _flushMotion(nowMs);
    final acceptRetryAt = _acceptRetryAt;
    if (acceptRetryAt != null && nowMs >= acceptRetryAt) {
      if (nowMs >= _acceptRetryUntil) {
        _acceptRetryAt = null;
      } else {
        _acceptRetryAt = nowMs + _inviteRetryMs;
        _sendIdentity(NetworkMidi2Code.accepted);
      }
    }
    if (nowMs >= _pingAt) {
      _ping(nowMs);
    }
    if (_emptyRemaining != 0 && nowMs >= _emptyAt) {
      _sendFresh(_noWords, 0, nowMs);
      _emptyRemaining--;
      _emptyDelay *= 2;
      _emptyAt = nowMs + _emptyDelay;
    }
    final requestAt = _requestAt;
    if (requestAt != null && nowMs >= requestAt) {
      if (nowMs >= _requestDeadline) {
        _beginReset(nowMs);
        return;
      }
      _sendControl(NetworkMidi2Code.retransmitRequest, _receiveSequence, 0);
      _retransmitRequests++;
      _requestDelay *= 2;
      final retryAt = nowMs + _requestDelay;
      _requestAt = retryAt < _requestDeadline ? retryAt : _requestDeadline;
    }
    _flushRetransmit();
  }

  void _ping(int nowMs) {
    _pingAt = nowMs + _pingIntervalMs;
    _pingId = (_pingId + 1) & 0xffffffff;
    if (_pingId == 0) _pingId = 1;
    _sendControl(NetworkMidi2Code.ping, 0, _pingId);
  }

  void _handle(NetworkMidi2Command command, int nowMs) {
    final code = command.code;
    if (code == NetworkMidi2Code.ping) {
      _lastPeerActivity = nowMs;
      _sendControl(NetworkMidi2Code.pong, 0, command.wordAt(0));
      return;
    }
    if (code == NetworkMidi2Code.bye) {
      _sendControl(NetworkMidi2Code.byeReply);
      if (_state != NetworkMidi2State.closed) {
        _peerByeReason = command.reason;
        final end = switch (command.reason) {
          0x04 => NetworkMidi2End.timeout,
          0x42 || 0x43 || 0x44 => NetworkMidi2End.declined,
          0x45 => NetworkMidi2End.authenticationRequired,
          _ => NetworkMidi2End.peerClose,
        };
        _finish(_end ?? end);
      }
      return;
    }
    if (_state == NetworkMidi2State.closing) {
      if (code == NetworkMidi2Code.byeReply) _finish(_end!);
      return;
    }
    if (_state == NetworkMidi2State.closed) return;

    if (code == NetworkMidi2Code.invitation && role == NetworkMidi2Role.host) {
      _onInvitation(command.identity, nowMs);
      return;
    }
    if ((code == NetworkMidi2Code.invitation &&
            role == NetworkMidi2Role.client) ||
        ((code == NetworkMidi2Code.accepted ||
                code == NetworkMidi2Code.pending ||
                code == NetworkMidi2Code.authRequired ||
                code == NetworkMidi2Code.userAuthRequired) &&
            role == NetworkMidi2Role.host)) {
      _sendControl(NetworkMidi2Code.nak, 0x0200, command.header);
      return;
    }
    final awaitingAcceptance =
        role == NetworkMidi2Role.client &&
        (_state == NetworkMidi2State.inviting ||
            _state == NetworkMidi2State.waitingForApproval);
    if (awaitingAcceptance) {
      switch (code) {
        case NetworkMidi2Code.pending:
        case NetworkMidi2Code.accepted:
          final peer = command.identity;
          if (expectedProductInstanceId != null &&
              peer.productInstanceId != expectedProductInstanceId) {
            _beginClose(NetworkMidi2End.unexpectedPeer, 0x01, nowMs);
            return;
          }
          _peer = peer;
          if (code == NetworkMidi2Code.accepted) {
            _establish(nowMs);
          } else {
            _state = NetworkMidi2State.waitingForApproval;
          }
          return;
        case NetworkMidi2Code.authRequired:
        case NetworkMidi2Code.userAuthRequired:
          _beginClose(NetworkMidi2End.authenticationRequired, 0x80, nowMs);
          return;
      }
    }

    if (_state == NetworkMidi2State.resetting) {
      if (code == NetworkMidi2Code.reset) {
        _sendControl(NetworkMidi2Code.resetReply);
      } else if (code == NetworkMidi2Code.resetReply) {
        _completeReset(nowMs);
      }
      return;
    }
    if (_state != NetworkMidi2State.established) {
      switch (code) {
        case NetworkMidi2Code.accepted:
        case NetworkMidi2Code.pending:
          _sendControl(NetworkMidi2Code.bye, 0x0600);
        case NetworkMidi2Code.ump:
        case NetworkMidi2Code.reset:
        case NetworkMidi2Code.resetReply:
        case NetworkMidi2Code.retransmitRequest:
        case NetworkMidi2Code.retransmitError:
          _sendControl(NetworkMidi2Code.bye, 0x0500);
        case NetworkMidi2Code.invitationWithAuth:
        case NetworkMidi2Code.invitationWithUserAuth:
          if (role == NetworkMidi2Role.host) {
            _sendControl(NetworkMidi2Code.bye, 0x4500);
          }
      }
      return;
    }

    switch (code) {
      case NetworkMidi2Code.ump:
        _acceptRetryAt = null;
        _lastPeerActivity = nowMs;
        _receiveUmp(command, nowMs);
      case NetworkMidi2Code.pong:
        if (_pingId != 0 && command.wordAt(0) == _pingId) {
          _lastPeerActivity = nowMs;
          _probeDeadline = null;
        }
      case NetworkMidi2Code.accepted:
      case NetworkMidi2Code.pending:
        // A retry can cross the first acceptance.
        break;
      case NetworkMidi2Code.retransmitRequest:
        _lastPeerActivity = nowMs;
        _scheduleRetransmit(command);
      case NetworkMidi2Code.retransmitError:
        if (_requestAt != null) _beginReset(nowMs);
      case NetworkMidi2Code.nak:
        if (_requestAt != null &&
            command.wordAt(0) >>> 24 == NetworkMidi2Code.retransmitRequest) {
          _beginReset(nowMs);
        }
      case NetworkMidi2Code.reset:
        _sendControl(NetworkMidi2Code.resetReply);
        if (!_awaitingResetZero) {
          _resets++;
          _completeReset(nowMs);
        }
      case NetworkMidi2Code.resetReply:
        // Ignore a duplicate reply to a reset already completed.
        break;
      default:
        _sendControl(NetworkMidi2Code.nak, 0x0100, command.header);
    }
  }

  void _onInvitation(NetworkMidi2Identity peer, int nowMs) {
    if (_peer != null && _peer != peer) {
      _sendControl(NetworkMidi2Code.bye, 0x4000);
      return;
    }
    if (_state == NetworkMidi2State.established ||
        _state == NetworkMidi2State.resetting) {
      _sendIdentity(NetworkMidi2Code.accepted);
      return;
    }
    if (_state == NetworkMidi2State.idle) {
      _peer = peer;
      if (!requireApproval) {
        _acceptInvitation(nowMs);
        return;
      }
      _state = NetworkMidi2State.waitingForApproval;
      _deadline = nowMs + _approvalTimeoutMs;
    }
    _sendIdentity(NetworkMidi2Code.pending);
  }

  void _acceptInvitation(int nowMs) {
    _establish(nowMs);
    // A client that received Pending waits. Repeat Accepted until we receive
    // its first UMP Data command, so a dropped acceptance cannot stall it.
    _acceptRetryAt = nowMs + _inviteRetryMs;
    _acceptRetryUntil = nowMs + 4 * _inviteRetryMs;
    _sendIdentity(NetworkMidi2Code.accepted);
  }

  void _establish(int nowMs) {
    _state = NetworkMidi2State.established;
    _lastPeerActivity = nowMs;
    _pingAt = nowMs + _pingIntervalMs;
  }

  void _receiveUmp(NetworkMidi2Command command, int nowMs) {
    _receivedCommands++;
    final distance = (command.specific - _receiveSequence) & _mask;
    if (distance >= 0x8000) {
      // Repeats of recent commands are normal redundancy. A sender far behind
      // the window has lost step with this session: Windows keeps counting from
      // an old session when the app invites again from the same port after it
      // was killed, and drops the app's packets as old in turn. Until the
      // peer's first command after a reset, old commands were in flight.
      if (distance < 0x10000 - _slots) {
        _droppedOld++;
        if (!_awaitingResetZero) _beginReset(nowMs);
      }
      return;
    }
    if (_awaitingResetZero && distance != 0) {
      if (_requestAt == null) _scheduleGap(nowMs);
      return;
    }
    if (distance >= _slots) {
      _beginReset(nowMs);
      return;
    }
    if (distance != 0) {
      final index = command.specific & _slotMask;
      if (_reorder[index] == null) {
        _reorder[index] = Uint8List.fromList(command.payload);
        _buffered++;
        if (_requestAt == null) _scheduleGap(nowMs);
      }
      return;
    }
    _awaitingResetZero = false;
    _deliver(command.payload);
    while (_buffered > 0) {
      final index = _receiveSequence & _slotMask;
      final payload = _reorder[index];
      if (payload == null) break;
      _reorder[index] = null;
      _buffered--;
      _deliver(payload);
    }
    if (_buffered == 0) {
      _requestAt = null;
    } else {
      _scheduleGap(nowMs);
    }
  }

  void _scheduleGap(int nowMs) {
    _requestDelay = _gapDelayMs;
    _requestAt = nowMs + _gapDelayMs;
    _requestDeadline = nowMs + _gapTimeoutMs;
  }

  void _deliver(Uint8List payload) {
    _receiveSequence = (_receiveSequence + 1) & _mask;
    if (payload.isEmpty) return;
    final bytes = ByteData.sublistView(payload);
    final words = Uint32List(payload.length ~/ 4);
    for (var index = 0; index < words.length; index++) {
      words[index] = bytes.getUint32(index * 4);
    }
    onUmpWords(words);
  }

  void _scheduleRetransmit(NetworkMidi2Command command) {
    final first = command.specific;
    final available = (_sendSequence - first) & _mask;
    final requested = command.wordAt(0) >>> 16;
    final count = requested == 0 ? available : requested;
    if (available == 0 || available > _historyCount || count > available) {
      _sendControl(
        NetworkMidi2Code.retransmitError,
        0x0100,
        ((_sendSequence - _historyCount) & _mask) << 16,
      );
      return;
    }
    if (_retryCount != 0 &&
        ((_retrySequence + _retryCount) & _mask) == ((first + count) & _mask) &&
        count >= _retryCount) {
      // A repeated request with the same end must not restart a large replay.
      return;
    }
    _retrySequence = first;
    _retryCount = count;
  }

  void _flushRetransmit() {
    var offset = 4;
    while (_retryCount > 0) {
      final age = (_sendSequence - _retrySequence) & _mask;
      if (age == 0 || age > _historyCount) {
        if (offset > 4) _emit(offset);
        _retryCount = 0;
        _sendControl(
          NetworkMidi2Code.retransmitError,
          0x0100,
          ((_sendSequence - _historyCount) & _mask) << 16,
        );
        return;
      }
      final slot = _retrySequence & _slotMask;
      if (offset + _outboundLengths[slot] > _datagram.length) break;
      offset = _copyCommand(slot, offset);
      _retrySequence = (_retrySequence + 1) & _mask;
      _retryCount--;
    }
    if (offset > 4) _emit(offset);
  }

  void _beginReset(int nowMs) {
    _resets++;
    _discardTraffic();
    _state = NetworkMidi2State.resetting;
    _deadline = nowMs + _resetTimeoutMs;
    _retryAt = nowMs + _controlRetryMs;
    _sendControl(NetworkMidi2Code.reset);
  }

  void _completeReset(int nowMs) {
    _discardTraffic();
    _sendSequence = 0;
    _receiveSequence = 0;
    _awaitingResetZero = true;
    _establish(nowMs);
    onReset?.call();
  }

  void _beginClose(NetworkMidi2End end, int reason, int nowMs) {
    _discardTraffic();
    _end = end;
    _state = NetworkMidi2State.closing;
    _byeReason = reason;
    _deadline = nowMs + _closeTimeoutMs;
    _retryAt = nowMs + _controlRetryMs;
    _sendControl(NetworkMidi2Code.bye, reason << 8);
  }

  void _finish(NetworkMidi2End end) {
    _discardTraffic();
    _end = end;
    _state = NetworkMidi2State.closed;
  }

  void _discardTraffic() {
    _motionOffsets.clear();
    _motionLength = 0;
    _historyCount = 0;
    _reorder.fillRange(0, _slots, null);
    _buffered = 0;
    _retryCount = 0;
    _acceptRetryAt = null;
    _requestAt = null;
    _emptyRemaining = 0;
    _probeDeadline = null;
  }

  void _flushMotion(int nowMs) {
    if (_motionLength == 0) return;
    _sendFresh(_motion, _motionLength, nowMs);
    _motionLength = 0;
    _motionOffsets.clear();
  }

  void _sendFresh(List<int> words, int length, int nowMs) {
    final slot = _sendSequence & _slotMask;
    final bytes = _outboundBytes[slot];
    bytes.setUint32(
      0,
      (NetworkMidi2Code.ump << 24) | (length << 16) | _sendSequence,
    );
    for (var index = 0; index < length; index++) {
      bytes.setUint32(4 + index * 4, words[index]);
    }
    _outboundLengths[slot] = 4 + length * 4;
    var offset = 4;
    // Even three maximum-size commands fit inside the Windows datagram limit.
    if (_historyCount >= 2) {
      offset = _copyCommand((slot - 2) & _slotMask, offset);
    }
    if (_historyCount >= 1) {
      offset = _copyCommand((slot - 1) & _slotMask, offset);
    }
    _emit(_copyCommand(slot, offset));
    _sendSequence = (_sendSequence + 1) & _mask;
    if (_historyCount < _slots) _historyCount++;
    if (length != 0) {
      _emptyRemaining = _idleRepeats;
      _emptyDelay = _idleMs;
      _emptyAt = nowMs + _emptyDelay;
    }
  }

  int _copyCommand(int slot, int offset) {
    final end = offset + _outboundLengths[slot];
    _datagram.setRange(offset, end, _outbound[slot]);
    return end;
  }

  void _sendIdentity(int code) {
    final header = (code << 24) | (_identity.header & 0x00ffffff);
    _datagramBytes.setUint32(4, header);
    _datagram.setAll(8, _identity.payload);
    _emit(8 + _identity.payload.length);
  }

  void _sendControl(int code, [int specific = 0, int? word]) {
    _datagramBytes.setUint32(
      4,
      (code << 24) | ((word == null ? 0 : 1) << 16) | specific,
    );
    if (word != null) _datagramBytes.setUint32(8, word);
    _emit(word == null ? 8 : 12);
  }

  void _emit(int length) =>
      sendDatagram(Uint8List.sublistView(_datagram, 0, length));

  void _checkClock(int nowMs) {
    if (nowMs < _lastTick) {
      throw ArgumentError('Session time must be monotonic');
    }
    _lastTick = nowMs;
  }
}
