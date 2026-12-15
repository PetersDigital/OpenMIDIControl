// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

import 'dart:collection';
import 'dart:typed_data';

import 'omc_host_capabilities.dart';
import 'omc_host_cc_transport.dart';
import 'omc_host_codec.dart';
import 'omc_host_message.dart';

enum OmcHostSessionLifecycle { idle, negotiating, ready, incompatible, closed }

final class OmcHostPendingTx {
  OmcHostPendingTx({
    required this.envelope,
    required this.frames,
    required this.sentAtMs,
    required this.attempts,
    required this.lane,
  });

  final OmcHostEnvelope envelope;
  final List<List<int>> frames;
  int sentAtMs;
  int attempts;
  final OmcHostLane lane;
}

sealed class OmcHostSessionEvent {
  const OmcHostSessionEvent();
}

final class OmcHostSessionEstablished extends OmcHostSessionEvent {
  const OmcHostSessionEstablished({
    required this.sessionId,
    required this.capabilities,
    required this.adapterName,
    required this.hostVersion,
    this.protocolVersion = OmcHostVersion.current,
  });

  final int sessionId;
  final OmcHostCapabilities capabilities;
  final String adapterName;
  final String hostVersion;
  final OmcHostVersion protocolVersion;
}

final class OmcHostSessionIncompatible extends OmcHostSessionEvent {
  const OmcHostSessionIncompatible(this.detail);

  final String detail;
}

final class OmcHostInboundAccepted extends OmcHostSessionEvent {
  const OmcHostInboundAccepted(this.envelope, {required this.duplicate});

  final OmcHostEnvelope envelope;
  final bool duplicate;
}

final class OmcHostAckReceived extends OmcHostSessionEvent {
  const OmcHostAckReceived(this.ack);

  final OmcAckPayload ack;
}

final class OmcHostNackReceived extends OmcHostSessionEvent {
  const OmcHostNackReceived(this.nack);

  final OmcNackPayload nack;
}

final class OmcHostRetryExhausted extends OmcHostSessionEvent {
  const OmcHostRetryExhausted(this.envelope, this.lane);

  final OmcHostEnvelope envelope;
  final OmcHostLane lane;
}

final class OmcHostStaleDropped extends OmcHostSessionEvent {
  const OmcHostStaleDropped(this.reason);

  final String reason;
}

/// Manages session IDs, 16-bit sequence wrapping, deduplication, and lane scheduling.
final class OmcHostSession {
  OmcHostSession({
    this.maxAttempts = 3,
    this.baseRetryMs = 250,
    this.dedupWindow = 128,
  });

  final int maxAttempts;
  final int baseRetryMs;
  final int dedupWindow;

  OmcHostSessionLifecycle _lifecycle = OmcHostSessionLifecycle.idle;
  int _sessionId = 0;
  int _nextSequence = 0;
  int _nextControlMarker = 1;
  int _nextMetadataMarker = 1;
  int _txTag3 = 0;
  OmcHostCapabilities? _capabilities;

  final Queue<OmcHostEnvelope> _controlQueue = Queue<OmcHostEnvelope>();
  final Queue<OmcHostEnvelope> _metadataQueue = Queue<OmcHostEnvelope>();
  final Map<OmcHostLane, OmcHostPendingTx> _inflight =
      <OmcHostLane, OmcHostPendingTx>{};
  final Queue<int> _seenControlKeys = Queue<int>();
  final Set<int> _seenControlKeySet = <int>{};

  OmcHostSessionLifecycle get lifecycle => _lifecycle;
  int get sessionId => _sessionId;
  OmcHostCapabilities? get capabilities => _capabilities;

  /// Messages sent again because the host did not confirm them.
  int get resends => _resends;
  int _resends = 0;
  bool hasInflight(OmcHostLane lane) => _inflight.containsKey(lane);

  static bool isSequenceNewer(int candidate, int reference) {
    final diff = (candidate - reference) & 0xFFFF;
    return diff > 0 && diff < 0x8000;
  }

  int allocateSequence() {
    final seq = _nextSequence;
    _nextSequence = (_nextSequence + 1) & 0xFFFF;
    return seq;
  }

  /// Starts or replaces a session handshake.
  List<int> beginHandshake({
    required String clientName,
    int requestedCapabilities = 0x1FFF,
    required int nowMs,
    int group = 0,
  }) {
    reset();
    _lifecycle = OmcHostSessionLifecycle.negotiating;
    final envelope = OmcHostEnvelope(
      sessionId: 0,
      sequence: allocateSequence(),
      payload: OmcHelloPayload(
        clientMajor: OmcHostVersion.current.major,
        clientMinor: OmcHostVersion.current.minor,
        requestedCapabilities: requestedCapabilities,
        clientName: clientName,
      ),
    );
    _controlQueue.add(envelope);
    return drainOutboundUmp(nowMs, group: group);
  }

  /// Enqueues an outgoing reliable message. Immediate releases preempt queues.
  void enqueue(OmcHostPayload payload, {bool immediatePreempt = false}) {
    final envelope = OmcHostEnvelope(
      sessionId: _sessionId,
      sequence: allocateSequence(),
      payload: payload,
    );
    if (payload is OmcSnapshotRequestPayload) {
      if (_inflight[OmcHostLane.metadata]?.envelope.type ==
          OmcHostMessageType.snapshotRequest) {
        _inflight.remove(OmcHostLane.metadata);
      }
      _metadataQueue.removeWhere(
        (pending) => pending.type == OmcHostMessageType.snapshotRequest,
      );
    } else if (payload is OmcPingPayload) {
      if (_inflight[OmcHostLane.control]?.envelope.type ==
          OmcHostMessageType.ping) {
        _inflight.remove(OmcHostLane.control);
      }
      _controlQueue.removeWhere(
        (pending) => pending.type == OmcHostMessageType.ping,
      );
    } else if (payload is OmcGestureBeginPayload) {
      // A repeat of the previous release must not end this new touch.
      _controlQueue.removeWhere(
        (pending) =>
            pending.type == OmcHostMessageType.gestureEnd &&
            _gestureTarget(pending.payload) == _gestureTarget(payload),
      );
    }
    if (payload.type.defaultLane == OmcHostLane.control) {
      if (immediatePreempt) {
        _controlQueue.addFirst(envelope);
      } else {
        _controlQueue.addLast(envelope);
      }
    } else {
      _metadataQueue.addLast(envelope);
    }
  }

  /// Encodes and immediately emits a `GESTURE_END` frame without waiting on metadata.
  List<int> flushImmediateRelease({
    required OmcHostDomain domain,
    required int slot,
    required int paramIndex,
    required int finalValue14,
    bool cancelled = false,
    required int nowMs,
    int group = 0,
  }) => _flushImmediate(
    OmcGestureEndPayload(
      domain: domain,
      slot: slot,
      paramIndex: paramIndex,
      finalValue14: finalValue14.clamp(0, 16383),
      cancelled: cancelled,
    ),
    // This release also ends any touch the host has not confirmed yet. Sending
    // that touch later would leave the host control held.
    supersedes: OmcHostMessageType.gestureBegin,
    nowMs: nowMs,
    group: group,
  );

  /// Emits a `GESTURE_BEGIN` at once. Queued behind an unconfirmed message,
  /// the touch reached the host late, and the host echoed the moving control.
  List<int> flushImmediateTouch({
    required OmcHostDomain domain,
    required int slot,
    required int paramIndex,
    required String targetId,
    required int nowMs,
    int group = 0,
  }) => _flushImmediate(
    OmcGestureBeginPayload(
      domain: domain,
      slot: slot,
      paramIndex: paramIndex,
      targetId: targetId,
    ),
    // A repeat of an earlier release of this control would end the new touch.
    supersedes: OmcHostMessageType.gestureEnd,
    nowMs: nowMs,
    group: group,
  );

  List<int> _flushImmediate(
    OmcHostPayload payload, {
    required OmcHostMessageType supersedes,
    required int nowMs,
    required int group,
  }) {
    final envelope = OmcHostEnvelope(
      sessionId: _sessionId,
      sequence: allocateSequence(),
      payload: payload,
    );
    final encoded = OmcHostCodec.encodeEnvelope(envelope);
    final result = OmcHostCcFraming.encodeEnvelopeFrames(
      encoded,
      channel: OmcHostCcConstants.controlChannel,
      startMarker: _nextControlMarker,
      txTag3: _txTag3,
      group: group,
    );
    _nextControlMarker = result.nextMarker;
    _txTag3 = (_txTag3 + 1) & 0x07;
    final target = _gestureTarget(payload);
    bool isSuperseded(OmcHostEnvelope other) =>
        other.type == supersedes && _gestureTarget(other.payload) == target;
    _controlQueue.removeWhere(isSuperseded);
    // The message goes out at once; anything else still unconfirmed is repeated
    // after it. The host ignores repeats it has already applied.
    final displaced = _inflight[OmcHostLane.control]?.envelope;
    if (displaced != null &&
        _isRepeatedAfterImmediate(displaced.type) &&
        !isSuperseded(displaced)) {
      _controlQueue.addFirst(displaced);
    }
    _inflight[OmcHostLane.control] = OmcHostPendingTx(
      envelope: envelope,
      frames: result.frames,
      sentAtMs: nowMs,
      attempts: 1,
      lane: OmcHostLane.control,
    );
    return [for (final frame in result.frames) ...frame];
  }

  static (OmcHostDomain, int, int)? _gestureTarget(OmcHostPayload payload) =>
      switch (payload) {
        OmcGestureBeginPayload(:final domain, :final slot, :final paramIndex) ||
        OmcGestureEndPayload(
          :final domain,
          :final slot,
          :final paramIndex,
        ) => (domain, slot, paramIndex),
        _ => null,
      };

  static bool _isRepeatedAfterImmediate(OmcHostMessageType type) =>
      type == OmcHostMessageType.gestureBegin ||
      type == OmcHostMessageType.gestureEnd ||
      type == OmcHostMessageType.action;

  /// Restarts the retry clock once [lane]'s frames have actually been sent.
  void markLaneSent(OmcHostLane lane, int nowMs) =>
      _inflight[lane]?.sentAtMs = nowMs;

  /// Drains at most one outstanding message per lane (Control prioritized first).
  List<int> drainOutboundUmp(int nowMs, {int group = 0}) {
    final out = <int>[];
    _drainLane(OmcHostLane.control, _controlQueue, nowMs, group, out);
    _drainLane(OmcHostLane.metadata, _metadataQueue, nowMs, group, out);
    return out;
  }

  void _drainLane(
    OmcHostLane lane,
    Queue<OmcHostEnvelope> queue,
    int nowMs,
    int group,
    List<int> out,
  ) {
    if (_inflight.containsKey(lane) || queue.isEmpty) return;
    final envelope = queue.removeFirst();
    final bytes = OmcHostCodec.encodeEnvelope(envelope);
    final startMarker = lane == OmcHostLane.control
        ? _nextControlMarker
        : _nextMetadataMarker;
    final encoded = OmcHostCcFraming.encodeEnvelopeFrames(
      bytes,
      channel: OmcHostCcConstants.channelForLane(lane),
      startMarker: startMarker,
      txTag3: _txTag3,
      group: group,
    );
    if (lane == OmcHostLane.control) {
      _nextControlMarker = encoded.nextMarker;
    } else {
      _nextMetadataMarker = encoded.nextMarker;
    }
    _txTag3 = (_txTag3 + 1) & 0x07;
    _inflight[lane] = OmcHostPendingTx(
      envelope: envelope,
      frames: encoded.frames,
      sentAtMs: nowMs,
      attempts: 1,
      lane: lane,
    );
    for (final frame in encoded.frames) {
      out.addAll(frame);
    }
  }

  /// Handles inbound decoded [envelope] and emits session events + optional ACK bytes.
  ({List<OmcHostSessionEvent> events, Uint8List? replyEnvelopeBytes})
  handleInbound(OmcHostEnvelope envelope) {
    final events = <OmcHostSessionEvent>[];
    final payload = envelope.payload;

    if (payload is OmcWelcomePayload) {
      if (payload.hostMajor != OmcHostVersion.current.major) {
        _lifecycle = OmcHostSessionLifecycle.incompatible;
        events.add(
          OmcHostSessionIncompatible(
            'Unsupported host major ${payload.hostMajor}',
          ),
        );
        return (events: events, replyEnvelopeBytes: null);
      }
      _replaceSession(payload.assignedSessionId);
      _capabilities = OmcHostCapabilities(mask: payload.capabilities);
      _lifecycle = OmcHostSessionLifecycle.ready;
      events.add(
        OmcHostSessionEstablished(
          sessionId: _sessionId,
          capabilities: _capabilities!,
          adapterName: payload.adapterName,
          hostVersion: payload.hostVersion,
          protocolVersion: OmcHostVersion(payload.hostMajor, payload.hostMinor),
        ),
      );
      return (events: events, replyEnvelopeBytes: null);
    }

    if (payload is OmcNackPayload &&
        payload.errorCode == OmcHostErrorCode.unsupportedMajor) {
      _inflight.remove(OmcHostLane.control);
      _lifecycle = OmcHostSessionLifecycle.incompatible;
      events.add(OmcHostSessionIncompatible(payload.detail));
      return (events: events, replyEnvelopeBytes: null);
    }

    // Reject traffic from superseded or unestablished sessions.
    if (_lifecycle == OmcHostSessionLifecycle.ready &&
        envelope.sessionId != _sessionId) {
      events.add(
        OmcHostStaleDropped(
          'Stale session ${envelope.sessionId} != $_sessionId',
        ),
      );
      return (events: events, replyEnvelopeBytes: null);
    }

    if (payload is OmcAckPayload) {
      final lane = payload.ackedType.defaultLane;
      final pending = _inflight[lane];
      if (pending == null ||
          pending.envelope.sequence != payload.ackedSequence ||
          pending.envelope.type != payload.ackedType) {
        _controlQueue.removeWhere(
          (queued) =>
              queued.sequence == payload.ackedSequence &&
              queued.type == payload.ackedType,
        );
        events.add(
          OmcHostStaleDropped('Stale ACK seq ${payload.ackedSequence}'),
        );
        return (events: events, replyEnvelopeBytes: null);
      }
      _inflight.remove(lane);
      events.add(OmcHostAckReceived(payload));
      return (events: events, replyEnvelopeBytes: null);
    }

    if (payload is OmcNackPayload) {
      var matchedLane = OmcHostMessageType.fromId(
        payload.nackedTypeId,
      )?.defaultLane;
      if (matchedLane != null) {
        final pending = _inflight[matchedLane];
        if (pending == null ||
            pending.envelope.sequence != payload.nackedSequence) {
          events.add(
            OmcHostStaleDropped('Stale NACK seq ${payload.nackedSequence}'),
          );
          return (events: events, replyEnvelopeBytes: null);
        }
        _inflight.remove(matchedLane);
      }
      events.add(OmcHostNackReceived(payload));
      return (events: events, replyEnvelopeBytes: null);
    }

    if (payload is OmcPongPayload) {
      final pending = _inflight[OmcHostLane.control];
      final pendingPayload = pending?.envelope.payload;
      if (pendingPayload is OmcPingPayload &&
          pendingPayload.nonce == payload.nonce) {
        _inflight.remove(OmcHostLane.control);
      }
    }

    if (payload is OmcSnapshotBeginPayload ||
        payload is OmcSnapshotEndPayload) {
      if (_inflight[OmcHostLane.metadata]?.envelope.type ==
          OmcHostMessageType.snapshotRequest) {
        _inflight.remove(OmcHostLane.metadata);
      }
    }

    if (payload is OmcCapabilitiesPayload) {
      _capabilities = payload.capabilities;
    }

    // Deduplicate discrete control commands by (sessionId, sequence).
    if (payload is OmcActionPayload ||
        payload is OmcGestureBeginPayload ||
        payload is OmcGestureEndPayload) {
      final key = (envelope.sessionId << 16) | envelope.sequence;
      final isDuplicate = _seenControlKeySet.contains(key);
      if (!isDuplicate) {
        _recordSeenKey(key);
      }
      events.add(OmcHostInboundAccepted(envelope, duplicate: isDuplicate));
      final ackBytes = OmcHostCodec.encodeEnvelope(
        OmcHostEnvelope(
          sessionId: _sessionId,
          sequence: allocateSequence(),
          payload: OmcAckPayload(
            ackedSequence: envelope.sequence,
            ackedType: envelope.type,
            status: isDuplicate
                ? OmcHostAckStatus.duplicate
                : OmcHostAckStatus.applied,
          ),
        ),
      );
      return (events: events, replyEnvelopeBytes: ackBytes);
    }

    events.add(OmcHostInboundAccepted(envelope, duplicate: false));
    return (events: events, replyEnvelopeBytes: null);
  }

  /// Checks inflight timeouts and emits retries or retry-exhaustion events.
  ({List<int> retryUmp, List<OmcHostSessionEvent> events}) pollRetries(
    int nowMs, {
    int group = 0,
    bool skipCoordinatorManaged = false,
  }) {
    final retryUmp = <int>[];
    final events = <OmcHostSessionEvent>[];
    final expiredLanes = <OmcHostLane>[];

    _inflight.forEach((lane, pending) {
      if (skipCoordinatorManaged &&
          (pending.envelope.type == OmcHostMessageType.ping ||
              pending.envelope.type == OmcHostMessageType.hello ||
              pending.envelope.type == OmcHostMessageType.snapshotRequest)) {
        return;
      }
      final backoffMs = baseRetryMs * pending.attempts;
      if (nowMs - pending.sentAtMs < backoffMs) return;
      if (pending.attempts >= maxAttempts) {
        expiredLanes.add(lane);
        events.add(OmcHostRetryExhausted(pending.envelope, lane));
        return;
      }
      retryUmp.addAll(_reencodePending(lane, pending, nowMs, group: group));
    });

    for (final lane in expiredLanes) {
      _inflight.remove(lane);
    }
    return (retryUmp: retryUmp, events: events);
  }

  /// Immediately retries an inflight lane (e.g. on link-layer `FRAME_NACK`).
  ({List<int> retryUmp, List<OmcHostSessionEvent> events}) retryLaneImmediately(
    OmcHostLane lane,
    int nowMs, {
    int group = 0,
  }) {
    final pending = _inflight[lane];
    if (pending == null) {
      return (retryUmp: const <int>[], events: const <OmcHostSessionEvent>[]);
    }
    if (pending.attempts >= maxAttempts) {
      _inflight.remove(lane);
      return (
        retryUmp: const <int>[],
        events: <OmcHostSessionEvent>[
          OmcHostRetryExhausted(pending.envelope, lane),
        ],
      );
    }
    return (
      retryUmp: _reencodePending(lane, pending, nowMs, group: group),
      events: const <OmcHostSessionEvent>[],
    );
  }

  List<int> _reencodePending(
    OmcHostLane lane,
    OmcHostPendingTx pending,
    int nowMs, {
    int group = 0,
  }) {
    _resends++;
    pending.attempts++;
    pending.sentAtMs = nowMs;
    final reEncoded = OmcHostCcFraming.encodeEnvelopeFrames(
      OmcHostCodec.encodeEnvelope(pending.envelope),
      channel: OmcHostCcConstants.channelForLane(lane),
      startMarker: lane == OmcHostLane.control
          ? _nextControlMarker
          : _nextMetadataMarker,
      txTag3: _txTag3,
      group: group,
    );
    if (lane == OmcHostLane.control) {
      _nextControlMarker = reEncoded.nextMarker;
    } else {
      _nextMetadataMarker = reEncoded.nextMarker;
    }
    _txTag3 = (_txTag3 + 1) & 0x07;
    final words = <int>[];
    for (final frame in reEncoded.frames) {
      words.addAll(frame);
    }
    return words;
  }

  void _recordSeenKey(int key) {
    if (_seenControlKeys.length >= dedupWindow) {
      final evicted = _seenControlKeys.removeFirst();
      _seenControlKeySet.remove(evicted);
    }
    _seenControlKeys.addLast(key);
    _seenControlKeySet.add(key);
  }

  void _replaceSession(int newSessionId) {
    _sessionId = newSessionId;
    _nextSequence = 0;
    _controlQueue.clear();
    _metadataQueue.clear();
    _inflight.clear();
    _seenControlKeys.clear();
    _seenControlKeySet.clear();
  }

  void reset() {
    _lifecycle = OmcHostSessionLifecycle.idle;
    _sessionId = 0;
    _nextSequence = 0;
    _capabilities = null;
    _controlQueue.clear();
    _metadataQueue.clear();
    _inflight.clear();
    _seenControlKeys.clear();
    _seenControlKeySet.clear();
  }
}
