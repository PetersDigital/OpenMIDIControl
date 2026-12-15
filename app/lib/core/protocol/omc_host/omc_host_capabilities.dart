// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

/// Capability flags advertised in OMC-HP `HELLO`, `WELCOME`, and `CAPABILITIES`.
abstract final class OmcHostCapability {
  static const int meter = 1 << 0;
  static const int clip = 1 << 1;
  static const int monitor = 1 << 2;
  static const int listen = 1 << 3;
  static const int quickControls = 1 << 4;
  static const int eq = 1 << 5;
  static const int sends = 1 << 6;
  static const int editorOpen = 1 << 7;
  static const int instrumentOpen = 1 << 8;
  static const int trackColors = 1 << 9;
  static const int timeDisplay = 1 << 10;
  static const int followLock = 1 << 11;
  static const int automationWriteGuard = 1 << 12;
}

/// Protocol major/minor version pair encoded in OMC-HP envelopes.
final class OmcHostVersion {
  const OmcHostVersion(this.major, this.minor);

  static const current = OmcHostVersion(1, 0);

  final int major;
  final int minor;

  int get encoded => ((major & 0x0F) << 4) | (minor & 0x0F);

  static OmcHostVersion fromByte(int byte) =>
      OmcHostVersion((byte >>> 4) & 0x0F, byte & 0x0F);

  bool isCompatibleWith(OmcHostVersion other) => major == other.major;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is OmcHostVersion && other.major == major && other.minor == minor);

  @override
  int get hashCode => Object.hash(major, minor);

  @override
  String toString() => '$major.$minor';
}

/// Negotiated host capability summary.
final class OmcHostCapabilities {
  const OmcHostCapabilities({
    required this.mask,
    this.stripCount = 8,
    this.quickControlCount = 0,
    this.eqBandCount = 0,
    this.sendCount = 0,
  });

  final int mask;
  final int stripCount;
  final int quickControlCount;
  final int eqBandCount;
  final int sendCount;

  bool supports(int flag) => (mask & flag) != 0;

  static const Map<int, String> _names = <int, String>{
    OmcHostCapability.meter: 'Meters',
    OmcHostCapability.clip: 'Clip',
    OmcHostCapability.monitor: 'Monitor',
    OmcHostCapability.listen: 'Listen',
    OmcHostCapability.quickControls: 'Quick Controls',
    OmcHostCapability.eq: 'EQ',
    OmcHostCapability.sends: 'Sends',
    OmcHostCapability.editorOpen: 'Channel editor',
    OmcHostCapability.instrumentOpen: 'Instrument editor',
    OmcHostCapability.trackColors: 'Track colors',
    OmcHostCapability.timeDisplay: 'Time display',
    OmcHostCapability.followLock: 'Follow Lock',
    OmcHostCapability.automationWriteGuard: 'Automation guard',
  };

  /// Display names of every supported feature.
  List<String> get names => [
    for (final MapEntry(:key, :value) in _names.entries)
      if (supports(key)) value,
  ];

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is OmcHostCapabilities &&
          other.mask == mask &&
          other.stripCount == stripCount &&
          other.quickControlCount == quickControlCount &&
          other.eqBandCount == eqBandCount &&
          other.sendCount == sendCount);

  @override
  int get hashCode =>
      Object.hash(mask, stripCount, quickControlCount, eqBandCount, sendCount);
}
