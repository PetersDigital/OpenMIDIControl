// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

import 'dart:async';
import 'dart:typed_data';

import 'package:app/core/models/action_payload.dart';
import 'package:app/core/models/page_templates.dart';
import 'package:app/core/protocol/mixer/mixer_state.dart';
import 'package:app/core/protocol/omc_host/omc_host_cc_transport.dart';
import 'package:app/core/protocol/omc_host/omc_host_message.dart';
import 'package:app/ui/header_transport_state.dart';
import 'package:app/ui/layout_state.dart';
import 'package:app/ui/midi_service.dart';
import 'package:app/ui/midi_settings_state.dart';
import 'package:app/ui/widgets/mcu_mixer_surface.dart';
import 'package:app/ui/widgets/mcu_timecode_display.dart';
import 'package:app/ui/widgets/omc_extended_pages.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

Future<
  ({
    List<OmcHostEnvelope> envelopes,
    List<int> surfaceWords,
    List<int> genericWords,
  })
>
_bindMockOmcSession({
  required WidgetTester tester,
  required MidiService midi,
  required ProviderContainer container,
  int stripCount = 10,
  List<OmcParameterStatePayload> parameters = const [],
  OmcTransportStatePayload? transport,
}) async {
  const channel = MethodChannel('com.petersdigital.openmidicontrol/midi');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final rxControl = OmcHostCcLaneReceiver(
    channel: OmcHostCcConstants.controlChannel,
  );
  final envelopes = <OmcHostEnvelope>[];
  final surfaceWords = <int>[];
  final genericWords = <int>[];

  messenger.setMockMethodCallHandler(channel, (call) async {
    if (call.method == 'getMcuRouteGeneration') return 42;
    if (call.method == 'sendMidiBatch') {
      final data = call.arguments['events'] as Int64List;
      for (var i = 0; i < data.length; i += 2) {
        genericWords.add(data[i]);
      }
    }
    if (call.method == 'sendMcuBatch') {
      final data = call.arguments['events'] as Int64List;
      for (var i = 0; i < data.length; i += 2) {
        final word = data[i];
        surfaceWords.add(word);
        final status = (word >> 16) & 0xF0;
        final ch = (word >> 16) & 0x0F;
        if (status == 0xB0 && ch == OmcHostCcConstants.controlChannel) {
          final cc = (word >> 8) & 0x7F;
          final val = word & 0x7F;
          final event = rxControl.handleCc(cc, val);
          if (event is OmcHostLaneEnvelopeReady) {
            envelopes.add(event.envelope);
            final marker = event.ackUmp & 0x7F;
            scheduleMicrotask(() {
              midi.omcCoordinator.handleLaneEvent(
                OmcHostLaneFrameAcked(marker),
                nowMs: 100,
              );
            });
          } else if (event is OmcHostLaneLinkFeedback) {
            final marker = event.replyUmp & 0x7F;
            scheduleMicrotask(() {
              midi.omcCoordinator.handleLaneEvent(
                OmcHostLaneFrameAcked(marker),
                nowMs: 100,
              );
            });
          }
        }
      }
    }
    return null;
  });
  addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

  await container
      .read(midiRouteBindingsProvider.notifier)
      .setSurface(McuSurfaceRoute.wired);
  await container
      .read(surfaceProtocolBindingsProvider.notifier)
      .setWired(SurfaceProtocol.openHostProtocol);

  var seq = 1;
  void push(OmcHostPayload payload) {
    midi.omcCoordinator.handleInboundEnvelope(
      OmcHostEnvelope(
        sessionId: payload is OmcWelcomePayload ? 0 : 77,
        sequence: seq++,
        payload: payload,
      ),
      nowMs: seq * 10,
    );
  }

  push(
    const OmcWelcomePayload(
      hostMajor: 1,
      hostMinor: 0,
      assignedSessionId: 77,
      capabilities: 0x1FFF,
      adapterName: 'Cubase 16',
      hostVersion: '16.0.5',
    ),
  );
  push(
    OmcSnapshotBeginPayload(
      revision: 1,
      stripCount: stripCount,
      scopeFlags: OmcHostSnapshotScope.all,
    ),
  );
  for (var i = 0; i < stripCount; i++) {
    final isMaster = i == 8;
    final isMidi = i == 1;
    final flags = (i == 0
        ? (OmcHostStripFlag.selected |
              OmcHostStripFlag.record |
              OmcHostStripFlag.automationRead |
              OmcHostStripFlag.clip)
        : 0);
    push(
      OmcStripStatePayload(
        revision: 1,
        slot: i,
        present: i < 9,
        trackId: isMaster ? 'master' : 'tr-$i',
        mixerIndex: i,
        channelType: isMaster
            ? OmcHostChannelType.output
            : isMidi
            ? OmcHostChannelType.midi
            : OmcHostChannelType.audio,
        title: isMaster
            ? 'Stereo Out'
            : i == 0
            ? 'Lead Vox Dry'
            : 'Track ${i + 1}',
        colorRgba: i == 0 ? 0xFF4C8DF6 : 0xFF708090,
        availabilityMask: 0x3FFF,
        flags: flags,
        volume14: 11000,
        volumeDisplay: isMaster ? '0.00 dB' : '-3.20 dB',
        pan14: isMidi ? 0 : 8192,
        panDisplay: isMidi ? 'Off' : 'C',
      ),
    );
  }
  for (final p in parameters) {
    push(p);
  }
  if (transport != null) {
    push(transport);
  }
  push(
    OmcSnapshotEndPayload(
      revision: 1,
      itemCount: stripCount + parameters.length + (transport == null ? 0 : 1),
    ),
  );

  midi.omcCoordinator.poll(200);
  await tester.pump();
  for (var i = 0; i < 12; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
  envelopes.clear();
  surfaceWords.clear();
  genericWords.clear();
  return (
    envelopes: envelopes,
    surfaceWords: surfaceWords,
    genericWords: genericWords,
  );
}

void main() {
  testWidgets(
    'Phase 5 §5.1–§5.4 & Gate: Mixer, Quick Controls, EQ, Sends render host state and cancel active touch on page switch',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(900, 700);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      SharedPreferences.setMockInitialValues({});

      final midi = MidiService(useBackgroundWorker: false);
      addTearDown(midi.dispose);
      final container = ProviderContainer(
        overrides: [midiServiceProvider.overrideWithValue(midi)],
      );
      addTearDown(container.dispose);

      container
          .read(layoutStateProvider.notifier)
          .addPageFromTemplate(
            FactoryPageTemplates.byId(PageTemplateId.mcuMixer8Track),
          );
      final pageId = container.read(layoutStateProvider).pages.last.id;

      final capture = await _bindMockOmcSession(
        tester: tester,
        midi: midi,
        container: container,
        parameters: const [
          OmcParameterStatePayload(
            revision: 1,
            domain: OmcHostDomain.quickControl,
            slot: 0,
            paramIndex: 0,
            availability: OmcHostValueAvailability.available,
            value14: 8192,
            label: 'Filter Cutoff',
            display: '1.2 kHz',
            units: 'Hz',
          ),
          OmcParameterStatePayload(
            revision: 1,
            domain: OmcHostDomain.quickControl,
            slot: 0,
            paramIndex: 1,
            availability: OmcHostValueAvailability.available,
            value14: 4096,
            label: 'Resonance',
            display: '25%',
            units: '%',
          ),
          OmcParameterStatePayload(
            revision: 1,
            domain: OmcHostDomain.quickControl,
            slot: 0,
            paramIndex: 2,
            availability: OmcHostValueAvailability.unavailable,
            value14: 0,
            label: 'Empty Slot',
            display: '',
            units: '',
          ),
          OmcParameterStatePayload(
            revision: 1,
            domain: OmcHostDomain.quickControl,
            slot: 1,
            paramIndex: 0,
            availability: OmcHostValueAvailability.available,
            value14: 12000,
            label: 'Focus Macro',
            display: '73%',
            units: '%',
          ),
          OmcParameterStatePayload(
            revision: 1,
            domain: OmcHostDomain.eq,
            slot: MixerState.eqBypassSlot,
            paramIndex: 0,
            availability: OmcHostValueAvailability.available,
            value14: 0,
            label: 'Bypass',
            display: 'Off',
            units: '',
          ),
          OmcParameterStatePayload(
            revision: 1,
            domain: OmcHostDomain.eq,
            slot: 0,
            paramIndex: 0,
            availability: OmcHostValueAvailability.available,
            value14: 16383,
            label: 'Band 1 On',
            display: 'On',
            units: '',
          ),
          OmcParameterStatePayload(
            revision: 1,
            domain: OmcHostDomain.eq,
            slot: 0,
            paramIndex: 1,
            availability: OmcHostValueAvailability.available,
            value14: 6000,
            label: 'Freq',
            display: '180 Hz',
            units: 'Hz',
          ),
          OmcParameterStatePayload(
            revision: 1,
            domain: OmcHostDomain.eq,
            slot: 0,
            paramIndex: 2,
            availability: OmcHostValueAvailability.available,
            value14: 10000,
            label: 'Gain',
            display: '+3.5 dB',
            units: 'dB',
          ),
          OmcParameterStatePayload(
            revision: 1,
            domain: OmcHostDomain.eq,
            slot: 0,
            paramIndex: 3,
            availability: OmcHostValueAvailability.available,
            value14: 8192,
            label: 'Q',
            display: '1.40',
            units: '',
          ),
          OmcParameterStatePayload(
            revision: 1,
            domain: OmcHostDomain.eq,
            slot: 0,
            paramIndex: 4,
            availability: OmcHostValueAvailability.available,
            value14: 1,
            label: 'Type',
            display: 'Bell',
            units: '',
          ),
          OmcParameterStatePayload(
            revision: 1,
            domain: OmcHostDomain.send,
            slot: 0,
            paramIndex: 0,
            availability: OmcHostValueAvailability.available,
            value14: 11000,
            label: 'Hall Verb',
            display: '-4.8 dB',
            units: 'dB',
          ),
          OmcParameterStatePayload(
            revision: 1,
            domain: OmcHostDomain.send,
            slot: 0,
            paramIndex: 1,
            availability: OmcHostValueAvailability.available,
            value14: 16383,
            label: 'Enable',
            display: 'On',
            units: '',
          ),
          OmcParameterStatePayload(
            revision: 1,
            domain: OmcHostDomain.send,
            slot: 0,
            paramIndex: 2,
            availability: OmcHostValueAvailability.available,
            value14: 16383,
            label: 'Pre/Post',
            display: 'Pre',
            units: '',
          ),
          OmcParameterStatePayload(
            revision: 1,
            domain: OmcHostDomain.send,
            slot: 0,
            paramIndex: 3,
            availability: OmcHostValueAvailability.available,
            value14: 8192,
            label: 'Pan',
            display: 'C',
            units: '',
          ),
        ],
      );

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            home: Scaffold(
              body: McuMixerSurface(
                pageId: pageId,
                isActive: true,
                isMobile: false,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      capture.envelopes.clear();
      capture.surfaceWords.clear();

      // §5.1 Mixer page assertions: full names >7 chars, MIDI Off, Stereo Out, sub-page tabs.
      expect(find.text('MIX'), findsOneWidget);
      expect(find.text('QC'), findsOneWidget);
      expect(find.text('EQ'), findsOneWidget);
      expect(find.text('SENDS'), findsOneWidget);
      expect(find.text('Lead Vox Dry'), findsOneWidget);
      // The first strip is reported clipped, so its readout shows the clip.
      expect(find.text('-3.20 dB'), findsNWidgets(7));
      expect(find.text('CLIP'), findsOneWidget);
      expect(find.text('Off'), findsOneWidget);
      expect(find.text('STEREO OUT'), findsOneWidget);
      expect(find.text('0.00 dB'), findsOneWidget);

      // Phase 5 Gate: hold a fader on MIX page, then switch to QC page.
      final faders = find.byType(McuLineFader).hitTestable();
      expect(faders, findsWidgets);
      final faderRect = tester.getRect(faders.first);
      final heldTouch = await tester.startGesture(faderRect.center);
      await tester.pump();
      expect(midi.omcCoordinator.hasHeldGestures, isTrue);

      await tester.tap(find.text('QC'));
      await tester.pumpAndSettle();
      for (var i = 0; i < 12; i++) {
        await tester.pump(const Duration(milliseconds: 110));
      }

      // Held gesture must have ended cleanly when leaving MIX page.
      expect(midi.omcCoordinator.hasHeldGestures, isFalse);
      final gestureEnds = capture.envelopes
          .map((e) => e.payload)
          .whereType<OmcGestureEndPayload>()
          .toList();
      expect(gestureEnds, isNotEmpty);
      capture.envelopes.clear();
      capture.surfaceWords.clear();

      // Further pointer moves on the old held pointer must NOT emit parameter CCs.
      await heldTouch.moveBy(const Offset(50, -30));
      await heldTouch.up();
      await tester.pump();
      expect(
        capture.surfaceWords.where(
          (w) => ((w >> 16) & 0x0F) == OmcHostCcConstants.quickControlChannel,
        ),
        isEmpty,
      );

      // §5.2 Quick Controls assertions.
      expect(find.text('Filter Cutoff'), findsOneWidget);
      expect(find.text('1.2 kHz'), findsOneWidget);
      expect(find.text('UNAVAILABLE'), findsWidgets);
      expect(find.text('Track QC'), findsOneWidget);

      await tester.tap(find.text('Track QC'));
      await tester.pumpAndSettle();
      expect(find.text('Focused QC'), findsOneWidget);
      expect(find.text('Focus Macro'), findsOneWidget);
      expect(find.text('73%'), findsOneWidget);

      // Phase 5 Gate on extended slider: hold QC slider, switch QC -> EQ, assert cancelled OmcGestureEndPayload.
      final qcSlider = tester.getRect(find.byKey(const ValueKey('qc_1_0')));
      final heldQc = await tester.startGesture(qcSlider.center);
      await tester.pump();
      expect(midi.omcCoordinator.hasHeldGestures, isTrue);
      capture.envelopes.clear();

      // §5.3 Channel EQ assertions & dispatch.
      await tester.tap(find.text('EQ'));
      await tester.pumpAndSettle();
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 110));
      }
      expect(midi.omcCoordinator.hasHeldGestures, isFalse);
      expect(
        capture.envelopes
            .map((e) => e.payload)
            .whereType<OmcGestureEndPayload>()
            .where(
              (p) => p.cancelled && p.domain == OmcHostDomain.quickControl,
            ),
        isNotEmpty,
      );
      capture.surfaceWords.clear();
      await heldQc.moveBy(const Offset(30, 0));
      await heldQc.up();
      await tester.pump();
      expect(
        capture.surfaceWords.where(
          (w) => ((w >> 16) & 0x0F) == OmcHostCcConstants.eqChannel,
        ),
        isEmpty,
      );

      expect(find.text('EQ ACTIVE'), findsOneWidget);
      expect(find.text('BAND 1'), findsOneWidget);
      expect(find.text('Bell'), findsOneWidget);
      expect(find.text('180 Hz'), findsOneWidget);
      expect(find.text('+3.5 dB'), findsOneWidget);
      expect(find.text('1.40'), findsOneWidget);

      capture.surfaceWords.clear();
      await tester.tap(find.text('EQ ACTIVE'));
      await tester.pump();
      expect(
        capture.surfaceWords.where(
          (w) => ((w >> 16) & 0x0F) == OmcHostCcConstants.eqChannel,
        ),
        hasLength(2),
      );

      // §5.4 Sends assertions & dispatch.
      await tester.tap(find.text('SENDS'));
      await tester.pumpAndSettle();
      expect(find.text('S1 ON'), findsOneWidget);
      expect(find.text('Hall Verb'), findsWidgets);
      expect(find.text('-4.8 dB'), findsOneWidget);
      expect(find.text('PRE'), findsOneWidget);

      capture.surfaceWords.clear();
      await tester.tap(find.text('PRE'));
      await tester.pump();
      expect(
        capture.surfaceWords.where(
          (w) => ((w >> 16) & 0x0F) == OmcHostCcConstants.sendChannel,
        ),
        hasLength(2),
      );
      expect(capture.genericWords, isEmpty);
    },
  );

  testWidgets(
    'Phase 5 §5.5: Transport display reflects OMC-HP state without altering Generic MIDI routing',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(900, 700);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      SharedPreferences.setMockInitialValues({});

      final midi = MidiService(useBackgroundWorker: false);
      addTearDown(midi.dispose);
      final container = ProviderContainer(
        overrides: [midiServiceProvider.overrideWithValue(midi)],
      );
      addTearDown(container.dispose);

      // Assign Generic CC to Play header button to ensure Generic bindings stay intact.
      await container
          .read(headerTransportMappingsProvider.notifier)
          .setAssignment(
            HeaderTransportRole.play,
            const CcPayload(channel: 1, cc: 64),
          );

      final capture = await _bindMockOmcSession(
        tester: tester,
        midi: midi,
        container: container,
        stripCount: 2,
        transport: const OmcTransportStatePayload(
          revision: 1,
          flags: OmcHostTransportFlag.playing | OmcHostTransportFlag.cycle,
          bpmX100: 12800,
          timeString: '004.02.01.000',
          timeFormat: 'bars',
        ),
      );

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const MaterialApp(home: Scaffold(body: McuTimecodeDisplay())),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('004.02.01.000'), findsOneWidget);
      expect(find.text('128 BPM'), findsOneWidget);
      expect(
        container.read(
          headerTransportMappingsProvider,
        )[HeaderTransportRole.play],
        const CcPayload(channel: 1, cc: 64),
      );
      expect(capture.genericWords, isEmpty);
    },
  );

  testWidgets(
    'unmounting OmcQuickControlsPage mid-drag releases gesture without setState error',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      final midi = MidiService();
      addTearDown(midi.dispose);
      final container = ProviderContainer(
        overrides: [midiServiceProvider.overrideWithValue(midi)],
      );
      addTearDown(container.dispose);

      await _bindMockOmcSession(
        tester: tester,
        midi: midi,
        container: container,
        stripCount: 1,
        parameters: const [
          OmcParameterStatePayload(
            revision: 1,
            domain: OmcHostDomain.quickControl,
            slot: 0,
            paramIndex: 0,
            availability: OmcHostValueAvailability.available,
            value14: 4096,
            label: 'Resonance',
            display: '25%',
            units: '%',
          ),
        ],
      );

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const MaterialApp(
            home: Scaffold(body: OmcQuickControlsPage(isActive: true)),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final sliderFinder = find.text('Resonance');
      expect(sliderFinder, findsOneWidget);
      final center = tester.getCenter(sliderFinder);
      final gesture = await tester.startGesture(center);
      await gesture.moveBy(const Offset(40, 0));
      await tester.pump();

      // Unmount while pointer is still down; should cancel cleanly without throwing.
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const MaterialApp(home: Scaffold(body: SizedBox.shrink())),
        ),
      );
      await tester.pumpAndSettle();
      await gesture.up();
    },
  );
}
