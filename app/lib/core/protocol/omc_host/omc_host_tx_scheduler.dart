// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

import 'dart:async';
import 'dart:collection';

import '../../models/midi_event.dart';
import 'omc_host_cc_transport.dart';

/// Stop-and-wait transmit gate for the framed OMC-HP lanes.
///
/// Hosts keep only the newest value per controller address within one
/// processing tick, so two frames that land together silently merge into one.
/// Each lane therefore holds its next frame until the host confirms the
/// previous one with `FRAME_ACK`. A lost confirmation costs one [ackTimeout]
/// and never stalls the lane.
///
/// Only `CC 102..115` frames on the Control and Metadata channels belong here.
/// Raw voice messages must bypass this gate.
final class OmcHostFrameTxGate {
  OmcHostFrameTxGate({
    required this.send,
    this.onLaneDrained,
    this.ackTimeout = const Duration(milliseconds: 120),
  });

  final void Function(List<MidiEvent> frame) send;

  /// Called once a lane has nothing queued and nothing awaiting confirmation.
  final void Function(int channel)? onLaneDrained;
  final Duration ackTimeout;

  final Map<int, _FrameLane> _lanes = <int, _FrameLane>{
    OmcHostCcConstants.controlChannel: _FrameLane(),
    OmcHostCcConstants.metadataChannel: _FrameLane(),
  };

  bool get hasPending => _lanes.values.any((lane) => lane.isBusy);

  static bool isFramedCc(MidiEvent event) =>
      event.status == 0xB0 &&
      (event.channel == OmcHostCcConstants.controlChannel ||
          event.channel == OmcHostCcConstants.metadataChannel) &&
      event.data1 >= OmcHostCcConstants.dataCcMin &&
      event.data1 <= OmcHostCcConstants.endCc;

  /// Queues one complete `FRAME_BEGIN..FRAME_END` group on its own lane.
  void enqueue(List<MidiEvent> frame) {
    if (frame.isEmpty) return;
    final channel = frame.first.channel;
    final lane = _lanes[channel];
    if (lane == null) {
      throw ArgumentError.value(channel, 'channel', 'Not a framed OMC-HP lane');
    }
    if (_startsMessage(frame)) lane.lastQueuedMessage++;
    lane.queue.addLast((message: lane.lastQueuedMessage, events: frame));
    _pump(channel, lane);
  }

  /// Handles `FRAME_ACK`. Late or unrelated markers are ignored.
  void acknowledge(int channel, int marker) {
    final lane = _lanes[channel];
    if (lane == null || lane.awaitingMarker != marker) return;
    _advance(channel, lane);
  }

  /// Handles `FRAME_NACK`, discarding the unsent rest of the rejected message.
  ///
  /// Returns `true` only for the first rejection of a message, so one lost
  /// frame costs one retry instead of one retry per remaining frame.
  bool reject(int channel, int marker) {
    final lane = _lanes[channel];
    final message = lane?.sentMarkers[marker];
    if (lane == null || message == null || lane.rejectedMessage == message) {
      return false;
    }
    lane.rejectedMessage = message;
    lane.queue.removeWhere((frame) => frame.message == message);
    if (lane.awaitingMessage == message) {
      lane.timer?.cancel();
      lane
        ..timer = null
        ..awaitingMarker = null
        ..awaitingMessage = null;
      _pump(channel, lane);
    }
    return true;
  }

  void clear() {
    for (final lane in _lanes.values) {
      lane.reset();
    }
  }

  void _advance(int channel, _FrameLane lane) {
    lane.timer?.cancel();
    lane
      ..timer = null
      ..awaitingMarker = null
      ..awaitingMessage = null;
    _pump(channel, lane);
    if (!lane.isBusy) onLaneDrained?.call(channel);
  }

  void _pump(int channel, _FrameLane lane) {
    if (lane.awaitingMarker != null || lane.queue.isEmpty) return;
    final frame = lane.queue.removeFirst();
    final marker = frame.events.last.data2 & 0x7F;
    lane
      ..awaitingMarker = marker
      ..awaitingMessage = frame.message
      ..sentMarkers[marker] = frame.message;
    lane.timer = Timer(ackTimeout, () => _advance(channel, lane));
    send(frame.events);
  }

  static bool _startsMessage(List<MidiEvent> frame) {
    for (final event in frame) {
      if (event.data1 == OmcHostCcConstants.dataCcMin) {
        // Symbol 0 carries header bits 7..2; bit 3 (`isFirst`) is symbol bit 1.
        return (event.data2 & 0x02) != 0;
      }
    }
    return true;
  }
}

final class _FrameLane {
  final Queue<({int message, List<MidiEvent> events})> queue =
      Queue<({int message, List<MidiEvent> events})>();
  final Map<int, int> sentMarkers = <int, int>{};
  Timer? timer;
  int? awaitingMarker;
  int? awaitingMessage;
  int? rejectedMessage;
  int lastQueuedMessage = 0;

  bool get isBusy => awaitingMarker != null || queue.isNotEmpty;

  void reset() {
    timer?.cancel();
    timer = null;
    queue.clear();
    sentMarkers.clear();
    awaitingMarker = null;
    awaitingMessage = null;
    rejectedMessage = null;
  }
}

/// Keeps press and release edges on one address far enough apart to be seen.
///
/// A press and release inside one host tick collapse to the release alone.
/// The first edge on an idle address is sent immediately; only a following
/// edge on the same address waits for [minGap]. Other addresses are unaffected.
final class OmcHostEdgeSpacer {
  OmcHostEdgeSpacer({
    required this.send,
    this.minGap = const Duration(milliseconds: 45),
  });

  final void Function(MidiEvent event) send;
  final Duration minGap;

  final Map<int, _EdgeAddress> _addresses = <int, _EdgeAddress>{};

  static bool isNoteEdge(MidiEvent event) =>
      event.status == 0x90 || event.status == 0x80;

  static int _addressOf(MidiEvent event) =>
      (isNoteEdge(event) ? 0x10000 : 0) | (event.channel << 8) | event.data1;

  static bool _isRelease(MidiEvent event) =>
      event.status == 0x80 || event.data2 == 0;

  void submit(MidiEvent event) {
    final address = _addresses.putIfAbsent(_addressOf(event), _EdgeAddress.new);
    if (address.timer != null) {
      address.queue.addLast(event);
      return;
    }
    _emit(address, event);
  }

  /// Sends the release of every pressed address now, then forgets the rest.
  void releaseAll() {
    final releases = <MidiEvent>[];
    for (final address in _addresses.values) {
      address.timer?.cancel();
      if (!address.pressed) continue;
      for (final event in address.queue) {
        if (_isRelease(event)) {
          releases.add(event);
          break;
        }
      }
    }
    _addresses.clear();
    releases.forEach(send);
  }

  void clear() {
    for (final address in _addresses.values) {
      address.timer?.cancel();
    }
    _addresses.clear();
  }

  void _emit(_EdgeAddress address, MidiEvent event) {
    address.pressed = !_isRelease(event);
    address.timer = Timer(minGap, () {
      address.timer = null;
      if (address.queue.isNotEmpty) _emit(address, address.queue.removeFirst());
    });
    send(event);
  }
}

final class _EdgeAddress {
  final Queue<MidiEvent> queue = Queue<MidiEvent>();
  Timer? timer;
  bool pressed = false;
}
