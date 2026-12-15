// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

import 'package:app/core/models/action_payload.dart';
import 'package:app/core/models/midi_event.dart';
import 'package:app/core/protocol/mixer/mixer_state.dart';
import 'package:app/core/protocol/mixer/omc_host_mixer_adapter.dart';
import 'package:app/core/protocol/mixer/surface_action_dispatcher.dart';
import 'package:app/core/protocol/omc_host/omc_host_cc_transport.dart';
import 'package:app/core/protocol/omc_host/omc_host_coordinator.dart';
import 'package:app/core/protocol/omc_host/omc_host_message.dart';
import 'package:app/core/protocol/omc_host/omc_host_protocol_node.dart';
import 'package:app/core/protocol/omc_host/omc_host_session.dart';
import 'package:flutter_test/flutter_test.dart';

const _mixerAndTransport =
    OmcHostSnapshotScope.mixer | OmcHostSnapshotScope.transport;

/// Decodes framed words into envelopes, ignoring raw voice messages.
List<OmcHostEnvelope> _envelopes(Iterable<int> words) {
  final lanes = {
    for (final channel in [
      OmcHostCcConstants.controlChannel,
      OmcHostCcConstants.metadataChannel,
    ])
      channel: OmcHostCcLaneReceiver(channel: channel),
  };
  return [
    for (final event in words.map((w) => MidiEvent(w, 0)))
      if (event.status == 0xB0)
        if (lanes[event.channel]?.handleCc(event.data1, event.data2)
            case OmcHostLaneEnvelopeReady(:final envelope))
          envelope,
  ];
}

final class _Host {
  _Host({OmcHostCoordinator? coordinator})
    : coordinator = coordinator ?? OmcHostCoordinator() {
    this.coordinator.onRouteEstablished(
      sourceId: 'net:1',
      routeGeneration: 1,
      nowMs: 0,
    );
    push(
      const OmcWelcomePayload(
        hostMajor: 1,
        hostMinor: 0,
        assignedSessionId: 7,
        capabilities: 0x1FFF,
        adapterName: 'Cubase',
        hostVersion: '16',
      ),
      nowMs: 0,
    );
    takeEnvelopes();
  }

  final OmcHostCoordinator coordinator;
  int _sequence = 0;

  void push(OmcHostPayload payload, {required int nowMs}) =>
      coordinator.handleInboundEnvelope(
        OmcHostEnvelope(sessionId: 7, sequence: _sequence++, payload: payload),
        nowMs: nowMs,
      );

  void begin(int revision, {int scope = _mixerAndTransport, int nowMs = 10}) =>
      push(
        OmcSnapshotBeginPayload(
          revision: revision,
          stripCount: 9,
          scopeFlags: scope,
        ),
        nowMs: nowMs,
      );

  void strip(
    int revision, {
    String trackId = 'a',
    int volume14 = 8000,
    int flags = 0,
    int nowMs = 10,
  }) => push(
    OmcStripStatePayload(
      revision: revision,
      slot: 0,
      present: true,
      availabilityMask: 0x07FF,
      flags: flags,
      trackId: trackId,
      title: trackId,
      volume14: volume14,
      volumeDisplay: '-9.0',
      pan14: 8192,
      panDisplay: 'C',
    ),
    nowMs: nowMs,
  );

  void parameter(int revision, {int value14 = 4000, int nowMs = 10}) => push(
    OmcParameterStatePayload(
      revision: revision,
      domain: OmcHostDomain.quickControl,
      slot: 0,
      paramIndex: 0,
      availability: OmcHostValueAvailability.available,
      value14: value14,
      label: 'Cutoff',
      display: '1 kHz',
      units: '',
    ),
    nowMs: nowMs,
  );

  void end(int revision, int items, {int nowMs = 10}) => push(
    OmcSnapshotEndPayload(revision: revision, itemCount: items),
    nowMs: nowMs,
  );

  void mixerSnapshot(int revision, {String trackId = 'a', int nowMs = 10}) {
    begin(revision, nowMs: nowMs);
    strip(revision, trackId: trackId, nowMs: nowMs);
    end(revision, 1, nowMs: nowMs);
  }

  void quickControlSnapshot(int revision, {int nowMs = 10}) {
    begin(revision, scope: OmcHostSnapshotScope.quickControls, nowMs: nowMs);
    parameter(revision, nowMs: nowMs);
    end(revision, 1, nowMs: nowMs);
  }

  List<OmcHostEnvelope> takeEnvelopes() =>
      _envelopes(coordinator.takeOutboundEvents().map((e) => e.ump));

  OmcSnapshotRequestPayload? takeSnapshotRequest() => takeEnvelopes()
      .map((e) => e.payload)
      .whereType<OmcSnapshotRequestPayload>()
      .lastOrNull;

  MixerStripState get first => coordinator.mixerState.stripAt(0);
  MixerParameterState get cutoff =>
      coordinator.mixerState.parameterAt(OmcHostDomain.quickControl, 0, 0);

  SurfaceGestureLease? touch(
    OmcHostDomain domain, {
    int paramIndex = 0,
    int nowMs = 100,
  }) => coordinator.beginGesture(
    domain: domain,
    slot: 0,
    paramIndex: paramIndex,
    owner: this,
    nowMs: nowMs,
  );
}

OmcDeltaPayload _volumeDelta(int revision, int value14, String text) =>
    OmcDeltaPayload(
      revision: revision,
      kind: OmcHostDeltaKind.stripField,
      slot: 0,
      fieldOrParam: 0,
      availability: OmcHostValueAvailability.available,
      value14: value14,
      text: text,
      units: 'dB',
    );

void main() {
  group('protocol node', () {
    late List<OmcHostRouterFeedback> feedback;
    late List<MidiEvent> generic;
    late List<OmcHostLaneEvent> lane;
    late OmcHostProtocolNode node;

    setUp(() {
      feedback = [];
      generic = [];
      lane = [];
      node = OmcHostProtocolNode(
        sourceId: 'net',
        group: 0,
        onLaneEvent: lane.add,
        onFeedback: feedback.add,
        onGenericEvents: generic.addAll,
      );
    });

    MidiEvent voice(int word, {int? word1}) =>
        MidiEvent(word, 5, sourceId: 'net', umpWord1: word1);

    test('MIDI 2.0 notes light strip and transport switches by velocity', () {
      node.execute([
        voice(0x40910200, word1: 0xFFFF0000), // Ch 2 mute on.
        voice(0x40910200, word1: 0x00000000), // Velocity 0 means off.
        voice(0x40990000, word1: 0x02000000), // Play, lowest velocity.
        voice(0x20910201), // MIDI 1.0 velocity 1.
      ]);
      expect(
        feedback.map(
          (f) => switch (f) {
            OmcHostStripButtonFeedback(:final strip, :final note, :final lit) =>
              (strip, note, lit),
            OmcHostTransportLedFeedback(:final note, :final lit) => (
              -1,
              note,
              lit,
            ),
            _ => null,
          },
        ),
        [(1, 2, true), (1, 2, false), (-1, 0, true), (1, 2, true)],
      );
    });

    test('extended CC pairs decode to the parameter that sends them', () {
      for (final domain in [
        OmcHostDomain.quickControl,
        OmcHostDomain.eq,
        OmcHostDomain.send,
      ]) {
        for (var slot = 0; slot < 8; slot++) {
          for (var param = 0; param < 8; param++) {
            final events = SurfaceActionDispatcher().dispatch(
              protocol: SurfaceProtocol.openHostProtocol,
              action: SurfaceParameterAction(
                domain: domain,
                slot: slot,
                paramIndex: param,
                value14: 9001,
              ),
              nowMs: 0,
            );
            if (events.rejected) continue;
            feedback.clear();
            node.execute([for (final e in events.midiEvents) voice(e.ump)]);
            final decoded = feedback.single as OmcHostParameterFeedback;
            expect(
              (
                decoded.domain,
                decoded.slot,
                decoded.paramIndex,
                decoded.value14,
              ),
              (domain, slot, param, 9001),
            );
          }
        }
      }
      expect(generic, isEmpty);
    });

    test('interleaved parameter pairs do not mix their halves', () {
      node.execute([
        voice(0x20BA1001), // QC 1 MSB.
        voice(0x20BA1102), // QC 2 MSB.
        voice(0x20BA3003), // QC 1 LSB.
        voice(0x20BA3104), // QC 2 LSB.
      ]);
      expect(
        feedback.cast<OmcHostParameterFeedback>().map(
          (f) => (f.paramIndex, f.value14),
        ),
        [(0, (1 << 7) | 3), (1, (2 << 7) | 4)],
      );
    });

    test('frame ACK identifies its lane', () {
      node.execute([voice(0x20BE7405), voice(0x20BF7406)]);
      expect(
        lane.cast<OmcHostLaneFrameAcked>().map((e) => (e.channel, e.marker)),
        [(14, 5), (15, 6)],
      );
    });
  });

  group('session release ordering', () {
    late OmcHostSession session;

    setUp(() {
      session = OmcHostSession()
        ..handleInbound(
          const OmcHostEnvelope(
            sessionId: 3,
            sequence: 0,
            payload: OmcWelcomePayload(
              hostMajor: 1,
              hostMinor: 0,
              assignedSessionId: 3,
              capabilities: 0x1FFF,
              adapterName: 'Cubase',
              hostVersion: '16',
            ),
          ),
        );
    });

    OmcHostEnvelope send(OmcHostPayload payload) {
      session.enqueue(payload);
      return _envelopes(session.drainOutboundUmp(0)).single;
    }

    OmcHostEnvelope release(int slot) => _envelopes(
      session.flushImmediateRelease(
        domain: OmcHostDomain.mixer,
        slot: slot,
        paramIndex: 0,
        finalValue14: 1,
        nowMs: 0,
      ),
    ).single;

    void ack(OmcHostEnvelope envelope) => session.handleInbound(
      OmcHostEnvelope(
        sessionId: 3,
        sequence: 0,
        payload: OmcAckPayload(
          ackedSequence: envelope.sequence,
          ackedType: envelope.type,
        ),
      ),
    );

    OmcGestureBeginPayload begin(int slot) => OmcGestureBeginPayload(
      domain: OmcHostDomain.mixer,
      slot: slot,
      paramIndex: 0,
      targetId: 't$slot',
    );
    const action = OmcActionPayload(
      actionCode: 1,
      slot: 0,
      paramIndex: 0,
      arg: 0,
      targetId: '',
    );

    test('an unconfirmed action is repeated after the release', () {
      final pending = send(action);
      final end = release(0);
      expect(_envelopes(session.drainOutboundUmp(1)), isEmpty);
      ack(end);
      final repeated = _envelopes(session.drainOutboundUmp(2)).single;
      expect(repeated.type, OmcHostMessageType.action);
      expect(repeated.sequence, pending.sequence);
    });

    test('a late ACK cancels the repeat', () {
      final pending = send(action);
      final end = release(0);
      ack(pending);
      ack(end);
      expect(session.drainOutboundUmp(2), isEmpty);
    });

    test('two simultaneous releases are both guaranteed', () {
      final first = release(0);
      ack(release(1));
      final repeated = _envelopes(session.drainOutboundUmp(2)).single;
      expect(repeated.sequence, first.sequence);
    });

    test('a touch is never announced after its own release', () {
      send(const OmcPingPayload(1));
      session.enqueue(begin(0), immediatePreempt: true);
      final end = release(0);
      ack(end);
      expect(session.drainOutboundUmp(2), isEmpty);

      send(begin(0));
      ack(release(0));
      expect(session.drainOutboundUmp(3), isEmpty);
    });

    test('touching again cancels the repeat of the previous release', () {
      release(0);
      final other = release(1);
      session.enqueue(begin(0), immediatePreempt: true);
      ack(other);
      final next = _envelopes(session.drainOutboundUmp(2)).single;
      expect(next.type, OmcHostMessageType.gestureBegin);
      ack(next);
      expect(session.drainOutboundUmp(3), isEmpty);
    });

    test('another finger keeps its touch', () {
      send(begin(1));
      ack(release(0));
      final repeated = _envelopes(session.drainOutboundUmp(2)).single;
      expect((repeated.payload as OmcGestureBeginPayload).slot, 1);
    });

    OmcHostEnvelope touch(int slot) => _envelopes(
      session.flushImmediateTouch(
        domain: OmcHostDomain.mixer,
        slot: slot,
        paramIndex: 0,
        targetId: 't$slot',
        nowMs: 0,
      ),
    ).single;

    test('a release overtaken by a touch is repeated after it', () {
      final end = release(0);
      ack(touch(1));
      final repeated = _envelopes(session.drainOutboundUmp(1)).single;
      expect(repeated.sequence, end.sequence);
    });

    test('touching a fader again drops its unconfirmed release', () {
      release(0);
      ack(touch(0));
      expect(session.drainOutboundUmp(1), isEmpty);
    });
  });

  group('coordinator', () {
    test('an absent host is called at least once a second', () {
      final coordinator = OmcHostCoordinator()
        ..onRouteEstablished(sourceId: 'net:1', routeGeneration: 1, nowMs: 0);
      final hellos = <int>[];
      for (var now = 0; now <= 20000; now += 50) {
        coordinator.poll(now);
        final words = coordinator.takeOutboundEvents().map((e) => e.ump);
        if (_envelopes(words).any((e) => e.payload is OmcHelloPayload)) {
          hellos.add(now);
        }
      }
      expect(hellos.last, greaterThanOrEqualTo(19000));
      for (var i = 1; i < hellos.length; i++) {
        expect(hellos[i] - hellos[i - 1], inInclusiveRange(900, 1100));
      }
    });

    test('a SELECT lamp does not choose the track', () {
      final host = _Host()..mixerSnapshot(1);
      final before = host.coordinator.mixerState.bank;
      host.coordinator.handleRouterFeedback(
        const OmcHostStripButtonFeedback(strip: 0, note: 3, lit: true),
        nowMs: 50,
      );
      host.push(
        const OmcDeltaPayload(
          revision: 2,
          kind: OmcHostDeltaKind.stripField,
          slot: 0,
          fieldOrParam: 7,
          value14: 16383,
          availability: OmcHostValueAvailability.available,
          text: '',
          units: '',
        ),
        nowMs: 60,
      );
      final state = host.coordinator.mixerState;
      expect(state.stripAt(0).selected.boolValue, isTrue);
      expect(
        (state.bank.selectedSlot, state.bank.selectedTrackId),
        (before.selectedSlot, before.selectedTrackId),
      );
    });

    test('a switch whose live message got lost is corrected by its text', () {
      final host = _Host()..mixerSnapshot(1);
      void sendOff(int revision, {required int nowMs}) => host.push(
        OmcDeltaPayload(
          revision: revision,
          kind: OmcHostDeltaKind.parameter,
          slot: 0x20,
          fieldOrParam: 0,
          availability: OmcHostValueAvailability.available,
          value14: 0,
          text: 'Off',
          units: '',
        ),
        nowMs: nowMs,
      );
      sendOff(2, nowMs: 40);
      host.coordinator.handleRouterFeedback(
        const OmcHostParameterFeedback(
          domain: OmcHostDomain.eq,
          slot: 0,
          paramIndex: 0,
          value14: 16383,
        ),
        nowMs: 50,
      );
      sendOff(3, nowMs: 120);
      final bandOn = host.coordinator.mixerState.parameterAt(
        OmcHostDomain.eq,
        0,
        0,
      );
      expect((bandOn.value14, bandOn.boolValue), (0, false));
    });

    test('the surface stays usable while it resynchronises', () {
      final host = _Host();
      expect(host.coordinator.isSurfaceLive, isFalse);
      host.mixerSnapshot(1);
      expect(host.coordinator.isSurfaceLive, isTrue);

      host.coordinator.requestSnapshot(
        reason: OmcHostSyncReason.domainLoad,
        scopeFlags: OmcHostSnapshotScope.eq,
        nowMs: 50,
      );
      expect(host.coordinator.status, MixerSessionStatus.synchronizing);
      expect(host.coordinator.isSurfaceLive, isTrue);
      expect(host.touch(OmcHostDomain.mixer), isNotNull);
    });

    test('a bank shift blocks strip edits but not transport or banking', () {
      final host = _Host()..mixerSnapshot(1);
      expect(
        host.coordinator.requestBankNavigation(
          TransportAction.bankRight,
          nowMs: 50,
        ),
        isTrue,
      );
      host.takeEnvelopes();
      expect(host.touch(OmcHostDomain.mixer), isNull);
      expect(
        host.coordinator.dispatchAction(
          const SurfaceStripButtonAction(
            strip: 0,
            button: SurfaceStripButton.mute,
            pressed: true,
          ),
          nowMs: 60,
        ),
        isFalse,
      );
      expect(
        host.coordinator.dispatchAction(
          const SurfaceTransportButtonAction(
            action: TransportAction.play,
            pressed: true,
          ),
          nowMs: 60,
        ),
        isTrue,
      );
      expect(
        host.coordinator.requestBankNavigation(
          TransportAction.bankRight,
          nowMs: 70,
        ),
        isTrue,
      );
      host.mixerSnapshot(2, trackId: 'b', nowMs: 80);
      expect(host.touch(OmcHostDomain.mixer), isNotNull);
    });

    test('a button release is sent even when edits are blocked', () {
      final host = _Host()..mixerSnapshot(1);
      host.coordinator.requestBankNavigation(
        TransportAction.bankRight,
        nowMs: 50,
      );
      expect(
        host.coordinator.dispatchAction(
          const SurfaceStripButtonAction(
            strip: 0,
            button: SurfaceStripButton.mute,
            pressed: false,
          ),
          nowMs: 60,
        ),
        isTrue,
      );
    });

    test('opening a page during the first sync keeps the mixer request', () {
      final host = _Host();
      host.coordinator.requestSnapshot(
        reason: OmcHostSyncReason.domainLoad,
        scopeFlags: OmcHostSnapshotScope.quickControls,
        nowMs: 5,
      );
      expect(
        host.takeSnapshotRequest()!.scopeFlags,
        _mixerAndTransport | OmcHostSnapshotScope.quickControls,
      );
    });

    test('a snapshot that covers only part of a request keeps waiting', () {
      final host = _Host();
      host.coordinator.requestSnapshot(
        reason: OmcHostSyncReason.domainLoad,
        scopeFlags: OmcHostSnapshotScope.quickControls,
        nowMs: 5,
      );
      host.mixerSnapshot(1);
      expect(host.coordinator.isSurfaceLive, isTrue);
      expect(host.coordinator.status, MixerSessionStatus.synchronizing);
      host.quickControlSnapshot(2);
      expect(host.coordinator.status, MixerSessionStatus.ready);
    });

    test('a damaged snapshot is requested again before recovering', () {
      final host = _Host();
      for (var attempt = 0; attempt < 2; attempt++) {
        host.begin(attempt + 1);
        host.end(attempt + 1, 5);
        expect(host.coordinator.status, MixerSessionStatus.synchronizing);
        expect(host.takeSnapshotRequest()!.scopeFlags, _mixerAndTransport);
      }
      host.begin(3);
      host.end(3, 5);
      expect(host.coordinator.status, MixerSessionStatus.recovering);
    });

    test('a request the host never answered is repeated', () {
      final host = _Host();
      host.coordinator.poll(1400);
      expect(host.takeSnapshotRequest(), isNull);
      host.coordinator.poll(1500);
      expect(host.takeSnapshotRequest()!.scopeFlags, _mixerAndTransport);
    });

    test('a resync reloads only the domains already on screen', () {
      final host = _Host()..mixerSnapshot(1);
      host.quickControlSnapshot(2);
      host.takeEnvelopes();
      host.push(_volumeDelta(9, 100, 'x'), nowMs: 50);
      expect(
        host.takeSnapshotRequest()!.scopeFlags,
        _mixerAndTransport | OmcHostSnapshotScope.quickControls,
      );
    });

    test('host text updates a held control without moving it', () {
      final host = _Host()..mixerSnapshot(1);
      host.quickControlSnapshot(2);
      host.touch(OmcHostDomain.mixer);
      host.touch(OmcHostDomain.quickControl);
      host.push(_volumeDelta(3, 100, '-3.5'), nowMs: 1000);
      expect(
        (host.first.volume.value14, host.first.volume.display),
        (8000, '-3.5'),
      );
      host.push(
        const OmcDeltaPayload(
          revision: 4,
          kind: OmcHostDeltaKind.parameter,
          slot: 0x10,
          fieldOrParam: 0,
          availability: OmcHostValueAvailability.available,
          value14: 9,
          text: '2 kHz',
          units: '',
        ),
        nowMs: 1000,
      );
      expect((host.cutoff.value14, host.cutoff.display), (4000, '2 kHz'));
    });

    test('live parameter values move free controls and not held ones', () {
      final host = _Host()..mixerSnapshot(1);
      host.quickControlSnapshot(2);
      const moved = OmcHostParameterFeedback(
        domain: OmcHostDomain.quickControl,
        slot: 0,
        paramIndex: 0,
        value14: 12000,
      );
      host.coordinator.handleRouterFeedback(moved, nowMs: 50);
      expect((host.cutoff.value14, host.cutoff.label), (12000, 'Cutoff'));

      host.touch(OmcHostDomain.quickControl);
      host.coordinator.handleRouterFeedback(
        const OmcHostParameterFeedback(
          domain: OmcHostDomain.quickControl,
          slot: 0,
          paramIndex: 0,
          value14: 1,
        ),
        nowMs: 60,
      );
      expect(host.cutoff.value14, 12000);
    });

    /// Drags the first fader and lets go at [value14] at 120 ms.
    _Host released({int value14 = 11500}) {
      final host = _Host()..mixerSnapshot(1);
      final lease = host.touch(OmcHostDomain.mixer)!;
      host.coordinator.updateGesture(
        lease: lease,
        action: const SurfaceVolumeAction(strip: 0, value14: 11000),
        nowMs: 110,
      );
      expect(host.first.volume.value14, 11000);
      host.coordinator.endGesture(
        lease: lease,
        finalValue14: value14,
        nowMs: 120,
      );
      expect(host.first.volume.value14, value14);
      return host;
    }

    void fader(_Host host, int value14, int nowMs) =>
        host.coordinator.handleRouterFeedback(
          OmcHostFaderFeedback(strip: 0, value14: value14),
          nowMs: nowMs,
        );

    test('a drag leaves the control where the finger left it', () {
      final host = released();
      // Text queued during the drag arrived up to 2 s late in Cubase playback.
      host.push(_volumeDelta(2, 8000, '-2.0'), nowMs: 200);
      host.push(_volumeDelta(3, 8561, '-1.8'), nowMs: 2300);
      expect(
        (host.first.volume.value14, host.first.volume.display),
        (11500, '-1.8'),
      );
      host.push(_volumeDelta(4, 11500, '-0.9'), nowMs: 2400);
      host.push(_volumeDelta(5, 11400, '-1.0'), nowMs: 2500);
      expect(host.first.volume.value14, 11400);
    });

    test('a fader release sends its position as a live value first', () {
      final host = _Host()..mixerSnapshot(1);
      final lease = host.touch(OmcHostDomain.mixer)!;
      host.takeEnvelopes();
      host.coordinator.endGesture(
        lease: lease,
        finalValue14: 11500,
        nowMs: 120,
      );
      final words = host.coordinator
          .takeOutboundEvents()
          .map((e) => MidiEvent(e.ump, 0))
          .toList();
      final bend = words.indexWhere((e) => e.status == 0xE0 && e.channel == 0);
      expect(bend, isNot(-1), reason: 'the live path carries the position');
      expect(words[bend].data1 | (words[bend].data2 << 7), 11500);
      // The release follows on the confirmed lane, which can lag a second behind.
      final release = words.indexWhere((e) => e.status == 0xB0);
      expect(release, greaterThan(bend));
    });

    test('a fader value sent before the release does not move it back', () {
      final host = released();
      fader(host, 11300, 560);
      expect(host.first.volume.value14, 11500);
      fader(host, 11500, 900);
      fader(host, 12000, 1000);
      expect(host.first.volume.value14, 12000);
    });

    test('a host that keeps another value is followed after a while', () {
      final host = released();
      fader(host, 11200, 500);
      host.coordinator.poll(1000);
      expect(host.first.volume.value14, 11500);
      host.coordinator.poll(2200);
      expect(host.first.volume.value14, 11200);
    });

    test('a fader value is not held back without a release', () {
      final host = _Host()..mixerSnapshot(1);
      fader(host, 3000, 500);
      expect(host.first.volume.value14, 3000);
    });

    /// Drags the first Quick Control and lets go at 11500 at 120 ms.
    _Host releasedQuickControl() {
      final host = _Host()..mixerSnapshot(1);
      host.quickControlSnapshot(2);
      final lease = host.touch(OmcHostDomain.quickControl)!;
      host.coordinator.endGesture(
        lease: lease,
        finalValue14: 11500,
        nowMs: 120,
      );
      expect(host.cutoff.value14, 11500);
      return host;
    }

    void quickControl(_Host host, int value14, int nowMs) =>
        host.coordinator.handleRouterFeedback(
          OmcHostParameterFeedback(
            domain: OmcHostDomain.quickControl,
            slot: 0,
            paramIndex: 0,
            value14: value14,
          ),
          nowMs: nowMs,
        );

    test('a slider release sends its position as a live value first', () {
      final host = _Host()..mixerSnapshot(1);
      host.quickControlSnapshot(2);
      final lease = host.touch(OmcHostDomain.quickControl)!;
      host.takeEnvelopes();
      host.coordinator.endGesture(
        lease: lease,
        finalValue14: 11500,
        nowMs: 120,
      );
      final words = host.coordinator
          .takeOutboundEvents()
          .map((e) => MidiEvent(e.ump, 0))
          .toList();
      int at(int cc) => words.indexWhere(
        (e) =>
            e.channel == OmcHostCcConstants.quickControlChannel &&
            e.data1 == cc,
      );
      final msb = at(16);
      final lsb = at(48);
      expect([msb, lsb], everyElement(isNot(-1)));
      expect((words[msb].data2 << 7) | words[lsb].data2, 11500);
      final release = words.indexWhere(
        (e) => e.channel == OmcHostCcConstants.controlChannel,
      );
      expect(release, greaterThan(lsb));
    });

    test('a slider value sent before the release does not move it back', () {
      final host = releasedQuickControl();
      quickControl(host, 11300, 560);
      expect(host.cutoff.value14, 11500);
      host.push(
        const OmcDeltaPayload(
          revision: 3,
          kind: OmcHostDeltaKind.parameter,
          slot: 0x10,
          fieldOrParam: 0,
          availability: OmcHostValueAvailability.available,
          value14: 9000,
          text: '1.2 kHz',
          units: '',
        ),
        nowMs: 700,
      );
      expect((host.cutoff.value14, host.cutoff.display), (11500, '1.2 kHz'));
      quickControl(host, 11500, 900);
      quickControl(host, 12000, 1000);
      expect(host.cutoff.value14, 12000);
    });

    test('a slider the host keeps elsewhere is followed after a while', () {
      final host = releasedQuickControl();
      quickControl(host, 11200, 500);
      host.coordinator.poll(1000);
      expect(host.cutoff.value14, 11500);
      host.coordinator.poll(2200);
      expect(host.cutoff.value14, 11200);
    });
  });

  group('snapshot commit', () {
    test('keeps values and switches that moved while it was in transit', () {
      final host = _Host()..mixerSnapshot(1);
      host.begin(2, nowMs: 100);
      host.strip(2, volume14: 8000, nowMs: 100);
      host.coordinator
        ..handleRouterFeedback(
          const OmcHostFaderFeedback(strip: 0, value14: 15000),
          nowMs: 110,
        )
        ..handleRouterFeedback(
          const OmcHostStripButtonFeedback(strip: 0, note: 2, lit: true),
          nowMs: 110,
        );
      host.end(2, 1, nowMs: 120);
      expect(host.first.volume.value14, 15000);
      expect(host.first.mute.boolValue, isTrue);
    });

    test('replaces values that were older than the snapshot', () {
      final host = _Host()..mixerSnapshot(1);
      host.coordinator.handleRouterFeedback(
        const OmcHostFaderFeedback(strip: 0, value14: 15000),
        nowMs: 50,
      );
      host.mixerSnapshot(2, nowMs: 100);
      expect(host.first.volume.value14, 8000);
    });

    test('keeps the live meter', () {
      final host = _Host()..mixerSnapshot(1);
      host.coordinator.handleRouterFeedback(
        const OmcHostMeterFeedback(strip: 0, level7: 90),
        nowMs: 50,
      );
      host.mixerSnapshot(2, nowMs: 100);
      expect(host.first.meter.levelCode, 90);
    });

    test('takes the clip light from the host', () {
      final host = _Host()..mixerSnapshot(1);
      host.coordinator.handleRouterFeedback(
        const OmcHostClipFeedback(strip: 0, clipped: true),
        nowMs: 50,
      );
      expect(host.first.meter.overload, isTrue);
      // A reloaded script reports a light Cubase cleared only through its snapshot.
      host.mixerSnapshot(2, nowMs: 100);
      expect(host.first.meter.overload, isFalse);
      host
        ..begin(3, nowMs: 200)
        ..strip(3, flags: OmcHostStripFlag.clip, nowMs: 200)
        ..end(3, 1, nowMs: 200);
      expect(host.first.meter.overload, isTrue);
    });
  });

  test('host text stays visible while a value moves', () {
    final adapter = OmcHostMixerAdapter()
      ..applyDelta(_volumeDelta(1, 8000, '-9.0'))
      ..applyRouterFeedback(
        const OmcHostFaderFeedback(strip: 0, value14: 9000),
        nowMs: 400,
      );
    expect(adapter.state.stripAt(0).volume.display, '-9.0');
  });
}
