// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

import 'dart:async';
import 'dart:collection';
import 'dart:typed_data';

import 'package:app/core/protocol/omc_host/omc_host_cc_transport.dart';
import 'package:app/core/protocol/omc_host/omc_host_codec.dart';
import 'package:app/core/protocol/omc_host/omc_host_message.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// A DAW script on the far side of the native MIDI bridge.
///
/// Like Cubase, it looks at its input once per [tick] and only sees the newest
/// value of each address, so anything sent too close together is lost.
final class SimulatedOmcHost {
  SimulatedOmcHost({this.tick = const Duration(milliseconds: 10)});

  static const int generation = 42;
  static const int sessionId = 77;
  static const _channel = MethodChannel(
    'com.petersdigital.openmidicontrol/midi',
  );
  static const _events = EventChannel(
    'com.petersdigital.openmidicontrol/midi_events',
  );

  final Duration tick;

  /// When false, frames are processed but never confirmed.
  bool confirmFrames = true;

  /// When false, the port is open but no script is listening.
  bool online = true;
  int trackOffset = 0;
  int selectedTrack = 0;

  /// A lock an older session may have left set on the host.
  bool followLocked = false;

  final List<OmcHostEnvelope> envelopes = <OmcHostEnvelope>[];
  final List<int> seenWords = <int>[];
  final List<({int word, int atMs})> sentWords = <({int word, int atMs})>[];
  int damagedFrames = 0;

  final Stopwatch _clock = Stopwatch()..start();
  final OmcHostCcLaneReceiver _control = OmcHostCcLaneReceiver(
    channel: OmcHostCcConstants.controlChannel,
  );
  final OmcHostCcLaneReceiver _metadata = OmcHostCcLaneReceiver(
    channel: OmcHostCcConstants.metadataChannel,
  );
  final LinkedHashMap<int, int> _pendingInput = LinkedHashMap<int, int>();
  MockStreamHandlerEventSink? _native;
  Timer? _tickTimer;
  int _sequence = 1;
  int _marker = 0;
  int revision = 0;

  void attach() {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockStreamHandler(
      _events,
      MockStreamHandler.inline(
        onListen: (_, sink) {
          _native = sink;
        },
      ),
    );
    messenger.setMockMethodCallHandler(_channel, (call) async {
      if (call.method == 'getMcuRouteGeneration') return generation;
      if (call.method == 'sendMcuBatch') {
        final data = call.arguments['events'] as Int64List;
        for (var i = 0; i < data.length; i += 2) {
          _receive(data[i]);
        }
      }
      return null;
    });
  }

  void detach() {
    _tickTimer?.cancel();
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger
      ..setMockMethodCallHandler(_channel, null)
      ..setMockStreamHandler(_events, null);
  }

  Iterable<OmcSnapshotRequestPayload> get snapshotRequests =>
      envelopes.map((e) => e.payload).whereType<OmcSnapshotRequestPayload>();

  /// Note edges the host really noticed, in order.
  List<({int channel, int note, bool on})> get seenEdges => [
    for (final word in seenWords)
      if (((word >> 20) & 0xF) case 8 || 9)
        (
          channel: (word >> 16) & 0xF,
          note: (word >> 8) & 0x7F,
          on: ((word >> 20) & 0xF) == 9 && (word & 0x7F) != 0,
        ),
  ];

  List<int> seenCc(int channel, int cc) => [
    for (final word in seenWords)
      if ((word & 0x00FFFF00) == (0xB00000 | (channel << 16) | (cc << 8)))
        word & 0x7F,
  ];

  void clearLog() {
    envelopes.clear();
    seenWords.clear();
    sentWords.clear();
  }

  void sendWords(List<int> words) => _native!.success(
    Int64List.fromList([
      -2,
      generation,
      words.length,
      for (final word in words) ...[word, 0, _clock.elapsedMicroseconds],
    ]),
  );

  void send(OmcHostPayload payload) {
    final encoded = OmcHostCcFraming.encodeEnvelopeFrames(
      OmcHostCodec.encodeEnvelope(
        OmcHostEnvelope(
          sessionId: payload is OmcWelcomePayload ? 0 : sessionId,
          sequence: _sequence++,
          payload: payload,
        ),
      ),
      channel: OmcHostCcConstants.channelForLane(payload.type.defaultLane),
      startMarker: _marker,
      txTag3: _sequence & 7,
    );
    _marker = encoded.nextMarker;
    encoded.frames.forEach(sendWords);
  }

  void _receive(int word) {
    sentWords.add((word: word, atMs: _clock.elapsedMilliseconds));
    final status = (word >> 20) & 0xF;
    final kind = status == 8 ? 9 : status;
    final address =
        (kind << 12) |
        (((word >> 16) & 0xF) << 8) |
        (kind == 0xE ? 0 : (word >> 8) & 0x7F);
    _pendingInput.remove(address);
    _pendingInput[address] = word;
    _tickTimer ??= Timer(tick, _processTick);
  }

  void _processTick() {
    _tickTimer = null;
    final words = _pendingInput.values.toList(growable: false);
    _pendingInput.clear();
    if (!online) return;
    for (final word in words) {
      seenWords.add(word);
      final channel = (word >> 16) & 0xF;
      if (((word >> 20) & 0xF) != 0xB) continue;
      final lane = switch (channel) {
        OmcHostCcConstants.controlChannel => _control,
        OmcHostCcConstants.metadataChannel => _metadata,
        _ => null,
      };
      final event = lane?.handleCc((word >> 8) & 0x7F, word & 0x7F);
      switch (event) {
        case OmcHostLaneEnvelopeReady(:final envelope, :final ackUmp):
          if (confirmFrames) sendWords([ackUmp]);
          envelopes.add(envelope);
          _answer(envelope);
        case OmcHostLaneLinkFeedback(:final replyUmp):
          final isNack =
              ((replyUmp >> 8) & 0x7F) == OmcHostCcConstants.frameNackCc;
          if (isNack) damagedFrames++;
          if (confirmFrames || isNack) sendWords([replyUmp]);
        default:
          break;
      }
    }
  }

  void _answer(OmcHostEnvelope envelope) {
    switch (envelope.payload) {
      case OmcHelloPayload():
        send(
          const OmcWelcomePayload(
            hostMajor: 1,
            hostMinor: 0,
            assignedSessionId: sessionId,
            capabilities: 0x1FFF,
            adapterName: 'Cubase 16',
            hostVersion: '16.0.5',
          ),
        );
      case OmcSnapshotRequestPayload(:final scopeFlags):
        sendSnapshot(scopeFlags);
      case OmcPingPayload(:final nonce):
        send(OmcPongPayload(nonce: nonce, uptimeMs: 1));
      case OmcGestureBeginPayload() ||
          OmcGestureValuePayload() ||
          OmcGestureEndPayload() ||
          OmcActionPayload():
        send(
          OmcAckPayload(
            ackedSequence: envelope.sequence,
            ackedType: envelope.type,
          ),
        );
      default:
        break;
    }
  }

  void sendSnapshot(int scope) {
    revision++;
    final records = <OmcHostPayload>[
      if ((scope & OmcHostSnapshotScope.mixer) != 0) ...[
        bankState(),
        for (var slot = 0; slot < 8; slot++) strip(slot),
        strip(8),
      ],
      if ((scope & OmcHostSnapshotScope.transport) != 0)
        OmcTransportStatePayload(
          revision: revision,
          flags: 0,
          bpmX100: 12000,
          timeString: '1.1.1.0',
          timeFormat: 'Bars',
        ),
      if ((scope & OmcHostSnapshotScope.quickControls) != 0)
        for (var i = 0; i < 8; i++)
          parameter(OmcHostDomain.quickControl, 0, i, 'QC ${i + 1}'),
      if ((scope & OmcHostSnapshotScope.eq) != 0)
        for (var i = 0; i < 5; i++)
          parameter(OmcHostDomain.eq, 0, i, 'EQ ${i + 1}'),
      if ((scope & OmcHostSnapshotScope.sends) != 0)
        for (var i = 0; i < 3; i++)
          parameter(OmcHostDomain.send, 0, i, 'Send ${i + 1}'),
    ];
    send(
      OmcSnapshotBeginPayload(
        revision: revision,
        stripCount: (scope & OmcHostSnapshotScope.mixer) != 0 ? 9 : 0,
        scopeFlags: scope,
      ),
    );
    records.forEach(send);
    send(OmcSnapshotEndPayload(revision: revision, itemCount: records.length));
  }

  OmcBankStatePayload bankState() {
    final slot = selectedTrack - trackOffset;
    return OmcBankStatePayload(
      revision: revision,
      bankOffset: trackOffset,
      totalVisibleTracks: 24,
      followLocked: followLocked,
      selectedSlot: slot >= 0 && slot < 8 ? slot : -1,
      selectedTrackId: 'tr-$selectedTrack',
    );
  }

  OmcStripStatePayload strip(int slot) {
    final track = trackOffset + slot;
    final isMaster = slot == 8;
    return OmcStripStatePayload(
      revision: revision,
      slot: slot,
      present: true,
      trackId: isMaster ? 'master' : 'tr-$track',
      mixerIndex: isMaster ? -1 : track,
      channelType: isMaster
          ? OmcHostChannelType.output
          : OmcHostChannelType.audio,
      title: isMaster ? 'Stereo Out' : 'Track ${track + 1}',
      colorRgba: 0xFF708090,
      availabilityMask: 0x3FFF,
      flags: !isMaster && track == selectedTrack
          ? OmcHostStripFlag.selected
          : 0,
      volume14: 11000,
      volumeDisplay: '-3.20 dB',
      panDisplay: 'C',
    );
  }

  OmcParameterStatePayload parameter(
    OmcHostDomain domain,
    int slot,
    int index,
    String label,
  ) => OmcParameterStatePayload(
    revision: revision,
    domain: domain,
    slot: slot,
    paramIndex: index,
    availability: OmcHostValueAvailability.available,
    value14: 8192,
    label: label,
    display: '50.0',
    units: '%',
  );
}
