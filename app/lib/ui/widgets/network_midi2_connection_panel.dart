// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../midi_settings_state.dart'
    show GenericMidiRoute, McuSurfaceRoute, midiRouteBindingsProvider;
import '../network_midi2_connection_state.dart';

class NetworkMidi2ConnectionPanel extends ConsumerStatefulWidget {
  const NetworkMidi2ConnectionPanel({super.key});

  @override
  ConsumerState<NetworkMidi2ConnectionPanel> createState() =>
      _NetworkMidi2ConnectionPanelState();
}

class _NetworkMidi2ConnectionPanelState
    extends ConsumerState<NetworkMidi2ConnectionPanel> {
  final _address = TextEditingController();
  final _port = TextEditingController();
  late final NetworkMidi2ConnectionController _connection;
  String? _validation;

  @override
  void initState() {
    super.initState();
    _connection = ref.read(networkMidi2ControllerProvider);
    _connection.refreshDiscovery();
  }

  @override
  void dispose() {
    _connection.setBrowsing(false);
    _address.dispose();
    _port.dispose();
    super.dispose();
  }

  Future<void> _connectManually() async {
    final port = int.tryParse(_port.text.trim());
    if (port == null || port < 1 || port > 65535) {
      setState(() => _validation = 'Enter a port from 1 to 65535.');
      return;
    }
    setState(() => _validation = null);
    try {
      await _connection.connectManual(_address.text, port);
    } on FormatException catch (error) {
      if (mounted) setState(() => _validation = error.message);
    }
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(midiRouteBindingsProvider, (prev, next) {
      final prevVal = prev?.value;
      final nextVal = next.value;
      if (nextVal == null) return;
      final genericSwitchedToNet =
          nextVal.generic == GenericMidiRoute.network &&
          prevVal?.generic != GenericMidiRoute.network;
      final surfaceSwitchedToNet =
          nextVal.surface == McuSurfaceRoute.network &&
          prevVal?.surface != McuSurfaceRoute.network;
      if (genericSwitchedToNet || surfaceSwitchedToNet) {
        _connection.refreshDiscovery();
      }
    });
    final state = ref.watch(networkMidi2ConnectionProvider).value;
    if (state == null) return const SizedBox.shrink();
    final phase = state.phase;
    final waitingForApproval =
        state.hosting &&
        phase == NetworkMidi2ConnectionPhase.waitingForApproval;
    final peerName = state.session?.peer?.name;
    final host = state.rememberedHost;
    final address = state.lan?.address;
    final status = switch (phase) {
      NetworkMidi2ConnectionPhase.connected =>
        'Connected to ${peerName ?? host ?? 'peer'}',
      NetworkMidi2ConnectionPhase.hosting =>
        state.localPort == null
            ? 'Starting Network MIDI host'
            : 'Listening on $address:${state.localPort}',
      NetworkMidi2ConnectionPhase.offline =>
        'Connect to a Wi-Fi or Ethernet network.',
      NetworkMidi2ConnectionPhase.lookingForHost =>
        'Looking for ${host ?? 'the host'}',
      NetworkMidi2ConnectionPhase.connecting =>
        'Connecting to ${host ?? 'the host'}',
      NetworkMidi2ConnectionPhase.waitingForApproval when state.hosting =>
        '${peerName ?? 'A peer'} is requesting a session.',
      NetworkMidi2ConnectionPhase.waitingForApproval =>
        'Waiting for approval on ${host ?? 'the host'}',
      NetworkMidi2ConnectionPhase.reconnecting =>
        'Connection lost. Reconnecting to ${host ?? 'the host'}',
      NetworkMidi2ConnectionPhase.declined => 'Invitation declined',
      NetworkMidi2ConnectionPhase.authenticationRequired =>
        'Peer requires authentication. Configure it to accept connections without credentials.',
      NetworkMidi2ConnectionPhase.unexpectedPeer =>
        'The host identity changed. Select the host again to connect.',
      NetworkMidi2ConnectionPhase.disconnected when host != null =>
        'Automatic connection to $host paused',
      NetworkMidi2ConnectionPhase.disconnected =>
        'Select a host to connect automatically',
    };
    final retryOffered =
        phase == NetworkMidi2ConnectionPhase.declined ||
        phase == NetworkMidi2ConnectionPhase.authenticationRequired;
    final error = _validation ?? state.error;

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            status,
            style: TextStyle(
              fontSize: 13,
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
          if (state.advertisedInstance case final instance?)
            Text('Advertised as $instance'),
          if (waitingForApproval) ...[
            Wrap(
              spacing: 8,
              children: [
                FilledButton.tonal(
                  onPressed: () => _connection.decideInvitation(true),
                  child: const Text('Approve'),
                ),
                OutlinedButton(
                  onPressed: () => _connection.decideInvitation(false),
                  child: const Text('Decline'),
                ),
              ],
            ),
          ],
          for (final peer in state.peers)
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(peer.name),
              subtitle: Text(
                peer.addresses.isEmpty
                    ? 'IPv6 only'
                    : '${peer.addresses.first}:${peer.port}',
              ),
              trailing: peer.key == state.connectedPeerKey
                  ? const Text('Connected')
                  : TextButton(
                      onPressed: peer.addresses.isEmpty
                          ? null
                          : () => _connection.connectPeer(peer),
                      child: const Text('Connect'),
                    ),
            ),
          const SizedBox(height: 8),
          Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Expanded(
                child: TextField(
                  controller: _address,
                  decoration: const InputDecoration(
                    labelText: 'IPv4 or host name',
                    isDense: true,
                  ),
                  keyboardType: TextInputType.url,
                  autocorrect: false,
                ),
              ),
              const SizedBox(width: 8),
              SizedBox(
                width: 80,
                child: TextField(
                  controller: _port,
                  decoration: const InputDecoration(
                    labelText: 'Port',
                    isDense: true,
                  ),
                  keyboardType: TextInputType.number,
                ),
              ),
            ],
          ),
          if (error != null) ...[
            const SizedBox(height: 6),
            Text(
              error,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          ],
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              FilledButton.tonal(
                onPressed: state.lan == null ? null : _connectManually,
                child: const Text('Connect by address'),
              ),
              OutlinedButton(
                onPressed: state.lan == null || state.hosting
                    ? null
                    : _connection.host,
                child: const Text('Start host'),
              ),
              if (state.requested)
                TextButton(
                  onPressed: _connection.stop,
                  child: const Text('Disconnect'),
                ),
              if (host != null && (!state.requested || retryOffered))
                TextButton(
                  onPressed: _connection.resumeHost,
                  child: Text(retryOffered ? 'Retry' : 'Resume auto-connect'),
                ),
            ],
          ),
        ],
      ),
    );
  }
}
