// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

import 'omc_host_capabilities.dart';

enum OmcHostLane { control, metadata }

enum OmcHostMessageType {
  hello(0x01, OmcHostLane.control),
  welcome(0x02, OmcHostLane.control),
  capabilities(0x03, OmcHostLane.control),
  snapshotRequest(0x04, OmcHostLane.metadata),
  snapshotBegin(0x05, OmcHostLane.metadata),
  stripState(0x06, OmcHostLane.metadata),
  parameterState(0x07, OmcHostLane.metadata),
  transportState(0x08, OmcHostLane.metadata),
  bankState(0x09, OmcHostLane.metadata),
  snapshotEnd(0x0A, OmcHostLane.metadata),
  delta(0x0B, OmcHostLane.metadata),
  gestureBegin(0x0C, OmcHostLane.control),
  gestureValue(0x0D, OmcHostLane.metadata),
  gestureEnd(0x0E, OmcHostLane.control),
  action(0x0F, OmcHostLane.control),
  ack(0x10, OmcHostLane.control),
  nack(0x11, OmcHostLane.control),
  ping(0x12, OmcHostLane.control),
  pong(0x13, OmcHostLane.control),
  goodbye(0x14, OmcHostLane.control);

  const OmcHostMessageType(this.id, this.defaultLane);

  final int id;
  final OmcHostLane defaultLane;

  static OmcHostMessageType? fromId(int id) {
    for (final value in values) {
      if (value.id == id) return value;
    }
    return null;
  }
}

enum OmcHostChannelType {
  unknown(0),
  audio(1),
  instrument(2),
  sampler(3),
  midi(4),
  group(5),
  fx(6),
  output(7);

  const OmcHostChannelType(this.id);
  final int id;

  static OmcHostChannelType fromId(int id) {
    for (final value in values) {
      if (value.id == id) return value;
    }
    return unknown;
  }
}

enum OmcHostDomain {
  mixer(0),
  quickControl(1),
  eq(2),
  send(3);

  const OmcHostDomain(this.id);
  final int id;

  static OmcHostDomain? fromId(int id) {
    for (final value in values) {
      if (value.id == id) return value;
    }
    return null;
  }
}

enum OmcHostValueAvailability {
  unknown(0),
  unavailable(1),
  disabled(2),
  available(3);

  const OmcHostValueAvailability(this.id);
  final int id;

  static OmcHostValueAvailability? fromId(int id) {
    for (final value in values) {
      if (value.id == id) return value;
    }
    return null;
  }
}

enum OmcHostDeltaKind {
  stripField(0),
  parameter(1),
  transport(2),
  bank(3);

  const OmcHostDeltaKind(this.id);
  final int id;

  static OmcHostDeltaKind? fromId(int id) {
    for (final value in values) {
      if (value.id == id) return value;
    }
    return null;
  }
}

enum OmcHostErrorCode {
  unspecified(0),
  unsupportedMajor(1),
  invalidSession(2),
  crcFailed(3),
  malformedFrame(4),
  payloadTooLarge(5),
  remappedTarget(6),
  automationWriteProtected(7),
  busy(8);

  const OmcHostErrorCode(this.id);
  final int id;

  static OmcHostErrorCode fromId(int id) {
    for (final value in values) {
      if (value.id == id) return value;
    }
    return unspecified;
  }
}

enum OmcHostAckStatus {
  applied(0),
  duplicate(1),
  ignored(2);

  const OmcHostAckStatus(this.id);
  final int id;

  static OmcHostAckStatus fromId(int id) {
    for (final value in values) {
      if (value.id == id) return value;
    }
    return applied;
  }
}

enum OmcHostGoodbyeReason {
  normal(0),
  routeChanged(1),
  incompatible(2),
  shutdown(3);

  const OmcHostGoodbyeReason(this.id);
  final int id;

  static OmcHostGoodbyeReason fromId(int id) {
    for (final value in values) {
      if (value.id == id) return value;
    }
    return normal;
  }
}

abstract final class OmcHostSnapshotScope {
  static const int mixer = 1 << 0;
  static const int transport = 1 << 1;
  static const int quickControls = 1 << 2;
  static const int eq = 1 << 3;
  static const int sends = 1 << 4;
  static const int all = 0xFF;
}

abstract final class OmcHostStripFlag {
  static const int mute = 1 << 0;
  static const int solo = 1 << 1;
  static const int record = 1 << 2;
  static const int monitor = 1 << 3;
  static const int listen = 1 << 4;
  static const int selected = 1 << 5;
  static const int automationRead = 1 << 6;
  static const int automationWrite = 1 << 7;
  static const int clip = 1 << 8;
  static const int editorOpen = 1 << 9;
  static const int instrumentOpen = 1 << 10;
}

abstract final class OmcHostTransportFlag {
  static const int playing = 1 << 0;
  static const int recording = 1 << 1;
  static const int cycle = 1 << 2;
  static const int metronome = 1 << 3;
}

sealed class OmcHostPayload {
  const OmcHostPayload();

  OmcHostMessageType get type;
}

final class OmcHelloPayload extends OmcHostPayload {
  const OmcHelloPayload({
    required this.clientMajor,
    required this.clientMinor,
    required this.requestedCapabilities,
    required this.clientName,
  });

  final int clientMajor;
  final int clientMinor;
  final int requestedCapabilities;
  final String clientName;

  @override
  OmcHostMessageType get type => OmcHostMessageType.hello;
}

final class OmcWelcomePayload extends OmcHostPayload {
  const OmcWelcomePayload({
    required this.hostMajor,
    required this.hostMinor,
    required this.assignedSessionId,
    required this.capabilities,
    required this.adapterName,
    required this.hostVersion,
  });

  final int hostMajor;
  final int hostMinor;
  final int assignedSessionId;
  final int capabilities;
  final String adapterName;
  final String hostVersion;

  @override
  OmcHostMessageType get type => OmcHostMessageType.welcome;
}

final class OmcCapabilitiesPayload extends OmcHostPayload {
  const OmcCapabilitiesPayload(this.capabilities);

  final OmcHostCapabilities capabilities;

  @override
  OmcHostMessageType get type => OmcHostMessageType.capabilities;
}

final class OmcSnapshotRequestPayload extends OmcHostPayload {
  const OmcSnapshotRequestPayload({
    this.scopeFlags = OmcHostSnapshotScope.all,
    this.reason = 0,
  });

  final int scopeFlags;
  final int reason;

  @override
  OmcHostMessageType get type => OmcHostMessageType.snapshotRequest;
}

final class OmcSnapshotBeginPayload extends OmcHostPayload {
  const OmcSnapshotBeginPayload({
    required this.revision,
    required this.stripCount,
    required this.scopeFlags,
  });

  final int revision;
  final int stripCount;
  final int scopeFlags;

  @override
  OmcHostMessageType get type => OmcHostMessageType.snapshotBegin;
}

final class OmcStripStatePayload extends OmcHostPayload {
  const OmcStripStatePayload({
    required this.revision,
    required this.slot,
    required this.present,
    this.channelType = OmcHostChannelType.unknown,
    this.mixerIndex = -1,
    this.availabilityMask = 0,
    this.flags = 0,
    this.colorRgba = 0,
    this.trackId = '',
    this.title = '',
    this.volume14 = 0,
    this.volumeDisplay = '',
    this.pan14 = 8192,
    this.panDisplay = '',
  });

  final int revision;
  final int slot;
  final bool present;
  final OmcHostChannelType channelType;
  final int mixerIndex;
  final int availabilityMask;
  final int flags;
  final int colorRgba;
  final String trackId;
  final String title;
  final int volume14;
  final String volumeDisplay;
  final int pan14;
  final String panDisplay;

  @override
  OmcHostMessageType get type => OmcHostMessageType.stripState;
}

final class OmcParameterStatePayload extends OmcHostPayload {
  const OmcParameterStatePayload({
    required this.revision,
    required this.domain,
    required this.slot,
    required this.paramIndex,
    required this.availability,
    required this.value14,
    required this.label,
    required this.display,
    required this.units,
  });

  final int revision;
  final OmcHostDomain domain;
  final int slot;
  final int paramIndex;
  final OmcHostValueAvailability availability;
  final int value14;
  final String label;
  final String display;
  final String units;

  @override
  OmcHostMessageType get type => OmcHostMessageType.parameterState;
}

final class OmcTransportStatePayload extends OmcHostPayload {
  const OmcTransportStatePayload({
    required this.revision,
    required this.flags,
    required this.bpmX100,
    required this.timeString,
    required this.timeFormat,
  });

  final int revision;
  final int flags;
  final int bpmX100;
  final String timeString;
  final String timeFormat;

  @override
  OmcHostMessageType get type => OmcHostMessageType.transportState;
}

final class OmcBankStatePayload extends OmcHostPayload {
  const OmcBankStatePayload({
    required this.revision,
    required this.bankOffset,
    required this.totalVisibleTracks,
    required this.followLocked,
    required this.selectedSlot,
    required this.selectedTrackId,
  });

  final int revision;
  final int bankOffset;
  final int totalVisibleTracks;
  final bool followLocked;
  final int selectedSlot;
  final String selectedTrackId;

  @override
  OmcHostMessageType get type => OmcHostMessageType.bankState;
}

final class OmcSnapshotEndPayload extends OmcHostPayload {
  const OmcSnapshotEndPayload({
    required this.revision,
    required this.itemCount,
  });

  final int revision;
  final int itemCount;

  @override
  OmcHostMessageType get type => OmcHostMessageType.snapshotEnd;
}

final class OmcDeltaPayload extends OmcHostPayload {
  const OmcDeltaPayload({
    required this.revision,
    required this.kind,
    required this.slot,
    required this.fieldOrParam,
    required this.availability,
    required this.value14,
    required this.text,
    required this.units,
  });

  final int revision;
  final OmcHostDeltaKind kind;
  final int slot;
  final int fieldOrParam;
  final OmcHostValueAvailability availability;
  final int value14;
  final String text;
  final String units;

  @override
  OmcHostMessageType get type => OmcHostMessageType.delta;
}

final class OmcGestureBeginPayload extends OmcHostPayload {
  const OmcGestureBeginPayload({
    required this.domain,
    required this.slot,
    required this.paramIndex,
    required this.targetId,
  });

  final OmcHostDomain domain;
  final int slot;
  final int paramIndex;
  final String targetId;

  @override
  OmcHostMessageType get type => OmcHostMessageType.gestureBegin;
}

final class OmcGestureValuePayload extends OmcHostPayload {
  const OmcGestureValuePayload({
    required this.domain,
    required this.slot,
    required this.paramIndex,
    required this.value14,
    required this.revision,
  });

  final OmcHostDomain domain;
  final int slot;
  final int paramIndex;
  final int value14;
  final int revision;

  @override
  OmcHostMessageType get type => OmcHostMessageType.gestureValue;
}

final class OmcGestureEndPayload extends OmcHostPayload {
  const OmcGestureEndPayload({
    required this.domain,
    required this.slot,
    required this.paramIndex,
    required this.finalValue14,
    required this.cancelled,
  });

  final OmcHostDomain domain;
  final int slot;
  final int paramIndex;
  final int finalValue14;
  final bool cancelled;

  @override
  OmcHostMessageType get type => OmcHostMessageType.gestureEnd;
}

final class OmcActionPayload extends OmcHostPayload {
  const OmcActionPayload({
    required this.actionCode,
    required this.slot,
    required this.paramIndex,
    required this.arg,
    required this.targetId,
  });

  final int actionCode;
  final int slot;
  final int paramIndex;
  final int arg;
  final String targetId;

  @override
  OmcHostMessageType get type => OmcHostMessageType.action;
}

final class OmcAckPayload extends OmcHostPayload {
  const OmcAckPayload({
    required this.ackedSequence,
    required this.ackedType,
    this.status = OmcHostAckStatus.applied,
  });

  final int ackedSequence;
  final OmcHostMessageType ackedType;
  final OmcHostAckStatus status;

  @override
  OmcHostMessageType get type => OmcHostMessageType.ack;
}

final class OmcNackPayload extends OmcHostPayload {
  const OmcNackPayload({
    required this.nackedSequence,
    required this.nackedTypeId,
    required this.errorCode,
    required this.detail,
  });

  final int nackedSequence;
  final int nackedTypeId;
  final OmcHostErrorCode errorCode;
  final String detail;

  @override
  OmcHostMessageType get type => OmcHostMessageType.nack;
}

final class OmcPingPayload extends OmcHostPayload {
  const OmcPingPayload(this.nonce);

  final int nonce;

  @override
  OmcHostMessageType get type => OmcHostMessageType.ping;
}

final class OmcPongPayload extends OmcHostPayload {
  const OmcPongPayload({required this.nonce, required this.uptimeMs});

  final int nonce;
  final int uptimeMs;

  @override
  OmcHostMessageType get type => OmcHostMessageType.pong;
}

final class OmcGoodbyePayload extends OmcHostPayload {
  const OmcGoodbyePayload(this.reason);

  final OmcHostGoodbyeReason reason;

  @override
  OmcHostMessageType get type => OmcHostMessageType.goodbye;
}

/// Complete validated OMC-HP message envelope.
final class OmcHostEnvelope {
  const OmcHostEnvelope({
    this.version = OmcHostVersion.current,
    required this.sessionId,
    required this.sequence,
    this.fragmentIndex = 0,
    this.fragmentCount = 1,
    required this.payload,
  });

  final OmcHostVersion version;
  final int sessionId;
  final int sequence;
  final int fragmentIndex;
  final int fragmentCount;
  final OmcHostPayload payload;

  OmcHostMessageType get type => payload.type;
}
