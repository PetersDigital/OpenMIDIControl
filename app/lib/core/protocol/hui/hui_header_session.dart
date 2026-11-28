// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

import '../../models/midi_event.dart';

final class HuiHeaderSession {
  HuiHeaderSession(this.generation) : sourceId = 'android:$generation';

  // Row-major addresses for the nine existing header roles.
  static const addresses = [
    (zone: 0x0e, port: 1),
    (zone: 0x0d, port: 4),
    (zone: 0x0e, port: 5),
    (zone: 0x0d, port: 1),
    (zone: 0x0e, port: 3),
    (zone: 0x0d, port: 3),
    (zone: 0x0e, port: 2),
    (zone: 0x0d, port: 0),
    (zone: 0x0e, port: 4),
  ];

  final int generation;
  final String sourceId;
  int? _zone;
  int _lamps = 0;
  int get lamps => _lamps;

  bool consume(MidiEvent event) {
    if (event.sourceId != sourceId ||
        event.group != 0 ||
        event.legacyStatusByte != 0xb0 ||
        (event.data1 != 0x0c && event.data1 != 0x2c)) {
      return false;
    }
    final value = switch (event.messageType) {
      2 => event.data2,
      4 => event.ccValue32 == null ? null : event.ccValue32! >>> 25,
      _ => null,
    };
    if (value == null || value > 0x7f) return true;
    if (event.data1 == 0x0c) {
      _zone = value;
    } else if ((value & 0x38) == 0) {
      final port = value & 7;
      for (var index = 0; index < addresses.length; index++) {
        final address = addresses[index];
        if (address.zone == _zone && address.port == port) {
          final bit = 1 << index;
          _lamps = (value & 0x40) != 0 ? _lamps | bit : _lamps & ~bit;
          break;
        }
      }
    }
    return true;
  }
}
