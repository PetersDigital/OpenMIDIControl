// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../network_midi2_connection_state.dart';

/// How long a live Network MIDI 2.0 session outlasts leaving the app.
class BackgroundKeepAliveSetting extends StatelessWidget {
  const BackgroundKeepAliveSetting({
    super.key,
    required this.minutes,
    required this.onChanged,
  });

  final int minutes;
  final ValueChanged<int> onChanged;

  static String label(int minutes) => switch (minutes) {
    0 => 'Off',
    60 => '1 hour',
    _ => '$minutes min',
  };

  @override
  Widget build(BuildContext context) {
    return ListTile(
      dense: true,
      contentPadding: const EdgeInsets.symmetric(horizontal: 4),
      title: const Text('Stay connected in the background'),
      subtitle: Text(
        minutes == 0
            ? 'The DAW connection ends when you leave the app.'
            : 'Switch apps without losing the DAW. Uses some battery.',
      ),
      trailing: DropdownButton<int>(
        value: minutes,
        items: [
          for (final choice
              in NetworkMidi2ConnectionController.backgroundKeepAliveChoices)
            DropdownMenuItem(value: choice, child: Text(label(choice))),
        ],
        onChanged: (value) {
          if (value != null && value != minutes) onChanged(value);
        },
      ),
    );
  }
}

/// [BackgroundKeepAliveSetting] bound to the Network MIDI 2.0 controller.
class NetworkMidi2BackgroundKeepAlive extends ConsumerWidget {
  const NetworkMidi2BackgroundKeepAlive({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final minutes =
        ref
            .watch(networkMidi2ConnectionProvider)
            .value
            ?.backgroundKeepAliveMinutes ??
        NetworkMidi2ConnectionController.defaultBackgroundKeepAliveMinutes;
    return BackgroundKeepAliveSetting(
      minutes: minutes,
      onChanged: (value) => ref
          .read(networkMidi2ControllerProvider)
          .setBackgroundKeepAlive(value),
    );
  }
}
