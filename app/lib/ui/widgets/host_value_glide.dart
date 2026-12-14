// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

import 'package:flutter/scheduler.dart' show SchedulerBinding, Ticker;
import 'package:material_ui/material_ui.dart';

/// Draws a host value that arrives only a few times a second as one even move.
///
/// Cubase reports a mouse drag about every 110 ms. Each new [value] is reached
/// over slightly more than the time the previous one took to arrive, so the
/// motion does not pause between updates. This only affects drawing; readouts
/// and outgoing MIDI must use the real value.
class HostValueGlide extends StatefulWidget {
  const HostValueGlide({
    super.key,
    required this.value,
    required this.builder,
    this.identity,
    this.snap = false,
  });

  final double? value;

  /// The control shown. A different one starts at its own value.
  final Object? identity;

  /// Shows [value] at once, for example while a finger moves the control.
  final bool snap;
  final Widget Function(BuildContext context, double? value) builder;

  @override
  State<HostValueGlide> createState() => _HostValueGlideState();
}

class _HostValueGlideState extends State<HostValueGlide>
    with SingleTickerProviderStateMixin {
  static const _restMs = 250;
  static const _firstGlideMs = 110.0;
  static const _maxGlideMs = 200.0;

  late final Ticker _ticker;
  double? _shown;
  double _from = 0;
  Duration _startedAt = Duration.zero;
  Duration? _lastUpdateAt;
  double _glideMs = _firstGlideMs;

  static Duration get _now => SchedulerBinding.instance.currentFrameTimeStamp;

  @override
  void initState() {
    super.initState();
    _ticker = createTicker(_onTick);
    _shown = widget.value;
  }

  @override
  void didUpdateWidget(HostValueGlide oldWidget) {
    super.didUpdateWidget(oldWidget);
    final value = widget.value;
    final shown = _shown;
    if (widget.snap ||
        value == null ||
        shown == null ||
        widget.identity != oldWidget.identity) {
      _ticker.stop();
      _shown = value;
      _lastUpdateAt = null;
      return;
    }
    if (value == oldWidget.value) return;
    final now = _now;
    final last = _lastUpdateAt;
    final sinceLastMs = last == null ? _restMs : (now - last).inMilliseconds;
    _glideMs = sinceLastMs >= _restMs
        ? _firstGlideMs
        : (sinceLastMs * 1.2).clamp(1.0, _maxGlideMs);
    _lastUpdateAt = now;
    _startedAt = now;
    _from = shown;
    if (!_ticker.isActive) _ticker.start();
  }

  void _onTick(Duration _) {
    final target = widget.value!;
    final progress = (_now - _startedAt).inMicroseconds / 1000 / _glideMs;
    if (progress >= 1) _ticker.stop();
    setState(() {
      _shown = progress >= 1 ? target : _from + (target - _from) * progress;
    });
  }

  @override
  void dispose() {
    _ticker.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.builder(context, _shown);
}
