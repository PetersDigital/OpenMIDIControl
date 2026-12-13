// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

import 'dart:convert';
import 'dart:typed_data';

import 'omc_host_capabilities.dart';
import 'omc_host_message.dart';

enum OmcHostDecodeError {
  tooShort,
  tooLarge,
  crcMismatch,
  unsupportedMajor,
  invalidType,
  invalidFragment,
  invalidLength,
  invalidUtf8,
  malformedBody,
}

final class OmcHostDecodeResult {
  const OmcHostDecodeResult.ok(this.envelope) : error = null;
  const OmcHostDecodeResult.err(this.error) : envelope = null;

  final OmcHostEnvelope? envelope;
  final OmcHostDecodeError? error;

  bool get isOk => envelope != null;
}

/// Pure-Dart binary codec for OMC-HP v1 envelopes (up to 4096 bytes).
abstract final class OmcHostCodec {
  static const int maxEnvelopeBytes = 4096;
  static const int headerBytes = 10;
  static const int crcBytes = 2;
  static const int maxBodyBytes = maxEnvelopeBytes - headerBytes - crcBytes;

  /// CRC-16/CCITT-FALSE (poly 0x1021, init 0xFFFF, check("123456789") == 0x29B1).
  static int crc16CcittFalse(List<int> bytes, [int start = 0, int? end]) {
    final limit = end ?? bytes.length;
    var crc = 0xFFFF;
    for (var i = start; i < limit; i++) {
      crc ^= (bytes[i] & 0xFF) << 8;
      for (var bit = 0; bit < 8; bit++) {
        crc = (crc & 0x8000) != 0 ? ((crc << 1) ^ 0x1021) : (crc << 1);
        crc &= 0xFFFF;
      }
    }
    return crc;
  }

  static Uint8List encodeEnvelope(OmcHostEnvelope envelope) {
    if (envelope.sessionId < 0 || envelope.sessionId > 0xFFFF) {
      throw RangeError.range(envelope.sessionId, 0, 0xFFFF, 'sessionId');
    }
    if (envelope.sequence < 0 || envelope.sequence > 0xFFFF) {
      throw RangeError.range(envelope.sequence, 0, 0xFFFF, 'sequence');
    }
    if (envelope.fragmentCount < 1 ||
        envelope.fragmentCount > 255 ||
        envelope.fragmentIndex < 0 ||
        envelope.fragmentIndex >= envelope.fragmentCount) {
      throw RangeError('Invalid fragment bounds');
    }

    final writer = _ByteWriter();
    _writeBody(writer, envelope.payload);
    final body = writer.bytes;
    if (body.length > maxBodyBytes) {
      throw RangeError.range(body.length, 0, maxBodyBytes, 'bodyLength');
    }

    final totalLength = headerBytes + body.length + crcBytes;
    final out = Uint8List(totalLength);
    out[0] = envelope.version.encoded;
    out[1] = envelope.type.id;
    out[2] = (envelope.sessionId >>> 8) & 0xFF;
    out[3] = envelope.sessionId & 0xFF;
    out[4] = (envelope.sequence >>> 8) & 0xFF;
    out[5] = envelope.sequence & 0xFF;
    out[6] = envelope.fragmentIndex & 0xFF;
    out[7] = envelope.fragmentCount & 0xFF;
    out[8] = (body.length >>> 8) & 0xFF;
    out[9] = body.length & 0xFF;
    out.setRange(headerBytes, headerBytes + body.length, body);

    final crc = crc16CcittFalse(out, 0, headerBytes + body.length);
    out[headerBytes + body.length] = (crc >>> 8) & 0xFF;
    out[headerBytes + body.length + 1] = crc & 0xFF;
    return out;
  }

  static OmcHostDecodeResult decodeEnvelope(List<int> bytes) {
    if (bytes.length < headerBytes + crcBytes) {
      return const OmcHostDecodeResult.err(OmcHostDecodeError.tooShort);
    }
    if (bytes.length > maxEnvelopeBytes) {
      return const OmcHostDecodeResult.err(OmcHostDecodeError.tooLarge);
    }

    final bodyLength = ((bytes[8] & 0xFF) << 8) | (bytes[9] & 0xFF);
    if (headerBytes + bodyLength + crcBytes != bytes.length) {
      return const OmcHostDecodeResult.err(OmcHostDecodeError.invalidLength);
    }

    final expectedCrc = crc16CcittFalse(bytes, 0, headerBytes + bodyLength);
    final actualCrc =
        ((bytes[headerBytes + bodyLength] & 0xFF) << 8) |
        (bytes[headerBytes + bodyLength + 1] & 0xFF);
    if (expectedCrc != actualCrc) {
      return const OmcHostDecodeResult.err(OmcHostDecodeError.crcMismatch);
    }

    final version = OmcHostVersion.fromByte(bytes[0] & 0xFF);
    if (!version.isCompatibleWith(OmcHostVersion.current)) {
      return const OmcHostDecodeResult.err(OmcHostDecodeError.unsupportedMajor);
    }

    final type = OmcHostMessageType.fromId(bytes[1] & 0xFF);
    if (type == null) {
      return const OmcHostDecodeResult.err(OmcHostDecodeError.invalidType);
    }

    final sessionId = ((bytes[2] & 0xFF) << 8) | (bytes[3] & 0xFF);
    final sequence = ((bytes[4] & 0xFF) << 8) | (bytes[5] & 0xFF);
    final fragmentIndex = bytes[6] & 0xFF;
    final fragmentCount = bytes[7] & 0xFF;
    if (fragmentCount < 1 || fragmentIndex >= fragmentCount) {
      return const OmcHostDecodeResult.err(OmcHostDecodeError.invalidFragment);
    }

    final reader = _ByteReader(bytes, headerBytes, headerBytes + bodyLength);
    try {
      final payload = _readBody(reader, type);
      if (payload == null || !reader.isAtEnd) {
        return const OmcHostDecodeResult.err(OmcHostDecodeError.malformedBody);
      }
      return OmcHostDecodeResult.ok(
        OmcHostEnvelope(
          version: version,
          sessionId: sessionId,
          sequence: sequence,
          fragmentIndex: fragmentIndex,
          fragmentCount: fragmentCount,
          payload: payload,
        ),
      );
    } on FormatException {
      return const OmcHostDecodeResult.err(OmcHostDecodeError.invalidUtf8);
    } on RangeError {
      return const OmcHostDecodeResult.err(OmcHostDecodeError.malformedBody);
    }
  }

  static void _writeBody(_ByteWriter w, OmcHostPayload payload) {
    switch (payload) {
      case OmcHelloPayload():
        w
          ..u8(payload.clientMajor)
          ..u8(payload.clientMinor)
          ..u32(payload.requestedCapabilities)
          ..str8(payload.clientName);
      case OmcWelcomePayload():
        w
          ..u8(payload.hostMajor)
          ..u8(payload.hostMinor)
          ..u16(payload.assignedSessionId)
          ..u32(payload.capabilities)
          ..str8(payload.adapterName)
          ..str8(payload.hostVersion);
      case OmcCapabilitiesPayload(:final capabilities):
        w
          ..u32(capabilities.mask)
          ..u8(capabilities.stripCount)
          ..u8(capabilities.quickControlCount)
          ..u8(capabilities.eqBandCount)
          ..u8(capabilities.sendCount);
      case OmcSnapshotRequestPayload():
        w
          ..u8(payload.scopeFlags)
          ..u8(payload.reason);
      case OmcSnapshotBeginPayload():
        w
          ..u32(payload.revision)
          ..u8(payload.stripCount)
          ..u8(payload.scopeFlags);
      case OmcStripStatePayload():
        w
          ..u32(payload.revision)
          ..u8(payload.slot)
          ..u8(payload.present ? 1 : 0);
        if (payload.present) {
          w
            ..u8(payload.channelType.id)
            ..i16(payload.mixerIndex)
            ..u16(payload.availabilityMask)
            ..u16(payload.flags)
            ..u32(payload.colorRgba)
            ..str8(payload.trackId)
            ..str8(payload.title)
            ..u16(payload.volume14)
            ..str8(payload.volumeDisplay)
            ..u16(payload.pan14)
            ..str8(payload.panDisplay);
        }
      case OmcParameterStatePayload():
        w
          ..u32(payload.revision)
          ..u8(payload.domain.id)
          ..u8(payload.slot)
          ..u8(payload.paramIndex)
          ..u8(payload.availability.id)
          ..u16(payload.value14)
          ..str8(payload.label)
          ..str8(payload.display)
          ..str8(payload.units);
      case OmcTransportStatePayload():
        w
          ..u32(payload.revision)
          ..u8(payload.flags)
          ..u32(payload.bpmX100)
          ..str8(payload.timeString)
          ..str8(payload.timeFormat);
      case OmcBankStatePayload():
        w
          ..u32(payload.revision)
          ..u16(payload.bankOffset)
          ..u16(payload.totalVisibleTracks)
          ..u8(payload.followLocked ? 1 : 0)
          ..i8(payload.selectedSlot)
          ..str8(payload.selectedTrackId);
      case OmcSnapshotEndPayload():
        w
          ..u32(payload.revision)
          ..u16(payload.itemCount);
      case OmcDeltaPayload():
        w
          ..u32(payload.revision)
          ..u8(payload.kind.id)
          ..u8(payload.slot)
          ..u8(payload.fieldOrParam)
          ..u8(payload.availability.id)
          ..u16(payload.value14)
          ..str8(payload.text)
          ..str8(payload.units);
      case OmcGestureBeginPayload():
        w
          ..u8(payload.domain.id)
          ..u8(payload.slot)
          ..u8(payload.paramIndex)
          ..str8(payload.targetId);
      case OmcGestureValuePayload():
        w
          ..u8(payload.domain.id)
          ..u8(payload.slot)
          ..u8(payload.paramIndex)
          ..u16(payload.value14)
          ..u16(payload.revision);
      case OmcGestureEndPayload():
        w
          ..u8(payload.domain.id)
          ..u8(payload.slot)
          ..u8(payload.paramIndex)
          ..u16(payload.finalValue14)
          ..u8(payload.cancelled ? 1 : 0);
      case OmcActionPayload():
        w
          ..u8(payload.actionCode)
          ..u8(payload.slot)
          ..u8(payload.paramIndex)
          ..i16(payload.arg)
          ..str8(payload.targetId);
      case OmcAckPayload():
        w
          ..u16(payload.ackedSequence)
          ..u8(payload.ackedType.id)
          ..u8(payload.status.id);
      case OmcNackPayload():
        w
          ..u16(payload.nackedSequence)
          ..u8(payload.nackedTypeId)
          ..u8(payload.errorCode.id)
          ..str8(payload.detail);
      case OmcPingPayload():
        w.u32(payload.nonce);
      case OmcPongPayload():
        w
          ..u32(payload.nonce)
          ..u32(payload.uptimeMs);
      case OmcGoodbyePayload():
        w.u8(payload.reason.id);
    }
  }

  static OmcHostPayload? _readBody(_ByteReader r, OmcHostMessageType type) {
    switch (type) {
      case OmcHostMessageType.hello:
        return OmcHelloPayload(
          clientMajor: r.u8(),
          clientMinor: r.u8(),
          requestedCapabilities: r.u32(),
          clientName: r.str8(),
        );
      case OmcHostMessageType.welcome:
        return OmcWelcomePayload(
          hostMajor: r.u8(),
          hostMinor: r.u8(),
          assignedSessionId: r.u16(),
          capabilities: r.u32(),
          adapterName: r.str8(),
          hostVersion: r.str8(),
        );
      case OmcHostMessageType.capabilities:
        return OmcCapabilitiesPayload(
          OmcHostCapabilities(
            mask: r.u32(),
            stripCount: r.u8(),
            quickControlCount: r.u8(),
            eqBandCount: r.u8(),
            sendCount: r.u8(),
          ),
        );
      case OmcHostMessageType.snapshotRequest:
        return OmcSnapshotRequestPayload(scopeFlags: r.u8(), reason: r.u8());
      case OmcHostMessageType.snapshotBegin:
        return OmcSnapshotBeginPayload(
          revision: r.u32(),
          stripCount: r.u8(),
          scopeFlags: r.u8(),
        );
      case OmcHostMessageType.stripState:
        final revision = r.u32();
        final slot = r.u8();
        final presentByte = r.u8();
        if (presentByte != 0 && presentByte != 1) return null;
        if (presentByte == 0) {
          return OmcStripStatePayload(
            revision: revision,
            slot: slot,
            present: false,
          );
        }
        return OmcStripStatePayload(
          revision: revision,
          slot: slot,
          present: true,
          channelType: OmcHostChannelType.fromId(r.u8()),
          mixerIndex: r.i16(),
          availabilityMask: r.u16(),
          flags: r.u16(),
          colorRgba: r.u32(),
          trackId: r.str8(),
          title: r.str8(),
          volume14: r.u16(),
          volumeDisplay: r.str8(),
          pan14: r.u16(),
          panDisplay: r.str8(),
        );
      case OmcHostMessageType.parameterState:
        final revision = r.u32();
        final domain = OmcHostDomain.fromId(r.u8());
        final slot = r.u8();
        final paramIndex = r.u8();
        final availability = OmcHostValueAvailability.fromId(r.u8());
        if (domain == null || availability == null) return null;
        return OmcParameterStatePayload(
          revision: revision,
          domain: domain,
          slot: slot,
          paramIndex: paramIndex,
          availability: availability,
          value14: r.u16(),
          label: r.str8(),
          display: r.str8(),
          units: r.str8(),
        );
      case OmcHostMessageType.transportState:
        return OmcTransportStatePayload(
          revision: r.u32(),
          flags: r.u8(),
          bpmX100: r.u32(),
          timeString: r.str8(),
          timeFormat: r.str8(),
        );
      case OmcHostMessageType.bankState:
        final revision = r.u32();
        final bankOffset = r.u16();
        final totalVisibleTracks = r.u16();
        final followByte = r.u8();
        if (followByte != 0 && followByte != 1) return null;
        return OmcBankStatePayload(
          revision: revision,
          bankOffset: bankOffset,
          totalVisibleTracks: totalVisibleTracks,
          followLocked: followByte == 1,
          selectedSlot: r.i8(),
          selectedTrackId: r.str8(),
        );
      case OmcHostMessageType.snapshotEnd:
        return OmcSnapshotEndPayload(revision: r.u32(), itemCount: r.u16());
      case OmcHostMessageType.delta:
        final revision = r.u32();
        final kind = OmcHostDeltaKind.fromId(r.u8());
        final slot = r.u8();
        final fieldOrParam = r.u8();
        final availability = OmcHostValueAvailability.fromId(r.u8());
        if (kind == null || availability == null) return null;
        return OmcDeltaPayload(
          revision: revision,
          kind: kind,
          slot: slot,
          fieldOrParam: fieldOrParam,
          availability: availability,
          value14: r.u16(),
          text: r.str8(),
          units: r.str8(),
        );
      case OmcHostMessageType.gestureBegin:
        final domain = OmcHostDomain.fromId(r.u8());
        if (domain == null) return null;
        return OmcGestureBeginPayload(
          domain: domain,
          slot: r.u8(),
          paramIndex: r.u8(),
          targetId: r.str8(),
        );
      case OmcHostMessageType.gestureValue:
        final domain = OmcHostDomain.fromId(r.u8());
        if (domain == null) return null;
        return OmcGestureValuePayload(
          domain: domain,
          slot: r.u8(),
          paramIndex: r.u8(),
          value14: r.u16(),
          revision: r.u16(),
        );
      case OmcHostMessageType.gestureEnd:
        final domain = OmcHostDomain.fromId(r.u8());
        if (domain == null) return null;
        final slot = r.u8();
        final paramIndex = r.u8();
        final finalValue14 = r.u16();
        final cancelledByte = r.u8();
        if (cancelledByte != 0 && cancelledByte != 1) return null;
        return OmcGestureEndPayload(
          domain: domain,
          slot: slot,
          paramIndex: paramIndex,
          finalValue14: finalValue14,
          cancelled: cancelledByte == 1,
        );
      case OmcHostMessageType.action:
        return OmcActionPayload(
          actionCode: r.u8(),
          slot: r.u8(),
          paramIndex: r.u8(),
          arg: r.i16(),
          targetId: r.str8(),
        );
      case OmcHostMessageType.ack:
        final ackedSeq = r.u16();
        final ackedType = OmcHostMessageType.fromId(r.u8());
        if (ackedType == null) return null;
        return OmcAckPayload(
          ackedSequence: ackedSeq,
          ackedType: ackedType,
          status: OmcHostAckStatus.fromId(r.u8()),
        );
      case OmcHostMessageType.nack:
        return OmcNackPayload(
          nackedSequence: r.u16(),
          nackedTypeId: r.u8(),
          errorCode: OmcHostErrorCode.fromId(r.u8()),
          detail: r.str8(),
        );
      case OmcHostMessageType.ping:
        return OmcPingPayload(r.u32());
      case OmcHostMessageType.pong:
        return OmcPongPayload(nonce: r.u32(), uptimeMs: r.u32());
      case OmcHostMessageType.goodbye:
        return OmcGoodbyePayload(OmcHostGoodbyeReason.fromId(r.u8()));
    }
  }
}

final class _ByteWriter {
  final BytesBuilder _builder = BytesBuilder(copy: false);

  Uint8List get bytes => _builder.toBytes();

  void u8(int v) => _builder.addByte(v & 0xFF);

  void i8(int v) => _builder.addByte(v & 0xFF);

  void u16(int v) {
    _builder
      ..addByte((v >>> 8) & 0xFF)
      ..addByte(v & 0xFF);
  }

  void i16(int v) => u16(v & 0xFFFF);

  void u32(int v) {
    _builder
      ..addByte((v >>> 24) & 0xFF)
      ..addByte((v >>> 16) & 0xFF)
      ..addByte((v >>> 8) & 0xFF)
      ..addByte(v & 0xFF);
  }

  void str8(String value) {
    final encoded = utf8.encode(value);
    if (encoded.length > 255) {
      throw RangeError.range(encoded.length, 0, 255, 'str8');
    }
    u8(encoded.length);
    _builder.add(encoded);
  }
}

final class _ByteReader {
  _ByteReader(this._bytes, this._offset, this._end);

  final List<int> _bytes;
  int _offset;
  final int _end;

  bool get isAtEnd => _offset == _end;

  void _require(int count) {
    if (_offset + count > _end) {
      throw RangeError('Truncated body');
    }
  }

  int u8() {
    _require(1);
    return _bytes[_offset++] & 0xFF;
  }

  int i8() {
    final v = u8();
    return v >= 0x80 ? v - 0x100 : v;
  }

  int u16() {
    _require(2);
    final v = ((_bytes[_offset] & 0xFF) << 8) | (_bytes[_offset + 1] & 0xFF);
    _offset += 2;
    return v;
  }

  int i16() {
    final v = u16();
    return v >= 0x8000 ? v - 0x10000 : v;
  }

  int u32() {
    _require(4);
    final v =
        ((_bytes[_offset] & 0xFF) << 24) |
        ((_bytes[_offset + 1] & 0xFF) << 16) |
        ((_bytes[_offset + 2] & 0xFF) << 8) |
        (_bytes[_offset + 3] & 0xFF);
    _offset += 4;
    return v;
  }

  String str8() {
    final length = u8();
    _require(length);
    final slice = _bytes.sublist(_offset, _offset + length);
    _offset += length;
    return utf8.decode(slice, allowMalformed: false);
  }
}
