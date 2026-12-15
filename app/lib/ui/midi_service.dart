// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial
import 'dart:async';
import 'dart:collection';
import 'dart:io' show Platform;
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import '../core/lifecycle/app_lifecycle_manager.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'dart:isolate';

import '../core/models/control_state.dart';
import '../core/models/action_payload.dart';
import '../core/models/midi_event.dart';
import '../core/models/midi_route_bindings.dart';
import '../core/models/sysex7_frame.dart';
import '../core/models/ump_stream_frame.dart';
import '../core/protocol/midi_ci/midi_ci_codec.dart';
import '../core/protocol/midi_ci/midi_ci_discovery_session.dart';
import '../core/protocol/ump/ump_endpoint_session.dart';
import '../core/protocol/surface_detector.dart';
import '../core/protocol/mcu/mcu_codec.dart';
import '../core/protocol/mcu/mcu_lcd_state.dart';
import '../core/protocol/mcu/mcu_meter_state.dart';
import '../core/protocol/mcu/mcu_surface_controller.dart';
import '../core/protocol/mcu/mcu_timecode_state.dart';
import '../core/protocol/mcu/mcu_protocol_node.dart';
import '../core/protocol/mixer/mcu_mixer_adapter.dart';
import '../core/protocol/mixer/mixer_state.dart';
import '../core/protocol/mixer/omc_host_mixer_adapter.dart';
import '../core/protocol/mixer/surface_action_dispatcher.dart';
import '../core/protocol/omc_host/omc_host_cc_transport.dart';
import '../core/protocol/omc_host/omc_host_coordinator.dart';
import '../core/protocol/omc_host/omc_host_message.dart';
import '../core/protocol/omc_host/omc_host_protocol_node.dart';
import '../core/protocol/omc_host/omc_host_session.dart';
import '../core/protocol/omc_host/omc_host_snapshot.dart';
import '../core/protocol/omc_host/omc_host_tx_scheduler.dart';
import '../core/router/midi_router.dart';
import '../core/router/nodes/native_transport_sink_node.dart';
import '../core/router/nodes/sink_node.dart';
import '../core/router/nodes/split_node.dart';
import '../core/router/nodes/ui_state_sink_node.dart';
import '../core/transport/midi_port_backend.dart';
import '../core/transport/network_midi2/network_midi2_port.dart';
import '../core/transport/network_midi2/network_midi2_route.dart';
import '../core/transport/network_midi2/network_midi2_session.dart';
import 'midi_settings_state.dart'
    show manualPortSelectionProvider, usbModeProvider, UsbMode;

part 'midi_service_ingress.dart';

typedef MidiRouteStatus = ({
  String transport,
  bool isUmp,
  UmpMidiProtocol protocol,
  UmpMidiProtocol? peerProtocol,
  UmpDiscoveryStatus? discovery,
  String? endpointName,
  int? functionBlockCount,
});

class MidiPort {
  final int number;
  final String name;

  MidiPort({required this.number, required this.name});

  factory MidiPort.fromMap(Map<dynamic, dynamic> map) {
    return MidiPort(
      number: map['number'] as int? ?? 0,
      name: map['name'] as String? ?? 'Unknown Port',
    );
  }
}

class UsbConnectionStateNotifier extends Notifier<String> {
  @override
  String build() {
    final service = ref.watch(midiServiceProvider);

    final sub = service.systemEventsStream.listen((event) {
      if (event['type'] == 'usb_state') {
        state = event['state'] as String? ?? 'INIT';
      }
    });

    ref.onDispose(() {
      sub.cancel();
    });

    return 'INIT';
  }
}

final usbConnectionStateProvider =
    NotifierProvider<UsbConnectionStateNotifier, String>(
      UsbConnectionStateNotifier.new,
    );

class UsbHostConnectedStateNotifier extends Notifier<bool> {
  @override
  bool build() {
    final service = ref.watch(midiServiceProvider);
    var lastUsbState = 'INIT';

    final systemSub = service.systemEventsStream.listen((event) {
      if (event['type'] != 'usb_state') return;

      final usbState = event['state'] as String? ?? 'INIT';
      if (usbState == lastUsbState) return;
      lastUsbState = usbState;

      // Reset host-connected evidence when USB session changes.
      if (usbState == 'AVAILABLE' ||
          usbState == 'HOST_CONNECTED' ||
          usbState == 'DISCONNECTED' ||
          usbState == 'INIT') {
        state = false;
      }
    });

    ref.onDispose(() {
      systemSub.cancel();
    });

    return false;
  }

  void setConnected() {
    if (!state) {
      state = true;
    }
  }
}

final usbHostConnectedStateProvider =
    NotifierProvider<UsbHostConnectedStateNotifier, bool>(
      UsbHostConnectedStateNotifier.new,
    );

class MidiDevice {
  final String id;
  final String name;
  final String manufacturer;
  final List<MidiPort> inputPorts;
  final List<MidiPort> outputPorts;

  MidiDevice({
    required this.id,
    required this.name,
    required this.manufacturer,
    this.inputPorts = const [],
    this.outputPorts = const [],
  });

  factory MidiDevice.fromMap(Map<dynamic, dynamic> map) {
    final rawInPorts = map['inputPorts'] as List<dynamic>? ?? [];
    final rawOutPorts = map['outputPorts'] as List<dynamic>? ?? [];

    return MidiDevice(
      id: map['id'] as String? ?? 'unknown',
      name: map['name'] as String? ?? 'Unknown MIDI Device',
      manufacturer: map['manufacturer'] as String? ?? 'Unknown Manufacturer',
      inputPorts: rawInPorts.map((p) => MidiPort.fromMap(p as Map)).toList(),
      outputPorts: rawOutPorts.map((p) => MidiPort.fromMap(p as Map)).toList(),
    );
  }
}

/// Helper to identify if a device is the native Android USB peripheral port.
/// Broadened to handle manufacturer-specific naming (Samsung, etc.) and localization.
bool isPeripheralPort(MidiDevice device) {
  final name = device.name.toLowerCase();
  final manufacturer = device.manufacturer.toLowerCase();

  // Explicitly exclude internal virtual ports created by this app.
  if (manufacturer.contains('petersdigital') || name.contains('virtual')) {
    return false;
  }

  // Peripheral ports often contain these strings depending on OEM/Manufacturer.
  // Google (Pixel), Samsung (Galaxy), Android (Generic), etc.
  return name.contains('peripheral') ||
      name.contains('android usb') ||
      name.contains('usb client') ||
      manufacturer.contains('android') ||
      manufacturer.contains('google') ||
      manufacturer.contains('samsung') ||
      (name.contains('usb') && name.contains('midi'));
}

class _HeldMcuGesture {
  _HeldMcuGesture(this.owner);

  final Object owner;
  int? position;
}

enum McuSessionStatus { disconnected, awaitingFeedback, hostResponding }

final class _GenericRouteSink extends SinkNode {
  _GenericRouteSink(this.destination);

  final MidiPortBackend Function() destination;

  @override
  void execute(List<MidiEvent> events) => destination().execute(events);

  @override
  void executeSingle(MidiEvent event) => destination().executeSingle(event);
}

class MidiService {
  static const MethodChannel _channel = MethodChannel(
    'com.petersdigital.openmidicontrol/midi',
  );
  static const EventChannel _eventsChannel = EventChannel(
    'com.petersdigital.openmidicontrol/midi_events',
  );
  static const EventChannel _systemEventsChannel = EventChannel(
    'com.petersdigital.openmidicontrol/system_events',
  );

  SendPort? _workerSendPort;
  UiStateSinkNode? _incomingFallbackSink;
  final List<Object> _queuedEvents = [];
  static const int _maxQueuedBatches = 32;
  late final ReceivePort _workerReceivePort;
  StreamSubscription<dynamic>? _workerReceivePortSubscription;
  Isolate? _workerIsolate;

  final MidiRouter outgoingRouter = MidiRouter();
  final NativeTransportSinkNode _wiredSink;
  late final _networkRoute = NetworkMidi2Route(
    onVoice: _onNetworkVoice,
    onSysEx: _onMcuSysEx,
    onStream: _umpStreamController.add,
    onStatus: _onNetworkStatus,
  );
  final _networkMidiEvents = StreamController<List<MidiEvent>>.broadcast();
  var _bindings = defaultMidiRouteBindings;
  var _surfaceProtocols = defaultSurfaceProtocolBindings;
  var _wiredEpoch = Object();
  bool _networkSurface = false;
  int _genericInputEpoch = 0;
  String? _genericNetworkSource;

  MidiRouteBindings get routeBindings => _bindings;
  SurfaceProtocolBindings get surfaceProtocols => _surfaceProtocols;
  SurfaceProtocol? get effectiveSurfaceProtocol =>
      resolveSurfaceProtocol(_bindings, _surfaceProtocols);
  Object? get mcuRouteToken => _mcuProtocol;
  Object? get surfaceRouteToken => _mcuProtocol ?? _omcProtocol;
  Stream<NetworkMidi2PortStatus?> watchNetworkMidiRoute() =>
      _networkRoute.watchStatus();
  Stream<String> get networkMidiErrors => _networkRoute.errors;
  Future<int?> openNetworkMidi(
    NetworkMidi2PortConfig config, {
    String? expectedProductInstanceId,
  }) {
    if (_networkSurface) stopMcuSession();
    return _networkRoute.open(
      config,
      expectedProductInstanceId: expectedProductInstanceId,
    );
  }

  Future<void> closeNetworkMidi() {
    if (_networkSurface) stopMcuSession();
    return _networkRoute.close();
  }

  void decideNetworkMidiInvitation(bool approve) =>
      _networkRoute.decide(approve);
  void probeNetworkMidi() => _networkRoute.probe();
  Future<NetworkMidi2Stats?> readNetworkStats() => _networkRoute.readStats();
  void suspendNetworkMidi() => _networkRoute.suspend();

  Future<void> setRouteBindings(MidiRouteBindings bindings) async {
    if (_isDisposed || _bindings == bindings) return;
    final previous = _bindings;
    _bindings = bindings;
    if (previous.generic != bindings.generic) {
      _genericNetworkSource =
          bindings.generic == GenericMidiRoute.network &&
              _networkRoute.connected
          ? _networkRoute.sourceId
          : null;
      _invalidateGenericInput();
    }
    if (previous.surface == bindings.surface) return;
    await _reconfigureSurfaceRoute();
  }

  Future<void> setSurfaceProtocolBindings(
    SurfaceProtocolBindings protocols,
  ) async {
    if (_isDisposed || _surfaceProtocols == protocols) return;
    final previousProtocol = effectiveSurfaceProtocol;
    _surfaceProtocols = protocols;
    final nextProtocol = effectiveSurfaceProtocol;
    if (previousProtocol == nextProtocol) {
      _emitSharedMixerState();
      return;
    }
    await _reconfigureSurfaceRoute();
  }

  Future<void> _reconfigureSurfaceRoute() async {
    final protocol = effectiveSurfaceProtocol;
    stopMcuSession();
    if (_omcProtocol != null || protocol != SurfaceProtocol.openHostProtocol) {
      stopOmcSession(
        disableCoordinator: protocol != SurfaceProtocol.openHostProtocol,
        emitGoodbye: protocol != SurfaceProtocol.openHostProtocol,
      );
    }
    dropAutoRoute();
    _mcuModeRequested =
        _bindings.surface == McuSurfaceRoute.wired &&
        protocol == SurfaceProtocol.mackieControl;
    _omcModeRequested =
        _bindings.surface == McuSurfaceRoute.wired &&
        protocol == SurfaceProtocol.openHostProtocol;
    _autoModeRequested = _bindings.surface == McuSurfaceRoute.wiredAuto;
    switch (_bindings.surface) {
      case McuSurfaceRoute.disabled:
        break;
      case McuSurfaceRoute.wired:
        if (protocol == SurfaceProtocol.openHostProtocol) {
          _omcCoordinator.enableWaitingForRoute(
            nowMs: _stopwatch.elapsedMilliseconds,
          );
          _startOmcPollTimer();
          await startOmcSession();
        } else {
          await startMcuSession();
        }
      case McuSurfaceRoute.wiredAuto:
        await _startAutoRoute();
      case McuSurfaceRoute.network:
        if (protocol == SurfaceProtocol.openHostProtocol) {
          _omcCoordinator.enableWaitingForRoute(
            nowMs: _stopwatch.elapsedMilliseconds,
          );
          _startOmcPollTimer();
          _onNetworkStatus(_networkRoute.status);
        } else {
          _onNetworkStatus(_networkRoute.status);
        }
    }
    _emitSharedMixerState();
  }

  MidiPortBackend get _genericSink =>
      _bindings.generic == GenericMidiRoute.wired ? _wiredSink : _networkRoute;

  void _onNetworkStatus(NetworkMidi2PortStatus? status) {
    if (_isDisposed) return;
    if (_bindings.generic == GenericMidiRoute.network) {
      final source = _networkRoute.connected ? _networkRoute.sourceId : null;
      if (_genericNetworkSource != source) {
        _genericNetworkSource = source;
        _invalidateGenericInput();
      }
    }
    if (_bindings.surface != McuSurfaceRoute.network) {
      return;
    }
    if (effectiveSurfaceProtocol == SurfaceProtocol.openHostProtocol) {
      if (_networkOmcSurface &&
          (!_networkRoute.connected ||
              _omcProtocol?.sourceId != _networkRoute.sourceId)) {
        stopOmcSession(disableCoordinator: false, emitGoodbye: false);
      }
      if (_networkRoute.connected && _omcProtocol == null) {
        _networkOmcGeneration++;
        _bindOmcEndpoint(
          _networkRoute.sourceId,
          _networkRoute.group,
          _networkRoute,
          routeGeneration: _networkOmcGeneration,
          network: true,
        );
      }
      return;
    }
    if (effectiveSurfaceProtocol != SurfaceProtocol.mackieControl) {
      return;
    }
    if (_networkSurface &&
        (!_networkRoute.connected ||
            _mcuProtocol?.sourceId != _networkRoute.sourceId)) {
      stopMcuSession(releaseGestures: false);
    }
    if (_networkRoute.connected && !_networkSurface) {
      _bindMcuEndpoint(
        _networkRoute.sourceId,
        _networkRoute.group,
        _networkRoute,
        network: true,
      );
    }
  }

  final _mcuIngress = MidiRouter();
  final _mcuFeedback =
      StreamController<(McuProtocolNode, McuFeedback)>.broadcast();
  final _mcuRouteChanges = StreamController<bool>.broadcast();
  final _mcuStatusChanges = StreamController<McuSessionStatus>.broadcast();
  McuSessionStatus _mcuStatus = McuSessionStatus.disconnected;
  final _mcuSurface = McuSurfaceController();
  final _mcuMixer = McuMixerAdapter();
  final _omcMixer = OmcHostMixerAdapter();
  late final OmcHostCoordinator _omcCoordinator = OmcHostCoordinator(
    session: OmcHostSession(baseRetryMs: 750),
    adapter: _omcMixer,

    incompleteSnapshotTimeoutMs: 8000,
    recoveringProbeTimeoutMs: 1000,
    extendSnapshotTimeoutOnProgress: true,
  );
  final _sharedMixerChanges = StreamController<MixerState>.broadcast();
  int _lastPanPageResetMs = -10000;
  final _heldMcuGestures = <McuActionPayload, _HeldMcuGesture>{};
  final _heldOmcGestures =
      <
        McuActionPayload,
        // Buttons are held without a lease; only continuous targets own one.
        (Object owner, SurfaceGestureLease? lease, int value14)
      >{};
  McuProtocolNode? _mcuProtocol;
  OmcHostProtocolNode? _omcProtocol;
  int _mcuSessionRequest = 0;
  int _omcSessionRequest = 0;
  int _networkOmcGeneration = 0;
  bool _mcuModeRequested = false;
  bool _omcModeRequested = false;
  bool _networkOmcSurface = false;
  bool _lastOmcLive = false;
  Timer? _omcPollTimer;
  late final OmcHostFrameTxGate _omcFrameGate = OmcHostFrameTxGate(
    send: _sendOmcEvents,
    onLaneDrained: (channel) => _omcCoordinator.markLaneSent(
      channel,
      nowMs: _stopwatch.elapsedMilliseconds,
    ),
  );
  late final OmcHostEdgeSpacer _omcEdgeSpacer = OmcHostEdgeSpacer(
    send: (event) => _sendOmcEvents([event]),
  );
  bool _autoModeRequested = false;
  int _autoRouteRequest = 0;
  SurfaceDetector? _surfaceDetector;
  DetectedSurface _appliedSurface = DetectedSurface.generic;

  OmcHostCoordinator get omcCoordinator => _omcCoordinator;

  Stream<McuFeedback> get mcuFeedback => _mcuFeedback.stream
      .where((event) => identical(event.$1, _mcuProtocol))
      .map((event) => event.$2);

  MixerState get sharedMixerState =>
      effectiveSurfaceProtocol == SurfaceProtocol.openHostProtocol
      ? _omcMixer.state
      : _mcuMixer.state;

  Stream<MixerState> get sharedMixerChanges => Stream.multi((listener) {
    final subscription = _sharedMixerChanges.stream.listen(
      listener.addSync,
      onDone: listener.closeSync,
    );
    listener.onCancel = subscription.cancel;
    listener.addSync(sharedMixerState);
  });

  void _emitSharedMixerState() {
    if (_sharedMixerChanges.isClosed) return;
    _sharedMixerChanges.add(sharedMixerState);
  }

  void applyOmcSnapshot(OmcHostCommittedSnapshot snapshot) {
    _omcMixer.applySnapshot(snapshot, nowMs: _stopwatch.elapsedMilliseconds);
    if (effectiveSurfaceProtocol == SurfaceProtocol.openHostProtocol) {
      _emitSharedMixerState();
    }
  }

  void applyOmcRouterFeedback(OmcHostRouterFeedback feedback) {
    _omcMixer.applyRouterFeedback(
      feedback,
      nowMs: _stopwatch.elapsedMilliseconds,
    );
    if (effectiveSurfaceProtocol == SurfaceProtocol.openHostProtocol) {
      _emitSharedMixerState();
    }
  }

  void applyOmcSessionEvent(
    OmcHostSessionEvent event, {
    OmcHostSessionLifecycle? lifecycle,
    int? routeGeneration,
  }) {
    _omcMixer.applySessionEvent(
      event,
      lifecycle: lifecycle,
      routeGeneration: routeGeneration,
      nowMs: _stopwatch.elapsedMilliseconds,
    );
    if (effectiveSurfaceProtocol == SurfaceProtocol.openHostProtocol) {
      _emitSharedMixerState();
    }
  }

  void _emitMcuFeedback(McuFeedback feedback) {
    if (_mcuProtocol case final protocol?) {
      _mcuFeedback.add((protocol, feedback));
      _mcuMixer.applyFeedback(feedback, nowMs: _stopwatch.elapsedMilliseconds);
      if (effectiveSurfaceProtocol != SurfaceProtocol.openHostProtocol) {
        _emitSharedMixerState();
      }
    }
  }

  bool get hasMcuRoute =>
      _mcuProtocol != null ||
      (_omcProtocol != null && _omcCoordinator.isSurfaceLive);
  bool get hasHeldMcuGesture =>
      _heldMcuGestures.isNotEmpty || _heldOmcGestures.isNotEmpty;
  bool get hasHeldMcuFader =>
      _heldMcuGestures.keys.any((p) => p.target == McuTarget.fader) ||
      _heldOmcGestures.keys.any((p) => p.target == McuTarget.fader);
  McuSessionStatus get mcuSessionStatus => _mcuStatus;
  Stream<McuSessionStatus> get mcuSessionStatusChanges =>
      Stream.multi((listener) {
        final subscription = _mcuStatusChanges.stream.listen(
          listener.addSync,
          onDone: listener.closeSync,
        );
        listener.onCancel = subscription.cancel;
        listener.addSync(_mcuStatus);
      });

  void _setMcuStatus(McuSessionStatus status) {
    if (_mcuStatus == status) return;
    _mcuStatus = status;
    _mcuStatusChanges.add(status);
    final mapped = switch (status) {
      McuSessionStatus.disconnected => MixerSessionStatus.waitingForRoute,
      McuSessionStatus.awaitingFeedback => MixerSessionStatus.waitingForAdapter,
      McuSessionStatus.hostResponding => MixerSessionStatus.ready,
    };
    _mcuMixer.updateSessionStatus(
      mapped,
      nowMs: _stopwatch.elapsedMilliseconds,
    );
    if (effectiveSurfaceProtocol != SurfaceProtocol.openHostProtocol) {
      _emitSharedMixerState();
    }
  }

  Stream<bool> get mcuRouteChanges => Stream.multi((listener) {
    final subscription = _mcuRouteChanges.stream.listen(
      listener.addSync,
      onDone: listener.closeSync,
    );
    listener.onCancel = subscription.cancel;
    listener.addSync(hasMcuRoute);
  });
  int? mcuFaderValue(int strip) => _mcuSurface.faderValue(strip);
  McuLampState? mcuLampState(int note) => _mcuSurface.lampState(note);
  int? mcuTimeDigit(int digit) => _mcuSurface.timeDigit(digit);
  McuVPotRingFeedback? mcuVPotRing(int strip) => _mcuSurface.vPotRing(strip);
  McuLcdStrip? mcuLcdStrip(int strip) => _mcuSurface.lcdStrip(strip);
  McuMeterState? mcuMeterState(int strip) => _mcuSurface.meterState(strip);
  McuTimecodeState? get mcuTimecode => _mcuSurface.timecode;
  int get mcuBankGeneration => _mcuSurface.bankGeneration;
  int get currentStopwatchMs => _stopwatch.elapsedMilliseconds;

  late final StreamController<Map<String, dynamic>> _uiStateController;
  Stream<Map<String, dynamic>> get uiStateUpdates => _uiStateController.stream;

  late final Stream<List<MidiEvent>> midiEventsStream;
  final _sysEx7Controller = StreamController<SysEx7Frame>.broadcast();
  Stream<SysEx7Frame> get sysEx7Frames => _sysEx7Controller.stream;
  final _umpStreamController = StreamController<UmpStreamFrame>.broadcast();
  Stream<UmpStreamFrame> get umpStreamFrames => _umpStreamController.stream;
  final _midiRouteChanges = StreamController<MidiRouteStatus?>.broadcast();
  MidiRouteStatus? _midiRouteStatus;
  Stream<MidiRouteStatus?> watchMidiRoute() => Stream.multi((controller) {
    final subscription = _midiRouteChanges.stream.listen(
      controller.addSync,
      onDone: controller.closeSync,
    );
    controller.onCancel = subscription.cancel;
    controller.addSync(_midiRouteStatus);
  });

  UmpEndpointSession? _umpEndpoint;
  Timer? _umpDiscoveryTimer;
  int _midiRouteRequest = 0;
  final _midiCiIdentity = midiCiBuildIdentity();
  MidiCiDiscoverySession? _midiCiSession;
  int _midiCiRouteRequest = 0;
  bool _midiCiScanning = false;
  bool get midiCiDiscoveryAvailable => _midiCiIdentity != null;

  late final StreamController<bool> _hostConnectionController;
  Stream<bool> get hostConnectionStream => _hostConnectionController.stream;

  bool _hostLinkConfirmed = false;

  final Map<String, dynamic> _cachedState = {};

  final bool useBackgroundWorker;
  bool _isDisposed = false;
  bool _isPaused = false;
  Timer? _initTimer;

  MidiService({this.useBackgroundWorker = true})
    : _wiredSink = NativeTransportSinkNode(
        channel: _channel,
        useBackgroundWorker: useBackgroundWorker,
      ) {
    _uiStateController = StreamController<Map<String, dynamic>>.broadcast(
      onListen: () {
        if (_cachedState.isNotEmpty) {
          _uiStateController.add(Map.unmodifiable(_cachedState));
        }
      },
    );
    _hostConnectionController = StreamController<bool>.broadcast();
    _workerReceivePort = ReceivePort();

    _setupRouters();
    _initStreams();

    if (Platform.environment.containsKey('FLUTTER_TEST')) {
      // Run synchronously in tests to avoid pending timers
      if (useBackgroundWorker) {
        _initWorker();
      }
      _channel.invokeMethod('resetMidiTransport').catchError((e) {
        debugPrint('Failed to reset MIDI transport: $e');
      });
    } else {
      // Stagger heavy initialization to avoid CPU spike on app startup
      _initTimer = Timer(const Duration(milliseconds: 600), () {
        if (_isDisposed) return;
        if (useBackgroundWorker) {
          _initWorker();
        }
        _channel.invokeMethod('resetMidiTransport').catchError((e) {
          debugPrint('Failed to reset MIDI transport: $e');
        });
      });
    }
  }
  Map<String, dynamic> get currentState => Map.unmodifiable(_cachedState);

  final Stopwatch _stopwatch = Stopwatch()..start();

  StreamSubscription<_LazyMidiEventList>? _rawStreamSubscription;

  Future<void> setMcuMode(bool enabled) async {
    _mcuModeRequested = enabled;
    if (enabled) {
      await startMcuSession();
    } else {
      stopMcuSession();
    }
  }

  Future<void> setAutoMode(bool enabled) async {
    if (_isDisposed || _autoModeRequested == enabled) return;
    _autoModeRequested = enabled;
    if (enabled) {
      await _startAutoRoute();
    } else {
      dropAutoRoute();
      stopMcuSession();
    }
  }

  Future<void> _startAutoRoute() async {
    dropAutoRoute();
    final request = _autoRouteRequest;
    try {
      final route = await _channel.invokeMapMethod<String, Object?>(
        'getSurfaceDetectionRoute',
      );
      if (_isDisposed || !_autoModeRequested || request != _autoRouteRequest) {
        return;
      }
      final generation = route?['generation'];
      if (generation is int && generation > 0) {
        _surfaceDetector = SurfaceDetector(
          generation,
          supportsMcu: route?['supportsMcu'] == true,
        );
      }
    } on PlatformException {
      return;
    } on MissingPluginException {
      return;
    }
  }

  void dropAutoRoute() {
    _autoRouteRequest++;
    _surfaceDetector = null;
    _appliedSurface = DetectedSurface.generic;
  }

  void _applyDetectedSurface(SurfaceDetector detector) {
    final next = detector.surface;
    final previous = _appliedSurface;
    if (next == previous) return;
    _appliedSurface = next;
    if (previous == DetectedSurface.mcu) {
      stopMcuSession();
    }
    switch (next) {
      case DetectedSurface.generic:
        break;
      case DetectedSurface.mcu:
        _bindMcuSession(detector.generation, 0);
        _setMcuStatus(McuSessionStatus.hostResponding);
    }
  }

  Future<bool> startMcuSession({int group = 0}) async {
    RangeError.checkValueInInterval(group, 0, 15, 'group');
    if (_isDisposed || _bindings.surface == McuSurfaceRoute.network) {
      return false;
    }
    stopMcuSession();
    final request = _mcuSessionRequest;
    final int? generation;
    try {
      generation = await _channel.invokeMethod<int>('getMcuRouteGeneration', {
        'group': group,
      });
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
    if (_isDisposed ||
        request != _mcuSessionRequest ||
        generation == null ||
        generation <= 0) {
      return false;
    }
    _bindMcuSession(generation, group);
    return true;
  }

  void _bindMcuSession(int generation, int group) {
    _bindMcuEndpoint(
      'android:$generation',
      group,
      NativeTransportSinkNode(
        channel: _channel,
        mcuGeneration: generation,
        // Keep releases ordered before a native port disconnect or rebind.
        useBackgroundWorker: false,
      ),
    );
  }

  void _bindMcuEndpoint(
    String sourceId,
    int group,
    SinkNode sink, {
    bool network = false,
  }) {
    final protocol = McuProtocolNode(
      sourceId: sourceId,
      group: group,
      onGenericEvents: (events) {
        if (network == (_bindings.generic == GenericMidiRoute.network)) {
          if (network) {
            _dispatchNetworkGenericIncoming(events);
          } else {
            _dispatchGenericIncoming(events);
          }
        }
      },
      onFeedback: (feedback) {
        _setMcuStatus(McuSessionStatus.hostResponding);
        for (final event in _mcuSurface.handleVoiceFeedback(
          feedback,
          _stopwatch.elapsedMilliseconds,
        )) {
          _emitMcuFeedback(event);
        }
      },
    );
    _mcuIngress.addNode('protocol', protocol);
    outgoingRouter.addNode('surfaceSink', sink);
    _networkSurface = network;
    _mcuProtocol = protocol;
    _setMcuStatus(McuSessionStatus.awaitingFeedback);
    _mcuRouteChanges.add(true);
  }

  Future<bool> startOmcSession({int group = 0}) async {
    RangeError.checkValueInInterval(group, 0, 15, 'group');
    if (_isDisposed || _bindings.surface == McuSurfaceRoute.network) {
      return false;
    }
    stopOmcSession(disableCoordinator: false, emitGoodbye: false);
    final request = _omcSessionRequest;
    final int? generation;
    try {
      generation = await _channel.invokeMethod<int>('getMcuRouteGeneration', {
        'group': group,
      });
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
    if (_isDisposed ||
        request != _omcSessionRequest ||
        generation == null ||
        generation <= 0) {
      return false;
    }
    _bindOmcEndpoint(
      'android:$generation',
      group,
      NativeTransportSinkNode(
        channel: _channel,
        mcuGeneration: generation,
        useBackgroundWorker: false,
      ),
      routeGeneration: generation,
      network: false,
    );
    return true;
  }

  void _bindOmcEndpoint(
    String sourceId,
    int group,
    SinkNode sink, {
    required int routeGeneration,
    bool network = false,
  }) {
    final protocol = OmcHostProtocolNode(
      sourceId: sourceId,
      group: group,
      onLaneEvent: (event) {
        if (event case OmcHostLaneFrameAcked(:final channel, :final marker)) {
          _omcFrameGate.acknowledge(channel, marker);
        } else if (event case OmcHostLaneFrameNacked(
          :final channel,
          :final marker,
        ) when !_omcFrameGate.reject(channel, marker)) {
          return;
        }
        _omcCoordinator.handleLaneEvent(
          event,
          nowMs: _stopwatch.elapsedMilliseconds,
        );
        _flushOmcOutputs();
      },
      onFeedback: (feedback) {
        _omcCoordinator.handleRouterFeedback(
          feedback,
          nowMs: _stopwatch.elapsedMilliseconds,
        );
        _flushOmcOutputs();
      },
      onGenericEvents: (events) {
        if (network == (_bindings.generic == GenericMidiRoute.network)) {
          if (network) {
            _dispatchNetworkGenericIncoming(events);
          } else {
            _dispatchGenericIncoming(events);
          }
        }
      },
    );
    _mcuIngress.addNode('omcProtocol', protocol);
    outgoingRouter.addNode('surfaceSink', sink);
    _networkOmcSurface = network;
    _omcProtocol = protocol;
    _omcCoordinator.onRouteEstablished(
      sourceId: sourceId,
      routeGeneration: routeGeneration,
      group: group,
      nowMs: _stopwatch.elapsedMilliseconds,
    );
    _startOmcPollTimer();
    _flushOmcOutputs();
  }

  void _startOmcPollTimer() {
    if (_isDisposed || _omcPollTimer != null) return;
    _omcPollTimer = Timer.periodic(const Duration(milliseconds: 100), (_) {
      if (_isDisposed || _omcProtocol == null) return;
      if (_omcFrameGate.hasPending) return;
      _omcCoordinator.poll(_stopwatch.elapsedMilliseconds);
      _flushOmcOutputs();
    });
  }

  void _sendOmcEvents(List<MidiEvent> events) {
    if (_isDisposed || outgoingRouter.getNode('surfaceSink') == null) return;
    outgoingRouter.process('surfaceSink', events);
  }

  /// Sends framed messages through the confirmation gate and button edges
  /// through the spacer. Everything else leaves immediately.
  void _enqueueOutboundOmcEvents(List<MidiEvent> events) {
    final immediate = <MidiEvent>[];
    final frames = <List<MidiEvent>>[];
    for (final event in events) {
      if (OmcHostFrameTxGate.isFramedCc(event)) {
        if (event.data1 == OmcHostCcConstants.beginCc) {
          frames.add(<MidiEvent>[event]);
        } else if (frames.isNotEmpty) {
          frames.last.add(event);
        }
      } else if (OmcHostEdgeSpacer.isNoteEdge(event)) {
        _omcEdgeSpacer.submit(event);
      } else {
        immediate.add(event);
      }
    }
    if (immediate.isNotEmpty) _sendOmcEvents(immediate);
    frames.forEach(_omcFrameGate.enqueue);
  }

  void _flushOmcOutputs() {
    if (_isDisposed) return;
    final events = _omcCoordinator.takeOutboundEvents();
    if (events.isNotEmpty && outgoingRouter.getNode('surfaceSink') != null) {
      _enqueueOutboundOmcEvents(events);
    }
    final stateChanged = _omcCoordinator.takeStateChanged();
    final isLive = _omcCoordinator.isSurfaceLive;
    if (stateChanged &&
        effectiveSurfaceProtocol == SurfaceProtocol.openHostProtocol) {
      _emitSharedMixerState();
    }
    if (isLive != _lastOmcLive) {
      _lastOmcLive = isLive;
      if (!isLive) _releaseHeldOmcGestures();
      _mcuRouteChanges.add(hasMcuRoute);
    }
  }

  /// Forgets every touch, sending the release of each button still held.
  void _releaseHeldOmcGestures() {
    final buttons = [
      for (final MapEntry(:key, :value) in _heldOmcGestures.entries)
        if (value.$2 == null) key,
    ];
    _heldOmcGestures.clear();
    for (final button in buttons) {
      sendMcuSwitch(button, pressed: false);
    }
  }

  void stopOmcSession({
    bool disableCoordinator = false,
    bool emitGoodbye = false,
  }) {
    _omcSessionRequest++;
    _omcPollTimer?.cancel();
    _omcPollTimer = null;
    _omcFrameGate.clear();
    if (_omcProtocol != null) _releaseHeldOmcGestures();
    _omcEdgeSpacer.releaseAll();
    _omcFrameGate.clear();
    final wasReady = _lastOmcLive;
    final nowMs = _stopwatch.elapsedMilliseconds;
    if (disableCoordinator) {
      _omcCoordinator.disable(nowMs: nowMs);
    } else {
      _omcCoordinator.onTransportLost(nowMs: nowMs);
    }
    final ownsSink = _omcProtocol != null;
    if (emitGoodbye && ownsSink) {
      final events = _omcCoordinator.takeOutboundEvents();
      if (events.isNotEmpty) {
        outgoingRouter.process('surfaceSink', events);
      }
    } else {
      _omcCoordinator.takeOutboundEvents();
    }
    _omcCoordinator.takeStateChanged();
    _heldOmcGestures.clear();
    _omcProtocol = null;
    _networkOmcSurface = false;
    _lastOmcLive = false;
    _mcuIngress.removeNode('omcProtocol');
    if (ownsSink) _removeSurfaceSink();
    if (effectiveSurfaceProtocol == SurfaceProtocol.openHostProtocol) {
      _emitSharedMixerState();
    }
    if (wasReady) _mcuRouteChanges.add(false);
  }

  /// The Mackie and OMC-HP sessions share this sink. Only the session that is
  /// using it may remove it, or a USB event would silence a network surface.
  void _removeSurfaceSink() {
    final sink = outgoingRouter.getNode('surfaceSink');
    if (sink is NativeTransportSinkNode) sink.dispose();
    outgoingRouter.removeNode('surfaceSink');
  }

  void _stopWiredOmcSession({bool emitGoodbye = false}) {
    if (!_networkOmcSurface) {
      stopOmcSession(disableCoordinator: false, emitGoodbye: emitGoodbye);
    }
  }

  Future<int?> getMidiOutputGeneration() async {
    if (_isDisposed) return null;
    try {
      final generation = await _channel.invokeMethod<int>(
        'getMidiOutputGeneration',
      );
      return !_isDisposed ? generation : null;
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  Future<bool> sendSysEx7({
    required int generation,
    required Uint8List payload,
    int group = 0,
  }) async {
    if (_isDisposed ||
        generation <= 0 ||
        group < 0 ||
        group > 15 ||
        !SysEx7Frame.isValidPayload(payload)) {
      return false;
    }
    try {
      return await _channel.invokeMethod<bool>('sendSysEx7', {
            'generation': generation,
            'group': group,
            'payload': payload,
          }) ??
          false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  Future<int?> getUmpStreamRouteGeneration() async {
    if (_isDisposed) return null;
    try {
      final generation = await _channel.invokeMethod<int>(
        'getUmpStreamRouteGeneration',
      );
      return !_isDisposed ? generation : null;
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  Future<bool> sendUmpStream(int generation, UmpStreamPacket packet) async {
    if (_isDisposed || generation <= 0 || !packet.isValid) return false;
    try {
      return await _channel.invokeMethod<bool>('sendUmpStream', {
            'generation': generation,
            'packet': packet.toBytes(),
          }) ??
          false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  Future<void> _startMidiRouteStatus(int request) async {
    try {
      final route = await _channel.invokeMapMethod<String, Object?>(
        'getMidiRouteStatus',
      );
      final generation = route?['generation'];
      final transport = route?['transport'];
      final isUmp = route?['isUmp'];
      if (_isDisposed ||
          request != _midiRouteRequest ||
          generation is! int ||
          generation <= 0 ||
          transport is! String ||
          isUmp is! bool) {
        return;
      }
      final session = isUmp && route?['bidirectional'] == true
          ? UmpEndpointSession(
              generation,
              canConfigure: route?['canConfigure'] == true,
            )
          : null;
      _umpEndpoint = session;
      _publishMidiRoute((
        transport: transport,
        isUmp: isUmp,
        protocol: route?['midi2'] == true
            ? UmpMidiProtocol.midi2
            : UmpMidiProtocol.midi1,
        peerProtocol: null,
        discovery: session?.status,
        endpointName: null,
        functionBlockCount: null,
      ));
      if (session == null) return;
      _umpDiscoveryTimer = Timer(const Duration(seconds: 2), () {
        _finishUmpDiscovery(session);
      });
      if (!await sendUmpStream(generation, UmpEndpointSession.discovery)) {
        _finishUmpDiscovery(session);
      }
    } on PlatformException {
      return;
    } on MissingPluginException {
      return;
    }
  }

  void _finishUmpDiscovery(UmpEndpointSession session) {
    if (!identical(session, _umpEndpoint)) return;
    _umpDiscoveryTimer?.cancel();
    _umpDiscoveryTimer = null;
    session.discoveryTimedOut();
    _publishUmpEndpoint(session);
  }

  void _observeUmpEndpoint(UmpStreamFrame frame) {
    final session = _umpEndpoint;
    final route = _midiRouteStatus;
    if (session == null ||
        route == null ||
        session.generation != frame.generation) {
      return;
    }
    if (session.receive(frame)) {
      unawaited(
        sendUmpStream(session.generation, UmpEndpointSession.blockDiscovery),
      );
    }
    final configuration = session.requestWithoutJr(route.protocol);
    if (configuration != null) {
      unawaited(sendUmpStream(session.generation, configuration));
    }
    _publishUmpEndpoint(session);
  }

  void _publishUmpEndpoint(UmpEndpointSession session) {
    final route = _midiRouteStatus!;
    _publishMidiRoute((
      transport: route.transport,
      isUmp: route.isUmp,
      protocol: route.protocol,
      peerProtocol: session.configuration?.protocol,
      discovery: session.status,
      endpointName: session.name,
      functionBlockCount: session.info?.blockCount,
    ));
  }

  void _publishMidiRoute(MidiRouteStatus? status) {
    if (_midiRouteStatus == status) return;
    _midiRouteStatus = status;
    _midiRouteChanges.add(status);
  }

  void dropMidiRouteStatus() {
    _wiredEpoch = Object();
    _midiRouteRequest++;
    _umpEndpoint = null;
    _umpDiscoveryTimer?.cancel();
    _umpDiscoveryTimer = null;
    _publishMidiRoute(null);
  }

  Future<void> _refreshMidiCiSession() async {
    final identity = _midiCiIdentity;
    if (identity == null) return;
    final request = _midiCiRouteRequest;
    try {
      final route = await _channel.invokeMapMethod<String, Object?>(
        'getSurfaceDetectionRoute',
      );
      final generation = route?['generation'];
      if (!_isDisposed &&
          request == _midiCiRouteRequest &&
          generation is int &&
          generation > 0) {
        _midiCiSession = MidiCiDiscoverySession(
          generation: generation,
          group: 0,
          identity: identity,
        );
      }
    } on PlatformException {
      return;
    } on MissingPluginException {
      return;
    }
  }

  void dropMidiCiSession() {
    _midiCiRouteRequest++;
    _midiCiSession = null;
    _midiCiScanning = false;
  }

  Future<bool> _sendMidiCiFrames(
    MidiCiDiscoverySession session,
    List<Uint8List> frames,
  ) async {
    for (final frame in frames) {
      if (!identical(session, _midiCiSession) ||
          !await sendSysEx7(
            generation: session.generation,
            group: session.group,
            payload: frame,
          )) {
        return false;
      }
    }
    return true;
  }

  Future<List<MidiCiAnnouncement>?> discoverMidiCiPeers() async {
    final session = _midiCiSession;
    if (_isDisposed || _midiCiScanning || session == null) return null;
    _midiCiScanning = true;
    try {
      final request = session.discover(_stopwatch.elapsedMicroseconds);
      if (!await _sendMidiCiFrames(session, [request]) ||
          !identical(session, _midiCiSession)) {
        session.cancelDiscovery();
        return null;
      }
      session.extendDiscoveryWindow(_stopwatch.elapsedMicroseconds);
      await Future<void>.delayed(const Duration(seconds: 3));
      return identical(session, _midiCiSession) ? session.peers : null;
    } finally {
      if (identical(session, _midiCiSession)) _midiCiScanning = false;
    }
  }

  void stopMcuSession({bool releaseGestures = true}) {
    _mcuSessionRequest++;
    final hadRoute = hasMcuRoute;
    final ownsSink = _mcuProtocol != null;
    if (releaseGestures) {
      for (final target in _heldMcuGestures.keys.toList(growable: false)) {
        endMcuGesture(target, _heldMcuGestures[target]!.owner);
      }
    }
    _heldMcuGestures.clear();
    _mcuProtocol = null;
    _networkSurface = false;
    _setMcuStatus(McuSessionStatus.disconnected);
    _mcuIngress.removeNode('protocol');
    if (ownsSink) _removeSurfaceSink();
    _mcuSurface.clear();
    _mcuMixer.clear(nowMs: _stopwatch.elapsedMilliseconds);
    if (effectiveSurfaceProtocol != SurfaceProtocol.openHostProtocol) {
      _emitSharedMixerState();
    }
    _lastPanPageResetMs = -10000;
    if (hadRoute && !hasMcuRoute) _mcuRouteChanges.add(false);
  }

  void _stopWiredMcuSession({bool releaseGestures = true}) {
    if (!_networkSurface) stopMcuSession(releaseGestures: releaseGestures);
  }

  /// Releases held MCU touches, scrubs meters/overloads, and sends bank/channel
  /// navigation (`bankLeft`, `bankRight`, `channelLeft`, `channelRight`).
  bool navigateMcuBank(TransportAction action) {
    if (!beginMcuBankNavigation(action)) return false;
    endMcuBankNavigation(action);
    return true;
  }

  /// Begins a press-and-hold bank/channel navigation event, releasing held
  /// touches and scrubbing meters before sending the Note On edge.
  bool beginMcuBankNavigation(TransportAction action) {
    if (_omcProtocol != null) {
      if (action != TransportAction.bankLeft &&
          action != TransportAction.bankRight &&
          action != TransportAction.channelLeft &&
          action != TransportAction.channelRight) {
        return false;
      }
      final executed = _omcCoordinator.requestBankNavigation(
        action,
        nowMs: _stopwatch.elapsedMilliseconds,
      );
      _flushOmcOutputs();
      return executed;
    }
    if (!hasMcuRoute) return false;
    if (action != TransportAction.bankLeft &&
        action != TransportAction.bankRight &&
        action != TransportAction.channelLeft &&
        action != TransportAction.channelRight) {
      return false;
    }
    for (final target in _heldMcuGestures.keys.toList(growable: false)) {
      endMcuGesture(target, _heldMcuGestures[target]!.owner);
    }
    for (final event in _mcuSurface.beginBankShift(
      _stopwatch.elapsedMilliseconds,
    )) {
      _emitMcuFeedback(event);
    }
    _mcuMixer.beginBankShift(
      generation: _mcuSurface.bankGeneration,
      nowMs: _stopwatch.elapsedMilliseconds,
    );
    _emitSharedMixerState();
    sendMcuSwitch(McuActionPayload.transport(action), pressed: true);
    return true;
  }

  /// Completes a bank/channel navigation event by sending the Note Off edge.
  void endMcuBankNavigation(TransportAction action) {
    if (_omcProtocol != null) return;
    sendMcuSwitch(McuActionPayload.transport(action), pressed: false);
  }

  bool beginMcuGesture(McuActionPayload target, Object owner) {
    if (_omcProtocol != null) {
      if (_heldOmcGestures.containsKey(target)) return false;
      if (target.target != McuTarget.fader) {
        final press = _surfaceActionFromMcuSwitch(target, pressed: true);
        if (press == null ||
            !_omcCoordinator.dispatchAction(
              press,
              nowMs: _stopwatch.elapsedMilliseconds,
            )) {
          return false;
        }
        _heldOmcGestures[target] = (owner, null, 0);
        _flushOmcOutputs();
        return true;
      }
      if (target.strip == null) return false;
      final lease = _omcCoordinator.beginGesture(
        domain: OmcHostDomain.mixer,
        slot: target.strip!,
        paramIndex: 0,
        owner: owner,
        nowMs: _stopwatch.elapsedMilliseconds,
      );
      if (lease == null) return false;
      _heldOmcGestures[target] = (owner, lease, 0);
      _flushOmcOutputs();
      return true;
    }
    if (_heldMcuGestures.containsKey(target)) return false;
    if (hasMcuRoute) {
      _heldMcuGestures[target] = _HeldMcuGesture(owner);
      sendMcuSwitch(target, pressed: true);
      return true;
    }
    return false;
  }

  void updateMcuFaderGesture(
    McuActionPayload target,
    Object owner,
    int value, {
    required bool isFinal,
  }) {
    if (_omcProtocol != null) {
      final held = _heldOmcGestures[target];
      if (held == null || !identical(held.$1, owner) || target.strip == null) {
        return;
      }
      final lease = held.$2;
      if (lease == null) return;
      _heldOmcGestures[target] = (owner, lease, value);
      if (!isFinal) {
        final accepted = _omcCoordinator.updateGesture(
          lease: lease,
          action: SurfaceVolumeAction(
            strip: target.strip!,
            value14: value,
            isFinal: false,
          ),
          nowMs: _stopwatch.elapsedMilliseconds,
        );
        if (!accepted) {
          _heldOmcGestures.remove(target);
        }
        _flushOmcOutputs();
      }
      return;
    }
    final gesture = _heldMcuGestures[target];
    if (gesture == null || !identical(gesture.owner, owner)) return;
    gesture.position = value;
    if (hasMcuRoute && !isFinal) {
      sendMcuFader(target.strip!, value);
    }
  }

  void endMcuGesture(McuActionPayload target, Object owner) {
    if (_omcProtocol != null) {
      final held = _heldOmcGestures[target];
      if (held == null || !identical(held.$1, owner)) return;
      _heldOmcGestures.remove(target);
      final lease = held.$2;
      if (lease == null) {
        sendMcuSwitch(target, pressed: false);
        return;
      }
      _omcCoordinator.endGesture(
        lease: lease,
        finalValue14: held.$3,
        nowMs: _stopwatch.elapsedMilliseconds,
      );
      _flushOmcOutputs();
      return;
    }
    final gesture = _heldMcuGestures[target];
    if (gesture == null || !identical(gesture.owner, owner)) return;
    _heldMcuGestures.remove(target);
    if (hasMcuRoute) {
      if (gesture.position case final position?) {
        sendMcuFader(target.strip!, position, isFinal: true);
      }
      sendMcuSwitch(target, pressed: false);
    }
  }

  void sendMcuSwitch(McuActionPayload target, {required bool pressed}) {
    if (_omcProtocol != null) {
      final action = _surfaceActionFromMcuSwitch(target, pressed: pressed);
      if (action != null) {
        _omcCoordinator.dispatchAction(
          action,
          nowMs: _stopwatch.elapsedMilliseconds,
        );
        _flushOmcOutputs();
      }
      return;
    }
    if (_mcuProtocol case final protocol?) {
      outgoingRouter.processSingle(
        'surfaceSink',
        McuCodec.switchEvent(
          target,
          pressed,
          timestamp: _stopwatch.elapsedMilliseconds,
          group: protocol.group,
        ),
      );
    }
  }

  void tapMcuSwitch(McuActionPayload target) {
    if (_omcProtocol != null) {
      sendMcuSwitch(target, pressed: true);
      sendMcuSwitch(target, pressed: false);
      return;
    }
    if (_mcuProtocol case final protocol?) {
      final timestamp = _stopwatch.elapsedMilliseconds;
      outgoingRouter.process('surfaceSink', [
        McuCodec.switchEvent(
          target,
          true,
          timestamp: timestamp,
          group: protocol.group,
        ),
        McuCodec.switchEvent(
          target,
          false,
          timestamp: timestamp,
          group: protocol.group,
        ),
      ]);
    }
  }

  void sendMcuFader(int strip, int value, {bool isFinal = false}) {
    if (_omcProtocol != null) {
      _omcCoordinator.dispatchAction(
        SurfaceVolumeAction(strip: strip, value14: value, isFinal: isFinal),
        nowMs: _stopwatch.elapsedMilliseconds,
      );
      _flushOmcOutputs();
      return;
    }
    if (_mcuProtocol case final protocol?) {
      outgoingRouter.processSingle(
        'surfaceSink',
        McuCodec.faderPosition(
          strip,
          value,
          timestamp: _stopwatch.elapsedMilliseconds,
          group: protocol.group,
          isFinal: isFinal,
        ),
      );
    }
  }

  void turnMcuVPot(int strip, int delta) {
    if (_omcProtocol != null) {
      final nowMs = _stopwatch.elapsedMilliseconds;
      final currentPan = _omcCoordinator.mixerState.stripAt(strip).pan.value14;
      // One step is one unit of the host's L100..R100 pan scale.
      final unit = ((currentPan - 8192) * 100 / 8192).round() + delta;
      final nextPan = (8192 + unit * 8192 / 100).round().clamp(0, 16383);
      _omcCoordinator.adapter.applyLocalWrite(
        OmcHostDomain.mixer,
        strip,
        1,
        nextPan,
        nowMs: nowMs,
      );
      _omcCoordinator.dispatchAction(
        SurfacePanAction(strip: strip, deltaSteps: delta, value14: nextPan),
        nowMs: nowMs,
      );
      _emitSharedMixerState();
      _flushOmcOutputs();
      return;
    }
    if (_mcuProtocol case final protocol?) {
      outgoingRouter.process(
        'surfaceSink',
        McuCodec.vPotTurn(
          strip,
          delta,
          timestamp: _stopwatch.elapsedMilliseconds,
          group: protocol.group,
        ),
      );
    }
  }

  static SurfaceAction? _surfaceActionFromMcuSwitch(
    McuActionPayload target, {
    required bool pressed,
  }) => switch (target.target) {
    McuTarget.channelButton
        when target.strip != null && target.button != null =>
      SurfaceStripButtonAction(
        strip: target.strip!,
        button: switch (target.button!) {
          McuChannelButton.recordArm => SurfaceStripButton.recordArm,
          McuChannelButton.solo => SurfaceStripButton.solo,
          McuChannelButton.mute => SurfaceStripButton.mute,
          McuChannelButton.select => SurfaceStripButton.select,
        },
        pressed: pressed,
      ),
    McuTarget.vPot when target.strip != null => SurfaceStripButtonAction(
      strip: target.strip!,
      button: SurfaceStripButton.vPotPress,
      pressed: pressed,
    ),
    McuTarget.transport when target.action != null =>
      SurfaceTransportButtonAction(action: target.action!, pressed: pressed),
    _ => null,
  };

  /// Reloads the OMC-HP mixer on request. Returns `false` without a route.
  bool resyncOmc() {
    if (_omcProtocol == null) return false;
    final started = _omcCoordinator.resync(
      nowMs: _stopwatch.elapsedMilliseconds,
    );
    _flushOmcOutputs();
    return started;
  }

  /// Requests a scoped OMC-HP domain snapshot (e.g. QC, EQ, or Sends).
  void requestOmcDomainSnapshot(int scopeFlags) {
    if (_omcProtocol == null) return;
    _omcCoordinator.requestSnapshot(
      reason: OmcHostSyncReason.domainLoad,
      scopeFlags: scopeFlags,
      nowMs: _stopwatch.elapsedMilliseconds,
    );
    _flushOmcOutputs();
  }

  /// Sends an extended strip button (e.g. Monitor, Listen, Editor, Instrument)
  /// over OMC-HP when active. Returns `false` if unavailable.
  bool sendSurfaceStripButton(
    int strip,
    SurfaceStripButton button, {
    required bool pressed,
  }) {
    if (_omcProtocol == null) return false;
    final ok = _omcCoordinator.dispatchAction(
      SurfaceStripButtonAction(strip: strip, button: button, pressed: pressed),
      nowMs: _stopwatch.elapsedMilliseconds,
    );
    _flushOmcOutputs();
    return ok;
  }

  /// Presses and releases a strip button. Returns `false` if unavailable.
  bool tapSurfaceStripButton(int strip, SurfaceStripButton button) {
    if (!sendSurfaceStripButton(strip, button, pressed: true)) return false;
    sendSurfaceStripButton(strip, button, pressed: false);
    return true;
  }

  /// Presses and releases an on/off parameter (e.g. EQ band or Send enable).
  bool tapOmcParameterSwitch({
    required OmcHostDomain domain,
    required int slot,
    required int paramIndex,
  }) {
    if (_omcProtocol == null) return false;
    _flushOmcOutputs();
    for (final value14 in const [16383, 0]) {
      final accepted = _omcCoordinator.dispatchAction(
        SurfaceParameterAction(
          domain: domain,
          slot: slot,
          paramIndex: paramIndex,
          value14: value14,
          isFinal: true,
          isSwitch: true,
        ),
        nowMs: _stopwatch.elapsedMilliseconds,
      );
      if (!accepted) return false;
      _omcCoordinator.takeOutboundEvents().forEach(_omcEdgeSpacer.submit);
    }
    return true;
  }

  /// Acquires an owned gesture lease for an extended parameter (Quick Controls, EQ, Sends).
  SurfaceGestureLease? beginOmcParameterGesture({
    required OmcHostDomain domain,
    required int slot,
    required int paramIndex,
    required Object owner,
  }) {
    if (_omcProtocol == null) return null;
    final lease = _omcCoordinator.beginGesture(
      domain: domain,
      slot: slot,
      paramIndex: paramIndex,
      owner: owner,
      nowMs: _stopwatch.elapsedMilliseconds,
    );
    _flushOmcOutputs();
    return lease;
  }

  /// Updates an active extended parameter gesture while validating ownership & track identity.
  bool updateOmcParameterGesture({
    required SurfaceGestureLease lease,
    required int value14,
    bool isFinal = false,
  }) {
    if (_omcProtocol == null) return false;
    final accepted = _omcCoordinator.updateGesture(
      lease: lease,
      action: SurfaceParameterAction(
        domain: lease.domain,
        slot: lease.slot,
        paramIndex: lease.paramIndex,
        value14: value14,
        isFinal: isFinal,
      ),
      nowMs: _stopwatch.elapsedMilliseconds,
    );
    _flushOmcOutputs();
    return accepted;
  }

  /// Releases an owned extended parameter gesture cleanly.
  bool endOmcParameterGesture({
    required SurfaceGestureLease lease,
    required int finalValue14,
    bool cancelled = false,
  }) {
    if (_omcProtocol == null) return false;
    final ended = _omcCoordinator.endGesture(
      lease: lease,
      finalValue14: finalValue14,
      cancelled: cancelled,
      nowMs: _stopwatch.elapsedMilliseconds,
    );
    _flushOmcOutputs();
    return ended;
  }

  /// Sends a discrete OMC-HP parameter value (e.g. EQ band toggle or send enable).
  bool sendOmcParameterValue({
    required OmcHostDomain domain,
    required int slot,
    required int paramIndex,
    required int value14,
    bool isFinal = true,
  }) {
    if (_omcProtocol == null) return false;
    final sent = _omcCoordinator.dispatchAction(
      SurfaceParameterAction(
        domain: domain,
        slot: slot,
        paramIndex: paramIndex,
        value14: value14,
        isFinal: isFinal,
      ),
      nowMs: _stopwatch.elapsedMilliseconds,
    );
    _flushOmcOutputs();
    return sent;
  }

  /// Dispatches a reliable host action code (e.g. clip reset or Follow Lock toggle).
  bool sendOmcActionCode(
    int actionCode, {
    int slot = 0,
    int paramIndex = 0,
    int arg = 0,
  }) {
    if (_omcProtocol == null) return false;
    final sent = _omcCoordinator.dispatchHostActionCode(
      actionCode,
      slot: slot,
      paramIndex: paramIndex,
      arg: arg,
      nowMs: _stopwatch.elapsedMilliseconds,
    );
    _flushOmcOutputs();
    return sent;
  }

  Future<void> _initWorker() async {
    if (_isDisposed) return;
    _workerReceivePortSubscription = _workerReceivePort.listen((message) {
      if (_isDisposed) return;
      if (message is SendPort) {
        _workerSendPort = message;
        if (_genericInputEpoch != 0) {
          message.send(('reset_input', _genericInputEpoch));
        }
        if (_isPaused) {
          _workerSendPort!.send(('set_paused', true));
        }
        if (_queuedEvents.isNotEmpty) {
          for (final e in _queuedEvents) {
            _sendIncomingToWorker(message, e);
          }
          _queuedEvents.clear();
        }
      } else if (message case (
        final int epoch,
        final Map<String, dynamic> updates,
      ) when epoch == _genericInputEpoch) {
        _handleStateUpdate(updates);
      }
    });

    final isolate = await Isolate.spawn(
      _midiWorkerEntryPoint,
      _workerReceivePort.sendPort,
      debugName: 'MidiWorkerIsolate',
    );
    if (_isDisposed) {
      isolate.kill(priority: Isolate.immediate);
      return;
    }
    _workerIsolate = isolate;
  }

  void _handleStateUpdate(Map<String, dynamic> updates) {
    if (updates.isEmpty) return;

    final unmodifiableUpdates = <String, dynamic>{};

    final ccs = updates['ccs'] as Map<String, int>?;
    if (ccs != null && ccs.isNotEmpty) {
      final currentCcs =
          _cachedState['ccs'] as Map<String, int>? ?? <String, int>{};
      final nextCcs = Map<String, int>.unmodifiable({...currentCcs, ...ccs});
      _cachedState['ccs'] = nextCcs;
      unmodifiableUpdates['ccs'] = Map<String, int>.unmodifiable(ccs);
    }

    final controllers = updates['controllers'] as Map<String, int>?;
    if (controllers != null && controllers.isNotEmpty) {
      final existing = _cachedState['controllers'] as Map<String, int>?;
      _cachedState['controllers'] = Map<String, int>.unmodifiable({
        ...?existing,
        ...controllers,
      });
      unmodifiableUpdates['controllers'] = Map<String, int>.unmodifiable(
        controllers,
      );
    }

    final notes = updates['notes'] as Map<int, List<int>>?;
    if (notes != null) {
      final nextNotes = Map<int, List<int>>.unmodifiable(
        notes.map((k, v) => MapEntry(k, List<int>.unmodifiable(v))),
      );
      _cachedState['notes'] = nextNotes;
      unmodifiableUpdates['notes'] = nextNotes;
    }

    final buttons = updates['buttons'] as Map<String, bool>?;
    if (buttons != null && buttons.isNotEmpty) {
      final currentButtons =
          _cachedState['buttons'] as Map<String, bool>? ?? <String, bool>{};
      final nextButtons = Map<String, bool>.unmodifiable({
        ...currentButtons,
        ...buttons,
      });
      _cachedState['buttons'] = nextButtons;
      unmodifiableUpdates['buttons'] = Map<String, bool>.unmodifiable(buttons);
    }

    if (unmodifiableUpdates.isNotEmpty) {
      _uiStateController.add(
        Map<String, dynamic>.unmodifiable(unmodifiableUpdates),
      );
    }
  }

  void setPaused(bool paused) {
    _isPaused = paused;
    final node = outgoingRouter.getNode('uiSyncSink');
    if (node is UiStateSinkNode) {
      node.setPaused(paused);
    }
    _incomingFallbackSink?.setPaused(paused);
    _workerSendPort?.send(('set_paused', paused));
    if (effectiveSurfaceProtocol == SurfaceProtocol.openHostProtocol) {
      _omcCoordinator.setPaused(paused, nowMs: _stopwatch.elapsedMilliseconds);
      _flushOmcOutputs();
    }
  }

  void _setupRouters() {
    // Add default root nodes for the DAG to process from
    outgoingRouter.addNode('source', SplitNode());

    outgoingRouter.addNode(
      'genericSink',
      _GenericRouteSink(() => _genericSink),
    );

    // Loopback for local UI synchronization (e.g. Fader -> XY Pad)
    outgoingRouter.addNode(
      'uiSyncSink',
      UiStateSinkNode(
        onStateUpdate: (updates) {
          // Immediately ingest local changes into the UI state
          _handleStateUpdate(updates);
        },
      ),
    );

    // Connect root to both sinks so events flow out to host AND loop back to UI
    outgoingRouter.addEdge('source', 'genericSink');
    outgoingRouter.addEdge('source', 'uiSyncSink');
  }

  void dispose() {
    if (_autoModeRequested) {
      unawaited(setAutoMode(false));
    }
    _isDisposed = true;
    dropMidiRouteStatus();
    dropMidiCiSession();
    stopMcuSession();
    stopOmcSession(disableCoordinator: true, emitGoodbye: false);
    _networkRoute.dispose();
    _networkMidiEvents.close();
    _mcuFeedback.close();
    _sharedMixerChanges.close();
    _mcuRouteChanges.close();
    _mcuStatusChanges.close();
    _initTimer?.cancel();
    _rawStreamSubscription?.cancel();
    _sysEx7Controller.close();
    _umpStreamController.close();
    _midiRouteChanges.close();
    _incomingFallbackSink?.dispose();
    _workerReceivePortSubscription?.cancel();
    _uiStateController.close();
    _hostConnectionController.close();
    _workerReceivePort.close();
    _workerIsolate?.kill();

    _wiredSink.dispose();
    final uiSyncSink = outgoingRouter.getNode('uiSyncSink');
    if (uiSyncSink is UiStateSinkNode) {
      uiSyncSink.dispose();
    }
  }

  /// System-level events (USB state, device additions, removals).
  late final Stream<Map<dynamic, dynamic>> systemEventsStream =
      _systemEventsChannel
          .receiveBroadcastStream()
          .cast<Map<dynamic, dynamic>>();

  Future<List<MidiDevice>> getAvailableDevices() async {
    try {
      final List<dynamic>? result = await _channel.invokeMethod(
        'getMidiDevices',
      );
      if (result != null) {
        return result
            .map((e) => MidiDevice.fromMap(e as Map<dynamic, dynamic>))
            .toList();
      }
      return [];
    } catch (e) {
      debugPrint('Failed to get MIDI devices: $e');
      return [];
    }
  }

  Future<bool> connectToDevice(
    String id, {
    int? inputPort,
    int? outputPort,
  }) async {
    _stopWiredMcuSession();
    _stopWiredOmcSession();
    dropAutoRoute();
    dropMidiCiSession();
    dropMidiRouteStatus();
    final routeRequest = _midiRouteRequest;
    try {
      final bool? result = await _channel.invokeMethod(
        'connectToDevice',
        {'id': id, 'inputPort': inputPort, 'outputPort': outputPort}
          ..removeWhere((key, value) => value == null),
      );
      if (result == true && !_isDisposed) {
        unawaited(_startMidiRouteStatus(routeRequest));
        if (_mcuModeRequested) await startMcuSession();
        if (_omcModeRequested) await startOmcSession();
        if (_autoModeRequested) await _startAutoRoute();
        await _refreshMidiCiSession();
      }
      return result ?? false;
    } catch (e) {
      debugPrint('Failed to connect to device $id: $e');
      return false;
    }
  }

  Future<void> disconnectDevice() async {
    _stopWiredMcuSession();
    _stopWiredOmcSession(emitGoodbye: true);
    dropAutoRoute();
    dropMidiCiSession();
    dropMidiRouteStatus();
    try {
      await _channel.invokeMethod('disconnectDevice');
    } catch (e) {
      debugPrint('Failed to disconnect device: $e');
    }
  }

  Future<void> moveToBackground() async {
    if (_isDisposed) return;
    try {
      await _channel.invokeMethod('moveToBackground');
    } catch (e) {
      debugPrint('Failed to move app to background: $e');
    }
  }

  Future<void> sendCC(
    int cc,
    int value, {
    int channel = 0,
    bool isFinal = false,
  }) async {
    if (cc < 0 ||
        cc > 127 ||
        value < 0 ||
        value > 127 ||
        channel < 0 ||
        channel > 15) {
      debugPrint(
        'Invalid MIDI CC send request: cc=$cc value=$value channel=$channel',
      );
      return;
    }

    outgoingRouter.processSingle(
      'source',
      _voiceEvent(0xB0 | channel, cc, value, isFinal),
    );
  }

  Future<void> sendPitchBend(
    int value, {
    required int channel,
    bool isFinal = false,
  }) async {
    if (value < 0 || value > 16383 || channel < 0 || channel > 15) return;
    outgoingRouter.processSingle(
      'source',
      _voiceEvent(0xE0 | channel, value & 0x7F, value >> 7, isFinal),
    );
  }

  Future<void> sendPitchBend32(
    int value, {
    required int channel,
    bool isFinal = false,
  }) async {
    _sendMidi2Controller(0xE0, 0, value, channel, isFinal);
  }

  Future<void> sendAbsoluteCc32(
    int cc,
    int value, {
    required int channel,
    bool isFinal = false,
  }) async {
    if (!MidiEvent.isMidi2AbsoluteCc(cc)) return;
    _sendMidi2Controller(0xB0, cc, value, channel, isFinal);
  }

  void _sendMidi2Controller(
    int status,
    int address,
    int value,
    int channel,
    bool isFinal,
  ) {
    if (value < 0 || value > 0xFFFFFFFF || channel < 0 || channel > 15) return;
    outgoingRouter.processSingle(
      'source',
      MidiEvent(
        0x40000000 | ((status | channel) << 16) | (address << 8),
        _stopwatch.elapsedMilliseconds,
        umpWord1: value,
        isFinal: isFinal,
      ),
    );
  }

  Future<void> sendHighResolutionCc(
    int cc,
    int value, {
    required int channel,
  }) async {
    if (cc < 0 ||
        cc > 31 ||
        value < 0 ||
        value > 16383 ||
        channel < 0 ||
        channel > 15) {
      return;
    }
    _sendHighResolutionCcPair(cc, value, channel, 'source');
  }

  void _sendHighResolutionCcPair(
    int cc,
    int value,
    int channel,
    String source, {
    bool acceptFeedback = false,
  }) {
    // Some receivers reset the LSB when the MSB changes. Deliver both bytes
    // together even when one byte matches the preceding value.
    outgoingRouter.process(source, [
      _voiceEvent(
        0xB0 | channel,
        cc,
        value >> 7,
        true,
        acceptFeedback: acceptFeedback,
      ),
      _voiceEvent(
        0xB0 | channel,
        cc + 32,
        value & 0x7F,
        true,
        acceptFeedback: acceptFeedback,
      ),
    ]);
  }

  /// Sends a momentary transport action without writing it to the feedback state.
  void sendTransportButton(ActionPayload payload, {required bool pressed}) {
    _sendTransportButton(_genericSink, payload, pressed: pressed);
  }

  /// Captures the generic destination and generation at the header press.
  VoidCallback? beginGenericHeaderTransport(ActionPayload payload) {
    final destination = _genericSink;
    final epoch = _wiredEpoch;
    final networkId = _networkRoute.sourceId;
    if (destination == _networkRoute && !_networkRoute.connected) return null;
    sendTransportButton(payload, pressed: true);
    return () {
      if (_isDisposed) return;
      final sameGeneration = destination == _wiredSink
          ? identical(epoch, _wiredEpoch)
          : _networkRoute.connected && networkId == _networkRoute.sourceId;
      if (sameGeneration) {
        if (identical(destination, _genericSink)) {
          sendTransportButton(payload, pressed: false);
        } else {
          _sendTransportButton(destination, payload, pressed: false);
        }
      }
    };
  }

  void _sendTransportButton(
    SinkNode destination,
    ActionPayload payload, {
    required bool pressed,
  }) {
    final value = pressed ? 127 : 0;
    final List<MidiEvent> events;
    switch (payload) {
      case CcPayload(:final channel, :final cc, :final highResolution):
        if (channel < 0 || channel > 15 || cc < 0 || cc > 127) return;
        if (highResolution && cc < 32) {
          events = [
            _voiceEvent(0xB0 | channel, cc, value, true, acceptFeedback: true),
            _voiceEvent(
              0xB0 | channel,
              cc + 32,
              value,
              true,
              acceptFeedback: true,
            ),
          ];
        } else {
          events = [
            _voiceEvent(0xB0 | channel, cc, value, true, acceptFeedback: true),
          ];
        }
      case NotePayload(:final channel, :final note):
        if (channel < 0 || channel > 15 || note < 0 || note > 127) return;
        final status = (pressed ? 0x90 : 0x80) | channel;
        events = [_voiceEvent(status, note, value, true, acceptFeedback: true)];
      default:
        return;
    }
    if (destination is NetworkMidi2Route) {
      destination.sendEvents(events, momentary: true);
    } else {
      destination.execute(events);
    }
  }

  Future<void> sendRelativeCc(RelativeCcPayload payload, int delta) async {
    if (delta == 0 ||
        payload.channel < 0 ||
        payload.channel > 15 ||
        payload.cc < 0 ||
        payload.cc > 127) {
      return;
    }
    final status = 0xB0 | payload.channel;
    final direction = delta.sign;
    var remaining = delta.abs();
    final events = <MidiEvent>[];
    while (remaining > 0) {
      final magnitude = remaining.clamp(1, 63);
      final value = payload.encoding.encodeStep(direction * magnitude);
      // Every delta counts. The native delivery flag bypasses deduplication,
      // and the native-only route keeps deltas out of absolute CC feedback.
      events.add(_voiceEvent(status, payload.cc, value, true));
      remaining -= magnitude;
    }
    if (events.length == 1) {
      outgoingRouter.processSingle('genericSink', events.single);
    } else {
      outgoingRouter.process('genericSink', events);
    }
  }

  MidiEvent _voiceEvent(
    int status,
    int data1,
    int data2,
    bool isFinal, {
    bool acceptFeedback = false,
  }) => MidiEvent(
    0x20000000 | (status << 16) | (data1 << 8) | data2,
    _stopwatch.elapsedMilliseconds,
    isFinal: isFinal,
    acceptFeedback: acceptFeedback,
  );

  Future<void> sendNoteOn(
    int note,
    int velocity, {
    int channel = 9,
    bool isFinal = false,
  }) async {
    if (note < 0 ||
        note > 127 ||
        velocity < 0 ||
        velocity > 127 ||
        channel < 0 ||
        channel > 15) {
      debugPrint(
        'Invalid MIDI NoteOn send request: note=$note velocity=$velocity channel=$channel',
      );
      return;
    }

    int ump =
        ((0x2 << 28) |
            (0x0 << 24) |
            (((0x90 | (channel & 0x0F)) & 0xFF) << 16) |
            ((note & 0xFF) << 8) |
            (velocity & 0xFF)) &
        0xFFFFFFFF;
    final event = MidiEvent(
      ump,
      _stopwatch.elapsedMilliseconds,
      isFinal: isFinal,
    );
    outgoingRouter.processSingle('source', event);
  }

  Future<void> sendNoteOff(
    int note, {
    int channel = 9,
    bool isFinal = false,
  }) async {
    if (note < 0 || note > 127 || channel < 0 || channel > 15) {
      debugPrint(
        'Invalid MIDI NoteOff send request: note=$note channel=$channel',
      );
      return;
    }

    // Note off uses 0x80 status, velocity 0
    int ump =
        ((0x2 << 28) |
            (0x0 << 24) |
            (((0x80 | (channel & 0x0F)) & 0xFF) << 16) |
            ((note & 0xFF) << 8) |
            0x00) &
        0xFFFFFFFF;
    final event = MidiEvent(
      ump,
      _stopwatch.elapsedMilliseconds,
      isFinal: isFinal,
    );
    outgoingRouter.processSingle('source', event);
  }

  Future<void> setUsbMode(String mode) async {
    try {
      await _channel.invokeMethod('setUsbMode', {'mode': mode});
    } catch (e) {
      debugPrint('Failed to set USB mode: $e');
    }
  }

  Future<void> vibrate({
    int? duration,
    List<int>? pattern,
    List<int>? amplitude,
  }) async {
    try {
      if (pattern != null && amplitude != null) {
        await _channel.invokeMethod('vibrate', {
          'pattern': pattern,
          'amplitude': amplitude,
        });
      } else {
        await _channel.invokeMethod('vibrate', {'duration': duration ?? 50});
      }
    } catch (e) {
      debugPrint('Failed to trigger native haptic: $e');
      // Fallback to Flutter haptics if native fails
      if (duration != null && duration > 100) {
        HapticFeedback.vibrate();
      } else {
        HapticFeedback.mediumImpact();
      }
    }
  }
}

final midiServiceProvider = Provider<MidiService>((ref) {
  final service = MidiService();
  ref.onDispose(service.dispose);
  return service;
});

final midiDevicesProvider = FutureProvider<List<MidiDevice>>((ref) async {
  final service = ref.watch(midiServiceProvider);
  final devices = await service.getAvailableDevices();
  final usbMode = ref.watch(usbModeProvider);

  if (usbMode == UsbMode.peripheral) {
    // Hide internal virtual ports to prevent auto-routing loops and premature
    // connections when the app is acting as a hardware peripheral for a host PC.
    return devices
        .where(
          (d) =>
              !d.manufacturer.toLowerCase().contains('petersdigital') &&
              !d.name.toLowerCase().contains('virtual'),
        )
        .toList();
  }
  return devices;
});

class MidiConnectionState {
  final MidiDevice? connectedDevice;
  final bool isConnectionLost;
  final int? inputPort;
  final int? outputPort;

  const MidiConnectionState({
    this.connectedDevice,
    this.isConnectionLost = false,
    this.inputPort,
    this.outputPort,
  });

  MidiConnectionState copyWith({
    MidiDevice? connectedDevice,
    bool? isConnectionLost,
    int? inputPort,
    int? outputPort,
  }) {
    return MidiConnectionState(
      // preserve existing connection when parameter is omitted.
      // To intentionally clear connectedDevice, provide explicit null sentinel support.
      connectedDevice: connectedDevice ?? this.connectedDevice,
      isConnectionLost: isConnectionLost ?? this.isConnectionLost,
      inputPort: inputPort ?? this.inputPort,
      outputPort: outputPort ?? this.outputPort,
    );
  }

  MidiConnectionState disconnect({bool connectionLost = false}) {
    // We only wipe the ports if it was intentionally disconnected by the user.
    // If connection was lost, we keep the ports around for silent auto-reconnect.
    return MidiConnectionState(
      connectedDevice: connectionLost ? connectedDevice : null,
      isConnectionLost: connectionLost,
      inputPort: connectionLost ? inputPort : null,
      outputPort: connectionLost ? outputPort : null,
    );
  }
}

class ConnectedMidiDeviceNotifier extends Notifier<MidiConnectionState> {
  Timer? _deviceRefreshTimer;
  final List<VoidCallback> _pendingRefreshCallbacks = [];
  bool _autoReconnectPending = false;
  String _lastUsbStatus = 'INIT';
  final Stopwatch _eventStopwatch = Stopwatch()..start();
  String? _lastDeviceEventKey;
  int _lastDeviceEventMs = 0;
  static const int _duplicateDeviceEventWindowMs = 500;

  bool _isDuplicateDeviceEvent(String type, dynamic id) {
    final key = '$type:$id';
    final nowMs = _eventStopwatch.elapsedMilliseconds;
    final isDuplicate =
        key == _lastDeviceEventKey &&
        (nowMs - _lastDeviceEventMs) < _duplicateDeviceEventWindowMs;

    _lastDeviceEventKey = key;
    _lastDeviceEventMs = nowMs;
    return isDuplicate;
  }

  void _scheduleDeviceRefresh([VoidCallback? onRefreshComplete]) {
    if (onRefreshComplete != null) {
      _pendingRefreshCallbacks.add(onRefreshComplete);
    }

    // Coalesce multiple refresh requests into a single delayed execution
    // instead of resetting the timer (which can delay refresh forever in bursts)
    if (_deviceRefreshTimer != null && _deviceRefreshTimer!.isActive) {
      return;
    }

    _deviceRefreshTimer = Timer(const Duration(milliseconds: 300), () {
      ref.invalidate(midiDevicesProvider);

      if (_pendingRefreshCallbacks.isNotEmpty) {
        final callbacks = List<VoidCallback>.from(_pendingRefreshCallbacks);
        _pendingRefreshCallbacks.clear();
        for (final cb in callbacks) {
          cb();
        }
      }
    });
  }

  bool _isPeripheralFingerprint(MidiDevice device) {
    return isPeripheralPort(device);
  }

  void _tryAutoReconnectPreviousDevice(
    MidiService service,
    MidiDevice? previousDevice,
    int? previousInput,
    int? previousOutput,
  ) {
    if (_autoReconnectPending) return;
    _autoReconnectPending = true;

    Future.delayed(const Duration(milliseconds: 500), () async {
      if (!ref.mounted) {
        _autoReconnectPending = false;
        return;
      }
      _autoReconnectPending = false;

      // Connectivity-phase behavior: only auto-connect in peripheral mode.
      if (ref.read(usbModeProvider) != UsbMode.peripheral) return;

      // Avoid reconnect churn when already connected and stable.
      if (state.connectedDevice != null && !state.isConnectionLost) return;

      if (previousDevice == null) return;

      final devices = await ref.read(midiDevicesProvider.future);
      if (!ref.mounted) return;

      final target = devices.cast<MidiDevice?>().firstWhere(
        (d) =>
            d != null &&
            d.name == previousDevice.name &&
            d.manufacturer == previousDevice.manufacturer,
        orElse: () => null,
      );
      if (target == null) return;

      // Found the matching fingerprint under a new ID. Auto-reconnect!
      connect(target, inputPort: previousInput, outputPort: previousOutput);
      ref.invalidate(midiDevicesProvider);
    });
  }

  void _tryAutoConnectPeripheral(MidiService service) {
    if (_autoReconnectPending) return;
    _autoReconnectPending = true;

    Future(() async {
      if (!ref.mounted) {
        _autoReconnectPending = false;
        return;
      }

      // Connectivity-phase behavior: only auto-connect in peripheral mode.
      if (ref.read(usbModeProvider) != UsbMode.peripheral) {
        _autoReconnectPending = false;
        return;
      }

      // Avoid reconnect churn when already connected and stable.
      if (state.connectedDevice != null && !state.isConnectionLost) {
        _autoReconnectPending = false;
        return;
      }

      final devices = await ref.read(midiDevicesProvider.future);
      if (!ref.mounted) {
        _autoReconnectPending = false;
        return;
      }

      final target = devices.cast<MidiDevice?>().firstWhere(
        (d) =>
            d != null &&
            _isPeripheralFingerprint(d) &&
            d.inputPorts.isNotEmpty &&
            d.outputPorts.isNotEmpty,
        orElse: () => null,
      );
      if (target == null) {
        _autoReconnectPending = false;
        return;
      }

      final inputPort = target.inputPorts.first.number;
      final outputPort = target.outputPorts.first.number;
      final success = await service.connectToDevice(
        target.id,
        inputPort: inputPort,
        outputPort: outputPort,
      );
      if (!ref.mounted) {
        _autoReconnectPending = false;
        return;
      }

      if (success) {
        state = MidiConnectionState(
          connectedDevice: target,
          isConnectionLost: false,
          inputPort: inputPort,
          outputPort: outputPort,
        );
        ref.invalidate(midiDevicesProvider);
      }
      _autoReconnectPending = false;
    });
  }

  @override
  MidiConnectionState build() {
    final service = ref.watch(midiServiceProvider);

    // Listen to device connection events from Kotlin
    final systemSub = service.systemEventsStream.listen((event) {
      final type = event['type'];
      final id = event['id'];

      if (type == 'removed' || type == 'DISCONNECT') {
        if (_isDuplicateDeviceEvent(type as String, id)) {
          return;
        }

        // If the removed device is our currently connected device
        if (state.connectedDevice?.id == id || type == 'DISCONNECT') {
          final isTargetDevice = id == null || state.connectedDevice?.id == id;
          if (isTargetDevice) {
            service._stopWiredMcuSession(releaseGestures: false);
            service._stopWiredOmcSession();
            service.dropAutoRoute();
            service.dropMidiCiSession();
            service.dropMidiRouteStatus();
            state = state.disconnect(connectionLost: true);
            service.vibrate(
              pattern: [0, 100, 100, 100],
              amplitude: [0, 255, 0, 255],
            );
          }
        }
        // Refresh the available devices list
        _scheduleDeviceRefresh();
      } else if (type == 'added') {
        if (_isDuplicateDeviceEvent(type as String, id)) {
          return;
        }

        // Refresh device list on any new added event.
        _scheduleDeviceRefresh();

        // Check for auto-reconnect if we previously lost connection
        if (state.isConnectionLost) {
          final previousDevice = state.connectedDevice;
          final previousInput = state.inputPort;
          final previousOutput = state.outputPort;

          // Immediately check the new device name/manufacturer to see if it's the one we lost
          if (previousDevice != null) {
            _tryAutoReconnectPreviousDevice(
              service,
              previousDevice,
              previousInput,
              previousOutput,
            );
          }
        }
      } else if (type == 'usb_state') {
        final usbStatus = event['state'] as String? ?? 'INIT';

        // Guardrail: only react to USB state transitions.
        // Duplicate broadcasts can otherwise retrigger disconnect+haptics repeatedly.
        if (usbStatus == _lastUsbStatus) {
          return;
        }
        _lastUsbStatus = usbStatus;

        if (usbStatus == 'DISCONNECTED' || usbStatus == 'INIT') {
          // Only trigger "Connection Lost" if we were actually connected to something.
          // This prevents the overlay from appearing on every app launch when no device is present.
          if (state.connectedDevice != null) {
            service._stopWiredMcuSession(releaseGestures: false);
            service._stopWiredOmcSession();
            service.dropAutoRoute();
            service.dropMidiCiSession();
            service.dropMidiRouteStatus();
            state = state.disconnect(connectionLost: true);
            service.vibrate(
              pattern: [0, 100, 100, 100],
              amplitude: [0, 255, 0, 255],
            );
          }
          _scheduleDeviceRefresh();
        } else if (usbStatus == 'AVAILABLE') {
          final previousDevice = state.connectedDevice;
          final previousInput = state.inputPort;
          final previousOutput = state.outputPort;

          _scheduleDeviceRefresh(() {
            if (state.isConnectionLost) {
              _tryAutoReconnectPreviousDevice(
                service,
                previousDevice,
                previousInput,
                previousOutput,
              );
            } else {
              _tryAutoConnectPeripheral(service);
            }
          });
        }
      }
    });

    // Capture the notifier once to avoid high-frequency ref.read overhead.
    // ConnectedMidiDeviceNotifier and UsbHostConnectedStateNotifier are both core
    // services whose lifecycles are tied to the app runtime.
    final usbHostConnectedNotifier = ref.read(
      usbHostConnectedStateProvider.notifier,
    );

    final hostSub = service.hostConnectionStream.listen((isConnected) {
      if (isConnected) {
        usbHostConnectedNotifier.setConnected();
      }
    });

    ref.onDispose(() {
      _deviceRefreshTimer?.cancel();
      _pendingRefreshCallbacks.clear();
      _autoReconnectPending = false;
      systemSub.cancel();
      hostSub.cancel();
    });

    return const MidiConnectionState();
  }

  Future<bool> connect(
    MidiDevice device, {
    int? inputPort,
    int? outputPort,
  }) async {
    final service = ref.read(midiServiceProvider);
    service.vibrate(duration: 50); // Stronger lightImpact equivalent
    final success = await service.connectToDevice(
      device.id,
      inputPort: inputPort,
      outputPort: outputPort,
    );
    if (success) {
      state = MidiConnectionState(
        connectedDevice: device,
        isConnectionLost: false,
        inputPort: inputPort,
        outputPort: outputPort,
      );
      service.vibrate(duration: 100); // Stronger mediumImpact equivalent
    } else {
      state = state.disconnect();
    }
    return success;
  }

  void disconnect() {
    final service = ref.read(midiServiceProvider);
    service.vibrate(duration: 50);
    service.disconnectDevice();
    state = state.disconnect(connectionLost: false);
  }

  void clearConnectionLost() {
    state = const MidiConnectionState(isConnectionLost: false);
  }
}

final connectedMidiDeviceProvider =
    NotifierProvider<ConnectedMidiDeviceNotifier, MidiConnectionState>(
      ConnectedMidiDeviceNotifier.new,
    );

enum MidiStatus {
  disconnected,
  available,
  connected,
  connectionLost,
  usbActive,
  usbHostAwaitingPort,
  usbHostConnected,
}

class ControlStateNotifier extends Notifier<ControlState> {
  final Map<String, int> _hotCcState = {};
  final Map<int, Set<int>> _hotNoteStates = {};
  final Map<String, bool> _hotButtonStates = {};

  final Map<String, StreamController<int>> _hotCcControllers = {};
  final Set<String> _pendingCcUpdates = {};
  Timer? _pendingIncomingPublishTimer;
  static const Duration _incomingStatePublishInterval = Duration(
    milliseconds: 16,
  );
  int _stateVersion = 0;

  bool _isPaused = false;

  @override
  ControlState build() {
    final service = ref.watch(midiServiceProvider);

    ref.listen(appLifecycleStateProvider, (previous, next) {
      final paused =
          (next == AppLifecycleState.paused ||
          next == AppLifecycleState.hidden);
      _isPaused = paused;
      service.setPaused(paused);
    });

    final sub = service.uiStateUpdates.listen((updates) {
      if (_isPaused) return;
      ingestIncomingUpdates(updates);
    });

    ref.onDispose(() {
      sub.cancel();
      _pendingIncomingPublishTimer?.cancel();
      for (final controller in _hotCcControllers.values) {
        controller.close();
      }
      _hotCcControllers.clear();
    });

    final current = service.currentState;
    if (current.isNotEmpty) {
      final ccs = current['ccs'] as Map<String, int>? ?? {};
      _hotCcState.addAll(ccs);
      final controllers = current['controllers'] as Map<String, int>?;
      if (controllers != null) _hotCcState.addAll(controllers);

      final notes = current['notes'] as Map<int, List<int>>? ?? {};
      for (final entry in notes.entries) {
        _hotNoteStates[entry.key] = entry.value.toSet();
      }

      final buttons = current['buttons'] as Map<String, bool>? ?? {};
      _hotButtonStates.addAll(buttons);

      return ControlState(
        ccValues: _hotCcState,
        noteStates: _hotNoteStates,
        buttonStates: _hotButtonStates,
      );
    }

    return ControlState(
      ccValues: const <String, int>{},
      noteStates: const <int, Set<int>>{},
      buttonStates: const <String, bool>{},
    );
  }

  Stream<int> watchHotCc(String address) async* {
    final current = _hotCcState[address];
    if (current != null) {
      yield current;
    }

    final controller = _hotCcControllers.putIfAbsent(address, () {
      late final StreamController<int> created;
      created = StreamController<int>.broadcast(
        onCancel: () {
          if (!created.hasListener &&
              identical(_hotCcControllers[address], created)) {
            _hotCcControllers.remove(address);
            created.close();
          }
        },
      );
      return created;
    });
    yield* controller.stream;
  }

  void ingestIncomingUpdates(Map<String, dynamic> updates) {
    if (updates.isEmpty) return;

    bool hasChanges = false;

    final ccs = updates['ccs'] as Map<String, int>?;
    if (ccs != null && ccs.isNotEmpty) {
      if (_applyCcUpdates(ccs)) hasChanges = true;
    }

    final controllers = updates['controllers'] as Map<String, int>?;
    if (controllers != null && _applyCcUpdates(controllers)) hasChanges = true;

    final notes = updates['notes'] as Map<int, List<int>>?;
    if (notes != null) {
      _hotNoteStates.clear();
      for (final entry in notes.entries) {
        _hotNoteStates[entry.key] = entry.value.toSet();
      }
      hasChanges = true;
    }

    final buttons = updates['buttons'] as Map<String, bool>?;
    if (buttons != null && buttons.isNotEmpty) {
      _hotButtonStates.addAll(buttons);
      hasChanges = true;
    }

    if (!hasChanges) return;

    if (!(_pendingIncomingPublishTimer?.isActive ?? false)) {
      _pendingIncomingPublishTimer = Timer(
        _incomingStatePublishInterval,
        _publishState,
      );
    }
  }

  void injectState(ControlState presetState) {
    _hotNoteStates.clear();
    _hotButtonStates.clear();

    for (final entry in presetState.noteStates.entries) {
      _hotNoteStates[entry.key] = Set.from(entry.value);
    }
    _hotButtonStates.addAll(presetState.buttonStates);

    _hotCcState.clear();
    for (final entry in presetState.ccValues.entries) {
      _hotCcState[entry.key] = entry.value;
      _pendingCcUpdates.add(entry.key);
    }

    _publishState();
  }

  void updateCC(String address, int value) {
    if (!_applySingleCcUpdate(address, value)) return;
    _publishState();
  }

  void updateMultipleCCs(Map<String, int> updates) {
    if (updates.isEmpty) return;
    if (_applyCcUpdates(updates)) {
      _publishState();
    }
  }

  bool _applyCcUpdates(Map<String, int> updates) {
    bool hasChanges = false;
    for (final entry in updates.entries) {
      if (_applySingleCcUpdate(entry.key, entry.value)) {
        hasChanges = true;
      }
    }
    return hasChanges;
  }

  bool _applySingleCcUpdate(String address, int value) {
    if (_hotCcState[address] == value) return false;

    _hotCcState[address] = value;
    _pendingCcUpdates.add(address);
    return true;
  }

  void _publishState() {
    _pendingIncomingPublishTimer?.cancel();

    // Publish pending individual CC updates
    for (final address in _pendingCcUpdates) {
      _hotCcControllers[address]?.add(_hotCcState[address]!);
    }
    _pendingCcUpdates.clear();

    _stateVersion++;
    state = ControlState.raw(
      version: _stateVersion,
      ccValues: _hotCcState,
      noteStates: _hotNoteStates,
      buttonStates: _hotButtonStates,
    );
  }
}

final controlStateProvider =
    NotifierProvider<ControlStateNotifier, ControlState>(
      ControlStateNotifier.new,
    );

/// Single-layer StreamProvider for per-CC hot values.
/// Eliminates the previous intermediate StreamProvider wrapper.
final hotCcValueProvider = StreamProvider.autoDispose.family<int, String>((
  ref,
  address,
) {
  final notifier = ref.watch(controlStateProvider.notifier);
  return notifier.watchHotCc(address);
});

final midiStatusProvider = Provider<MidiStatus>((ref) {
  final connectionState = ref.watch(connectedMidiDeviceProvider);
  final devices = ref.watch(
    midiDevicesProvider.select(
      (asyncVal) => asyncVal.value ?? const <MidiDevice>[],
    ),
  );
  final usbState = ref.watch(usbConnectionStateProvider);
  final usbMode = ref.watch(usbModeProvider);
  final usbHostConnected = ref.watch(usbHostConnectedStateProvider);
  final manualSelection = ref.watch(manualPortSelectionProvider);

  return resolveMidiStatus(
    connectionState: connectionState,
    devices: devices,
    usbState: usbState,
    usbMode: usbMode,
    usbHostConnected: usbHostConnected,
    manualSelection: manualSelection,
  );
});

MidiStatus resolveMidiStatus({
  required MidiConnectionState connectionState,
  required List<MidiDevice> devices,
  required String usbState,
  required UsbMode usbMode,
  required bool usbHostConnected,
  required bool manualSelection,
}) {
  if (connectionState.isConnectionLost) {
    return MidiStatus.connectionLost;
  }

  if (connectionState.connectedDevice != null) {
    if (usbMode == UsbMode.peripheral) {
      // If we are in peripheral mode and connected to the host port,
      // or if the native layer has confirmed an active data link.
      if (usbHostConnected ||
          isPeripheralPort(connectionState.connectedDevice!)) {
        return MidiStatus.usbHostConnected;
      }
    }
    return MidiStatus.connected;
  }

  if (usbMode == UsbMode.peripheral && usbHostConnected) {
    return MidiStatus.usbHostAwaitingPort;
  }

  // USB mode remains the top-level readiness state while the host link is
  // being negotiated, but once a device is actually connected we surface that
  // higher-level connection state instead of staying on READY.
  if (usbMode == UsbMode.peripheral && usbState == 'AVAILABLE') {
    return MidiStatus.usbActive;
  }

  // Strict UX semantics: host link events alone do not imply data flow.
  // UI remains READY until real MIDI payloads are observed.
  if (usbMode == UsbMode.peripheral && usbState == 'HOST_CONNECTED') {
    return MidiStatus.usbActive;
  }

  final visibleDevices = manualSelection
      ? devices
      : devices.where((device) => !device.name.startsWith('Virtual'));

  if (visibleDevices.isNotEmpty) {
    return MidiStatus.available;
  }

  return MidiStatus.disconnected;
}
