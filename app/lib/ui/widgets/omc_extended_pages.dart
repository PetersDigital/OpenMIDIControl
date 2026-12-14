// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/protocol/mixer/mixer_state.dart';
import '../../core/protocol/mixer/surface_action_dispatcher.dart';
import '../../core/protocol/omc_host/omc_host_message.dart';
import '../midi_service.dart';
import '../midi_settings_state.dart'
    show mcuRouteActiveProvider, sharedMixerStateProvider;

abstract final class _OmcExtColors {
  static const bg = Color(0xFF0D0F14);
  static const cardBg = Color(0xFF14171D);
  static const wellBg = Color(0xFF0A0C10);
  static const controlBlue = Color(0xFF90CAF9);
  static const accentAmber = Color(0xFFE9C46A);
  static const neutralFg = Color(0xFFDCE1E8);
  static const secondaryFg = Color(0xFF8B929E);
}

class _SelectedTrackBanner extends StatelessWidget {
  const _SelectedTrackBanner({required this.mixer, this.trailing});

  final MixerState? mixer;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final selected = mixer?.selectedStrip;
    final title = (selected != null && selected.title.isNotEmpty)
        ? selected.title
        : 'No track selected';
    final accentColor = selected?.colorRgba != null
        ? Color(selected!.colorRgba!)
        : _OmcExtColors.controlBlue;

    return Container(
      height: 36,
      padding: const EdgeInsets.symmetric(horizontal: 10),
      decoration: BoxDecoration(
        color: _OmcExtColors.cardBg,
        border: Border(
          bottom: BorderSide(color: Colors.white.withValues(alpha: 0.08)),
        ),
      ),
      child: Row(
        children: [
          Container(
            width: 4,
            height: 18,
            decoration: BoxDecoration(
              color: accentColor,
              borderRadius: BorderRadius.circular(2),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: _OmcExtColors.neutralFg,
              ),
            ),
          ),
          ?trailing,
        ],
      ),
    );
  }
}

class _OmcOwnedSlider extends ConsumerStatefulWidget {
  const _OmcOwnedSlider({
    super.key,
    required this.domain,
    required this.slot,
    required this.paramIndex,
    required this.parameter,
    required this.fallbackLabel,
    required this.isActive,
    this.compact = false,
  });

  final OmcHostDomain domain;
  final int slot;
  final int paramIndex;
  final MixerParameterState parameter;
  final String fallbackLabel;
  final bool isActive;
  final bool compact;

  @override
  ConsumerState<_OmcOwnedSlider> createState() => _OmcOwnedSliderState();
}

class _OmcOwnedSliderState extends ConsumerState<_OmcOwnedSlider> {
  final Object _owner = Object();
  final Stopwatch _throttle = Stopwatch()..start();
  int? _pointerId;
  SurfaceGestureLease? _lease;
  double? _localNorm;
  MidiService? _midiService;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _midiService = ref.read(midiServiceProvider);
  }

  @override
  void didUpdateWidget(covariant _OmcOwnedSlider oldWidget) {
    super.didUpdateWidget(oldWidget);
    final targetChanged =
        oldWidget.domain != widget.domain ||
        oldWidget.slot != widget.slot ||
        oldWidget.paramIndex != widget.paramIndex ||
        !widget.isActive;
    if (targetChanged && _lease != null) {
      _releaseTouch(cancelled: true);
    }
  }

  @override
  void dispose() {
    if (_lease != null) {
      _releaseTouch(cancelled: true, disposing: true);
    }
    super.dispose();
  }

  void _releaseTouch({required bool cancelled, bool disposing = false}) {
    final lease = _lease;
    final val = ((_localNorm ?? widget.parameter.normalized) * 16383)
        .round()
        .clamp(0, 16383);
    _pointerId = null;
    _lease = null;
    if (lease != null) {
      _midiService?.endOmcParameterGesture(
        lease: lease,
        finalValue14: val,
        cancelled: cancelled,
      );
    }
    if (!disposing && mounted && _localNorm != null) {
      setState(() => _localNorm = null);
    } else {
      _localNorm = null;
    }
  }

  void _updateFromDx(double dx, double width, {required bool force}) {
    if (width <= 0 || _lease == null) return;
    final norm = (dx / width).clamp(0.0, 1.0);
    setState(() => _localNorm = norm);
    if (force || _throttle.elapsedMilliseconds >= 8) {
      _throttle.reset();
      final val14 = (norm * 16383).round().clamp(0, 16383);
      final accepted = ref
          .read(midiServiceProvider)
          .updateOmcParameterGesture(
            lease: _lease!,
            value14: val14,
            isFinal: false,
          );
      if (!accepted) {
        _releaseTouch(cancelled: true);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final routeActive = ref.watch(mcuRouteActiveProvider).value ?? false;
    final available = widget.parameter.isAvailable;
    final disabled = widget.parameter.isDisabled;
    final canTouch = widget.isActive && routeActive && available && !disabled;
    final norm = (_localNorm ?? widget.parameter.normalized).clamp(0.0, 1.0);
    final title = widget.parameter.label.isNotEmpty
        ? widget.parameter.label
        : widget.fallbackLabel;
    final valueText = !available
        ? 'UNAVAILABLE'
        : _localNorm != null &&
              (widget.parameter.display.isEmpty ||
                  widget.parameter.units.isEmpty ||
                  widget.parameter.units == '%')
        ? '${(norm * 100).round()}%'
        : widget.parameter.display.isNotEmpty
        ? widget.parameter.display
        : '${(norm * 100).round()}%';

    return Opacity(
      opacity: available ? (disabled ? 0.45 : 1.0) : 0.35,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final width = constraints.maxWidth;
          return Listener(
            behavior: HitTestBehavior.opaque,
            onPointerDown: !canTouch
                ? null
                : (event) {
                    if (_pointerId != null) return;
                    final midi = ref.read(midiServiceProvider);
                    _midiService = midi;
                    final lease = midi.beginOmcParameterGesture(
                      domain: widget.domain,
                      slot: widget.slot,
                      paramIndex: widget.paramIndex,
                      owner: _owner,
                    );
                    if (lease == null) return;
                    _pointerId = event.pointer;
                    _lease = lease;
                    _updateFromDx(event.localPosition.dx, width, force: true);
                  },
            onPointerMove: (event) {
              if (_pointerId != event.pointer) return;
              _updateFromDx(event.localPosition.dx, width, force: false);
            },
            onPointerUp: (event) {
              if (_pointerId != event.pointer) return;
              _updateFromDx(event.localPosition.dx, width, force: true);
              _releaseTouch(cancelled: false);
            },
            onPointerCancel: (event) {
              if (_pointerId != event.pointer) return;
              _releaseTouch(cancelled: true);
            },
            child: Container(
              padding: EdgeInsets.symmetric(
                horizontal: 8,
                vertical: widget.compact ? 4 : 7,
              ),
              decoration: BoxDecoration(
                color: _OmcExtColors.wellBg,
                borderRadius: BorderRadius.circular(4),
                border: Border.all(
                  color: _lease != null
                      ? _OmcExtColors.controlBlue
                      : Colors.white.withValues(alpha: 0.08),
                ),
              ),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: widget.compact ? 10 : 11,
                            fontWeight: FontWeight.w600,
                            color: _OmcExtColors.neutralFg,
                          ),
                        ),
                      ),
                      const SizedBox(width: 6),
                      Text(
                        valueText,
                        maxLines: 1,
                        style: TextStyle(
                          fontSize: widget.compact ? 10 : 11,
                          fontWeight: FontWeight.w700,
                          fontFeatures: const [FontFeature.tabularFigures()],
                          color: available
                              ? _OmcExtColors.controlBlue
                              : _OmcExtColors.secondaryFg,
                        ),
                      ),
                    ],
                  ),
                  SizedBox(height: widget.compact ? 4 : 6),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(2),
                    child: SizedBox(
                      height: widget.compact ? 4 : 6,
                      child: Stack(
                        children: [
                          Container(
                            color: Colors.white.withValues(alpha: 0.08),
                          ),
                          FractionallySizedBox(
                            widthFactor: available ? norm : 0,
                            heightFactor: 1.0,
                            child: Container(color: _OmcExtColors.controlBlue),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }
}

/// 8 Quick Controls view (§5.2) with Focused Quick Controls context switch.
class OmcQuickControlsPage extends ConsumerStatefulWidget {
  const OmcQuickControlsPage({super.key, required this.isActive});

  final bool isActive;

  @override
  ConsumerState<OmcQuickControlsPage> createState() =>
      _OmcQuickControlsPageState();
}

class _OmcQuickControlsPageState extends ConsumerState<OmcQuickControlsPage> {
  bool _focusedContext = false;

  @override
  Widget build(BuildContext context) {
    final mixer = ref.watch(sharedMixerStateProvider).value;
    final hasFocused = mixer?.hasFocusedQuickControls ?? false;
    final useFocused = hasFocused && _focusedContext;
    final qcs =
        mixer?.quickControls(focused: useFocused) ??
        List<MixerParameterState>.filled(
          MixerState.quickControlCount,
          MixerParameterState.unknown,
        );
    final slot = useFocused ? 1 : 0;

    return Container(
      color: _OmcExtColors.bg,
      child: Column(
        children: [
          _SelectedTrackBanner(
            mixer: mixer,
            trailing: hasFocused
                ? TextButton(
                    onPressed: widget.isActive
                        ? () =>
                              setState(() => _focusedContext = !_focusedContext)
                        : null,
                    style: TextButton.styleFrom(
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      minimumSize: const Size(0, 28),
                      foregroundColor: useFocused
                          ? _OmcExtColors.accentAmber
                          : _OmcExtColors.controlBlue,
                    ),
                    child: Text(
                      useFocused ? 'Focused QC' : 'Track QC',
                      style: const TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  )
                : null,
          ),
          Expanded(
            child: LayoutBuilder(
              builder: (context, constraints) {
                final columns = constraints.maxWidth >= 560 ? 4 : 2;
                return GridView.builder(
                  padding: const EdgeInsets.all(8),
                  gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: columns,
                    mainAxisSpacing: 8,
                    crossAxisSpacing: 8,
                    childAspectRatio: columns == 4 ? 2.1 : 2.3,
                  ),
                  itemCount: MixerState.quickControlCount,
                  itemBuilder: (context, index) => _OmcOwnedSlider(
                    key: ValueKey('qc_${slot}_$index'),
                    domain: OmcHostDomain.quickControl,
                    slot: slot,
                    paramIndex: index,
                    parameter: qcs[index],
                    fallbackLabel: 'QC ${index + 1}',
                    isActive: widget.isActive,
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

/// 4-band Channel EQ page (§5.3) with host bypass and availability gating.
class OmcChannelEqPage extends ConsumerWidget {
  const OmcChannelEqPage({super.key, required this.isActive});

  final bool isActive;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final mixer = ref.watch(sharedMixerStateProvider).value;
    final routeActive = ref.watch(mcuRouteActiveProvider).value ?? false;
    final eq =
        mixer?.channelEq() ??
        (
          bypass: MixerParameterState.unknown,
          bands: List<MixerEqBandState>.generate(
            MixerState.eqBandCount,
            (b) => MixerEqBandState(
              band: b,
              enabled: MixerParameterState.unknown,
              frequency: MixerParameterState.unknown,
              gain: MixerParameterState.unknown,
              q: MixerParameterState.unknown,
              filterType: MixerParameterState.unknown,
            ),
          ),
        );
    final bypassAvailable = eq.bypass.isAvailable && !eq.bypass.isDisabled;
    final bypassed = eq.bypass.boolValue;

    return Container(
      color: _OmcExtColors.bg,
      child: Column(
        children: [
          _SelectedTrackBanner(
            mixer: mixer,
            trailing: eq.bypass.availability != MixerAvailability.unavailable
                ? TextButton(
                    onPressed: isActive && routeActive && bypassAvailable
                        ? () => ref
                              .read(midiServiceProvider)
                              .sendOmcParameterValue(
                                domain: OmcHostDomain.eq,
                                slot: MixerState.eqBypassSlot,
                                paramIndex: 0,
                                value14: bypassed ? 0 : 16383,
                              )
                        : null,
                    style: TextButton.styleFrom(
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      minimumSize: const Size(0, 28),
                      foregroundColor: bypassed
                          ? _OmcExtColors.accentAmber
                          : _OmcExtColors.neutralFg,
                    ),
                    child: Text(
                      bypassed ? 'EQ BYPASSED' : 'EQ ACTIVE',
                      style: const TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  )
                : null,
          ),
          Expanded(
            child: LayoutBuilder(
              builder: (context, constraints) {
                final columns = constraints.maxWidth >= 600 ? 4 : 2;
                return GridView.builder(
                  padding: const EdgeInsets.all(8),
                  gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: columns,
                    mainAxisSpacing: 8,
                    crossAxisSpacing: 8,
                    childAspectRatio: columns == 4 ? 0.85 : 1.05,
                  ),
                  itemCount: MixerState.eqBandCount,
                  itemBuilder: (context, b) {
                    final band = eq.bands[b];
                    final bandOn = band.enabled.boolValue;
                    final canToggleBand =
                        isActive &&
                        routeActive &&
                        band.enabled.isAvailable &&
                        !band.enabled.isDisabled;
                    return Container(
                      padding: const EdgeInsets.all(8),
                      decoration: BoxDecoration(
                        color: _OmcExtColors.cardBg,
                        borderRadius: BorderRadius.circular(6),
                        border: Border.all(
                          color: Colors.white.withValues(alpha: 0.08),
                        ),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Row(
                            children: [
                              GestureDetector(
                                onTap: canToggleBand
                                    ? () => ref
                                          .read(midiServiceProvider)
                                          .sendOmcParameterValue(
                                            domain: OmcHostDomain.eq,
                                            slot: b,
                                            paramIndex: 0,
                                            value14: bandOn ? 0 : 16383,
                                          )
                                    : null,
                                child: Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 6,
                                    vertical: 3,
                                  ),
                                  decoration: BoxDecoration(
                                    color: bandOn
                                        ? _OmcExtColors.controlBlue.withValues(
                                            alpha: 0.2,
                                          )
                                        : _OmcExtColors.wellBg,
                                    borderRadius: BorderRadius.circular(3),
                                  ),
                                  child: Text(
                                    'BAND ${b + 1}',
                                    style: TextStyle(
                                      fontSize: 10,
                                      fontWeight: FontWeight.w700,
                                      color: bandOn
                                          ? _OmcExtColors.controlBlue
                                          : _OmcExtColors.secondaryFg,
                                    ),
                                  ),
                                ),
                              ),
                              const Spacer(),
                              if (band.filterType.isAvailable &&
                                  band.filterType.display.isNotEmpty)
                                Text(
                                  band.filterType.display,
                                  style: const TextStyle(
                                    fontSize: 10,
                                    color: _OmcExtColors.secondaryFg,
                                  ),
                                ),
                            ],
                          ),
                          const SizedBox(height: 6),
                          Expanded(
                            child: _OmcOwnedSlider(
                              key: ValueKey('eq_freq_$b'),
                              domain: OmcHostDomain.eq,
                              slot: b,
                              paramIndex: 1,
                              parameter: band.frequency,
                              fallbackLabel: 'Freq',
                              isActive: isActive,
                              compact: true,
                            ),
                          ),
                          const SizedBox(height: 4),
                          Expanded(
                            child: _OmcOwnedSlider(
                              key: ValueKey('eq_gain_$b'),
                              domain: OmcHostDomain.eq,
                              slot: b,
                              paramIndex: 2,
                              parameter: band.gain,
                              fallbackLabel: 'Gain',
                              isActive: isActive,
                              compact: true,
                            ),
                          ),
                          const SizedBox(height: 4),
                          Expanded(
                            child: _OmcOwnedSlider(
                              key: ValueKey('eq_q_$b'),
                              domain: OmcHostDomain.eq,
                              slot: b,
                              paramIndex: 3,
                              parameter: band.q,
                              fallbackLabel: 'Q',
                              isActive: isActive,
                              compact: true,
                            ),
                          ),
                        ],
                      ),
                    );
                  },
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

/// Up to 8 Channel Sends view (§5.4) with destination, enable, pre/post & pan.
class OmcSendsPage extends ConsumerWidget {
  const OmcSendsPage({super.key, required this.isActive});

  final bool isActive;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final mixer = ref.watch(sharedMixerStateProvider).value;
    final routeActive = ref.watch(mcuRouteActiveProvider).value ?? false;
    final sends =
        mixer?.sends() ??
        List<MixerSendState>.generate(
          MixerState.sendCount,
          (s) => MixerSendState(
            slot: s,
            level: MixerParameterState.unknown,
            enabled: MixerParameterState.unknown,
            prePost: MixerParameterState.unknown,
            pan: MixerParameterState.unknown,
          ),
        );

    return Container(
      color: _OmcExtColors.bg,
      child: Column(
        children: [
          _SelectedTrackBanner(mixer: mixer),
          Expanded(
            child: LayoutBuilder(
              builder: (context, constraints) {
                final columns = constraints.maxWidth >= 560 ? 4 : 2;
                return GridView.builder(
                  padding: const EdgeInsets.all(8),
                  gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: columns,
                    mainAxisSpacing: 8,
                    crossAxisSpacing: 8,
                    childAspectRatio: columns == 4 ? 1.15 : 1.35,
                  ),
                  itemCount: MixerState.sendCount,
                  itemBuilder: (context, s) {
                    final send = sends[s];
                    final sendOn = send.enabled.boolValue;
                    final canToggleEnable =
                        isActive &&
                        routeActive &&
                        send.enabled.isAvailable &&
                        !send.enabled.isDisabled;
                    final canTogglePrePost =
                        isActive &&
                        routeActive &&
                        send.prePost.isAvailable &&
                        !send.prePost.isDisabled;

                    return Container(
                      padding: const EdgeInsets.all(8),
                      decoration: BoxDecoration(
                        color: _OmcExtColors.cardBg,
                        borderRadius: BorderRadius.circular(6),
                        border: Border.all(
                          color: Colors.white.withValues(alpha: 0.08),
                        ),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Row(
                            children: [
                              GestureDetector(
                                onTap: canToggleEnable
                                    ? () => ref
                                          .read(midiServiceProvider)
                                          .sendOmcParameterValue(
                                            domain: OmcHostDomain.send,
                                            slot: s,
                                            paramIndex: 1,
                                            value14: sendOn ? 0 : 16383,
                                          )
                                    : null,
                                child: Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 6,
                                    vertical: 3,
                                  ),
                                  decoration: BoxDecoration(
                                    color: sendOn
                                        ? _OmcExtColors.controlBlue.withValues(
                                            alpha: 0.2,
                                          )
                                        : _OmcExtColors.wellBg,
                                    borderRadius: BorderRadius.circular(3),
                                  ),
                                  child: Text(
                                    'S${s + 1} ${sendOn ? 'ON' : 'OFF'}',
                                    style: TextStyle(
                                      fontSize: 10,
                                      fontWeight: FontWeight.w700,
                                      color: sendOn
                                          ? _OmcExtColors.controlBlue
                                          : _OmcExtColors.secondaryFg,
                                    ),
                                  ),
                                ),
                              ),
                              const SizedBox(width: 6),
                              Expanded(
                                child: Text(
                                  send.destination,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    fontSize: 11,
                                    fontWeight: FontWeight.w600,
                                    color: _OmcExtColors.neutralFg,
                                  ),
                                ),
                              ),
                              if (send.prePost.isAvailable)
                                GestureDetector(
                                  onTap: canTogglePrePost
                                      ? () => ref
                                            .read(midiServiceProvider)
                                            .sendOmcParameterValue(
                                              domain: OmcHostDomain.send,
                                              slot: s,
                                              paramIndex: 2,
                                              value14: send.prePost.boolValue
                                                  ? 0
                                                  : 16383,
                                            )
                                      : null,
                                  child: Text(
                                    send.prePost.boolValue ? 'PRE' : 'POST',
                                    style: const TextStyle(
                                      fontSize: 9.5,
                                      fontWeight: FontWeight.w700,
                                      color: _OmcExtColors.accentAmber,
                                    ),
                                  ),
                                ),
                            ],
                          ),
                          const SizedBox(height: 6),
                          Expanded(
                            child: _OmcOwnedSlider(
                              key: ValueKey('send_lvl_$s'),
                              domain: OmcHostDomain.send,
                              slot: s,
                              paramIndex: 0,
                              parameter: send.level,
                              fallbackLabel: 'Level',
                              isActive: isActive,
                              compact: true,
                            ),
                          ),
                          if (send.pan.isAvailable) ...[
                            const SizedBox(height: 4),
                            Expanded(
                              child: _OmcOwnedSlider(
                                key: ValueKey('send_pan_$s'),
                                domain: OmcHostDomain.send,
                                slot: s,
                                paramIndex: 3,
                                parameter: send.pan,
                                fallbackLabel: 'Pan',
                                isActive: isActive,
                                compact: true,
                              ),
                            ),
                          ],
                        ],
                      ),
                    );
                  },
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}
