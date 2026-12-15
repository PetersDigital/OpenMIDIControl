// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

import 'package:app/core/models/action_payload.dart';
import 'package:app/core/models/midi_event.dart';
import 'package:app/core/protocol/mixer/mixer_state.dart';
import 'package:app/core/protocol/mixer/surface_action_dispatcher.dart';
import 'package:app/core/protocol/omc_host/omc_host_capabilities.dart';
import 'package:app/core/protocol/omc_host/omc_host_cc_transport.dart';
import 'package:app/core/protocol/omc_host/omc_host_coordinator.dart';
import 'package:app/core/protocol/omc_host/omc_host_message.dart';
import 'package:app/core/protocol/omc_host/omc_host_protocol_node.dart';
import 'package:flutter_test/flutter_test.dart';

List<OmcHostEnvelope> _decodeOutboundEnvelopes(List<MidiEvent> events) {
  final controlRx = OmcHostCcLaneReceiver(
    channel: OmcHostCcConstants.controlChannel,
    group: 0,
  );
  final metadataRx = OmcHostCcLaneReceiver(
    channel: OmcHostCcConstants.metadataChannel,
    group: 0,
  );
  final out = <OmcHostEnvelope>[];
  for (final event in events) {
    if (event.status != 0xB0) continue;
    OmcHostCcLaneReceiver? rx;
    if (event.channel == OmcHostCcConstants.controlChannel) {
      rx = controlRx;
    } else if (event.channel == OmcHostCcConstants.metadataChannel) {
      rx = metadataRx;
    }
    if (rx == null) continue;
    final laneEvent = rx.handleCc(event.data1, event.data2);
    if (laneEvent case OmcHostLaneEnvelopeReady(:final envelope)) {
      out.add(envelope);
    }
  }
  return out;
}

void _welcome(
  OmcHostCoordinator coordinator, {
  required int sessionId,
  int major = 1,
  required int nowMs,
}) => coordinator.handleInboundEnvelope(
  OmcHostEnvelope(
    sessionId: 0,
    sequence: 1,
    payload: OmcWelcomePayload(
      hostMajor: major,
      hostMinor: 0,
      assignedSessionId: sessionId,
      capabilities: 0x1FFF,
      adapterName: 'Test DAW',
      hostVersion: '1.2.3',
    ),
  ),
  nowMs: nowMs,
);

void _sendFullSnapshot(
  OmcHostCoordinator coordinator, {
  required int sessionId,
  required int revision,
  String track0Title = 'Drums',
  String track0Id = 'track-0',
  int track0Volume = 12864,
  int bankOffset = 0,
  required int nowMs,
  int seqStart = 10,
}) {
  var seq = seqStart;
  void push(OmcHostPayload payload) {
    coordinator.handleInboundEnvelope(
      OmcHostEnvelope(sessionId: sessionId, sequence: seq++, payload: payload),
      nowMs: nowMs,
    );
  }

  push(
    OmcSnapshotBeginPayload(
      revision: revision,
      stripCount: 1,
      scopeFlags: OmcHostSnapshotScope.all,
    ),
  );
  push(
    OmcStripStatePayload(
      revision: revision,
      slot: 0,
      present: true,
      channelType: OmcHostChannelType.audio,
      mixerIndex: 1,
      availabilityMask: 0x07FF,
      flags: 0,
      colorRgba: 0xFF42A5F5,
      trackId: track0Id,
      title: track0Title,
      volume14: track0Volume,
      volumeDisplay: '0.00',
      pan14: 8192,
      panDisplay: 'C',
    ),
  );
  push(
    OmcBankStatePayload(
      revision: revision,
      bankOffset: bankOffset,
      totalVisibleTracks: 16,
      followLocked: false,
      selectedSlot: 0,
      selectedTrackId: track0Id,
    ),
  );
  push(
    OmcTransportStatePayload(
      revision: revision,
      flags: OmcHostTransportFlag.playing,
      bpmX100: 12000,
      timeString: '1.1.1.0',
      timeFormat: 'bars',
    ),
  );
  push(OmcSnapshotEndPayload(revision: revision, itemCount: 3));
}

void main() {
  test(
    'enforces steady handshake retries, waitingForAdapter, and incompatibility',
    () {
      final coordinator = OmcHostCoordinator();
      expect(coordinator.status, MixerSessionStatus.disabled);

      coordinator.enableWaitingForRoute(nowMs: 0);
      expect(coordinator.status, MixerSessionStatus.waitingForRoute);

      // Immediate HELLO on route establishment.
      coordinator.onRouteEstablished(
        sourceId: 'net:1',
        routeGeneration: 1,
        nowMs: 100,
      );
      expect(coordinator.status, MixerSessionStatus.negotiating);
      expect(
        _decodeOutboundEnvelopes(
          coordinator.takeOutboundEvents(),
        ).map((e) => e.type),
        [OmcHostMessageType.hello],
      );

      // Retries once a second.
      coordinator.poll(1099);
      expect(coordinator.takeOutboundEvents(), isEmpty);
      for (final nowMs in [1100, 2100, 3100, 4100]) {
        coordinator.poll(nowMs);
        expect(
          _decodeOutboundEnvelopes(
            coordinator.takeOutboundEvents(),
          ).map((e) => e.type),
          [OmcHostMessageType.hello],
        );
        expect(coordinator.status, MixerSessionStatus.negotiating);
      }

      // Then reports the missing adapter and keeps calling at the same pace.
      coordinator.poll(5100);
      expect(coordinator.status, MixerSessionStatus.waitingForAdapter);
      coordinator.poll(5150);
      expect(coordinator.status, MixerSessionStatus.waitingForAdapter);
      expect(
        _decodeOutboundEnvelopes(
          coordinator.takeOutboundEvents(),
        ).map((e) => e.type),
        [OmcHostMessageType.hello],
      );

      // Incompatible host major transitions cleanly to incompatible.
      coordinator.handleInboundEnvelope(
        const OmcHostEnvelope(
          sessionId: 0,
          sequence: 1,
          payload: OmcWelcomePayload(
            hostMajor: 99,
            hostMinor: 0,
            assignedSessionId: 1,
            capabilities: 0x1FFF,
            adapterName: 'Cubase Future',
            hostVersion: '99.0',
          ),
        ),
        nowMs: 10900,
      );
      expect(coordinator.status, MixerSessionStatus.incompatible);
      coordinator.poll(20000);
      expect(coordinator.takeOutboundEvents(), isEmpty);
    },
  );

  test(
    'stages atomic snapshots, keeps meters live, and handles timeouts/gaps',
    () {
      final coordinator = OmcHostCoordinator();
      coordinator.onRouteEstablished(
        sourceId: 'android:1',
        routeGeneration: 2,
        nowMs: 0,
      );
      coordinator.takeOutboundEvents();

      coordinator.handleInboundEnvelope(
        const OmcHostEnvelope(
          sessionId: 42,
          sequence: 1,
          payload: OmcWelcomePayload(
            hostMajor: 1,
            hostMinor: 0,
            assignedSessionId: 42,
            capabilities: 0x1FFF,
            adapterName: 'Cubase 16',
            hostVersion: '16.0.5',
          ),
        ),
        nowMs: 50,
      );
      expect(coordinator.status, MixerSessionStatus.synchronizing);
      expect(
        _decodeOutboundEnvelopes(
          coordinator.takeOutboundEvents(),
        ).map((e) => e.type),
        [OmcHostMessageType.snapshotRequest],
      );

      // Partial snapshot leaves strips unpublished while live meters remain active.
      coordinator.handleInboundEnvelope(
        const OmcHostEnvelope(
          sessionId: 42,
          sequence: 2,
          payload: OmcSnapshotBeginPayload(
            revision: 1,
            stripCount: 1,
            scopeFlags: OmcHostSnapshotScope.all,
          ),
        ),
        nowMs: 100,
      );
      coordinator.handleInboundEnvelope(
        const OmcHostEnvelope(
          sessionId: 42,
          sequence: 3,
          payload: OmcStripStatePayload(
            revision: 1,
            slot: 0,
            present: true,
            trackId: 'track-a',
            title: 'Bass',
            volume14: 11000,
          ),
        ),
        nowMs: 110,
      );
      coordinator.handleRouterFeedback(
        const OmcHostMeterFeedback(strip: 0, level7: 96),
        nowMs: 120,
      );
      expect(coordinator.mixerState.stripAt(0).present, isFalse);
      expect(coordinator.mixerState.stripAt(0).meter.levelCode, 96);

      // Incomplete snapshot timeout at 3000 ms enters recovering -> negotiating.
      coordinator.poll(3050);
      expect(coordinator.status, MixerSessionStatus.recovering);
      coordinator.poll(3300);
      expect(coordinator.status, MixerSessionStatus.negotiating);

      // Re-establish on session 43 and commit full atomic snapshot.
      coordinator.handleInboundEnvelope(
        const OmcHostEnvelope(
          sessionId: 43,
          sequence: 1,
          payload: OmcWelcomePayload(
            hostMajor: 1,
            hostMinor: 0,
            assignedSessionId: 43,
            capabilities: 0x1FFF,
            adapterName: 'Cubase 16',
            hostVersion: '16.0.5',
          ),
        ),
        nowMs: 3350,
      );
      coordinator.takeOutboundEvents();
      _sendFullSnapshot(
        coordinator,
        sessionId: 43,
        revision: 5,
        track0Title: 'Synth',
        track0Id: 'track-5',
        nowMs: 3400,
      );
      expect(coordinator.status, MixerSessionStatus.ready);
      expect(coordinator.mixerState.stripAt(0).title, 'Synth');
      expect(coordinator.lastCommittedRevision, 5);

      // Revision gap (5 -> 7) triggers automatic snapshot request.
      coordinator.handleInboundEnvelope(
        const OmcHostEnvelope(
          sessionId: 43,
          sequence: 20,
          payload: OmcDeltaPayload(
            revision: 7,
            kind: OmcHostDeltaKind.stripField,
            slot: 0,
            fieldOrParam: 0,
            availability: OmcHostValueAvailability.available,
            value14: 14000,
            text: '+1.5',
            units: 'dB',
          ),
        ),
        nowMs: 3500,
      );
      expect(coordinator.status, MixerSessionStatus.synchronizing);
      expect(
        _decodeOutboundEnvelopes(
          coordinator.takeOutboundEvents(),
        ).map((e) => e.type),
        [OmcHostMessageType.snapshotRequest],
      );
    },
  );

  test(
    'detects 3 missed idle heartbeats and runs foreground liveness probe',
    () {
      final coordinator = OmcHostCoordinator();
      coordinator.onRouteEstablished(
        sourceId: 'net:1',
        routeGeneration: 1,
        nowMs: 0,
      );
      coordinator.handleInboundEnvelope(
        const OmcHostEnvelope(
          sessionId: 7,
          sequence: 1,
          payload: OmcWelcomePayload(
            hostMajor: 1,
            hostMinor: 0,
            assignedSessionId: 7,
            capabilities: 0x1FFF,
            adapterName: 'Cubase 16',
            hostVersion: '16.0.5',
          ),
        ),
        nowMs: 10,
      );
      _sendFullSnapshot(coordinator, sessionId: 7, revision: 1, nowMs: 20);
      coordinator.takeOutboundEvents();
      expect(coordinator.status, MixerSessionStatus.ready);

      // Background pause suspends idle polling.
      coordinator.setPaused(true, nowMs: 100);
      coordinator.poll(10000);
      expect(coordinator.takeOutboundEvents(), isEmpty);
      expect(coordinator.status, MixerSessionStatus.ready);

      // Foreground resume immediately sends liveness PING; PONG triggers resync.
      coordinator.setPaused(false, nowMs: 10100);
      var outbound = _decodeOutboundEnvelopes(coordinator.takeOutboundEvents());
      expect(outbound.map((e) => e.type), [OmcHostMessageType.ping]);
      final pingNonce = (outbound.first.payload as OmcPingPayload).nonce;

      coordinator.handleInboundEnvelope(
        OmcHostEnvelope(
          sessionId: 7,
          sequence: 50,
          payload: OmcPongPayload(nonce: pingNonce, uptimeMs: 10110),
        ),
        nowMs: 10120,
      );
      expect(coordinator.status, MixerSessionStatus.synchronizing);
      _sendFullSnapshot(coordinator, sessionId: 7, revision: 2, nowMs: 10130);
      coordinator.takeOutboundEvents();
      expect(coordinator.status, MixerSessionStatus.ready);

      // Idle heartbeat at 2 s interval, recovering after 3 missed responses.
      coordinator.poll(12130); // sends ping #1
      expect(
        _decodeOutboundEnvelopes(
          coordinator.takeOutboundEvents(),
        ).map((e) => e.type),
        [OmcHostMessageType.ping],
      );
      coordinator.poll(14130); // miss 1 -> sends ping #2
      expect(coordinator.missedHeartbeats, 1);
      coordinator.takeOutboundEvents();
      coordinator.poll(16130); // miss 2 -> sends ping #3
      expect(coordinator.missedHeartbeats, 2);
      coordinator.takeOutboundEvents();
      coordinator.poll(18130); // miss 3 -> liveness failure -> recovering
      expect(coordinator.status, MixerSessionStatus.recovering);
    },
  );

  test('protects gesture ownership, defers bank changes, and recovers leases', () {
    final coordinator = OmcHostCoordinator(gestureLeaseTimeoutMs: 5000);
    coordinator.onRouteEstablished(
      sourceId: 'net:1',
      routeGeneration: 3,
      nowMs: 0,
    );
    coordinator.handleInboundEnvelope(
      const OmcHostEnvelope(
        sessionId: 11,
        sequence: 1,
        payload: OmcWelcomePayload(
          hostMajor: 1,
          hostMinor: 0,
          assignedSessionId: 11,
          capabilities: 0x1FFF,
          adapterName: 'Cubase 16',
          hostVersion: '16.0.5',
        ),
      ),
      nowMs: 10,
    );
    _sendFullSnapshot(
      coordinator,
      sessionId: 11,
      revision: 1,
      track0Title: 'Lead Vox',
      track0Id: 'vox-1',
      track0Volume: 12000,
      nowMs: 20,
    );
    coordinator.takeOutboundEvents();

    final owner = Object();
    final lease = coordinator.beginGesture(
      domain: OmcHostDomain.mixer,
      slot: 0,
      paramIndex: 0,
      owner: owner,
      nowMs: 100,
    );
    expect(lease, isNotNull);
    expect(coordinator.hasHeldGestures, isTrue);
    expect(
      _decodeOutboundEnvelopes(
        coordinator.takeOutboundEvents(),
      ).map((e) => e.type),
      [OmcHostMessageType.gestureBegin],
    );

    // Ordinary fader feedback preserves active ownership and does not clobber strip.
    coordinator.handleRouterFeedback(
      const OmcHostFaderFeedback(strip: 0, value14: 2000),
      nowMs: 120,
    );
    expect(coordinator.mixerState.stripAt(0).volume.value14, 12000);
    expect(coordinator.isControlHeld(OmcHostDomain.mixer, 0, 0), isTrue);

    // Bank navigation is deferred while touch is active.
    expect(
      coordinator.requestBankNavigation(TransportAction.bankRight, nowMs: 130),
      isFalse,
    );
    expect(coordinator.deferredBankActionCount, 1);
    expect(coordinator.takeOutboundEvents(), isEmpty);

    // Valid update keeps updating while target identity matches.
    expect(
      coordinator.updateGesture(
        lease: lease!,
        action: const SurfaceVolumeAction(strip: 0, value14: 13500),
        nowMs: 140,
      ),
      isTrue,
    );
    coordinator.takeOutboundEvents();

    // Ending gesture emits immediate GESTURE_END and flushes deferred bank change.
    expect(
      coordinator.endGesture(lease: lease, finalValue14: 13500, nowMs: 160),
      isTrue,
    );
    expect(coordinator.hasHeldGestures, isFalse);
    expect(coordinator.deferredBankActionCount, 0);
    final endOut = _decodeOutboundEnvelopes(coordinator.takeOutboundEvents());
    expect(
      endOut.map((e) => e.type),
      containsAll(<OmcHostMessageType>[
        OmcHostMessageType.gestureEnd,
        OmcHostMessageType.snapshotRequest,
      ]),
    );

    // Complete replacement snapshot with DIFFERENT track identity at slot 0.
    _sendFullSnapshot(
      coordinator,
      sessionId: 11,
      revision: 2,
      track0Title: 'Keys',
      track0Id: 'keys-9',
      track0Volume: 9000,
      bankOffset: 8,
      nowMs: 200,
      seqStart: 30,
    );
    coordinator.takeOutboundEvents();

    // Stale lease targeting 'vox-1' cannot update or release 'keys-9'.
    expect(
      coordinator.updateGesture(
        lease: lease,
        action: const SurfaceVolumeAction(strip: 0, value14: 4000),
        nowMs: 210,
      ),
      isFalse,
    );
    expect(
      coordinator.endGesture(lease: lease, finalValue14: 4000, nowMs: 220),
      isFalse,
    );
    expect(coordinator.takeOutboundEvents(), isEmpty);

    // Abandoned gesture expires via bounded lease timeout and cancels on host.
    final lease2 = coordinator.beginGesture(
      domain: OmcHostDomain.mixer,
      slot: 0,
      paramIndex: 0,
      owner: Object(),
      nowMs: 300,
    );
    expect(lease2, isNotNull);
    coordinator.takeOutboundEvents();

    coordinator.poll(5300); // +5000 ms lease timeout
    expect(coordinator.hasHeldGestures, isFalse);
    final expiredOut = _decodeOutboundEnvelopes(
      coordinator.takeOutboundEvents(),
    );
    expect(expiredOut.map((e) => e.type), [OmcHostMessageType.gestureEnd]);
    expect(
      (expiredOut.first.payload as OmcGestureEndPayload).cancelled,
      isTrue,
    );
  });

  OmcHostCoordinator connected({int sessionId = 7}) {
    final coordinator = OmcHostCoordinator();
    coordinator.onRouteEstablished(
      sourceId: 'net:1',
      routeGeneration: 1,
      nowMs: 0,
    );
    _welcome(coordinator, sessionId: sessionId, nowMs: 10);
    _sendFullSnapshot(
      coordinator,
      sessionId: sessionId,
      revision: 1,
      nowMs: 260,
    );
    coordinator.takeOutboundEvents();
    expect(coordinator.status, MixerSessionStatus.ready);
    return coordinator;
  }

  List<OmcHostEnvelope> outbound(OmcHostCoordinator coordinator) =>
      _decodeOutboundEnvelopes(coordinator.takeOutboundEvents());

  group('manual resync', () {
    test('reloads the mixer while the surface stays usable', () {
      final coordinator = connected();
      expect(coordinator.resync(nowMs: 1000), isTrue);
      final request =
          outbound(coordinator).single.payload as OmcSnapshotRequestPayload;
      expect(request.reason, OmcHostSyncReason.manual);
      expect(request.scopeFlags & OmcHostSnapshotScope.mixer, isNonZero);
      expect(coordinator.isSurfaceLive, isTrue);
    });

    test('calls the host again after an incompatible answer', () {
      final coordinator = connected();
      _welcome(coordinator, sessionId: 8, major: 9, nowMs: 1000);
      expect(coordinator.status, MixerSessionStatus.incompatible);

      expect(coordinator.resync(nowMs: 2000), isTrue);
      expect(outbound(coordinator).single.type, OmcHostMessageType.hello);
      _welcome(coordinator, sessionId: 9, nowMs: 2010);
      expect(coordinator.status, MixerSessionStatus.synchronizing);
    });

    test('does nothing without a route', () {
      final coordinator = OmcHostCoordinator()..enableWaitingForRoute(nowMs: 0);
      expect(coordinator.resync(nowMs: 10), isFalse);
      expect(coordinator.takeOutboundEvents(), isEmpty);
    });
  });

  test('a host that restarts silently is picked up without user action', () {
    final coordinator = connected();
    var now = 260;
    while (coordinator.status != MixerSessionStatus.negotiating) {
      now += 100;
      expect(now, lessThan(12000));
      coordinator.poll(now);
    }
    expect(
      outbound(coordinator).map((e) => e.type),
      contains(OmcHostMessageType.hello),
    );
    _welcome(coordinator, sessionId: 8, nowMs: now);
    _sendFullSnapshot(coordinator, sessionId: 8, revision: 1, nowMs: now + 200);
    expect(coordinator.status, MixerSessionStatus.ready);
    expect(coordinator.diagnostics.sessions, 2);
    expect(coordinator.diagnostics.recoveries, 1);
    expect(coordinator.diagnostics.lastProblem, contains('heartbeat'));
  });

  group('a lost connection', () {
    test('keeps the last mixer on show until a new one loads', () {
      final coordinator = connected();
      final before = coordinator.mixerState.stripAt(0);
      expect(before.present, isTrue);
      coordinator.onTransportLost(nowMs: 1000);
      expect(coordinator.status, MixerSessionStatus.waitingForRoute);
      expect(coordinator.isSurfaceLive, isFalse);
      expect(coordinator.mixerState.stripAt(0).present, isTrue);
      expect(coordinator.mixerState.stripAt(0).title, before.title);
    });

    test('turning the protocol off still clears the mixer', () {
      final coordinator = connected();
      coordinator.disable(nowMs: 1000);
      expect(coordinator.mixerState.stripAt(0).present, isFalse);
    });
  });

  group('diagnostics', () {
    test('describe the negotiated session and the last snapshot', () {
      final coordinator = connected();
      final diagnostics = coordinator.diagnostics;
      expect(diagnostics.sessions, 1);
      expect(diagnostics.protocolVersion, const OmcHostVersion(1, 0));
      expect(diagnostics.snapshots, 1);
      expect(diagnostics.lastSnapshotMs, 250);
      expect(coordinator.lastHostRxMs, 260);
      expect(
        const OmcHostCapabilities(
          mask: OmcHostCapability.meter | OmcHostCapability.sends,
        ).names,
        ['Meters', 'Sends'],
      );
    });

    test('measure a snapshot the host sends by itself from its start', () {
      final coordinator = connected();
      coordinator.handleInboundEnvelope(
        const OmcHostEnvelope(
          sessionId: 7,
          sequence: 90,
          payload: OmcSnapshotBeginPayload(
            revision: 2,
            stripCount: 0,
            scopeFlags: OmcHostSnapshotScope.transport,
          ),
        ),
        nowMs: 5000,
      );
      coordinator.handleInboundEnvelope(
        const OmcHostEnvelope(
          sessionId: 7,
          sequence: 91,
          payload: OmcSnapshotEndPayload(revision: 2, itemCount: 0),
        ),
        nowMs: 5080,
      );
      expect(coordinator.diagnostics.lastSnapshotMs, 80);
    });

    test('count damaged frames, resends, and stale messages', () {
      final coordinator = connected();
      coordinator.handleLaneEvent(
        OmcHostLaneLinkFeedback(
          OmcHostCcFraming.buildCcUmp(
            OmcHostCcConstants.metadataChannel,
            OmcHostCcConstants.frameNackCc,
            3,
          ),
        ),
        nowMs: 300,
      );
      // An ordinary confirmation is not a failure.
      coordinator.handleLaneEvent(
        OmcHostLaneLinkFeedback(
          OmcHostCcFraming.buildCcUmp(
            OmcHostCcConstants.metadataChannel,
            OmcHostCcConstants.frameAckCc,
            4,
          ),
        ),
        nowMs: 301,
      );
      coordinator.resync(nowMs: 310);
      coordinator.handleLaneEvent(
        const OmcHostLaneFrameNacked(
          0,
          channel: OmcHostCcConstants.metadataChannel,
        ),
        nowMs: 320,
      );
      coordinator.handleInboundEnvelope(
        const OmcHostEnvelope(
          sessionId: 6,
          sequence: 1,
          payload: OmcPongPayload(nonce: 1, uptimeMs: 1),
        ),
        nowMs: 330,
      );
      expect(coordinator.diagnostics.damagedReceived, 1);
      expect(coordinator.diagnostics.damagedSent, 1);
      expect(coordinator.session.resends, 1);
      expect(coordinator.diagnostics.staleDropped, 1);
    });
  });

  test('OmcHostLaneFrameNacked triggers immediate retry before backoff', () {
    final coordinator = OmcHostCoordinator();
    coordinator.onRouteEstablished(
      sourceId: 'net:peer-1',
      routeGeneration: 1,
      nowMs: 100,
    );
    coordinator.takeOutboundEvents();

    // Link-layer NACK on control lane retries immediately without waiting for poll().
    coordinator.handleLaneEvent(
      const OmcHostLaneFrameNacked(
        0,
        channel: OmcHostCcConstants.controlChannel,
      ),
      nowMs: 110,
    );
    final retryOut = _decodeOutboundEnvelopes(coordinator.takeOutboundEvents());
    expect(retryOut.map((e) => e.type), [OmcHostMessageType.hello]);
  });
}
