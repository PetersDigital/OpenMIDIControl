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
import '../core/models/sysex7_frame.dart';
import '../core/models/ump_stream_frame.dart';
import '../core/protocol/hui/hui_header_session.dart';
import '../core/protocol/midi_ci/midi_ci_codec.dart';
import '../core/protocol/midi_ci/midi_ci_discovery_session.dart';
import '../core/protocol/ump/ump_endpoint_session.dart';
import '../core/protocol/surface_detector.dart';
import '../core/protocol/mcu/mcu_codec.dart';
import '../core/protocol/mcu/mcu_protocol_node.dart';
import '../core/router/midi_router.dart';
import '../core/router/nodes/native_transport_sink_node.dart';
import '../core/router/nodes/split_node.dart';
import '../core/router/nodes/ui_state_sink_node.dart';
import 'midi_settings_state.dart'
    show manualPortSelectionProvider, usbModeProvider, UsbMode;

typedef MidiRouteStatus = ({
  String transport,
  bool isUmp,
  UmpMidiProtocol protocol,
  UmpMidiProtocol? peerProtocol,
  UmpDiscoveryStatus? discovery,
  String? endpointName,
  int? functionBlockCount,
});

class _LazyMidiEventList extends ListBase<MidiEvent> {
  final Int64List _data;
  final int _stride;
  final String _sourceId;
  final List<MidiEvent?> _cache;

  _LazyMidiEventList(this._data, this._stride, int count, this._sourceId)
    : _cache = List<MidiEvent?>.filled(count, null, growable: false);

  static _LazyMidiEventList? decode(Int64List data) {
    if (data.isEmpty) return null;
    final header = data[0];
    if (header == -2) {
      if (data.length < 3 || data[1] <= 0) return null;
      final count = data[2];
      if (count <= 0 ||
          (data.length - 3) % 3 != 0 ||
          count != (data.length - 3) ~/ 3) {
        return null;
      }
      for (var i = 3; i < data.length; i += 3) {
        final word0 = data[i];
        final word1 = data[i + 1];
        if (word0 < 0 ||
            word0 > 0xFFFFFFFF ||
            word1 < 0 ||
            word1 > 0xFFFFFFFF) {
          return null;
        }
        final type = word0 >>> 28;
        if (type != 4 && (type != 2 || word1 != 0)) return null;
      }
      return _LazyMidiEventList(data, 3, count, 'android:${data[1]}');
    }
    if (header <= 0 || header.isOdd || header >= data.length) return null;
    return _LazyMidiEventList(data, 2, header ~/ 2, 'unknown');
  }

  @override
  int get length => _cache.length;

  @override
  set length(int newLength) =>
      throw UnsupportedError('Cannot modify _LazyMidiEventList');

  @override
  MidiEvent operator [](int index) {
    if (index < 0 || index >= length) throw RangeError.index(index, this);

    final cached = _cache[index];
    if (cached != null) {
      return cached;
    }

    final isV2 = _stride == 3;
    final i = (isV2 ? 3 : 1) + index * _stride;
    final word0 = _data[i];
    final timestampNs = isV2 ? _data[i + 2] : null;
    final event = MidiEvent(
      word0,
      timestampNs == null ? _data[i + 1] : timestampNs ~/ 1000000,
      timestampNs: timestampNs,
      umpWord1: isV2 && word0 >>> 28 == 4 ? _data[i + 1] : null,
      sourceId: _sourceId,
    );
    _cache[index] = event;
    return event;
  }

  @override
  void operator []=(int index, MidiEvent value) {
    throw UnsupportedError('Cannot modify _LazyMidiEventList');
  }
}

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

  final _mcuIngress = MidiRouter();
  final _mcuFeedback = StreamController<McuFeedback>.broadcast();
  final _mcuRouteChanges = StreamController<bool>.broadcast();
  final _mcuStatusChanges = StreamController<McuSessionStatus>.broadcast();
  McuSessionStatus _mcuStatus = McuSessionStatus.disconnected;
  final _mcuFaders = <int, int>{};
  final _mcuLamps = <int, McuLampState>{};
  final _mcuTimeDigits = <int, int>{};
  final _mcuVPotRings = <int, McuVPotRingFeedback>{};
  final _heldMcuGestures = <McuActionPayload, _HeldMcuGesture>{};
  McuProtocolNode? _mcuProtocol;
  int _mcuSessionRequest = 0;
  bool _mcuModeRequested = false;
  bool _huiModeRequested = false;
  bool _autoModeRequested = false;
  int _autoRouteRequest = 0;
  SurfaceDetector? _surfaceDetector;
  DetectedSurface _appliedSurface = DetectedSurface.generic;
  Timer? _huiSilenceTimer;
  int _huiSessionRequest = 0;
  HuiHeaderSession? _huiHeader;
  final _huiHeaderChanges = StreamController<int?>.broadcast();
  final _huiFaderChanges =
      StreamController<({int strip, int value})?>.broadcast();
  Stream<({int strip, int value})?> get huiFaderChanges =>
      _huiFaderChanges.stream;

  Stream<int?> get huiHeaderLamps => Stream.multi((listener) {
    final subscription = _huiHeaderChanges.stream.listen(
      listener.addSync,
      onDone: listener.closeSync,
    );
    listener.onCancel = subscription.cancel;
    listener.addSync(_huiHeader?.lamps);
  });

  Stream<McuFeedback> get mcuFeedback => _mcuFeedback.stream;
  bool get hasMcuRoute => _mcuProtocol != null;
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
  }

  Stream<bool> get mcuRouteChanges => Stream.multi((listener) {
    final subscription = _mcuRouteChanges.stream.listen(
      listener.addSync,
      onDone: listener.closeSync,
    );
    listener.onCancel = subscription.cancel;
    listener.addSync(hasMcuRoute);
  });
  int? mcuFaderValue(int strip) => _mcuFaders[strip];
  int? surfaceFaderValue(int strip) =>
      _huiHeader?.faderValue(strip) ?? mcuFaderValue(strip);
  McuLampState? mcuLampState(int note) => _mcuLamps[note];
  int? mcuTimeDigit(int digit) => _mcuTimeDigits[digit];
  McuVPotRingFeedback? mcuVPotRing(int strip) => _mcuVPotRings[strip];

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

  MidiService({this.useBackgroundWorker = true}) {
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

  void _initStreams() {
    if (!useBackgroundWorker) {
      _incomingFallbackSink = UiStateSinkNode(
        onStateUpdate: _handleStateUpdate,
      );
    }
    final batches = _eventsChannel
        .receiveBroadcastStream(3)
        .map((event) {
          if (!_isDisposed && event is Map<Object?, Object?>) {
            final frame = SysEx7Frame.fromPlatform(event);
            if (frame != null) {
              final midiCi = _midiCiSession;
              if (midiCi != null) {
                final replies = midiCi.receive(
                  frame,
                  _stopwatch.elapsedMicroseconds,
                );
                if (replies.isNotEmpty) {
                  unawaited(_sendMidiCiFrames(midiCi, replies));
                }
              }
              final detector = _surfaceDetector;
              if (detector != null) {
                detector.observeSysEx(frame);
                _applyDetectedSurface(detector);
              }
              final protocol = _mcuProtocol;
              if (protocol != null &&
                  protocol.sourceId == 'android:${frame.generation}' &&
                  protocol.group == frame.group &&
                  McuCodec.isStartupNotification(frame.payload)) {
                _setMcuStatus(McuSessionStatus.hostResponding);
              }
              _sysEx7Controller.add(frame);
            }
            final streamFrame = UmpStreamFrame.fromPlatform(event);
            if (streamFrame != null) {
              _observeUmpEndpoint(streamFrame);
              _umpStreamController.add(streamFrame);
            }
          }
          return event;
        })
        .where((event) => event is Int64List)
        .map((event) => _LazyMidiEventList.decode(event as Int64List))
        .where((batch) => batch != null)
        .cast<_LazyMidiEventList>()
        .asBroadcastStream(onCancel: (subscription) => subscription.cancel());

    midiEventsStream = batches;
    _rawStreamSubscription = batches.listen((batch) {
      if (!_hostLinkConfirmed) {
        _hostLinkConfirmed = true;
        _hostConnectionController.add(true);
      }

      final detector = _surfaceDetector;
      if (detector != null && detector.sourceId == batch._sourceId) {
        _observeAutoVoice(detector, batch);
      }
      if (_mcuProtocol?.sourceId == batch._sourceId) {
        _mcuIngress.process('protocol', batch);
      } else if (_huiHeader case final header?
          when header.sourceId == batch._sourceId) {
        _dispatchHuiIncoming(header, batch);
      } else {
        _dispatchGenericIncoming(batch);
      }
    });
  }

  void _dispatchHuiIncoming(HuiHeaderSession header, List<MidiEvent> batch) {
    List<MidiEvent>? generic;
    final previous = header.lamps;
    for (final event in batch) {
      if (!header.consumeFader(event, _publishHuiFader) &&
          !header.consume(event) &&
          !(_surfaceDetector?.isPing(event) ?? false)) {
        (generic ??= []).add(event);
      }
    }
    if (header.lamps != previous) _huiHeaderChanges.add(header.lamps);
    if (generic != null) _dispatchGenericIncoming(generic);
  }

  void _publishHuiFader(int strip, int value) {
    _huiFaderChanges.add((strip: strip, value: value));
  }

  void _dispatchGenericIncoming(List<MidiEvent> events) {
    final fallback = _incomingFallbackSink;
    if (fallback != null) {
      fallback.execute(events);
      return;
    }
    final batch = events is _LazyMidiEventList ? events._data : events;
    if (_workerSendPort case final worker?) {
      _sendIncomingToWorker(worker, batch);
    } else {
      if (_queuedEvents.length >= _maxQueuedBatches) {
        _queuedEvents.removeAt(0);
      }
      _queuedEvents.add(batch);
    }
  }

  void _sendIncomingToWorker(SendPort worker, Object batch) {
    worker.send(
      batch is Int64List ? TransferableTypedData.fromList([batch]) : batch,
    );
  }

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
      final hadHui = _appliedSurface == DetectedSurface.hui;
      final generation = _surfaceDetector?.generation;
      dropAutoRoute();
      stopMcuSession();
      stopHuiSession();
      if (hadHui && generation != null) {
        await _configureAutoHui(false, generation);
      }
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
    _huiSilenceTimer?.cancel();
    _huiSilenceTimer = null;
    _surfaceDetector = null;
    _appliedSurface = DetectedSurface.generic;
  }

  void _observeAutoVoice(SurfaceDetector detector, List<MidiEvent> batch) {
    var receivedPing = false;
    for (final event in batch) {
      if (detector.observeVoice(event)) receivedPing = true;
    }
    if (!receivedPing) return;
    _applyDetectedSurface(detector);
    if (detector.surface == DetectedSurface.hui) {
      _huiSilenceTimer?.cancel();
      _huiSilenceTimer = Timer(SurfaceDetector.huiSilence, () {
        if (!identical(_surfaceDetector, detector)) return;
        detector.expireHui();
        _applyDetectedSurface(detector);
      });
    }
  }

  void _applyDetectedSurface(SurfaceDetector detector) {
    final next = detector.surface;
    final previous = _appliedSurface;
    if (next == previous) return;
    _appliedSurface = next;
    if (previous == DetectedSurface.hui) {
      _huiSilenceTimer?.cancel();
      stopHuiSession();
      unawaited(_configureAutoHui(false, detector.generation));
    } else if (previous == DetectedSurface.mcu) {
      stopMcuSession();
    }
    switch (next) {
      case DetectedSurface.generic:
        break;
      case DetectedSurface.mcu:
        _bindMcuSession(detector.generation, 0);
        _setMcuStatus(McuSessionStatus.hostResponding);
      case DetectedSurface.hui:
        unawaited(_activateAutoHui(detector));
    }
  }

  Future<void> _activateAutoHui(SurfaceDetector detector) async {
    final enabled = await _configureAutoHui(true, detector.generation);
    if (_isDisposed ||
        !identical(_surfaceDetector, detector) ||
        detector.surface != DetectedSurface.hui) {
      return;
    }
    if (enabled) {
      _huiHeader = HuiHeaderSession(detector.generation);
      _huiHeaderChanges.add(0);
    } else {
      _appliedSurface = DetectedSurface.generic;
    }
  }

  Future<bool> _configureAutoHui(bool enabled, int generation) async {
    try {
      return await _channel.invokeMethod<bool>('setHuiHeartbeatEnabled', {
            'enabled': enabled,
            'generation': generation,
          }) ??
          false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  Future<void> setHuiMode(bool enabled) async {
    if (_isDisposed || _huiModeRequested == enabled) return;
    if (enabled) {
      _mcuModeRequested = false;
      stopMcuSession();
    } else {
      stopHuiSession();
    }
    await _channel.invokeMethod<void>('setHuiHeartbeatEnabled', {
      'enabled': enabled,
    });
    _huiModeRequested = enabled;
    if (enabled && !_isDisposed) await _startHuiSession();
  }

  Future<void> _startHuiSession() async {
    stopHuiSession();
    final request = _huiSessionRequest;
    try {
      final generation = await _channel.invokeMethod<int>(
        'getHuiRouteGeneration',
      );
      if (_isDisposed ||
          !_huiModeRequested ||
          request != _huiSessionRequest ||
          generation == null ||
          generation <= 0) {
        return;
      }
      _huiHeader = HuiHeaderSession(generation);
      _huiHeaderChanges.add(0);
    } on PlatformException {
      return;
    } on MissingPluginException {
      return;
    }
  }

  void stopHuiSession({bool releaseGestures = true}) {
    _huiSessionRequest++;
    if (_huiHeader != null) {
      if (releaseGestures) {
        for (final target in _heldMcuGestures.keys.toList(growable: false)) {
          endMcuGesture(target, _heldMcuGestures[target]!.owner);
        }
        _heldMcuGestures.clear();
      } else {
        _heldMcuGestures.clear();
      }
      _huiHeader = null;
      _huiHeaderChanges.add(null);
      _huiFaderChanges.add(null);
    }
  }

  Future<bool> tapHuiHeader(int index) async {
    final header = _huiHeader;
    if (header == null) return false;
    final address = HuiHeaderSession.addresses[index];
    try {
      return await _channel.invokeMethod<bool>('tapHuiHeader', {
            'generation': header.generation,
            'zone': address.zone,
            'port': address.port,
          }) ??
          false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  Future<bool> startMcuSession({int group = 0}) async {
    RangeError.checkValueInInterval(group, 0, 15, 'group');
    if (_isDisposed) return false;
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
    final protocol = McuProtocolNode(
      sourceId: 'android:$generation',
      group: group,
      onGenericEvents: _dispatchGenericIncoming,
      onFeedback: (feedback) {
        _setMcuStatus(McuSessionStatus.hostResponding);
        switch (feedback) {
          case McuFaderFeedback(:final strip, :final value):
            _mcuFaders[strip] = value;
          case McuLampFeedback(:final note, :final state):
            _mcuLamps[note] = state;
          case McuTimeDigitFeedback(:final digit, :final value):
            _mcuTimeDigits[digit] = value;
          case McuVPotRingFeedback(:final strip):
            _mcuVPotRings[strip] = feedback;
        }
        _mcuFeedback.add(feedback);
      },
    );
    _mcuIngress.addNode('protocol', protocol);
    outgoingRouter.addNode(
      'mcuNativeSink',
      NativeTransportSinkNode(
        channel: _channel,
        mcuGeneration: generation,
        // Keep releases ordered before a native port disconnect or rebind.
        useBackgroundWorker: false,
      ),
    );
    _mcuProtocol = protocol;
    _setMcuStatus(McuSessionStatus.awaitingFeedback);
    _mcuRouteChanges.add(true);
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
    if (releaseGestures) {
      for (final target in _heldMcuGestures.keys.toList(growable: false)) {
        endMcuGesture(target, _heldMcuGestures[target]!.owner);
      }
    }
    _heldMcuGestures.clear();
    _mcuProtocol = null;
    _setMcuStatus(McuSessionStatus.disconnected);
    _mcuIngress.removeNode('protocol');
    final sink = outgoingRouter.getNode('mcuNativeSink');
    if (sink is NativeTransportSinkNode) sink.dispose();
    outgoingRouter.removeNode('mcuNativeSink');
    _mcuFaders.clear();
    _mcuLamps.clear();
    _mcuTimeDigits.clear();
    _mcuVPotRings.clear();
    if (hadRoute) _mcuRouteChanges.add(false);
  }

  void _sendHuiFaderTouch(int generation, int strip, {required bool touched}) {
    unawaited(
      _channel
          .invokeMethod<bool>('sendHuiFaderTouch', {
            'generation': generation,
            'strip': strip,
            'touched': touched,
          })
          .catchError((Object _) => false),
    );
  }

  void _sendHuiFaderMove(int generation, int strip, int value) {
    unawaited(
      _channel
          .invokeMethod<bool>('sendHuiFaderMove', {
            'generation': generation,
            'strip': strip,
            'value': value,
          })
          .catchError((Object _) => false),
    );
  }

  bool beginMcuGesture(McuActionPayload target, Object owner) {
    if (_heldMcuGestures.containsKey(target)) return false;
    if (hasMcuRoute) {
      _heldMcuGestures[target] = _HeldMcuGesture(owner);
      sendMcuSwitch(target, pressed: true);
      return true;
    }
    final header = _huiHeader;
    final strip = target.strip;
    if (header != null &&
        target.target == McuTarget.fader &&
        strip != null &&
        strip < 8) {
      _heldMcuGestures[target] = _HeldMcuGesture(owner);
      _sendHuiFaderTouch(header.generation, strip, touched: true);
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
    final gesture = _heldMcuGestures[target];
    if (gesture == null || !identical(gesture.owner, owner)) return;
    gesture.position = value;
    if (hasMcuRoute) {
      if (!isFinal) sendMcuFader(target.strip!, value);
      return;
    }
    if (_huiHeader case final header? when !isFinal) {
      _sendHuiFaderMove(header.generation, target.strip!, value);
    }
  }

  void endMcuGesture(McuActionPayload target, Object owner) {
    final gesture = _heldMcuGestures[target];
    if (gesture == null || !identical(gesture.owner, owner)) return;
    _heldMcuGestures.remove(target);
    if (hasMcuRoute) {
      if (gesture.position case final position?) {
        sendMcuFader(target.strip!, position, isFinal: true);
      }
      sendMcuSwitch(target, pressed: false);
      return;
    }
    if (_huiHeader case final header?) {
      final strip = target.strip!;
      if (gesture.position case final position?) {
        _sendHuiFaderMove(header.generation, strip, position);
      }
      _sendHuiFaderTouch(header.generation, strip, touched: false);
    }
  }

  void sendMcuSwitch(McuActionPayload target, {required bool pressed}) {
    if (_mcuProtocol case final protocol?) {
      outgoingRouter.processSingle(
        'mcuNativeSink',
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
    if (_mcuProtocol case final protocol?) {
      final timestamp = _stopwatch.elapsedMilliseconds;
      outgoingRouter.process('mcuNativeSink', [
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
    if (_mcuProtocol case final protocol?) {
      outgoingRouter.processSingle(
        'mcuNativeSink',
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
    if (_mcuProtocol case final protocol?) {
      outgoingRouter.process(
        'mcuNativeSink',
        McuCodec.vPotTurn(
          strip,
          delta,
          timestamp: _stopwatch.elapsedMilliseconds,
          group: protocol.group,
        ),
      );
    }
  }

  Future<void> _initWorker() async {
    if (_isDisposed) return;
    _workerReceivePortSubscription = _workerReceivePort.listen((message) {
      if (_isDisposed) return;
      if (message is SendPort) {
        _workerSendPort = message;
        if (_isPaused) {
          _workerSendPort!.send(('set_paused', true));
        }
        if (_queuedEvents.isNotEmpty) {
          for (final e in _queuedEvents) {
            _sendIncomingToWorker(message, e);
          }
          _queuedEvents.clear();
        }
      } else if (message is (String, dynamic)) {
        final type = message.$1;
        final payload = message.$2;

        if (type == 'state_update') {
          _handleStateUpdate(payload as Map<String, dynamic>);
        }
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
  }

  void _setupRouters() {
    // Add default root nodes for the DAG to process from
    outgoingRouter.addNode('source', SplitNode());

    // Set up the NativeTransportSinkNode here
    outgoingRouter.addNode(
      'nativeSink',
      NativeTransportSinkNode(
        channel: _channel,
        useBackgroundWorker: useBackgroundWorker,
      ),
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
    outgoingRouter.addEdge('source', 'nativeSink');
    outgoingRouter.addEdge('source', 'uiSyncSink');
  }

  void dispose() {
    if (_autoModeRequested) {
      unawaited(setAutoMode(false));
    }
    if (_huiModeRequested) {
      unawaited(setHuiMode(false).catchError((Object _) {}));
    }
    _isDisposed = true;
    dropMidiRouteStatus();
    dropMidiCiSession();
    stopMcuSession();
    stopHuiSession();
    _huiHeaderChanges.close();
    _huiFaderChanges.close();
    _mcuFeedback.close();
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

    final nativeSink = outgoingRouter.getNode('nativeSink');
    if (nativeSink is NativeTransportSinkNode) {
      nativeSink.dispose();
    }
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
    stopMcuSession();
    stopHuiSession();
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
        if (_huiModeRequested) await _startHuiSession();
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
    stopMcuSession();
    stopHuiSession();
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
    final value = pressed ? 127 : 0;
    switch (payload) {
      case CcPayload(:final channel, :final cc, :final highResolution):
        if (channel < 0 || channel > 15 || cc < 0 || cc > 127) return;
        if (highResolution && cc < 32) {
          _sendHighResolutionCcPair(
            cc,
            pressed ? 16383 : 0,
            channel,
            'nativeSink',
            acceptFeedback: true,
          );
        } else {
          outgoingRouter.processSingle(
            'nativeSink',
            _voiceEvent(0xB0 | channel, cc, value, true, acceptFeedback: true),
          );
        }
      case NotePayload(:final channel, :final note):
        if (channel < 0 || channel > 15 || note < 0 || note > 127) return;
        final status = (pressed ? 0x90 : 0x80) | channel;
        outgoingRouter.processSingle(
          'nativeSink',
          _voiceEvent(status, note, value, true, acceptFeedback: true),
        );
      default:
        break;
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
      outgoingRouter.processSingle('nativeSink', events.single);
    } else {
      outgoingRouter.process('nativeSink', events);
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
            service.stopMcuSession(releaseGestures: false);
            service.stopHuiSession(releaseGestures: false);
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
            service.stopMcuSession(releaseGestures: false);
            service.stopHuiSession(releaseGestures: false);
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

void _midiWorkerEntryPoint(SendPort mainSendPort) {
  final receivePort = ReceivePort();
  mainSendPort.send(receivePort.sendPort);

  final incomingRouter = MidiRouter();
  final uiStateSink = UiStateSinkNode(
    useTimerOnly: true,
    onStateUpdate: (batchUpdates) {
      if (batchUpdates.isNotEmpty) {
        mainSendPort.send(('state_update', batchUpdates));
      }
    },
  );
  incomingRouter.addNode('source', SplitNode());
  incomingRouter.addNode('uiStateSink', uiStateSink);
  incomingRouter.addEdge('source', 'uiStateSink');

  receivePort.listen((message) {
    if (message is (String, dynamic) && message.$1 == 'set_paused') {
      uiStateSink.setPaused(message.$2 as bool);
      return;
    }
    if (message is List<MidiEvent>) {
      incomingRouter.process('source', message);
      return;
    }
    final Int64List? data = switch (message) {
      TransferableTypedData ttd => ttd.materialize().asInt64List(),
      Int64List list => list,
      _ => null,
    };
    if (data != null) {
      final events = _LazyMidiEventList.decode(data);
      if (events != null) incomingRouter.process('source', events);
    }
  });
}
