// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

import 'dart:math' as math;

import 'package:app/core/models/action_payload.dart';
import 'package:app/core/models/page_templates.dart';
import 'package:app/core/protocol/mixer/surface_action_dispatcher.dart';
import 'package:app/core/protocol/omc_host/omc_host_cc_transport.dart';
import 'package:app/core/protocol/omc_host/omc_host_message.dart';
import 'package:app/ui/editor_state.dart';
import 'package:app/ui/layout_state.dart';
import 'package:app/ui/midi_service.dart';
import 'package:app/ui/midi_settings_state.dart';
import 'package:app/ui/open_midi_screen.dart';
import 'package:app/ui/widgets/dynamic_grid_renderer.dart';
import 'package:app/ui/widgets/endless_encoder.dart';
import 'package:app/ui/widgets/mcu_meter_bar.dart';
import 'package:app/ui/widgets/mcu_mixer_surface.dart';
import 'package:app/ui/widgets/omc_extended_pages.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/simulated_omc_host.dart';

void main() {
  late SimulatedOmcHost host;
  late MidiService midi;
  late ProviderContainer container;

  Future<void> settle(WidgetTester tester, [int ms = 600]) async {
    for (var elapsed = 0; elapsed < ms; elapsed += 10) {
      await tester.pump(const Duration(milliseconds: 10));
    }
  }

  /// Shows the phone-sized mixer connected to the simulated host.
  Future<void> connect(
    WidgetTester tester, {
    bool header = false,
    bool pages = false,
    bool island = false,
  }) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(384, 832);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    SharedPreferences.setMockInitialValues({});
    host = SimulatedOmcHost()..attach();
    midi = MidiService(useBackgroundWorker: false);
    container = ProviderContainer(
      overrides: [midiServiceProvider.overrideWithValue(midi)],
    );
    addTearDown(() {
      container.dispose();
      midi.dispose();
      host.detach();
    });
    await container
        .read(midiRouteBindingsProvider.notifier)
        .setSurface(McuSurfaceRoute.wired);
    await container
        .read(surfaceProtocolBindingsProvider.notifier)
        .setWired(SurfaceProtocol.openHostProtocol);
    container
        .read(layoutStateProvider.notifier)
        .addPageFromTemplate(
          FactoryPageTemplates.byId(PageTemplateId.mcuMixer8Track),
        );
    final pageId = container.read(layoutStateProvider).pages.last.id;

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          home: Scaffold(
            body: island
                ? const Center(child: DynamicConnectionIsland())
                : header
                ? const MidiTransportGrid()
                : pages
                ? const PerformanceZone(isMobile: true)
                : McuMixerSurface(
                    pageId: pageId,
                    isActive: true,
                    isMobile: true,
                  ),
          ),
        ),
      ),
    );
    for (var i = 0; i < 300 && !midi.omcCoordinator.isReady; i++) {
      await tester.pump(const Duration(milliseconds: 10));
    }
    expect(midi.omcCoordinator.isReady, isTrue);
    await settle(tester);
    host.clearLog();
  }

  Future<void> disconnect(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    midi.stopOmcSession();
    await settle(tester, 100);
  }

  Finder strip(int index) => find.byKey(ValueKey('mcu_strip_$index'));
  Finder inStrip(int index, Finder matching) =>
      find.descendant(of: strip(index), matching: matching);

  void cc(int channel, int controller, int value) =>
      host.sendWords([OmcHostCcFraming.buildCcUmp(channel, controller, value)]);

  void select(int track) {
    host.selectedTrack = track;
    host.send(host.bankState());
  }

  testWidgets('Edit Mode keeps the mixer surface and sends nothing', (
    tester,
  ) async {
    await connect(tester, pages: true);
    final editor = container.read(editorModeProvider.notifier);
    editor.toggle();
    await settle(tester, 100);

    expect(find.byType(McuMixerSurface), findsOneWidget);
    expect(find.byType(DynamicGridRenderer), findsNothing);
    expect(find.textContaining('fixed layout'), findsOneWidget);
    expect(inStrip(2, find.text('Track 3')), findsOneWidget);

    await tester.tap(inStrip(2, find.text('M')), warnIfMissed: false);
    await tester.drag(strip(0), const Offset(0, -60), warnIfMissed: false);
    await settle(tester, 200);
    expect(host.seenEdges, isEmpty);
    expect(midi.hasHeldMcuFader, isFalse);

    editor.toggle();
    await settle(tester, 100);
    expect(find.textContaining('fixed layout'), findsNothing);
    await tester.tap(inStrip(2, find.text('M')));
    await settle(tester, 100);
    expect(host.seenEdges.map((e) => e.on), [true, false]);
    await disconnect(tester);
  });

  testWidgets('Edit Mode keeps the open mixer page', (tester) async {
    await connect(tester, pages: true);
    await tester.tap(find.text('EQ'));
    await settle(tester);
    final eqPage = find.byType(OmcChannelEqPage);
    expect(eqPage, findsOneWidget);

    container.read(editorModeProvider.notifier).toggle();
    await settle(tester, 100);
    expect(eqPage, findsOneWidget);
    container.read(editorModeProvider.notifier).toggle();
    await settle(tester, 100);
    expect(eqPage, findsOneWidget);
    await disconnect(tester);
  });

  testWidgets('entering Edit Mode releases a held button', (tester) async {
    await connect(tester, pages: true);
    final touch = await tester.startGesture(
      tester.getCenter(inStrip(2, find.text('M'))),
    );
    await settle(tester, 100);
    expect(host.seenEdges.map((e) => e.on), [true]);

    container.read(editorModeProvider.notifier).toggle();
    await settle(tester, 100);
    expect(host.seenEdges.map((e) => e.on), [true, false]);
    await touch.up();
    await settle(tester, 100);
    expect(host.seenEdges, hasLength(2));
    await disconnect(tester);
  });

  testWidgets('the fader meter lights up from host levels', (tester) async {
    await connect(tester);
    final meter = inStrip(0, find.byType(McuMeterBar));
    expect(meter, isNot(paints..rect()));

    cc(13, 1, 100);
    await settle(tester, 100);
    expect(meter, paints..rect());
    await disconnect(tester);
  });

  testWidgets('the level readout keeps the fader dB while audio plays', (
    tester,
  ) async {
    await connect(tester);
    cc(13, 1, 80);
    await settle(tester, 50);
    expect(inStrip(0, find.text('-3.20 dB')), findsOneWidget);

    cc(13, 10, 127);
    await settle(tester, 50);
    expect(inStrip(0, find.text('CLIP')), findsOneWidget);
    await disconnect(tester);
  });

  testWidgets('CLIP follows the live level while the clip light stays', (
    tester,
  ) async {
    await connect(tester);
    bool clipLight() =>
        midi.omcCoordinator.mixerState.stripAt(0).meter.overload;

    cc(13, 1, 127);
    cc(13, 10, 127);
    await settle(tester, 20);
    expect(inStrip(0, find.text('CLIP')), findsOneWidget);

    // Cubase 16 tracks stayed clean at 0.673 of the meter's range (85).
    cc(13, 1, 85);
    await settle(tester, 20);
    expect(inStrip(0, find.text('CLIP')), findsNothing);
    expect(clipLight(), isTrue);

    // A lit clip light sends no new clip, so the level alone shows CLIP.
    cc(13, 1, 87);
    await settle(tester, 20);
    expect(inStrip(0, find.text('CLIP')), findsOneWidget);

    // A level that stops arriving is silence.
    await settle(tester, 400);
    expect(inStrip(0, find.text('CLIP')), findsNothing);
    expect(clipLight(), isTrue);
    await disconnect(tester);
  });

  testWidgets('a lit clip light can be cleared after CLIP has gone', (
    tester,
  ) async {
    await connect(tester);
    Iterable<int> actions() => host.envelopes
        .map((e) => e.payload)
        .whereType<OmcActionPayload>()
        .map((p) => p.actionCode);
    await tester.tap(inStrip(0, find.textContaining('dB')));
    await settle(tester, 200);
    expect(actions(), isEmpty, reason: 'no clip light is on');

    cc(13, 10, 127);
    await settle(tester, 3000);
    expect(inStrip(0, find.text('CLIP')), findsNothing);
    // The clipped track went quiet while another one plays on.
    cc(13, 2, 90);
    await settle(tester, 100);

    host.clearLog();
    await tester.tap(inStrip(0, find.textContaining('dB')));
    await settle(tester, 200);
    expect(actions(), [1]);
    await disconnect(tester);
  });

  testWidgets('the island turns red and opens when the DAW script is gone', (
    tester,
  ) async {
    await connect(tester, island: true);
    final dot = find.byWidgetPredicate(
      (w) =>
          w is Container &&
          w.decoration is BoxDecoration &&
          (w.decoration! as BoxDecoration).shape == BoxShape.circle,
    );
    Color? dotColor() =>
        (tester.widget<Container>(dot).decoration! as BoxDecoration).color;
    bool open(String text) =>
        tester
            .widget<AnimatedOpacity>(
              find
                  .ancestor(
                    of: find.textContaining(text),
                    matching: find.byType(AnimatedOpacity),
                  )
                  .first,
            )
            .opacity ==
        1;
    await settle(tester, 3500);
    expect(dotColor(), const Color(0xFF66BB6A));
    expect(open('Ready'), isFalse);

    // Cubase closed: heartbeats go unanswered, then the app calls again.
    // The session counts real time, so skip ahead instead of waiting.
    host.online = false;
    for (var i = 1; i <= 12; i++) {
      midi.omcCoordinator.poll(midi.currentStopwatchMs + i * 2000);
    }
    await settle(tester, 200);
    expect(open('No DAW script'), isTrue);
    expect(dotColor(), const Color(0xFFE57373));
    await disconnect(tester);
  });

  testWidgets('R and W switch automation on the host', (tester) async {
    await connect(tester);
    await tester.tap(inStrip(1, find.text('R')));
    await settle(tester, 100);
    await tester.tap(inStrip(1, find.text('W')));
    await settle(tester, 100);

    expect(host.seenEdges, [
      for (final button in [
        SurfaceStripButton.automationRead,
        SurfaceStripButton.automationWrite,
      ]) ...[
        (channel: 1, note: button.index, on: true),
        (channel: 1, note: button.index, on: false),
      ],
    ]);
    await disconnect(tester);
  });

  testWidgets('mute and track select reach the host', (tester) async {
    await connect(tester);
    await tester.tap(inStrip(2, find.text('M')));
    await settle(tester, 100);
    await tester.tap(inStrip(3, find.text('Track 4')));
    await settle(tester, 100);

    expect(host.seenEdges.map((e) => (e.channel, e.note, e.on)), [
      (2, SurfaceStripButton.mute.index, true),
      (2, SurfaceStripButton.mute.index, false),
      (3, SurfaceStripButton.select.index, true),
      (3, SurfaceStripButton.select.index, false),
    ]);
    await disconnect(tester);
  });

  testWidgets('every visit to a page asks the host for fresh data', (
    tester,
  ) async {
    await connect(tester);
    for (var visit = 0; visit < 2; visit++) {
      host.clearLog();
      await tester.tap(find.text('EQ'));
      await settle(tester, 300);
      expect(
        host.snapshotRequests.map((r) => r.scopeFlags),
        contains(OmcHostSnapshotScope.eq),
      );
      await tester.tap(find.text('MIX'));
      await settle(tester, 100);
    }
    await disconnect(tester);
  });

  testWidgets('a manual page step is not undone by the old selection', (
    tester,
  ) async {
    await connect(tester);
    expect(strip(0), findsOneWidget);
    await tester.tap(find.text('+4'));
    await settle(tester, 500);
    expect(strip(4), findsOneWidget);

    cc(13, 5, 60);
    await settle(tester, 500);
    expect(strip(4), findsOneWidget);
    await disconnect(tester);
  });

  testWidgets('selecting a hidden strip turns to its page once', (
    tester,
  ) async {
    await connect(tester);
    select(6);
    await settle(tester, 60);
    expect(strip(0), findsOneWidget, reason: 'waits for the choice to settle');
    select(2);
    await settle(tester, 400);
    expect(strip(0), findsOneWidget, reason: 'a passing selection is ignored');

    select(6);
    await settle(tester, 400);
    expect(strip(4), findsOneWidget);
    await disconnect(tester);
  });

  testWidgets('a lost connection leaves the last mixer dimmed and inactive', (
    tester,
  ) async {
    await connect(tester);
    final offline = find.byKey(const ValueKey('mcu_offline'));
    expect(tester.widget<IgnorePointer>(offline).ignoring, isFalse);
    expect(find.textContaining('Track 1'), findsWidgets);

    midi.stopOmcSession();
    await settle(tester, 100);
    expect(find.textContaining('Track 1'), findsWidgets);
    expect(tester.widget<IgnorePointer>(offline).ignoring, isTrue);
    final dim = find.descendant(of: offline, matching: find.byType(Opacity));
    expect(tester.widget<Opacity>(dim.first).opacity, lessThan(1));
    await disconnect(tester);
  });

  testWidgets('the mixer has no follow lock and always follows', (
    tester,
  ) async {
    await connect(tester);
    host.followLocked = true;
    host.send(host.bankState());
    await settle(tester, 100);
    expect(find.text('FOLLOW'), findsNothing);
    expect(find.text('LOCKED'), findsNothing);
    select(6);
    await settle(tester, 400);
    expect(strip(4), findsOneWidget);
    await disconnect(tester);
  });

  testWidgets('a selection in a moving bank turns the page only once', (
    tester,
  ) async {
    await connect(tester);
    // The host already reports the new place while the strips are still old.
    host
      ..trackOffset = 8
      ..selectedTrack = 13
      ..send(host.bankState());
    await settle(tester, 400);
    expect(strip(0), findsOneWidget, reason: 'strip 5 is another track yet');

    host.sendSnapshot(OmcHostSnapshotScope.mixer);
    await settle(tester, 400);
    expect(inStrip(5, find.text('Track 14')), findsOneWidget);
    await disconnect(tester);
  });

  testWidgets('+8 shows the next bank as soon as the host sends it', (
    tester,
  ) async {
    await connect(tester);
    host.trackOffset = 8;
    await tester.tap(find.text('+8'));
    await settle(tester, 700);
    expect(inStrip(0, find.text('Track 9')), findsOneWidget);
    await disconnect(tester);
  });

  testWidgets('-4 at the start of a bank opens the end of the previous one', (
    tester,
  ) async {
    await connect(tester);
    host.trackOffset = 8;
    await tester.tap(find.text('+8'));
    await settle(tester, 1800);
    host.trackOffset = 0;
    await tester.tap(find.text('–4'));
    await settle(tester, 700);
    expect(inStrip(4, find.text('Track 5')), findsOneWidget);
    await disconnect(tester);
  });

  testWidgets('a bank the host applies late still opens on the right half', (
    tester,
  ) async {
    await connect(tester);
    host.trackOffset = 8;
    await tester.tap(find.text('+8'));
    await settle(tester, 1800);

    await tester.tap(find.text('–4'));
    await settle(tester, 250);
    host
      ..trackOffset = 0
      ..sendSnapshot(OmcHostSnapshotScope.mixer);
    await settle(tester, 300);
    expect(inStrip(4, find.text('Track 5')), findsOneWidget);
    await disconnect(tester);
  });

  testWidgets('pan follows the host in single units', (tester) async {
    await connect(tester);
    final value14 = (8192 + 33 * 81.92).round();
    cc(0, 10, value14 >> 7);
    cc(0, 42, value14 & 0x7F);
    await settle(tester, 50);
    expect(inStrip(0, find.text('R33')), findsOneWidget);
    await disconnect(tester);
  });

  testWidgets('dragging pan moves about one unit per three pixels', (
    tester,
  ) async {
    await connect(tester);
    final knob = inStrip(0, find.byType(EndlessEncoderWidget));
    final touch = await tester.startGesture(tester.getCenter(knob));
    await touch.moveBy(const Offset(0, -36));
    await touch.moveBy(const Offset(0, -30));
    await settle(tester, 50);
    final value14 = midi.sharedMixerState.stripAt(0).pan.value14;
    final units = ((value14 - 8192) / 81.92).round();
    expect(units, inInclusiveRange(20, 24));
    expect(inStrip(0, find.text('R$units')), findsOneWidget);
    await touch.up();
    await disconnect(tester);
  });

  testWidgets('a dragged control shows the host text, not a percentage', (
    tester,
  ) async {
    await connect(tester);
    await tester.tap(find.text('QC'));
    await settle(tester);
    final slider = find.byKey(const ValueKey('qc_0_0'));
    final touch = await tester.startGesture(tester.getCenter(slider));
    await touch.moveBy(const Offset(30, 0));
    await settle(tester, 50);
    host.send(
      OmcParameterStatePayload(
        revision: host.revision,
        domain: OmcHostDomain.quickControl,
        slot: 0,
        paramIndex: 0,
        availability: OmcHostValueAvailability.available,
        value14: 9000,
        label: 'QC 1',
        display: '61.4',
        units: '%',
      ),
    );
    await settle(tester, 50);
    expect(
      find.descendant(of: slider, matching: find.text('61.4')),
      findsOneWidget,
    );
    await touch.up();
    await disconnect(tester);
  });

  testWidgets('EQ and send switches press and release on the host', (
    tester,
  ) async {
    await connect(tester);
    await tester.tap(find.text('EQ'));
    await settle(tester);
    host.clearLog();
    await tester.tap(find.text('BAND 1'));
    await settle(tester, 200);
    await tester.tap(find.text('BAND 1'));
    await settle(tester, 200);
    expect(host.seenCc(11, 0), [127, 0, 127, 0]);

    await tester.tap(find.text('SENDS'));
    await settle(tester);
    host.clearLog();
    await tester.tap(find.text('S1 ON'));
    await settle(tester, 200);
    expect(host.seenCc(12, 1), [127, 0]);
    await tester.tap(find.text('PRE').first);
    await settle(tester, 200);
    expect(host.seenCc(12, 2), [127, 0]);
    await disconnect(tester);
  });

  testWidgets('fast forward runs for as long as it is held', (tester) async {
    await connect(tester, header: true);
    final touch = await tester.startGesture(
      tester.getCenter(find.byIcon(Icons.fast_forward)),
    );
    await settle(tester, 400);
    final note = TransportAction.fastForward.index;
    expect(host.seenEdges, [(channel: 9, note: note, on: true)]);

    await touch.up();
    await settle(tester, 100);
    expect(host.seenEdges.last, (channel: 9, note: note, on: false));
    await disconnect(tester);
  });

  testWidgets('turning the page shows fader positions at once', (tester) async {
    await connect(tester);
    await tester.tap(find.text('+4'));
    await settle(tester, 50);
    final fader = tester.widget<McuLineFader>(
      inStrip(4, find.byType(McuLineFader)),
    );
    expect(fader.rawValueNotifier.value, 11000);
    await disconnect(tester);
  });

  /// Feeds [send] ten host steps 110 ms apart and returns the largest jump of
  /// [read] between two frames, as a share of the whole move.
  Future<double> largestJump(
    WidgetTester tester, {
    required void Function(int value14) send,
    required double Function() read,
  }) async {
    send(4000);
    await settle(tester, 300);
    final start = read();
    var previous = start;
    var largest = 0.0;
    for (var step = 1; step <= 10; step++) {
      send(4000 + step * 800);
      for (var ms = 0; ms < 110; ms += 10) {
        await tester.pump(const Duration(milliseconds: 10));
        final now = read();
        largest = math.max(largest, (now - previous).abs());
        previous = now;
      }
    }
    await settle(tester, 300);
    return largest / (read() - start).abs();
  }

  testWidgets('a host fader move is drawn without steps', (tester) async {
    await connect(tester);
    final fader = inStrip(0, find.byType(McuLineFader));
    final line = find.descendant(of: fader, matching: find.byType(Container));
    final jump = await largestJump(
      tester,
      send: (v) => host.sendWords([OmcHostCcFraming.buildPitchBendUmp(0, v)]),
      read: () => tester.getTopLeft(line).dy,
    );
    expect(jump, lessThan(0.04));
    expect(tester.widget<McuLineFader>(fader).rawValueNotifier.value, 12000);
    await disconnect(tester);
  });

  testWidgets('a host pan move is drawn without steps', (tester) async {
    await connect(tester);
    double arc() {
      for (final paint in tester.widgetList<CustomPaint>(
        inStrip(0, find.byType(CustomPaint)),
      )) {
        final dynamic painter = paint.painter;
        if ('${painter.runtimeType}' == '_LedRingPainter') {
          return (painter.vPotPosition as num).toDouble();
        }
      }
      throw StateError('No pan arc');
    }

    final jump = await largestJump(
      tester,
      send: (v) {
        cc(0, 10, v >> 7);
        cc(0, 42, v & 0x7F);
      },
      read: arc,
    );
    expect(jump, lessThan(0.04));
    await disconnect(tester);
  });

  testWidgets('a host quick control move is drawn without steps', (
    tester,
  ) async {
    await connect(tester);
    await tester.tap(find.text('QC'));
    await settle(tester);
    final bar = find.descendant(
      of: find.byKey(const ValueKey('qc_0_0')),
      matching: find.byType(FractionallySizedBox),
    );
    final jump = await largestJump(
      tester,
      send: (v) {
        cc(10, 16, v >> 7);
        cc(10, 48, v & 0x7F);
      },
      read: () => tester.widget<FractionallySizedBox>(bar).widthFactor!,
    );
    expect(jump, lessThan(0.04));
    await disconnect(tester);
  });
}
