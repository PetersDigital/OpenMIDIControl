// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

import 'dart:math' as math;

import 'package:flutter/scheduler.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/lifecycle/app_lifecycle_manager.dart';
import '../../core/models/midi_route_bindings.dart';
import '../../core/protocol/mcu/mcu_meter_state.dart';
import '../midi_service.dart';
import '../midi_settings_state.dart'
    show
        effectiveSurfaceProtocolProvider,
        mcuMeterProvider,
        sharedMixerStripProvider;

/// Leaf-scoped 12-segment vertical MCU meter with latched overload indicator.
class McuMeterBar extends ConsumerStatefulWidget {
  const McuMeterBar({
    super.key,
    required this.strip,
    this.embeddedMode = false,
    this.isActive = true,
  });

  final int strip;
  final bool embeddedMode;
  final bool isActive;

  @override
  ConsumerState<McuMeterBar> createState() => _McuMeterBarState();
}

class _McuMeterBarState extends ConsumerState<McuMeterBar>
    with SingleTickerProviderStateMixin {
  Ticker? _ticker;
  Duration? _lastTickElapsed;
  final ValueNotifier<double> _levelNotifier = ValueNotifier<double>(0.0);
  bool _overload = false;

  @override
  void initState() {
    super.initState();
    _ticker = createTicker(_onTick);
    final initial = ref.read(midiServiceProvider).mcuMeterState(widget.strip);
    _overload = initial?.overload ?? false;
    if (initial != null && initial.level > 0) {
      _levelNotifier.value = initial.level.toDouble();
    }
  }

  @override
  void didUpdateWidget(covariant McuMeterBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.isActive && !widget.isActive) {
      _lastTickElapsed = null;
      _ticker?.stop();
    } else if (!oldWidget.isActive && widget.isActive) {
      _syncTicker(
        ref.read(midiServiceProvider).mcuMeterState(widget.strip),
        ref.read(appLifecycleStateProvider),
      );
    }
    if (oldWidget.strip != widget.strip) {
      final meter = ref.read(midiServiceProvider).mcuMeterState(widget.strip);
      _overload = meter?.overload ?? false;
      _levelNotifier.value = (meter?.level ?? 0).toDouble();
      _lastTickElapsed = null;
    }
  }

  @override
  void dispose() {
    _ticker?.dispose();
    _levelNotifier.dispose();
    super.dispose();
  }

  void _onTick(Duration elapsed) {
    final dtSec =
        ((elapsed - (_lastTickElapsed ?? elapsed)).inMicroseconds / 1000000.0)
            .clamp(0.0, 0.05);
    _lastTickElapsed = elapsed;

    final service = ref.read(midiServiceProvider);
    final meter = service.mcuMeterState(widget.strip);
    final nowMs = service.currentStopwatchMs;
    final target =
        meter?.decayedLevelDouble(nowMs, decayMsPerSegment: 220) ?? 0.0;
    final current = _levelNotifier.value;

    final tau = target > current ? 0.025 : 0.220;
    final alpha = 1.0 - math.exp(-dtSec / tau);
    final next = current + (target - current) * alpha;

    if (next <= 0.015 && target <= 0.015) {
      _levelNotifier.value = 0.0;
      _lastTickElapsed = null;
      _ticker?.stop();
    } else if (_levelNotifier.value != next) {
      _levelNotifier.value = next;
    }
  }

  void _syncTicker(McuMeterState? meter, AppLifecycleState lifecycle) {
    final active =
        widget.isActive &&
        lifecycle == AppLifecycleState.resumed &&
        ((meter != null && meter.level > 0) || _levelNotifier.value > 0.015);
    if (active) {
      if (!(_ticker?.isActive ?? false)) {
        _lastTickElapsed = null;
        _ticker?.start();
      }
    } else if (_ticker?.isActive ?? false) {
      _lastTickElapsed = null;
      _ticker?.stop();
    }
  }

  McuMeterState? _readActiveMeter(
    MidiService service,
    SurfaceProtocol? protocol,
  ) {
    if (protocol == SurfaceProtocol.openHostProtocol) {
      final shared = service.sharedMixerState.stripAt(widget.strip).meter;
      if (!shared.isAvailable) return null;
      return McuMeterState(
        strip: widget.strip,
        level: (shared.level * McuMeterState.maxLevel).round().clamp(
          0,
          McuMeterState.maxLevel,
        ),
        aboveRange: shared.aboveRange,
        overload: shared.overload,
        updatedAtMs: shared.updatedAtMs,
      );
    }
    return service.mcuMeterState(widget.strip);
  }

  @override
  Widget build(BuildContext context) {
    final lifecycle = ref.watch(appLifecycleStateProvider);
    final protocol = ref.watch(effectiveSurfaceProtocolProvider);

    if (protocol == SurfaceProtocol.openHostProtocol) {
      ref.listen(sharedMixerStripProvider(widget.strip), (_, next) {
        final shared = next.value?.meter;
        final meter = shared != null && shared.isAvailable
            ? McuMeterState(
                strip: widget.strip,
                level: (shared.level * McuMeterState.maxLevel).round().clamp(
                  0,
                  McuMeterState.maxLevel,
                ),
                aboveRange: shared.aboveRange,
                overload: shared.overload,
                updatedAtMs: shared.updatedAtMs,
              )
            : null;
        final nextOverload = meter?.overload ?? false;
        if (nextOverload != _overload && mounted) {
          setState(() => _overload = nextOverload);
        }
        _syncTicker(meter, ref.read(appLifecycleStateProvider));
      });
    } else {
      ref.listen<AsyncValue<McuMeterState?>>(mcuMeterProvider(widget.strip), (
        _,
        next,
      ) {
        final meter = next.value;
        final nextOverload = meter?.overload ?? false;
        if (nextOverload != _overload && mounted) {
          setState(() => _overload = nextOverload);
        }
        _syncTicker(meter, ref.read(appLifecycleStateProvider));
      });
    }

    _syncTicker(
      _readActiveMeter(ref.read(midiServiceProvider), protocol),
      lifecycle,
    );

    return Semantics(
      container: true,
      label: _overload ? 'Meter overload' : null,
      child: RepaintBoundary(
        child: CustomPaint(
          painter: _McuMeterPainter(
            levelNotifier: _levelNotifier,
            overload: _overload,
            embeddedMode: widget.embeddedMode,
          ),
        ),
      ),
    );
  }
}

class _McuMeterPainter extends CustomPainter {
  _McuMeterPainter({
    required this.levelNotifier,
    required this.overload,
    required this.embeddedMode,
  }) : super(repaint: levelNotifier);

  final ValueNotifier<double> levelNotifier;
  final bool overload;
  final bool embeddedMode;

  final Paint _bgPaint = Paint()..color = const Color(0xFF1A1D24);
  final Paint _gradientPaint = Paint();
  final Paint _capPaint = Paint();
  Size? _lastShaderSize;
  bool? _lastEmbeddedMode;

  @override
  void paint(Canvas canvas, Size size) {
    const capHeight = 3.0;
    final barTop = embeddedMode ? 0.0 : capHeight + 2.0;
    final barHeight = size.height - barTop;
    if (barHeight <= 0) return;

    final trackRect = Rect.fromLTWH(0, barTop, size.width, barHeight);
    if (!embeddedMode) {
      canvas.drawRect(trackRect, _bgPaint);
    }

    final level = levelNotifier.value;
    if (level > 0.01) {
      if (_lastShaderSize != size || _lastEmbeddedMode != embeddedMode) {
        _lastShaderSize = size;
        _lastEmbeddedMode = embeddedMode;
        _gradientPaint.shader = LinearGradient(
          begin: Alignment.bottomCenter,
          end: Alignment.topCenter,
          colors: embeddedMode
              ? const [
                  Color(0x4D34C759),
                  Color(0x4D34C759),
                  Color(0x4DFFB74D),
                  Color(0x4DFF5252),
                ]
              : const [
                  Color(0xFF34C759),
                  Color(0xFF34C759),
                  Color(0xFFFFB300),
                  Color(0xFFFF3B30),
                ],
          stops: const [0.0, 0.65, 0.85, 1.0],
        ).createShader(trackRect);
      }
      final fillHeight = barHeight * (level / McuMeterState.maxLevel);
      final fillRect = Rect.fromLTWH(
        0,
        size.height - fillHeight,
        size.width,
        fillHeight,
      );
      canvas.drawRect(fillRect, _gradientPaint);
    }

    if (!embeddedMode || overload) {
      _capPaint.color = overload
          ? (embeddedMode ? const Color(0xFFFF5252) : const Color(0xFFFF3B30))
          : const Color(0xFF1A1D24);
      canvas.drawRect(Rect.fromLTWH(0, 0, size.width, capHeight), _capPaint);
    }
  }

  @override
  bool shouldRepaint(_McuMeterPainter oldDelegate) =>
      oldDelegate.levelNotifier != levelNotifier ||
      oldDelegate.overload != overload ||
      oldDelegate.embeddedMode != embeddedMode;
}
