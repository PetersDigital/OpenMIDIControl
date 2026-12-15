// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial
import 'dart:io' show Platform;

import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/protocol/mixer/mixer_state.dart';
import '../core/protocol/ump/ump_endpoint_session.dart';
import 'diagnostics/diagnostics_console.dart';
import 'midi_service.dart';
import 'midi_settings_state.dart';
import 'design_system.dart';
import 'network_midi2_connection_state.dart';
import 'side_panel_state.dart';
import 'widgets/background_keep_alive_setting.dart';
import 'widgets/daw_connection_card.dart';
import 'widgets/network_midi2_connection_panel.dart';

class MidiSettingsScreen extends ConsumerWidget {
  const MidiSettingsScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final connectedDevice = ref.watch(
      connectedMidiDeviceProvider.select((state) => state.connectedDevice),
    );
    final activeInputPort = ref.watch(
      connectedMidiDeviceProvider.select((state) => state.inputPort),
    );
    final activeOutputPort = ref.watch(
      connectedMidiDeviceProvider.select((state) => state.outputPort),
    );
    final midiStatus = ref.watch(midiStatusProvider);
    final route = ref.watch(midiRouteStatusProvider).value;
    final midiDevicesAsyncValue = ref.watch(midiDevicesProvider);
    final bindings = ref.watch(midiRouteBindingsProvider).value;
    final protocolBindings =
        ref.watch(surfaceProtocolBindingsProvider).value ??
        defaultSurfaceProtocolBindings;
    final effectiveProtocol = ref.watch(effectiveSurfaceProtocolProvider);
    final surface = bindings?.surface;
    final mcuStatus =
        surface == McuSurfaceRoute.wired || surface == McuSurfaceRoute.network
        ? ref.watch(mcuSessionStatusProvider).value
        : null;
    final omcStatus =
        effectiveProtocol == SurfaceProtocol.openHostProtocol &&
            (surface == McuSurfaceRoute.wired ||
                surface == McuSurfaceRoute.network)
        ? ref.watch(
            sharedMixerStateProvider.select((m) => m.value?.session.status),
          )
        : null;
    final String? autoStatus;
    if (surface == McuSurfaceRoute.wiredAuto) {
      final mcuDetected = ref.watch(mcuRouteActiveProvider).value == true;
      autoStatus = mcuDetected
          ? 'Auto detected MCU'
          : 'Auto listening · Generic MIDI';
    } else {
      autoStatus = null;
    }

    Future<void> saveBinding(
      Future<void> Function(MidiRouteBindingsNotifier) save,
    ) async {
      try {
        await save(ref.read(midiRouteBindingsProvider.notifier));
      } catch (_) {
        if (context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Could not save the MIDI route.')),
          );
        }
      }
    }

    Future<void> saveProtocol(
      Future<void> Function(SurfaceProtocolBindingsNotifier) save,
    ) async {
      try {
        await save(ref.read(surfaceProtocolBindingsProvider.notifier));
      } catch (_) {
        if (context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('Could not save the Surface protocol.'),
            ),
          );
        }
      }
    }

    return Scaffold(
      appBar: AppBar(
        backgroundColor: Theme.of(context).colorScheme.surfaceContainerHigh,
        automaticallyImplyLeading: false,
        leading: MediaQuery.of(context).orientation == Orientation.landscape
            ? IconButton(
                icon: const Icon(Icons.close),
                onPressed: () => ref.read(sidePanelProvider.notifier).hide(),
              )
            : IconButton(
                icon: const Icon(Icons.arrow_back),
                onPressed: () => Navigator.pop(context),
              ),
        title: Text(
          'MIDI Ports Configuration',
          style: AppText.system(
            color: Colors.white,
            fontWeight: FontWeight.bold,
          ),
        ),
        iconTheme: IconThemeData(
          color: Theme.of(context).colorScheme.primaryContainer,
        ),
        actions: [
          IconButton(
            icon: const Icon(Icons.bug_report, size: 24, color: Colors.amber),
            tooltip: 'View Diagnostics',
            onPressed: () {
              showModalBottomSheet(
                context: context,
                backgroundColor: Colors.black,
                shape: const RoundedRectangleBorder(
                  borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
                ),
                builder: (context) {
                  return const SizedBox(
                    height: 400,
                    child: DiagnosticsConsole(),
                  );
                },
              );
            },
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 20),
        children: [
          // Status banner
          _buildStatusBanner(context, midiStatus, connectedDevice),

          const SizedBox(height: 24),

          // --- MOVED CONNECTIONS SETTINGS ---
          _sectionHeader(
            'CONNECTIONS',
            trailing: Platform.isAndroid
                ? IconButton(
                    icon: const Icon(Icons.refresh, size: 18),
                    tooltip: 'Refresh Network MIDI 2.0 hosts',
                    visualDensity: VisualDensity.compact,
                    onPressed: () => ref
                        .read(networkMidi2ControllerProvider)
                        .refreshDiscovery(),
                  )
                : null,
          ),
          const SizedBox(height: 8),
          _sectionCard(
            children: [
              if (route != null) ...[
                Builder(
                  builder: (context) {
                    final routeSubtitle = [
                      if (route.endpointName case final name?
                          when name.isNotEmpty)
                        name,
                      if (route.peerProtocol case final peer?)
                        'Peer reports ${peer.label}',
                      if (route.functionBlockCount case final count?)
                        count == 1
                            ? '1 function block'
                            : '$count function blocks',
                      if (route.discovery == UmpDiscoveryStatus.waiting)
                        'Waiting for UMP endpoint',
                      if (route.discovery == UmpDiscoveryStatus.timedOut)
                        'No UMP discovery reply',
                    ].join(' · ');
                    return ListTile(
                      dense: true,
                      visualDensity: VisualDensity.compact,
                      contentPadding: const EdgeInsets.symmetric(horizontal: 4),
                      title: Text(
                        '${route.transport} · ${route.protocol.label}'
                        '${route.isUmp ? ' UMP' : ''}',
                      ),
                      subtitle: routeSubtitle.isEmpty
                          ? null
                          : Text(routeSubtitle),
                    );
                  },
                ),
                const Divider(height: 1, color: Color(0x14FFFFFF)),
              ],
              if (ref.watch(midiServiceProvider).midiCiDiscoveryAvailable)
                ListTile(
                  dense: true,
                  contentPadding: const EdgeInsets.symmetric(horizontal: 4),
                  title: const Text('Discover MIDI-CI peers'),
                  enabled: connectedDevice != null,
                  onTap: connectedDevice == null
                      ? null
                      : () async {
                          final peers = await ref
                              .read(midiServiceProvider)
                              .discoverMidiCiPeers();
                          if (!context.mounted) return;
                          final message = switch (peers?.length) {
                            null => 'MIDI-CI discovery unavailable',
                            0 => 'No MIDI-CI peers responded',
                            1 => 'One MIDI-CI peer responded',
                            final int count => '$count MIDI-CI peers responded',
                          };
                          ScaffoldMessenger.of(
                            context,
                          ).showSnackBar(SnackBar(content: Text(message)));
                        },
                ),
              ListTile(
                dense: true,
                contentPadding: const EdgeInsets.symmetric(horizontal: 4),
                title: const Text('Generic MIDI Route'),
                trailing: DropdownButton<GenericMidiRoute>(
                  value: bindings?.generic,
                  items: const [
                    DropdownMenuItem(
                      value: GenericMidiRoute.wired,
                      child: Text('Wired'),
                    ),
                    DropdownMenuItem(
                      value: GenericMidiRoute.network,
                      child: Text('Network MIDI 2.0'),
                    ),
                  ],
                  onChanged: bindings == null
                      ? null
                      : (route) {
                          if (route != null) {
                            saveBinding(
                              (notifier) => notifier.setGeneric(route),
                            );
                          }
                        },
                ),
              ),
              ListTile(
                dense: true,
                contentPadding: const EdgeInsets.symmetric(horizontal: 4),
                title: const Text('Surface Route'),
                subtitle:
                    surface == McuSurfaceRoute.wired ||
                        surface == McuSurfaceRoute.network
                    ? effectiveProtocol == SurfaceProtocol.openHostProtocol
                          ? Text(switch (omcStatus) {
                              MixerSessionStatus.waitingForRoute =>
                                'OMC-HP enabled · Waiting for route',
                              MixerSessionStatus.negotiating =>
                                'OMC-HP route open · Negotiating adapter',
                              MixerSessionStatus.waitingForAdapter =>
                                'OMC-HP route open · Waiting for DAW adapter',
                              MixerSessionStatus.synchronizing =>
                                'OMC-HP adapter connected · Synchronizing mixer',
                              MixerSessionStatus.ready => 'OMC-HP host ready',
                              MixerSessionStatus.recovering =>
                                'OMC-HP recovering session',
                              MixerSessionStatus.incompatible =>
                                'OMC-HP incompatible adapter version',
                              _ => 'Connect a compatible OMC-HP MIDI endpoint',
                            })
                          : Text(switch (mcuStatus) {
                              McuSessionStatus.awaitingFeedback =>
                                'MCU port open. Waiting for host feedback.',
                              McuSessionStatus.hostResponding =>
                                'MCU host responding',
                              _ =>
                                'Connect a compatible bidirectional MIDI port',
                            })
                    : autoStatus == null
                    ? null
                    : Text(autoStatus),
                trailing: DropdownButton<McuSurfaceRoute>(
                  value: surface,
                  items: const [
                    DropdownMenuItem(
                      value: McuSurfaceRoute.disabled,
                      child: Text('Disabled'),
                    ),
                    DropdownMenuItem(
                      value: McuSurfaceRoute.wired,
                      child: Text('Wired'),
                    ),
                    DropdownMenuItem(
                      value: McuSurfaceRoute.wiredAuto,
                      child: Text('Wired Auto'),
                    ),
                    DropdownMenuItem(
                      value: McuSurfaceRoute.network,
                      child: Text('Network MIDI 2.0'),
                    ),
                  ],
                  onChanged: bindings == null
                      ? null
                      : (route) {
                          if (route != null) {
                            saveBinding(
                              (notifier) => notifier.setSurface(route),
                            );
                          }
                        },
                ),
              ),
              if (surface == McuSurfaceRoute.wired ||
                  surface == McuSurfaceRoute.network ||
                  surface == McuSurfaceRoute.wiredAuto)
                ListTile(
                  dense: true,
                  contentPadding: const EdgeInsets.symmetric(horizontal: 4),
                  title: const Text('Surface Protocol'),
                  subtitle: Text(
                    surface == McuSurfaceRoute.wiredAuto
                        ? 'Wired Auto preserves Mackie Control detection'
                        : surface == McuSurfaceRoute.network
                        ? 'Protocol preference for Network MIDI 2.0 Surface'
                        : 'Protocol preference for Wired Surface',
                  ),
                  trailing: DropdownButton<SurfaceProtocol>(
                    value: surface == McuSurfaceRoute.wiredAuto
                        ? SurfaceProtocol.mackieControl
                        : surface == McuSurfaceRoute.network
                        ? protocolBindings.network
                        : protocolBindings.wired,
                    items: const [
                      DropdownMenuItem(
                        value: SurfaceProtocol.mackieControl,
                        child: Text('Mackie Control'),
                      ),
                      DropdownMenuItem(
                        value: SurfaceProtocol.openHostProtocol,
                        child: Text('Open Host Protocol'),
                      ),
                    ],
                    onChanged: surface == McuSurfaceRoute.wiredAuto
                        ? null
                        : (protocol) {
                            if (protocol == null) return;
                            saveProtocol((notifier) {
                              return surface == McuSurfaceRoute.network
                                  ? notifier.setNetwork(protocol)
                                  : notifier.setWired(protocol);
                            });
                          },
                  ),
                ),
              if (effectiveProtocol == SurfaceProtocol.openHostProtocol)
                const Padding(
                  padding: EdgeInsets.only(left: 4, right: 4, bottom: 8),
                  child: Text(
                    'OMC-HP negotiates exclusively on the configured Surface route.',
                    style: TextStyle(color: Color(0xFFA6C9F8), fontSize: 12),
                  ),
                ),
            ],
          ),
          if (effectiveProtocol == SurfaceProtocol.openHostProtocol) ...[
            const SizedBox(height: 16),
            _sectionHeader('DAW CONNECTION'),
            const SizedBox(height: 8),
            _sectionCard(children: const [DawConnectionCard()]),
          ],
          if (Platform.isAndroid) ...[
            const SizedBox(height: 16),
            _sectionHeader('NETWORK MIDI 2.0'),
            const SizedBox(height: 8),
            _sectionCard(
              children: const [
                NetworkMidi2ConnectionPanel(),
                NetworkMidi2BackgroundKeepAlive(),
              ],
            ),
          ],
          const SizedBox(height: 16),
          _sectionHeader('USB & PORT OPTIONS'),
          const SizedBox(height: 8),
          _sectionCard(
            children: [
              Builder(
                builder: (ctx) {
                  final usbMode = ref.watch(usbModeProvider);
                  final isPeripheral = usbMode == UsbMode.peripheral;
                  return SwitchListTile(
                    dense: true,
                    contentPadding: const EdgeInsets.symmetric(horizontal: 4),
                    title: Text(
                      isPeripheral ? 'USB PERIPHERAL MODE' : 'USB HOST MODE',
                      style: const TextStyle(
                        fontFamily: 'Inter',
                        color: Colors.white,
                        fontWeight: FontWeight.bold,
                        fontSize: 14,
                      ),
                    ),
                    subtitle: Text(
                      isPeripheral
                          ? 'Acts as a MIDI device for your PC.'
                          : 'Connect external USB MIDI keyboards to this app.',
                      style: TextStyle(
                        fontFamily: 'Inter',
                        color: Theme.of(context).colorScheme.onSurfaceVariant,
                        fontSize: 12,
                      ),
                    ),
                    value: isPeripheral,
                    activeThumbColor: Theme.of(
                      context,
                    ).colorScheme.primaryContainer,
                    onChanged: (_) {
                      final newMode = isPeripheral
                          ? UsbMode.host
                          : UsbMode.peripheral;
                      ref.read(usbModeProvider.notifier).updateMode(newMode);
                    },
                  );
                },
              ),
              const Divider(height: 1, color: Color(0x14FFFFFF)),
              Builder(
                builder: (ctx) {
                  final manualSelection = ref.watch(
                    manualPortSelectionProvider,
                  );
                  return SwitchListTile(
                    dense: true,
                    contentPadding: const EdgeInsets.symmetric(horizontal: 4),
                    title: const Text(
                      'MANUAL PORT SELECTION',
                      style: TextStyle(
                        fontFamily: 'Inter',
                        color: Colors.white,
                        fontWeight: FontWeight.bold,
                        fontSize: 14,
                      ),
                    ),
                    subtitle: Text(
                      manualSelection
                          ? 'Showing internal virtual ports in device list.'
                          : 'Hiding internal virtual ports (auto-routing).',
                      style: TextStyle(
                        fontFamily: 'Inter',
                        color: Theme.of(context).colorScheme.onSurfaceVariant,
                        fontSize: 12,
                      ),
                    ),
                    value: manualSelection,
                    activeThumbColor: Theme.of(
                      context,
                    ).colorScheme.primaryContainer,
                    onChanged: (_) =>
                        ref.read(manualPortSelectionProvider.notifier).toggle(),
                  );
                },
              ),
            ],
          ),

          const SizedBox(height: 12),
          const Divider(color: Colors.white12),
          const SizedBox(height: 12),
          // --- END MOVED CONNECTIONS SETTINGS ---
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              const Text(
                'AVAILABLE DEVICES',
                style: TextStyle(
                  fontFamily: 'Inter',
                  color: Color(0xFFC3C7CA),
                  fontSize: 11,
                  fontWeight: FontWeight.bold,
                  letterSpacing: 2.0,
                ),
              ),
              Tooltip(
                message: 'Refresh Devices',
                child: IconButton(
                  icon: const Icon(Icons.refresh, size: 20),
                  color: const Color(0xFFC3C7CA),
                  onPressed: () {
                    ref.read(connectedMidiDeviceProvider.notifier).disconnect();
                    ref.invalidate(midiDevicesProvider);
                  },
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),

          midiDevicesAsyncValue.when(
            data: (allDevices) {
              final manualSelection = ref.watch(manualPortSelectionProvider);
              final devices = allDevices
                  .where(
                    (d) => manualSelection || d.manufacturer != 'PetersDigital',
                  )
                  .toList();
              if (devices.isEmpty) {
                return ListTile(
                  tileColor: Theme.of(context).colorScheme.surfaceContainerLow,
                  leading: const Icon(Icons.usb, color: Colors.white54),
                  title: const Text(
                    'No MIDI devices found.',
                    style: TextStyle(
                      fontFamily: 'Inter',
                      color: Colors.white70,
                      fontStyle: FontStyle.italic,
                      fontSize: 14,
                    ),
                  ),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(8),
                  ),
                );
              }

              return Column(
                children: devices.map((device) {
                  final isThisDeviceConnected =
                      connectedDevice?.id == device.id;
                  return _DeviceExpansionTile(
                    device: device,
                    isThisDeviceConnected: isThisDeviceConnected,
                    activeInputPort: isThisDeviceConnected
                        ? activeInputPort
                        : null,
                    activeOutputPort: isThisDeviceConnected
                        ? activeOutputPort
                        : null,
                  );
                }).toList(),
              );
            },
            loading: () => Center(
              child: Padding(
                padding: const EdgeInsets.all(32.0),
                child: const CircularProgressIndicator(),
              ),
            ),
            error: (error, stackTrace) => ListTile(
              tileColor: Theme.of(context).colorScheme.surfaceContainerLow,
              leading: const Icon(Icons.error_outline, color: Colors.redAccent),
              title: Text(
                'Error loading devices',
                style: const TextStyle(
                  fontFamily: 'Inter',
                  color: Colors.white70,
                  fontSize: 14,
                ),
              ),
              subtitle: Text(
                error.toString(),
                style: TextStyle(
                  fontFamily: 'Inter',
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                  fontSize: 12,
                ),
              ),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(8),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildStatusBanner(
    BuildContext context,
    MidiStatus status,
    MidiDevice? connectedDevice,
  ) {
    Color borderColor;
    IconData icon;
    Color iconColor;
    String titleText;
    Color titleColor;
    String subText;

    switch (status) {
      case MidiStatus.usbActive:
        borderColor = const Color(0xFF4DD0E1).withValues(alpha: 0.5); // Cyan
        icon = Icons.check_circle_outline;
        iconColor = const Color(0xFF4DD0E1);
        titleText = 'USB PERIPHERAL MODE READY';
        titleColor = const Color(0xFF4DD0E1);
        subText =
            'USB MIDI peripheral is ready. Connect host PC to start MIDI data flow.';
        break;
      case MidiStatus.usbHostAwaitingPort:
        borderColor = const Color(0xFF9575CD).withValues(alpha: 0.5); // Purple
        icon = Icons.usb;
        iconColor = const Color(0xFF9575CD);
        titleText = 'USB HOST CONNECTED';
        titleColor = const Color(0xFF9575CD);
        subText =
            'Host connection confirmed. Select a local MIDI port below to start data flow.';
        break;
      case MidiStatus.usbHostConnected:
        borderColor = const Color(0xFF66BB6A).withValues(alpha: 0.5); // Green
        icon = Icons.usb;
        iconColor = const Color(0xFF66BB6A);
        titleText = 'USB HOST CONNECTED';
        titleColor = const Color(0xFF66BB6A);
        subText = 'Host connection confirmed. MIDI data is flowing.';
        break;
      case MidiStatus.connected:
        borderColor = const Color(0xFF42A5F5).withValues(alpha: 0.5); // Blue
        icon = Icons.check_circle_outline;
        iconColor = const Color(0xFF42A5F5);
        titleText = 'CONNECTED';
        titleColor = const Color(0xFF42A5F5);
        subText = connectedDevice != null
            ? 'Connected to ${connectedDevice.name} (${connectedDevice.manufacturer})'
            : 'Connected to a MIDI device';
        break;
      case MidiStatus.available:
        borderColor = const Color(0xFFFFCA28).withValues(alpha: 0.5); // Amber
        icon = Icons.usb;
        iconColor = const Color(0xFFFFCA28);
        titleText = 'MIDI DEVICES AVAILABLE';
        titleColor = const Color(0xFFFFCA28);
        subText = 'Tap a device below to initialize connection.';
        break;
      case MidiStatus.connectionLost:
        borderColor = const Color(0xFFE57373).withValues(alpha: 0.5); // Red
        icon = Icons.warning_amber_rounded;
        iconColor = const Color(0xFFE57373);
        titleText = 'CONNECTION LOST';
        titleColor = const Color(0xFFE57373);
        subText = 'Device was physically disconnected. Please reconnect.';
        break;
      case MidiStatus.disconnected:
        borderColor = const Color(0xFFBDBDBD).withValues(alpha: 0.5); // Grey
        icon = Icons.usb_off;
        iconColor = const Color(0xFFBDBDBD);
        titleText = 'NO MIDI DEVICES DETECTED';
        titleColor = const Color(0xFFBDBDBD);
        subText = 'Please plug in a USB MIDI device.';
        break;
    }

    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surfaceContainer,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: borderColor),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, color: iconColor, size: 28),
              const SizedBox(width: 12),
              Flexible(
                child: Text(
                  titleText,
                  style: AppText.system(
                    color: titleColor,
                    fontSize: 16,
                    fontWeight: FontWeight.bold,
                    letterSpacing: 1.5,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Text(
            subText,
            style: TextStyle(
              fontFamily: 'Inter',
              color: Theme.of(context).colorScheme.onSurfaceVariant,
              fontSize: 14,
            ),
          ),
        ],
      ),
    );
  }

  Widget _sectionHeader(String title, {Widget? trailing}) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        Text(
          title,
          style: AppText.system(
            color: const Color(0xFFC3C7CA),
            fontSize: 11,
            fontWeight: FontWeight.bold,
            letterSpacing: 2.0,
          ),
        ),
        ?trailing,
      ],
    );
  }

  Widget _sectionCard({required List<Widget> children}) {
    return Material(
      color: const Color(0xFF14181F),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(10),
        side: BorderSide(color: Colors.white.withValues(alpha: 0.08)),
      ),
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: children,
        ),
      ),
    );
  }
}

class _DeviceExpansionTile extends ConsumerStatefulWidget {
  final MidiDevice device;
  final bool isThisDeviceConnected;
  final int? activeInputPort;
  final int? activeOutputPort;

  const _DeviceExpansionTile({
    required this.device,
    required this.isThisDeviceConnected,
    this.activeInputPort,
    this.activeOutputPort,
  });

  @override
  ConsumerState<_DeviceExpansionTile> createState() =>
      _DeviceExpansionTileState();
}

class _DeviceExpansionTileState extends ConsumerState<_DeviceExpansionTile> {
  int? _selectedInputPort;
  int? _selectedOutputPort;

  @override
  void initState() {
    super.initState();
    _initializePorts();
  }

  @override
  void didUpdateWidget(covariant _DeviceExpansionTile oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.isThisDeviceConnected != oldWidget.isThisDeviceConnected ||
        widget.activeInputPort != oldWidget.activeInputPort ||
        widget.activeOutputPort != oldWidget.activeOutputPort) {
      _initializePorts();
    }
  }

  void _initializePorts() {
    if (widget.isThisDeviceConnected) {
      _selectedInputPort = widget.activeInputPort;
      _selectedOutputPort = widget.activeOutputPort;
    } else {
      if (widget.device.inputPorts.isNotEmpty) {
        _selectedInputPort = widget.device.inputPorts.first.number;
      }
      if (widget.device.outputPorts.isNotEmpty) {
        _selectedOutputPort = widget.device.outputPorts.first.number;
      }
    }
  }

  Future<void> _connect(BuildContext context) async {
    if (widget.isThisDeviceConnected) return;

    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('Connecting to ${widget.device.name}...')),
    );

    final success = await ref
        .read(connectedMidiDeviceProvider.notifier)
        .connect(
          widget.device,
          inputPort: _selectedInputPort,
          outputPort: _selectedOutputPort,
        );

    if (context.mounted) {
      ScaffoldMessenger.of(context).hideCurrentSnackBar();
      if (!success) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Failed to connect to ${widget.device.name}'),
            backgroundColor: Colors.red.shade800,
          ),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8.0),
      child: Theme(
        data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
        child: ExpansionTile(
          collapsedBackgroundColor: widget.isThisDeviceConnected
              ? Theme.of(
                  context,
                ).colorScheme.primaryContainer.withValues(alpha: 0.1)
              : Theme.of(context).colorScheme.surfaceContainerLow,
          backgroundColor: widget.isThisDeviceConnected
              ? Theme.of(
                  context,
                ).colorScheme.primaryContainer.withValues(alpha: 0.1)
              : Theme.of(context).colorScheme.surfaceContainerLow,
          leading: Icon(
            Icons.usb,
            color: widget.isThisDeviceConnected
                ? Theme.of(context).colorScheme.primary
                : Colors.white54,
          ),
          title: Text(
            widget.device.name,
            style: AppText.system(
              color: widget.isThisDeviceConnected
                  ? Colors.white
                  : Colors.white70,
              fontWeight: widget.isThisDeviceConnected
                  ? FontWeight.bold
                  : FontWeight.normal,
              fontSize: 14,
            ),
          ),
          subtitle: Text(
            widget.device.manufacturer,
            style: TextStyle(
              fontFamily: 'Inter',
              color: Theme.of(context).colorScheme.onSurfaceVariant,
              fontSize: 12,
            ),
          ),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(8),
            side: BorderSide(
              color: widget.isThisDeviceConnected
                  ? Theme.of(context).colorScheme.primary.withValues(alpha: 0.5)
                  : Colors.transparent,
            ),
          ),
          collapsedShape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(8),
            side: BorderSide(
              color: widget.isThisDeviceConnected
                  ? Theme.of(context).colorScheme.primary.withValues(alpha: 0.5)
                  : Colors.transparent,
            ),
          ),
          children: [
            Container(
              padding: const EdgeInsets.all(16.0),
              color: Theme.of(context).colorScheme.surface,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      const Expanded(
                        flex: 1,
                        child: Text(
                          'Input Port:',
                          style: TextStyle(fontSize: 14, color: Colors.white70),
                        ),
                      ),
                      Expanded(
                        flex: 2,
                        child: widget.device.inputPorts.isEmpty
                            ? const Text(
                                'None available',
                                style: TextStyle(color: Colors.white38),
                              )
                            : DropdownButton<int>(
                                isExpanded: true,
                                value: _selectedInputPort,
                                dropdownColor: Theme.of(
                                  context,
                                ).colorScheme.surfaceContainerHigh,
                                items: widget.device.inputPorts.map((port) {
                                  final isActive =
                                      widget.isThisDeviceConnected &&
                                      widget.activeInputPort == port.number;
                                  return DropdownMenuItem<int>(
                                    value: port.number,
                                    child: Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 12.0,
                                        vertical: 8.0,
                                      ),
                                      decoration: isActive
                                          ? BoxDecoration(
                                              color: Theme.of(context)
                                                  .colorScheme
                                                  .primaryContainer
                                                  .withValues(alpha: 0.2),
                                              borderRadius:
                                                  BorderRadius.circular(4),
                                              border: Border.all(
                                                color: Theme.of(context)
                                                    .colorScheme
                                                    .primary
                                                    .withValues(alpha: 0.5),
                                              ),
                                            )
                                          : null,
                                      child: Row(
                                        children: [
                                          Expanded(
                                            child: Text(
                                              '${port.name} (Port ${port.number})',
                                              overflow: TextOverflow.ellipsis,
                                              style: TextStyle(
                                                color: isActive
                                                    ? Theme.of(
                                                        context,
                                                      ).colorScheme.primary
                                                    : Colors.white,
                                                fontWeight: isActive
                                                    ? FontWeight.bold
                                                    : FontWeight.normal,
                                              ),
                                            ),
                                          ),
                                          if (isActive)
                                            Icon(
                                              Icons.check_circle,
                                              color: Theme.of(
                                                context,
                                              ).colorScheme.primary,
                                              size: 16,
                                            ),
                                        ],
                                      ),
                                    ),
                                  );
                                }).toList(),
                                onChanged: widget.isThisDeviceConnected
                                    ? null
                                    : (value) {
                                        setState(() {
                                          _selectedInputPort = value;
                                        });
                                      },
                              ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 16),
                  Row(
                    children: [
                      const Expanded(
                        flex: 1,
                        child: Text(
                          'Output Port:',
                          style: TextStyle(fontSize: 14, color: Colors.white70),
                        ),
                      ),
                      Expanded(
                        flex: 2,
                        child: widget.device.outputPorts.isEmpty
                            ? const Text(
                                'None available',
                                style: TextStyle(color: Colors.white38),
                              )
                            : DropdownButton<int>(
                                isExpanded: true,
                                value: _selectedOutputPort,
                                dropdownColor: Theme.of(
                                  context,
                                ).colorScheme.surfaceContainerHigh,
                                items: widget.device.outputPorts.map((port) {
                                  final isActive =
                                      widget.isThisDeviceConnected &&
                                      widget.activeOutputPort == port.number;
                                  return DropdownMenuItem<int>(
                                    value: port.number,
                                    child: Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 12.0,
                                        vertical: 8.0,
                                      ),
                                      decoration: isActive
                                          ? BoxDecoration(
                                              color: Theme.of(context)
                                                  .colorScheme
                                                  .primaryContainer
                                                  .withValues(alpha: 0.2),
                                              borderRadius:
                                                  BorderRadius.circular(4),
                                              border: Border.all(
                                                color: Theme.of(context)
                                                    .colorScheme
                                                    .primary
                                                    .withValues(alpha: 0.5),
                                              ),
                                            )
                                          : null,
                                      child: Row(
                                        children: [
                                          Expanded(
                                            child: Text(
                                              '${port.name} (Port ${port.number})',
                                              overflow: TextOverflow.ellipsis,
                                              style: TextStyle(
                                                color: isActive
                                                    ? Theme.of(
                                                        context,
                                                      ).colorScheme.primary
                                                    : Colors.white,
                                                fontWeight: isActive
                                                    ? FontWeight.bold
                                                    : FontWeight.normal,
                                              ),
                                            ),
                                          ),
                                          if (isActive)
                                            Icon(
                                              Icons.check_circle,
                                              color: Theme.of(
                                                context,
                                              ).colorScheme.primary,
                                              size: 16,
                                            ),
                                        ],
                                      ),
                                    ),
                                  );
                                }).toList(),
                                onChanged: widget.isThisDeviceConnected
                                    ? null
                                    : (value) {
                                        setState(() {
                                          _selectedOutputPort = value;
                                        });
                                      },
                              ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 24),
                  SizedBox(
                    width: double.infinity,
                    child: FilledButton(
                      onPressed: widget.isThisDeviceConnected
                          ? null
                          : () => _connect(context),
                      child: Text(
                        widget.isThisDeviceConnected ? 'Connected' : 'Connect',
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
