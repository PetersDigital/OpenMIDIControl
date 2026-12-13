// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

import '../../models/action_payload.dart';
import '../../utils/control_value_formatter.dart';
import '../mcu/mcu_codec.dart';
import '../mcu/mcu_meter_state.dart';
import '../mcu/mcu_surface_controller.dart';
import '../omc_host/omc_host_capabilities.dart';
import 'mixer_state.dart';

/// Projects MCU surface feedback into the protocol-independent [MixerState].
final class McuMixerAdapter {
  McuMixerAdapter();

  static const _mcuCapabilities = OmcHostCapabilities(
    mask:
        OmcHostCapability.meter |
        OmcHostCapability.clip |
        OmcHostCapability.timeDisplay,
    stripCount: McuCodec.trackCount,
  );

  MixerState _state = MixerState(
    session: const HostSessionState(
      status: MixerSessionStatus.disabled,
      protocol: SurfaceProtocol.mackieControl,
    ),
    capabilities: _mcuCapabilities,
  );

  MixerState get state => _state;

  MixerState updateSessionStatus(
    MixerSessionStatus status, {
    int? routeGeneration,
    int nowMs = 0,
  }) {
    _state = _state.copyWith(
      session: _state.session.copyWith(
        status: status,
        protocol: SurfaceProtocol.mackieControl,
        routeGeneration: routeGeneration,
        clearRouteGeneration: routeGeneration == null,
      ),
      updatedAtMs: nowMs,
    );
    return _state;
  }

  /// Applies a single decoded [McuFeedback] event and returns the new [MixerState].
  MixerState applyFeedback(McuFeedback feedback, {int nowMs = 0}) {
    switch (feedback) {
      case McuFaderFeedback(:final strip, :final value):
        if (strip < 0 || strip >= MixerState.totalSlots) return _state;
        final current = _state.stripAt(strip);
        final clamped = value.clamp(0, McuCodec.faderMax);
        final display = ControlValueFormatter.formatMcuDb(
          clamped / McuCodec.faderMax,
        );
        _state = _state
            .replaceStrip(
              strip,
              current.copyWith(
                present: true,
                volume: MixerParameterState(
                  availability: MixerAvailability.available,
                  value14: clamped,
                  label: current.title,
                  display: display,
                  units: 'dB',
                  updatedAtMs: nowMs,
                ),
                updatedAtMs: nowMs,
              ),
            )
            .copyWith(updatedAtMs: nowMs);
        return _state;

      case McuLcdFeedback(:final strip, :final lcd):
        if (strip < 0 || strip >= MixerState.channelStripCount) return _state;
        final current = _state.stripAt(strip);
        _state = _state
            .replaceStrip(
              strip,
              current.copyWith(
                present: lcd.hasContent || current.present,
                title: lcd.stripLabel,
                secondaryLabel: lcd.bottomText.isNotEmpty ? lcd.topText : '',
                updatedAtMs: nowMs,
              ),
            )
            .copyWith(updatedAtMs: nowMs);
        return _state;

      case McuVPotRingFeedback(:final strip, :final rawValue):
        if (strip < 0 || strip >= MixerState.channelStripCount) return _state;
        final current = _state.stripAt(strip);
        final pos = feedback.position;
        final value14 = pos >= 1 && pos <= 11
            ? (((pos - 1) / 10.0) * 16383).round()
            : current.pan.value14;
        final display = ControlValueFormatter.formatEncoder(
          McuActionPayload.vPot(strip),
          0,
          vPotRing: feedback,
        );
        _state = _state
            .replaceStrip(
              strip,
              current.copyWith(
                present: true,
                panRingMode: feedback.mode,
                panRingPosition: pos,
                panRingIndicator: feedback.indicatorLit || rawValue != 0,
                pan: MixerParameterState(
                  availability: MixerAvailability.available,
                  value14: value14,
                  label: 'Pan',
                  display: display,
                  updatedAtMs: nowMs,
                ),
                updatedAtMs: nowMs,
              ),
            )
            .copyWith(updatedAtMs: nowMs);
        return _state;

      case McuMeterFeedback(:final strip, :final code, state: final meter):
        if (strip < 0 || strip >= MixerState.channelStripCount) return _state;
        final current = _state.stripAt(strip);
        final rawLevel = meter?.level ?? (code & 0x0F);
        final normalized =
            rawLevel.clamp(0, McuMeterState.maxLevel) / McuMeterState.maxLevel;
        _state = _state
            .replaceStrip(
              strip,
              current.copyWith(
                meter: MixerMeterState(
                  availability: MixerAvailability.available,
                  level: normalized,
                  levelCode: meter?.level ?? code,
                  aboveRange: meter?.aboveRange ?? false,
                  overload: meter?.overload ?? false,
                  updatedAtMs: nowMs,
                ),
                updatedAtMs: nowMs,
              ),
            )
            .copyWith(updatedAtMs: nowMs);
        return _state;

      case McuTimecodeFeedback(state: final tc):
        _state = _state.copyWith(
          transport: _state.transport.copyWith(timeString: tc.timecode),
          updatedAtMs: nowMs,
        );
        return _state;

      case McuLampFeedback(:final note, :final state):
        _applyLamp(note, state, nowMs);
        return _state;

      case McuTimeDigitFeedback():
        return _state;
    }
  }

  void _applyLamp(int note, McuLampState lamp, int nowMs) {
    final param = MixerParameterState(
      availability: MixerAvailability.available,
      boolValue: lamp != McuLampState.off,
      flashing: lamp == McuLampState.flashing,
      updatedAtMs: nowMs,
    );
    if (note < 0x20) {
      final strip = note & 0x07;
      final group = note >>> 3;
      final current = _state.stripAt(strip);
      final updated = switch (group) {
        0 => current.copyWith(recordEnable: param, updatedAtMs: nowMs),
        1 => current.copyWith(solo: param, updatedAtMs: nowMs),
        2 => current.copyWith(mute: param, updatedAtMs: nowMs),
        3 => current.copyWith(selected: param, updatedAtMs: nowMs),
        _ => current,
      };
      var bank = _state.bank;
      if (group == 3 && lamp != McuLampState.off) {
        bank = bank.copyWith(selectedSlot: strip);
      }
      _state = _state
          .replaceStrip(strip, updated)
          .copyWith(bank: bank, updatedAtMs: nowMs);
      return;
    }

    final transport = _state.transport;
    final nextTransport = switch (note) {
      0x5E => transport.copyWith(playing: param),
      0x5F => transport.copyWith(recording: param),
      0x56 => transport.copyWith(cycle: param),
      _ => transport,
    };
    if (!identical(nextTransport, transport)) {
      _state = _state.copyWith(transport: nextTransport, updatedAtMs: nowMs);
    }
  }

  /// Synchronizes full state from an existing [McuSurfaceController] snapshot.
  MixerState syncFromController(
    McuSurfaceController controller, {
    int nowMs = 0,
  }) {
    final strips = List<MixerStripState>.generate(MixerState.totalSlots, (
      slot,
    ) {
      final current = _state.stripAt(slot);
      final fader = controller.faderValue(slot);
      final lcd = slot < 8 ? controller.lcdStrip(slot) : null;
      final ring = slot < 8 ? controller.vPotRing(slot) : null;
      final meter = slot < 8 ? controller.meterState(slot) : null;

      return current.copyWith(
        present: (lcd?.hasContent ?? false) || fader != null || current.present,
        title: lcd?.stripLabel ?? current.title,
        secondaryLabel: lcd != null && lcd.bottomText.isNotEmpty
            ? lcd.topText
            : current.secondaryLabel,
        volume: fader != null
            ? MixerParameterState(
                availability: MixerAvailability.available,
                value14: fader.clamp(0, McuCodec.faderMax),
                display: ControlValueFormatter.formatMcuDb(
                  fader.clamp(0, McuCodec.faderMax) / McuCodec.faderMax,
                ),
                units: 'dB',
                updatedAtMs: nowMs,
              )
            : current.volume,
        pan: ring != null
            ? MixerParameterState(
                availability: MixerAvailability.available,
                value14: ring.position >= 1 && ring.position <= 11
                    ? (((ring.position - 1) / 10.0) * 16383).round()
                    : current.pan.value14,
                display: ControlValueFormatter.formatEncoder(
                  McuActionPayload.vPot(slot),
                  0,
                  vPotRing: ring,
                ),
                updatedAtMs: nowMs,
              )
            : current.pan,
        panRingMode: ring?.mode ?? current.panRingMode,
        panRingPosition: ring?.position ?? current.panRingPosition,
        panRingIndicator: ring?.indicatorLit ?? current.panRingIndicator,
        meter: meter != null
            ? MixerMeterState(
                availability: MixerAvailability.available,
                level:
                    meter.level.clamp(0, McuMeterState.maxLevel) /
                    McuMeterState.maxLevel,
                levelCode: meter.level,
                aboveRange: meter.aboveRange,
                overload: meter.overload,
                updatedAtMs: meter.updatedAtMs,
              )
            : current.meter,
      );
    });

    _state = _state.copyWith(
      strips: strips,
      bank: _state.bank.copyWith(generation: controller.bankGeneration),
      transport: _state.transport.copyWith(
        timeString:
            controller.timecode?.timecode ?? _state.transport.timeString,
      ),
      updatedAtMs: nowMs,
    );
    return _state;
  }

  MixerState beginBankShift({required int generation, int nowMs = 0}) {
    final cleared = [
      for (var i = 0; i < MixerState.totalSlots; i++)
        _state.stripAt(i).copyWith(meter: MixerMeterState.unknown),
    ];
    _state = _state.copyWith(
      strips: cleared,
      bank: _state.bank.copyWith(generation: generation),
      updatedAtMs: nowMs,
    );
    return _state;
  }

  MixerState clear({int nowMs = 0}) {
    _state = MixerState(
      session: const HostSessionState(
        status: MixerSessionStatus.disabled,
        protocol: SurfaceProtocol.mackieControl,
      ),
      capabilities: _mcuCapabilities,
      updatedAtMs: nowMs,
    );
    return _state;
  }
}
