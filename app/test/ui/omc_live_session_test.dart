// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

import 'package:app/core/models/action_payload.dart';
import 'package:app/core/protocol/mixer/surface_action_dispatcher.dart';
import 'package:app/core/protocol/omc_host/omc_host_coordinator.dart';
import 'package:app/core/protocol/omc_host/omc_host_message.dart';
import 'package:app/ui/midi_service.dart';
import 'package:app/ui/midi_settings_state.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/simulated_omc_host.dart';

Future<void> _waitFor(bool Function() condition, {int timeoutMs = 3000}) async {
  final clock = Stopwatch()..start();
  while (!condition()) {
    if (clock.elapsedMilliseconds > timeoutMs) {
      fail('Condition not met within $timeoutMs ms');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

Future<void> _wait(int ms) => Future<void>.delayed(Duration(milliseconds: ms));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late SimulatedOmcHost host;
  late MidiService midi;

  Future<void> start({bool confirmFrames = true, bool waitReady = true}) async {
    SharedPreferences.setMockInitialValues({});
    host = SimulatedOmcHost()..confirmFrames = confirmFrames;
    host.attach();
    midi = MidiService(useBackgroundWorker: false);
    await midi.setSurfaceProtocolBindings((
      wired: SurfaceProtocol.openHostProtocol,
      network: SurfaceProtocol.openHostProtocol,
    ));
    await midi.setRouteBindings((
      generic: GenericMidiRoute.wired,
      surface: McuSurfaceRoute.wired,
    ));
    addTearDown(() {
      midi.dispose();
      host.detach();
    });
    if (waitReady) {
      await _waitFor(() => midi.omcCoordinator.isReady);
      await _wait(150);
      host.clearLog();
    }
  }

  test('connects through a host that merges same-tick messages', () async {
    await start(waitReady: false);
    final clock = Stopwatch()..start();
    await _waitFor(() => midi.omcCoordinator.isReady);

    expect(clock.elapsedMilliseconds, lessThan(1000));
    expect(host.damagedFrames, 0);
    expect(midi.sharedMixerState.stripAt(0).title, 'Track 1');
  });

  test('a host that never confirms frames still connects', () async {
    await start(confirmFrames: false, waitReady: false);
    await _waitFor(() => midi.omcCoordinator.isReady, timeoutMs: 5000);
    expect(host.damagedFrames, 0);
  });

  test('fader moves do not wait for unconfirmed frames', () async {
    await start();
    host.confirmFrames = false;
    const fader = McuActionPayload.fader(0);
    final owner = Object();
    expect(midi.beginMcuGesture(fader, owner), isTrue);
    midi.updateMcuFaderGesture(fader, owner, 9000, isFinal: false);

    await _wait(40);
    expect(
      host.sentWords.where((s) => (s.word & 0x00F00000) == 0x00E00000),
      isNotEmpty,
    );
    midi.endMcuGesture(fader, owner);
  });

  test('a bank button is seen as a press followed by a release', () async {
    await start();
    midi.navigateMcuBank(TransportAction.bankRight);
    await _waitFor(() => host.seenEdges.length >= 2);

    final note = TransportAction.bankRight.index;
    expect(host.seenEdges, [
      (channel: 9, note: note, on: true),
      (channel: 9, note: note, on: false),
    ]);
  });

  for (final button in McuChannelButton.values) {
    test('${button.name} is held for as long as the finger is', () async {
      await start();
      final target = McuActionPayload.channelButton(2, button);
      final owner = Object();

      expect(midi.beginMcuGesture(target, owner), isTrue);
      await _wait(80);
      expect(host.seenEdges.map((e) => (e.channel, e.on)), [(2, true)]);

      midi.endMcuGesture(target, owner);
      await _waitFor(() => host.seenEdges.length == 2);
      expect(host.seenEdges.last.on, isFalse);
    });
  }

  test('a held button is released when the session stops', () async {
    await start();
    const target = McuActionPayload.channelButton(0, McuChannelButton.mute);
    midi.beginMcuGesture(target, Object());
    await _wait(60);

    midi.stopOmcSession();
    await _waitFor(() => host.seenEdges.length == 2);
    expect(host.seenEdges.last.on, isFalse);
  });

  for (final button in [
    SurfaceStripButton.monitor,
    SurfaceStripButton.automationRead,
    SurfaceStripButton.automationWrite,
    SurfaceStripButton.instrument,
  ]) {
    test('tapping ${button.name} twice is two full presses', () async {
      await start();
      expect(midi.tapSurfaceStripButton(1, button), isTrue);
      expect(midi.tapSurfaceStripButton(1, button), isTrue);
      await _waitFor(() => host.seenEdges.length >= 4);

      expect(host.seenEdges.map((e) => e.note).toSet(), {button.index});
      expect(host.seenEdges.map((e) => e.on), [true, false, true, false]);
    });
  }

  test('a transport key can be held down', () async {
    await start();
    const target = McuActionPayload.transport(TransportAction.fastForward);
    final owner = Object();
    expect(midi.beginMcuGesture(target, owner), isTrue);
    await _wait(120);
    expect(host.seenEdges.map((e) => e.on), [true]);

    midi.endMcuGesture(target, owner);
    await _waitFor(() => host.seenEdges.length == 2);
    expect(host.seenEdges.last.on, isFalse);
  });

  test('a parameter switch is pressed and then released', () async {
    await start();
    midi.requestOmcDomainSnapshot(OmcHostSnapshotScope.sends);
    await _waitFor(
      () => midi.sharedMixerState.parameters.keys.any(
        (key) => key.domain == OmcHostDomain.send,
      ),
    );
    host.clearLog();

    for (var i = 0; i < 2; i++) {
      expect(
        midi.tapOmcParameterSwitch(
          domain: OmcHostDomain.send,
          slot: 1,
          paramIndex: 2,
        ),
        isTrue,
      );
    }
    await _waitFor(() => host.seenCc(12, 6).length >= 4);
    expect(host.seenCc(12, 6), [127, 0, 127, 0]);
  });

  test('opening a page asks for its data without stopping the mixer', () async {
    await start();
    midi.requestOmcDomainSnapshot(OmcHostSnapshotScope.eq);
    await _waitFor(() => host.snapshotRequests.isNotEmpty);

    expect(host.snapshotRequests.single.reason, OmcHostSyncReason.domainLoad);
    expect(
      host.snapshotRequests.single.scopeFlags & OmcHostSnapshotScope.eq,
      isNot(0),
    );
    expect(midi.hasMcuRoute, isTrue);
  });

  test('paging keeps the surface connected', () async {
    await start();
    final routes = <bool>[];
    final subscription = midi.mcuRouteChanges.listen(routes.add);
    addTearDown(subscription.cancel);
    host.trackOffset = 8;
    midi.navigateMcuBank(TransportAction.bankRight);
    await _waitFor(() => midi.sharedMixerState.stripAt(0).trackId == 'tr-8');
    expect(routes, isNot(contains(false)));
    expect(midi.hasMcuRoute, isTrue);
  });

  test('one encoder step moves pan by one unit', () async {
    await start();
    midi.turnMcuVPot(0, 1);
    final pan = midi.sharedMixerState.stripAt(0).pan.value14;
    expect(pan - 8192, inInclusiveRange(78, 86));
  });
}
