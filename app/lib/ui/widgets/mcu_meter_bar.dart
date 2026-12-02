// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

import 'package:flutter/scheduler.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/lifecycle/app_lifecycle_manager.dart';
import '../../core/protocol/mcu/mcu_meter_state.dart';
import '../midi_service.dart';
import '../midi_settings_state.dart' show mcuMeterProvider;

/// Leaf-scoped 12-segment vertical MCU meter with latched overload indicator.
class McuMeterBar extends ConsumerStatefulWidget {
  const McuMeterBar({super.key, required this.strip});

  final int strip;

  @override
  ConsumerState<McuMeterBar> createState() => _McuMeterBarState();
}

class _McuMeterBarState extends ConsumerState<McuMeterBar>
    with SingleTickerProviderStateMixin {
  Ticker? _ticker;
  final ValueNotifier<int> _levelNotifier = ValueNotifier<int>(0);

  @override
  void initState() {
    super.initState();
    _ticker = createTicker(_onTick);
  }

  @override
  void dispose() {
    _ticker?.dispose();
    _levelNotifier.dispose();
    super.dispose();
  }

  void _onTick(Duration _) {
    final meter = ref.read(mcuMeterProvider(widget.strip)).value;
    final nowMs = ref.read(midiServiceProvider).currentStopwatchMs;
    final level = meter?.decayedLevel(nowMs) ?? 0;
    if (level <= 0) {
      _ticker?.stop();
    }
    if (_levelNotifier.value != level) {
      _levelNotifier.value = level;
    }
  }

  void _syncTicker(McuMeterState? meter, AppLifecycleState lifecycle) {
    final active =
        meter != null &&
        meter.level > 0 &&
        lifecycle == AppLifecycleState.resumed;
    if (active) {
      if (!(_ticker?.isActive ?? false)) {
        _ticker?.start();
      }
    } else if (_ticker?.isActive ?? false) {
      _ticker?.stop();
    }
  }

  @override
  Widget build(BuildContext context) {
    final meter = ref.watch(mcuMeterProvider(widget.strip)).value;
    final lifecycle = ref.watch(appLifecycleStateProvider);
    _syncTicker(meter, lifecycle);
    final nowMs = ref.read(midiServiceProvider).currentStopwatchMs;
    final level = meter?.decayedLevel(nowMs) ?? 0;
    _levelNotifier.value = level;
    final overload = meter?.overload ?? false;

    return Semantics(
      container: true,
      label: overload ? 'Meter overload' : null,
      child: RepaintBoundary(
        child: CustomPaint(
          painter: _McuMeterPainter(
            levelNotifier: _levelNotifier,
            overload: overload,
          ),
        ),
      ),
    );
  }
}

class _McuMeterPainter extends CustomPainter {
  _McuMeterPainter({required this.levelNotifier, required this.overload})
    : super(repaint: levelNotifier);

  final ValueNotifier<int> levelNotifier;
  final bool overload;

  @override
  void paint(Canvas canvas, Size size) {
    const capHeight = 3.0;
    const capGap = 2.0;
    const barTop = capHeight + capGap;
    final barHeight = size.height - barTop;
    if (barHeight <= 0) return;

    final trackRect = Rect.fromLTWH(0, barTop, size.width, barHeight);
    canvas.drawRect(trackRect, Paint()..color = const Color(0xFF1A1D24));

    final level = levelNotifier.value;
    if (level > 0) {
      final fillHeight = barHeight * (level / McuMeterState.maxLevel);
      final fillRect = Rect.fromLTWH(
        0,
        size.height - fillHeight,
        size.width,
        fillHeight,
      );
      final gradientPaint = Paint()
        ..shader = const LinearGradient(
          begin: Alignment.bottomCenter,
          end: Alignment.topCenter,
          colors: [
            Color(0xFF34C759),
            Color(0xFF34C759),
            Color(0xFFFFB300),
            Color(0xFFFF3B30),
          ],
          stops: [0.0, 0.65, 0.85, 1.0],
        ).createShader(trackRect);
      canvas.drawRect(fillRect, gradientPaint);
    }

    canvas.drawRect(
      Rect.fromLTWH(0, 0, size.width, capHeight),
      Paint()
        ..color = overload ? const Color(0xFFFF3B30) : const Color(0xFF1A1D24),
    );
  }

  @override
  bool shouldRepaint(_McuMeterPainter oldDelegate) =>
      oldDelegate.levelNotifier != levelNotifier ||
      oldDelegate.overload != overload;
}
