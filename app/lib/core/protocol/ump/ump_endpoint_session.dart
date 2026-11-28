// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial
import 'dart:convert';

import '../../models/ump_stream_frame.dart';

enum UmpMidiProtocol {
  midi1(1, 'MIDI 1.0'),
  midi2(2, 'MIDI 2.0');

  const UmpMidiProtocol(this.wireValue, this.label);
  final int wireValue;
  final String label;
}

enum UmpFunctionBlockDirection { input, output, bidirectional }

enum UmpDiscoveryStatus { waiting, responding, timedOut }

typedef UmpEndpointInfo = ({
  int versionMajor,
  int versionMinor,
  bool staticBlocks,
  int blockCount,
  bool supportsMidi1,
  bool supportsMidi2,
});

typedef UmpStreamConfiguration = ({
  UmpMidiProtocol protocol,
  bool receivesJr,
  bool sendsJr,
});

typedef UmpFunctionBlock = ({
  bool active,
  UmpFunctionBlockDirection direction,
  int firstGroup,
  int groupCount,
  int midi1,
  int midiCiVersion,
  int maxSysEx8Streams,
});

/// A client-side discovery exchange for one bidirectional port generation.
/// Android owns port framing. Configuration replies describe the peer.
final class UmpEndpointSession {
  UmpEndpointSession(this.generation, {this.canConfigure = false});

  final int generation;
  final bool canConfigure;

  // M2-104 §7.1. Request endpoint info, identity, names and configuration.
  static const discovery = UmpStreamPacket(0xf0000101, 0x1f, 0, 0);
  static const blockDiscovery = UmpStreamPacket(0xf010ff03, 0, 0, 0);

  static UmpStreamPacket configurationRequest(UmpMidiProtocol protocol) =>
      UmpStreamPacket(0xf0050000 | (protocol.wireValue << 8), 0, 0, 0);

  UmpEndpointInfo? _info;
  UmpEndpointInfo? get info => _info;
  UmpStreamConfiguration? _configuration;
  UmpStreamConfiguration? get configuration => _configuration;
  String? _name;
  String? get name => _name;
  String? _productInstanceId;
  String? get productInstanceId => _productInstanceId;
  List<int>? _identity;
  List<int>? get identity => _identity;
  final _blocks = <int, UmpFunctionBlock>{};
  Map<int, UmpFunctionBlock> get blocks => Map.unmodifiable(_blocks);
  final _blockNames = <int, String>{};
  Map<int, String> get blockNames => Map.unmodifiable(_blockNames);
  final _pendingText = <(int, int), List<int>>{};
  UmpDiscoveryStatus _status = UmpDiscoveryStatus.waiting;
  UmpDiscoveryStatus get status => _status;
  bool _requestedConfiguration = false;

  /// Request JR off only on an endpoint already using Android's protocol.
  UmpStreamPacket? requestWithoutJr(UmpMidiProtocol androidProtocol) {
    final active = _configuration;
    if (!canConfigure ||
        _requestedConfiguration ||
        _status != UmpDiscoveryStatus.responding ||
        active == null ||
        active.protocol != androidProtocol ||
        (!active.receivesJr && !active.sendsJr)) {
      return null;
    }
    _requestedConfiguration = true;
    return configurationRequest(androidProtocol);
  }

  void discoveryTimedOut() {
    if (_status == UmpDiscoveryStatus.waiting) {
      _status = UmpDiscoveryStatus.timedOut;
    }
    _pendingText.clear();
  }

  /// Returns true once, when Endpoint Info calls for Function Block Discovery.
  bool receive(UmpStreamFrame frame) {
    if (frame.generation != generation || !frame.packet.isValid) return false;
    final packet = frame.packet;
    switch (packet.status) {
      case 0x01 when packet.format == 0:
        return _receiveInfo(packet);
      case 0x02 when packet.format == 0:
        final bytes = packet.toBytes().sublist(5);
        if (bytes.every((byte) => byte < 0x80)) {
          _identity = List.unmodifiable(bytes);
        }
      case 0x03 || 0x04 || 0x12:
        _receiveText(packet);
      case 0x06 when packet.format == 0:
        final protocol = switch ((packet.word0 >>> 8) & 0xff) {
          1 => UmpMidiProtocol.midi1,
          2 => UmpMidiProtocol.midi2,
          _ => null,
        };
        if (protocol != null) {
          _configuration = (
            protocol: protocol,
            receivesJr: (packet.word0 & 2) != 0,
            sendsJr: (packet.word0 & 1) != 0,
          );
        }
      case 0x11 when packet.format == 0:
        _receiveBlock(packet);
    }
    return false;
  }

  bool _receiveInfo(UmpStreamPacket packet) {
    final count = (packet.word1 >>> 24) & 0x7f;
    final staticBlocks = (packet.word1 & 0x80000000) != 0;
    final old = _info;
    if (count > 32 ||
        (old != null &&
            (count != old.blockCount || staticBlocks != old.staticBlocks))) {
      return false;
    }
    _info = (
      versionMajor: (packet.word0 >>> 8) & 0xff,
      versionMinor: packet.word0 & 0xff,
      staticBlocks: staticBlocks,
      blockCount: count,
      supportsMidi1: (packet.word1 & 0x100) != 0,
      supportsMidi2: (packet.word1 & 0x200) != 0,
    );
    _status = UmpDiscoveryStatus.responding;
    return old == null && count != 0;
  }

  void _receiveBlock(UmpStreamPacket packet) {
    final info = _info;
    final index = (packet.word0 >>> 8) & 0x7f;
    final active = (packet.word0 & 0x8000) != 0;
    final direction = packet.word0 & 3;
    final midi1 = (packet.word0 >>> 2) & 3;
    final firstGroup = packet.word1 >>> 24;
    final groups = (packet.word1 >>> 16) & 0xff;
    if (info == null ||
        index >= info.blockCount ||
        (info.staticBlocks && (!active || _blocks.containsKey(index))) ||
        direction == 0 ||
        midi1 == 3 ||
        groups == 0 ||
        firstGroup + groups > 16 ||
        (midi1 != 0 && groups != 1)) {
      return;
    }
    _blocks[index] = (
      active: active,
      direction: UmpFunctionBlockDirection.values[direction - 1],
      firstGroup: firstGroup,
      groupCount: groups,
      midi1: midi1,
      midiCiVersion: (packet.word1 >>> 8) & 0xff,
      maxSysEx8Streams: packet.word1 & 0xff,
    );
  }

  void _receiveText(UmpStreamPacket packet) {
    final status = packet.status;
    final isBlock = status == 0x12;
    final block = (packet.word0 >>> 8) & 0xff;
    if (isBlock &&
        (block >= (_info?.blockCount ?? 0) ||
            (_info!.staticBlocks && _blockNames.containsKey(block)))) {
      return;
    }
    final key = (status, isBlock ? block : 0);
    final bytes = packet.toBytes().sublist(isBlock ? 3 : 2);
    final maxLength = switch (status) {
      0x03 => 98,
      0x04 => 42,
      _ => 91,
    };
    final format = packet.format;
    final finalPacket = format == 0 || format == 3;
    final existing = _pendingText.remove(key);
    final prefix = format == 2 || format == 3 ? existing : <int>[];
    if (prefix == null) return;
    final zero = bytes.indexOf(0);
    if (zero >= 0 &&
        (!finalPacket || bytes.skip(zero).any((byte) => byte != 0))) {
      return;
    }
    prefix.addAll(bytes.take(zero < 0 ? bytes.length : zero));
    if (prefix.length > maxLength) return;
    if (!finalPacket) {
      if (prefix.length < maxLength) _pendingText[key] = prefix;
      return;
    }
    try {
      switch (status) {
        case 0x03:
          _name = utf8.decode(prefix);
        case 0x04:
          if (prefix.every((byte) => byte >= 32 && byte <= 126)) {
            _productInstanceId = ascii.decode(prefix);
          }
        case 0x12:
          _blockNames[block] = utf8.decode(prefix);
      }
    } on FormatException {
      // Preserve the last complete name when a peer sends malformed UTF-8.
    }
  }
}
