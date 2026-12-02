// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

import 'dart:async';

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/scheduler.dart' show SchedulerBinding, SchedulerPhase;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/models/action_payload.dart';
import '../../core/models/layout_models.dart';
import '../../core/protocol/mcu/mcu_codec.dart';
import '../../core/protocol/mcu/mcu_meter_state.dart';
import '../../core/utils/control_value_formatter.dart';
import '../midi_action_dispatcher.dart';
import '../midi_service.dart';
import '../midi_settings_state.dart'
    show
        mcuFaderProvider,
        mcuLampLitProvider,
        mcuLcdStripProvider,
        mcuMeterProvider,
        mcuRouteActiveProvider;
import '../performance_ticker_mixin.dart';
import 'endless_encoder.dart';
import 'mcu_meter_bar.dart';

/// Returns `true` when [page] represents an MCU 8-track + Master mixer page.
bool isMcuMixerPage(LayoutPage page) {
  var mcuFaders = 0;
  for (final control in page.controls) {
    if (control.payload case McuActionPayload(target: McuTarget.fader)) {
      mcuFaders++;
      if (mcuFaders >= 9) return true;
    }
  }
  return false;
}

class _McuColors {
  static const controlBlue = Color(0xFF90CAF9);
  static const recordRed = Color(0xFFFF5252);
  static const recordTileBg = Color(0xFF3D1C1F);
  static const monitorBlue = Color(0xFF64B5F6);
  static const monitorTileBg = Color(0xFF1A2F3F);
  static const muteYellow = Color(0xFFE6C245);
  static const muteTileBg = Color(0xFF3A3418);
  static const soloCoral = Color(0xFFFF6B4A);
  static const soloTileBg = Color(0xFF3D2018);
  static const neutralFg = Color(0xFFDCE1E8);
  static const secondaryFg = Color(0xFF8B929E);
  static const selectedHeaderBg = Color(0xFF1E2C3E);
  static const headerBg = Color(0xFF14171D);
  static const tileOffBg = Color(0xFF181C23);
  static const panBg = Color(0xFF0D0F14);
  static const dbBg = Color(0xFF0B0D12);
  static const wellBg = Color(0xFF0A0C10);
  static const bankBarBg = Color(0xFF0C0E13);
}

/// Redesigned 4-track + Master (portrait) / 8-track + Master (wide) MCU mixer.
class McuMixerSurface extends ConsumerStatefulWidget {
  const McuMixerSurface({
    super.key,
    required this.pageId,
    required this.isActive,
    required this.isMobile,
  });

  final String pageId;
  final bool isActive;
  final bool isMobile;

  @override
  ConsumerState<McuMixerSurface> createState() => _McuMixerSurfaceState();
}

class _McuMixerSurfaceState extends ConsumerState<McuMixerSurface> {
  int _subBank = 0;

  void _toggleSubBank() {
    setState(() => _subBank = _subBank == 0 ? 1 : 0);
  }

  @override
  Widget build(BuildContext context) {
    final mcuRouteActive = ref.watch(mcuRouteActiveProvider).value ?? false;

    return LayoutBuilder(
      builder: (context, constraints) {
        final isCompact = constraints.maxWidth < 600;
        final start = isCompact ? _subBank * 4 : 0;
        final count = isCompact ? 4 : 8;

        return Column(
          children: [
            _McuBankBar(
              isCompact: isCompact,
              subBank: _subBank,
              enabled: widget.isActive && mcuRouteActive,
              onToggleSubBank: _toggleSubBank,
            ),
            Expanded(
              child: Container(
                color: _McuColors.panBg,
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (var strip = start; strip < start + count; strip++)
                      Expanded(
                        child: _McuTrackStrip(
                          key: ValueKey('mcu_strip_$strip'),
                          strip: strip,
                          isActive: widget.isActive,
                        ),
                      ),
                    Expanded(
                      child: _McuMasterStrip(
                        key: const ValueKey('mcu_strip_master'),
                        isActive: widget.isActive,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}

class _McuBankBar extends ConsumerWidget {
  const _McuBankBar({
    required this.isCompact,
    required this.subBank,
    required this.enabled,
    required this.onToggleSubBank,
  });

  final bool isCompact;
  final int subBank;
  final bool enabled;
  final VoidCallback onToggleSubBank;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final subLabel = isCompact
        ? (subBank == 0 ? 'CH 1–4' : 'CH 5–8')
        : 'CH 1–8';

    return Container(
      height: 44,
      decoration: BoxDecoration(
        color: _McuColors.bankBarBg,
        border: Border(
          bottom: BorderSide(color: Colors.white.withValues(alpha: 0.10)),
        ),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
            child: _BankActionButton(
              primary: '–8',
              secondary: 'BANK',
              action: TransportAction.bankLeft,
              enabled: enabled,
            ),
          ),
          Expanded(
            child: GestureDetector(
              onTap: isCompact ? onToggleSubBank : null,
              behavior: HitTestBehavior.opaque,
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Text(
                    subLabel,
                    maxLines: 1,
                    style: const TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w700,
                      fontFeatures: [FontFeature.tabularFigures()],
                      color: _McuColors.controlBlue,
                    ),
                  ),
                  const SizedBox(height: 4),
                  if (isCompact)
                    Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Container(
                          width: 16,
                          height: 3,
                          color: subBank == 0
                              ? _McuColors.controlBlue
                              : const Color(0xFF383E4A),
                        ),
                        const SizedBox(width: 4),
                        Container(
                          width: 16,
                          height: 3,
                          color: subBank == 1
                              ? _McuColors.controlBlue
                              : const Color(0xFF383E4A),
                        ),
                      ],
                    )
                  else
                    Container(
                      width: 36,
                      height: 3,
                      color: _McuColors.controlBlue,
                    ),
                ],
              ),
            ),
          ),
          Expanded(
            child: _BankActionButton(
              primary: '+8',
              secondary: 'BANK',
              action: TransportAction.bankRight,
              enabled: enabled,
            ),
          ),
        ],
      ),
    );
  }
}

class _BankActionButton extends ConsumerStatefulWidget {
  const _BankActionButton({
    required this.primary,
    required this.secondary,
    required this.action,
    required this.enabled,
  });

  final String primary;
  final String secondary;
  final TransportAction action;
  final bool enabled;

  @override
  ConsumerState<_BankActionButton> createState() => _BankActionButtonState();
}

class _BankActionButtonState extends ConsumerState<_BankActionButton> {
  int? _activePointer;
  bool _pressed = false;

  @override
  void didUpdateWidget(covariant _BankActionButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.enabled && _pressed) {
      _release();
    }
  }

  @override
  void dispose() {
    if (_pressed) {
      _release();
    }
    super.dispose();
  }

  void _release() {
    _activePointer = null;
    if (!_pressed) return;
    _pressed = false;
    ref.read(midiServiceProvider).endMcuBankNavigation(widget.action);
  }

  @override
  Widget build(BuildContext context) {
    return Listener(
      behavior: HitTestBehavior.opaque,
      onPointerDown: (event) {
        if (!widget.enabled || _activePointer != null) return;
        _activePointer = event.pointer;
        _pressed = ref
            .read(midiServiceProvider)
            .beginMcuBankNavigation(widget.action);
        if (!_pressed) _activePointer = null;
      },
      onPointerUp: (event) {
        if (_activePointer != event.pointer) return;
        _release();
      },
      onPointerCancel: (event) {
        if (_activePointer != event.pointer) return;
        _release();
      },
      child: Opacity(
        opacity: widget.enabled ? 1.0 : 0.4,
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Text(
              widget.primary,
              maxLines: 1,
              style: const TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w700,
                fontFeatures: [FontFeature.tabularFigures()],
                color: _McuColors.neutralFg,
                height: 1.1,
              ),
            ),
            const SizedBox(height: 2),
            Text(
              widget.secondary,
              maxLines: 1,
              style: const TextStyle(
                fontSize: 9,
                fontWeight: FontWeight.w600,
                letterSpacing: 1.2,
                color: _McuColors.secondaryFg,
                height: 1.0,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _McuTrackStrip extends ConsumerStatefulWidget {
  const _McuTrackStrip({
    super.key,
    required this.strip,
    required this.isActive,
  });

  final int strip;
  final bool isActive;

  @override
  ConsumerState<_McuTrackStrip> createState() => _McuTrackStripState();
}

class _McuTrackStripState extends ConsumerState<_McuTrackStrip> {
  final ValueNotifier<int?> _liveFaderRaw = ValueNotifier<int?>(null);
  final ValueNotifier<bool> _faderTouched = ValueNotifier<bool>(false);
  bool _monitorActive = false;
  bool _peakAlert = false;
  int _liveMeterLevel = 0;
  Timer? _peakTimer;
  Timer? _meterIdleTimer;

  @override
  void dispose() {
    _peakTimer?.cancel();
    _meterIdleTimer?.cancel();
    _liveFaderRaw.dispose();
    _faderTouched.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final strip = widget.strip;
    final lcd = ref.watch(mcuLcdStripProvider(strip)).value;
    final trackName = (lcd != null && lcd.stripLabel.isNotEmpty)
        ? lcd.stripLabel
        : 'CH ${strip + 1}';
    final selLit = ref.watch(
      mcuLampLitProvider(
        McuCodec.switchNote(
          McuActionPayload.channelButton(strip, McuChannelButton.select),
        ),
      ),
    );
    final recLit = ref.watch(
      mcuLampLitProvider(
        McuCodec.switchNote(
          McuActionPayload.channelButton(strip, McuChannelButton.recordArm),
        ),
      ),
    );
    final muteLit = ref.watch(
      mcuLampLitProvider(
        McuCodec.switchNote(
          McuActionPayload.channelButton(strip, McuChannelButton.mute),
        ),
      ),
    );
    final soloLit = ref.watch(
      mcuLampLitProvider(
        McuCodec.switchNote(
          McuActionPayload.channelButton(strip, McuChannelButton.solo),
        ),
      ),
    );
    final mcuRouteActive = ref.watch(mcuRouteActiveProvider).value ?? false;
    ref.listen(mcuRouteActiveProvider, (_, next) {
      if (next.value == false) {
        _peakTimer?.cancel();
        _meterIdleTimer?.cancel();
        if (_monitorActive || _peakAlert || _liveMeterLevel != 0) {
          setState(() {
            _monitorActive = false;
            _peakAlert = false;
            _liveMeterLevel = 0;
          });
        }
      }
    });
    ref.listen(mcuMeterProvider(strip), (_, next) {
      final meter = next.value;
      final level = meter?.level ?? 0;
      if (level != _liveMeterLevel && mounted) {
        setState(() => _liveMeterLevel = level);
      }
      _meterIdleTimer?.cancel();
      if (level > 0) {
        _meterIdleTimer = Timer(const Duration(milliseconds: 350), () {
          if (mounted && _liveMeterLevel != 0) {
            setState(() => _liveMeterLevel = 0);
          }
        });
      }
      if (meter != null &&
          (meter.overload ||
              meter.aboveRange ||
              meter.level >= McuMeterState.maxLevel)) {
        _peakTimer?.cancel();
        if (!_peakAlert) {
          setState(() => _peakAlert = true);
        }
        _peakTimer = Timer(const Duration(milliseconds: 2500), () {
          if (mounted) setState(() => _peakAlert = false);
        });
      }
    });

    return DecoratedBox(
      position: DecorationPosition.foreground,
      decoration: BoxDecoration(
        border: Border(
          right: BorderSide(color: Colors.white.withValues(alpha: 0.10)),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // 1. Unified Track Name + SEL
          _McuGateTile(
            payload: McuActionPayload.channelButton(
              strip,
              McuChannelButton.select,
            ),
            isActive: widget.isActive,
            child: Container(
              height: 44,
              padding: const EdgeInsets.symmetric(horizontal: 4),
              color: selLit ? _McuColors.selectedHeaderBg : _McuColors.headerBg,
              alignment: Alignment.center,
              child: Text(
                trackName,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w400,
                  color: selLit ? _McuColors.controlBlue : _McuColors.neutralFg,
                  height: 1.1,
                ),
              ),
            ),
          ),

          // 2. Pan V-Pot
          Container(
            height: 56,
            color: _McuColors.panBg,
            alignment: Alignment.center,
            child: SizedBox(
              width: 52,
              height: 52,
              child: EndlessEncoderWidget(
                cc: -1,
                payload: McuActionPayload.vPot(strip),
                sensitivity: 6.0,
                showChannelLabel: false,
                isActive: widget.isActive,
                accentColor: _McuColors.controlBlue,
                continuousVPotArc: true,
                enableVPotPush: false,
              ),
            ),
          ),

          // 3. 2x2 Flush Square Tile Block: REC | MON, M | S
          Row(
            children: [
              Expanded(
                child: _McuGateTile(
                  payload: McuActionPayload.channelButton(
                    strip,
                    McuChannelButton.recordArm,
                  ),
                  isActive: widget.isActive,
                  child: _StripSquareTile(
                    height: 36,
                    bgColor: recLit
                        ? _McuColors.recordTileBg
                        : _McuColors.tileOffBg,
                    barColor: recLit ? Colors.white : _McuColors.recordRed,
                    child: Container(
                      width: 11,
                      height: 11,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: recLit
                            ? _McuColors.recordRed
                            : _McuColors.secondaryFg,
                      ),
                    ),
                  ),
                ),
              ),
              Expanded(
                child: Semantics(
                  container: true,
                  label: _monitorActive ? 'Monitor ON' : 'Monitor OFF',
                  child: GestureDetector(
                    onTap: widget.isActive && mcuRouteActive
                        ? () {
                            ref
                                .read(midiServiceProvider)
                                .tapMcuSwitch(McuActionPayload.vPot(strip));
                            setState(() => _monitorActive = !_monitorActive);
                          }
                        : null,
                    behavior: HitTestBehavior.opaque,
                    child: _StripSquareTile(
                      height: 36,
                      bgColor: _monitorActive
                          ? _McuColors.monitorTileBg
                          : _McuColors.tileOffBg,
                      barColor: _monitorActive
                          ? Colors.white
                          : _McuColors.monitorBlue,
                      child: Icon(
                        Icons.volume_up_outlined,
                        size: 15,
                        color: _monitorActive
                            ? _McuColors.monitorBlue
                            : _McuColors.secondaryFg,
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
          Row(
            children: [
              Expanded(
                child: _McuGateTile(
                  payload: McuActionPayload.channelButton(
                    strip,
                    McuChannelButton.mute,
                  ),
                  isActive: widget.isActive,
                  child: _StripSquareTile(
                    height: 36,
                    bgColor: muteLit
                        ? _McuColors.muteTileBg
                        : _McuColors.tileOffBg,
                    barColor: muteLit ? Colors.white : _McuColors.muteYellow,
                    child: Text(
                      'M',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                        color: muteLit
                            ? _McuColors.muteYellow
                            : _McuColors.secondaryFg,
                        height: 1.0,
                      ),
                    ),
                  ),
                ),
              ),
              Expanded(
                child: _McuGateTile(
                  payload: McuActionPayload.channelButton(
                    strip,
                    McuChannelButton.solo,
                  ),
                  isActive: widget.isActive,
                  child: _StripSquareTile(
                    height: 36,
                    bgColor: soloLit
                        ? _McuColors.soloTileBg
                        : _McuColors.tileOffBg,
                    barColor: soloLit ? Colors.white : _McuColors.soloCoral,
                    child: Text(
                      'S',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                        color: soloLit
                            ? _McuColors.soloCoral
                            : _McuColors.secondaryFg,
                        height: 1.0,
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),

          // 4. Dedicated dB Readout
          _McuDbReadout(
            rawListenable: _liveFaderRaw,
            touchedListenable: _faderTouched,
            meterLevel: _liveMeterLevel,
            isPeakAlert: _peakAlert,
          ),

          // 5. Flat Unified Fader (line only) + Embedded Audio Meter
          Expanded(
            child: Container(
              decoration: BoxDecoration(
                color: _McuColors.wellBg,
                border: Border(
                  top: BorderSide(color: Colors.white.withValues(alpha: 0.10)),
                ),
              ),
              child: Stack(
                children: [
                  Positioned.fill(
                    child: McuMeterBar(strip: strip, embeddedMode: true),
                  ),
                  const Positioned.fill(child: _UnityHairline()),
                  Positioned.fill(
                    child: McuLineFader(
                      strip: strip,
                      isActive: widget.isActive,
                      rawValueNotifier: _liveFaderRaw,
                      isTouchedNotifier: _faderTouched,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _McuMasterStrip extends StatefulWidget {
  const _McuMasterStrip({super.key, required this.isActive});

  final bool isActive;

  @override
  State<_McuMasterStrip> createState() => _McuMasterStripState();
}

class _McuMasterStripState extends State<_McuMasterStrip> {
  final ValueNotifier<int?> _liveMasterRaw = ValueNotifier<int?>(null);
  final ValueNotifier<bool> _masterTouched = ValueNotifier<bool>(false);

  @override
  void dispose() {
    _liveMasterRaw.dispose();
    _masterTouched.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      position: DecorationPosition.foreground,
      decoration: BoxDecoration(
        border: Border(
          right: BorderSide(color: Colors.white.withValues(alpha: 0.10)),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            height: 44,
            padding: const EdgeInsets.symmetric(horizontal: 4),
            color: _McuColors.headerBg,
            alignment: Alignment.center,
            child: const Text(
              'MASTER',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w400,
                color: _McuColors.neutralFg,
                height: 1.1,
              ),
            ),
          ),
          Container(
            height: 128,
            color: _McuColors.panBg,
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                CustomPaint(
                  size: const Size(28, 28),
                  painter: _StereoOutIconPainter(),
                ),
                const SizedBox(height: 8),
                const Text(
                  'STEREO OUT',
                  maxLines: 1,
                  style: TextStyle(
                    fontSize: 9.5,
                    fontWeight: FontWeight.w600,
                    letterSpacing: 0.8,
                    color: _McuColors.secondaryFg,
                  ),
                ),
              ],
            ),
          ),
          _McuDbReadout(
            rawListenable: _liveMasterRaw,
            touchedListenable: _masterTouched,
          ),
          Expanded(
            child: Container(
              decoration: BoxDecoration(
                color: _McuColors.wellBg,
                border: Border(
                  top: BorderSide(color: Colors.white.withValues(alpha: 0.10)),
                ),
              ),
              child: Stack(
                children: [
                  const Positioned.fill(child: _UnityHairline()),
                  Positioned.fill(
                    child: McuLineFader(
                      strip: 8,
                      isActive: widget.isActive,
                      rawValueNotifier: _liveMasterRaw,
                      isTouchedNotifier: _masterTouched,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _StripSquareTile extends StatelessWidget {
  const _StripSquareTile({
    required this.height,
    required this.bgColor,
    required this.barColor,
    required this.child,
  });

  final double height;
  final Color bgColor;
  final Color barColor;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Container(
      height: height,
      color: bgColor,
      padding: const EdgeInsets.only(top: 6, bottom: 5),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Expanded(child: Center(child: child)),
          Container(width: 16, height: 1, color: barColor),
        ],
      ),
    );
  }
}

class _McuDbReadout extends StatelessWidget {
  const _McuDbReadout({
    required this.rawListenable,
    required this.touchedListenable,
    this.meterLevel = 0,
    this.isPeakAlert = false,
  });

  final ValueListenable<int?> rawListenable;
  final ValueListenable<bool> touchedListenable;
  final int meterLevel;
  final bool isPeakAlert;

  @override
  Widget build(BuildContext context) {
    return Container(
      height: 36,
      color: _McuColors.dbBg,
      padding: const EdgeInsets.symmetric(horizontal: 2),
      alignment: Alignment.center,
      child: ValueListenableBuilder<bool>(
        valueListenable: touchedListenable,
        builder: (context, touched, _) {
          return ValueListenableBuilder<int?>(
            valueListenable: rawListenable,
            builder: (context, raw, _) {
              final String text;
              final Color targetColor;
              final Duration duration;
              if (touched) {
                text = raw == null
                    ? '—'
                    : ControlValueFormatter.formatMcuDb(raw / 16383.0);
                targetColor = _McuColors.controlBlue;
                duration = Duration.zero;
              } else if (isPeakAlert) {
                text = ControlValueFormatter.formatMcuMeterDb(
                  meterLevel,
                  overload: true,
                );
                targetColor = _McuColors.recordRed;
                duration = Duration.zero;
              } else if (meterLevel > 0) {
                text = ControlValueFormatter.formatMcuMeterDb(meterLevel);
                targetColor = _McuColors.neutralFg;
                duration = const Duration(milliseconds: 500);
              } else {
                text = raw == null
                    ? '—'
                    : ControlValueFormatter.formatMcuDb(raw / 16383.0);
                targetColor = _McuColors.neutralFg;
                duration = const Duration(milliseconds: 500);
              }
              return FittedBox(
                fit: BoxFit.scaleDown,
                child: AnimatedDefaultTextStyle(
                  duration: duration,
                  curve: Curves.easeOut,
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w700,
                    fontFeatures: const [FontFeature.tabularFigures()],
                    color: targetColor,
                  ),
                  child: Text(text, maxLines: 1),
                ),
              );
            },
          );
        },
      ),
    );
  }
}

class _UnityHairline extends StatelessWidget {
  const _UnityHairline();

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final bottom = constraints.maxHeight * (12864 / 16383);
        return Stack(
          children: [
            Positioned(
              left: 0,
              right: 0,
              bottom: bottom,
              child: IgnorePointer(
                child: Container(
                  height: 1,
                  color: Colors.white.withValues(alpha: 0.15),
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}

class _StereoOutIconPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()..color = _McuColors.secondaryFg;
    const bars = [
      (4.0, 8.0, 8.0),
      (8.0, 4.0, 16.0),
      (12.0, 7.0, 10.0),
      (16.0, 3.0, 18.0),
      (20.0, 8.0, 8.0),
    ];
    final sx = size.width / 24.0;
    final sy = size.height / 24.0;
    for (final (x, y, h) in bars) {
      canvas.drawRect(Rect.fromLTWH(x * sx, y * sy, 2.0 * sx, h * sy), paint);
    }
  }

  @override
  bool shouldRepaint(covariant _StereoOutIconPainter oldDelegate) => false;
}

class _McuGateTile extends ConsumerStatefulWidget {
  const _McuGateTile({
    required this.payload,
    required this.isActive,
    required this.child,
  });

  final McuActionPayload payload;
  final bool isActive;
  final Widget child;

  @override
  ConsumerState<_McuGateTile> createState() => _McuGateTileState();
}

class _McuGateTileState extends ConsumerState<_McuGateTile>
    with WidgetsBindingObserver {
  final _gate = MidiGate();
  int? _activePointer;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didUpdateWidget(covariant _McuGateTile oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.isActive) {
      _release();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) {
      _release();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _release();
    super.dispose();
  }

  void _release() {
    _activePointer = null;
    _gate.release();
  }

  @override
  Widget build(BuildContext context) {
    return Listener(
      behavior: HitTestBehavior.opaque,
      onPointerDown: (event) {
        if (!widget.isActive || _activePointer != null) return;
        _activePointer = event.pointer;
        _gate.press(ref.read(midiServiceProvider), widget.payload);
      },
      onPointerUp: (event) {
        if (_activePointer != event.pointer) return;
        _release();
      },
      onPointerCancel: (event) {
        if (_activePointer != event.pointer) return;
        _release();
      },
      child: widget.child,
    );
  }
}

/// Flat line-only MCU fader that writes 14-bit Pitch Bend and releases touch
/// cleanly on page switch, route stop, or app pause.
class McuLineFader extends ConsumerStatefulWidget {
  const McuLineFader({
    super.key,
    required this.strip,
    required this.isActive,
    required this.rawValueNotifier,
    this.isTouchedNotifier,
  });

  final int strip;
  final bool isActive;
  final ValueNotifier<int?> rawValueNotifier;
  final ValueNotifier<bool>? isTouchedNotifier;

  @override
  ConsumerState<McuLineFader> createState() => _McuLineFaderState();
}

class _McuLineFaderState extends ConsumerState<McuLineFader>
    with TickerProviderStateMixin, PerformanceTickerMixin {
  final _midiAction = MidiActionDispatcher();
  late final Stopwatch _midiThrottleStopwatch;
  int? _activePointerId;
  double? _normalized;

  McuActionPayload get _payload => McuActionPayload.fader(widget.strip);

  @override
  void initState() {
    super.initState();
    initPerformanceMixin();
    _midiThrottleStopwatch = Stopwatch()..start();
    final initial = ref.read(midiServiceProvider).mcuFaderValue(widget.strip);
    if (initial != null) {
      _normalized = (initial / 16383).clamp(0.0, 1.0);
      widget.rawValueNotifier.value = initial;
    }
  }

  @override
  void didUpdateWidget(covariant McuLineFader oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.isActive && !widget.isActive) {
      _endTouch(sendFinal: false);
    }
    if (oldWidget.strip != widget.strip) {
      _endTouch(sendFinal: false);
      final current = ref.read(midiServiceProvider).mcuFaderValue(widget.strip);
      _normalized = current == null ? null : (current / 16383).clamp(0.0, 1.0);
      widget.rawValueNotifier.value = current;
    }
  }

  @override
  void onAppLifecycleChanged(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) {
      _endTouch(sendFinal: false);
      return;
    }
    final latest = ref.read(midiServiceProvider).mcuFaderValue(widget.strip);
    if (!mounted) return;
    setState(() {
      _normalized = latest == null ? null : (latest / 16383).clamp(0.0, 1.0);
    });
    widget.rawValueNotifier.value = latest;
  }

  @override
  void dispose() {
    _endTouch(sendFinal: false);
    disposePerformanceMixin();
    super.dispose();
  }

  void _endTouch({required bool sendFinal}) {
    _activePointerId = null;
    final touchedNotifier = widget.isTouchedNotifier;
    if (touchedNotifier != null && touchedNotifier.value) {
      if (SchedulerBinding.instance.schedulerPhase ==
          SchedulerPhase.persistentCallbacks) {
        SchedulerBinding.instance.addPostFrameCallback((_) {
          touchedNotifier.value = false;
        });
      } else {
        touchedNotifier.value = false;
      }
    }
    if (!_midiAction.holdsMcuFader) return;
    _midiAction.end(mcuPosition: sendFinal ? _normalized : null);
  }

  double _normalizeY(double localY, double height) {
    if (height <= 0) return _normalized ?? 0.0;
    return (1.0 - (localY / height)).clamp(0.0, 1.0);
  }

  void _updateFromPointer(double localY, double height, {required bool force}) {
    final norm = _normalizeY(localY, height);
    final raw = (norm * 16383).round().clamp(0, 16383);
    if (_normalized != norm) {
      setState(() => _normalized = norm);
    }
    widget.rawValueNotifier.value = raw;
    if (force || _midiThrottleStopwatch.elapsedMilliseconds >= 8) {
      _midiThrottleStopwatch.reset();
      _midiAction.sendPosition(
        ref.read(midiServiceProvider),
        _payload,
        norm,
        legacyChannel: 0,
        legacyCc: -1,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<AsyncValue<int?>>(mcuFaderProvider(widget.strip), (_, next) {
      if (_activePointerId != null) return;
      if (next is AsyncData<int?>) {
        final raw = next.value;
        final nextNorm = raw == null ? null : (raw / 16383).clamp(0.0, 1.0);
        if (_normalized != nextNorm && mounted) {
          setState(() => _normalized = nextNorm);
        }
        widget.rawValueNotifier.value = raw;
      }
    });

    ref.listen<AsyncValue<bool>>(mcuRouteActiveProvider, (_, next) {
      if (next.value == false) {
        _endTouch(sendFinal: false);
        if (mounted && _normalized != null) {
          setState(() => _normalized = null);
        }
        widget.rawValueNotifier.value = null;
      }
    });

    final mcuRouteActive = ref.watch(mcuRouteActiveProvider).value ?? false;

    return LayoutBuilder(
      builder: (context, constraints) {
        final height = constraints.maxHeight;
        final norm = _normalized;
        final lineBottom = norm == null
            ? null
            : (norm * (height - 2.0).clamp(0.0, height));

        return Listener(
          behavior: HitTestBehavior.opaque,
          onPointerDown: (event) {
            if (!widget.isActive ||
                !mcuRouteActive ||
                _activePointerId != null) {
              return;
            }
            _activePointerId = event.pointer;
            widget.isTouchedNotifier?.value = true;
            final norm = _normalizeY(event.localPosition.dy, height);
            _midiAction.begin(ref.read(midiServiceProvider), _payload, norm);
            _updateFromPointer(event.localPosition.dy, height, force: true);
          },
          onPointerMove: (event) {
            if (_activePointerId != event.pointer) return;
            _updateFromPointer(event.localPosition.dy, height, force: false);
          },
          onPointerUp: (event) {
            if (_activePointerId != event.pointer) return;
            _normalized = _normalizeY(event.localPosition.dy, height);
            widget.rawValueNotifier.value = (_normalized! * 16383)
                .round()
                .clamp(0, 16383);
            _endTouch(sendFinal: true);
          },
          onPointerCancel: (event) {
            if (_activePointerId != event.pointer) return;
            _endTouch(sendFinal: false);
          },
          child: Stack(
            children: [
              if (lineBottom != null)
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: lineBottom,
                  child: IgnorePointer(
                    child: Container(height: 2, color: _McuColors.controlBlue),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }
}
