// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/transport/network_midi2/network_midi2_codec.dart';
import '../core/transport/network_midi2/network_midi2_port.dart';
import '../core/transport/network_midi2/network_midi2_session.dart';
import 'midi_service.dart';

typedef NetworkMidi2Lan = ({int id, String address, bool wifi});
typedef NetworkMidi2Peer = ({
  String key,
  String name,
  String? productInstanceId,
  List<String> addresses,
  int port,
});

typedef NetworkMidi2ConnectionState = ({
  NetworkMidi2Lan? lan,
  List<NetworkMidi2Peer> peers,
  NetworkMidi2PortStatus? session,
  int? localPort,
  bool browsing,
  bool hosting,
  String? advertisedInstance,
  bool requested,
  String? rememberedHost,
  String? connectedPeerKey,
  String? error,
  int backgroundKeepAliveMinutes,
});

enum NetworkMidi2ConnectionPhase {
  disconnected,
  offline,
  lookingForHost,
  connecting,
  waitingForApproval,
  hosting,
  connected,
  reconnecting,
  declined,
  authenticationRequired,
  unexpectedPeer,
}

extension NetworkMidi2ConnectionPhaseView on NetworkMidi2ConnectionState {
  NetworkMidi2ConnectionPhase get phase {
    if (lan == null) return NetworkMidi2ConnectionPhase.offline;
    if (!requested) return NetworkMidi2ConnectionPhase.disconnected;
    return switch (session?.state) {
      NetworkMidi2State.established => NetworkMidi2ConnectionPhase.connected,
      NetworkMidi2State.waitingForApproval =>
        NetworkMidi2ConnectionPhase.waitingForApproval,
      _ when hosting => NetworkMidi2ConnectionPhase.hosting,
      NetworkMidi2State.inviting => NetworkMidi2ConnectionPhase.connecting,
      NetworkMidi2State.closed ||
      NetworkMidi2State.closing => switch (session?.end) {
        NetworkMidi2End.timeout ||
        NetworkMidi2End.peerClose => NetworkMidi2ConnectionPhase.reconnecting,
        NetworkMidi2End.declined => NetworkMidi2ConnectionPhase.declined,
        NetworkMidi2End.authenticationRequired =>
          NetworkMidi2ConnectionPhase.authenticationRequired,
        NetworkMidi2End.unexpectedPeer =>
          NetworkMidi2ConnectionPhase.unexpectedPeer,
        _ => NetworkMidi2ConnectionPhase.lookingForHost,
      },
      _ when localPort != null => NetworkMidi2ConnectionPhase.connecting,
      _ => NetworkMidi2ConnectionPhase.lookingForHost,
    };
  }
}

final networkMidi2ControllerProvider =
    Provider<NetworkMidi2ConnectionController>((ref) {
      final controller = NetworkMidi2ConnectionController(
        ref.watch(midiServiceProvider),
      );
      ref.onDispose(controller.dispose);
      return controller;
    });

final networkMidi2ConnectionProvider =
    StreamProvider.autoDispose<NetworkMidi2ConnectionState>(
      (ref) => ref.watch(networkMidi2ControllerProvider).watch(),
    );

typedef _ConnectionTarget = ({
  bool hosting,
  String? host,
  int? port,
  String? peerKey,
  String? productInstanceId,
  String? name,
});

typedef _Binding = ({NetworkMidi2Lan lan, String? address, int? port});

/// Owns Android discovery and user connection intent. Only the transport
/// worker handles UDP. Intent survives changes to the foreground LAN.
final class NetworkMidi2ConnectionController {
  NetworkMidi2ConnectionController(this._service) {
    _nativeEvents = _events.receiveBroadcastStream().listen(
      _onNativeEvent,
      onError: (Object error) => _report(_describe(error)),
    );
    _sessionEvents = _service.watchNetworkMidiRoute().listen(_onSession);
    _transportErrors = _service.networkMidiErrors.listen((error) {
      _report(error);
      _retryBinding();
    });
    _preferences = SharedPreferences.getInstance();
    _restored = _restoreHost();
    unawaited(_restoreKeepAlive());
  }

  /// Minutes the phone keeps a live session after the app is left; 0 is Off.
  static const backgroundKeepAliveChoices = [0, 5, 15, 30, 60];
  static const defaultBackgroundKeepAliveMinutes = 15;
  static const _keepAliveKey = 'network_midi2_background_keep_alive_minutes_v1';

  static const _channelName = 'com.petersdigital.openmidicontrol/network_midi2';
  static const _native = MethodChannel(_channelName);
  static const _events = EventChannel('${_channelName}_events');
  static const _identityKey = 'network_midi2_product_instance_v1';
  static const _hostKey = 'network_midi2_host_v1';

  /// The phone's last UDP port. Windows names the DAW's endpoint after it, so
  /// keeping it lets the DAW find the same port after a reconnect.
  static const _localPortKey = 'network_midi2_local_port_v1';
  final MidiService _service;
  final _changes = StreamController<NetworkMidi2ConnectionState>.broadcast();
  final _peers = <String, NetworkMidi2Peer>{};
  late final StreamSubscription<dynamic> _nativeEvents;
  late final StreamSubscription<NetworkMidi2PortStatus?> _sessionEvents;
  late final StreamSubscription<String> _transportErrors;
  late final Future<SharedPreferences> _preferences;
  late final Future<void> _restored;
  Future<void> _writes = Future.value();
  Future<void> _work = Future.value();
  Future<NetworkMidi2Identity>? _identity;
  NetworkMidi2Lan? _lan;
  NetworkMidi2PortStatus? _session;
  _ConnectionTarget? _target;
  _ConnectionTarget? _remembered;
  _Binding? _bound;
  NetworkMidi2Lan? _discoveryLan;
  int? _localPort;
  String? _instance;
  String? _error;
  int _revision = 0;
  int _advertisement = 0;
  bool _refreshHost = false;
  bool _advertising = false;
  bool _browsing = false;
  bool _browseRequested = false;
  bool _background = false;

  /// Away from the app while the phone still holds the session.
  bool _keptAlive = false;
  int _keepAliveMinutes = defaultBackgroundKeepAliveMinutes;
  bool _disposed = false;
  bool _forceRebind = false;
  Timer? _bindingRetry;
  (int?, bool)? _lockRequest;

  NetworkMidi2ConnectionState get state => (
    lan: _lan,
    peers: List.unmodifiable(_peers.values),
    session: _session,
    localPort: _localPort,
    browsing: _browsing,
    hosting: _target?.hosting == true,
    advertisedInstance: _instance,
    requested: _target != null,
    rememberedHost: _remembered?.name,
    connectedPeerKey: _connectedPeerKey,
    error: _error,
    backgroundKeepAliveMinutes: _keepAliveMinutes,
  );

  Stream<NetworkMidi2ConnectionState> watch() => Stream.multi((listener) {
    final subscription = _changes.stream.listen(
      listener.addSync,
      onDone: listener.closeSync,
    );
    listener.onCancel = subscription.cancel;
    listener.addSync(state);
  });

  void setBrowsing(bool enabled) {
    if (_browseRequested == enabled || _disposed) return;
    _browseRequested = enabled;
    unawaited(_schedule());
  }

  bool _forceDiscoveryRestart = false;

  /// Restarts DNS-SD peer discovery on the active LAN.
  void refreshDiscovery() {
    if (_disposed) return;
    _browseRequested = true;
    _forceDiscoveryRestart = true;
    unawaited(_schedule());
  }

  Future<void> host() => _setTarget((
    hosting: true,
    host: null,
    port: null,
    peerKey: null,
    productInstanceId: null,
    name: null,
  ));

  Future<void> connectManual(String address, int port) async {
    final host = address.trim();
    if (!_validHost(host)) {
      throw const FormatException('Enter an IPv4 address or a host name.');
    }
    if (!_validPort(port)) {
      throw const FormatException('Enter a port from 1 to 65535.');
    }
    await _setTarget((
      hosting: false,
      host: host,
      port: port,
      peerKey: null,
      productInstanceId: null,
      name: host,
    ));
  }

  Future<void> connectPeer(NetworkMidi2Peer peer) async {
    if (peer.key == _connectedPeerKey) return;
    if (peer.addresses.isEmpty) {
      throw const FormatException('This peer has no IPv4 address.');
    }
    await _setTarget((
      hosting: false,
      host: null,
      port: null,
      peerKey: peer.key,
      productInstanceId: peer.productInstanceId,
      name: peer.name,
    ));
  }

  Future<void> stop() => _setTarget(null);

  /// Sets how long a live session outlasts leaving the app, then saves it.
  Future<void> setBackgroundKeepAlive(int minutes) async {
    if (!backgroundKeepAliveChoices.contains(minutes)) {
      throw ArgumentError.value(minutes, 'minutes');
    }
    _keepAliveMinutes = minutes;
    _notify();
    _pushKeepAlive();
    final prefs = await _preferences;
    if (!await prefs.setInt(_keepAliveKey, minutes)) {
      _report('Could not save the background connection limit.');
    }
  }

  Future<void> _restoreKeepAlive() async {
    try {
      final saved = (await _preferences).get(_keepAliveKey);
      if (_disposed) return;
      if (saved is int && backgroundKeepAliveChoices.contains(saved)) {
        _keepAliveMinutes = saved;
        _notify();
      }
    } on Object {
      // The default limit applies.
    }
    if (!_disposed) _pushKeepAlive();
  }

  void _pushKeepAlive() {
    unawaited(
      _native
          .invokeMethod<void>('setBackgroundKeepAlive', {
            'minutes': _keepAliveMinutes,
          })
          .catchError((Object _) {}),
    );
  }

  Future<void> resumeHost() async {
    if (_remembered case final host?) await _setTarget(host);
  }

  void decideInvitation(bool approve) =>
      _service.decideNetworkMidiInvitation(approve);

  Future<void> _setTarget(_ConnectionTarget? value) async {
    await _restored;
    if (_disposed) return;
    _target = value;
    if (value != null && !value.hosting) _remembered = value;
    _error = null;
    _forceRebind = true;
    _cancelBindingRetry();
    _notify();
    final save = _saveHost(enabled: value != null && !value.hosting);
    await _schedule();
    await save;
  }

  static bool _validHost(String host) =>
      host.isNotEmpty && !host.contains(RegExp(r'[\s/:]'));

  static bool _validPort(int? port) =>
      port != null && port >= 1 && port <= 65535;

  Future<void> _restoreHost() async {
    try {
      final prefs = await _preferences;
      if (_disposed) return;
      final saved = prefs.get(_hostKey);
      if (saved is! List ||
          saved.isEmpty ||
          saved.any((item) => item is! String)) {
        return;
      }
      final enabled = saved.first;
      if (enabled != 'on' && enabled != 'paused') return;
      _remembered = switch (saved) {
        [_, 'peer', final key, final product, final name]
            when key.isNotEmpty && name.isNotEmpty =>
          (
            hosting: false,
            host: null,
            port: null,
            peerKey: key,
            productInstanceId: product.isEmpty ? null : product,
            name: name,
          ),
        [_, 'address', final host, final port]
            when _validHost(host) && _validPort(int.tryParse(port)) =>
          (
            hosting: false,
            host: host,
            port: int.parse(port),
            peerKey: null,
            productInstanceId: null,
            name: host,
          ),
        _ => null,
      };
      if (enabled == 'on') {
        _target = _remembered;
        unawaited(_schedule());
      }
      _notify();
    } on Object {
      _report('Could not load the remembered Network MIDI host.');
    }
  }

  Future<void> _saveHost({required bool enabled}) {
    final host = _remembered;
    if (host == null) return Future.value();
    final saved = [
      enabled ? 'on' : 'paused',
      if (host.peerKey case final key?) ...[
        'peer',
        key,
        host.productInstanceId ?? '',
        host.name!,
      ] else ...[
        'address',
        host.host!,
        host.port.toString(),
      ],
    ];
    return _writes = _writes.then((_) async {
      try {
        final prefs = await _preferences;
        if (!await prefs.setStringList(_hostKey, saved)) {
          _report('Could not save the remembered Network MIDI host.');
        }
      } on Object {
        _report('Could not save the remembered Network MIDI host.');
      }
    });
  }

  Future<void> _schedule() {
    if (_disposed) return Future.value();
    final revision = ++_revision;
    final next = _work.then((_) async {
      if (!_current(revision)) return;
      try {
        await _reconcile(revision);
      } on Object catch (error) {
        if (_current(revision)) {
          _report(_describe(error));
          _retryBinding();
        }
      }
    });
    _work = next;
    return next;
  }

  void _retryBinding() {
    if (_disposed ||
        _background ||
        _lan == null ||
        _target?.hosting != false ||
        _bindingRetry != null) {
      return;
    }
    _bindingRetry = Timer(const Duration(seconds: 5), () {
      _bindingRetry = null;
      _forceRebind = true;
      unawaited(_schedule());
    });
  }

  void _cancelBindingRetry() {
    _bindingRetry?.cancel();
    _bindingRetry = null;
  }

  bool _current(int revision) => !_disposed && revision == _revision;

  Future<void> _reconcile(int revision) async {
    final lan = _lan;
    final target = _target;
    final shouldBrowse =
        !_background &&
        lan != null &&
        (_browseRequested || target?.peerKey != null);
    if (_discoveryLan != null &&
        (!shouldBrowse || _discoveryLan != lan || _forceDiscoveryRestart)) {
      _forceDiscoveryRestart = false;
      await _native.invokeMethod<void>('stopDiscovery');
      _discoveryLan = null;
      _browsing = false;
      _peers.clear();
      if (!_disposed) _changes.add(state);
    } else if (_discoveryLan == null) {
      _forceDiscoveryRestart = false;
    }
    if (!_current(revision)) return;
    if (shouldBrowse && _discoveryLan == null) {
      try {
        await _native.invokeMethod<void>('startDiscovery', {
          'networkId': lan.id,
        });
        _discoveryLan = lan;
      } on PlatformException {
        if (_current(revision)) {
          _report('Discovery unavailable. You can enter an address manually.');
        }
      }
    }
    if (!_current(revision)) return;
    if (_forceRebind) {
      _forceRebind = false;
      await _closeBinding();
      if (!_current(revision)) return;
    }
    if (_background && (_keptAlive || _retainsClientSession)) return;
    if (_background || lan == null || target == null) {
      await _closeBinding();
      return;
    }

    final peer = _selectedPeer(target);
    if (!target.hosting && target.host == null && peer == null) {
      // Losing only the announcement must not interrupt an active UDP session.
      if (_bound?.lan != lan) await _closeBinding();
      return;
    }
    final rawAddress = target.host ?? peer?.addresses.firstOrNull;
    final port = target.port ?? peer?.port;
    if (!target.hosting && (rawAddress == null || port == null)) {
      await _closeBinding();
      _report('The selected peer has no IPv4 address.');
      return;
    }
    final desired = (lan: lan, address: rawAddress, port: port);
    if (_bound == desired && _localPort != null) {
      if (target.hosting && _refreshHost) {
        _refreshHost = false;
        _instance = null;
        await _native.invokeMethod<void>('stopAdvertising');
        if (_current(revision)) await _advertise(lan, _localPort!);
      }
      return;
    }
    await _closeBinding();
    if (!_current(revision)) return;
    final identity = await (_identity ??= _loadIdentity());
    final prefs = await _preferences;
    if (!_current(revision)) return;
    final savedPort = prefs.get(_localPortKey);
    final preferredPort =
        savedPort is int && savedPort > 0 && savedPort <= 0xFFFF
        ? savedPort
        : 0;
    final address = rawAddress == null
        ? null
        : InternetAddress.tryParse(rawAddress)?.type == InternetAddressType.IPv4
        ? rawAddress
        : await _native
              .invokeMethod<String>('resolveHost', {
                'networkId': lan.id,
                'host': rawAddress,
              })
              .timeout(const Duration(seconds: 4));
    if (!_current(revision)) return;
    if (!target.hosting && address == null) {
      _report('The host could not be resolved to an IPv4 address.');
      _retryBinding();
      return;
    }
    _bound = desired;
    try {
      _localPort = await _service.openNetworkMidi((
        identity: identity,
        group: 0,
        bindAddress: lan.address,
        bindPort: preferredPort,
        remoteHost: address,
        remotePort: port,
      ), expectedProductInstanceId: target.productInstanceId);
      if (!_current(revision)) {
        await _closeBinding();
        return;
      }
      final opened = _localPort;
      if (opened != null && opened != preferredPort) {
        unawaited(prefs.setInt(_localPortKey, opened));
      }
      if (target.hosting && _localPort != null) {
        await _advertise(lan, _localPort!);
      }
      _cancelBindingRetry();
      _refreshHost = false;
      _notify();
    } on Object {
      await _closeBinding();
      rethrow;
    }
  }

  NetworkMidi2Peer? _selectedPeer(_ConnectionTarget target) {
    final named = _peers[target.peerKey];
    final product = target.productInstanceId;
    if (product == null) return named;
    if (named?.productInstanceId == product) return named;
    final matches = _peers.values.where(
      (peer) => peer.productInstanceId == product,
    );
    return matches.take(2).length == 1 ? matches.first : null;
  }

  bool get _retainsClientSession =>
      !_forceRebind &&
      _target?.hosting == false &&
      _bound != null &&
      _bound?.lan == _lan &&
      _session?.state == NetworkMidi2State.established;

  String? get _connectedPeerKey {
    if (!_retainsClientSession) return null;
    final binding = _bound!;
    final target = _target!;
    final product = _session?.peer?.productInstanceId;
    final selected = _selectedPeer(target);
    if (selected != null &&
        selected.port == binding.port &&
        selected.addresses.contains(binding.address)) {
      return selected.key;
    }
    final matches = _peers.values.where(
      (peer) =>
          peer.port == binding.port &&
          (peer.addresses.contains(binding.address) ||
              (product != null &&
                  product.isNotEmpty &&
                  peer.productInstanceId == product)),
    );
    return matches.take(2).length == 1 ? matches.first.key : null;
  }

  Future<void> _advertise(NetworkMidi2Lan lan, int port) async {
    final identity = await _identity!;
    final request = ++_advertisement;
    await _native.invokeMethod<void>('advertise', {
      'networkId': lan.id,
      'port': port,
      'name': identity.name,
      'instance':
          'OpenMIDIControl-${identity.productInstanceId.substring(4, 12)}',
      'productInstanceId': identity.productInstanceId,
      'request': request,
    });
    _advertising = true;
  }

  Future<void> _closeBinding() async {
    final hadSocket = _bound != null || _localPort != null;
    final hadAdvertisement = _advertising;
    _advertising = false;
    _bound = null;
    _localPort = null;
    _session = null;
    _instance = null;
    _setLock(false);
    try {
      if (hadAdvertisement) {
        ++_advertisement;
        await _native.invokeMethod<void>('stopAdvertising');
      }
    } finally {
      if (hadSocket) await _service.closeNetworkMidi();
      _notify();
    }
  }

  void _loseNativeBinding() {
    final hadSocket = _bound != null || _localPort != null;
    _bound = null;
    _localPort = null;
    _session = null;
    _instance = null;
    _advertising = false;
    _advertisement++;
    _setLock(false);
    if (hadSocket) unawaited(_service.closeNetworkMidi());
  }

  static Future<NetworkMidi2Identity> _loadIdentity() async {
    final store = await SharedPreferences.getInstance();
    var product = store.getString(_identityKey);
    if (product == null || !RegExp(r'^omc-[0-9a-f]{32}$').hasMatch(product)) {
      final random = Random.secure();
      product =
          'omc-${List.generate(16, (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0')).join()}';
      if (!await store.setString(_identityKey, product)) {
        throw StateError('Could not save the Network MIDI endpoint identity.');
      }
    }
    return (name: 'OpenMIDIControl Surface', productInstanceId: product);
  }

  void _onNativeEvent(Object? event) {
    if (_disposed || event is! Map) return;
    switch (event['type']) {
      case 'lan':
        final data = event['lan'];
        final next = data is Map
            ? (
                id: data['id'] as int,
                address: data['address'] as String,
                wifi: data['wifi'] == true,
              )
            : null;
        if (_lan == next) return;
        _cancelBindingRetry();
        _loseNativeBinding();
        _lan = next;
        _peers.clear();
        _browsing = false;
        _discoveryLan = null;
        unawaited(_schedule());
      case 'lifecycle':
        switch (event['state']) {
          case 'inactive':
            // Without a keep-alive Android may cut the network once the app
            // is left, and a failed send would close the socket.
            if (_retainsClientSession && _keepAliveMinutes == 0) {
              _service.suspendNetworkMidi();
            }
          case 'backgroundRetained':
            // The phone keeps its network service: the socket stays live.
            _background = true;
            _keptAlive = true;
            _cancelBindingRetry();
            _notify();
          case 'screenOff':
            // A screen lock can arrive after Android first reports inactivity.
            // Resume UDP on the same session if that event suspended the worker.
            _service.probeNetworkMidi();
          case 'background':
            _background = true;
            _keptAlive = false;
            _cancelBindingRetry();
            if (_retainsClientSession) {
              // A BYE removes the Windows endpoint that the DAW has open.
              _service.suspendNetworkMidi();
              _setLock(false);
            } else {
              _loseNativeBinding();
            }
            _discoveryLan = null;
            _browsing = false;
            _peers.clear();
            unawaited(_schedule());
          case 'foreground':
            final wasBackground = _background;
            _background = false;
            _keptAlive = false;
            final retained = _retainsClientSession;
            if (!wasBackground || retained) _service.probeNetworkMidi();
            if (retained) _setLock(true);
            if (wasBackground) unawaited(_schedule());
        }
      case 'discovery':
        _browsing = event['active'] == true;
      case 'peersCleared':
        _peers.clear();
      case 'peer':
        final key = event['key'] as String;
        final next = (
          key: key,
          name: event['name'] as String,
          productInstanceId: event['productInstanceId'] as String?,
          addresses: List<String>.unmodifiable(
            (event['addresses'] as List).cast<String>(),
          ),
          port: event['port'] as int,
        );
        if (next.port == _localPort && next.addresses.contains(_lan?.address)) {
          return;
        }
        _updatePeer(key, next);
      case 'peerLost':
        _updatePeer(event['key'] as String, null);
      case 'advertisement':
        if (event['request'] == _advertisement) {
          _instance = event['instance'] as String?;
        }
      case 'error':
        if (event['request'] != null && event['request'] != _advertisement) {
          return;
        }
        final operation = event['operation'];
        if (operation == 'discovery') _discoveryLan = null;
        _report(switch (operation) {
          'discovery' || 'resolve' =>
            'Discovery unavailable. You can enter an address manually.',
          'advertise' ||
          'unregister' => 'Could not update the Network MIDI advertisement.',
          'wifiLock' => 'Could not acquire the low-latency Wi-Fi lock.',
          'sessionService' =>
            'Could not keep Network MIDI active with the screen off.',
          _ => 'The local network is unavailable.',
        });
    }
    _notify();
  }

  void _updatePeer(String key, NetworkMidi2Peer? peer) {
    final target = _target;
    final previous = target == null ? null : _selectedPeer(target);
    if (peer == null) {
      _peers.remove(key);
    } else {
      _peers[key] = peer;
    }
    final next = target == null ? null : _selectedPeer(target);
    if (next != null &&
        (next.addresses.firstOrNull != previous?.addresses.firstOrNull ||
            next.port != previous?.port)) {
      unawaited(_schedule());
    }
  }

  void _onSession(NetworkMidi2PortStatus? status) {
    if (_disposed) return;
    _session = status;
    if (_background &&
        !_keptAlive &&
        _bound != null &&
        !_retainsClientSession) {
      _loseNativeBinding();
      unawaited(_schedule());
      _notify();
      return;
    }
    final active =
        status?.state == NetworkMidi2State.established &&
        _bound != null &&
        _bound?.lan == _lan &&
        (!_background || _keptAlive);
    _setLock(active);
    if (active) {
      _error = null;
      _cancelBindingRetry();
    }
    if (_target?.hosting == true &&
        status?.state == NetworkMidi2State.closed &&
        (status?.end == NetworkMidi2End.timeout ||
            status?.end == NetworkMidi2End.peerClose)) {
      _refreshHost = true;
      unawaited(_schedule());
    }
    _notify();
  }

  void _setLock(bool active) {
    final request = (_bound?.lan.id, active);
    if (_lockRequest == request) return;
    _lockRequest = request;
    unawaited(
      _native
          .invokeMethod<void>('setSessionActive', {
            'networkId': request.$1,
            'active': request.$2,
          })
          .catchError((Object error) {
            if (active) _report(_describe(error));
          }),
    );
  }

  static String _describe(Object error) => switch (error) {
    PlatformException(code: 'network_permission') =>
      'Android denied local network access.',
    PlatformException(code: 'host_not_found' || 'ipv4_required') =>
      'The host could not be resolved to an IPv4 address.',
    FormatException(:final message) => message,
    _ => 'The Network MIDI connection could not be opened.',
  };

  void _report(String error) {
    if (_disposed) return;
    _error = error;
    _notify();
  }

  void _notify() {
    if (!_disposed) _changes.add(state);
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _cancelBindingRetry();
    unawaited(_nativeEvents.cancel());
    unawaited(_sessionEvents.cancel());
    unawaited(_transportErrors.cancel());
    unawaited(_service.closeNetworkMidi());
    unawaited(_changes.close());
  }
}
