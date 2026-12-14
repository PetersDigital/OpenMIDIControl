// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

import 'dart:typed_data';

import 'package:app/core/models/action_payload.dart';
import 'package:app/core/models/midi_route_bindings.dart';
import 'package:app/core/models/page_templates.dart';
import 'package:app/ui/diagnostics/diagnostics_console.dart';
import 'package:app/ui/editor_state.dart';
import 'package:app/ui/layout_state.dart';
import 'package:app/ui/midi_service.dart';
import 'package:app/ui/open_midi_screen.dart';
import 'package:app/ui/widgets/endless_encoder.dart';
import 'package:app/ui/widgets/mcu_meter_bar.dart';
import 'package:app/ui/widgets/mcu_mixer_surface.dart';
import 'package:app/ui/widgets/mcu_timecode_display.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  testWidgets(
    'MCU mixer performs gestures and releases two faders on page switch',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(384, 832);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      SharedPreferences.setMockInitialValues({
        'midi_route_bindings_v1': ['wired', 'disabled'],
        'surface_protocol_bindings_v1': ['mackieControl', 'mackieControl'],
      });
      const channel = MethodChannel('com.petersdigital.openmidicontrol/midi');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final packets = <int>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'getMcuRouteGeneration') return 42;
        if (call.method == 'sendMcuBatch') {
          final data = call.arguments['events'] as Int64List;
          packets.addAll([for (var i = 0; i < data.length; i += 2) data[i]]);
        }
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

      final midi = MidiService(useBackgroundWorker: false);
      await midi.setSurfaceProtocolBindings((
        wired: SurfaceProtocol.mackieControl,
        network: SurfaceProtocol.mackieControl,
      ));
      await midi.setRouteBindings((
        generic: GenericMidiRoute.wired,
        surface: McuSurfaceRoute.disabled,
      ));
      await midi.setSurfaceProtocolBindings((
        wired: SurfaceProtocol.mackieControl,
        network: SurfaceProtocol.mackieControl,
      ));
      await midi.setRouteBindings((
        generic: GenericMidiRoute.wired,
        surface: McuSurfaceRoute.disabled,
      ));
      addTearDown(midi.dispose);
      final container = ProviderContainer.test(
        overrides: [midiServiceProvider.overrideWithValue(midi)],
      );
      final layout = container.read(layoutStateProvider.notifier);
      layout.addPageFromTemplate(
        FactoryPageTemplates.byId(PageTemplateId.mcuMixer8Track),
      );
      expect(await midi.startMcuSession(), isTrue);

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const MaterialApp(
            home: Scaffold(body: PerformanceZone(isMobile: true)),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      packets.clear();

      final knobs = find.byType(EndlessEncoderWidget).hitTestable();
      final knob = tester.getRect(knobs.first);
      final rotation = await tester.startGesture(
        knob.center + Offset(0, knob.height * 0.3),
      );
      await rotation.moveBy(Offset(0, -knob.height * 0.5));
      await rotation.moveBy(Offset(0, -knob.height * 0.3));
      await rotation.up();
      await tester.pump(const Duration(milliseconds: 20));
      expect(packets, isNotEmpty);
      expect(packets.every((word) => word & 0xFFFFFF00 == 0x20B01000), isTrue);
      packets.clear();

      final muteWidget = find.text('M').first;
      await tester.tap(muteWidget);
      expect(packets, [0x2090107F, 0x20801000]);
      packets.clear();

      final faders = find.byType(McuLineFader).hitTestable();
      final first = tester.getRect(faders.at(0));
      final second = tester.getRect(faders.at(1));
      final left = await tester.startGesture(first.center);
      final right = await tester.startGesture(second.center);
      await left.moveBy(const Offset(0, 30));
      await right.moveBy(const Offset(0, -30));
      await left.moveBy(const Offset(0, 40));
      await right.moveBy(const Offset(0, -40));
      layout.setPageIndex(0);
      await tester.pump();
      await left.up();
      await right.up();
      await tester.pump();

      for (final strip in [0, 1]) {
        final touch = 0x2090687F + (strip << 8);
        final release = 0x20806800 + (strip << 8);
        final bendHeader = 0x20E00000 + (strip << 16);
        final related = packets
            .where(
              (word) =>
                  word == touch ||
                  word == release ||
                  (word & 0xFFFF0000) == bendHeader,
            )
            .toList();
        expect(related.first, touch);
        expect(related[related.length - 2] & 0xFFFF0000, bendHeader);
        expect(related.last, release);
        expect(related.where((word) => word == release), hasLength(1));
      }
    },
  );

  testWidgets(
    'MCU V-Pot lights monitor ring on bit 6 feedback and clears on bit 6 off',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(384, 832);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      SharedPreferences.setMockInitialValues({
        'midi_route_bindings_v1': ['wired', 'disabled'],
        'surface_protocol_bindings_v1': ['mackieControl', 'mackieControl'],
      });
      const channel = MethodChannel('com.petersdigital.openmidicontrol/midi');
      const eventsChannel = EventChannel(
        'com.petersdigital.openmidicontrol/midi_events',
      );
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      late MockStreamHandlerEventSink native;
      messenger.setMockStreamHandler(
        eventsChannel,
        MockStreamHandler.inline(
          onListen: (_, sink) {
            native = sink;
          },
        ),
      );
      addTearDown(() => messenger.setMockStreamHandler(eventsChannel, null));
      final packets = <int>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'getMcuRouteGeneration') return 42;
        if (call.method == 'sendMcuBatch') {
          final data = call.arguments['events'] as Int64List;
          packets.addAll([for (var i = 0; i < data.length; i += 2) data[i]]);
        }
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

      final midi = MidiService(useBackgroundWorker: false);
      await midi.setSurfaceProtocolBindings((
        wired: SurfaceProtocol.mackieControl,
        network: SurfaceProtocol.mackieControl,
      ));
      await midi.setRouteBindings((
        generic: GenericMidiRoute.wired,
        surface: McuSurfaceRoute.disabled,
      ));
      await midi.setSurfaceProtocolBindings((
        wired: SurfaceProtocol.mackieControl,
        network: SurfaceProtocol.mackieControl,
      ));
      await midi.setRouteBindings((
        generic: GenericMidiRoute.wired,
        surface: McuSurfaceRoute.disabled,
      ));
      addTearDown(midi.dispose);
      final container = ProviderContainer.test(
        overrides: [midiServiceProvider.overrideWithValue(midi)],
      );
      container
          .read(layoutStateProvider.notifier)
          .addPageFromTemplate(
            FactoryPageTemplates.byId(PageTemplateId.mcuMixer8Track),
          );
      expect(await midi.startMcuSession(), isTrue);

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const MaterialApp(
            home: Scaffold(body: PerformanceZone(isMobile: true)),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.bySemanticsLabel('Monitor OFF'), findsNWidgets(4));
      expect(find.bySemanticsLabel('Monitor ON'), findsNothing);
      expect(find.text('MCU'), findsNothing);

      final mon1 = find.bySemanticsLabel('Monitor OFF').first;
      packets.clear();
      await tester.tap(mon1);
      await tester.pump();
      expect(packets, [0x2090207F, 0x20802000]);
      expect(find.bySemanticsLabel('Monitor ON'), findsOneWidget);
      expect(find.bySemanticsLabel('Monitor OFF'), findsNWidgets(3));

      native.success(
        Int64List.fromList([-2, 42, 1, 0x40B03000, 0xACB2CB2C, 1]),
      );
      await tester.pump();
      await tester.pump();
      expect(find.bySemanticsLabel('Monitor ON'), findsOneWidget);
      expect(find.text('C'), findsOneWidget);

      native.success(Int64List.fromList([-2, 42, 1, 0x20E02035, 0, 1]));
      await tester.pump();
      await tester.pumpAndSettle();
      expect(find.text('-20.0'), findsOneWidget);

      await tester.tap(find.bySemanticsLabel('Monitor ON').first);
      await tester.pump();
      expect(find.bySemanticsLabel('Monitor ON'), findsNothing);
      expect(find.bySemanticsLabel('Monitor OFF'), findsNWidgets(4));
    },
  );

  testWidgets(
    'MCU faders await feedback and restore the host position after pause',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(384, 832);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      SharedPreferences.setMockInitialValues({
        'midi_route_bindings_v1': ['wired', 'disabled'],
        'surface_protocol_bindings_v1': ['mackieControl', 'mackieControl'],
      });
      const channel = MethodChannel('com.petersdigital.openmidicontrol/midi');
      const eventsChannel = EventChannel(
        'com.petersdigital.openmidicontrol/midi_events',
      );
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      late MockStreamHandlerEventSink native;
      messenger.setMockStreamHandler(
        eventsChannel,
        MockStreamHandler.inline(
          onListen: (_, sink) {
            native = sink;
          },
        ),
      );
      addTearDown(() => messenger.setMockStreamHandler(eventsChannel, null));
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'getMcuRouteGeneration') return 42;
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

      final midi = MidiService(useBackgroundWorker: false);
      await midi.setSurfaceProtocolBindings((
        wired: SurfaceProtocol.mackieControl,
        network: SurfaceProtocol.mackieControl,
      ));
      await midi.setRouteBindings((
        generic: GenericMidiRoute.wired,
        surface: McuSurfaceRoute.disabled,
      ));
      await midi.setSurfaceProtocolBindings((
        wired: SurfaceProtocol.mackieControl,
        network: SurfaceProtocol.mackieControl,
      ));
      await midi.setRouteBindings((
        generic: GenericMidiRoute.wired,
        surface: McuSurfaceRoute.disabled,
      ));
      addTearDown(midi.dispose);
      final container = ProviderContainer.test(
        overrides: [midiServiceProvider.overrideWithValue(midi)],
      );
      container
          .read(layoutStateProvider.notifier)
          .addPageFromTemplate(
            FactoryPageTemplates.byId(PageTemplateId.mcuMixer8Track),
          );
      expect(await midi.startMcuSession(), isTrue);

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const MaterialApp(
            home: Scaffold(body: PerformanceZone(isMobile: true)),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('—'), findsNWidgets(5));
      native.success(Int64List.fromList([-2, 42, 1, 0x20E00000, 0, 1]));
      await tester.pumpAndSettle();
      expect(find.text('-∞'), findsOneWidget);
      expect(find.text('—'), findsNWidgets(4));

      // Deliver -20.0 dB feedback, pause, then resume.
      native.success(Int64List.fromList([-2, 42, 1, 0x20E02035, 0, 1]));
      await tester.pump();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pumpAndSettle();

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      expect(find.text('-20.0'), findsOneWidget);

      final navigator = tester.state<NavigatorState>(find.byType(Navigator));
      navigator.push<void>(
        MaterialPageRoute(
          builder: (_) => const Scaffold(body: DiagnosticsConsole()),
        ),
      );
      await tester.pumpAndSettle();
      native.success(Int64List.fromList([-2, 42, 1, 0x20E04064, 0, 2]));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.textContaining('Pitch Bend 12864'), findsOneWidget);

      navigator.pop();
      await tester.pumpAndSettle();
      expect(find.text('0.00'), findsOneWidget);

      midi.stopMcuSession();
      await tester.pumpAndSettle();
      expect(find.text('—'), findsNWidgets(5));
    },
  );

  testWidgets('root Back dismisses overlays before moving app to background', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(384, 832);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    SharedPreferences.setMockInitialValues({'hasLaunched': true});
    const channel = MethodChannel('com.petersdigital.openmidicontrol/midi');
    const eventsChannel = EventChannel(
      'com.petersdigital.openmidicontrol/midi_events',
    );
    const systemChannel = EventChannel(
      'com.petersdigital.openmidicontrol/system_events',
    );
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockStreamHandler(
      eventsChannel,
      MockStreamHandler.inline(onListen: (_, _) {}),
    );
    messenger.setMockStreamHandler(
      systemChannel,
      MockStreamHandler.inline(onListen: (_, _) {}),
    );
    addTearDown(() {
      messenger.setMockStreamHandler(eventsChannel, null);
      messenger.setMockStreamHandler(systemChannel, null);
    });
    var moveToBackgroundCalls = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'moveToBackground') {
        moveToBackgroundCalls++;
        return true;
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    final midi = MidiService(useBackgroundWorker: false);
    await midi.setSurfaceProtocolBindings((
      wired: SurfaceProtocol.mackieControl,
      network: SurfaceProtocol.mackieControl,
    ));
    await midi.setRouteBindings((
      generic: GenericMidiRoute.wired,
      surface: McuSurfaceRoute.disabled,
    ));
    addTearDown(midi.dispose);
    final container = ProviderContainer.test(
      overrides: [midiServiceProvider.overrideWithValue(midi)],
    );

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: OpenMIDIMainScreen()),
      ),
    );
    await tester.pumpAndSettle();

    container
        .read(editorOverlayProvider.notifier)
        .toggle(EditorOverlay.palette);
    await tester.pump();
    expect(container.read(editorOverlayProvider), EditorOverlay.palette);

    await tester.binding.handlePopRoute();
    await tester.pump();
    expect(container.read(editorOverlayProvider), EditorOverlay.none);
    expect(moveToBackgroundCalls, 0);

    await tester.binding.handlePopRoute();
    await tester.pump();
    expect(moveToBackgroundCalls, 1);
  });

  testWidgets('MCU LCD SysEx7 updates strip label and clears on route stop', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(384, 832);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    SharedPreferences.setMockInitialValues({
      'midi_route_bindings_v1': ['wired', 'disabled'],
      'surface_protocol_bindings_v1': ['mackieControl', 'mackieControl'],
    });
    const channel = MethodChannel('com.petersdigital.openmidicontrol/midi');
    const eventsChannel = EventChannel(
      'com.petersdigital.openmidicontrol/midi_events',
    );
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    late MockStreamHandlerEventSink native;
    messenger.setMockStreamHandler(
      eventsChannel,
      MockStreamHandler.inline(
        onListen: (_, sink) {
          native = sink;
        },
      ),
    );
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'getMcuRouteGeneration') return 42;
      return null;
    });
    addTearDown(() {
      messenger.setMockStreamHandler(eventsChannel, null);
      messenger.setMockMethodCallHandler(channel, null);
    });

    final midi = MidiService(useBackgroundWorker: false);
    await midi.setSurfaceProtocolBindings((
      wired: SurfaceProtocol.mackieControl,
      network: SurfaceProtocol.mackieControl,
    ));
    await midi.setRouteBindings((
      generic: GenericMidiRoute.wired,
      surface: McuSurfaceRoute.disabled,
    ));
    addTearDown(midi.dispose);
    final container = ProviderContainer.test(
      overrides: [midiServiceProvider.overrideWithValue(midi)],
    );
    container
        .read(layoutStateProvider.notifier)
        .addPageFromTemplate(
          FactoryPageTemplates.byId(PageTemplateId.mcuMixer8Track),
        );
    await midi.setMcuMode(true);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(
          home: Scaffold(body: PerformanceZone(isMobile: true)),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('CH 1'), findsOneWidget);
    expect(find.text('CH 2'), findsOneWidget);

    // Mismatched generation & group are ignored.
    native.success({
      'type': 'sysex7',
      'generation': 41,
      'sequence': 1,
      'group': 0,
      'timestampNs': 1,
      'payload': Uint8List.fromList([
        0,
        0,
        0x66,
        0x14,
        0x12,
        0,
        ...'Wrong'.codeUnits,
      ]),
    });
    native.success({
      'type': 'sysex7',
      'generation': 42,
      'sequence': 2,
      'group': 1,
      'timestampNs': 2,
      'payload': Uint8List.fromList([
        0,
        0,
        0x66,
        0x14,
        0x12,
        0,
        ...'Wrong'.codeUnits,
      ]),
    });
    await tester.pump();
    expect(find.text('Wrong'), findsNothing);

    // Matching generation & group updates strip 1 only.
    native.success({
      'type': 'sysex7',
      'generation': 42,
      'sequence': 3,
      'group': 0,
      'timestampNs': 3,
      'payload': Uint8List.fromList([
        0,
        0,
        0x66,
        0x14,
        0x12,
        0,
        ...'Kick   '.codeUnits,
      ]),
    });
    await tester.pumpAndSettle();
    expect(find.text('Kick'), findsOneWidget);
    expect(find.text('CH 1'), findsNothing);
    expect(find.text('CH 2'), findsOneWidget);

    // Cubase-style row 0 banner + row 1 track name prefers row 1.
    native.success({
      'type': 'sysex7',
      'generation': 42,
      'sequence': 4,
      'group': 0,
      'timestampNs': 4,
      'payload': Uint8List.fromList([
        0,
        0,
        0x66,
        0x14,
        0x12,
        0,
        ...'Pan    '.codeUnits,
      ]),
    });
    native.success({
      'type': 'sysex7',
      'generation': 42,
      'sequence': 5,
      'group': 0,
      'timestampNs': 5,
      'payload': Uint8List.fromList([
        0,
        0,
        0x66,
        0x14,
        0x12,
        56,
        ...'Audi01 '.codeUnits,
      ]),
    });
    await tester.pumpAndSettle();
    expect(find.text('Audi01'), findsOneWidget);
    expect(find.text('Pan'), findsNothing);

    // Stopping MCU route restores fallback label.
    midi.stopMcuSession(releaseGestures: false);
    await tester.pumpAndSettle();
    expect(find.text('Kick'), findsNothing);
    expect(find.text('CH 1'), findsOneWidget);
  });

  testWidgets('MCU Channel Pressure updates meter and latches overload', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(384, 832);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    SharedPreferences.setMockInitialValues({
      'midi_route_bindings_v1': ['wired', 'disabled'],
      'surface_protocol_bindings_v1': ['mackieControl', 'mackieControl'],
    });
    const channel = MethodChannel('com.petersdigital.openmidicontrol/midi');
    const eventsChannel = EventChannel(
      'com.petersdigital.openmidicontrol/midi_events',
    );
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    late MockStreamHandlerEventSink native;
    messenger.setMockStreamHandler(
      eventsChannel,
      MockStreamHandler.inline(
        onListen: (_, sink) {
          native = sink;
        },
      ),
    );
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'getMcuRouteGeneration') return 42;
      return null;
    });
    addTearDown(() {
      messenger.setMockStreamHandler(eventsChannel, null);
      messenger.setMockMethodCallHandler(channel, null);
    });

    final midi = MidiService(useBackgroundWorker: false);
    await midi.setSurfaceProtocolBindings((
      wired: SurfaceProtocol.mackieControl,
      network: SurfaceProtocol.mackieControl,
    ));
    await midi.setRouteBindings((
      generic: GenericMidiRoute.wired,
      surface: McuSurfaceRoute.disabled,
    ));
    addTearDown(midi.dispose);
    final container = ProviderContainer.test(
      overrides: [midiServiceProvider.overrideWithValue(midi)],
    );
    container
        .read(layoutStateProvider.notifier)
        .addPageFromTemplate(
          FactoryPageTemplates.byId(PageTemplateId.mcuMixer8Track),
        );
    await midi.setMcuMode(true);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(
          home: Scaffold(body: PerformanceZone(isMobile: true)),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.bySemanticsLabel('Meter overload'), findsNothing);

    // Strip 3 (index 2): level 10 -> overload -> lower level 2 (still latched) -> clear
    native.success(Int64List.fromList([-2, 42, 1, 0x20D02A00, 0, 1]));
    await tester.pump();
    await tester.pump();
    expect(find.bySemanticsLabel('Meter overload'), findsNothing);

    native.success(Int64List.fromList([-2, 42, 1, 0x20D02E00, 0, 2]));
    await tester.pump();
    await tester.pump();
    expect(find.bySemanticsLabel('Meter overload'), findsOneWidget);

    native.success(Int64List.fromList([-2, 42, 1, 0x20D02200, 0, 3]));
    await tester.pump();
    await tester.pump();
    expect(find.bySemanticsLabel('Meter overload'), findsOneWidget);

    native.success(Int64List.fromList([-2, 42, 1, 0x20D02F00, 0, 4]));
    await tester.pump();
    await tester.pump();
    expect(find.bySemanticsLabel('Meter overload'), findsNothing);
  });

  testWidgets('McuTimecodeDisplay renders Ch 16 timecode and hides on stop', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({
      'midi_route_bindings_v1': ['wired', 'disabled'],
      'surface_protocol_bindings_v1': ['mackieControl', 'mackieControl'],
    });
    const channel = MethodChannel('com.petersdigital.openmidicontrol/midi');
    const eventsChannel = EventChannel(
      'com.petersdigital.openmidicontrol/midi_events',
    );
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    late MockStreamHandlerEventSink native;
    messenger.setMockStreamHandler(
      eventsChannel,
      MockStreamHandler.inline(
        onListen: (_, sink) {
          native = sink;
        },
      ),
    );
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'getMcuRouteGeneration') return 42;
      return null;
    });
    addTearDown(() {
      messenger.setMockStreamHandler(eventsChannel, null);
      messenger.setMockMethodCallHandler(channel, null);
    });

    final midi = MidiService(useBackgroundWorker: false);
    await midi.setSurfaceProtocolBindings((
      wired: SurfaceProtocol.mackieControl,
      network: SurfaceProtocol.mackieControl,
    ));
    await midi.setRouteBindings((
      generic: GenericMidiRoute.wired,
      surface: McuSurfaceRoute.disabled,
    ));
    addTearDown(midi.dispose);
    final container = ProviderContainer.test(
      overrides: [midiServiceProvider.overrideWithValue(midi)],
    );
    await midi.setMcuMode(true);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: Scaffold(body: McuTimecodeDisplay())),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('00.00.00.000'), findsOneWidget);

    native.success(
      Int64List.fromList([-2, 42, 2, 0x20BF4071, 0, 1, 0x20BF4132, 0, 2]),
    );
    await tester.pumpAndSettle();
    expect(find.text('00.00.00.021'), findsOneWidget);

    midi.stopMcuSession(releaseGestures: false);
    await tester.pumpAndSettle();
    expect(find.text('00.00.00.021'), findsNothing);
  });

  testWidgets(
    'navigateMcuBank releases held touch, scrubs overload, and sends shift',
    (tester) async {
      SharedPreferences.setMockInitialValues({
        'midi_route_bindings_v1': ['wired', 'disabled'],
        'surface_protocol_bindings_v1': ['mackieControl', 'mackieControl'],
      });
      const channel = MethodChannel('com.petersdigital.openmidicontrol/midi');
      const eventsChannel = EventChannel(
        'com.petersdigital.openmidicontrol/midi_events',
      );
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      late MockStreamHandlerEventSink native;
      final sentPackets = <int>[];
      messenger.setMockStreamHandler(
        eventsChannel,
        MockStreamHandler.inline(
          onListen: (_, sink) {
            native = sink;
          },
        ),
      );
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'getMcuRouteGeneration') return 42;
        if (call.method == 'sendMcuBatch') {
          final data = call.arguments['events'] as Int64List;
          sentPackets.addAll([
            for (var i = 0; i < data.length; i += 2) data[i],
          ]);
        }
        return null;
      });
      addTearDown(() {
        messenger.setMockStreamHandler(eventsChannel, null);
        messenger.setMockMethodCallHandler(channel, null);
      });

      final midi = MidiService(useBackgroundWorker: false);
      await midi.setSurfaceProtocolBindings((
        wired: SurfaceProtocol.mackieControl,
        network: SurfaceProtocol.mackieControl,
      ));
      await midi.setRouteBindings((
        generic: GenericMidiRoute.wired,
        surface: McuSurfaceRoute.disabled,
      ));
      await midi.setSurfaceProtocolBindings((
        wired: SurfaceProtocol.mackieControl,
        network: SurfaceProtocol.mackieControl,
      ));
      await midi.setRouteBindings((
        generic: GenericMidiRoute.wired,
        surface: McuSurfaceRoute.disabled,
      ));
      addTearDown(midi.dispose);
      final container = ProviderContainer.test(
        overrides: [midiServiceProvider.overrideWithValue(midi)],
      );
      await midi.setMcuMode(true);

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const MaterialApp(
            home: Scaffold(
              body: Column(children: [Expanded(child: McuMeterBar(strip: 2))]),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Latch overload on strip 2 and hold fader 0 touch.
      native.success(Int64List.fromList([-2, 42, 1, 0x20D02E00, 0, 1]));
      await tester.pump();
      await tester.pump();
      expect(find.bySemanticsLabel('Meter overload'), findsOneWidget);

      final owner = Object();
      expect(
        midi.beginMcuGesture(const McuActionPayload.fader(0), owner),
        isTrue,
      );
      sentPackets.clear();

      expect(midi.navigateMcuBank(TransportAction.bankRight), isTrue);
      await tester.pump();
      await tester.pump();

      expect(midi.mcuBankGeneration, 1);
      expect(find.bySemanticsLabel('Meter overload'), findsNothing);
      // Released fader 0 touch (0x20806800) before Bank Right (0x20902F7F, 0x20802F00)
      expect(sentPackets, [0x20806800, 0x20902F7F, 0x20802F00]);
    },
  );

  testWidgets(
    'MCU bank bar steps ±4 pages, handles clamped end, and auto-follows Select',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(384, 832);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      SharedPreferences.setMockInitialValues({
        'midi_route_bindings_v1': ['wired', 'disabled'],
        'surface_protocol_bindings_v1': ['mackieControl', 'mackieControl'],
      });
      const channel = MethodChannel('com.petersdigital.openmidicontrol/midi');
      const eventsChannel = EventChannel(
        'com.petersdigital.openmidicontrol/midi_events',
      );
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      late MockStreamHandlerEventSink native;
      final packets = <int>[];
      messenger.setMockStreamHandler(
        eventsChannel,
        MockStreamHandler.inline(
          onListen: (_, sink) {
            native = sink;
          },
        ),
      );
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'getMcuRouteGeneration') return 42;
        if (call.method == 'sendMcuBatch') {
          final data = call.arguments['events'] as Int64List;
          packets.addAll([for (var i = 0; i < data.length; i += 2) data[i]]);
        }
        return null;
      });
      addTearDown(() {
        messenger.setMockStreamHandler(eventsChannel, null);
        messenger.setMockMethodCallHandler(channel, null);
      });

      final midi = MidiService(useBackgroundWorker: false);
      await midi.setSurfaceProtocolBindings((
        wired: SurfaceProtocol.mackieControl,
        network: SurfaceProtocol.mackieControl,
      ));
      await midi.setRouteBindings((
        generic: GenericMidiRoute.wired,
        surface: McuSurfaceRoute.disabled,
      ));
      await midi.setSurfaceProtocolBindings((
        wired: SurfaceProtocol.mackieControl,
        network: SurfaceProtocol.mackieControl,
      ));
      await midi.setRouteBindings((
        generic: GenericMidiRoute.wired,
        surface: McuSurfaceRoute.disabled,
      ));
      addTearDown(midi.dispose);
      final container = ProviderContainer.test(
        overrides: [midiServiceProvider.overrideWithValue(midi)],
      );
      container
          .read(layoutStateProvider.notifier)
          .addPageFromTemplate(
            FactoryPageTemplates.byId(PageTemplateId.mcuMixer8Track),
          );
      expect(await midi.startMcuSession(), isTrue);

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const MaterialApp(
            home: Scaffold(body: PerformanceZone(isMobile: true)),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('–8'), findsOneWidget);
      expect(find.text('–4'), findsOneWidget);
      expect(find.text('+4'), findsOneWidget);
      expect(find.text('+8'), findsOneWidget);
      expect(find.text('FOLLOW'), findsOneWidget);
      expect(find.text('CH 1'), findsOneWidget);
      expect(find.text('CH 5'), findsNothing);
      packets.clear();

      // –4 on 1-4 sends bankLeft and stays on 1-4 if Cubase sends no LCD change.
      await tester.tap(find.text('–4'));
      await tester.pumpAndSettle();
      expect(packets, [0x20902E7F, 0x20802E00]);
      expect(find.text('CH 1'), findsOneWidget);
      packets.clear();

      // +4 on 1-4 flips locally to 5-8 without sending MIDI.
      await tester.tap(find.text('+4'));
      await tester.pumpAndSettle();
      expect(find.text('CH 5'), findsOneWidget);
      expect(find.text('CH 1'), findsNothing);
      expect(packets, isEmpty);

      // +4 on 5-8 sends bankRight (0x2F) and flips to 1-4 once new LCD arrives.
      await tester.tap(find.text('+4'));
      await tester.pump();
      expect(packets, [0x20902F7F, 0x20802F00]);
      native.success({
        'type': 'sysex7',
        'generation': 42,
        'sequence': 1,
        'group': 0,
        'timestampNs': 1,
        'payload': Uint8List.fromList([
          0,
          0,
          0x66,
          0x14,
          0x12,
          56,
          ...'Track9 '.codeUnits,
        ]),
      });
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pumpAndSettle();
      expect(find.text('Track9'), findsOneWidget);
      packets.clear();

      // In-bank auto-follow: Select LED on strip 4 (0x1C) switches to 5-8 after 150ms.
      native.success(Int64List.fromList([-2, 42, 1, 0x20901C7F, 0, 1]));
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pumpAndSettle();
      expect(find.text('CH 5'), findsOneWidget);

      // Lock auto-follow, Select LED on strip 0 (0x18) does NOT switch while locked.
      await tester.tap(find.text('FOLLOW'));
      await tester.pumpAndSettle();
      expect(find.text('LOCKED'), findsOneWidget);
      native.success(Int64List.fromList([-2, 42, 1, 0x20901C00, 0, 2]));
      native.success(Int64List.fromList([-2, 42, 1, 0x2090187F, 0, 3]));
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pumpAndSettle();
      expect(find.text('CH 5'), findsOneWidget);

      // Unlocking FOLLOW immediately syncs to the already-lit Select LED (strip 0).
      await tester.tap(find.text('LOCKED'));
      await tester.pumpAndSettle();
      expect(find.text('Track9'), findsOneWidget);
    },
  );

  testWidgets(
    'MCU session self-heals non-primary Pan Page:02/02 without blind 0x2A tap',
    (tester) async {
      SharedPreferences.setMockInitialValues({
        'midi_route_bindings_v1': ['wired', 'disabled'],
        'surface_protocol_bindings_v1': ['mackieControl', 'mackieControl'],
      });
      const channel = MethodChannel('com.petersdigital.openmidicontrol/midi');
      const eventsChannel = EventChannel(
        'com.petersdigital.openmidicontrol/midi_events',
      );
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      late MockStreamHandlerEventSink native;
      final packets = <int>[];
      messenger.setMockStreamHandler(
        eventsChannel,
        MockStreamHandler.inline(
          onListen: (_, sink) {
            native = sink;
          },
        ),
      );
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'getMcuRouteGeneration') return 42;
        if (call.method == 'sendMcuBatch') {
          final data = call.arguments['events'] as Int64List;
          packets.addAll([for (var i = 0; i < data.length; i += 2) data[i]]);
        }
        return null;
      });
      addTearDown(() {
        messenger.setMockStreamHandler(eventsChannel, null);
        messenger.setMockMethodCallHandler(channel, null);
      });

      final midi = MidiService(useBackgroundWorker: false);
      await midi.setSurfaceProtocolBindings((
        wired: SurfaceProtocol.mackieControl,
        network: SurfaceProtocol.mackieControl,
      ));
      await midi.setRouteBindings((
        generic: GenericMidiRoute.wired,
        surface: McuSurfaceRoute.disabled,
      ));
      await midi.setSurfaceProtocolBindings((
        wired: SurfaceProtocol.mackieControl,
        network: SurfaceProtocol.mackieControl,
      ));
      await midi.setRouteBindings((
        generic: GenericMidiRoute.wired,
        surface: McuSurfaceRoute.disabled,
      ));
      addTearDown(midi.dispose);
      final container = ProviderContainer.test(
        overrides: [midiServiceProvider.overrideWithValue(midi)],
      );
      expect(await midi.startMcuSession(), isTrue);

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const MaterialApp(home: Scaffold(body: SizedBox.shrink())),
        ),
      );
      await tester.pump();
      expect(packets, isEmpty);

      // Primary Pan Page:01/02 does not trigger a reset chord.
      native.success({
        'type': 'sysex7',
        'generation': 42,
        'sequence': 1,
        'group': 0,
        'timestampNs': 1,
        'payload': Uint8List.fromList([
          0,
          0,
          0x66,
          0x14,
          0x12,
          0,
          ...'Pan            Left-Right              Page:01/02       '
              .codeUnits,
        ]),
      });
      await tester.pump();
      expect(packets, isEmpty);

      // Non-primary Pan Page:02/02 (Front-Rear) triggers SHIFT+0x30 once.
      native.success({
        'type': 'sysex7',
        'generation': 42,
        'sequence': 2,
        'group': 0,
        'timestampNs': 2,
        'payload': Uint8List.fromList([
          0,
          0,
          0x66,
          0x14,
          0x12,
          0,
          ...'Pan            Front-Rear              Page:02/02       '
              .codeUnits,
        ]),
      });
      await tester.pump();
      expect(packets, [0x2090467F, 0x2090307F, 0x20803000, 0x20804600]);
    },
  );

  testWidgets(
    'MCU -4 page stays on 1-4 when backward bank overlaps clamped tracks',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(384, 832);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      SharedPreferences.setMockInitialValues({
        'midi_route_bindings_v1': ['wired', 'disabled'],
        'surface_protocol_bindings_v1': ['mackieControl', 'mackieControl'],
      });
      const channel = MethodChannel('com.petersdigital.openmidicontrol/midi');
      const eventsChannel = EventChannel(
        'com.petersdigital.openmidicontrol/midi_events',
      );
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      late MockStreamHandlerEventSink native;
      messenger.setMockStreamHandler(
        eventsChannel,
        MockStreamHandler.inline(
          onListen: (_, sink) {
            native = sink;
          },
        ),
      );
      addTearDown(() => messenger.setMockStreamHandler(eventsChannel, null));
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'getMcuRouteGeneration') return 42;
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

      final midi = MidiService(useBackgroundWorker: false);
      await midi.setSurfaceProtocolBindings((
        wired: SurfaceProtocol.mackieControl,
        network: SurfaceProtocol.mackieControl,
      ));
      await midi.setRouteBindings((
        generic: GenericMidiRoute.wired,
        surface: McuSurfaceRoute.disabled,
      ));
      await midi.setSurfaceProtocolBindings((
        wired: SurfaceProtocol.mackieControl,
        network: SurfaceProtocol.mackieControl,
      ));
      await midi.setRouteBindings((
        generic: GenericMidiRoute.wired,
        surface: McuSurfaceRoute.disabled,
      ));
      addTearDown(midi.dispose);
      final container = ProviderContainer.test(
        overrides: [midiServiceProvider.overrideWithValue(midi)],
      );
      container
          .read(layoutStateProvider.notifier)
          .addPageFromTemplate(
            FactoryPageTemplates.byId(PageTemplateId.mcuMixer8Track),
          );
      expect(await midi.startMcuSession(), isTrue);

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const MaterialApp(
            home: Scaffold(body: PerformanceZone(isMobile: true)),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Clamped 11-track bank: slots 0..3 = AUD 04..07, slots 4..7 = AUD 08..INS 01.
      native.success({
        'type': 'sysex7',
        'generation': 42,
        'sequence': 1,
        'group': 0,
        'timestampNs': 1,
        'payload': Uint8List.fromList([
          0,
          0,
          0x66,
          0x14,
          0x12,
          0,
          ...'AUD 04 AUD 05 AUD 06 AUD 07 AUD 08 AUD 09 AUD 10 INS 01 '
              .codeUnits,
        ]),
      });
      await tester.pumpAndSettle();
      expect(find.text('AUD 04'), findsOneWidget);

      // Tap -4 on subBank 0 -> sends bankLeft; host replies with AUD 01..08.
      await tester.tap(find.text('–4'));
      await tester.pump();
      native.success({
        'type': 'sysex7',
        'generation': 42,
        'sequence': 2,
        'group': 0,
        'timestampNs': 2,
        'payload': Uint8List.fromList([
          0,
          0,
          0x66,
          0x14,
          0x12,
          0,
          ...'AUD 01 AUD 02 AUD 03 AUD 04 AUD 05 AUD 06 AUD 07 AUD 08 '
              .codeUnits,
        ]),
      });
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pumpAndSettle();

      // Overlap (AUD 05..07) keeps subBank at 0 (AUD 01..04), not 1 (AUD 05..08).
      expect(find.text('AUD 01'), findsOneWidget);
      expect(find.text('AUD 05'), findsNothing);
    },
  );

  testWidgets(
    'MCU active-touch veto defers auto-follow until release and resumes',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(384, 832);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      SharedPreferences.setMockInitialValues({
        'midi_route_bindings_v1': ['wired', 'disabled'],
        'surface_protocol_bindings_v1': ['mackieControl', 'mackieControl'],
      });
      const channel = MethodChannel('com.petersdigital.openmidicontrol/midi');
      const eventsChannel = EventChannel(
        'com.petersdigital.openmidicontrol/midi_events',
      );
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      late MockStreamHandlerEventSink native;
      messenger.setMockStreamHandler(
        eventsChannel,
        MockStreamHandler.inline(
          onListen: (_, sink) {
            native = sink;
          },
        ),
      );
      addTearDown(() => messenger.setMockStreamHandler(eventsChannel, null));
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'getMcuRouteGeneration') return 42;
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

      final midi = MidiService(useBackgroundWorker: false);
      await midi.setSurfaceProtocolBindings((
        wired: SurfaceProtocol.mackieControl,
        network: SurfaceProtocol.mackieControl,
      ));
      await midi.setRouteBindings((
        generic: GenericMidiRoute.wired,
        surface: McuSurfaceRoute.disabled,
      ));
      await midi.setSurfaceProtocolBindings((
        wired: SurfaceProtocol.mackieControl,
        network: SurfaceProtocol.mackieControl,
      ));
      await midi.setRouteBindings((
        generic: GenericMidiRoute.wired,
        surface: McuSurfaceRoute.disabled,
      ));
      addTearDown(midi.dispose);
      final container = ProviderContainer.test(
        overrides: [midiServiceProvider.overrideWithValue(midi)],
      );
      container
          .read(layoutStateProvider.notifier)
          .addPageFromTemplate(
            FactoryPageTemplates.byId(PageTemplateId.mcuMixer8Track),
          );
      expect(await midi.startMcuSession(), isTrue);

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const MaterialApp(
            home: Scaffold(body: PerformanceZone(isMobile: true)),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Move to subBank 1 (CH 5..8) and let the 300ms post-bank cooldown expire.
      await tester.tap(find.text('+4'));
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pumpAndSettle();
      expect(find.text('CH 5'), findsOneWidget);

      // Hold a fader on subBank 1.
      final faderCenter = tester.getCenter(find.byType(McuLineFader).first);
      final gesture = await tester.startGesture(faderCenter);
      await tester.pump();
      expect(midi.hasHeldMcuGesture, isTrue);

      // Select LED on strip 1 (0x19 -> CH 1..4) is vetoed while held.
      native.success(Int64List.fromList([-2, 42, 1, 0x2090197F, 0, 1]));
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pumpAndSettle();
      expect(find.text('CH 5'), findsOneWidget);

      // Releasing the fader clears the gesture and immediately syncs to CH 1..4.
      await gesture.up();
      await tester.pumpAndSettle();
      expect(midi.hasHeldMcuGesture, isFalse);
      expect(find.text('CH 2'), findsOneWidget);

      // Regular auto-follow continues to work afterward.
      native.success(Int64List.fromList([-2, 42, 1, 0x20901900, 0, 2]));
      native.success(Int64List.fromList([-2, 42, 1, 0x20901C7F, 0, 3]));
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pumpAndSettle();
      expect(find.text('CH 5'), findsOneWidget);
    },
  );

  testWidgets(
    'MCU +8 freezes display during settle, avoids wrong-half flash, and holds end boundary',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(384, 832);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      SharedPreferences.setMockInitialValues({
        'midi_route_bindings_v1': ['wired', 'disabled'],
        'surface_protocol_bindings_v1': ['mackieControl', 'mackieControl'],
      });
      const channel = MethodChannel('com.petersdigital.openmidicontrol/midi');
      const eventsChannel = EventChannel(
        'com.petersdigital.openmidicontrol/midi_events',
      );
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      late MockStreamHandlerEventSink native;
      messenger.setMockStreamHandler(
        eventsChannel,
        MockStreamHandler.inline(
          onListen: (_, sink) {
            native = sink;
          },
        ),
      );
      addTearDown(() => messenger.setMockStreamHandler(eventsChannel, null));
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'getMcuRouteGeneration') return 42;
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

      final midi = MidiService(useBackgroundWorker: false);
      await midi.setSurfaceProtocolBindings((
        wired: SurfaceProtocol.mackieControl,
        network: SurfaceProtocol.mackieControl,
      ));
      await midi.setRouteBindings((
        generic: GenericMidiRoute.wired,
        surface: McuSurfaceRoute.disabled,
      ));
      await midi.setSurfaceProtocolBindings((
        wired: SurfaceProtocol.mackieControl,
        network: SurfaceProtocol.mackieControl,
      ));
      await midi.setRouteBindings((
        generic: GenericMidiRoute.wired,
        surface: McuSurfaceRoute.disabled,
      ));
      addTearDown(midi.dispose);
      final container = ProviderContainer.test(
        overrides: [midiServiceProvider.overrideWithValue(midi)],
      );
      container
          .read(layoutStateProvider.notifier)
          .addPageFromTemplate(
            FactoryPageTemplates.byId(PageTemplateId.mcuMixer8Track),
          );
      expect(await midi.startMcuSession(), isTrue);

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const MaterialApp(
            home: Scaffold(body: PerformanceZone(isMobile: true)),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Offset 8: slots 0..3 = AUD 09..INS 02, slots 4..7 = INS 03..SAMP 02.
      native.success({
        'type': 'sysex7',
        'generation': 42,
        'sequence': 1,
        'group': 0,
        'timestampNs': 1,
        'payload': Uint8List.fromList([
          0,
          0,
          0x66,
          0x14,
          0x12,
          0,
          ...'AUD 09 AUD 10 INS 01 INS 02 INS 03 INS 04 SAMP01 SAMP02 '
              .codeUnits,
        ]),
      });
      await tester.pumpAndSettle();
      expect(find.text('AUD 09'), findsOneWidget);

      // Tap +8 -> Cubase replies with clamped Offset 12 (INS 03..SAMP 02 | DRM 01..MIDI 02).
      await tester.tap(find.text('+8'));
      await tester.pump();
      native.success({
        'type': 'sysex7',
        'generation': 42,
        'sequence': 2,
        'group': 0,
        'timestampNs': 2,
        'payload': Uint8List.fromList([
          0,
          0,
          0x66,
          0x14,
          0x12,
          0,
          ...'INS 03 INS 04 SAMP01 SAMP02 DRM 01 DRM 02 MIDI01 MIDI02 '
              .codeUnits,
        ]),
      });
      await tester.pump(const Duration(milliseconds: 10));
      // Frozen during 45ms settle: still shows AUD 09, no INS 03 flash.
      expect(find.text('AUD 09'), findsOneWidget);
      expect(find.text('INS 03'), findsNothing);

      // After settle, lands directly on DRM 01..MIDI 02 (subBank 1).
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pumpAndSettle();
      expect(find.text('DRM 01'), findsOneWidget);

      // Tap +8 again at the end with NO LCD response -> stays on DRM 01.
      await tester.tap(find.text('+8'));
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pumpAndSettle();
      expect(find.text('DRM 01'), findsOneWidget);
      expect(find.text('INS 03'), findsNothing);
    },
  );

  testWidgets(
    'MCU post-bank cooldown suppresses bank-refresh Select LEDs for 300ms',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(384, 832);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      SharedPreferences.setMockInitialValues({
        'midi_route_bindings_v1': ['wired', 'disabled'],
        'surface_protocol_bindings_v1': ['mackieControl', 'mackieControl'],
      });
      const channel = MethodChannel('com.petersdigital.openmidicontrol/midi');
      const eventsChannel = EventChannel(
        'com.petersdigital.openmidicontrol/midi_events',
      );
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      late MockStreamHandlerEventSink native;
      messenger.setMockStreamHandler(
        eventsChannel,
        MockStreamHandler.inline(
          onListen: (_, sink) {
            native = sink;
          },
        ),
      );
      addTearDown(() => messenger.setMockStreamHandler(eventsChannel, null));
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'getMcuRouteGeneration') return 42;
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

      final midi = MidiService(useBackgroundWorker: false);
      await midi.setSurfaceProtocolBindings((
        wired: SurfaceProtocol.mackieControl,
        network: SurfaceProtocol.mackieControl,
      ));
      await midi.setRouteBindings((
        generic: GenericMidiRoute.wired,
        surface: McuSurfaceRoute.disabled,
      ));
      await midi.setSurfaceProtocolBindings((
        wired: SurfaceProtocol.mackieControl,
        network: SurfaceProtocol.mackieControl,
      ));
      await midi.setRouteBindings((
        generic: GenericMidiRoute.wired,
        surface: McuSurfaceRoute.disabled,
      ));
      addTearDown(midi.dispose);
      final container = ProviderContainer.test(
        overrides: [midiServiceProvider.overrideWithValue(midi)],
      );
      container
          .read(layoutStateProvider.notifier)
          .addPageFromTemplate(
            FactoryPageTemplates.byId(PageTemplateId.mcuMixer8Track),
          );
      expect(await midi.startMcuSession(), isTrue);

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const MaterialApp(
            home: Scaffold(body: PerformanceZone(isMobile: true)),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Tap +4 to move to CH 5..8; Select LED 0x18 inside 300ms cooldown is ignored.
      await tester.tap(find.text('+4'));
      await tester.pump();
      native.success(Int64List.fromList([-2, 42, 1, 0x2090187F, 0, 1]));
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pumpAndSettle();
      expect(find.text('CH 5'), findsOneWidget);

      // After 350ms cooldown expires, a fresh Select LED 0x18 auto-follows to CH 1..4.
      await tester.pump(const Duration(milliseconds: 200));
      native.success(Int64List.fromList([-2, 42, 1, 0x2090187F, 0, 2]));
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pumpAndSettle();
      expect(find.text('CH 1'), findsOneWidget);
    },
  );
}
