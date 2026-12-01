// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

import 'dart:typed_data';

typedef MidiCiIdentity = ({
  int manufacturer,
  int family,
  int model,
  int revision,
});

sealed class MidiCiMessage {
  const MidiCiMessage(this.version, this.source, this.destination);

  final int version;
  final int source;
  final int destination;
}

final class MidiCiAnnouncement extends MidiCiMessage {
  const MidiCiAnnouncement(
    super.version,
    super.source,
    super.destination, {
    required this.isReply,
    required this.identity,
    required this.categories,
    required this.receiveSize,
    this.outputPath,
    this.functionBlock,
  });

  final bool isReply;
  final MidiCiIdentity identity;
  final int categories;
  final int receiveSize;
  final int? outputPath;
  final int? functionBlock;
}

final class MidiCiInvalidate extends MidiCiMessage {
  const MidiCiInvalidate(
    super.version,
    super.source,
    super.destination,
    this.target,
  );

  final int target;
}

abstract final class MidiCiCodec {
  static const version = 2;
  static const broadcast = 0x0fffffff;
  static const muidLimit = 0x0fffff00;
  static const noFunctionBlock = 0x7f;
  static const _headerLength = 13;

  static bool isMuid(int value) => value >= 0 && value < muidLimit;

  static MidiCiMessage? decode(Uint8List bytes) {
    if (bytes.length < _headerLength ||
        bytes[0] != 0x7e ||
        bytes[1] != 0x7f ||
        bytes[2] != 0x0d) {
      return null;
    }
    final format = bytes[4];
    if (format < 1 || format > 15 || bytes.any((byte) => byte > 0x7f)) {
      return null;
    }
    final source = _read7(bytes, 5, 4);
    final destination = _read7(bytes, 9, 4);
    if (!isMuid(source)) return null;

    final command = bytes[3];
    if (command == 0x7e) {
      if (destination != broadcast || !_hasLength(bytes, 17, format)) {
        return null;
      }
      final target = _read7(bytes, 13, 4);
      return isMuid(target)
          ? MidiCiInvalidate(format, source, destination, target)
          : null;
    }
    if (command != 0x70 && command != 0x71) return null;
    final isReply = command == 0x71;
    if (isReply ? !isMuid(destination) : destination != broadcast) return null;
    final length = format == 1
        ? 29
        : isReply
        ? 31
        : 30;
    if (!_hasLength(bytes, length, format)) return null;
    final receiveSize = _read7(bytes, 25, 4);
    final functionBlock = format >= 2 && isReply ? bytes[30] : null;
    if (receiveSize < 128 ||
        (functionBlock != null &&
            functionBlock > 31 &&
            functionBlock != noFunctionBlock)) {
      return null;
    }

    return MidiCiAnnouncement(
      format,
      source,
      destination,
      isReply: isReply,
      identity: (
        manufacturer: (bytes[13] << 16) | (bytes[14] << 8) | bytes[15],
        family: _read7(bytes, 16, 2),
        model: _read7(bytes, 18, 2),
        revision: _read7(bytes, 20, 4),
      ),
      categories: bytes[24],
      receiveSize: receiveSize,
      outputPath: format >= 2 ? bytes[29] : null,
      functionBlock: functionBlock,
    );
  }

  static bool _hasLength(Uint8List bytes, int length, int format) =>
      format > version ? bytes.length >= length : bytes.length == length;

  static Uint8List announcement({
    required int source,
    required MidiCiIdentity identity,
    required int receiveSize,
    int? replyTo,
    int outputPath = 0,
  }) => Uint8List.fromList([
    ..._header(replyTo == null ? 0x70 : 0x71, source, replyTo ?? broadcast),
    identity.manufacturer >>> 16,
    (identity.manufacturer >>> 8) & 0xff,
    identity.manufacturer & 0xff,
    ..._write7(identity.family, 2),
    ..._write7(identity.model, 2),
    ..._write7(identity.revision, 4),
    0, // This discovery implementation advertises no additional categories.
    ..._write7(receiveSize, 4),
    outputPath,
    if (replyTo != null) noFunctionBlock,
  ]);

  static Uint8List invalidate(int source, int target) => Uint8List.fromList([
    ..._header(0x7e, source, broadcast),
    ..._write7(target, 4),
  ]);

  static List<int> _header(int command, int source, int destination) => [
    0x7e,
    0x7f,
    0x0d,
    command,
    version,
    ..._write7(source, 4),
    ..._write7(destination, 4),
  ];

  static int _read7(Uint8List bytes, int offset, int length) {
    var value = 0;
    for (var index = 0; index < length; index++) {
      value |= bytes[offset + index] << (index * 7);
    }
    return value;
  }

  static List<int> _write7(int value, int length) => [
    for (var index = 0; index < length; index++) (value >>> (index * 7)) & 0x7f,
  ];
}
