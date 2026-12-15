// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

import '../omc_host/omc_host_message.dart';
import '../omc_host/omc_host_protocol_node.dart';
import '../omc_host/omc_host_session.dart';
import '../omc_host/omc_host_snapshot.dart';
import 'mixer_state.dart';
import 'surface_action_dispatcher.dart' show SurfaceStripButton;

/// Projects OMC-HP snapshots, deltas, and real-time feedback into [MixerState].
final class OmcHostMixerAdapter {
  OmcHostMixerAdapter();

  MixerState _state = MixerState(
    session: const HostSessionState(
      status: MixerSessionStatus.disabled,
      protocol: SurfaceProtocol.openHostProtocol,
    ),
  );

  MixerState get state => _state;

  /// Delta text trails live values; within this window its value is outdated.
  static const int _liveValueWindowMs = 350;

  /// Strip switches share the motion map above the two continuous fields.
  static const int _switchParamBase = 16;

  /// When each control last moved through live feedback or a local touch.
  final Map<MixerParameterKey, int> _movedAtMs = <MixerParameterKey, int>{};

  /// How close a host value must come to a released position to confirm it.
  static const int _releaseMatchTolerance = 4;

  /// A host that never reports a released fader's position is followed after
  /// this long, as a stepped or clamped value would be.
  static const int _liveReleaseHoldMs = 1500;

  /// Display text trails further: up to 2 s during Cubase playback.
  static const int _textReleaseHoldMs = 4000;

  /// Released faders, pans and sliders waiting for the host to report their position,
  /// on the live path and the text path. Values sent before the host applied
  /// the release arrive in the meantime, and would move the control back.
  final Map<MixerParameterKey, _ReleaseHold> _liveHolds =
      <MixerParameterKey, _ReleaseHold>{};
  final Map<MixerParameterKey, _ReleaseHold> _textHolds =
      <MixerParameterKey, _ReleaseHold>{};
  int? _snapshotBeganMs;

  static MixerParameterKey _key(OmcHostDomain domain, int slot, int param) =>
      (domain: domain, slot: slot, paramIndex: param);

  void _noteMoved(OmcHostDomain domain, int slot, int param, int nowMs) =>
      _movedAtMs[_key(domain, slot, param)] = nowMs;

  /// Holds host values for a fader, pan or slider the finger has just released.
  void noteLocalRelease(
    OmcHostDomain domain,
    int slot,
    int paramIndex,
    int value14, {
    required int nowMs,
  }) {
    if (domain == OmcHostDomain.mixer
        ? paramIndex > 1
        : _isSwitch(domain, paramIndex)) {
      return;
    }
    final key = _key(domain, slot, paramIndex);
    _liveHolds[key] = _ReleaseHold(value14, nowMs);
    _textHolds[key] = _ReleaseHold(value14, nowMs);
  }

  /// Whether [value14] predates the control's release. A value that matches the
  /// release, or arrives after the hold, ends it.
  static bool _heldBack(
    Map<MixerParameterKey, _ReleaseHold> holds,
    MixerParameterKey key,
    int value14,
    int nowMs,
    int holdMs,
  ) {
    final hold = holds[key];
    if (hold == null) return false;
    if ((value14 - hold.value14).abs() <= _releaseMatchTolerance ||
        nowMs - hold.sinceMs >= holdMs) {
      holds.remove(key);
      return false;
    }
    hold.waiting = value14;
    return true;
  }

  /// Ends holds the host never confirmed, taking the last live value it sent.
  /// Returns whether a control moved.
  bool expireReleaseHolds(int nowMs) {
    _textHolds.removeWhere(
      (_, hold) => nowMs - hold.sinceMs >= _textReleaseHoldMs,
    );
    final expired = [
      for (final entry in _liveHolds.entries)
        if (nowMs - entry.value.sinceMs >= _liveReleaseHoldMs) entry,
    ];
    var moved = false;
    for (final MapEntry(:key, value: hold) in expired) {
      _liveHolds.remove(key);
      final waiting = hold.waiting;
      if (waiting == null) continue;
      applyRouterFeedback(switch (key) {
        (domain: OmcHostDomain.mixer, :final slot, paramIndex: 0) =>
          OmcHostFaderFeedback(strip: slot, value14: waiting),
        (domain: OmcHostDomain.mixer, :final slot, paramIndex: _) =>
          OmcHostPanFeedback(strip: slot, value14: waiting),
        (:final domain, :final slot, :final paramIndex) =>
          OmcHostParameterFeedback(
            domain: domain,
            slot: slot,
            paramIndex: paramIndex,
            value14: waiting,
          ),
      }, nowMs: nowMs);
      moved = true;
    }
    return moved;
  }

  bool _movedRecently(OmcHostDomain domain, int slot, int param, int nowMs) {
    final movedAt = _movedAtMs[_key(domain, slot, param)];
    return movedAt != null && nowMs - movedAt < _liveValueWindowMs;
  }

  /// EQ band on/bypass, and send on and pre/post.
  static bool _isSwitch(OmcHostDomain domain, int param) => switch (domain) {
    OmcHostDomain.eq => param == 0,
    OmcHostDomain.send => param == 1 || param == 2,
    _ => false,
  };

  /// A moving control ignores older record values. Switches take them, so a
  /// lost live message cannot leave one in the wrong position.
  bool _keepsLiveValue(OmcHostDomain domain, int slot, int param, int nowMs) =>
      !_isSwitch(domain, param) && _movedRecently(domain, slot, param, nowMs);

  /// Marks the start of a snapshot so newer live values survive its commit.
  void noteSnapshotBegan(int nowMs) => _snapshotBeganMs = nowMs;

  bool _movedDuringSnapshot(OmcHostDomain domain, int slot, int param) {
    final began = _snapshotBeganMs;
    final movedAt = _movedAtMs[_key(domain, slot, param)];
    return began != null && movedAt != null && movedAt >= began;
  }

  /// Applies an accepted touch value at once. The host text follows later.
  MixerState applyLocalWrite(
    OmcHostDomain domain,
    int slot,
    int paramIndex,
    int value14, {
    int nowMs = 0,
  }) {
    _liveHolds.remove(_key(domain, slot, paramIndex));
    _textHolds.remove(_key(domain, slot, paramIndex));
    if (domain == OmcHostDomain.mixer) {
      return applyRouterFeedback(
        paramIndex == 0
            ? OmcHostFaderFeedback(strip: slot, value14: value14)
            : OmcHostPanFeedback(strip: slot, value14: value14),
        nowMs: nowMs,
      );
    }
    return applyRouterFeedback(
      OmcHostParameterFeedback(
        domain: domain,
        slot: slot,
        paramIndex: paramIndex,
        value14: value14,
      ),
      nowMs: nowMs,
    );
  }

  /// Applies a live parameter record, keeping a value that is being moved.
  MixerState applyParameterState(
    OmcParameterStatePayload payload, {
    bool textOnly = false,
    int nowMs = 0,
  }) {
    final existing = _state.parameterAt(
      payload.domain,
      payload.slot,
      payload.paramIndex,
    );
    final keepValue =
        textOnly ||
        _heldBack(
          _textHolds,
          _key(payload.domain, payload.slot, payload.paramIndex),
          payload.value14,
          nowMs,
          _textReleaseHoldMs,
        ) ||
        _keepsLiveValue(
          payload.domain,
          payload.slot,
          payload.paramIndex,
          nowMs,
        );
    final value14 = keepValue
        ? existing.value14
        : payload.value14.clamp(0, 16383);
    _state = _state
        .replaceParameter(
          payload.domain,
          payload.slot,
          payload.paramIndex,
          MixerParameterState(
            availability: _mapAvailability(payload.availability),
            value14: value14,
            boolValue: value14 >= 8192,
            label: payload.label,
            display: payload.display,
            units: payload.units,
            updatedAtMs: nowMs,
          ),
        )
        .copyWith(revision: payload.revision, updatedAtMs: nowMs);
    return _state;
  }

  MixerState setSessionStatus(
    MixerSessionStatus status, {
    int? sessionId,
    int? routeGeneration,
    bool clearRouteGeneration = false,
    String? detail,
    bool clearStrips = false,
    int nowMs = 0,
  }) {
    if (clearStrips) {
      _movedAtMs.clear();
      _liveHolds.clear();
      _textHolds.clear();
      _snapshotBeganMs = null;
    }
    _state = _state.copyWith(
      session: _state.session.copyWith(
        status: status,
        protocol: SurfaceProtocol.openHostProtocol,
        sessionId: sessionId,
        routeGeneration: routeGeneration,
        clearRouteGeneration: clearRouteGeneration,
        detail: detail,
      ),
      strips: clearStrips
          ? List<MixerStripState>.generate(
              MixerState.totalSlots,
              (i) => MixerStripState(slot: i),
            )
          : null,
      updatedAtMs: nowMs,
    );
    return _state;
  }

  MixerState applySessionEvent(
    OmcHostSessionEvent event, {
    OmcHostSessionLifecycle? lifecycle,
    int? routeGeneration,
    int nowMs = 0,
  }) {
    switch (event) {
      case OmcHostSessionEstablished():
        _state = _state.copyWith(
          session: _state.session.copyWith(
            status: MixerSessionStatus.synchronizing,
            protocol: SurfaceProtocol.openHostProtocol,
            sessionId: event.sessionId,
            routeGeneration: routeGeneration,
            adapterName: event.adapterName,
            hostVersion: event.hostVersion,
            detail: '',
          ),
          capabilities: event.capabilities,
          updatedAtMs: nowMs,
        );
      case OmcHostSessionIncompatible():
        _state = _state.copyWith(
          session: _state.session.copyWith(
            status: MixerSessionStatus.incompatible,
            detail: event.detail,
          ),
          updatedAtMs: nowMs,
        );
      case OmcHostInboundAccepted(:final envelope):
        if (envelope.payload case OmcCapabilitiesPayload(:final capabilities)) {
          _state = _state.copyWith(
            capabilities: capabilities,
            updatedAtMs: nowMs,
          );
        } else if (envelope.payload case OmcDeltaPayload()) {
          applyDelta(envelope.payload as OmcDeltaPayload, nowMs: nowMs);
        } else if (envelope.payload case OmcTransportStatePayload()) {
          _applyTransport(
            envelope.payload as OmcTransportStatePayload,
            nowMs: nowMs,
          );
        } else if (envelope.payload case OmcBankStatePayload()) {
          _applyBank(envelope.payload as OmcBankStatePayload, nowMs: nowMs);
        } else if (envelope.payload case OmcParameterStatePayload()) {
          applyParameterState(
            envelope.payload as OmcParameterStatePayload,
            nowMs: nowMs,
          );
        }
      case OmcHostAckReceived():
      case OmcHostNackReceived():
      case OmcHostRetryExhausted():
      case OmcHostStaleDropped():
        break;
    }
    if (lifecycle == OmcHostSessionLifecycle.negotiating) {
      _state = _state.copyWith(
        session: _state.session.copyWith(
          status: MixerSessionStatus.negotiating,
        ),
        updatedAtMs: nowMs,
      );
    }
    return _state;
  }

  MixerState applySnapshot(OmcHostCommittedSnapshot snapshot, {int nowMs = 0}) {
    final includeMixer =
        (snapshot.scopeFlags & OmcHostSnapshotScope.mixer) != 0;
    final strips = includeMixer
        ? List<MixerStripState>.generate(MixerState.totalSlots, (slot) {
            final raw = snapshot.strips[slot];
            if (raw == null || !raw.present) {
              return MixerStripState(
                slot: slot,
                present: false,
                sessionId: snapshot.sessionId,
                updatedAtMs: nowMs,
              );
            }
            return _keepNewerLiveState(
              _mapStrip(raw, snapshot.sessionId, nowMs),
              _state.stripAt(slot),
            );
          })
        : null;

    final nextParams = Map<MixerParameterKey, MixerParameterState>.from(
      _state.parameters,
    );
    if ((snapshot.scopeFlags & OmcHostSnapshotScope.quickControls) != 0) {
      nextParams.removeWhere(
        (key, _) => key.domain == OmcHostDomain.quickControl,
      );
    }
    if ((snapshot.scopeFlags & OmcHostSnapshotScope.eq) != 0) {
      nextParams.removeWhere((key, _) => key.domain == OmcHostDomain.eq);
    }
    if ((snapshot.scopeFlags & OmcHostSnapshotScope.sends) != 0) {
      nextParams.removeWhere((key, _) => key.domain == OmcHostDomain.send);
    }
    for (final p in snapshot.parameters) {
      final key = _key(p.domain, p.slot, p.paramIndex);
      final live = _movedDuringSnapshot(p.domain, p.slot, p.paramIndex)
          ? _state.parameters[key]
          : null;
      final value14 = live?.value14 ?? p.value14;
      nextParams[key] = MixerParameterState(
        availability: _mapAvailability(p.availability),
        value14: value14,
        boolValue: value14 >= 8192,
        label: p.label,
        display: p.display,
        units: p.units,
        updatedAtMs: nowMs,
      );
    }

    var next = _state.copyWith(
      session: _state.session.copyWith(
        status: MixerSessionStatus.ready,
        sessionId: snapshot.sessionId,
      ),
      strips: strips,
      parameters: nextParams,
      revision: snapshot.revision,
      updatedAtMs: nowMs,
    );

    if (snapshot.bank case final bank?) {
      next = next.copyWith(
        bank: next.bank.copyWith(
          bankOffset: bank.bankOffset,
          totalVisibleTracks: bank.totalVisibleTracks,
          followLocked: bank.followLocked,
          selectedSlot: bank.selectedSlot,
          selectedTrackId: bank.selectedTrackId,
        ),
      );
    }
    if (snapshot.transport case final transport?) {
      next = _withTransport(next, transport, nowMs);
    }

    _state = next;
    _snapshotBeganMs = null;
    for (final delta in snapshot.bufferedDeltas) {
      applyDelta(delta, nowMs: nowMs);
    }
    return _state;
  }

  /// Meter levels are never part of a snapshot, and live values that changed while
  /// it was in transit are newer than its records. The clip light is: a reloaded
  /// script reports one Cubase cleared meanwhile only there.
  MixerStripState _keepNewerLiveState(
    MixerStripState next,
    MixerStripState live,
  ) {
    MixerParameterState value(
      int param,
      MixerParameterState fromSnapshot,
      MixerParameterState current,
    ) => _movedDuringSnapshot(OmcHostDomain.mixer, next.slot, param)
        ? fromSnapshot.copyWith(
            value14: current.value14,
            boolValue: current.boolValue,
          )
        : fromSnapshot;
    MixerParameterState button(
      SurfaceStripButton button,
      MixerParameterState fromSnapshot,
      MixerParameterState current,
    ) => value(_switchParamBase + button.index, fromSnapshot, current);

    final clipped = next.meter.overload;
    return next.copyWith(
      meter: live.meter.isAvailable || clipped
          ? MixerMeterState(
              availability: MixerAvailability.available,
              level: live.meter.level,
              levelCode: live.meter.levelCode,
              aboveRange: live.meter.aboveRange,
              overload: clipped,
              updatedAtMs: live.meter.updatedAtMs,
            )
          : live.meter,
      volume: value(0, next.volume, live.volume),
      pan: value(1, next.pan, live.pan),
      recordEnable: button(
        SurfaceStripButton.recordArm,
        next.recordEnable,
        live.recordEnable,
      ),
      solo: button(SurfaceStripButton.solo, next.solo, live.solo),
      mute: button(SurfaceStripButton.mute, next.mute, live.mute),
      selected: button(SurfaceStripButton.select, next.selected, live.selected),
      monitor: button(SurfaceStripButton.monitor, next.monitor, live.monitor),
      listen: button(SurfaceStripButton.listen, next.listen, live.listen),
      editorOpen: button(
        SurfaceStripButton.editor,
        next.editorOpen,
        live.editorOpen,
      ),
      instrumentOpen: button(
        SurfaceStripButton.instrument,
        next.instrumentOpen,
        live.instrumentOpen,
      ),
      automationRead: button(
        SurfaceStripButton.automationRead,
        next.automationRead,
        live.automationRead,
      ),
      automationWrite: button(
        SurfaceStripButton.automationWrite,
        next.automationWrite,
        live.automationWrite,
      ),
    );
  }

  MixerState applyRouterFeedback(
    OmcHostRouterFeedback feedback, {
    int nowMs = 0,
  }) {
    switch (feedback) {
      case OmcHostMeterFeedback(:final strip, :final level7):
        if (strip < 0 || strip >= MixerState.totalSlots) return _state;
        final current = _state.stripAt(strip);
        _state = _state
            .replaceStrip(
              strip,
              current.copyWith(
                meter: MixerMeterState(
                  availability: MixerAvailability.available,
                  level: level7.clamp(0, 127) / 127.0,
                  levelCode: level7,
                  overload: current.meter.overload,
                  updatedAtMs: nowMs,
                ),
                updatedAtMs: nowMs,
              ),
            )
            .copyWith(updatedAtMs: nowMs);
        return _state;

      case OmcHostClipFeedback(:final strip, :final clipped):
        if (strip < 0 || strip >= MixerState.totalSlots) return _state;
        final current = _state.stripAt(strip);
        _state = _state
            .replaceStrip(
              strip,
              current.copyWith(
                meter: MixerMeterState(
                  availability: MixerAvailability.available,
                  level: current.meter.level,
                  levelCode: current.meter.levelCode,
                  overload: clipped,
                  updatedAtMs: nowMs,
                ),
                updatedAtMs: nowMs,
              ),
            )
            .copyWith(updatedAtMs: nowMs);
        return _state;

      case OmcHostFaderFeedback(:final strip, :final value14):
        if (strip < 0 || strip >= MixerState.totalSlots) return _state;
        if (_heldBack(
          _liveHolds,
          _key(OmcHostDomain.mixer, strip, 0),
          value14,
          nowMs,
          _liveReleaseHoldMs,
        )) {
          return _state;
        }
        final current = _state.stripAt(strip);
        _noteMoved(OmcHostDomain.mixer, strip, 0, nowMs);
        _state = _state
            .replaceStrip(
              strip,
              current.copyWith(
                volume: current.volume.copyWith(
                  availability: MixerAvailability.available,
                  value14: value14.clamp(0, 16383),
                  updatedAtMs: nowMs,
                ),
                updatedAtMs: nowMs,
              ),
            )
            .copyWith(updatedAtMs: nowMs);
        return _state;

      case OmcHostPanFeedback(:final strip, :final value14):
        if (strip < 0 || strip >= MixerState.totalSlots) return _state;
        if (_heldBack(
          _liveHolds,
          _key(OmcHostDomain.mixer, strip, 1),
          value14,
          nowMs,
          _liveReleaseHoldMs,
        )) {
          return _state;
        }
        final current = _state.stripAt(strip);
        _noteMoved(OmcHostDomain.mixer, strip, 1, nowMs);
        _state = _state
            .replaceStrip(
              strip,
              current.copyWith(
                pan: current.pan.copyWith(
                  availability: MixerAvailability.available,
                  value14: value14.clamp(0, 16383),
                  updatedAtMs: nowMs,
                ),
                updatedAtMs: nowMs,
              ),
            )
            .copyWith(updatedAtMs: nowMs);
        return _state;

      case OmcHostParameterFeedback(
        :final domain,
        :final slot,
        :final paramIndex,
        :final value14,
      ):
        // Until its page is loaded there is no label or range to show it with.
        final existing = _state.parameters[_key(domain, slot, paramIndex)];
        if (existing == null) return _state;
        if (_heldBack(
          _liveHolds,
          _key(domain, slot, paramIndex),
          value14,
          nowMs,
          _liveReleaseHoldMs,
        )) {
          return _state;
        }
        _noteMoved(domain, slot, paramIndex, nowMs);
        final clamped = value14.clamp(0, 16383);
        _state = _state
            .replaceParameter(
              domain,
              slot,
              paramIndex,
              existing.copyWith(
                value14: clamped,
                boolValue: clamped >= 8192,
                updatedAtMs: nowMs,
              ),
            )
            .copyWith(updatedAtMs: nowMs);
        return _state;

      case OmcHostStripButtonFeedback(:final strip, :final note, :final lit):
        if (strip < 0 || strip >= MixerState.totalSlots) return _state;
        final current = _state.stripAt(strip);
        _noteMoved(OmcHostDomain.mixer, strip, _switchParamBase + note, nowMs);
        MixerParameterState boolVal(MixerParameterState existing) =>
            existing.copyWith(
              availability: MixerAvailability.available,
              value14: lit ? 16383 : 0,
              boolValue: lit,
              updatedAtMs: nowMs,
            );
        final updated = switch (note) {
          0 => current.copyWith(
            recordEnable: boolVal(current.recordEnable),
            updatedAtMs: nowMs,
          ),
          1 => current.copyWith(
            solo: boolVal(current.solo),
            updatedAtMs: nowMs,
          ),
          2 => current.copyWith(
            mute: boolVal(current.mute),
            updatedAtMs: nowMs,
          ),
          3 => current.copyWith(
            selected: boolVal(current.selected),
            updatedAtMs: nowMs,
          ),
          4 => current.copyWith(
            monitor: boolVal(current.monitor),
            updatedAtMs: nowMs,
          ),
          5 => current.copyWith(
            listen: boolVal(current.listen),
            updatedAtMs: nowMs,
          ),
          6 => current.copyWith(
            editorOpen: boolVal(current.editorOpen),
            updatedAtMs: nowMs,
          ),
          7 => current.copyWith(
            instrumentOpen: boolVal(current.instrumentOpen),
            updatedAtMs: nowMs,
          ),
          9 => current.copyWith(
            automationRead: boolVal(current.automationRead),
            updatedAtMs: nowMs,
          ),
          10 => current.copyWith(
            automationWrite: boolVal(current.automationWrite),
            updatedAtMs: nowMs,
          ),
          _ => current,
        };
        _state = _state
            .replaceStrip(strip, updated)
            .copyWith(updatedAtMs: nowMs);
        return _state;

      case OmcHostTransportLedFeedback(:final note, :final lit):
        MixerParameterState flagVal(bool value) => MixerParameterState(
          availability: MixerAvailability.available,
          value14: value ? 16383 : 0,
          boolValue: value,
          updatedAtMs: nowMs,
        );
        final nextTransport = switch (note) {
          0 => _state.transport.copyWith(playing: flagVal(lit)),
          1 when lit => _state.transport.copyWith(playing: flagVal(false)),
          2 => _state.transport.copyWith(recording: flagVal(lit)),
          3 => _state.transport.copyWith(cycle: flagVal(lit)),
          _ => null,
        };
        if (nextTransport == null) return _state;
        _state = _state.copyWith(transport: nextTransport, updatedAtMs: nowMs);
        return _state;
    }
  }

  /// Applies a live text/value record. The value is skipped when [textOnly] is
  /// set or when the control is moving, because live feedback is newer.
  MixerState applyDelta(
    OmcDeltaPayload delta, {
    bool textOnly = false,
    int nowMs = 0,
  }) {
    if (delta.kind == OmcHostDeltaKind.parameter) {
      final domain = OmcHostDomain.fromId((delta.slot >>> 4) & 0x0F);
      final slotIdx = delta.slot & 0x0F;
      if (domain == null) return _state;
      final existing = _state.parameterAt(domain, slotIdx, delta.fieldOrParam);
      final availability = _mapAvailability(delta.availability);
      final value14 =
          textOnly ||
              _heldBack(
                _textHolds,
                _key(domain, slotIdx, delta.fieldOrParam),
                delta.value14,
                nowMs,
                _textReleaseHoldMs,
              ) ||
              _keepsLiveValue(domain, slotIdx, delta.fieldOrParam, nowMs)
          ? existing.value14
          : delta.value14;
      _state = _state
          .replaceParameter(
            domain,
            slotIdx,
            delta.fieldOrParam,
            existing.copyWith(
              availability: availability,
              value14: value14,
              boolValue: value14 >= 8192,
              display: delta.text,
              units: delta.units,
              updatedAtMs: nowMs,
            ),
          )
          .copyWith(revision: delta.revision, updatedAtMs: nowMs);
      return _state;
    }
    if (delta.kind != OmcHostDeltaKind.stripField ||
        delta.slot < 0 ||
        delta.slot >= MixerState.totalSlots) {
      return _state;
    }
    final strip = _state.stripAt(delta.slot);
    final releaseHeld =
        delta.fieldOrParam <= 1 &&
        !textOnly &&
        _heldBack(
          _textHolds,
          _key(OmcHostDomain.mixer, delta.slot, delta.fieldOrParam),
          delta.value14,
          nowMs,
          _textReleaseHoldMs,
        );
    bool keepsValue(int param) =>
        textOnly ||
        releaseHeld ||
        _movedRecently(OmcHostDomain.mixer, delta.slot, param, nowMs);
    final availability = _mapAvailability(delta.availability);
    MixerParameterState boolParam(MixerParameterState existing) =>
        existing.copyWith(
          availability: availability,
          value14: delta.value14,
          boolValue: delta.value14 != 0,
          updatedAtMs: nowMs,
        );
    final updated = switch (delta.fieldOrParam) {
      0 => strip.copyWith(
        volume: strip.volume.copyWith(
          availability: availability,
          value14: keepsValue(0) ? strip.volume.value14 : delta.value14,
          display: delta.text,
          units: delta.units,
          updatedAtMs: nowMs,
        ),
        updatedAtMs: nowMs,
      ),
      1 => strip.copyWith(
        pan: strip.pan.copyWith(
          availability: availability,
          value14: keepsValue(1) ? strip.pan.value14 : delta.value14,
          display: delta.text,
          units: delta.units,
          updatedAtMs: nowMs,
        ),
        updatedAtMs: nowMs,
      ),
      2 => strip.copyWith(mute: boolParam(strip.mute), updatedAtMs: nowMs),
      3 => strip.copyWith(solo: boolParam(strip.solo), updatedAtMs: nowMs),
      4 => strip.copyWith(
        recordEnable: boolParam(strip.recordEnable),
        updatedAtMs: nowMs,
      ),
      5 => strip.copyWith(
        monitor: boolParam(strip.monitor),
        updatedAtMs: nowMs,
      ),
      6 => strip.copyWith(listen: boolParam(strip.listen), updatedAtMs: nowMs),
      7 => strip.copyWith(
        selected: boolParam(strip.selected),
        updatedAtMs: nowMs,
      ),
      8 => strip.copyWith(
        automationRead: boolParam(strip.automationRead),
        updatedAtMs: nowMs,
      ),
      9 => strip.copyWith(
        automationWrite: boolParam(strip.automationWrite),
        updatedAtMs: nowMs,
      ),
      10 => strip.copyWith(
        editorOpen: boolParam(strip.editorOpen),
        updatedAtMs: nowMs,
      ),
      11 => strip.copyWith(
        instrumentOpen: boolParam(strip.instrumentOpen),
        updatedAtMs: nowMs,
      ),
      _ => strip,
    };
    _state = _state
        .replaceStrip(delta.slot, updated)
        .copyWith(revision: delta.revision, updatedAtMs: nowMs);
    return _state;
  }

  void _applyTransport(OmcTransportStatePayload payload, {int nowMs = 0}) {
    _state = _withTransport(_state, payload, nowMs);
  }

  void _applyBank(OmcBankStatePayload payload, {int nowMs = 0}) {
    _state = _state.copyWith(
      bank: _state.bank.copyWith(
        bankOffset: payload.bankOffset,
        totalVisibleTracks: payload.totalVisibleTracks,
        followLocked: payload.followLocked,
        selectedSlot: payload.selectedSlot,
        selectedTrackId: payload.selectedTrackId,
      ),
      revision: payload.revision,
      updatedAtMs: nowMs,
    );
  }

  static MixerState _withTransport(
    MixerState base,
    OmcTransportStatePayload payload,
    int nowMs,
  ) {
    MixerParameterState flagParam(int bit) => MixerParameterState(
      availability: MixerAvailability.available,
      boolValue: (payload.flags & bit) != 0,
      updatedAtMs: nowMs,
    );
    return base.copyWith(
      transport: base.transport.copyWith(
        playing: flagParam(OmcHostTransportFlag.playing),
        recording: flagParam(OmcHostTransportFlag.recording),
        cycle: flagParam(OmcHostTransportFlag.cycle),
        metronome: flagParam(OmcHostTransportFlag.metronome),
        bpmX100: payload.bpmX100,
        timeString: payload.timeString,
        timeFormat: payload.timeFormat,
      ),
      updatedAtMs: nowMs,
    );
  }

  static MixerStripState _mapStrip(
    OmcStripStatePayload s,
    int sessionId,
    int nowMs,
  ) {
    MixerParameterState switchState(int availabilityBit, int flagBit) {
      final supported = (s.availabilityMask & availabilityBit) != 0;
      return MixerParameterState(
        availability: supported
            ? MixerAvailability.available
            : MixerAvailability.unavailable,
        boolValue: supported && (s.flags & flagBit) != 0,
        updatedAtMs: nowMs,
      );
    }

    return MixerStripState(
      slot: s.slot,
      present: true,
      sessionId: sessionId,
      trackId: s.trackId,
      mixerIndex: s.mixerIndex,
      channelType: s.channelType,
      title: s.title,
      colorRgba: s.colorRgba,
      volume: MixerParameterState(
        availability: MixerAvailability.available,
        value14: s.volume14,
        label: s.title,
        display: s.volumeDisplay,
        units: 'dB',
        updatedAtMs: nowMs,
      ),
      pan: MixerParameterState(
        availability: MixerAvailability.available,
        value14: s.pan14,
        label: 'Pan',
        display: s.panDisplay,
        updatedAtMs: nowMs,
      ),
      mute: switchState(1 << 0, OmcHostStripFlag.mute),
      solo: switchState(1 << 1, OmcHostStripFlag.solo),
      recordEnable: switchState(1 << 2, OmcHostStripFlag.record),
      monitor: switchState(1 << 3, OmcHostStripFlag.monitor),
      listen: switchState(1 << 4, OmcHostStripFlag.listen),
      selected: switchState(1 << 5, OmcHostStripFlag.selected),
      automationRead: switchState(1 << 6, OmcHostStripFlag.automationRead),
      automationWrite: switchState(1 << 7, OmcHostStripFlag.automationWrite),
      editorOpen: switchState(1 << 9, OmcHostStripFlag.editorOpen),
      instrumentOpen: switchState(1 << 10, OmcHostStripFlag.instrumentOpen),
      meter: (s.flags & OmcHostStripFlag.clip) != 0
          ? MixerMeterState(
              availability: MixerAvailability.available,
              overload: true,
              updatedAtMs: nowMs,
            )
          : const MixerMeterState(),
      updatedAtMs: nowMs,
    );
  }

  static MixerAvailability _mapAvailability(OmcHostValueAvailability a) =>
      switch (a) {
        OmcHostValueAvailability.unknown => MixerAvailability.unknown,
        OmcHostValueAvailability.unavailable => MixerAvailability.unavailable,
        OmcHostValueAvailability.disabled => MixerAvailability.disabled,
        OmcHostValueAvailability.available => MixerAvailability.available,
      };
}

/// A released position the host has yet to report back.
final class _ReleaseHold {
  _ReleaseHold(this.value14, this.sinceMs);

  final int value14;
  final int sinceMs;

  /// The last live value held back, taken if the host never confirms.
  int? waiting;
}
