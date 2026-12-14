// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial
import 'dart:async';
import 'dart:typed_data';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:app/core/models/midi_event.dart';
import 'package:app/core/models/midi_route_bindings.dart';
import 'package:app/core/models/action_payload.dart';
import 'package:app/core/protocol/mcu/mcu_codec.dart';
import 'package:app/ui/midi_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('EventChannel Multiplexing (Hotplug & Stream Integrations)', () {
    test('Auto detects MCU on scoped generation and group', () async {
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const midi = MethodChannel('com.petersdigital.openmidicontrol/midi');
      const events = EventChannel(
        'com.petersdigital.openmidicontrol/midi_events',
      );
      late MockStreamHandlerEventSink native;
      messenger.setMockStreamHandler(
        events,
        MockStreamHandler.inline(onListen: (_, sink) => native = sink),
      );
      messenger.setMockMethodCallHandler(midi, (call) async {
        if (call.method == 'getSurfaceDetectionRoute') {
          return {'generation': 42, 'supportsMcu': true};
        }
        return null;
      });
      addTearDown(() {
        messenger.setMockStreamHandler(events, null);
        messenger.setMockMethodCallHandler(midi, null);
      });
      final service = MidiService(useBackgroundWorker: false);
      await service.setSurfaceProtocolBindings((
        wired: SurfaceProtocol.mackieControl,
        network: SurfaceProtocol.mackieControl,
      ));
      await service.setRouteBindings((
        generic: GenericMidiRoute.wired,
        surface: McuSurfaceRoute.disabled,
      ));
      addTearDown(service.dispose);
      Future<void> tick() => Future<void>.delayed(Duration.zero);

      void notify(int generation, List<int> bytes, int ns) {
        native.success({
          'type': 'sysex7',
          'generation': generation,
          'sequence': 1,
          'group': 0,
          'timestampNs': ns,
          'payload': Uint8List.fromList(bytes),
        });
      }

      await tick();
      await service.setAutoMode(true);
      notify(41, [0, 0, 0x66, 0x14, 0x1a, 0], 1000000000);
      await tick();
      expect(service.hasMcuRoute, isFalse);

      notify(42, [0, 0, 0x66, 0x14, 0x1a, 0], 3000000000);
      await tick();
      expect(service.hasMcuRoute, isTrue);
      expect(service.mcuSessionStatus, McuSessionStatus.hostResponding);
      await service.setAutoMode(false);
    });

    test('MCU status follows only the active generation and group', () async {
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const midi = MethodChannel('com.petersdigital.openmidicontrol/midi');
      const events = EventChannel(
        'com.petersdigital.openmidicontrol/midi_events',
      );
      var generation = 41;
      late MockStreamHandlerEventSink native;
      messenger.setMockMethodCallHandler(
        midi,
        (call) async =>
            call.method == 'getMcuRouteGeneration' ? generation : null,
      );
      messenger.setMockStreamHandler(
        events,
        MockStreamHandler.inline(onListen: (_, sink) => native = sink),
      );
      addTearDown(() {
        messenger.setMockStreamHandler(events, null);
        messenger.setMockMethodCallHandler(midi, null);
      });
      final service = MidiService(useBackgroundWorker: false);
      await service.setSurfaceProtocolBindings((
        wired: SurfaceProtocol.mackieControl,
        network: SurfaceProtocol.mackieControl,
      ));
      await service.setRouteBindings((
        generic: GenericMidiRoute.wired,
        surface: McuSurfaceRoute.disabled,
      ));
      addTearDown(service.dispose);
      const disconnected = McuSessionStatus.disconnected;
      const waiting = McuSessionStatus.awaitingFeedback;
      const responding = McuSessionStatus.hostResponding;
      final states = <McuSessionStatus>[];
      final subscription = service.mcuSessionStatusChanges.listen(states.add);
      addTearDown(subscription.cancel);
      Future<void> tick() => Future<void>.delayed(Duration.zero);
      void notify(int port, int group, List<int> payload) {
        native.success({
          'type': 'sysex7',
          'generation': port,
          'sequence': 1,
          'group': group,
          'timestampNs': 0,
          'payload': Uint8List.fromList(payload),
        });
      }

      const startup = [0, 0, 0x66, 0x14, 0x1a, 0];
      await tick();
      expect(await service.startMcuSession(group: 2), isTrue);
      expect(service.hasMcuRoute, isTrue);
      expect(service.mcuSessionStatus, waiting);
      notify(40, 2, startup);
      notify(41, 1, startup);
      notify(41, 2, [0, 0, 0x66, 0x05, 0x1a, 0]);
      notify(41, 2, [0, 0, 0x66, 0x14, 0x1a, 0, 0]);
      await tick();
      expect(states, [disconnected, waiting]);

      notify(41, 2, startup);
      notify(41, 2, [0, 0, 0x66, 0x15, 0x1a, 0]);
      await tick();
      expect(states, [disconnected, waiting, responding]);
      expect(service.mcuFaderValue(0), isNull);

      generation = 42;
      expect(await service.startMcuSession(group: 2), isTrue);
      notify(41, 2, startup);
      await tick();
      expect(service.mcuSessionStatus, waiting);
      native.success(Int64List.fromList([-2, 42, 1, 0x22e04064, 0, 1000]));
      await tick();
      expect(service.mcuSessionStatus, responding);
      expect(service.mcuFaderValue(0), 12864);

      service.stopMcuSession();
      notify(42, 2, startup);
      await tick();
      expect(service.mcuSessionStatus, disconnected);
      expect(service.mcuFaderValue(0), isNull);
      expect(states, [
        disconnected,
        waiting,
        responding,
        disconnected,
        waiting,
        responding,
        disconnected,
      ]);
    });

    test(
      'outbound SysEx7 carries the selected generation and validates input',
      () async {
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        const channel = MethodChannel('com.petersdigital.openmidicontrol/midi');
        const events = EventChannel(
          'com.petersdigital.openmidicontrol/midi_events',
        );
        messenger.setMockStreamHandler(
          events,
          MockStreamHandler.inline(onListen: (_, _) {}),
        );
        final requests = <Map<Object?, Object?>>[];
        messenger.setMockMethodCallHandler(channel, (call) async {
          if (call.method == 'getMidiOutputGeneration') return 42;
          if (call.method == 'sendSysEx7') {
            final args = call.arguments as Map<Object?, Object?>;
            requests.add(args);
            if (args['generation'] != 42) {
              throw PlatformException(code: 'MIDI_ROUTE_CHANGED');
            }
            return true;
          }
          return null;
        });
        addTearDown(() {
          messenger.setMockMethodCallHandler(channel, null);
          messenger.setMockStreamHandler(events, null);
        });
        final service = MidiService(useBackgroundWorker: false);
        await service.setSurfaceProtocolBindings((
          wired: SurfaceProtocol.mackieControl,
          network: SurfaceProtocol.mackieControl,
        ));
        await service.setRouteBindings((
          generic: GenericMidiRoute.wired,
          surface: McuSurfaceRoute.disabled,
        ));
        addTearDown(service.dispose);
        final generation = await service.getMidiOutputGeneration();
        final inquiry = Uint8List.fromList([0x7e, 0x7f, 6, 1]);

        expect(generation, 42);
        expect(
          await service.sendSysEx7(
            generation: generation!,
            payload: inquiry,
            group: 2,
          ),
          isTrue,
        );
        expect(
          await service.sendSysEx7(generation: 41, payload: inquiry),
          isFalse,
        );
        expect(
          await service.sendSysEx7(generation: 42, payload: Uint8List(513)),
          isFalse,
        );
        expect(
          await service.sendSysEx7(
            generation: 42,
            payload: Uint8List.fromList([0xf0]),
          ),
          isFalse,
        );
        expect(
          await service.sendSysEx7(generation: 42, payload: inquiry, group: 16),
          isFalse,
        );
        expect(requests, hasLength(2));
        expect(requests.first['generation'], 42);
        expect(requests.first['group'], 2);
        expect(requests.first['payload'], inquiry);
      },
    );

    test(
      'SysEx7 records reach the control stream alongside voice batches',
      () async {
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        const midiChannel = MethodChannel(
          'com.petersdigital.openmidicontrol/midi',
        );
        const eventsChannel = EventChannel(
          'com.petersdigital.openmidicontrol/midi_events',
        );
        late MockStreamHandlerEventSink native;
        messenger.setMockMethodCallHandler(midiChannel, (_) async => null);
        messenger.setMockStreamHandler(
          eventsChannel,
          MockStreamHandler.inline(
            onListen: (arguments, events) {
              expect(arguments, 3);
              native = events;
            },
          ),
        );
        addTearDown(() {
          messenger.setMockMethodCallHandler(midiChannel, null);
          messenger.setMockStreamHandler(eventsChannel, null);
        });
        final service = MidiService(useBackgroundWorker: false);
        await service.setSurfaceProtocolBindings((
          wired: SurfaceProtocol.mackieControl,
          network: SurfaceProtocol.mackieControl,
        ));
        await service.setRouteBindings((
          generic: GenericMidiRoute.wired,
          surface: McuSurfaceRoute.disabled,
        ));
        addTearDown(service.dispose);
        final captured = service.sysEx7Frames.take(2).toList();
        final voice = service.midiEventsStream.first;
        await Future<void>.delayed(Duration.zero);
        final record = <String, Object>{
          'type': 'sysex7',
          'generation': 42,
          'sequence': 1,
          'group': 7,
          'timestampNs': 1234567890123,
          'payload': Uint8List.fromList([0, 0, 0x66, 0x14, 0x1a, 0]),
        };
        native.success({...record, 'group': 16});
        native.success({...record, 'payload': Uint8List(513)});
        native.success({
          ...record,
          'payload': Uint8List.fromList([0x80]),
        });
        native.success(record);
        native.success(Int64List.fromList([-2, 42, 1, 0x20e74064, 0, 1000]));
        native.success({...record, 'sequence': 2});

        final frames = await captured;
        expect(frames.map((frame) => frame.sequence), [1, 2]);
        expect(frames.first.payload, [0, 0, 0x66, 0x14, 0x1a, 0]);
        expect(frames.first.group, 7);
        expect(frames.first.generation, 42);
        expect(frames.first.timestampNs, 1234567890123);
        expect(() => frames.first.payload[0] = 1, throwsUnsupportedError);
        expect((await voice).single.ump, 0x20e74064);
      },
    );

    test(
      'MCU routes gestures to the selected generation and consumes host feedback',
      () async {
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        const midiChannel = MethodChannel(
          'com.petersdigital.openmidicontrol/midi',
        );
        const eventsChannel = EventChannel(
          'com.petersdigital.openmidicontrol/midi_events',
        );
        late MockStreamHandlerEventSink native;
        messenger.setMockStreamHandler(
          eventsChannel,
          MockStreamHandler.inline(onListen: (_, events) => native = events),
        );
        final outbound = <Map<dynamic, dynamic>>[];
        messenger.setMockMethodCallHandler(midiChannel, (call) async {
          if (call.method == 'getMcuRouteGeneration') return 42;
          if (call.method == 'sendMcuBatch' ||
              call.method == 'sendMidiCCBatch') {
            outbound.add(call.arguments as Map<dynamic, dynamic>);
          }
          return null;
        });
        addTearDown(() {
          messenger.setMockMethodCallHandler(midiChannel, null);
          messenger.setMockStreamHandler(eventsChannel, null);
        });
        final service = MidiService(useBackgroundWorker: false);
        await service.setSurfaceProtocolBindings((
          wired: SurfaceProtocol.mackieControl,
          network: SurfaceProtocol.mackieControl,
        ));
        await service.setRouteBindings((
          generic: GenericMidiRoute.wired,
          surface: McuSurfaceRoute.disabled,
        ));
        addTearDown(service.dispose);
        expect(await service.startMcuSession(), isTrue);

        const fader = McuActionPayload.fader(0);
        service.sendMcuSwitch(fader, pressed: true);
        service.sendMcuFader(0, 8192);
        service.sendMcuFader(0, 8193, isFinal: true);
        service.sendMcuSwitch(fader, pressed: false);
        service.turnMcuVPot(7, 1);
        service.turnMcuVPot(7, 1);
        service.tapMcuSwitch(
          const McuActionPayload.transport(TransportAction.play),
        );
        expect(outbound.map((batch) => batch['generation']).toSet(), {42});
        expect(
          outbound.expand((batch) {
            final events = batch['events'] as Int64List;
            return [for (var i = 0; i < events.length; i += 2) events[i]];
          }),
          [
            0x2090687F,
            0x20E00040,
            0x20E00140,
            0x20806800,
            0x20B01701,
            0x20B01701,
            0x20905E7F,
            0x20805E00,
          ],
        );
        outbound.clear();

        native.success(
          Int64List.fromList([
            -2,
            42,
            3,
            0x40E70000,
            0x80040001,
            2500000,
            0x40905E00,
            0xFFFF0000,
            2500001,
            0x40BF4500,
            0x62000000,
            2500002,
          ]),
        );
        native.success(Int64List.fromList([-2, 43, 1, 0x20905E00, 0, 2500003]));
        native.success(Int64List.fromList([-2, 42, 1, 0x2190187F, 0, 2500004]));
        await Future<void>.delayed(Duration.zero);
        expect(service.mcuFaderValue(7), 8193);
        expect(service.mcuLampState(0x5E), McuLampState.on);
        expect(service.mcuTimeDigit(5), 0x31);
        expect(service.mcuLampState(0x18), isNull);
        final notes = service.currentState['notes'] as Map<int, List<int>>;
        expect(notes[0], [0x18]);
        expect(outbound, isEmpty);

        service.stopMcuSession();
        native.success(Int64List.fromList([-2, 42, 1, 0x20905E7F, 0, 2500005]));
        await Future<void>.delayed(Duration.zero);
        expect(service.mcuLampState(0x5E), isNull);
        final genericNotes =
            service.currentState['notes'] as Map<int, List<int>>;
        expect(genericNotes[0], [0x18, 0x5E]);
        expect(outbound, isEmpty);
      },
    );

    test(
      'v2 validates packet extent and preserves unsigned MT 4 values',
      () async {
        late MockStreamHandlerEventSink native;
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockStreamHandler(
              const EventChannel(
                'com.petersdigital.openmidicontrol/midi_events',
              ),
              MockStreamHandler.inline(
                onListen: (arguments, events) {
                  expect(arguments, 3);
                  native = events;
                },
              ),
            );
        final service = MidiService(useBackgroundWorker: false);
        await service.setSurfaceProtocolBindings((
          wired: SurfaceProtocol.mackieControl,
          network: SurfaceProtocol.mackieControl,
        ));
        await service.setRouteBindings((
          generic: GenericMidiRoute.wired,
          surface: McuSurfaceRoute.disabled,
        ));
        addTearDown(service.dispose);
        final received = service.midiEventsStream.first;
        await Future<void>.delayed(Duration.zero);

        native.success(Int64List.fromList([-2, 42, 2, 0x40E00000, 0, 1]));
        const timestamp = 12345678901;
        native.success(
          Int64List.fromList([
            -2,
            42,
            3,
            0x40E00000,
            0,
            timestamp,
            0x40E00000,
            0xFFFFFFFF,
            timestamp + 1,
            0x40B04A00,
            0x80000001,
            timestamp + 2,
          ]),
        );

        final batch = await received;
        expect(batch.map((event) => event.umpWord1), [
          0,
          0xFFFFFFFF,
          0x80000001,
        ]);
        expect(batch.first.timestampNs, timestamp);
        expect(batch.first.sourceId, 'android:42');
        expect(batch[1].pitchBend32, 0xFFFFFFFF);
        expect(batch[2].ccValue32, 0x80000001);
        expect(service.currentState['ccs'], {'0:74': 64});
      },
    );

    test(
      'Stream correctly handles interleaved primitive arrays and legacy Maps without crashing',
      () async {
        final container = ProviderContainer();
        addTearDown(container.dispose);

        // Create a mocked stream controller to inject payloads into the REAL MidiService
        final streamController = StreamController<dynamic>();

        final systemStreamController = StreamController<dynamic>();

        // Hook up the flutter test binary messenger to mock the EventChannel
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockStreamHandler(
              const EventChannel(
                'com.petersdigital.openmidicontrol/midi_events',
              ),
              MockStreamHandler.inline(
                onListen:
                    (Object? arguments, MockStreamHandlerEventSink events) {
                      streamController.stream.listen((event) {
                        events.success(event);
                      });
                    },
              ),
            );

        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockStreamHandler(
              const EventChannel(
                'com.petersdigital.openmidicontrol/system_events',
              ),
              MockStreamHandler.inline(
                onListen:
                    (Object? arguments, MockStreamHandlerEventSink events) {
                      systemStreamController.stream.listen((event) {
                        events.success(event);
                      });
                    },
              ),
            );

        final midiService = container.read(midiServiceProvider);

        // Track outputs
        final receivedMidi = [];
        final receivedSystem = <Map<dynamic, dynamic>>[];

        midiService.midiEventsStream.listen(receivedMidi.add);
        midiService.systemEventsStream.listen(receivedSystem.add);

        // Allow stream to initialize
        await Future.delayed(Duration.zero);

        // 1. Send High-Speed Batch 1
        streamController.add(
          Int64List.fromList([
            4, // used data longs
            0x21BF0A7F, 1000, // CC 10 = 127
            0x21BF0B40, 1010, // CC 11 = 64
          ]),
        );

        // 2. Send System Map (USB Disconnect)
        systemStreamController.add({
          'type': 'usb_state',
          'state': 'DISCONNECTED',
        });

        // 3. Send High-Speed Batch 2
        streamController.add(
          Int64List.fromList([
            2, // used data longs
            0x21BF0A00, 1020, // CC 10 = 0
          ]),
        );

        // Wait for all microtasks and streams to process
        await Future.delayed(const Duration(milliseconds: 100));

        expect(receivedMidi.length, 2);
        expect(receivedSystem.length, 1);

        // Verify batch 1 output (MidiEvent instances)
        expect(receivedMidi[0][0].data1, 10);
        expect(receivedMidi[0][0].data2, 127);
        expect(receivedMidi[0][1].data1, 11);
        expect(receivedMidi[0][1].data2, 64);

        // Verify System
        expect(receivedSystem[0]['state'], 'DISCONNECTED');

        // Verify batch 2
        expect(receivedMidi[1][0].data1, 10);
        expect(receivedMidi[1][0].data2, 0);

        streamController.close();
        systemStreamController.close();
      },
    );

    test(
      'midiEventsStream shares parsed batch object across listeners',
      () async {
        final container = ProviderContainer();
        addTearDown(container.dispose);

        final streamController = StreamController<dynamic>();
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockStreamHandler(
              const EventChannel(
                'com.petersdigital.openmidicontrol/midi_events',
              ),
              MockStreamHandler.inline(
                onListen:
                    (Object? arguments, MockStreamHandlerEventSink events) {
                      streamController.stream.listen((event) {
                        events.success(event);
                      });
                    },
              ),
            );

        final midiService = container.read(midiServiceProvider);
        final receivedA = <List<dynamic>>[];
        final receivedB = <List<dynamic>>[];

        midiService.midiEventsStream.listen(receivedA.add);
        midiService.midiEventsStream.listen(receivedB.add);

        await Future.delayed(Duration.zero);

        streamController.add(Int64List.fromList([2, 0x21BF0A7F, 1000]));

        await Future.delayed(const Duration(milliseconds: 100));

        expect(receivedA, hasLength(1));
        expect(receivedB, hasLength(1));
        expect(
          identical(receivedA[0], receivedB[0]),
          isTrue,
          reason: 'Parsed batch should be shared by broadcast stream',
        );
        expect(receivedA[0][0].data1, 10);
        expect(receivedB[0][0].data2, 127);

        streamController.close();
      },
    );

    test(
      'midiEventsStream list length comes from used long count and defers event materialization',
      () async {
        final container = ProviderContainer();
        addTearDown(container.dispose);

        final streamController = StreamController<dynamic>();
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockStreamHandler(
              const EventChannel(
                'com.petersdigital.openmidicontrol/midi_events',
              ),
              MockStreamHandler.inline(
                onListen:
                    (Object? arguments, MockStreamHandlerEventSink events) {
                      streamController.stream.listen((event) {
                        events.success(event);
                      });
                    },
              ),
            );

        final midiService = container.read(midiServiceProvider);
        final receivedMidi = <List<MidiEvent>>[];
        midiService.midiEventsStream.listen(receivedMidi.add);

        await Future.delayed(Duration.zero);

        streamController.add(
          Int64List.fromList([
            4, // used data longs
            0x21BF0A7F, 1000, // CC 10 = 127
            0x21BF0B40, 1010, // CC 11 = 64
          ]),
        );

        await Future.delayed(const Duration(milliseconds: 100));

        expect(receivedMidi, hasLength(1));
        final batch = receivedMidi.first;
        expect(batch, hasLength(2));
        expect(
          identical(batch[0], batch[0]),
          isTrue,
          reason:
              'Lazy ingest wrapper should cache materialized events per index',
        );
        expect(batch[0].data1, 10);
        expect(batch[0].data2, 127);
        expect(batch[1].data1, 11);
        expect(batch[1].data2, 64);

        streamController.close();
      },
    );

    test(
      'High-Frequency Sweep (State Stress Test) processes 10,000 updates correctly',
      () async {
        final container = ProviderContainer();
        addTearDown(container.dispose);

        // Hook up the flutter test binary messenger to mock the EventChannel
        final streamController = StreamController<dynamic>();
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockStreamHandler(
              const EventChannel(
                'com.petersdigital.openmidicontrol/midi_events',
              ),
              MockStreamHandler.inline(
                onListen:
                    (Object? arguments, MockStreamHandlerEventSink events) {
                      streamController.stream.listen((event) {
                        events.success(event);
                      });
                    },
              ),
            );

        // Force instantiation of providers that hook into the midi events stream
        container.read(connectedMidiDeviceProvider);
        container.read(controlStateProvider); // Initialize CcNotifier listener

        // Create a large batch payload with 10000 events mimicking rapid ping-ponging CC values
        final largeBatch = Int64List(30003);
        largeBatch[0] = -2;
        largeBatch[1] = 5;
        largeBatch[2] = 10000;
        for (int i = 0; i < 10000; i++) {
          final value = i % 128;
          final offset = 3 + i * 3;
          largeBatch[offset] = 0x40B00700;
          largeBatch[offset + 1] = (value << 25) | 1;
          largeBatch[offset + 2] = i * 1000;
        }

        // Send the batch
        streamController.add(largeBatch);

        // Poll until the state is updated or timeout (since Isolate spawn can take variable time)
        int attempts = 0;
        while (container.read(controlStateProvider).ccValues["0:7"] == null &&
            attempts < 50) {
          await Future.delayed(const Duration(milliseconds: 50));
          attempts++;
        }

        // Assert the ControlState processed the batch updates correctly and reflects the final value
        final finalState = container.read(controlStateProvider);
        expect(
          finalState.ccValues["0:7"],
          9999 % 128,
        ); // The last processed value

        streamController.close();
      },
    );

    test('USB AVAILABLE auto-connects peripheral fingerprint target', () async {
      final container = ProviderContainer();
      addTearDown(container.dispose);

      final systemStreamController = StreamController<dynamic>();

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockStreamHandler(
            const EventChannel(
              'com.petersdigital.openmidicontrol/system_events',
            ),
            MockStreamHandler.inline(
              onListen: (Object? arguments, MockStreamHandlerEventSink events) {
                systemStreamController.stream.listen((event) {
                  events.success(event);
                });
              },
            ),
          );

      final methodCalls = <MethodCall>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            const MethodChannel('com.petersdigital.openmidicontrol/midi'),
            (call) async {
              methodCalls.add(call);

              if (call.method == 'getMidiDevices') {
                return [
                  {
                    'id': 'periph-1',
                    'name': 'Android USB Peripheral Port',
                    'manufacturer': 'Android',
                    'inputPorts': [
                      {'number': 0, 'name': 'In 0'},
                    ],
                    'outputPorts': [
                      {'number': 1, 'name': 'Out 1'},
                    ],
                  },
                ];
              }

              if (call.method == 'connectToDevice') {
                return true;
              }

              return null;
            },
          );

      // Initialize notifier listeners.
      container.read(connectedMidiDeviceProvider);

      // Trigger phase-2 path.
      systemStreamController.add({'type': 'usb_state', 'state': 'AVAILABLE'});
      await Future.delayed(const Duration(milliseconds: 700));

      final didScan = methodCalls.any((c) => c.method == 'getMidiDevices');
      final connectCall = methodCalls
          .where((c) => c.method == 'connectToDevice')
          .toList();

      expect(didScan, isTrue);
      expect(connectCall.length, 1);
      expect(connectCall.first.arguments['id'], 'periph-1');
      expect(connectCall.first.arguments['inputPort'], 0);
      expect(connectCall.first.arguments['outputPort'], 1);

      final connectionState = container.read(connectedMidiDeviceProvider);
      expect(connectionState.connectedDevice?.id, 'periph-1');

      systemStreamController.close();
    });

    test(
      'does not duplicate reconnect attempts during repeated USB AVAILABLE events',
      () async {
        final container = ProviderContainer();
        addTearDown(container.dispose);

        final systemStreamController = StreamController<dynamic>();
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockStreamHandler(
              const EventChannel(
                'com.petersdigital.openmidicontrol/system_events',
              ),
              MockStreamHandler.inline(
                onListen:
                    (Object? arguments, MockStreamHandlerEventSink events) {
                      systemStreamController.stream.listen((event) {
                        events.success(event);
                      });
                    },
              ),
            );

        final methodCalls = <MethodCall>[];
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
              const MethodChannel('com.petersdigital.openmidicontrol/midi'),
              (call) async {
                methodCalls.add(call);
                if (call.method == 'connectToDevice') {
                  return true;
                }
                if (call.method == 'getMidiDevices') {
                  return [
                    {
                      'id': 'periph-1',
                      'name': 'Android USB Peripheral Port',
                      'manufacturer': 'Android',
                      'inputPorts': [
                        {'number': 0, 'name': 'In 0'},
                      ],
                      'outputPorts': [
                        {'number': 1, 'name': 'Out 1'},
                      ],
                    },
                  ];
                }
                return null;
              },
            );

        container.read(connectedMidiDeviceProvider);

        final device = MidiDevice(
          id: 'periph-1',
          name: 'Android USB Peripheral Port',
          manufacturer: 'Android',
          inputPorts: [MidiPort(number: 0, name: 'In 0')],
          outputPorts: [MidiPort(number: 1, name: 'Out 1')],
        );

        await container
            .read(connectedMidiDeviceProvider.notifier)
            .connect(device, inputPort: 0, outputPort: 1);

        systemStreamController.add({
          'type': 'usb_state',
          'state': 'DISCONNECTED',
        });
        await Future<void>.delayed(const Duration(milliseconds: 50));

        methodCalls.clear();

        systemStreamController.add({'type': 'usb_state', 'state': 'AVAILABLE'});
        systemStreamController.add({'type': 'usb_state', 'state': 'AVAILABLE'});
        systemStreamController.add({'type': 'usb_state', 'state': 'AVAILABLE'});

        await Future<void>.delayed(const Duration(milliseconds: 900));

        final connectCalls = methodCalls.where(
          (c) => c.method == 'connectToDevice',
        );
        expect(connectCalls.length, 1);
        expect(connectCalls.first.arguments['id'], 'periph-1');

        systemStreamController.close();
      },
    );

    test(
      'coalesces rapid device refresh events into a single midi device scan',
      () async {
        final container = ProviderContainer();
        addTearDown(container.dispose);

        final systemStreamController = StreamController<dynamic>();
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockStreamHandler(
              const EventChannel(
                'com.petersdigital.openmidicontrol/system_events',
              ),
              MockStreamHandler.inline(
                onListen:
                    (Object? arguments, MockStreamHandlerEventSink events) {
                      systemStreamController.stream.listen((event) {
                        events.success(event);
                      });
                    },
              ),
            );

        final methodCalls = <MethodCall>[];
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
              const MethodChannel('com.petersdigital.openmidicontrol/midi'),
              (call) async {
                if (call.method == 'getMidiDevices') {
                  methodCalls.add(call);
                  return <dynamic>[];
                }
                return null;
              },
            );

        container.read(connectedMidiDeviceProvider);
        container.listen<AsyncValue<List<MidiDevice>>>(
          midiDevicesProvider,
          (previous, next) {},
          fireImmediately: false,
        );

        methodCalls.clear();

        systemStreamController.add({'type': 'added', 'id': 'dev-1'});
        systemStreamController.add({'type': 'added', 'id': 'dev-2'});
        systemStreamController.add({'type': 'removed', 'id': 'dev-3'});

        await Future<void>.delayed(const Duration(milliseconds: 500));

        expect(
          methodCalls.where((c) => c.method == 'getMidiDevices').length,
          1,
        );

        systemStreamController.close();
      },
    );

    test('DISCONNECT event triggers connectionLost state', () async {
      final container = ProviderContainer();
      addTearDown(container.dispose);

      final systemStreamController = StreamController<dynamic>();

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockStreamHandler(
            const EventChannel(
              'com.petersdigital.openmidicontrol/system_events',
            ),
            MockStreamHandler.inline(
              onListen: (Object? arguments, MockStreamHandlerEventSink events) {
                systemStreamController.stream.listen((event) {
                  events.success(event);
                });
              },
            ),
          );

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            const MethodChannel('com.petersdigital.openmidicontrol/midi'),
            (call) async {
              if (call.method == 'connectToDevice') return true;
              return null;
            },
          );

      // Initialize notifier listeners.
      container.read(connectedMidiDeviceProvider);

      // Set an initial connected device
      final device = MidiDevice(
        id: 'dev-1',
        name: 'Test Device',
        manufacturer: 'Test',
        inputPorts: [MidiPort(number: 0, name: 'In')],
        outputPorts: [MidiPort(number: 0, name: 'Out')],
      );
      await container
          .read(connectedMidiDeviceProvider.notifier)
          .connect(device, inputPort: 0, outputPort: 0);

      expect(
        container.read(connectedMidiDeviceProvider).connectedDevice,
        isNotNull,
      );
      expect(
        container.read(connectedMidiDeviceProvider).isConnectionLost,
        isFalse,
      );

      // Trigger DISCONNECT event
      systemStreamController.add({'type': 'DISCONNECT', 'portId': 'dev-1'});
      await Future.delayed(const Duration(milliseconds: 100));

      final state = container.read(connectedMidiDeviceProvider);
      expect(state.isConnectionLost, isTrue);
      // Device and ports are preserved for auto-reconnect
      expect(state.connectedDevice?.id, 'dev-1');

      systemStreamController.close();
    });

    test(
      'MidiService disposal disposes router sink nodes and provider container teardown works cleanly',
      () {
        final container = ProviderContainer();
        final service = container.read(midiServiceProvider);
        expect(service, isNotNull);
        expect(() => container.dispose(), returnsNormally);
      },
    );
  });
}
