// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/models/midi_route_bindings.dart';
import '../midi_settings_state.dart'
    show
        effectiveSurfaceProtocolProvider,
        mcuRouteActiveProvider,
        mcuTimecodeProvider,
        sharedMixerTransportProvider;

/// Standalone leaf widget displaying MCU or OMC-HP timecode and tempo/assignment
/// in the top header bar without triggering parent rebuilds.
class McuTimecodeDisplay extends ConsumerWidget {
  const McuTimecodeDisplay({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final mcuActive = ref.watch(mcuRouteActiveProvider).value ?? false;
    final protocol = ref.watch(effectiveSurfaceProtocolProvider);
    final isOmc = protocol == SurfaceProtocol.openHostProtocol;
    final omcTransport = isOmc
        ? ref.watch(sharedMixerTransportProvider).value
        : null;
    final state = isOmc ? null : ref.watch(mcuTimecodeProvider).value;
    if (!mcuActive && state == null && omcTransport == null) {
      return const SizedBox.shrink();
    }
    final hasTc = isOmc
        ? (omcTransport != null && omcTransport.timeString.isNotEmpty)
        : (state?.hasTimecode ?? false);
    final hasAsg = isOmc
        ? (omcTransport != null && omcTransport.bpmX100 > 0)
        : (state?.hasAssignment ?? false);
    final rawTc = hasTc
        ? (isOmc ? omcTransport!.timeString : state!.timecode)
        : '00.00.00.000';
    final tcText =
        (!isOmc && hasTc && rawTc.length > 12 && rawTc.startsWith('0'))
        ? rawTc.substring(1)
        : rawTc;
    final badgeText = isOmc
        ? '${(omcTransport!.bpmX100 / 100).round()} BPM'
        : (state?.assignment ?? '');

    return RepaintBoundary(
      child: Semantics(
        container: true,
        label: hasTc ? 'Timecode $tcText' : 'Timecode standby',
        child: SizedBox(
          width: double.infinity,
          height: 38,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  if (hasAsg) ...[
                    Text(
                      badgeText,
                      maxLines: 1,
                      softWrap: false,
                      style: const TextStyle(
                        fontFamily: 'Space Grotesk',
                        fontSize: 13,
                        fontWeight: FontWeight.w700,
                        color: Color(0xFFFFB300),
                      ),
                    ),
                    const SizedBox(width: 8),
                  ],
                  Text(
                    tcText,
                    maxLines: 1,
                    softWrap: false,
                    style: TextStyle(
                      fontFamily: 'Space Grotesk',
                      fontSize: 18,
                      fontWeight: FontWeight.w700,
                      fontFeatures: const [FontFeature.tabularFigures()],
                      color: hasTc ? const Color(0xFF4DD0E1) : Colors.white38,
                      letterSpacing: 1.0,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
