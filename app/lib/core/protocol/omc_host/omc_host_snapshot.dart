// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

import 'omc_host_message.dart';

/// Atomic staged mixer snapshot ready for UI publication.
final class OmcHostCommittedSnapshot {
  const OmcHostCommittedSnapshot({
    required this.sessionId,
    required this.revision,
    this.scopeFlags = OmcHostSnapshotScope.all,
    required this.strips,
    required this.parameters,
    required this.bank,
    required this.transport,
    required this.bufferedDeltas,
  });

  final int sessionId;
  final int revision;
  final int scopeFlags;
  final Map<int, OmcStripStatePayload> strips;
  final List<OmcParameterStatePayload> parameters;
  final OmcBankStatePayload? bank;
  final OmcTransportStatePayload? transport;
  final List<OmcDeltaPayload> bufferedDeltas;
}

/// Stages incoming snapshot records and commits atomically on `SNAPSHOT_END`.
final class OmcHostSnapshotStager {
  OmcHostSnapshotStager({this.maxBufferedDeltas = 256});

  final int maxBufferedDeltas;

  int? _sessionId;
  int? _stagingRevision;
  int _scopeFlags = OmcHostSnapshotScope.all;
  int _expectedItems = 0;
  int _receivedItems = 0;
  final Map<int, OmcStripStatePayload> _strips = <int, OmcStripStatePayload>{};
  final List<OmcParameterStatePayload> _parameters =
      <OmcParameterStatePayload>[];
  OmcBankStatePayload? _bank;
  OmcTransportStatePayload? _transport;
  final List<OmcDeltaPayload> _deltas = <OmcDeltaPayload>[];

  bool get isStaging => _stagingRevision != null;
  int? get stagingRevision => _stagingRevision;

  void invalidate() {
    _sessionId = null;
    _stagingRevision = null;
    _scopeFlags = OmcHostSnapshotScope.all;
    _expectedItems = 0;
    _receivedItems = 0;
    _strips.clear();
    _parameters.clear();
    _bank = null;
    _transport = null;
    _deltas.clear();
  }

  /// Processes one inbound snapshot or delta envelope.
  /// Returns an immutable [OmcHostCommittedSnapshot] only when `SNAPSHOT_END`
  /// validates cleanly against the active staging revision and item count.
  OmcHostCommittedSnapshot? consume(OmcHostEnvelope envelope) {
    final payload = envelope.payload;
    if (_sessionId != null && _sessionId != envelope.sessionId) {
      invalidate();
    }

    switch (payload) {
      case OmcSnapshotBeginPayload():
        invalidate();
        _sessionId = envelope.sessionId;
        _stagingRevision = payload.revision;
        _scopeFlags = payload.scopeFlags;
        _expectedItems = 0;
        _receivedItems = 0;
        return null;

      case OmcStripStatePayload():
        if (_stagingRevision != payload.revision) return null;
        _strips[payload.slot] = payload;
        _receivedItems++;
        return null;

      case OmcParameterStatePayload():
        if (_stagingRevision != payload.revision) return null;
        _parameters.add(payload);
        _receivedItems++;
        return null;

      case OmcBankStatePayload():
        if (_stagingRevision != payload.revision) return null;
        _bank = payload;
        _receivedItems++;
        return null;

      case OmcTransportStatePayload():
        if (_stagingRevision != payload.revision) return null;
        _transport = payload;
        _receivedItems++;
        return null;

      case OmcDeltaPayload():
        if (_stagingRevision == payload.revision &&
            _deltas.length < maxBufferedDeltas) {
          _deltas.add(payload);
        }
        return null;

      case OmcSnapshotEndPayload():
        if (_stagingRevision != payload.revision ||
            _receivedItems != payload.itemCount) {
          invalidate();
          return null;
        }
        _expectedItems = payload.itemCount;
        final committed = OmcHostCommittedSnapshot(
          sessionId: envelope.sessionId,
          revision: payload.revision,
          scopeFlags: _scopeFlags,
          strips: Map<int, OmcStripStatePayload>.unmodifiable(
            Map<int, OmcStripStatePayload>.from(_strips),
          ),
          parameters: List<OmcParameterStatePayload>.unmodifiable(_parameters),
          bank: _bank,
          transport: _transport,
          bufferedDeltas: List<OmcDeltaPayload>.unmodifiable(_deltas),
        );
        if (_expectedItems == _receivedItems) {
          invalidate();
          return committed;
        }
        invalidate();
        return null;

      default:
        return null;
    }
  }
}
