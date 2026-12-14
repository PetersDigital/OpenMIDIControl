// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

import 'dart:typed_data';

import 'omc_host_codec.dart';
import 'omc_host_message.dart';

/// Wire address constants for OMC-HP v1.0.
abstract final class OmcHostCcConstants {
  static const int dataCcMin = 102;
  static const int dataCcMax = 113;
  static const int symbolCount = 12;
  static const int frameDataBytes = 7;
  static const int frameWireBytes = 9;
  static const int beginCc = 114;
  static const int endCc = 115;
  static const int frameAckCc = 116;
  static const int frameNackCc = 117;
  static const int reservedCcMin = 102;
  static const int reservedCcMax = 119;

  static const int stripCount = 8;
  static const int masterChannel = 8;
  static const int transportChannel = 9;
  static const int quickControlChannel = 10;
  static const int eqChannel = 11;
  static const int sendChannel = 12;
  static const int meterChannel = 13;
  static const int controlChannel = 14;
  static const int metadataChannel = 15;

  static const int panMsbCc = 10;
  static const int panLsbCc = 42;

  static int channelForLane(OmcHostLane lane) =>
      lane == OmcHostLane.control ? controlChannel : metadataChannel;

  /// Extended parameters use MSB `CC 0..31` with the LSB always 32 higher.
  static const int extendedLsbOffset = 32;

  /// Maps an extended-domain MSB controller back to its parameter.
  static ({OmcHostDomain domain, int slot, int paramIndex})? extendedTarget(
    int channel,
    int msbCc,
  ) => switch (channel) {
    quickControlChannel when msbCc >= 16 && msbCc <= 31 => (
      domain: OmcHostDomain.quickControl,
      slot: (msbCc - 16) ~/ 8,
      paramIndex: (msbCc - 16) % 8,
    ),
    eqChannel when msbCc >= 0 && msbCc <= 20 => (
      domain: OmcHostDomain.eq,
      slot: msbCc ~/ 5,
      paramIndex: msbCc % 5,
    ),
    sendChannel when msbCc >= 0 && msbCc <= 31 => (
      domain: OmcHostDomain.send,
      slot: msbCc ~/ 4,
      paramIndex: msbCc % 4,
    ),
    _ => null,
  };
}

/// Pure helpers for link-layer CC framing and UMP word construction.
abstract final class OmcHostCcFraming {
  /// CRC-8/ATM (poly 0x07) seeded with [marker].
  static int crc8Atm(int marker, List<int> bytes, int length) {
    var crc = marker & 0xFF;
    for (var i = 0; i < length; i++) {
      crc ^= bytes[i] & 0xFF;
      for (var bit = 0; bit < 8; bit++) {
        crc = ((crc << 1) ^ ((crc & 0x80) != 0 ? 7 : 0)) & 0xFF;
      }
    }
    return crc;
  }

  /// Packs 9 bytes into 12 six-bit symbols.
  static List<int> pack9Bytes(List<int> bytes) {
    final symbols = List<int>.filled(OmcHostCcConstants.symbolCount, 0);
    var outIndex = 0;
    for (var i = 0; i < OmcHostCcConstants.frameWireBytes; i += 3) {
      final word =
          ((bytes[i] & 0xFF) << 16) |
          ((bytes[i + 1] & 0xFF) << 8) |
          (bytes[i + 2] & 0xFF);
      symbols[outIndex++] = (word >>> 18) & 0x3F;
      symbols[outIndex++] = (word >>> 12) & 0x3F;
      symbols[outIndex++] = (word >>> 6) & 0x3F;
      symbols[outIndex++] = word & 0x3F;
    }
    return symbols;
  }

  /// Unpacks 12 six-bit symbols into 9 bytes.
  static List<int> unpack12Symbols(List<int> symbols) {
    final bytes = List<int>.filled(OmcHostCcConstants.frameWireBytes, 0);
    var outIndex = 0;
    for (var i = 0; i < OmcHostCcConstants.symbolCount; i += 4) {
      final word =
          ((symbols[i] & 0x3F) << 18) |
          ((symbols[i + 1] & 0x3F) << 12) |
          ((symbols[i + 2] & 0x3F) << 6) |
          (symbols[i + 3] & 0x3F);
      bytes[outIndex++] = (word >>> 16) & 0xFF;
      bytes[outIndex++] = (word >>> 8) & 0xFF;
      bytes[outIndex++] = word & 0xFF;
    }
    return bytes;
  }

  static int buildCcUmp(int channel, int cc, int value, {int group = 0}) =>
      0x20B00000 |
      ((group & 0x0F) << 24) |
      ((channel & 0x0F) << 16) |
      ((cc & 0x7F) << 8) |
      (value & 0x7F);

  static int buildPitchBendUmp(int channel, int value14, {int group = 0}) {
    final clamped = value14.clamp(0, 16383);
    final lsb = clamped & 0x7F;
    final msb = (clamped >>> 7) & 0x7F;
    return 0x20E00000 |
        ((group & 0x0F) << 24) |
        ((channel & 0x0F) << 16) |
        (lsb << 8) |
        msb;
  }

  /// Splits [envelopeBytes] into 14-CC UMP frames starting at [startMarker].
  static ({List<List<int>> frames, int nextMarker}) encodeEnvelopeFrames(
    List<int> envelopeBytes, {
    required int channel,
    required int startMarker,
    required int txTag3,
    int group = 0,
  }) {
    if (envelopeBytes.isEmpty ||
        envelopeBytes.length > OmcHostCodec.maxEnvelopeBytes) {
      throw RangeError.range(
        envelopeBytes.length,
        1,
        OmcHostCodec.maxEnvelopeBytes,
        'envelopeBytes',
      );
    }

    final frames = <List<int>>[];
    var marker = startMarker & 0x7F;
    final tag = txTag3 & 0x07;
    final frameBytes = Uint8List(OmcHostCcConstants.frameWireBytes);
    final total = envelopeBytes.length;

    for (
      var offset = 0;
      offset < total;
      offset += OmcHostCcConstants.frameDataBytes
    ) {
      final end = (offset + OmcHostCcConstants.frameDataBytes) < total
          ? offset + OmcHostCcConstants.frameDataBytes
          : total;
      final chunkLen = end - offset;
      final isFirst = offset == 0;
      final isLast = end == total;

      frameBytes.fillRange(0, frameBytes.length, 0);
      frameBytes[0] =
          (tag << 5) |
          (isLast ? 0x10 : 0) |
          (isFirst ? 0x08 : 0) |
          (chunkLen & 0x07);
      for (var i = 0; i < chunkLen; i++) {
        frameBytes[1 + i] = envelopeBytes[offset + i] & 0xFF;
      }
      frameBytes[8] = crc8Atm(marker, frameBytes, 8);

      final symbols = pack9Bytes(frameBytes);
      final phaseBit = (marker & 1) << 6;
      final umpFrame = <int>[
        buildCcUmp(channel, OmcHostCcConstants.beginCc, marker, group: group),
        for (var i = 0; i < OmcHostCcConstants.symbolCount; i++)
          buildCcUmp(
            channel,
            OmcHostCcConstants.dataCcMin + i,
            symbols[i] | phaseBit,
            group: group,
          ),
        buildCcUmp(channel, OmcHostCcConstants.endCc, marker, group: group),
      ];
      frames.add(umpFrame);
      marker = (marker + 1) & 0x7F;
    }

    return (frames: frames, nextMarker: marker);
  }
}

sealed class OmcHostLaneEvent {
  const OmcHostLaneEvent();
}

final class OmcHostLaneEnvelopeReady extends OmcHostLaneEvent {
  const OmcHostLaneEnvelopeReady(this.envelope, this.ackUmp);

  final OmcHostEnvelope envelope;
  final int ackUmp;
}

final class OmcHostLaneFrameAcked extends OmcHostLaneEvent {
  const OmcHostLaneFrameAcked(
    this.marker, {
    this.channel = OmcHostCcConstants.controlChannel,
  });

  final int marker;
  final int channel;
}

final class OmcHostLaneFrameNacked extends OmcHostLaneEvent {
  const OmcHostLaneFrameNacked(
    this.marker, {
    this.channel = OmcHostCcConstants.controlChannel,
  });

  final int marker;
  final int channel;
}

final class OmcHostLaneLinkFeedback extends OmcHostLaneEvent {
  const OmcHostLaneLinkFeedback(this.replyUmp, {this.decodeError});

  final int replyUmp;
  final OmcHostDecodeError? decodeError;
}

/// Bounded CC frame receiver & 4 KiB envelope assembler for one MIDI channel.
final class OmcHostCcLaneReceiver {
  OmcHostCcLaneReceiver({required this.channel, this.group = 0});

  final int channel;
  final int group;

  final Int32List _symbols = Int32List(OmcHostCcConstants.symbolCount);
  final Uint8List _assembly = Uint8List(OmcHostCodec.maxEnvelopeBytes);

  int _activeMarker = -1;
  int _symbolCount = 0;
  bool _assembling = false;
  int _assemblyLength = 0;
  int _activeTxTag3 = 0;

  void reset() {
    _activeMarker = -1;
    _symbolCount = 0;
    _assembling = false;
    _assemblyLength = 0;
    _activeTxTag3 = 0;
  }

  /// Consumes one CC message on [channel] and returns an event if completed.
  OmcHostLaneEvent? handleCc(int cc, int value) {
    final v = value & 0x7F;
    if (cc == OmcHostCcConstants.frameAckCc) {
      return OmcHostLaneFrameAcked(v, channel: channel);
    }
    if (cc == OmcHostCcConstants.frameNackCc) {
      return OmcHostLaneFrameNacked(v, channel: channel);
    }
    if (cc == OmcHostCcConstants.beginCc) {
      _activeMarker = v;
      _symbolCount = 0;
      _symbols.fillRange(0, _symbols.length, -1);
      return null;
    }
    if (cc >= OmcHostCcConstants.dataCcMin &&
        cc <= OmcHostCcConstants.dataCcMax) {
      if (_activeMarker < 0) return null;
      if ((v >>> 6) != (_activeMarker & 1)) return null;
      final index = cc - OmcHostCcConstants.dataCcMin;
      if (_symbols[index] < 0) _symbolCount++;
      _symbols[index] = v & 0x3F;
      return null;
    }
    if (cc == OmcHostCcConstants.endCc) {
      return _completeFrame(v);
    }
    return null;
  }

  OmcHostLaneEvent _completeFrame(int marker) {
    final expectedMarker = _activeMarker;
    final symbolCount = _symbolCount;
    _activeMarker = -1;
    _symbolCount = 0;

    if (expectedMarker != marker ||
        symbolCount != OmcHostCcConstants.symbolCount) {
      return OmcHostLaneLinkFeedback(
        OmcHostCcFraming.buildCcUmp(
          channel,
          OmcHostCcConstants.frameNackCc,
          marker,
          group: group,
        ),
      );
    }

    final frameBytes = OmcHostCcFraming.unpack12Symbols(_symbols);
    final header = frameBytes[0];
    final chunkLen = header & 0x07;
    final isFirst = (header & 0x08) != 0;
    final isLast = (header & 0x10) != 0;
    final txTag3 = (header >>> 5) & 0x07;

    if (chunkLen > OmcHostCcConstants.frameDataBytes ||
        frameBytes[8] != OmcHostCcFraming.crc8Atm(marker, frameBytes, 8)) {
      _abortAssembly();
      return OmcHostLaneLinkFeedback(
        OmcHostCcFraming.buildCcUmp(
          channel,
          OmcHostCcConstants.frameNackCc,
          marker,
          group: group,
        ),
      );
    }

    if (isFirst) {
      _assembling = true;
      _assemblyLength = 0;
      _activeTxTag3 = txTag3;
    } else if (!_assembling || txTag3 != _activeTxTag3) {
      _abortAssembly();
      return OmcHostLaneLinkFeedback(
        OmcHostCcFraming.buildCcUmp(
          channel,
          OmcHostCcConstants.frameNackCc,
          marker,
          group: group,
        ),
      );
    }

    if (_assemblyLength + chunkLen > OmcHostCodec.maxEnvelopeBytes) {
      _abortAssembly();
      return OmcHostLaneLinkFeedback(
        OmcHostCcFraming.buildCcUmp(
          channel,
          OmcHostCcConstants.frameNackCc,
          marker,
          group: group,
        ),
        decodeError: OmcHostDecodeError.tooLarge,
      );
    }

    for (var i = 0; i < chunkLen; i++) {
      _assembly[_assemblyLength++] = frameBytes[1 + i];
    }

    final ackUmp = OmcHostCcFraming.buildCcUmp(
      channel,
      OmcHostCcConstants.frameAckCc,
      marker,
      group: group,
    );
    if (!isLast) {
      return OmcHostLaneLinkFeedback(ackUmp);
    }

    final assembledLength = _assemblyLength;
    _abortAssembly();
    final decoded = OmcHostCodec.decodeEnvelope(
      Uint8List.sublistView(_assembly, 0, assembledLength),
    );
    if (!decoded.isOk) {
      return OmcHostLaneLinkFeedback(
        OmcHostCcFraming.buildCcUmp(
          channel,
          OmcHostCcConstants.frameNackCc,
          marker,
          group: group,
        ),
        decodeError: decoded.error,
      );
    }
    return OmcHostLaneEnvelopeReady(decoded.envelope!, ackUmp);
  }

  void _abortAssembly() {
    _assembling = false;
    _assemblyLength = 0;
  }
}

/// Validates 14-bit MSB/LSB CC pairs and discards stale or orphaned halves.
final class OmcHostHighResCcPairTracker {
  OmcHostHighResCcPairTracker({this.pairTimeoutMs = 40});

  /// Pan plus every extended MSB controller share one `channel x CC 0..31` table.
  static const int _pairCount = 16 * OmcHostCcConstants.extendedLsbOffset;

  final int pairTimeoutMs;
  final Int32List _pendingMsb = Int32List(_pairCount)
    ..fillRange(0, _pairCount, -1);
  final Int32List _pendingMsbAtMs = Int32List(_pairCount);

  int? consume({
    required int channel,
    required int cc,
    required int value7,
    required int nowMs,
  }) {
    const lsbOffset = OmcHostCcConstants.extendedLsbOffset;
    if (cc < 0 || cc >= lsbOffset * 2) return null;
    final v = value7 & 0x7F;
    final pair = ((channel & 0x0F) * lsbOffset) + (cc % lsbOffset);
    if (cc < lsbOffset) {
      _pendingMsb[pair] = v;
      _pendingMsbAtMs[pair] = nowMs;
      return null;
    }
    final msb = _pendingMsb[pair];
    final ageMs = nowMs - _pendingMsbAtMs[pair];
    _pendingMsb[pair] = -1;
    if (msb < 0 || ageMs < 0 || ageMs > pairTimeoutMs) {
      return null;
    }
    return (msb << 7) | v;
  }

  void reset() {
    _pendingMsb.fillRange(0, _pairCount, -1);
    _pendingMsbAtMs.fillRange(0, _pairCount, 0);
  }
}

/// Coalesces continuous 14-bit control updates while preserving immediate finals.
final class OmcHostContinuousCoalescer {
  OmcHostContinuousCoalescer({this.minIntervalMs = 8});

  final int minIntervalMs;
  final Map<int, int> _lastSentAtMs = <int, int>{};
  final Map<int, int> _pendingValues = <int, int>{};

  static int keyFor(OmcHostDomain domain, int slot, int paramIndex) =>
      ((domain.id & 0xFF) << 16) | ((slot & 0xFF) << 8) | (paramIndex & 0xFF);

  int? submit({
    required OmcHostDomain domain,
    required int slot,
    required int paramIndex,
    required int value14,
    required bool isFinal,
    required int nowMs,
  }) {
    final key = keyFor(domain, slot, paramIndex);
    final clamped = value14.clamp(0, 16383);
    if (isFinal) {
      _pendingValues.remove(key);
      _lastSentAtMs[key] = nowMs;
      return clamped;
    }
    final lastAt = _lastSentAtMs[key];
    if (lastAt == null || (nowMs - lastAt) >= minIntervalMs) {
      _pendingValues.remove(key);
      _lastSentAtMs[key] = nowMs;
      return clamped;
    }
    _pendingValues[key] = clamped;
    return null;
  }

  List<({int key, int value14})> drainDue(int nowMs) {
    if (_pendingValues.isEmpty) return const [];
    final flushed = <({int key, int value14})>[];
    final keysToRemove = <int>[];
    _pendingValues.forEach((key, value14) {
      final lastAt = _lastSentAtMs[key];
      if (lastAt == null || (nowMs - lastAt) >= minIntervalMs) {
        _lastSentAtMs[key] = nowMs;
        flushed.add((key: key, value14: value14));
        keysToRemove.add(key);
      }
    });
    for (final key in keysToRemove) {
      _pendingValues.remove(key);
    }
    return flushed;
  }

  void clear() {
    _lastSentAtMs.clear();
    _pendingValues.clear();
  }
}
