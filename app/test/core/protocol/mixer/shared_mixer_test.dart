// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

import 'package:app/core/models/action_payload.dart';
import 'package:app/core/protocol/mcu/mcu_codec.dart';
import 'package:app/core/protocol/mcu/mcu_lcd_state.dart';
import 'package:app/core/protocol/mcu/mcu_meter_state.dart';
import 'package:app/core/protocol/mcu/mcu_surface_controller.dart';
import 'package:app/core/protocol/mcu/mcu_timecode_state.dart';
import 'package:app/core/protocol/mixer/mcu_mixer_adapter.dart';
import 'package:app/core/protocol/mixer/mixer_state.dart';
import 'package:app/core/protocol/mixer/omc_host_mixer_adapter.dart';
import 'package:app/core/protocol/mixer/surface_action_dispatcher.dart';
import 'package:app/core/protocol/omc_host/omc_host_capabilities.dart';
import 'package:app/core/protocol/omc_host/omc_host_coordinator.dart';
import 'package:app/core/protocol/omc_host/omc_host_message.dart';
import 'package:app/core/protocol/omc_host/omc_host_protocol_node.dart';
import 'package:app/core/protocol/omc_host/omc_host_session.dart';
import 'package:app/core/protocol/omc_host/omc_host_snapshot.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('Shared MixerState & Adapters', () {
    test(
      'distinguishes unknown, unavailable, disabled, and available states',
      () {
        const unknown = MixerParameterState.unknown;
        const unavailable = MixerParameterState.unavailable;
        const disabled = MixerParameterState.disabled;
        const available = MixerParameterState(
          availability: MixerAvailability.available,
          value14: 9352,
          display: '-6.00',
          units: 'dB',
        );
        expect(unknown.availability, MixerAvailability.unknown);
        expect(unavailable.availability, MixerAvailability.unavailable);
        expect(disabled.availability, MixerAvailability.disabled);
        expect(available.isAvailable, isTrue);
        expect(available.normalized, closeTo(9352 / 16383.0, 1e-6));
      },
    );

    test(
      'McuMixerAdapter and OmcHostMixerAdapter project equivalent mixer state',
      () {
        final mcuAdapter = McuMixerAdapter();
        mcuAdapter.applyFeedback(
          const McuLcdFeedback(
            0,
            McuLcdStrip(strip: 0, row0: 'Track 1', row1: 'Vocals'),
          ),
          nowMs: 100,
        );
        mcuAdapter.applyFeedback(const McuFaderFeedback(0, 12864), nowMs: 101);
        mcuAdapter.applyFeedback(
          const McuVPotRingFeedback(0, 0x16),
          nowMs: 102,
        );
        mcuAdapter.applyFeedback(
          const McuLampFeedback(0x10, McuLampState.on),
          nowMs: 103,
        );
        mcuAdapter.applyFeedback(
          const McuLampFeedback(0x5E, McuLampState.on),
          nowMs: 104,
        );
        mcuAdapter.applyFeedback(
          const McuMeterFeedback(
            0,
            6,
            state: McuMeterState(
              strip: 0,
              level: 6,
              aboveRange: false,
              overload: false,
              updatedAtMs: 105,
            ),
          ),
          nowMs: 105,
        );
        mcuAdapter.applyFeedback(
          const McuTimecodeFeedback(
            McuTimecodeState(
              timecode: '001.01.01.000',
              assignment: '01',
              hasTimecode: true,
              hasAssignment: true,
            ),
          ),
          nowMs: 106,
        );

        final mcuStrip = mcuAdapter.state.stripAt(0);
        expect(mcuStrip.present, isTrue);
        expect(mcuStrip.title, 'Vocals');
        expect(mcuStrip.volume.value14, 12864);
        expect(mcuStrip.volume.display, '0.00');
        expect(mcuStrip.pan.display, 'C');
        expect(mcuStrip.mute.boolValue, isTrue);
        expect(mcuStrip.meter.level, closeTo(0.5, 1e-6));
        expect(mcuAdapter.state.transport.playing.boolValue, isTrue);
        expect(mcuAdapter.state.transport.timeString, '001.01.01.000');

        // Scrubbing on bank shift clears meters and increments generation.
        mcuAdapter.beginBankShift(generation: 1, nowMs: 120);
        expect(mcuAdapter.state.bank.generation, 1);
        expect(
          mcuAdapter.state.stripAt(0).meter.availability,
          MixerAvailability.unknown,
        );

        // Equivalent OMC-HP snapshot projection.
        final omcAdapter = OmcHostMixerAdapter();
        omcAdapter.applySessionEvent(
          const OmcHostSessionEstablished(
            sessionId: 7,
            capabilities: OmcHostCapabilities(mask: 0x1FFF),
            adapterName: 'Cubase',
            hostVersion: '16.0.5',
          ),
          routeGeneration: 4,
          nowMs: 200,
        );
        expect(
          omcAdapter.state.session.status,
          MixerSessionStatus.synchronizing,
        );

        omcAdapter.applySnapshot(
          const OmcHostCommittedSnapshot(
            sessionId: 7,
            revision: 1,
            strips: {
              0: OmcStripStatePayload(
                revision: 1,
                slot: 0,
                present: true,
                channelType: OmcHostChannelType.audio,
                mixerIndex: 1,
                availabilityMask: 0x07FF,
                flags: OmcHostStripFlag.mute | OmcHostStripFlag.monitor,
                colorRgba: 0x112233FF,
                trackId: 'id-1',
                title: 'Vocals',
                volume14: 12864,
                volumeDisplay: '0.00',
                pan14: 8192,
                panDisplay: 'C',
              ),
            },
            parameters: [],
            bank: OmcBankStatePayload(
              revision: 1,
              bankOffset: 0,
              totalVisibleTracks: 16,
              followLocked: true,
              selectedSlot: 0,
              selectedTrackId: 'id-1',
            ),
            transport: OmcTransportStatePayload(
              revision: 1,
              flags: OmcHostTransportFlag.playing,
              bpmX100: 12000,
              timeString: '1.1.1.0',
              timeFormat: 'Bars+Beats',
            ),
            bufferedDeltas: [],
          ),
          nowMs: 210,
        );
        omcAdapter.applyRouterFeedback(
          const OmcHostMeterFeedback(strip: 0, level7: 64),
          nowMs: 211,
        );

        final omcStrip = omcAdapter.state.stripAt(0);
        expect(omcAdapter.state.session.status, MixerSessionStatus.ready);
        expect(omcStrip.title, mcuStrip.title);
        expect(omcStrip.volume.value14, mcuStrip.volume.value14);
        expect(omcStrip.volume.display, mcuStrip.volume.display);
        expect(omcStrip.pan.display, mcuStrip.pan.display);
        expect(omcStrip.mute.boolValue, mcuStrip.mute.boolValue);
        expect(omcStrip.monitor.boolValue, isTrue);
        expect(omcStrip.listen.availability, MixerAvailability.available);
        expect(omcStrip.listen.boolValue, isFalse);
        expect(omcAdapter.state.bank.followLocked, isTrue);
        expect(omcAdapter.state.transport.playing.boolValue, isTrue);

        // Sync from existing McuSurfaceController works cleanly.
        final controller = McuSurfaceController();
        controller.handleVoiceFeedback(const McuFaderFeedback(1, 9352), 300);
        mcuAdapter.syncFromController(controller, nowMs: 301);
        expect(mcuAdapter.state.stripAt(1).volume.value14, 9352);
      },
    );
  });

  group('SurfaceActionDispatcher', () {
    test(
      'translates actions for MCU and OMC-HP and enforces gesture lease context',
      () {
        final session = OmcHostSession();
        session.beginHandshake(clientName: 'Test', nowMs: 0);
        session.handleInbound(
          const OmcHostEnvelope(
            sessionId: 5,
            sequence: 0,
            payload: OmcWelcomePayload(
              hostMajor: 1,
              hostMinor: 0,
              assignedSessionId: 5,
              capabilities: 0x1FFF,
              adapterName: 'Cubase',
              hostVersion: '16.0.5',
            ),
          ),
        );
        final dispatcher = SurfaceActionDispatcher(omcSession: session);
        final owner = Object();

        // MCU translation preserves legacy 14-bit fader & button notes.
        final mcuRes = dispatcher.dispatch(
          protocol: SurfaceProtocol.mackieControl,
          action: const SurfaceVolumeAction(
            strip: 0,
            value14: 9352,
            isFinal: true,
          ),
          nowMs: 10,
        );
        expect(mcuRes.rejected, isFalse);
        expect(mcuRes.midiEvents.single.pitchBend14, 9352);

        final mcuRejected = dispatcher.dispatch(
          protocol: SurfaceProtocol.mackieControl,
          action: const SurfaceParameterAction(
            domain: OmcHostDomain.quickControl,
            slot: 0,
            paramIndex: 0,
            value14: 8000,
          ),
          nowMs: 11,
        );
        expect(mcuRejected.rejected, isTrue);

        // OMC-HP gesture lease validates route, session, trackId, and owner.
        final begin = dispatcher.beginGesture(
          protocol: SurfaceProtocol.openHostProtocol,
          routeGeneration: 2,
          hostSessionId: 5,
          trackId: 'track-1',
          domain: OmcHostDomain.mixer,
          slot: 0,
          paramIndex: 0,
          owner: owner,
          nowMs: 20,
        );
        expect(begin.rejected, isFalse);
        expect(begin.midiEvents, isNotEmpty);
        expect(dispatcher.hasLease(OmcHostDomain.mixer, 0, 0), isTrue);

        // Remapped trackId blocks fader motion & release cleanly.
        final remappedMove = dispatcher.dispatch(
          protocol: SurfaceProtocol.openHostProtocol,
          action: const SurfaceVolumeAction(strip: 0, value14: 8000),
          nowMs: 21,
          currentRouteGeneration: 2,
          currentHostSessionId: 5,
          currentTrackId: 'track-9',
          owner: owner,
        );
        expect(remappedMove.rejected, isTrue);

        final remappedEnd = dispatcher.endGesture(
          protocol: SurfaceProtocol.openHostProtocol,
          currentRouteGeneration: 2,
          currentHostSessionId: 5,
          currentTrackId: 'track-9',
          domain: OmcHostDomain.mixer,
          slot: 0,
          paramIndex: 0,
          owner: owner,
          finalValue14: 8000,
          nowMs: 22,
        );
        expect(remappedEnd.rejected, isTrue);
        expect(dispatcher.hasLease(OmcHostDomain.mixer, 0, 0), isFalse);

        // Clean gesture begin -> move -> end succeeds and emits immediate release.
        dispatcher.beginGesture(
          protocol: SurfaceProtocol.openHostProtocol,
          routeGeneration: 2,
          hostSessionId: 5,
          trackId: 'track-9',
          domain: OmcHostDomain.mixer,
          slot: 0,
          paramIndex: 0,
          owner: owner,
          nowMs: 30,
        );
        final cleanMove = dispatcher.dispatch(
          protocol: SurfaceProtocol.openHostProtocol,
          action: const SurfaceVolumeAction(
            strip: 0,
            value14: 10000,
            isFinal: false,
          ),
          nowMs: 31,
          currentRouteGeneration: 2,
          currentHostSessionId: 5,
          currentTrackId: 'track-9',
          owner: owner,
        );
        expect(cleanMove.rejected, isFalse);
        expect(cleanMove.midiEvents.single.pitchBend14, 10000);

        final cleanEnd = dispatcher.endGesture(
          protocol: SurfaceProtocol.openHostProtocol,
          currentRouteGeneration: 2,
          currentHostSessionId: 5,
          currentTrackId: 'track-9',
          domain: OmcHostDomain.mixer,
          slot: 0,
          paramIndex: 0,
          owner: owner,
          finalValue14: 10000,
          nowMs: 32,
        );
        expect(cleanEnd.rejected, isFalse);
        expect(cleanEnd.midiEvents, isNotEmpty);

        // OMC-HP transport and extended parameter dispatch succeed.
        final qcRes = dispatcher.dispatch(
          protocol: SurfaceProtocol.openHostProtocol,
          action: const SurfaceParameterAction(
            domain: OmcHostDomain.quickControl,
            slot: 0,
            paramIndex: 1,
            value14: 8192,
            isFinal: true,
          ),
          nowMs: 40,
        );
        expect(qcRes.rejected, isFalse);
        expect(qcRes.midiEvents.length, 2);

        final transportRes = dispatcher.dispatch(
          protocol: SurfaceProtocol.openHostProtocol,
          action: const SurfaceTransportButtonAction(
            action: TransportAction.play,
            pressed: true,
          ),
          nowMs: 41,
        );
        expect(transportRes.rejected, isFalse);
        expect(transportRes.midiEvents.single.channel, 9);
      },
    );

    test(
      'OmcHostMixerAdapter & Coordinator project and protect QC, EQ & Sends parameters',
      () {
        final coordinator = OmcHostCoordinator();
        coordinator.enableWaitingForRoute(nowMs: 0);
        coordinator.onRouteEstablished(
          sourceId: 'usb-1',
          routeGeneration: 1,
          nowMs: 1,
        );
        coordinator.takeOutboundEvents();

        coordinator.handleInboundEnvelope(
          const OmcHostEnvelope(
            sessionId: 0,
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
          nowMs: 2,
        );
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
          nowMs: 3,
        );
        coordinator.handleInboundEnvelope(
          const OmcHostEnvelope(
            sessionId: 42,
            sequence: 3,
            payload: OmcStripStatePayload(
              revision: 1,
              slot: 0,
              present: true,
              trackId: 'tr-1',
              title: 'Lead Vox',
              availabilityMask: 0x3FFF,
              flags: OmcHostStripFlag.selected,
              volume14: 12000,
            ),
          ),
          nowMs: 4,
        );
        coordinator.handleInboundEnvelope(
          const OmcHostEnvelope(
            sessionId: 42,
            sequence: 4,
            payload: OmcParameterStatePayload(
              revision: 1,
              domain: OmcHostDomain.quickControl,
              slot: 0,
              paramIndex: 2,
              availability: OmcHostValueAvailability.available,
              value14: 8192,
              label: 'Drive',
              display: '50%',
              units: '%',
            ),
          ),
          nowMs: 5,
        );
        coordinator.handleInboundEnvelope(
          const OmcHostEnvelope(
            sessionId: 42,
            sequence: 5,
            payload: OmcParameterStatePayload(
              revision: 1,
              domain: OmcHostDomain.quickControl,
              slot: 1,
              paramIndex: 0,
              availability: OmcHostValueAvailability.available,
              value14: 4000,
              label: 'Cutoff',
              display: '1.2 kHz',
              units: 'Hz',
            ),
          ),
          nowMs: 6,
        );
        coordinator.handleInboundEnvelope(
          const OmcHostEnvelope(
            sessionId: 42,
            sequence: 6,
            payload: OmcParameterStatePayload(
              revision: 1,
              domain: OmcHostDomain.eq,
              slot: 0,
              paramIndex: 1,
              availability: OmcHostValueAvailability.available,
              value14: 9000,
              label: 'Low Freq',
              display: '120 Hz',
              units: 'Hz',
            ),
          ),
          nowMs: 7,
        );
        coordinator.handleInboundEnvelope(
          const OmcHostEnvelope(
            sessionId: 42,
            sequence: 7,
            payload: OmcParameterStatePayload(
              revision: 1,
              domain: OmcHostDomain.send,
              slot: 0,
              paramIndex: 0,
              availability: OmcHostValueAvailability.available,
              value14: 6000,
              label: 'Hall Verb',
              display: '-12.0 dB',
              units: 'dB',
            ),
          ),
          nowMs: 8,
        );
        coordinator.handleInboundEnvelope(
          const OmcHostEnvelope(
            sessionId: 42,
            sequence: 8,
            payload: OmcSnapshotEndPayload(revision: 1, itemCount: 5),
          ),
          nowMs: 9,
        );

        final state = coordinator.mixerState;
        expect(state.selectedStrip?.trackId, 'tr-1');
        expect(state.quickControls()[2].label, 'Drive');
        expect(state.quickControls(focused: true)[0].label, 'Cutoff');
        expect(state.hasFocusedQuickControls, isTrue);
        expect(state.channelEq().bands[0].frequency.display, '120 Hz');
        expect(state.sends()[0].destination, 'Hall Verb');
        expect(state.sends()[0].level.display, '-12.0 dB');

        // Active gesture lease protects QC parameter from remote echo overwrite.
        final owner = Object();
        final lease = coordinator.beginGesture(
          domain: OmcHostDomain.quickControl,
          slot: 0,
          paramIndex: 2,
          owner: owner,
          nowMs: 10,
        );
        expect(lease, isNotNull);

        coordinator.handleInboundEnvelope(
          OmcHostEnvelope(
            sessionId: 42,
            sequence: 9,
            payload: OmcDeltaPayload(
              revision: 2,
              kind: OmcHostDeltaKind.parameter,
              slot: (OmcHostDomain.quickControl.id << 4) | 0,
              fieldOrParam: 2,
              availability: OmcHostValueAvailability.available,
              value14: 1000,
              text: '10%',
              units: '%',
            ),
          ),
          nowMs: 11,
        );
        expect(coordinator.mixerState.quickControls()[2].value14, 8192);

        // Ending gesture allows subsequent delta to update state.
        expect(
          coordinator.endGesture(lease: lease!, finalValue14: 11000, nowMs: 12),
          isTrue,
        );
        coordinator.handleInboundEnvelope(
          OmcHostEnvelope(
            sessionId: 42,
            sequence: 10,
            payload: OmcDeltaPayload(
              revision: 3,
              kind: OmcHostDeltaKind.parameter,
              slot: (OmcHostDomain.quickControl.id << 4) | 0,
              fieldOrParam: 2,
              availability: OmcHostValueAvailability.available,
              value14: 11500,
              text: '70%',
              units: '%',
            ),
          ),
          nowMs: 13,
        );
        expect(coordinator.mixerState.quickControls()[2].value14, 11500);
        expect(coordinator.mixerState.quickControls()[2].display, '70%');

        // Standalone PARAMETER_STATE updates label/units outside snapshots when unheld.
        coordinator.handleInboundEnvelope(
          const OmcHostEnvelope(
            sessionId: 42,
            sequence: 11,
            payload: OmcParameterStatePayload(
              revision: 4,
              domain: OmcHostDomain.quickControl,
              slot: 0,
              paramIndex: 2,
              availability: OmcHostValueAvailability.available,
              value14: 12000,
              label: 'Saturation',
              display: '73%',
              units: '%',
            ),
          ),
          nowMs: 14,
        );
        expect(coordinator.mixerState.quickControls()[2].label, 'Saturation');
        expect(coordinator.mixerState.quickControls()[2].value14, 12000);

        // Distinct, collision-free 14-bit CC pairs for every QC/EQ/Send slot.
        final seenQc = <int>{};
        for (var s = 0; s < 2; s++) {
          for (var p = 0; p < 8; p++) {
            final msb = SurfaceActionDispatcher.extendedCcMsb(
              OmcHostDomain.quickControl,
              s,
              p,
            );
            expect(msb, inInclusiveRange(16, 31));
            expect(seenQc.add(msb!), isTrue);
          }
        }
        final seenEq = <int>{};
        for (var b = 0; b < 4; b++) {
          for (var p = 0; p < 5; p++) {
            final msb = SurfaceActionDispatcher.extendedCcMsb(
              OmcHostDomain.eq,
              b,
              p,
            );
            expect(msb, inInclusiveRange(0, 20));
            expect(seenEq.add(msb!), isTrue);
          }
        }
        final eqBypassMsb = SurfaceActionDispatcher.extendedCcMsb(
          OmcHostDomain.eq,
          MixerState.eqBypassSlot,
          0,
        );
        expect(eqBypassMsb, 20);
        expect(seenEq.add(eqBypassMsb!), isTrue);

        final seenSends = <int>{};
        for (var s = 0; s < 8; s++) {
          for (var p = 0; p < 4; p++) {
            final msb = SurfaceActionDispatcher.extendedCcMsb(
              OmcHostDomain.send,
              s,
              p,
            );
            expect(msb, inInclusiveRange(0, 31));
            expect(seenSends.add(msb!), isTrue);
          }
        }
      },
    );
  });
}
