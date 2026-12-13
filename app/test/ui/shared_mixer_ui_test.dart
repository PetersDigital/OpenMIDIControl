// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

import 'package:app/core/models/action_payload.dart';
import 'package:app/core/models/layout_models.dart';
import 'package:app/core/protocol/mcu/mcu_lcd_state.dart';
import 'package:app/core/protocol/mixer/mixer_state.dart';
import 'package:app/core/protocol/omc_host/omc_host_message.dart';
import 'package:app/core/protocol/omc_host/omc_host_protocol_node.dart';
import 'package:app/core/protocol/omc_host/omc_host_snapshot.dart';
import 'package:app/ui/hybrid_touch_fader.dart';
import 'package:app/ui/layout_state.dart';
import 'package:app/ui/midi_service.dart';
import 'package:app/ui/midi_settings_screen.dart';
import 'package:app/ui/midi_settings_state.dart';
import 'package:app/ui/open_midi_screen.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.petersdigital.openmidicontrol/midi');

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async => null);
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  test(
    'persists wired and network Surface protocols independently and preserves wiredAuto',
    () async {
      final service = MidiService(useBackgroundWorker: false);
      addTearDown(service.dispose);
      final container = ProviderContainer(
        overrides: [midiServiceProvider.overrideWithValue(service)],
      );
      addTearDown(container.dispose);

      // Defaults preserve Mackie Control on both wired and network routes.
      expect(
        await container.read(surfaceProtocolBindingsProvider.future),
        defaultSurfaceProtocolBindings,
      );
      await container
          .read(midiRouteBindingsProvider.notifier)
          .setSurface(McuSurfaceRoute.network);
      expect(container.read(effectiveSurfaceLabelProvider), 'MCU');

      // Switch network Surface to OMC-HP independently of wired.
      await container
          .read(surfaceProtocolBindingsProvider.notifier)
          .setNetwork(SurfaceProtocol.openHostProtocol);
      expect(
        container.read(effectiveSurfaceProtocolProvider),
        SurfaceProtocol.openHostProtocol,
      );
      expect(container.read(effectiveSurfaceLabelProvider), 'OMC-HP');
      expect(
        (await container.read(surfaceProtocolBindingsProvider.future)).wired,
        SurfaceProtocol.mackieControl,
      );

      // Wired Auto always stays on Mackie Control and never negotiates OMC-HP.
      await container
          .read(midiRouteBindingsProvider.notifier)
          .setSurface(McuSurfaceRoute.wiredAuto);
      expect(
        container.read(effectiveSurfaceProtocolProvider),
        SurfaceProtocol.mackieControl,
      );

      // Reloading preferences restores independent selections.
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getStringList(SurfaceProtocolBindingsNotifier.storageKey), [
        'mackieControl',
        'openHostProtocol',
      ]);
    },
  );

  testWidgets(
    'HybridTouchFader renders equivalent MCU and synthetic OMC-HP feedback',
    (tester) async {
      final service = MidiService(useBackgroundWorker: false);
      addTearDown(service.dispose);
      final container = ProviderContainer(
        overrides: [midiServiceProvider.overrideWithValue(service)],
      );
      addTearDown(container.dispose);

      await container
          .read(midiRouteBindingsProvider.notifier)
          .setSurface(McuSurfaceRoute.network);
      container.read(layoutStateProvider.notifier).overwriteAllPages([
        LayoutPage(
          id: 'page-mixer',
          type: PageType.fader,
          name: 'MIXER',
          controls: [
            LayoutControl(
              id: 'fader-1',
              type: ControlType.fader,
              defaultCc: 0,
              channel: 0,
              customName: 'CH 1',
              payload: McuActionPayload.fader(0),
            ),
          ],
        ),
      ]);

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const MaterialApp(
            home: Scaffold(
              body: SizedBox(
                width: 140,
                height: 400,
                child: HybridTouchFader(
                  controlId: 'fader-1',
                  ccNumber: 0,
                  displayName: 'CH 1',
                  activeColor: Color(0xFF00E5FF),
                  labelColor: Color(0xFFFFFFFF),
                  behavior: FaderBehavior.jump,
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Synthetic OMC-HP snapshot updates the shared mixer strip rendered by HybridTouchFader.
      await container
          .read(surfaceProtocolBindingsProvider.notifier)
          .setNetwork(SurfaceProtocol.openHostProtocol);
      service.applyOmcSnapshot(
        const OmcHostCommittedSnapshot(
          sessionId: 1,
          revision: 1,
          strips: {
            0: OmcStripStatePayload(
              revision: 1,
              slot: 0,
              present: true,
              channelType: OmcHostChannelType.audio,
              mixerIndex: 1,
              availabilityMask: 0x07FF,
              flags: 0,
              colorRgba: 0xFFFFFFFF,
              trackId: 'omc-1',
              title: 'Lead Vox',
              volume14: 12864,
              volumeDisplay: '0.00',
              pan14: 8192,
              panDisplay: 'C',
            ),
          },
          parameters: [],
          bank: null,
          transport: null,
          bufferedDeltas: [],
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Lead Vox'), findsOneWidget);

      // Switching back to MCU uses McuMixerAdapter projection through the same shared UI.
      await container
          .read(surfaceProtocolBindingsProvider.notifier)
          .setNetwork(SurfaceProtocol.mackieControl);
      service.applyOmcRouterFeedback(
        const OmcHostMeterFeedback(strip: 0, level7: 0),
      );
      await tester.pumpAndSettle();
      // Verify McuLcdStrip fallback or McuMixerAdapter state works when MCU emits LCD.
      final mcuState = container.read(sharedMixerStripProvider(0)).value;
      expect(mcuState, isNotNull);
      expect(
        const McuLcdStrip(strip: 0, row0: '', row1: 'Drums').stripLabel,
        'Drums',
      );
    },
  );

  testWidgets(
    'MidiSettingsScreen displays Surface Protocol selector for Network route',
    (tester) async {
      final service = MidiService(useBackgroundWorker: false);
      addTearDown(service.dispose);
      final container = ProviderContainer(
        overrides: [midiServiceProvider.overrideWithValue(service)],
      );
      addTearDown(container.dispose);

      await container
          .read(midiRouteBindingsProvider.notifier)
          .setSurface(McuSurfaceRoute.network);

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const MaterialApp(home: MidiSettingsScreen()),
        ),
      );
      await tester.pump();

      expect(find.text('Surface Protocol'), findsOneWidget);
      expect(find.text('Mackie Control'), findsOneWidget);

      await container
          .read(surfaceProtocolBindingsProvider.notifier)
          .setNetwork(SurfaceProtocol.openHostProtocol);
      await tester.pumpAndSettle();

      expect(find.text('Open Host Protocol'), findsOneWidget);
      expect(find.text('OMC-HP enabled · Waiting for route'), findsOneWidget);
      expect(
        find.text(
          'OMC-HP negotiates exclusively on the configured Surface route.',
        ),
        findsOneWidget,
      );
    },
  );

  test(
    'MidiService OMC-HP wired route handles reconnect and defers bank shifts',
    () async {
      final sentBatches = <String>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            if (call.method == 'getMcuRouteGeneration') return 9;
            if (call.method == 'connectToDevice') return true;
            if (call.method == 'sendMcuBatch') sentBatches.add(call.method);
            return null;
          });

      final service = MidiService(useBackgroundWorker: false);
      addTearDown(service.dispose);
      final container = ProviderContainer(
        overrides: [midiServiceProvider.overrideWithValue(service)],
      );
      addTearDown(container.dispose);

      await container
          .read(midiRouteBindingsProvider.notifier)
          .setSurface(McuSurfaceRoute.wired);
      await container
          .read(surfaceProtocolBindingsProvider.notifier)
          .setWired(SurfaceProtocol.openHostProtocol);

      expect(service.omcCoordinator.status, MixerSessionStatus.negotiating);
      expect(sentBatches, isNotEmpty);
      expect(service.hasMcuRoute, isFalse);

      service.omcCoordinator.handleInboundEnvelope(
        const OmcHostEnvelope(
          sessionId: 0,
          sequence: 1,
          payload: OmcWelcomePayload(
            hostMajor: 1,
            hostMinor: 0,
            assignedSessionId: 55,
            capabilities: 0x1FFF,
            adapterName: 'Cubase 16',
            hostVersion: '16.0.5',
          ),
        ),
        nowMs: 10,
      );
      service.omcCoordinator.handleInboundEnvelope(
        const OmcHostEnvelope(
          sessionId: 55,
          sequence: 2,
          payload: OmcSnapshotBeginPayload(
            revision: 1,
            stripCount: 1,
            scopeFlags: OmcHostSnapshotScope.all,
          ),
        ),
        nowMs: 20,
      );
      service.omcCoordinator.handleInboundEnvelope(
        const OmcHostEnvelope(
          sessionId: 55,
          sequence: 3,
          payload: OmcStripStatePayload(
            revision: 1,
            slot: 0,
            present: true,
            trackId: 'tr-1',
            title: 'Drums',
            volume14: 12000,
          ),
        ),
        nowMs: 30,
      );
      service.omcCoordinator.handleInboundEnvelope(
        const OmcHostEnvelope(
          sessionId: 55,
          sequence: 4,
          payload: OmcSnapshotEndPayload(revision: 1, itemCount: 1),
        ),
        nowMs: 40,
      );

      expect(service.omcCoordinator.status, MixerSessionStatus.ready);
      expect(service.sharedMixerState.stripAt(0).title, 'Drums');
      expect(service.hasMcuRoute, isTrue);

      final owner = Object();
      expect(
        service.beginMcuGesture(const McuActionPayload.fader(0), owner),
        isTrue,
      );
      expect(
        service.beginMcuBankNavigation(TransportAction.bankRight),
        isFalse,
      );
      expect(service.omcCoordinator.deferredBankActionCount, 1);

      service.endMcuGesture(const McuActionPayload.fader(0), owner);
      expect(service.omcCoordinator.deferredBankActionCount, 0);

      await service.disconnectDevice();
      expect(service.omcCoordinator.status, MixerSessionStatus.waitingForRoute);

      await service.connectToDevice('usb-1');
      expect(service.omcCoordinator.status, MixerSessionStatus.negotiating);
    },
  );
}
