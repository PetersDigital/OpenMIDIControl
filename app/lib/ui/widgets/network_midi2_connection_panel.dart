// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/transport/network_midi2/network_midi2_session.dart';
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
    _connection.setBrowsing(true);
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
    final state = ref.watch(networkMidi2ConnectionProvider).value;
    if (state == null) return const SizedBox.shrink();
    final session = state.session;
    final connected = session?.state == NetworkMidi2State.established;
    final waitingForApproval =
        state.hosting && session?.state == NetworkMidi2State.waitingForApproval;
    final peerName = session?.peer?.name;
    final address = state.lan?.address;
    final status = switch ((
      connected,
      state.hosting,
      state.localPort,
      address,
    )) {
      (true, _, _, _) => 'Connected to ${peerName ?? 'peer'}',
      (false, true, final int port, final String ip) =>
        'Listening on $ip:$port',
      (_, _, _, null) => 'Connect to a Wi-Fi or Ethernet network.',
      _ when state.requested => switch (session?.end) {
        NetworkMidi2End.declined => 'Invitation declined',
        NetworkMidi2End.authenticationRequired =>
          'Peer requires authentication. Configure it to accept connections without credentials.',
        NetworkMidi2End.peerClose => 'Peer disconnected',
        NetworkMidi2End.timeout => 'Session timed out',
        _ when session?.state == NetworkMidi2State.waitingForApproval =>
          'Waiting for peer approval',
        _ => 'Waiting for peer',
      },
      _ => 'Local address $address',
    };
    final error = _validation ?? state.error;

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            'Network MIDI 2.0',
            style: Theme.of(context).textTheme.titleSmall,
          ),
          const SizedBox(height: 4),
          Text(status),
          if (state.advertisedInstance case final instance?)
            Text('Advertised as $instance'),
          if (waitingForApproval) ...[
            Text('${peerName ?? 'A peer'} is requesting a session.'),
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
              trailing: TextButton(
                onPressed: peer.addresses.isEmpty
                    ? null
                    : () => _connection.connectPeer(peer),
                child: const Text('Connect'),
              ),
            ),
          Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Expanded(
                child: TextField(
                  controller: _address,
                  decoration: const InputDecoration(
                    labelText: 'IPv4 or host name',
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
                  decoration: const InputDecoration(labelText: 'Port'),
                  keyboardType: TextInputType.number,
                ),
              ),
            ],
          ),
          if (error != null)
            Text(
              error,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          Wrap(
            spacing: 8,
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
            ],
          ),
        ],
      ),
    );
  }
}
