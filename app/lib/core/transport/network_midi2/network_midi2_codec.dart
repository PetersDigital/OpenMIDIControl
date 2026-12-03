// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

import 'dart:convert';
import 'dart:typed_data';

abstract final class NetworkMidi2Code {
  static const invitation = 0x01;
  static const invitationWithAuth = 0x02;
  static const invitationWithUserAuth = 0x03;
  static const accepted = 0x10;
  static const pending = 0x11;
  static const authRequired = 0x12;
  static const userAuthRequired = 0x13;
  static const ping = 0x20;
  static const pong = 0x21;
  static const retransmitRequest = 0x80;
  static const retransmitError = 0x81;
  static const reset = 0x82;
  static const resetReply = 0x83;
  static const nak = 0x8f;
  static const bye = 0xf0;
  static const byeReply = 0xf1;
  static const ump = 0xff;
}

typedef NetworkMidi2Identity = ({String name, String productInstanceId});

/// Payload bytes may be a view of the received datagram. Treat them as read-only.
final class NetworkMidi2Command {
  const NetworkMidi2Command(this.code, this.specific, this.payload);

  final int code;
  final int specific;
  final Uint8List payload;

  int get size => 4 + payload.length;
  int get reason => specific >> 8;
  int get header => (code << 24) | ((payload.length ~/ 4) << 16) | specific;

  int wordAt(int offset) => ByteData.sublistView(payload).getUint32(offset);

  NetworkMidi2Identity get identity {
    final nameSize = (specific >> 8) * 4;
    if (nameSize < 4 || nameSize > 100 || nameSize >= payload.length) {
      throw const FormatException('Invalid Network MIDI endpoint name size');
    }
    final name = _readText(0, nameSize, utf8, 98);
    final product = _readText(nameSize, payload.length, ascii, 42);
    if (product.codeUnits.any((value) => value < 32 || value > 126)) {
      throw const FormatException('Invalid Network MIDI product instance ID');
    }
    return (name: name, productInstanceId: product);
  }

  String _readText(int start, int end, Encoding encoding, int limit) {
    var stop = start;
    while (stop < end && payload[stop] != 0) {
      stop++;
    }
    if (stop == start ||
        stop - start > limit ||
        end - stop > 3 ||
        payload.skip(stop).take(end - stop).any((value) => value != 0)) {
      throw const FormatException('Invalid Network MIDI identity text');
    }
    return encoding.decode(Uint8List.sublistView(payload, start, stop));
  }
}

abstract final class NetworkMidi2Codec {
  static const magic = 0x4d494449;
  static const maxDatagramBytes = 1400;
  static const maxUmpWords = 64;
  static const maxUmpCommandBytes = 4 + maxUmpWords * 4;
  static const _wordCounts = [1, 1, 1, 2, 2, 4, 1, 1, 2, 2, 2, 3, 3, 4, 4, 4];

  static int umpWordCount(int firstWord) => _wordCounts[firstWord >>> 28 & 0xf];

  /// Validates the whole datagram before any command is delivered to the session.
  static List<NetworkMidi2Command> decode(Uint8List datagram) {
    if (datagram.length < 8 ||
        datagram.length > maxDatagramBytes ||
        datagram.length % 4 != 0) {
      throw const FormatException('Invalid Network MIDI datagram size');
    }
    final bytes = ByteData.sublistView(datagram);
    if (bytes.getUint32(0) != magic) {
      throw const FormatException('Invalid Network MIDI datagram header');
    }
    final commands = <NetworkMidi2Command>[];
    var offset = 4;
    while (offset < datagram.length) {
      final end = offset + 4 + datagram[offset + 1] * 4;
      if (end > datagram.length) {
        throw const FormatException('Truncated Network MIDI command');
      }
      final command = NetworkMidi2Command(
        datagram[offset],
        bytes.getUint16(offset + 2),
        Uint8List.sublistView(datagram, offset + 4, end),
      );
      _validate(command);
      commands.add(command);
      offset = end;
    }
    return commands;
  }

  static Uint8List encode(List<NetworkMidi2Command> commands) {
    final size = commands.fold(4, (int size, command) => size + command.size);
    if (size < 8 || size > maxDatagramBytes) {
      throw const FormatException('Invalid Network MIDI datagram size');
    }
    final buffer = Uint8List(size);
    final bytes = ByteData.sublistView(buffer)..setUint32(0, magic);
    var offset = 4;
    for (final command in commands) {
      _validate(command);
      bytes.setUint32(offset, command.header);
      buffer.setAll(offset + 4, command.payload);
      offset += command.size;
    }
    return buffer;
  }

  static NetworkMidi2Command identityCommand(
    int code,
    NetworkMidi2Identity identity,
  ) {
    final name = utf8.encode(identity.name);
    final product = ascii.encode(identity.productInstanceId);
    if (name.isEmpty ||
        name.length > 98 ||
        name.contains(0) ||
        product.isEmpty ||
        product.length > 42 ||
        product.any((value) => value < 32 || value > 126)) {
      throw const FormatException('Invalid Network MIDI endpoint identity');
    }
    final nameWords = (name.length + 3) ~/ 4;
    final payload = Uint8List((nameWords + (product.length + 3) ~/ 4) * 4)
      ..setAll(0, name)
      ..setAll(nameWords * 4, product);
    return NetworkMidi2Command(code, nameWords << 8, payload);
  }

  static void _validate(NetworkMidi2Command command) {
    final length = command.payload.length;
    if (command.code < 0 ||
        command.code > 0xff ||
        command.specific < 0 ||
        command.specific > 0xffff ||
        length % 4 != 0 ||
        length > 1020) {
      throw const FormatException('Invalid Network MIDI command header');
    }
    final validLength = switch (command.code) {
      NetworkMidi2Code.invitation ||
      NetworkMidi2Code.accepted ||
      NetworkMidi2Code.pending => length >= 8 && length <= 144,
      NetworkMidi2Code.authRequired ||
      NetworkMidi2Code.userAuthRequired => length >= 24 && length <= 160,
      NetworkMidi2Code.ping ||
      NetworkMidi2Code.pong ||
      NetworkMidi2Code.retransmitRequest ||
      NetworkMidi2Code.retransmitError => length == 4,
      NetworkMidi2Code.reset ||
      NetworkMidi2Code.resetReply ||
      NetworkMidi2Code.byeReply => length == 0,
      NetworkMidi2Code.nak => length >= 4,
      NetworkMidi2Code.ump => length <= maxUmpWords * 4,
      _ => true,
    };
    if (!validLength) {
      throw const FormatException('Invalid Network MIDI command length');
    }
    switch (command.code) {
      case NetworkMidi2Code.invitation:
      case NetworkMidi2Code.accepted:
      case NetworkMidi2Code.pending:
        command.identity;
      case NetworkMidi2Code.ump:
        final words = ByteData.sublistView(command.payload);
        var offset = 0;
        while (offset < length) {
          offset += umpWordCount(words.getUint32(offset)) * 4;
        }
        if (offset != length) {
          throw const FormatException('Incomplete UMP in Network MIDI command');
        }
    }
  }
}
