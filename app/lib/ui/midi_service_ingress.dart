// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial
part of 'midi_service.dart';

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

extension _MidiServiceIngress on MidiService {
  void _onNetworkVoice(List<MidiEvent> events) {
    if (_isDisposed || events.isEmpty) return;
    _networkMidiEvents.add(events);
    if (_mcuProtocol?.sourceId == events.first.sourceId) {
      _mcuIngress.process('protocol', events);
    } else if (_omcProtocol?.sourceId == events.first.sourceId) {
      _mcuIngress.process('omcProtocol', events);
    } else if (_bindings.generic == GenericMidiRoute.network) {
      _dispatchNetworkGenericIncoming(events);
    }
  }

  void _dispatchNetworkGenericIncoming(List<MidiEvent> events) {
    if (_networkRoute.group == 0) {
      _dispatchGenericIncoming(events);
      return;
    }
    // Layout addresses are channel-based. The configured ingress group has
    // already been checked, so present it as the layout's logical group zero.
    _dispatchGenericIncoming([
      for (final event in events)
        MidiEvent(
          event.ump & 0xf0ffffff,
          event.timestamp,
          timestampNs: event.timestampNs,
          umpWord1: event.umpWord1,
          sourceId: event.sourceId,
        ),
    ]);
  }

  void _initStreams() {
    if (!useBackgroundWorker) {
      _incomingFallbackSink = UiStateSinkNode(
        onStateUpdate: _handleStateUpdate,
      );
    }
    final batches = MidiService._eventsChannel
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
              _onMcuSysEx('android:${frame.generation}', frame);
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

    midiEventsStream = Stream.multi((listener) {
      final wired = batches.listen(listener.addSync);
      final network = _networkMidiEvents.stream.listen(
        listener.addSync,
        onDone: listener.closeSync,
      );
      listener.onCancel = () async {
        await wired.cancel();
        await network.cancel();
      };
    }, isBroadcast: true);
    _rawStreamSubscription = batches.listen((batch) {
      if (!_hostLinkConfirmed) {
        _hostLinkConfirmed = true;
        _hostConnectionController.add(true);
      }

      if (_mcuProtocol?.sourceId == batch._sourceId) {
        _mcuIngress.process('protocol', batch);
      } else if (_omcProtocol?.sourceId == batch._sourceId) {
        _mcuIngress.process('omcProtocol', batch);
      } else if (_bindings.generic == GenericMidiRoute.wired) {
        _dispatchGenericIncoming(batch);
      }
    });
  }

  void _onMcuSysEx(String sourceId, SysEx7Frame frame) {
    final protocol = _mcuProtocol;
    if (protocol?.sourceId != sourceId || protocol?.group != frame.group) {
      return;
    }
    if (McuCodec.isStartupNotification(frame.payload)) {
      _setMcuStatus(McuSessionStatus.hostResponding);
      return;
    }
    final events = _mcuSurface.handleSysEx(frame.payload);
    if (events.isEmpty) return;
    _setMcuStatus(McuSessionStatus.hostResponding);
    for (final event in events) {
      _emitMcuFeedback(event);
    }
    final nowMs = _stopwatch.elapsedMilliseconds;
    if (_mcuSurface.isNonPrimaryPanPage && nowMs - _lastPanPageResetMs >= 500) {
      _lastPanPageResetMs = nowMs;
      outgoingRouter.process(
        'surfaceSink',
        McuCodec.firstParameterPageChord(timestamp: nowMs, group: frame.group),
      );
    }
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
      if (_queuedEvents.length >= MidiService._maxQueuedBatches) {
        _queuedEvents.removeAt(0);
      }
      _queuedEvents.add(batch);
    }
  }

  void _sendIncomingToWorker(SendPort worker, Object batch) {
    worker.send((
      _genericInputEpoch,
      batch is Int64List ? TransferableTypedData.fromList([batch]) : batch,
    ));
  }

  void _invalidateGenericInput() {
    _genericInputEpoch++;
    _queuedEvents.clear();
    _workerSendPort?.send(('reset_input', _genericInputEpoch));
    if (_incomingFallbackSink case final previous?) {
      previous.dispose();
      _incomingFallbackSink = UiStateSinkNode(onStateUpdate: _handleStateUpdate)
        ..setPaused(_isPaused);
    }
    final buttons = _cachedState['buttons'] as Map<String, bool>?;
    _handleStateUpdate({
      'notes': <int, List<int>>{},
      if (buttons != null)
        'buttons': {for (final key in buttons.keys) key: false},
    });
  }
}

void _midiWorkerEntryPoint(SendPort mainSendPort) {
  final receivePort = ReceivePort();
  mainSendPort.send(receivePort.sendPort);

  final incomingRouter = MidiRouter();
  UiStateSinkNode sinkFor(int epoch) => UiStateSinkNode(
    useTimerOnly: true,
    onStateUpdate: (updates) {
      if (updates.isNotEmpty) mainSendPort.send((epoch, updates));
    },
  );
  var epoch = 0;
  var uiStateSink = sinkFor(epoch);
  incomingRouter.addNode('source', SplitNode());
  incomingRouter.addNode('uiStateSink', uiStateSink);
  incomingRouter.addEdge('source', 'uiStateSink');

  receivePort.listen((message) {
    if (message is (String, dynamic) && message.$1 == 'set_paused') {
      uiStateSink.setPaused(message.$2 as bool);
      return;
    }
    if (message case ('reset_input', final int nextEpoch)) {
      final wasPaused = uiStateSink.isPaused;
      uiStateSink.dispose();
      incomingRouter.removeNode('uiStateSink');
      epoch = nextEpoch;
      uiStateSink = sinkFor(epoch)..setPaused(wasPaused);
      incomingRouter.addNode('uiStateSink', uiStateSink);
      incomingRouter.addEdge('source', 'uiStateSink');
      return;
    }
    if (message is! (int, Object) || message.$1 != epoch) return;
    final batch = message.$2;
    if (batch is List<MidiEvent>) {
      incomingRouter.process('source', batch);
      return;
    }
    final Int64List? data = switch (batch) {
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
