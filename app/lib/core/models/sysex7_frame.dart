// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

import 'dart:typed_data';

final class SysEx7Frame {
  static const maxPayloadLength = 512;

  final int generation;
  final int sequence;
  final int group;
  final int timestampNs;
  final Uint8List payload;

  SysEx7Frame._(
    this.generation,
    this.sequence,
    this.group,
    this.timestampNs,
    Uint8List payload,
  ) : payload = Uint8List.fromList(payload).asUnmodifiableView();

  static SysEx7Frame? fromPlatform(Map<Object?, Object?> event) {
    if (event['type'] != 'sysex7') return null;
    final generation = event['generation'];
    final sequence = event['sequence'];
    final group = event['group'];
    final timestampNs = event['timestampNs'];
    final payload = event['payload'];
    if (generation is! int ||
        generation <= 0 ||
        sequence is! int ||
        sequence <= 0 ||
        group is! int ||
        group < 0 ||
        group > 15 ||
        timestampNs is! int ||
        payload is! Uint8List ||
        !isValidPayload(payload)) {
      return null;
    }
    return SysEx7Frame._(generation, sequence, group, timestampNs, payload);
  }

  static bool isValidPayload(Uint8List payload) =>
      payload.length <= maxPayloadLength && !payload.any((byte) => byte > 0x7f);
}
