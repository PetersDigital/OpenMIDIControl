// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial
import 'dart:ui' show AppLifecycleState;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/lifecycle/app_lifecycle_manager.dart';
import '../core/protocol/mcu/mcu_codec.dart';
import '../core/protocol/mcu/mcu_lcd_state.dart';
import '../core/protocol/mcu/mcu_meter_state.dart';
import '../core/protocol/mcu/mcu_timecode_state.dart';
import 'midi_service.dart';

enum MidiProtocolMode { generic, mcu, auto }

final midiRouteStatusProvider = StreamProvider.autoDispose<MidiRouteStatus?>(
  (ref) => ref.watch(midiServiceProvider).watchMidiRoute(),
);

final effectiveSurfaceLabelProvider = Provider.autoDispose<String>((ref) {
  final mode = ref.watch(midiProtocolModeProvider).value;
  return switch (mode) {
    MidiProtocolMode.mcu => 'MCU',
    MidiProtocolMode.auto
        when ref.watch(mcuRouteActiveProvider).value == true =>
      'MCU',
    _ => 'Generic',
  };
});

final midiProtocolModeProvider =
    AsyncNotifierProvider<MidiProtocolModeNotifier, MidiProtocolMode>(
      MidiProtocolModeNotifier.new,
    );

class MidiProtocolModeNotifier extends AsyncNotifier<MidiProtocolMode> {
  static const storageKey = 'midi_protocol_mode_v1';
  Future<void> _writes = Future<void>.value();

  @override
  Future<MidiProtocolMode> build() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final mode = switch (prefs.get(storageKey)) {
        'mcu' => MidiProtocolMode.mcu,
        'auto' => MidiProtocolMode.auto,
        _ => MidiProtocolMode.generic,
      };
      if (ref.mounted && mode != MidiProtocolMode.generic) {
        await _applyMode(mode);
      }
      return mode;
    } on Exception {
      // A missing or unreadable preference defaults to Generic MIDI.
    }
    return MidiProtocolMode.generic;
  }

  Future<void> setMode(MidiProtocolMode mode) {
    final write = _writes.then((_) async {
      if (await future == mode || !ref.mounted) return;
      final prefs = await SharedPreferences.getInstance();
      if (!ref.mounted) return;
      if (!await prefs.setString(storageKey, mode.name)) {
        throw StateError('Failed to save the MIDI protocol mode.');
      }
      if (!ref.mounted) return;
      final applyMode = _applyMode(mode);
      state = AsyncData(mode);
      await applyMode;
    });
    _writes = write.catchError((Object _) {});
    return write;
  }

  Future<void> _applyMode(MidiProtocolMode mode) async {
    final service = ref.read(midiServiceProvider);
    if (mode == MidiProtocolMode.auto) {
      await service.setMcuMode(false);
      await service.setAutoMode(true);
      return;
    }
    await service.setAutoMode(false);
    await service.setMcuMode(mode == MidiProtocolMode.mcu);
  }
}

final mcuRouteActiveProvider = StreamProvider.autoDispose<bool>((ref) {
  return ref.watch(midiServiceProvider).mcuRouteChanges;
});

final mcuSessionStatusProvider = StreamProvider.autoDispose<McuSessionStatus>((
  ref,
) {
  return ref.watch(midiServiceProvider).mcuSessionStatusChanges;
});

final mcuLampProvider = StreamProvider.autoDispose.family<McuLampState?, int>((
  ref,
  note,
) {
  final service = ref.watch(midiServiceProvider);
  return _mcuValueStream(
    service,
    initial: () => service.mcuLampState(note),
    readFeedback: (event) => switch (event) {
      McuLampFeedback(note: final address, :final state) when address == note =>
        state,
      _ => null,
    },
  );
});

final _mcuLampBlinkProvider = StreamProvider.autoDispose<bool>((ref) {
  if (ref.watch(appLifecycleStateProvider) != AppLifecycleState.resumed) {
    return Stream.value(false);
  }
  return Stream.periodic(
    const Duration(milliseconds: 500),
    (tick) => tick.isOdd,
  );
});

final mcuLampLitProvider = Provider.autoDispose.family<bool, int>((ref, note) {
  return switch (ref.watch(mcuLampProvider(note)).value) {
    McuLampState.on => true,
    McuLampState.flashing => ref.watch(_mcuLampBlinkProvider).value ?? true,
    _ => false,
  };
});

final mcuFaderProvider = StreamProvider.autoDispose.family<int?, int>((
  ref,
  strip,
) {
  final service = ref.watch(midiServiceProvider);
  return _mcuValueStream(
    service,
    initial: () => service.mcuFaderValue(strip),
    readFeedback: (event) => switch (event) {
      McuFaderFeedback(strip: final track, :final value) when track == strip =>
        value,
      _ => null,
    },
  );
});

final mcuVPotRingProvider = StreamProvider.autoDispose
    .family<McuVPotRingFeedback?, int>((ref, strip) {
      final service = ref.watch(midiServiceProvider);
      return _mcuValueStream(
        service,
        initial: () => service.mcuVPotRing(strip),
        readFeedback: (event) => switch (event) {
          McuVPotRingFeedback(strip: final track) when track == strip => event,
          _ => null,
        },
      );
    });

final mcuLcdStripProvider = StreamProvider.autoDispose
    .family<McuLcdStrip?, int>((ref, strip) {
      final service = ref.watch(midiServiceProvider);
      return _mcuValueStream(
        service,
        initial: () => service.mcuLcdStrip(strip),
        readFeedback: (event) => switch (event) {
          McuLcdFeedback(strip: final track, :final lcd) when track == strip =>
            lcd,
          _ => null,
        },
      );
    });

final mcuMeterProvider = StreamProvider.autoDispose.family<McuMeterState?, int>(
  (ref, strip) {
    final service = ref.watch(midiServiceProvider);
    return _mcuValueStream(
      service,
      initial: () => service.mcuMeterState(strip),
      readFeedback: (event) => switch (event) {
        McuMeterFeedback(strip: final track, :final state)
            when track == strip =>
          state,
        _ => null,
      },
    );
  },
);

final mcuTimecodeProvider = StreamProvider.autoDispose<McuTimecodeState?>((
  ref,
) {
  final service = ref.watch(midiServiceProvider);
  return _mcuValueStream(
    service,
    initial: () => service.mcuTimecode,
    readFeedback: (event) => switch (event) {
      McuTimecodeFeedback(:final state) => state,
      _ => null,
    },
  );
});

Stream<T?> _mcuValueStream<T>(
  MidiService service, {
  required T? Function() initial,
  required T? Function(McuFeedback) readFeedback,
}) {
  return Stream.multi((listener) {
    final subscription = service.mcuFeedback.listen((event) {
      if (readFeedback(event) case final value?) listener.addSync(value);
    }, onDone: listener.closeSync);
    final routes = service.mcuRouteChanges.listen((active) {
      if (!active) listener.addSync(null);
    });
    listener.onCancel = () async {
      await subscription.cancel();
      await routes.cancel();
    };
    listener.addSync(initial());
  });
}

// ---------------------------------------------------------------------------
// State: USB Peripheral/Host Mode
// ---------------------------------------------------------------------------
enum UsbMode { peripheral, host }

class UsbModeNotifier extends Notifier<UsbMode> {
  @override
  UsbMode build() => UsbMode.peripheral;

  void updateMode(UsbMode mode) {
    state = mode;
    // Tell native layer to update peripheral service state
    ref.read(midiServiceProvider).setUsbMode(mode.name);
  }
}

final usbModeProvider = NotifierProvider<UsbModeNotifier, UsbMode>(
  UsbModeNotifier.new,
);

// ---------------------------------------------------------------------------
// State: Manual Port Selection (Hide/Show PeterDigital ports)
// ---------------------------------------------------------------------------
class ManualPortSelectionNotifier extends Notifier<bool> {
  @override
  bool build() => false;

  void toggle() => state = !state;
}

final manualPortSelectionProvider =
    NotifierProvider<ManualPortSelectionNotifier, bool>(
      ManualPortSelectionNotifier.new,
    );

// ---------------------------------------------------------------------------
// State: Safety Hold Duration (seconds)
// ---------------------------------------------------------------------------
class SafetyHoldDurationNotifier extends Notifier<double> {
  @override
  double build() => 1.0;

  void update(double value) => state = value;
}

final safetyHoldDurationProvider =
    NotifierProvider<SafetyHoldDurationNotifier, double>(
      SafetyHoldDurationNotifier.new,
    );

// ---------------------------------------------------------------------------
// State: Config Interaction Mode
// ---------------------------------------------------------------------------
enum ConfigGestureMode {
  tapHold, // Tap then Hold
  doubleTapHold, // Tap, Tap then Hold
}

class ConfigGestureModeNotifier extends Notifier<ConfigGestureMode> {
  @override
  ConfigGestureMode build() => ConfigGestureMode.doubleTapHold;

  void update(ConfigGestureMode mode) => state = mode;
}

final configGestureModeProvider =
    NotifierProvider<ConfigGestureModeNotifier, ConfigGestureMode>(
      ConfigGestureModeNotifier.new,
    );
