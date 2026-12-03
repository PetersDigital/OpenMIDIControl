// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

import 'dart:convert';
import 'dart:typed_data';

import '../../models/ump_stream_frame.dart';
import '../midi_ci/midi_ci_codec.dart';
import 'ump_endpoint_session.dart';

/// The app-owned Network MIDI endpoint exposes one static bidirectional block.
/// Its invitation and DNS-SD identity use the same name and Product Instance ID.
final class UmpEndpointResponder {
  UmpEndpointResponder({
    required String name,
    required String productInstanceId,
    required int group,
    required MidiCiIdentity? identity,
  }) : _name = _text(0x03, utf8.encode(name)),
       _product = _text(0x04, ascii.encode(productInstanceId)),
       _device = identity == null ? null : _deviceIdentity(identity),
       _block = UmpStreamPacket(0xf0118003, (group << 24) | 0x10000, 0, 0),
       _blockName = _text(0x12, utf8.encode(name), block: 0) {
    RangeError.checkValueInInterval(group, 0, 15, 'group');
  }

  static const _info = UmpStreamPacket(0xf0010101, 0x81000300, 0, 0);
  final List<UmpStreamPacket> _name;
  final List<UmpStreamPacket> _product;
  final UmpStreamPacket? _device;
  final UmpStreamPacket _block;
  final List<UmpStreamPacket> _blockName;
  UmpMidiProtocol _protocol = UmpMidiProtocol.midi2;
  UmpMidiProtocol get protocol => _protocol;

  UmpStreamPacket get _configuration =>
      UmpStreamPacket(0xf0060000 | (_protocol.wireValue << 8), 0, 0, 0);

  void reset() => _protocol = UmpMidiProtocol.midi2;

  List<UmpStreamPacket> receive(UmpStreamPacket packet) {
    if (!packet.isValid || packet.format != 0) return const [];
    switch (packet.status) {
      case 0x00:
        final filter = packet.word1;
        return [
          if (filter & 1 != 0) _info,
          if (filter & 2 != 0 && _device != null) _device,
          if (filter & 4 != 0) ..._name,
          if (filter & 8 != 0) ..._product,
          if (filter & 16 != 0) _configuration,
        ];
      case 0x05:
        switch (packet.word0 >>> 8 & 0xff) {
          case 1:
            _protocol = UmpMidiProtocol.midi1;
          case 2:
            _protocol = UmpMidiProtocol.midi2;
        }
        return [_configuration];
      case 0x10:
        final requested = packet.word0 >>> 8 & 0xff;
        if (requested != 0 && requested != 0xff) return const [];
        return [
          if (packet.word0 & 1 != 0) _block,
          if (packet.word0 & 2 != 0) ..._blockName,
        ];
      default:
        return const [];
    }
  }

  static UmpStreamPacket _deviceIdentity(MidiCiIdentity identity) {
    int lowHigh(int value) => ((value & 0x7f) << 8) | ((value >> 7) & 0x7f);
    final revision = identity.revision;
    return UmpStreamPacket(
      0xf0020000,
      identity.manufacturer,
      (lowHigh(identity.family) << 16) | lowHigh(identity.model),
      ((revision & 0x7f) << 24) |
          (((revision >> 7) & 0x7f) << 16) |
          (((revision >> 14) & 0x7f) << 8) |
          ((revision >> 21) & 0x7f),
    );
  }

  static List<UmpStreamPacket> _text(int status, List<int> text, {int? block}) {
    final result = <UmpStreamPacket>[];
    final start = block == null ? 2 : 3;
    final capacity = 16 - start;
    for (var offset = 0; offset < text.length; offset += capacity) {
      final remaining = text.length - offset;
      final last = remaining <= capacity;
      final form = offset == 0 ? (last ? 0 : 1) : (last ? 3 : 2);
      final bytes = ByteData(16)..setUint16(0, 0xf000 | (form << 10) | status);
      if (block != null) bytes.setUint8(2, block);
      bytes.buffer.asUint8List().setRange(
        start,
        start + (last ? remaining : capacity),
        text,
        offset,
      );
      result.add(
        UmpStreamPacket(
          bytes.getUint32(0),
          bytes.getUint32(4),
          bytes.getUint32(8),
          bytes.getUint32(12),
        ),
      );
    }
    return result;
  }
}
