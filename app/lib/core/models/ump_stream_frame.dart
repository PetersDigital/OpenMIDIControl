// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial
import 'dart:typed_data';

/// A single groupless 128-bit UMP Stream packet (message type 0xF).
final class UmpStreamPacket {
  const UmpStreamPacket(this.word0, this.word1, this.word2, this.word3);

  final int word0;
  final int word1;
  final int word2;
  final int word3;

  int get format => (word0 >>> 26) & 0x3;
  int get status => (word0 >>> 16) & 0x3ff;

  bool get isValid =>
      word0 >= 0xf0000000 &&
      word0 <= 0xffffffff &&
      word1 >= 0 &&
      word1 <= 0xffffffff &&
      word2 >= 0 &&
      word2 <= 0xffffffff &&
      word3 >= 0 &&
      word3 <= 0xffffffff;

  Uint8List toBytes() {
    final bytes = ByteData(16)
      ..setUint32(0, word0)
      ..setUint32(4, word1)
      ..setUint32(8, word2)
      ..setUint32(12, word3);
    return bytes.buffer.asUint8List();
  }
}

/// An incoming Stream packet tied to one native port opening.
final class UmpStreamFrame {
  const UmpStreamFrame({
    required this.generation,
    required this.sequence,
    required this.timestampNs,
    required this.packet,
  });

  final int generation;
  final int sequence;
  final int timestampNs;
  final UmpStreamPacket packet;

  static UmpStreamFrame? fromPlatform(Map<Object?, Object?> record) {
    if (record['type'] != 'umpStream') return null;
    final generation = record['generation'];
    final sequence = record['sequence'];
    final timestampNs = record['timestampNs'];
    final words = record['words'];
    if (generation is! int ||
        generation <= 0 ||
        sequence is! int ||
        sequence <= 0 ||
        timestampNs is! int ||
        words is! Int32List ||
        words.length != 4) {
      return null;
    }
    final packet = UmpStreamPacket(
      words[0].toUnsigned(32),
      words[1].toUnsigned(32),
      words[2].toUnsigned(32),
      words[3].toUnsigned(32),
    );
    if (!packet.isValid) return null;
    return UmpStreamFrame(
      generation: generation,
      sequence: sequence,
      timestampNs: timestampNs,
      packet: packet,
    );
  }
}
