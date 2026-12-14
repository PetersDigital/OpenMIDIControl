// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

import '../../models/midi_route_bindings.dart';
import '../omc_host/omc_host_capabilities.dart';
import '../omc_host/omc_host_message.dart';

export '../../models/midi_route_bindings.dart'
    show
        SurfaceProtocol,
        SurfaceProtocolBindings,
        defaultSurfaceProtocolBindings;

/// Unified host session lifecycle independent of underlying protocol.
enum MixerSessionStatus {
  disabled,
  waitingForRoute,
  negotiating,
  waitingForAdapter,
  incompatible,
  synchronizing,
  ready,
  recovering,
}

/// Protocol-neutral availability state for any strip field or parameter.
enum MixerAvailability { unknown, unavailable, disabled, available }

final class HostSessionState {
  const HostSessionState({
    this.status = MixerSessionStatus.disabled,
    this.protocol,
    this.sessionId = 0,
    this.routeGeneration,
    this.adapterName = '',
    this.hostVersion = '',
    this.detail = '',
  });

  final MixerSessionStatus status;
  final SurfaceProtocol? protocol;
  final int sessionId;
  final int? routeGeneration;
  final String adapterName;
  final String hostVersion;
  final String detail;

  HostSessionState copyWith({
    MixerSessionStatus? status,
    SurfaceProtocol? protocol,
    bool clearProtocol = false,
    int? sessionId,
    int? routeGeneration,
    bool clearRouteGeneration = false,
    String? adapterName,
    String? hostVersion,
    String? detail,
  }) => HostSessionState(
    status: status ?? this.status,
    protocol: clearProtocol ? null : (protocol ?? this.protocol),
    sessionId: sessionId ?? this.sessionId,
    routeGeneration: clearRouteGeneration
        ? null
        : (routeGeneration ?? this.routeGeneration),
    adapterName: adapterName ?? this.adapterName,
    hostVersion: hostVersion ?? this.hostVersion,
    detail: detail ?? this.detail,
  );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is HostSessionState &&
          other.status == status &&
          other.protocol == protocol &&
          other.sessionId == sessionId &&
          other.routeGeneration == routeGeneration &&
          other.adapterName == adapterName &&
          other.hostVersion == hostVersion &&
          other.detail == detail);

  @override
  int get hashCode => Object.hash(
    status,
    protocol,
    sessionId,
    routeGeneration,
    adapterName,
    hostVersion,
    detail,
  );
}

/// Immutable continuous or switch parameter state with freshness & availability.
final class MixerParameterState {
  const MixerParameterState({
    this.availability = MixerAvailability.unknown,
    this.value14 = 0,
    this.boolValue = false,
    this.flashing = false,
    this.label = '',
    this.display = '',
    this.units = '',
    this.updatedAtMs = 0,
  });

  static const unknown = MixerParameterState();
  static const unavailable = MixerParameterState(
    availability: MixerAvailability.unavailable,
  );
  static const disabled = MixerParameterState(
    availability: MixerAvailability.disabled,
  );

  final MixerAvailability availability;
  final int value14;
  final bool boolValue;
  final bool flashing;
  final String label;
  final String display;
  final String units;
  final int updatedAtMs;

  double get normalized => value14.clamp(0, 16383) / 16383.0;
  bool get isAvailable => availability == MixerAvailability.available;
  bool get isDisabled => availability == MixerAvailability.disabled;

  MixerParameterState copyWith({
    MixerAvailability? availability,
    int? value14,
    bool? boolValue,
    bool? flashing,
    String? label,
    String? display,
    String? units,
    int? updatedAtMs,
  }) => MixerParameterState(
    availability: availability ?? this.availability,
    value14: value14 ?? this.value14,
    boolValue: boolValue ?? this.boolValue,
    flashing: flashing ?? this.flashing,
    label: label ?? this.label,
    display: display ?? this.display,
    units: units ?? this.units,
    updatedAtMs: updatedAtMs ?? this.updatedAtMs,
  );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is MixerParameterState &&
          other.availability == availability &&
          other.value14 == value14 &&
          other.boolValue == boolValue &&
          other.flashing == flashing &&
          other.label == label &&
          other.display == display &&
          other.units == units &&
          other.updatedAtMs == updatedAtMs);

  @override
  int get hashCode => Object.hash(
    availability,
    value14,
    boolValue,
    flashing,
    label,
    display,
    units,
    updatedAtMs,
  );
}

final class MixerMeterState {
  const MixerMeterState({
    this.availability = MixerAvailability.unknown,
    this.level = 0.0,
    this.levelCode = 0,
    this.aboveRange = false,
    this.overload = false,
    this.updatedAtMs = 0,
  });

  static const unknown = MixerMeterState();

  final MixerAvailability availability;
  final double level;
  final int levelCode;
  final bool aboveRange;
  final bool overload;
  final int updatedAtMs;

  bool get isAvailable => availability == MixerAvailability.available;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is MixerMeterState &&
          other.availability == availability &&
          other.level == level &&
          other.levelCode == levelCode &&
          other.aboveRange == aboveRange &&
          other.overload == overload &&
          other.updatedAtMs == updatedAtMs);

  @override
  int get hashCode => Object.hash(
    availability,
    level,
    levelCode,
    aboveRange,
    overload,
    updatedAtMs,
  );
}

final class MixerStripState {
  const MixerStripState({
    required this.slot,
    this.present = false,
    this.sessionId = 0,
    this.trackId = '',
    this.mixerIndex = -1,
    this.channelType = OmcHostChannelType.unknown,
    this.title = '',
    this.secondaryLabel = '',
    this.colorRgba,
    this.volume = MixerParameterState.unknown,
    this.pan = MixerParameterState.unknown,
    this.panRingMode = 0,
    this.panRingPosition = 0,
    this.panRingIndicator = false,
    this.mute = MixerParameterState.unknown,
    this.solo = MixerParameterState.unknown,
    this.recordEnable = MixerParameterState.unknown,
    this.monitor = MixerParameterState.unknown,
    this.listen = MixerParameterState.unknown,
    this.selected = MixerParameterState.unknown,
    this.automationRead = MixerParameterState.unknown,
    this.automationWrite = MixerParameterState.unknown,
    this.editorOpen = MixerParameterState.unknown,
    this.instrumentOpen = MixerParameterState.unknown,
    this.meter = MixerMeterState.unknown,
    this.updatedAtMs = 0,
  });

  final int slot;
  final bool present;
  final int sessionId;
  final String trackId;
  final int mixerIndex;
  final OmcHostChannelType channelType;
  final String title;
  final String secondaryLabel;
  final int? colorRgba;
  final MixerParameterState volume;
  final MixerParameterState pan;
  final int panRingMode;
  final int panRingPosition;
  final bool panRingIndicator;
  final MixerParameterState mute;
  final MixerParameterState solo;
  final MixerParameterState recordEnable;
  final MixerParameterState monitor;
  final MixerParameterState listen;
  final MixerParameterState selected;
  final MixerParameterState automationRead;
  final MixerParameterState automationWrite;
  final MixerParameterState editorOpen;
  final MixerParameterState instrumentOpen;
  final MixerMeterState meter;
  final int updatedAtMs;

  MixerStripState copyWith({
    bool? present,
    int? sessionId,
    String? trackId,
    int? mixerIndex,
    OmcHostChannelType? channelType,
    String? title,
    String? secondaryLabel,
    int? colorRgba,
    bool clearColor = false,
    MixerParameterState? volume,
    MixerParameterState? pan,
    int? panRingMode,
    int? panRingPosition,
    bool? panRingIndicator,
    MixerParameterState? mute,
    MixerParameterState? solo,
    MixerParameterState? recordEnable,
    MixerParameterState? monitor,
    MixerParameterState? listen,
    MixerParameterState? selected,
    MixerParameterState? automationRead,
    MixerParameterState? automationWrite,
    MixerParameterState? editorOpen,
    MixerParameterState? instrumentOpen,
    MixerMeterState? meter,
    int? updatedAtMs,
  }) => MixerStripState(
    slot: slot,
    present: present ?? this.present,
    sessionId: sessionId ?? this.sessionId,
    trackId: trackId ?? this.trackId,
    mixerIndex: mixerIndex ?? this.mixerIndex,
    channelType: channelType ?? this.channelType,
    title: title ?? this.title,
    secondaryLabel: secondaryLabel ?? this.secondaryLabel,
    colorRgba: clearColor ? null : (colorRgba ?? this.colorRgba),
    volume: volume ?? this.volume,
    pan: pan ?? this.pan,
    panRingMode: panRingMode ?? this.panRingMode,
    panRingPosition: panRingPosition ?? this.panRingPosition,
    panRingIndicator: panRingIndicator ?? this.panRingIndicator,
    mute: mute ?? this.mute,
    solo: solo ?? this.solo,
    recordEnable: recordEnable ?? this.recordEnable,
    monitor: monitor ?? this.monitor,
    listen: listen ?? this.listen,
    selected: selected ?? this.selected,
    automationRead: automationRead ?? this.automationRead,
    automationWrite: automationWrite ?? this.automationWrite,
    editorOpen: editorOpen ?? this.editorOpen,
    instrumentOpen: instrumentOpen ?? this.instrumentOpen,
    meter: meter ?? this.meter,
    updatedAtMs: updatedAtMs ?? this.updatedAtMs,
  );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is MixerStripState &&
          other.slot == slot &&
          other.present == present &&
          other.sessionId == sessionId &&
          other.trackId == trackId &&
          other.mixerIndex == mixerIndex &&
          other.channelType == channelType &&
          other.title == title &&
          other.secondaryLabel == secondaryLabel &&
          other.colorRgba == colorRgba &&
          other.volume == volume &&
          other.pan == pan &&
          other.panRingMode == panRingMode &&
          other.panRingPosition == panRingPosition &&
          other.panRingIndicator == panRingIndicator &&
          other.mute == mute &&
          other.solo == solo &&
          other.recordEnable == recordEnable &&
          other.monitor == monitor &&
          other.listen == listen &&
          other.selected == selected &&
          other.automationRead == automationRead &&
          other.automationWrite == automationWrite &&
          other.editorOpen == editorOpen &&
          other.instrumentOpen == instrumentOpen &&
          other.meter == meter &&
          other.updatedAtMs == updatedAtMs);

  @override
  int get hashCode => Object.hashAll([
    slot,
    present,
    sessionId,
    trackId,
    mixerIndex,
    channelType,
    title,
    secondaryLabel,
    colorRgba,
    volume,
    pan,
    panRingMode,
    panRingPosition,
    panRingIndicator,
    mute,
    solo,
    recordEnable,
    monitor,
    listen,
    selected,
    automationRead,
    automationWrite,
    editorOpen,
    instrumentOpen,
    meter,
    updatedAtMs,
  ]);
}

final class MixerBankState {
  const MixerBankState({
    this.bankOffset = 0,
    this.totalVisibleTracks = 0,
    this.followLocked = false,
    this.selectedSlot = -1,
    this.selectedTrackId = '',
    this.generation = 0,
  });

  final int bankOffset;
  final int totalVisibleTracks;
  final bool followLocked;
  final int selectedSlot;
  final String selectedTrackId;
  final int generation;

  MixerBankState copyWith({
    int? bankOffset,
    int? totalVisibleTracks,
    bool? followLocked,
    int? selectedSlot,
    String? selectedTrackId,
    int? generation,
  }) => MixerBankState(
    bankOffset: bankOffset ?? this.bankOffset,
    totalVisibleTracks: totalVisibleTracks ?? this.totalVisibleTracks,
    followLocked: followLocked ?? this.followLocked,
    selectedSlot: selectedSlot ?? this.selectedSlot,
    selectedTrackId: selectedTrackId ?? this.selectedTrackId,
    generation: generation ?? this.generation,
  );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is MixerBankState &&
          other.bankOffset == bankOffset &&
          other.totalVisibleTracks == totalVisibleTracks &&
          other.followLocked == followLocked &&
          other.selectedSlot == selectedSlot &&
          other.selectedTrackId == selectedTrackId &&
          other.generation == generation);

  @override
  int get hashCode => Object.hash(
    bankOffset,
    totalVisibleTracks,
    followLocked,
    selectedSlot,
    selectedTrackId,
    generation,
  );
}

final class MixerTransportState {
  const MixerTransportState({
    this.playing = MixerParameterState.unknown,
    this.recording = MixerParameterState.unknown,
    this.cycle = MixerParameterState.unknown,
    this.metronome = MixerParameterState.unknown,
    this.bpmX100 = 0,
    this.timeString = '',
    this.timeFormat = '',
  });

  final MixerParameterState playing;
  final MixerParameterState recording;
  final MixerParameterState cycle;
  final MixerParameterState metronome;
  final int bpmX100;
  final String timeString;
  final String timeFormat;

  MixerTransportState copyWith({
    MixerParameterState? playing,
    MixerParameterState? recording,
    MixerParameterState? cycle,
    MixerParameterState? metronome,
    int? bpmX100,
    String? timeString,
    String? timeFormat,
  }) => MixerTransportState(
    playing: playing ?? this.playing,
    recording: recording ?? this.recording,
    cycle: cycle ?? this.cycle,
    metronome: metronome ?? this.metronome,
    bpmX100: bpmX100 ?? this.bpmX100,
    timeString: timeString ?? this.timeString,
    timeFormat: timeFormat ?? this.timeFormat,
  );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is MixerTransportState &&
          other.playing == playing &&
          other.recording == recording &&
          other.cycle == cycle &&
          other.metronome == metronome &&
          other.bpmX100 == bpmX100 &&
          other.timeString == timeString &&
          other.timeFormat == timeFormat);

  @override
  int get hashCode => Object.hash(
    playing,
    recording,
    cycle,
    metronome,
    bpmX100,
    timeString,
    timeFormat,
  );
}

/// Key identifying one parameter within an OMC-HP domain and slot.
typedef MixerParameterKey = ({OmcHostDomain domain, int slot, int paramIndex});

/// Typed projection of a single Channel EQ band (`slot` 0..3).
final class MixerEqBandState {
  const MixerEqBandState({
    required this.band,
    required this.enabled,
    required this.frequency,
    required this.gain,
    required this.q,
    required this.filterType,
  });

  final int band;
  final MixerParameterState enabled;
  final MixerParameterState frequency;
  final MixerParameterState gain;
  final MixerParameterState q;
  final MixerParameterState filterType;

  bool get isAvailable =>
      enabled.isAvailable ||
      frequency.isAvailable ||
      gain.isAvailable ||
      q.isAvailable;
}

/// Typed projection of a single channel Send (`slot` 0..7).
final class MixerSendState {
  const MixerSendState({
    required this.slot,
    required this.level,
    required this.enabled,
    required this.prePost,
    required this.pan,
  });

  final int slot;
  final MixerParameterState level;
  final MixerParameterState enabled;
  final MixerParameterState prePost;
  final MixerParameterState pan;

  bool get isAvailable => level.isAvailable || enabled.isAvailable;
  String get destination =>
      level.label.isNotEmpty ? level.label : 'Send ${slot + 1}';
}

/// Complete protocol-independent mixer snapshot for 8 channel strips + master.
final class MixerState {
  MixerState({
    this.session = const HostSessionState(),
    this.capabilities = const OmcHostCapabilities(mask: 0),
    List<MixerStripState>? strips,
    this.bank = const MixerBankState(),
    this.transport = const MixerTransportState(),
    Map<MixerParameterKey, MixerParameterState> parameters = const {},
    this.revision = 0,
    this.updatedAtMs = 0,
  }) : strips = List<MixerStripState>.unmodifiable(
         strips ??
             List<MixerStripState>.generate(
               totalSlots,
               (i) => MixerStripState(slot: i),
             ),
       ),
       parameters = Map<MixerParameterKey, MixerParameterState>.unmodifiable(
         parameters,
       );

  static const int channelStripCount = 8;
  static const int masterSlot = 8;
  static const int totalSlots = 9;
  static const int quickControlCount = 8;
  static const int eqBandCount = 4;
  static const int eqBypassSlot = 4;
  static const int sendCount = 8;

  final HostSessionState session;
  final OmcHostCapabilities capabilities;
  final List<MixerStripState> strips;
  final MixerBankState bank;
  final MixerTransportState transport;
  final Map<MixerParameterKey, MixerParameterState> parameters;
  final int revision;
  final int updatedAtMs;

  MixerStripState stripAt(int slot) => strips[slot];

  MixerStripState? get selectedStrip {
    final slot = bank.selectedSlot;
    if (slot >= 0 && slot < strips.length && strips[slot].present) {
      return strips[slot];
    }
    if (bank.selectedTrackId.isNotEmpty) {
      for (final s in strips) {
        if (s.present && s.trackId == bank.selectedTrackId) return s;
      }
    }
    for (final s in strips) {
      if (s.present && s.selected.boolValue) return s;
    }
    return null;
  }

  MixerParameterState parameterAt(
    OmcHostDomain domain,
    int slot,
    int paramIndex,
  ) =>
      parameters[(domain: domain, slot: slot, paramIndex: paramIndex)] ??
      MixerParameterState.unavailable;

  /// Reads 8 Quick Controls for selected track (`slot: 0`) or Focused QC (`slot: 1`).
  List<MixerParameterState> quickControls({bool focused = false}) {
    final slot = focused ? 1 : 0;
    return List<MixerParameterState>.generate(
      quickControlCount,
      (i) => parameterAt(OmcHostDomain.quickControl, slot, i),
      growable: false,
    );
  }

  bool get hasFocusedQuickControls {
    for (var i = 0; i < quickControlCount; i++) {
      final p = parameterAt(OmcHostDomain.quickControl, 1, i);
      if (p.availability != MixerAvailability.unavailable &&
          p.availability != MixerAvailability.unknown) {
        return true;
      }
    }
    return false;
  }

  /// Reads 4-band Channel EQ (`slot 0..3`, params enable/freq/gain/q/type) and bypass (`slot 4`).
  ({MixerParameterState bypass, List<MixerEqBandState> bands}) channelEq() {
    return (
      bypass: parameterAt(OmcHostDomain.eq, eqBypassSlot, 0),
      bands: List<MixerEqBandState>.generate(
        eqBandCount,
        (b) => MixerEqBandState(
          band: b,
          enabled: parameterAt(OmcHostDomain.eq, b, 0),
          frequency: parameterAt(OmcHostDomain.eq, b, 1),
          gain: parameterAt(OmcHostDomain.eq, b, 2),
          q: parameterAt(OmcHostDomain.eq, b, 3),
          filterType: parameterAt(OmcHostDomain.eq, b, 4),
        ),
        growable: false,
      ),
    );
  }

  /// Reads up to 8 channel sends (`slot 0..7`, params level/enable/prePost/pan).
  List<MixerSendState> sends() => List<MixerSendState>.generate(
    sendCount,
    (s) => MixerSendState(
      slot: s,
      level: parameterAt(OmcHostDomain.send, s, 0),
      enabled: parameterAt(OmcHostDomain.send, s, 1),
      prePost: parameterAt(OmcHostDomain.send, s, 2),
      pan: parameterAt(OmcHostDomain.send, s, 3),
    ),
    growable: false,
  );

  MixerState copyWith({
    HostSessionState? session,
    OmcHostCapabilities? capabilities,
    List<MixerStripState>? strips,
    MixerBankState? bank,
    MixerTransportState? transport,
    Map<MixerParameterKey, MixerParameterState>? parameters,
    int? revision,
    int? updatedAtMs,
  }) => MixerState(
    session: session ?? this.session,
    capabilities: capabilities ?? this.capabilities,
    strips: strips ?? this.strips,
    bank: bank ?? this.bank,
    transport: transport ?? this.transport,
    parameters: parameters ?? this.parameters,
    revision: revision ?? this.revision,
    updatedAtMs: updatedAtMs ?? this.updatedAtMs,
  );

  MixerState replaceStrip(int slot, MixerStripState updated) {
    if (slot < 0 || slot >= strips.length) return this;
    final next = List<MixerStripState>.of(strips);
    next[slot] = updated;
    return copyWith(strips: next);
  }

  MixerState replaceParameter(
    OmcHostDomain domain,
    int slot,
    int paramIndex,
    MixerParameterState updated,
  ) {
    final next = Map<MixerParameterKey, MixerParameterState>.of(parameters);
    next[(domain: domain, slot: slot, paramIndex: paramIndex)] = updated;
    return copyWith(parameters: next);
  }
}
