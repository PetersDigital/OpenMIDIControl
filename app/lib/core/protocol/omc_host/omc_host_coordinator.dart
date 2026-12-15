// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

import 'dart:collection';

import '../../models/action_payload.dart';
import '../../models/midi_event.dart';
import '../mixer/mixer_state.dart';
import '../mixer/omc_host_mixer_adapter.dart';
import '../mixer/surface_action_dispatcher.dart';
import 'omc_host_cc_transport.dart';
import 'omc_host_diagnostics.dart';
import 'omc_host_message.dart';
import 'omc_host_protocol_node.dart';
import 'omc_host_session.dart';
import 'omc_host_snapshot.dart';

/// Phase 3 timing constants anchored to §3.4 recovery targets.
abstract final class OmcHostTiming {
  /// A steady pace, so the surface connects within a second of the host's
  /// script becoming available.
  static const List<int> handshakeRetryDelaysMs = <int>[1000, 1000, 1000, 1000];
  static const int waitingForAdapterRetryMs = 1000;
  static const int idleHeartbeatIntervalMs = 2000;
  static const int heartbeatMaxMisses = 3;
  static const int incompleteSnapshotTimeoutMs = 3000;
  static const int recoveringProbeTimeoutMs = 250;
  static const int foregroundProbeTimeoutMs = 1000;
  static const int gestureLeaseTimeoutMs = 30000;

  /// Repeats a snapshot request the host has not started answering.
  static const int snapshotRequestRetryMs = 1500;
  static const int maxSnapshotRequests = 3;
}

/// Snapshot synchronization trigger codes (§3.2).
abstract final class OmcHostSyncReason {
  static const int initial = 0;
  static const int routeReconnect = 1;
  static const int adapterReload = 2;
  static const int bankChange = 3;
  static const int revisionGap = 4;
  static const int foregroundRecovery = 5;
  static const int domainLoad = 6;
  static const int manual = 7;
}

/// Coordinates OMC-HP host session lifecycle, synchronization triggers,
/// atomic snapshot staging, heartbeat recovery, and gesture ownership.
final class OmcHostCoordinator {
  OmcHostCoordinator({
    OmcHostSession? session,
    OmcHostSnapshotStager? stager,
    OmcHostMixerAdapter? adapter,
    SurfaceActionDispatcher? dispatcher,
    this.clientName = 'OpenMIDIControl',
    this.requestedCapabilities = 0x1FFF,
    this.gestureLeaseTimeoutMs = OmcHostTiming.gestureLeaseTimeoutMs,
    this.handshakeRetryDelaysMs = OmcHostTiming.handshakeRetryDelaysMs,
    this.incompleteSnapshotTimeoutMs =
        OmcHostTiming.incompleteSnapshotTimeoutMs,
    this.recoveringProbeTimeoutMs = OmcHostTiming.recoveringProbeTimeoutMs,
    this.extendSnapshotTimeoutOnProgress = false,
  }) : session = session ?? OmcHostSession(),
       stager = stager ?? OmcHostSnapshotStager(),
       adapter = adapter ?? OmcHostMixerAdapter() {
    this.dispatcher =
        dispatcher ?? SurfaceActionDispatcher(omcSession: this.session);
  }

  final OmcHostSession session;
  final OmcHostSnapshotStager stager;
  final OmcHostMixerAdapter adapter;
  late final SurfaceActionDispatcher dispatcher;
  final String clientName;
  final int requestedCapabilities;
  final int gestureLeaseTimeoutMs;
  final List<int> handshakeRetryDelaysMs;
  final int incompleteSnapshotTimeoutMs;
  final int recoveringProbeTimeoutMs;
  final bool extendSnapshotTimeoutOnProgress;
  final OmcHostDiagnostics diagnostics = OmcHostDiagnostics();

  MixerSessionStatus _status = MixerSessionStatus.disabled;
  bool _routeEnabled = false;
  bool _paused = false;
  String? _sourceId;
  int? _routeGeneration;
  int _group = 0;

  int _handshakeStep = 0;
  int _lastHandshakeSentMs = 0;
  int _snapshotStartedAtMs = 0;

  /// Unlike [_snapshotStartedAtMs], not moved forward by progress or retries.
  int _syncBeganAtMs = 0;
  int _snapshotRequestedAtMs = 0;
  int _snapshotRequestCount = 0;
  int _syncReason = OmcHostSyncReason.initial;

  /// Requested scopes that no committed snapshot has covered yet.
  int _pendingScope = 0;

  /// Scopes committed in this session. Zero until the first snapshot.
  int _loadedScope = 0;
  int _lastHeartbeatSentMs = 0;
  int _lastHostRxMs = 0;
  int _missedHeartbeats = 0;
  bool _awaitingPong = false;
  bool _foregroundProbePending = false;
  int _nextPingNonce = 1;
  int _recoveringEnteredAtMs = 0;
  int _lastCommittedRevision = 0;
  int _replyMarker = 0;

  final List<MidiEvent> _outbound = <MidiEvent>[];
  final Queue<TransportAction> _deferredBankActions = Queue<TransportAction>();
  bool _stateChanged = false;

  MixerSessionStatus get status => _status;
  MixerState get mixerState => adapter.state;
  bool get isReady => _status == MixerSessionStatus.ready;

  /// Whether the surface shows committed host state and can be operated.
  ///
  /// Stays `true` while a later resynchronization runs in the background.
  bool get isSurfaceLive =>
      isReady ||
      (_status == MixerSessionStatus.synchronizing &&
          (_loadedScope & OmcHostSnapshotScope.mixer) != 0);

  /// Strip identities are stale between a bank shift and its snapshot.
  bool get _canEditTargets =>
      isSurfaceLive &&
      !(_status == MixerSessionStatus.synchronizing &&
          _syncReason == OmcHostSyncReason.bankChange);

  int get _resyncScope => _mixerScope | _loadedScope;

  static const int _mixerScope =
      OmcHostSnapshotScope.mixer | OmcHostSnapshotScope.transport;
  bool get isPaused => _paused;
  bool get hasRoute => _sourceId != null && _routeGeneration != null;
  String? get sourceId => _sourceId;
  int? get routeGeneration => _routeGeneration;
  int get group => _group;
  int get missedHeartbeats => _missedHeartbeats;
  int get lastHostRxMs => _lastHostRxMs;
  int get lastCommittedRevision => _lastCommittedRevision;
  bool get hasHeldGestures => dispatcher.hasAnyLease;
  int get deferredBankActionCount => _deferredBankActions.length;

  bool isControlHeld(OmcHostDomain domain, int slot, int paramIndex) =>
      dispatcher.hasLease(domain, slot, paramIndex);

  List<MidiEvent> takeOutboundEvents() {
    if (_outbound.isEmpty) return const <MidiEvent>[];
    final events = List<MidiEvent>.from(_outbound, growable: false);
    _outbound.clear();
    return events;
  }

  bool takeStateChanged() {
    final changed = _stateChanged;
    _stateChanged = false;
    return changed;
  }

  /// Disables OMC-HP routing cleanly, releasing active edit locks first.
  void disable({required int nowMs}) {
    final canEmit = hasRoute && session.sessionId != 0;
    if (canEmit) {
      _outbound.addAll(
        dispatcher.releaseAllLeases(
          protocol: SurfaceProtocol.openHostProtocol,
          nowMs: nowMs,
          group: _group,
          cancelled: true,
          emitRelease: true,
        ),
      );
      session.enqueue(
        const OmcGoodbyePayload(OmcHostGoodbyeReason.normal),
        immediatePreempt: true,
      );
      _enqueueUmpWords(session.drainOutboundUmp(nowMs, group: _group), nowMs);
    } else {
      dispatcher.clearLeases();
    }

    _deferredBankActions.clear();
    stager.invalidate();
    session.reset();
    _routeEnabled = false;
    _sourceId = null;
    _routeGeneration = null;
    _lastCommittedRevision = 0;
    _resetHealthState();
    _setStatus(
      MixerSessionStatus.disabled,
      sessionId: 0,
      clearRouteGeneration: true,
      clearStrips: true,
      nowMs: nowMs,
    );
  }

  /// Places OMC-HP in [MixerSessionStatus.waitingForRoute] until a route opens.
  void enableWaitingForRoute({required int nowMs}) {
    if (hasRoute) {
      onTransportLost(nowMs: nowMs);
    }
    _routeEnabled = true;
    _sourceId = null;
    _routeGeneration = null;
    stager.invalidate();
    session.reset();
    dispatcher.clearLeases();
    _deferredBankActions.clear();
    _resetHealthState();
    _setStatus(
      MixerSessionStatus.waitingForRoute,
      sessionId: 0,
      clearRouteGeneration: true,
      clearStrips: true,
      nowMs: nowMs,
    );
  }

  /// Binds an active physical/network route and immediately begins negotiation.
  void onRouteEstablished({
    required String sourceId,
    required int routeGeneration,
    int group = 0,
    required int nowMs,
  }) {
    _routeEnabled = true;
    _sourceId = sourceId;
    _routeGeneration = routeGeneration;
    _group = group;
    _deferredBankActions.clear();
    dispatcher.clearLeases();
    stager.invalidate();
    _lastCommittedRevision = 0;
    _resetHealthState();
    _startNegotiation(nowMs);
  }

  /// Handles physical USB disconnect or Network MIDI session loss.
  ///
  /// The last mixer stays on show, inactive, until the next session loads one.
  void onTransportLost({required int nowMs}) {
    dispatcher.clearLeases();
    _deferredBankActions.clear();
    stager.invalidate();
    session.reset();
    _sourceId = null;
    _routeGeneration = null;
    _lastCommittedRevision = 0;
    _resetHealthState();
    _setStatus(
      _routeEnabled
          ? MixerSessionStatus.waitingForRoute
          : MixerSessionStatus.disabled,
      sessionId: 0,
      clearRouteGeneration: true,
      clearStrips: !_routeEnabled,
      nowMs: nowMs,
    );
  }

  /// Requests an atomic snapshot resynchronization (e.g. bank or project shift).
  ///
  /// A request made while another is outstanding covers both, because the host
  /// replaces the snapshot it is sending.
  void requestSnapshot({
    int reason = OmcHostSyncReason.bankChange,
    int scopeFlags = OmcHostSnapshotScope.all,
    required int nowMs,
  }) {
    if (!hasRoute || session.sessionId == 0) return;
    final isBankChangePending =
        _pendingScope != 0 && _syncReason == OmcHostSyncReason.bankChange;
    if (!isBankChangePending) _syncReason = reason;
    if (_pendingScope == 0) _syncBeganAtMs = nowMs;
    _pendingScope |= scopeFlags;
    _snapshotStartedAtMs = nowMs;
    _snapshotRequestCount = 0;
    _sendSnapshotRequest(nowMs);
  }

  /// Reloads the mixer because the user asked for it. Without a running session
  /// this calls the host again, including one that was incompatible before.
  ///
  /// Returns `false` when no route is open.
  bool resync({required int nowMs}) {
    if (!_routeEnabled || !hasRoute) return false;
    if (isReady || _status == MixerSessionStatus.synchronizing) {
      requestSnapshot(
        reason: OmcHostSyncReason.manual,
        scopeFlags: _resyncScope,
        nowMs: nowMs,
      );
    } else {
      _startNegotiation(nowMs);
    }
    return true;
  }

  void _sendSnapshotRequest(int nowMs) {
    stager.invalidate();
    _snapshotRequestCount++;
    _snapshotRequestedAtMs = nowMs;
    _foregroundProbePending = false;
    _setStatus(
      MixerSessionStatus.synchronizing,
      sessionId: session.sessionId,
      routeGeneration: _routeGeneration,
      nowMs: nowMs,
    );
    session.enqueue(
      OmcSnapshotRequestPayload(scopeFlags: _pendingScope, reason: _syncReason),
    );
    _enqueueUmpWords(session.drainOutboundUmp(nowMs, group: _group), nowMs);
  }

  /// Suspends background polling or executes immediate foreground liveness check.
  void setPaused(bool paused, {required int nowMs}) {
    if (_paused == paused) return;
    _paused = paused;
    if (paused || !_routeEnabled || !hasRoute) return;

    _lastHeartbeatSentMs = nowMs;
    _lastHostRxMs = nowMs;
    switch (_status) {
      case MixerSessionStatus.ready:
        _foregroundProbePending = true;
        _awaitingPong = true;
        _missedHeartbeats = 0;
        _lastHeartbeatSentMs = nowMs;
        session.enqueue(
          OmcPingPayload(_nextPingNonce++),
          immediatePreempt: true,
        );
        _enqueueUmpWords(session.drainOutboundUmp(nowMs, group: _group), nowMs);
      case MixerSessionStatus.waitingForAdapter:
      case MixerSessionStatus.recovering:
        _startNegotiation(nowMs);
      case MixerSessionStatus.negotiating:
        _sendHandshake(nowMs);
      case MixerSessionStatus.synchronizing:
        requestSnapshot(
          reason: OmcHostSyncReason.foregroundRecovery,
          scopeFlags: _resyncScope,
          nowMs: nowMs,
        );
      case MixerSessionStatus.disabled:
      case MixerSessionStatus.waitingForRoute:
      case MixerSessionStatus.incompatible:
        break;
    }
  }

  /// Advances retry timers, heartbeats, snapshot timeouts, and bounded leases.
  void poll(int nowMs) {
    if (_paused || !_routeEnabled) return;

    final expiredEvents = dispatcher.expireAbandonedLeases(
      nowMs: nowMs,
      timeoutMs: gestureLeaseTimeoutMs,
      protocol: SurfaceProtocol.openHostProtocol,
      group: _group,
    );
    if (expiredEvents.isNotEmpty) {
      _outbound.addAll(expiredEvents);
      _flushDeferredBankActions(nowMs);
    }

    if (!hasRoute) return;
    if (adapter.expireReleaseHolds(nowMs)) _stateChanged = true;

    switch (_status) {
      case MixerSessionStatus.negotiating:
        if (_handshakeStep < handshakeRetryDelaysMs.length) {
          final delay = handshakeRetryDelaysMs[_handshakeStep];
          if (nowMs - _lastHandshakeSentMs >= delay) {
            _handshakeStep++;
            _sendHandshake(nowMs);
          }
        } else {
          final finalGrace = handshakeRetryDelaysMs.last;
          if (nowMs - _lastHandshakeSentMs >= finalGrace) {
            session.reset();
            _setStatus(
              MixerSessionStatus.waitingForAdapter,
              sessionId: 0,
              routeGeneration: _routeGeneration,
              nowMs: nowMs,
            );
          }
        }

      case MixerSessionStatus.waitingForAdapter:
        // Keeps calling without changing the status the user sees.
        if (nowMs - _lastHandshakeSentMs >=
            OmcHostTiming.waitingForAdapterRetryMs) {
          _sendHandshake(nowMs);
        }

      case MixerSessionStatus.synchronizing:
        if (nowMs - _snapshotStartedAtMs >= incompleteSnapshotTimeoutMs) {
          _enterRecovering(detail: 'Incomplete snapshot timeout', nowMs: nowMs);
          return;
        }
        if (!stager.isStaging &&
            _snapshotRequestCount < OmcHostTiming.maxSnapshotRequests &&
            nowMs - _snapshotRequestedAtMs >=
                OmcHostTiming.snapshotRequestRetryMs) {
          _sendSnapshotRequest(nowMs);
        }
        _pollSessionRetries(nowMs);

      case MixerSessionStatus.ready:
        if (_foregroundProbePending) {
          if (nowMs - _lastHeartbeatSentMs >=
              OmcHostTiming.foregroundProbeTimeoutMs) {
            _enterRecovering(
              detail: 'Foreground liveness validation failed',
              nowMs: nowMs,
            );
            return;
          }
        } else if (!_awaitingPong) {
          if (nowMs - _lastHostRxMs >= OmcHostTiming.idleHeartbeatIntervalMs) {
            _sendPing(nowMs);
          }
        } else if (nowMs - _lastHeartbeatSentMs >=
            OmcHostTiming.idleHeartbeatIntervalMs) {
          _missedHeartbeats++;
          if (_missedHeartbeats >= OmcHostTiming.heartbeatMaxMisses) {
            _enterRecovering(
              detail: 'Host heartbeat liveness failure',
              nowMs: nowMs,
            );
            return;
          }
          _sendPing(nowMs);
        }
        _pollSessionRetries(nowMs);

      case MixerSessionStatus.recovering:
        if (nowMs - _recoveringEnteredAtMs >= recoveringProbeTimeoutMs) {
          _startNegotiation(nowMs);
        }

      case MixerSessionStatus.disabled:
      case MixerSessionStatus.waitingForRoute:
      case MixerSessionStatus.incompatible:
        break;
    }

    _enqueueUmpWords(session.drainOutboundUmp(nowMs, group: _group), nowMs);
  }

  /// Processes an inbound link-layer event from [OmcHostProtocolNode].
  void handleLaneEvent(OmcHostLaneEvent event, {required int nowMs}) {
    switch (event) {
      case OmcHostLaneEnvelopeReady(:final envelope, :final ackUmp):
        if (ackUmp != 0) {
          _outbound.add(MidiEvent(ackUmp, nowMs, isFinal: true));
        }
        handleInboundEnvelope(envelope, nowMs: nowMs);
      case OmcHostLaneLinkFeedback(:final replyUmp):
        if ((replyUmp >>> 8) & 0x7F == OmcHostCcConstants.frameNackCc) {
          diagnostics.damagedReceived++;
        }
        if (replyUmp != 0) {
          _outbound.add(MidiEvent(replyUmp, nowMs, isFinal: true));
        }
      case OmcHostLaneFrameAcked():
        break;
      case OmcHostLaneFrameNacked(:final channel):
        diagnostics.damagedSent++;
        final lane = channel == OmcHostCcConstants.controlChannel
            ? OmcHostLane.control
            : OmcHostLane.metadata;
        final retry = session.retryLaneImmediately(lane, nowMs, group: _group);
        _enqueueUmpWords(retry.retryUmp, nowMs);
        for (final sessionEvent in retry.events) {
          _handleSessionEvent(sessionEvent, nowMs: nowMs);
        }
    }
  }

  /// Processes a decoded OMC-HP envelope through session, stager, and adapter.
  void handleInboundEnvelope(OmcHostEnvelope envelope, {required int nowMs}) {
    final result = session.handleInbound(envelope);
    if (result.replyEnvelopeBytes case final replyBytes?) {
      final encoded = OmcHostCcFraming.encodeEnvelopeFrames(
        replyBytes,
        channel: OmcHostCcConstants.controlChannel,
        startMarker: _replyMarker,
        txTag3: 0,
        group: _group,
      );
      _replyMarker = encoded.nextMarker;
      for (final frame in encoded.frames) {
        _enqueueUmpWords(frame, nowMs);
      }
    }

    for (final event in result.events) {
      _handleSessionEvent(event, nowMs: nowMs);
    }
    _enqueueUmpWords(session.drainOutboundUmp(nowMs, group: _group), nowMs);
  }

  /// Handles fast real-time feedback, keeping meters independent of snapshots
  /// and protecting active touches from echo overwrite.
  void handleRouterFeedback(
    OmcHostRouterFeedback feedback, {
    required int nowMs,
  }) {
    if (!hasRoute || _status == MixerSessionStatus.disabled) return;
    switch (feedback) {
      case OmcHostMeterFeedback():
      case OmcHostClipFeedback():
      case OmcHostStripButtonFeedback():
      case OmcHostTransportLedFeedback():
        adapter.applyRouterFeedback(feedback, nowMs: nowMs);
        _stateChanged = true;
      case OmcHostFaderFeedback(:final strip):
        if (dispatcher.hasLease(OmcHostDomain.mixer, strip, 0)) {
          return;
        }
        adapter.applyRouterFeedback(feedback, nowMs: nowMs);
        _stateChanged = true;
      case OmcHostPanFeedback(:final strip):
        if (dispatcher.hasLease(OmcHostDomain.mixer, strip, 1)) {
          return;
        }
        adapter.applyRouterFeedback(feedback, nowMs: nowMs);
        _stateChanged = true;
      case OmcHostParameterFeedback(
        :final domain,
        :final slot,
        :final paramIndex,
      ):
        if (dispatcher.hasLease(domain, slot, paramIndex)) return;
        adapter.applyRouterFeedback(feedback, nowMs: nowMs);
        _stateChanged = true;
    }
  }

  /// Records frames leaving the device so retries count from the real send.
  void markLaneSent(int channel, {required int nowMs}) => session.markLaneSent(
    channel == OmcHostCcConstants.controlChannel
        ? OmcHostLane.control
        : OmcHostLane.metadata,
    nowMs,
  );

  /// Acquires a bounded gesture lease tied to current route, session, and track.
  SurfaceGestureLease? beginGesture({
    required OmcHostDomain domain,
    required int slot,
    required int paramIndex,
    required Object owner,
    required int nowMs,
  }) {
    if (!_canEditTargets || !hasRoute || session.sessionId == 0) return null;
    final trackId = _targetIdForContext(domain, slot);
    final result = dispatcher.beginGesture(
      protocol: SurfaceProtocol.openHostProtocol,
      routeGeneration: _routeGeneration!,
      hostSessionId: session.sessionId,
      trackId: trackId,
      domain: domain,
      slot: slot,
      paramIndex: paramIndex,
      owner: owner,
      nowMs: nowMs,
      group: _group,
    );
    if (result.rejected) return null;
    _outbound.addAll(result.midiEvents);
    return dispatcher.leaseFor(domain, slot, paramIndex);
  }

  /// Updates an owned gesture while validating route, session, and target identity.
  bool updateGesture({
    required SurfaceGestureLease lease,
    required SurfaceAction action,
    required int nowMs,
  }) {
    if (!isSurfaceLive || !hasRoute || session.sessionId == 0) return false;
    final activeLease = dispatcher.leaseFor(
      lease.domain,
      lease.slot,
      lease.paramIndex,
    );
    final currentTrackId = _targetIdForContext(lease.domain, lease.slot);
    if (activeLease == null ||
        !identical(activeLease, lease) ||
        !activeLease.matchesContext(
          currentRouteGeneration: _routeGeneration!,
          currentHostSessionId: session.sessionId,
          currentTrackId: currentTrackId,
          requester: lease.owner,
        )) {
      if (activeLease != null && identical(activeLease, lease)) {
        _outbound.addAll(
          dispatcher
              .endGesture(
                protocol: SurfaceProtocol.openHostProtocol,
                currentRouteGeneration: lease.routeGeneration,
                currentHostSessionId: lease.hostSessionId,
                currentTrackId: lease.trackId,
                domain: lease.domain,
                slot: lease.slot,
                paramIndex: lease.paramIndex,
                owner: lease.owner,
                finalValue14: 0,
                cancelled: true,
                nowMs: nowMs,
                group: _group,
              )
              .midiEvents,
        );
        _flushDeferredBankActions(nowMs);
      }
      return false;
    }
    final result = dispatcher.dispatch(
      protocol: SurfaceProtocol.openHostProtocol,
      action: action,
      nowMs: nowMs,
      group: _group,
      currentRouteGeneration: _routeGeneration,
      currentHostSessionId: session.sessionId,
      currentTrackId: currentTrackId,
      owner: lease.owner,
    );
    if (result.rejected) {
      return false;
    }
    _outbound.addAll(result.midiEvents);
    final value14 = switch (action) {
      SurfaceVolumeAction(:final value14) => value14,
      SurfacePanAction(:final value14) => value14,
      SurfaceParameterAction(:final value14) => value14,
      _ => null,
    };
    if (value14 != null) _applyLocalWrite(lease, value14, nowMs);
    return true;
  }

  /// Shows an accepted touch position at once; the host does not echo it.
  void _applyLocalWrite(SurfaceGestureLease lease, int value14, int nowMs) {
    adapter.applyLocalWrite(
      lease.domain,
      lease.slot,
      lease.paramIndex,
      value14,
      nowMs: nowMs,
    );
    _stateChanged = true;
  }

  /// Releases an owned gesture and flushes any deferred bank navigation.
  bool endGesture({
    required SurfaceGestureLease lease,
    required int finalValue14,
    bool cancelled = false,
    required int nowMs,
  }) {
    if (!hasRoute || session.sessionId == 0) return false;
    final currentTrackId = _targetIdForContext(lease.domain, lease.slot);
    // Fader and slider positions travel as live values and reach the host in order. The
    // release travels the confirmed lane, which lags up to 1.5 s in Cubase playback, so the
    // last position goes live too instead of arriving with the release after the next drag.
    final ownsTarget =
        identical(
          dispatcher.leaseFor(lease.domain, lease.slot, lease.paramIndex),
          lease,
        ) &&
        lease.matchesContext(
          currentRouteGeneration: _routeGeneration!,
          currentHostSessionId: session.sessionId,
          currentTrackId: currentTrackId,
          requester: lease.owner,
        );
    final lastPosition = switch (lease.domain) {
      OmcHostDomain.mixer when lease.paramIndex == 0 => SurfaceVolumeAction(
        strip: lease.slot,
        value14: finalValue14,
        isFinal: true,
      ),
      OmcHostDomain.mixer => null,
      _ => SurfaceParameterAction(
        domain: lease.domain,
        slot: lease.slot,
        paramIndex: lease.paramIndex,
        value14: finalValue14,
        isFinal: true,
      ),
    };
    if (!cancelled && ownsTarget && lastPosition != null) {
      final lastMove = dispatcher.dispatch(
        protocol: SurfaceProtocol.openHostProtocol,
        action: lastPosition,
        nowMs: nowMs,
        group: _group,
        currentRouteGeneration: _routeGeneration,
        currentHostSessionId: session.sessionId,
        currentTrackId: currentTrackId,
        owner: lease.owner,
      );
      if (!lastMove.rejected) _outbound.addAll(lastMove.midiEvents);
    }
    final result = dispatcher.endGesture(
      protocol: SurfaceProtocol.openHostProtocol,
      currentRouteGeneration: _routeGeneration!,
      currentHostSessionId: session.sessionId,
      currentTrackId: currentTrackId,
      domain: lease.domain,
      slot: lease.slot,
      paramIndex: lease.paramIndex,
      owner: lease.owner,
      finalValue14: finalValue14,
      cancelled: cancelled,
      nowMs: nowMs,
      group: _group,
    );
    if (result.rejected) {
      return false;
    }
    _outbound.addAll(result.midiEvents);
    if (!cancelled) {
      _applyLocalWrite(lease, finalValue14, nowMs);
      adapter.noteLocalRelease(
        lease.domain,
        lease.slot,
        lease.paramIndex,
        finalValue14,
        nowMs: nowMs,
      );
    }
    _flushDeferredBankActions(nowMs);
    return true;
  }

  /// Dispatches an explicit OMC-HP control action code (e.g. clip reset, follow lock).
  bool dispatchHostActionCode(
    int actionCode, {
    int slot = 0,
    int paramIndex = 0,
    int arg = 0,
    required int nowMs,
  }) {
    if (!isSurfaceLive || !hasRoute || session.sessionId == 0) return false;
    session.enqueue(
      OmcActionPayload(
        actionCode: actionCode,
        slot: slot,
        paramIndex: paramIndex,
        arg: arg,
        targetId: _trackIdForSlot(slot),
      ),
    );
    _enqueueUmpWords(session.drainOutboundUmp(nowMs, group: _group), nowMs);
    return true;
  }

  /// Dispatches a discrete surface action immediately when context allows.
  bool dispatchAction(SurfaceAction action, {required int nowMs}) {
    if (!hasRoute) return false;
    // A release always goes out so the host is never left with a held button.
    final isAllowed = switch (action) {
      SurfaceStripButtonAction(:final pressed) => !pressed || _canEditTargets,
      SurfaceTransportButtonAction(:final pressed) => !pressed || isSurfaceLive,
      _ => _canEditTargets,
    };
    if (!isAllowed) return false;
    if (action is SurfaceTransportButtonAction &&
        action.pressed &&
        _isBankAction(action.action)) {
      return requestBankNavigation(action.action, nowMs: nowMs);
    }
    final result = dispatcher.dispatch(
      protocol: SurfaceProtocol.openHostProtocol,
      action: action,
      nowMs: nowMs,
      group: _group,
    );
    if (result.rejected) return false;
    _outbound.addAll(result.midiEvents);
    return true;
  }

  /// Executes bank navigation now, or defers it until active touches release.
  bool requestBankNavigation(TransportAction action, {required int nowMs}) {
    if (!_isBankAction(action) || !isSurfaceLive || !hasRoute) return false;
    if (dispatcher.hasAnyLease) {
      _deferredBankActions.addLast(action);
      return false;
    }
    _sendBankNavigation(action, nowMs);
    return true;
  }

  void _sendBankNavigation(TransportAction action, int nowMs) {
    final down = dispatcher.dispatch(
      protocol: SurfaceProtocol.openHostProtocol,
      action: SurfaceTransportButtonAction(action: action, pressed: true),
      nowMs: nowMs,
      group: _group,
    );
    final up = dispatcher.dispatch(
      protocol: SurfaceProtocol.openHostProtocol,
      action: SurfaceTransportButtonAction(action: action, pressed: false),
      nowMs: nowMs,
      group: _group,
    );
    _outbound.addAll(down.midiEvents);
    _outbound.addAll(up.midiEvents);
    requestSnapshot(
      reason: OmcHostSyncReason.bankChange,
      scopeFlags: _mixerScope,
      nowMs: nowMs,
    );
  }

  void _flushDeferredBankActions(int nowMs) {
    if (dispatcher.hasAnyLease ||
        _deferredBankActions.isEmpty ||
        !isSurfaceLive) {
      return;
    }
    final next = _deferredBankActions.removeLast();
    _deferredBankActions.clear();
    _sendBankNavigation(next, nowMs);
  }

  void _handleSessionEvent(OmcHostSessionEvent event, {required int nowMs}) {
    switch (event) {
      case OmcHostSessionEstablished(:final protocolVersion):
        diagnostics
          ..sessions += 1
          ..protocolVersion = protocolVersion;
        _lastHostRxMs = nowMs;
        _missedHeartbeats = 0;
        _awaitingPong = false;
        _foregroundProbePending = false;
        _lastCommittedRevision = 0;
        stager.invalidate();
        dispatcher.clearLeases();
        _deferredBankActions.clear();
        adapter.applySessionEvent(
          event,
          lifecycle: OmcHostSessionLifecycle.ready,
          routeGeneration: _routeGeneration,
          nowMs: nowMs,
        );
        _pendingScope = 0;
        _loadedScope = 0;
        requestSnapshot(
          reason: OmcHostSyncReason.initial,
          scopeFlags: _mixerScope,
          nowMs: nowMs,
        );

      case OmcHostSessionIncompatible(:final detail):
        diagnostics.lastProblem = detail;
        stager.invalidate();
        dispatcher.clearLeases();
        _deferredBankActions.clear();
        _resetHealthState();
        adapter.applySessionEvent(
          event,
          lifecycle: OmcHostSessionLifecycle.incompatible,
          routeGeneration: _routeGeneration,
          nowMs: nowMs,
        );
        _status = MixerSessionStatus.incompatible;
        _stateChanged = true;

      case OmcHostInboundAccepted(:final envelope):
        _lastHostRxMs = nowMs;
        _missedHeartbeats = 0;
        _awaitingPong = false;
        _handleAcceptedPayload(envelope, nowMs: nowMs);

      case OmcHostAckReceived():
        _lastHostRxMs = nowMs;
        _missedHeartbeats = 0;

      case OmcHostNackReceived(:final nack):
        _lastHostRxMs = nowMs;
        if (nack.errorCode == OmcHostErrorCode.invalidSession) {
          _enterRecovering(detail: 'Invalid host session', nowMs: nowMs);
        } else if (nack.errorCode == OmcHostErrorCode.remappedTarget ||
            nack.errorCode == OmcHostErrorCode.automationWriteProtected) {
          _releaseChangedOrProtectedGestures(nowMs);
        }

      case OmcHostRetryExhausted():
        if (_status == MixerSessionStatus.ready ||
            _status == MixerSessionStatus.synchronizing) {
          _enterRecovering(detail: 'Reliable retry exhausted', nowMs: nowMs);
        }

      case OmcHostStaleDropped():
        diagnostics.staleDropped++;
    }
  }

  void _handleAcceptedPayload(OmcHostEnvelope envelope, {required int nowMs}) {
    final payload = envelope.payload;

    if (payload is OmcPongPayload) {
      if (_foregroundProbePending) {
        _foregroundProbePending = false;
        requestSnapshot(
          reason: OmcHostSyncReason.foregroundRecovery,
          scopeFlags: _resyncScope,
          nowMs: nowMs,
        );
        return;
      }
      if (_status == MixerSessionStatus.recovering) {
        _startNegotiation(nowMs);
      }
      return;
    }

    if (payload is OmcGoodbyePayload) {
      dispatcher.clearLeases();
      _deferredBankActions.clear();
      stager.invalidate();
      if (payload.reason == OmcHostGoodbyeReason.incompatible) {
        session.reset();
        _setStatus(
          MixerSessionStatus.incompatible,
          sessionId: 0,
          routeGeneration: _routeGeneration,
          detail: 'Host rejected version compatibility',
          nowMs: nowMs,
        );
      } else {
        session.reset();
        _setStatus(
          MixerSessionStatus.waitingForAdapter,
          sessionId: 0,
          routeGeneration: _routeGeneration,
          nowMs: nowMs,
        );
      }
      return;
    }

    if (_isSnapshotRecord(payload) &&
        (payload is! OmcParameterStatePayload || stager.isStaging)) {
      if (extendSnapshotTimeoutOnProgress &&
          _status == MixerSessionStatus.synchronizing) {
        _snapshotStartedAtMs = nowMs;
      }
      if (payload is OmcSnapshotBeginPayload) {
        adapter.noteSnapshotBegan(nowMs);
        if (_pendingScope == 0) _syncBeganAtMs = nowMs;
      }
      final committed = stager.consume(envelope);
      if (payload is OmcSnapshotEndPayload && committed == null) {
        if (_snapshotRequestCount >= OmcHostTiming.maxSnapshotRequests) {
          _enterRecovering(detail: 'Snapshot validation failed', nowMs: nowMs);
          return;
        }
        if (_pendingScope == 0) {
          _pendingScope = _resyncScope;
          _syncReason = OmcHostSyncReason.revisionGap;
        }
        _sendSnapshotRequest(nowMs);
        return;
      }
      if (committed != null) {
        _applyCommittedSnapshot(committed, nowMs: nowMs);
      }
      return;
    }

    if (payload is OmcDeltaPayload) {
      if (stager.isStaging) {
        stager.consume(envelope);
        return;
      }
      if (_status == MixerSessionStatus.ready &&
          payload.revision > _lastCommittedRevision + 1) {
        _requestGapResync(nowMs);
        return;
      }
      if (payload.revision >= _lastCommittedRevision) {
        final isHeldStripField =
            payload.kind == OmcHostDeltaKind.stripField &&
            ((payload.fieldOrParam == 0 &&
                    dispatcher.hasLease(
                      OmcHostDomain.mixer,
                      payload.slot,
                      0,
                    )) ||
                (payload.fieldOrParam == 1 &&
                    dispatcher.hasLease(OmcHostDomain.mixer, payload.slot, 1)));
        final paramDomain = payload.kind == OmcHostDeltaKind.parameter
            ? OmcHostDomain.fromId((payload.slot >>> 4) & 0x0F)
            : null;
        final isHeldParam =
            paramDomain != null &&
            dispatcher.hasLease(
              paramDomain,
              payload.slot & 0x0F,
              payload.fieldOrParam,
            );
        adapter.applyDelta(
          payload,
          textOnly: isHeldStripField || isHeldParam,
          nowMs: nowMs,
        );
        _lastCommittedRevision = payload.revision;
        _stateChanged = true;
      }
      return;
    }

    if (payload is OmcBankStatePayload ||
        payload is OmcTransportStatePayload ||
        payload is OmcParameterStatePayload) {
      if (stager.isStaging) {
        stager.consume(envelope);
        return;
      }
      final revision = switch (payload) {
        OmcBankStatePayload(:final revision) => revision,
        OmcTransportStatePayload(:final revision) => revision,
        OmcParameterStatePayload(:final revision) => revision,
        _ => 0,
      };
      if (_status == MixerSessionStatus.ready &&
          revision > _lastCommittedRevision + 1) {
        _requestGapResync(nowMs);
        return;
      }
      if (revision >= _lastCommittedRevision) {
        if (payload is OmcParameterStatePayload) {
          adapter.applyParameterState(
            payload,
            textOnly: dispatcher.hasLease(
              payload.domain,
              payload.slot,
              payload.paramIndex,
            ),
            nowMs: nowMs,
          );
        } else {
          adapter.applySessionEvent(
            OmcHostInboundAccepted(envelope, duplicate: false),
            nowMs: nowMs,
          );
        }
        _lastCommittedRevision = revision;
        _stateChanged = true;
      }
      return;
    }

    if (payload is OmcCapabilitiesPayload) {
      adapter.applySessionEvent(
        OmcHostInboundAccepted(envelope, duplicate: false),
        nowMs: nowMs,
      );
      _stateChanged = true;
    }
  }

  void _requestGapResync(int nowMs) => requestSnapshot(
    reason: OmcHostSyncReason.revisionGap,
    scopeFlags: _resyncScope,
    nowMs: nowMs,
  );

  void _applyCommittedSnapshot(
    OmcHostCommittedSnapshot committed, {
    required int nowMs,
  }) {
    if (committed.sessionId != session.sessionId) {
      _enterRecovering(detail: 'Snapshot session mismatch', nowMs: nowMs);
      return;
    }
    adapter.applySnapshot(committed, nowMs: nowMs);
    _lastCommittedRevision = adapter.state.revision;
    _loadedScope |= committed.scopeFlags & OmcHostSnapshotScope.all;
    _pendingScope &= ~committed.scopeFlags;
    diagnostics
      ..snapshots += 1
      ..lastSnapshotMs = nowMs - _syncBeganAtMs;
    _setStatus(
      _pendingScope == 0
          ? MixerSessionStatus.ready
          : MixerSessionStatus.synchronizing,
      sessionId: session.sessionId,
      routeGeneration: _routeGeneration,
      nowMs: nowMs,
    );
    _missedHeartbeats = 0;
    _awaitingPong = false;
    _lastHeartbeatSentMs = nowMs;
    _stateChanged = true;
    _invalidateChangedTargetGestures(nowMs);
  }

  void _invalidateChangedTargetGestures(int nowMs) {
    final leases = dispatcher.activeLeases;
    if (leases.isEmpty) return;
    for (final lease in leases) {
      final currentId = _targetIdForContext(lease.domain, lease.slot);
      final trackChanged = currentId.isEmpty || currentId != lease.trackId;
      if (trackChanged) {
        final result = dispatcher.endGesture(
          protocol: SurfaceProtocol.openHostProtocol,
          currentRouteGeneration: lease.routeGeneration,
          currentHostSessionId: lease.hostSessionId,
          currentTrackId: lease.trackId,
          domain: lease.domain,
          slot: lease.slot,
          paramIndex: lease.paramIndex,
          owner: lease.owner,
          finalValue14: 0,
          cancelled: true,
          nowMs: nowMs,
          group: _group,
        );
        _outbound.addAll(result.midiEvents);
      }
    }
  }

  void _releaseChangedOrProtectedGestures(int nowMs) {
    if (!dispatcher.hasAnyLease) return;
    _outbound.addAll(
      dispatcher.releaseAllLeases(
        protocol: SurfaceProtocol.openHostProtocol,
        nowMs: nowMs,
        group: _group,
        cancelled: true,
        emitRelease: hasRoute,
      ),
    );
    _deferredBankActions.clear();
  }

  void _startNegotiation(int nowMs) {
    _handshakeStep = 0;
    _sendHandshake(nowMs);
    _setStatus(
      MixerSessionStatus.negotiating,
      sessionId: 0,
      routeGeneration: _routeGeneration,
      nowMs: nowMs,
    );
  }

  void _sendHandshake(int nowMs) {
    _lastHandshakeSentMs = nowMs;
    final words = session.beginHandshake(
      clientName: clientName,
      requestedCapabilities: requestedCapabilities,
      nowMs: nowMs,
      group: _group,
    );
    _enqueueUmpWords(words, nowMs);
  }

  void _sendPing(int nowMs) {
    _awaitingPong = true;
    _lastHeartbeatSentMs = nowMs;
    session.enqueue(OmcPingPayload(_nextPingNonce++), immediatePreempt: true);
    _enqueueUmpWords(session.drainOutboundUmp(nowMs, group: _group), nowMs);
  }

  void _enterRecovering({required String detail, required int nowMs}) {
    diagnostics
      ..recoveries += 1
      ..lastProblem = detail;
    stager.invalidate();
    _deferredBankActions.clear();
    _foregroundProbePending = false;
    _awaitingPong = false;
    _pendingScope = 0;
    _loadedScope = 0;
    _recoveringEnteredAtMs = nowMs;
    if (hasRoute && dispatcher.hasAnyLease && session.sessionId != 0) {
      _outbound.addAll(
        dispatcher.releaseAllLeases(
          protocol: SurfaceProtocol.openHostProtocol,
          nowMs: nowMs,
          group: _group,
          cancelled: true,
          emitRelease: true,
        ),
      );
    } else {
      dispatcher.clearLeases();
    }
    if (hasRoute && session.sessionId != 0) {
      session.enqueue(OmcPingPayload(_nextPingNonce++), immediatePreempt: true);
      _enqueueUmpWords(session.drainOutboundUmp(nowMs, group: _group), nowMs);
    }
    _setStatus(
      MixerSessionStatus.recovering,
      sessionId: session.sessionId,
      routeGeneration: _routeGeneration,
      detail: detail,
      nowMs: nowMs,
    );
  }

  void _pollSessionRetries(int nowMs) {
    final retries = session.pollRetries(
      nowMs,
      group: _group,
      skipCoordinatorManaged: true,
    );
    _enqueueUmpWords(retries.retryUmp, nowMs);
    for (final event in retries.events) {
      _handleSessionEvent(event, nowMs: nowMs);
    }
  }

  void _setStatus(
    MixerSessionStatus next, {
    int? sessionId,
    int? routeGeneration,
    bool clearRouteGeneration = false,
    String detail = '',
    bool clearStrips = false,
    required int nowMs,
  }) {
    _status = next;
    adapter.setSessionStatus(
      next,
      sessionId: sessionId,
      routeGeneration: routeGeneration,
      clearRouteGeneration: clearRouteGeneration,
      detail: detail,
      clearStrips: clearStrips,
      nowMs: nowMs,
    );
    _stateChanged = true;
  }

  void _resetHealthState() {
    _handshakeStep = 0;
    _lastHandshakeSentMs = 0;
    _snapshotStartedAtMs = 0;
    _pendingScope = 0;
    _loadedScope = 0;
    _lastHeartbeatSentMs = 0;
    _lastHostRxMs = 0;
    _missedHeartbeats = 0;
    _awaitingPong = false;
    _foregroundProbePending = false;
    _recoveringEnteredAtMs = 0;
  }

  void _enqueueUmpWords(List<int> words, int nowMs) {
    for (final word in words) {
      _outbound.add(MidiEvent(word, nowMs, isFinal: true));
    }
  }

  String _trackIdForSlot(int slot) {
    if (slot < 0 || slot >= MixerState.totalSlots) return '';
    return adapter.state.stripAt(slot).trackId;
  }

  String _targetIdForContext(OmcHostDomain domain, int slot) {
    if (domain == OmcHostDomain.mixer) {
      return _trackIdForSlot(slot);
    }
    // The host's own selection wins: the selected track may be outside the bank.
    final selectedId = adapter.state.bank.selectedTrackId;
    if (selectedId.isNotEmpty) return selectedId;
    return adapter.state.selectedStrip?.trackId ?? '';
  }

  static bool _isSnapshotRecord(OmcHostPayload payload) =>
      payload is OmcSnapshotBeginPayload ||
      payload is OmcStripStatePayload ||
      payload is OmcParameterStatePayload ||
      payload is OmcSnapshotEndPayload;

  static bool _isBankAction(TransportAction action) =>
      action == TransportAction.bankLeft ||
      action == TransportAction.bankRight ||
      action == TransportAction.channelLeft ||
      action == TransportAction.channelRight;
}
