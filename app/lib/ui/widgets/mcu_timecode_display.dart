// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../midi_settings_state.dart'
    show mcuRouteActiveProvider, mcuTimecodeProvider;

/// Standalone leaf widget displaying MCU timecode and 2-char assignment
/// in the top header bar without triggering parent rebuilds.
class McuTimecodeDisplay extends ConsumerWidget {
  const McuTimecodeDisplay({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final mcuActive = ref.watch(mcuRouteActiveProvider).value ?? false;
    final state = ref.watch(mcuTimecodeProvider).value;
    if (!mcuActive && state == null) {
      return const SizedBox.shrink();
    }
    final hasTc = state?.hasTimecode ?? false;
    final hasAsg = state?.hasAssignment ?? false;
    final rawTc = hasTc ? state!.timecode : '00.00.00.000';
    final tcText = (hasTc && rawTc.length > 12 && rawTc.startsWith('0'))
        ? rawTc.substring(1)
        : rawTc;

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
                      state!.assignment,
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
