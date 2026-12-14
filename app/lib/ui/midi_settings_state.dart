// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial
import 'dart:ui' show AppLifecycleState;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/lifecycle/app_lifecycle_manager.dart';
import '../core/models/midi_route_bindings.dart';
import '../core/protocol/mcu/mcu_codec.dart';
import '../core/protocol/mcu/mcu_lcd_state.dart';
import '../core/protocol/mcu/mcu_meter_state.dart';
import '../core/protocol/mcu/mcu_timecode_state.dart';
import '../core/protocol/mixer/mixer_state.dart';
import 'midi_service.dart';

export '../core/models/midi_route_bindings.dart';

final midiRouteStatusProvider = StreamProvider.autoDispose<MidiRouteStatus?>(
  (ref) => ref.watch(midiServiceProvider).watchMidiRoute(),
);

final effectiveSurfaceProtocolProvider = Provider.autoDispose<SurfaceProtocol?>(
  (ref) {
    final bindings = ref.watch(midiRouteBindingsProvider).value;
    final protocols =
        ref.watch(surfaceProtocolBindingsProvider).value ??
        defaultSurfaceProtocolBindings;
    if (bindings == null) return null;
    return resolveSurfaceProtocol(bindings, protocols);
  },
);

final effectiveSurfaceLabelProvider = Provider.autoDispose<String>((ref) {
  final surface = ref.watch(midiRouteBindingsProvider).value?.surface;
  final protocol = ref.watch(effectiveSurfaceProtocolProvider);
  return switch (surface) {
    McuSurfaceRoute.wired || McuSurfaceRoute.network =>
      protocol == SurfaceProtocol.openHostProtocol ? 'OMC-HP' : 'MCU',
    McuSurfaceRoute.wiredAuto
        when ref.watch(mcuRouteActiveProvider).value == true =>
      'MCU',
    _ => 'Generic',
  };
});

final surfaceProtocolBindingsProvider =
    AsyncNotifierProvider<
      SurfaceProtocolBindingsNotifier,
      SurfaceProtocolBindings
    >(SurfaceProtocolBindingsNotifier.new);

class SurfaceProtocolBindingsNotifier
    extends AsyncNotifier<SurfaceProtocolBindings> {
  static const storageKey = 'surface_protocol_bindings_v1';
  Future<void> _writes = Future<void>.value();

  @override
  Future<SurfaceProtocolBindings> build() async {
    final service = ref.read(midiServiceProvider);
    var protocols = defaultSurfaceProtocolBindings;
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.get(storageKey);
      if (saved case [final String wired, final String network]) {
        protocols = (
          wired: SurfaceProtocol.values.firstWhere(
            (p) => p.name == wired,
            orElse: () => SurfaceProtocol.mackieControl,
          ),
          network: SurfaceProtocol.values.firstWhere(
            (p) => p.name == network,
            orElse: () => SurfaceProtocol.mackieControl,
          ),
        );
      }
    } on Exception {
      // Preserve existing Mackie Control default if preferences cannot be read.
    }
    if (ref.mounted) await service.setSurfaceProtocolBindings(protocols);
    return protocols;
  }

  Future<void> setWired(SurfaceProtocol protocol) =>
      _change((current) => (wired: protocol, network: current.network));

  Future<void> setNetwork(SurfaceProtocol protocol) =>
      _change((current) => (wired: current.wired, network: protocol));

  Future<void> _change(
    SurfaceProtocolBindings Function(SurfaceProtocolBindings) update,
  ) {
    final write = _writes.then((_) async {
      final previous = await future;
      final next = update(previous);
      if (previous == next || !ref.mounted) return;
      final prefs = await SharedPreferences.getInstance();
      if (!ref.mounted) return;
      if (!await prefs.setStringList(storageKey, [
        next.wired.name,
        next.network.name,
      ])) {
        throw StateError('Failed to save Surface protocol bindings.');
      }
      if (!ref.mounted) return;
      final applying = ref
          .read(midiServiceProvider)
          .setSurfaceProtocolBindings(next);
      state = AsyncData(next);
      await applying;
    });
    _writes = write.catchError((Object _) {});
    return write;
  }
}

final midiRouteBindingsProvider =
    AsyncNotifierProvider<MidiRouteBindingsNotifier, MidiRouteBindings>(
      MidiRouteBindingsNotifier.new,
    );

class MidiRouteBindingsNotifier extends AsyncNotifier<MidiRouteBindings> {
  static const storageKey = 'midi_route_bindings_v1';
  static const legacyStorageKey = 'midi_protocol_mode_v1';
  Future<void> _writes = Future<void>.value();

  @override
  Future<MidiRouteBindings> build() async {
    final service = ref.read(midiServiceProvider);
    var bindings = defaultMidiRouteBindings;
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.get(storageKey);
      if (saved case [final String generic, final String surface]) {
        bindings = (
          generic: GenericMidiRoute.values.firstWhere(
            (route) => route.name == generic,
            orElse: () => GenericMidiRoute.wired,
          ),
          surface: McuSurfaceRoute.values.firstWhere(
            (route) => route.name == surface,
            orElse: () => McuSurfaceRoute.disabled,
          ),
        );
      } else if (saved == null && ref.mounted) {
        final legacy = prefs.get(legacyStorageKey);
        if (legacy != null) {
          bindings = (
            generic: GenericMidiRoute.wired,
            surface: switch (legacy) {
              'mcu' => McuSurfaceRoute.wired,
              'auto' => McuSurfaceRoute.wiredAuto,
              _ => defaultMidiRouteBindings.surface,
            },
          );
          await _save(prefs, bindings);
        }
      }
    } on Exception {
      // Use the in-memory binding even if saving a migrated preference failed.
    }
    if (ref.mounted) await service.setRouteBindings(bindings);
    return bindings;
  }

  Future<void> setGeneric(GenericMidiRoute route) =>
      _change((current) => (generic: route, surface: current.surface));

  Future<void> setSurface(McuSurfaceRoute route) =>
      _change((current) => (generic: current.generic, surface: route));

  Future<void> _change(MidiRouteBindings Function(MidiRouteBindings) update) {
    final write = _writes.then((_) async {
      final previous = await future;
      final next = update(previous);
      if (previous == next || !ref.mounted) return;
      final prefs = await SharedPreferences.getInstance();
      if (!ref.mounted) return;
      await _save(prefs, next);
      if (!ref.mounted) return;
      final applying = ref.read(midiServiceProvider).setRouteBindings(next);
      state = AsyncData(next);
      await applying;
    });
    _writes = write.catchError((Object _) {});
    return write;
  }

  static Future<void> _save(
    SharedPreferences prefs,
    MidiRouteBindings value,
  ) async {
    if (!await prefs.setStringList(storageKey, [
      value.generic.name,
      value.surface.name,
    ])) {
      throw StateError('Failed to save the MIDI route bindings.');
    }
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

final sharedMixerStateProvider = StreamProvider.autoDispose<MixerState>((ref) {
  return ref.watch(midiServiceProvider).sharedMixerChanges;
});

final sharedMixerStripProvider = Provider.autoDispose
    .family<AsyncValue<MixerStripState?>, int>((ref, strip) {
      return ref
          .watch(sharedMixerStateProvider)
          .whenData(
            (mixer) => strip >= 0 && strip < MixerState.totalSlots
                ? mixer.stripAt(strip)
                : null,
          );
    });

final sharedMixerTransportProvider =
    Provider.autoDispose<AsyncValue<MixerTransportState>>((ref) {
      return ref
          .watch(sharedMixerStateProvider)
          .whenData((mixer) => mixer.transport);
    });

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
