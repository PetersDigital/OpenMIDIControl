// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

import 'dart:math';
import 'dart:typed_data';

import '../../models/sysex7_frame.dart';
import 'midi_ci_codec.dart';

MidiCiIdentity? midiCiBuildIdentity({
  String assignedId = const String.fromEnvironment('MIDI_CI_MANUFACTURER_ID'),
  bool noncommercial = const bool.fromEnvironment(
    'MIDI_CI_NONCOMMERCIAL_DISCOVERY',
  ),
  bool commercial = const bool.fromEnvironment('MIDI_CI_COMMERCIAL_BUILD'),
}) {
  final int manufacturer;
  if (noncommercial) {
    if (commercial || assignedId.isNotEmpty) return null;
    manufacturer = 0x7c0000;
  } else {
    if (!RegExp(
      r'^(?:[0-9a-fA-F]{2}|00[0-9a-fA-F]{4})$',
    ).hasMatch(assignedId)) {
      return null;
    }
    final id = int.parse(assignedId, radix: 16);
    if (assignedId.length == 2) {
      if (id < 1 || id > 0x7b) return null;
      manufacturer = id << 16;
    } else {
      if (id == 0 || (id & 0x8080) != 0) return null;
      manufacturer = id;
    }
  }
  return (manufacturer: manufacturer, family: 1, model: 1, revision: 0x4280);
}

/// The management exchange for one route and group.
final class MidiCiDiscoverySession {
  MidiCiDiscoverySession({
    required this.generation,
    required this.group,
    required this.identity,
    int Function()? nextMuid,
  }) : _nextMuid = nextMuid ?? _randomMuid {
    _muid = _allocateMuid();
  }

  final int generation;
  final int group;
  final MidiCiIdentity identity;
  final int Function() _nextMuid;
  int? _muid;
  int? _discoveryDeadline;
  final _peers = <int, MidiCiAnnouncement>{};
  List<MidiCiAnnouncement> get peers => List.unmodifiable(_peers.values);

  static const _receiveSize = SysEx7Frame.maxPayloadLength;
  static const _maxPeers = 32;
  static final _random = Random.secure();
  static int _randomMuid() => _random.nextInt(MidiCiCodec.muidLimit);

  int _allocateMuid() {
    final next = _nextMuid();
    if (!MidiCiCodec.isMuid(next)) throw StateError('Invalid local MUID');
    return next == _muid ? (next + 1) % MidiCiCodec.muidLimit : next;
  }

  Uint8List discover(int nowUs) {
    _peers.clear();
    extendDiscoveryWindow(nowUs);
    return _announcement();
  }

  void extendDiscoveryWindow(int nowUs) {
    _discoveryDeadline = nowUs + 3000000;
  }

  void cancelDiscovery() {
    _discoveryDeadline = null;
  }

  Uint8List _announcement({int? replyTo, int outputPath = 0}) =>
      MidiCiCodec.announcement(
        source: _muid!,
        identity: identity,
        receiveSize: _receiveSize,
        replyTo: replyTo,
        outputPath: outputPath,
      );

  List<Uint8List> receive(SysEx7Frame frame, int nowUs) {
    if (frame.generation != generation || frame.group != group) return const [];
    final message = MidiCiCodec.decode(frame.payload);
    if (message == null) return const [];
    if (message is MidiCiInvalidate) {
      if (message.source == _muid) return const [];
      _peers.remove(message.target);
      if (message.target != _muid) return const [];
      _muid = _allocateMuid();
      return [discover(nowUs)];
    }
    final announcement = message as MidiCiAnnouncement;
    if (!announcement.isReply) {
      if (announcement.source != _muid) {
        return [
          _announcement(
            replyTo: announcement.source,
            outputPath: announcement.outputPath ?? 0,
          ),
        ];
      }
      if (_looksLikeOwnInquiry(announcement)) return const [];
      final duplicated = _muid!;
      _muid = _allocateMuid();
      return [MidiCiCodec.invalidate(_muid!, duplicated), discover(nowUs)];
    }

    final deadline = _discoveryDeadline;
    if (announcement.destination != _muid ||
        deadline == null ||
        nowUs >= deadline ||
        (announcement.outputPath ?? 0) != 0) {
      return const [];
    }
    if (announcement.source == _muid) {
      final duplicated = _muid!;
      _muid = _allocateMuid();
      return [MidiCiCodec.invalidate(_muid!, duplicated), discover(nowUs)];
    }
    final previous = _peers[announcement.source];
    if (previous != null) {
      if (_samePeer(previous, announcement)) return const [];
      return [
        MidiCiCodec.invalidate(_muid!, announcement.source),
        discover(nowUs),
      ];
    }
    if (_peers.length < _maxPeers) _peers[announcement.source] = announcement;
    return const [];
  }

  bool _looksLikeOwnInquiry(MidiCiAnnouncement message) =>
      message.version == MidiCiCodec.version &&
      message.identity == identity &&
      message.categories == 0 &&
      message.receiveSize == _receiveSize &&
      message.outputPath == 0;

  bool _samePeer(MidiCiAnnouncement a, MidiCiAnnouncement b) =>
      a.identity == b.identity &&
      a.version == b.version &&
      a.categories == b.categories &&
      a.receiveSize == b.receiveSize &&
      a.functionBlock == b.functionBlock;
}
