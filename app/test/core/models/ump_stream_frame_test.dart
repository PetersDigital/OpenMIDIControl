// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:app/core/models/ump_stream_frame.dart';

void main() {
  test(
    'decodes all four signed platform words and writes network byte order',
    () {
      final frame = UmpStreamFrame.fromPlatform({
        'type': 'umpStream',
        'generation': 30,
        'sequence': 2,
        'timestampNs': 123,
        'words': Int32List.fromList([0xf410ff03, 0x80000102, 0, 0xffffffff]),
      })!;
      expect(frame.generation, 30);
      expect(frame.sequence, 2);
      expect(frame.timestampNs, 123);
      expect(frame.packet.status, 0x10);
      expect(frame.packet.format, 1);
      expect(frame.packet.toBytes(), [
        0xf4,
        0x10,
        0xff,
        0x03,
        0x80,
        0,
        1,
        2,
        0,
        0,
        0,
        0,
        0xff,
        0xff,
        0xff,
        0xff,
      ]);
    },
  );

  test('rejects other message types and partial Stream records', () {
    final record = <Object?, Object?>{
      'type': 'umpStream',
      'generation': 1,
      'sequence': 1,
      'timestampNs': 10,
      'words': Int32List.fromList([0x2090407f, 0, 0, 0]),
    };
    expect(UmpStreamFrame.fromPlatform(record), isNull);
    record['words'] = Int32List.fromList([0xf0000101, 0, 0]);
    expect(UmpStreamFrame.fromPlatform(record), isNull);
  });
}
