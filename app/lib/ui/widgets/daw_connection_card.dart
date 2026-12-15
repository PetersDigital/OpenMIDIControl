// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/protocol/mixer/mixer_state.dart';
import '../../core/transport/network_midi2/network_midi2_session.dart';
import '../midi_service.dart';
import '../midi_settings_state.dart';

const _ok = Color(0xFF66BB6A);
const _busy = Color(0xFFFFCA28);
const _bad = Color(0xFFE57373);
const _idle = Color(0xFF8B929E);

final _networkConnectedProvider = StreamProvider.autoDispose<bool>(
  (ref) => ref
      .watch(midiServiceProvider)
      .watchNetworkMidiRoute()
      .map((status) => status?.state == NetworkMidi2State.established),
);

/// Shows each part of an Open Host Protocol connection on its own line, so a
/// missing cable, a missing DAW script, and a loading mixer look different.
class DawConnectionCard extends ConsumerWidget {
  const DawConnectionCard({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final bindings = ref.watch(midiRouteBindingsProvider).value;
    final networkConnected = ref.watch(_networkConnectedProvider).value == true;
    final wiredConnected = switch (ref.watch(midiStatusProvider)) {
      MidiStatus.usbActive ||
      MidiStatus.usbHostConnected ||
      MidiStatus.connected => true,
      _ => false,
    };
    final view = ref.watch(
      sharedMixerStateProvider.select(
        (mixer) => (session: mixer.value?.session, bank: mixer.value?.bank),
      ),
    );
    final session = view.session ?? const HostSessionState();
    final status = session.status;

    final genericOnNetwork = bindings?.generic == GenericMidiRoute.network;
    final genericReady = genericOnNetwork ? networkConnected : wiredConnected;
    final surfaceReady =
        status != MixerSessionStatus.disabled &&
        status != MixerSessionStatus.waitingForRoute;
    final hasAdapter =
        session.sessionId != 0 &&
        session.adapterName.isNotEmpty &&
        status != MixerSessionStatus.incompatible;
    final bank = view.bank;

    final (adapterText, adapterColor) = switch (status) {
      _ when hasAdapter => (
        '${session.adapterName} · script ${session.hostVersion}',
        _ok,
      ),
      MixerSessionStatus.negotiating => ('Calling the DAW script', _busy),
      MixerSessionStatus.waitingForAdapter => (
        'No answer from the DAW script',
        _bad,
      ),
      MixerSessionStatus.incompatible => (
        'The DAW script needs an update',
        _bad,
      ),
      MixerSessionStatus.recovering => ('Reconnecting', _busy),
      _ => ('Waiting for the Surface route', _idle),
    };
    final (mixerText, mixerColor) = switch (status) {
      MixerSessionStatus.ready => ('Synchronized', _ok),
      MixerSessionStatus.synchronizing => ('Synchronizing', _busy),
      MixerSessionStatus.recovering => ('Reconnecting', _busy),
      _ => ('Not loaded', _idle),
    };

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _Row(
          id: 'generic',
          label: 'Generic MIDI',
          value:
              '${genericReady ? 'Ready' : 'Not connected'} · '
              '${genericOnNetwork ? 'Network' : 'Wired'}',
          color: genericReady ? _ok : _idle,
        ),
        _Row(
          id: 'surface',
          label: 'Surface',
          value:
              '${surfaceReady ? 'Connected' : 'Not connected'} · '
              '${bindings?.surface == McuSurfaceRoute.network ? 'Network' : 'Wired'}',
          color: surfaceReady ? _ok : _idle,
        ),
        _Row(
          id: 'adapter',
          label: 'DAW script',
          value: adapterText,
          color: adapterColor,
        ),
        _Row(id: 'mixer', label: 'Mixer', value: mixerText, color: mixerColor),
        if (status == MixerSessionStatus.ready &&
            bank != null &&
            bank.totalVisibleTracks > 0)
          _Row(
            id: 'bank',
            label: 'Bank',
            value: _bankText(bank.bankOffset, bank.totalVisibleTracks),
          ),
        if (status == MixerSessionStatus.waitingForAdapter)
          const Padding(
            padding: EdgeInsets.symmetric(horizontal: 4, vertical: 6),
            child: Text(
              'Start your DAW and check that its OpenMIDIControl script is '
              'enabled and uses this Surface port for input and output.',
              style: TextStyle(color: Color(0xFFA6C9F8), fontSize: 12),
            ),
          ),
        Align(
          alignment: Alignment.centerLeft,
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 6),
            child: FilledButton.tonal(
              onPressed: surfaceReady
                  ? () => ref.read(midiServiceProvider).resyncOmc()
                  : null,
              child: const Text('Resync mixer'),
            ),
          ),
        ),
        const _Diagnostics(),
      ],
    );
  }

  static String _bankText(int offset, int total) {
    final last = offset + 8 < total ? offset + 8 : total;
    return 'Tracks ${offset + 1}–$last of $total';
  }
}

/// Reads the session counters once a second, and only while it is open.
class _Diagnostics extends ConsumerStatefulWidget {
  const _Diagnostics();

  @override
  ConsumerState<_Diagnostics> createState() => _DiagnosticsState();
}

class _DiagnosticsState extends ConsumerState<_Diagnostics> {
  Timer? _timer;
  NetworkMidi2Stats? _network;

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  void _onExpansionChanged(bool isOpen) {
    _timer?.cancel();
    _timer = null;
    if (!isOpen) return;
    _timer = Timer.periodic(const Duration(seconds: 1), (_) => _refresh());
    _refresh();
  }

  Future<void> _refresh() async {
    final network = await ref.read(midiServiceProvider).readNetworkStats();
    if (mounted) setState(() => _network = network);
  }

  @override
  Widget build(BuildContext context) {
    final midi = ref.watch(midiServiceProvider);
    final coordinator = midi.omcCoordinator;
    final counters = coordinator.diagnostics;
    final session = coordinator.session;
    final connected = session.sessionId != 0;
    final lastSnapshotMs = counters.lastSnapshotMs;
    final silenceMs = midi.currentStopwatchMs - coordinator.lastHostRxMs;

    return ExpansionTile(
      title: const Text('Protocol diagnostics', style: TextStyle(fontSize: 13)),
      dense: true,
      tilePadding: const EdgeInsets.symmetric(horizontal: 4),
      childrenPadding: const EdgeInsets.only(bottom: 6),
      shape: const Border(),
      onExpansionChanged: _onExpansionChanged,
      children: [
        _Row(
          id: 'protocol',
          label: 'Protocol',
          value: 'OMC-HP ${counters.protocolVersion ?? '–'}',
        ),
        _Row(
          id: 'session',
          label: 'Session',
          value:
              '${connected ? '#${session.sessionId}' : 'None'} · '
              '${counters.sessions} started',
        ),
        _Row(
          id: 'host',
          label: 'Last DAW message',
          value: connected
              ? '${(silenceMs / 1000).toStringAsFixed(1)} s ago'
              : '–',
        ),
        _Row(
          id: 'snapshot',
          label: 'Last mixer load',
          value: lastSnapshotMs == null
              ? '–'
              : '$lastSnapshotMs ms · ${counters.snapshots} total',
        ),
        _Row(
          id: 'damaged',
          label: 'Damaged frames',
          value:
              '${counters.damagedReceived} received · '
              '${counters.damagedSent} sent',
        ),
        _Row(id: 'resends', label: 'Resends', value: '${session.resends}'),
        _Row(
          id: 'stale',
          label: 'Stale messages ignored',
          value: '${counters.staleDropped}',
        ),
        _Row(
          id: 'network',
          label: 'Network packets',
          value: switch (_network) {
            null => '–',
            final n => '${n.received} received · ${n.droppedOld} too old',
          },
        ),
        _Row(
          id: 'repairs',
          label: 'Network repairs',
          value: switch (_network) {
            null => '–',
            final n =>
              '${n.retransmitRequests} re-requests · ${n.resets} resets',
          },
        ),
        _Row(
          id: 'merged',
          label: 'Network moves merged',
          value: '${_network?.mergedMoves ?? '–'}',
        ),
        _Row(
          id: 'recoveries',
          label: 'Reconnects',
          value: counters.lastProblem.isEmpty
              ? '${counters.recoveries}'
              : '${counters.recoveries} · ${counters.lastProblem}',
        ),
        _Row(
          id: 'capabilities',
          label: 'Features',
          value: session.capabilities?.names.join(', ') ?? '–',
        ),
      ],
    );
  }
}

class _Row extends StatelessWidget {
  _Row({
    required String id,
    required this.label,
    required this.value,
    this.color,
  }) : super(key: ValueKey('daw_$id'));

  final String label;
  final String value;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 5),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            flex: 2,
            child: Text(
              label,
              style: const TextStyle(color: _idle, fontSize: 13),
            ),
          ),
          if (color case final color?) ...[
            Padding(
              padding: const EdgeInsets.only(top: 5, right: 8),
              child: SizedBox.square(
                dimension: 8,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: color,
                    shape: BoxShape.circle,
                  ),
                ),
              ),
            ),
          ],
          Expanded(
            flex: 3,
            child: Text(
              value,
              style: const TextStyle(color: Colors.white, fontSize: 13),
            ),
          ),
        ],
      ),
    );
  }
}
