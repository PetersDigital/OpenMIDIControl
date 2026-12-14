// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

import '../omc_host/omc_host_message.dart';
import '../omc_host/omc_host_protocol_node.dart';
import '../omc_host/omc_host_session.dart';
import '../omc_host/omc_host_snapshot.dart';
import 'mixer_state.dart';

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

  MixerState setSessionStatus(
    MixerSessionStatus status, {
    int? sessionId,
    int? routeGeneration,
    bool clearRouteGeneration = false,
    String? detail,
    bool clearStrips = false,
    int nowMs = 0,
  }) {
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
          final p = envelope.payload as OmcParameterStatePayload;
          _state = _state
              .replaceParameter(
                p.domain,
                p.slot,
                p.paramIndex,
                MixerParameterState(
                  availability: _mapAvailability(p.availability),
                  value14: p.value14.clamp(0, 16383),
                  boolValue: p.value14 >= 8192,
                  label: p.label,
                  display: p.display,
                  units: p.units,
                  updatedAtMs: nowMs,
                ),
              )
              .copyWith(revision: p.revision, updatedAtMs: nowMs);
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
            return _mapStrip(raw, snapshot.sessionId, nowMs);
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
      nextParams[(
        domain: p.domain,
        slot: p.slot,
        paramIndex: p.paramIndex,
      )] = MixerParameterState(
        availability: _mapAvailability(p.availability),
        value14: p.value14,
        boolValue: p.value14 >= 8192,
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
    for (final delta in snapshot.bufferedDeltas) {
      applyDelta(delta, nowMs: nowMs);
    }
    return _state;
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
        final current = _state.stripAt(strip);
        final clamped = value14.clamp(0, 16383);
        _state = _state
            .replaceStrip(
              strip,
              current.copyWith(
                volume: current.volume.copyWith(
                  availability: MixerAvailability.available,
                  value14: clamped,
                  display: clamped != current.volume.value14
                      ? ''
                      : current.volume.display,
                  updatedAtMs: nowMs,
                ),
                updatedAtMs: nowMs,
              ),
            )
            .copyWith(updatedAtMs: nowMs);
        return _state;

      case OmcHostPanFeedback(:final strip, :final value14):
        if (strip < 0 || strip >= MixerState.totalSlots) return _state;
        final current = _state.stripAt(strip);
        final clamped = value14.clamp(0, 16383);
        _state = _state
            .replaceStrip(
              strip,
              current.copyWith(
                pan: current.pan.copyWith(
                  availability: MixerAvailability.available,
                  value14: clamped,
                  display: clamped != current.pan.value14
                      ? ''
                      : current.pan.display,
                  updatedAtMs: nowMs,
                ),
                updatedAtMs: nowMs,
              ),
            )
            .copyWith(updatedAtMs: nowMs);
        return _state;
    }
  }

  MixerState applyDelta(OmcDeltaPayload delta, {int nowMs = 0}) {
    if (delta.kind == OmcHostDeltaKind.parameter) {
      final domain = OmcHostDomain.fromId((delta.slot >>> 4) & 0x0F);
      final slotIdx = delta.slot & 0x0F;
      if (domain == null) return _state;
      final existing = _state.parameterAt(domain, slotIdx, delta.fieldOrParam);
      final availability = _mapAvailability(delta.availability);
      _state = _state
          .replaceParameter(
            domain,
            slotIdx,
            delta.fieldOrParam,
            existing.copyWith(
              availability: availability,
              value14: delta.value14,
              boolValue: delta.value14 >= 8192,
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
          value14:
              (strip.volume.updatedAtMs > 0 &&
                  (nowMs - strip.volume.updatedAtMs) < 350)
              ? strip.volume.value14
              : delta.value14,
          display: delta.text,
          units: delta.units,
          updatedAtMs: nowMs,
        ),
        updatedAtMs: nowMs,
      ),
      1 => strip.copyWith(
        pan: strip.pan.copyWith(
          availability: availability,
          value14:
              (strip.pan.updatedAtMs > 0 &&
                  (nowMs - strip.pan.updatedAtMs) < 350)
              ? strip.pan.value14
              : delta.value14,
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
    final nextBank = delta.fieldOrParam == 7 && delta.value14 != 0
        ? _state.bank.copyWith(
            selectedSlot: delta.slot,
            selectedTrackId: updated.trackId,
          )
        : null;
    _state = _state
        .replaceStrip(delta.slot, updated)
        .copyWith(bank: nextBank, revision: delta.revision, updatedAtMs: nowMs);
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
