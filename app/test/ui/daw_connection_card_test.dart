// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

import 'package:app/core/protocol/omc_host/omc_host_coordinator.dart';
import 'package:app/ui/midi_service.dart';
import 'package:app/ui/midi_settings_screen.dart';
import 'package:app/ui/midi_settings_state.dart';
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

  Future<void> open(
    WidgetTester tester, {
    SurfaceProtocol protocol = SurfaceProtocol.openHostProtocol,
    bool online = true,
  }) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1000, 2000);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    SharedPreferences.setMockInitialValues({});
    host = SimulatedOmcHost()..attach();
    host.online = online;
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
        .setWired(protocol);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: MidiSettingsScreen()),
      ),
    );
    await settle(tester, 1000);
    host.clearLog();
  }

  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    midi.stopOmcSession();
    await settle(tester, 100);
  }

  Finder row(String label) => find.byKey(ValueKey('daw_$label'));
  Finder inRow(String label, String text) =>
      find.descendant(of: row(label), matching: find.textContaining(text));

  testWidgets('each part of the connection has its own status', (tester) async {
    await open(tester);
    expect(midi.omcCoordinator.isReady, isTrue);
    expect(inRow('generic', 'Not connected'), findsOneWidget);
    expect(inRow('surface', 'Connected'), findsOneWidget);
    expect(inRow('adapter', 'Cubase 16'), findsOneWidget);
    expect(inRow('adapter', 'script 16.0.5'), findsOneWidget);
    expect(inRow('mixer', 'Synchronized'), findsOneWidget);
    expect(inRow('bank', '1–8 of 24'), findsOneWidget);
    await close(tester);
  });

  testWidgets('Resync asks the host for the mixer again', (tester) async {
    await open(tester);
    await tester.tap(find.text('Resync mixer'));
    await settle(tester);
    expect(host.snapshotRequests.map((r) => r.reason), [
      OmcHostSyncReason.manual,
    ]);
    expect(midi.omcCoordinator.isReady, isTrue);
    await close(tester);
  });

  testWidgets('a missing adapter shows what to check', (tester) async {
    await open(tester, online: false);
    expect(inRow('adapter', 'Calling'), findsOneWidget);
    // The session counts real time, so skip ahead instead of waiting.
    for (var i = 1; i <= 6; i++) {
      midi.omcCoordinator.poll(midi.currentStopwatchMs + i * 2000);
    }
    await settle(tester, 200);
    expect(inRow('surface', 'Connected'), findsOneWidget);
    expect(inRow('adapter', 'No answer'), findsOneWidget);
    expect(inRow('mixer', 'Not loaded'), findsOneWidget);
    expect(find.textContaining('Start your DAW'), findsOneWidget);
    await close(tester);
  });

  testWidgets('diagnostics refresh only while they are open', (tester) async {
    await open(tester);
    expect(find.text('Session'), findsNothing);
    await tester.tap(find.text('Protocol diagnostics'));
    await settle(tester, 500);
    expect(inRow('session', '1 started'), findsOneWidget);
    expect(inRow('protocol', '1.0'), findsOneWidget);
    expect(inRow('capabilities', 'Meters'), findsOneWidget);
    expect(inRow('snapshot', ' ms'), findsOneWidget);
    expect(inRow('stale', '0'), findsOneWidget);
    // No Network MIDI 2.0 session in this test: its counters are unknown.
    expect(inRow('network', '–'), findsOneWidget);
    expect(inRow('repairs', '–'), findsOneWidget);

    midi.omcCoordinator.diagnostics.staleDropped = 12;
    await settle(tester, 1100);
    expect(inRow('stale', '12'), findsOneWidget);

    await tester.tap(find.text('Protocol diagnostics'));
    await settle(tester, 500);
    midi.stopOmcSession();
    await settle(tester, 100);
    await tester.pump(const Duration(milliseconds: 1100));
    expect(tester.binding.hasScheduledFrame, isFalse);
    await close(tester);
  });

  testWidgets('Mackie Control does not show the card', (tester) async {
    await open(tester, protocol: SurfaceProtocol.mackieControl);
    expect(find.text('Resync mixer'), findsNothing);
    await close(tester);
  });
}
