// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

import 'dart:async';

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/scheduler.dart' show SchedulerBinding, SchedulerPhase;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/models/action_payload.dart';
import '../../core/protocol/mcu/mcu_codec.dart';
import '../../core/protocol/mcu/mcu_meter_state.dart';
import '../../core/protocol/mixer/mixer_state.dart';
import '../../core/protocol/omc_host/omc_host_message.dart';
import '../../core/protocol/mixer/surface_action_dispatcher.dart';
import '../../core/utils/control_value_formatter.dart';
import '../midi_action_dispatcher.dart';
import '../midi_service.dart';
import '../midi_settings_state.dart'
    show
        effectiveSurfaceProtocolProvider,
        mcuFaderProvider,
        mcuLampLitProvider,
        mcuLcdStripProvider,
        mcuMeterProvider,
        mcuRouteActiveProvider,
        sharedMixerStateProvider,
        sharedMixerStripProvider;
import '../performance_ticker_mixin.dart';
import 'endless_encoder.dart';
import 'host_value_glide.dart';
import 'mcu_meter_bar.dart';
import 'omc_extended_pages.dart';

class _McuColors {
  static const controlBlue = Color(0xFF90CAF9);
  static const recordRed = Color(0xFFFF5252);
  static const recordTileBg = Color(0xFF3D1C1F);
  static const monitorBlue = Color(0xFF64B5F6);
  static const monitorTileBg = Color(0xFF1A2F3F);
  static const muteYellow = Color(0xFFE6C245);
  static const muteTileBg = Color(0xFF3A3418);
  static const soloCoral = Color(0xFFFF6B4A);
  static const soloTileBg = Color(0xFF3D2018);
  static const neutralFg = Color(0xFFDCE1E8);
  static const secondaryFg = Color(0xFF8B929E);
  static const selectedHeaderBg = Color(0xFF1E2C3E);
  static const headerBg = Color(0xFF14171D);
  static const tileOffBg = Color(0xFF181C23);
  static const panBg = Color(0xFF0D0F14);
  static const dbBg = Color(0xFF0B0D12);
  static const wellBg = Color(0xFF0A0C10);
  static const bankBarBg = Color(0xFF0C0E13);
}

/// Redesigned 4-track + Master (portrait) / 8-track + Master (wide) MCU mixer.
class McuMixerSurface extends ConsumerStatefulWidget {
  const McuMixerSurface({
    super.key,
    required this.pageId,
    required this.isActive,
    required this.isMobile,
  });

  final String pageId;
  final bool isActive;
  final bool isMobile;

  @override
  ConsumerState<McuMixerSurface> createState() => _McuMixerSurfaceState();
}

enum _DawSubPage { mix, quickControls, eq, sends }

enum _McuNavState { idle, manualBankPending, autoFollowCooldown }

enum _PendingBankMode {
  none,
  pageForward,
  pageBackward,
  bankForward,
  bankBackward,
}

class _McuMixerSurfaceState extends ConsumerState<McuMixerSurface> {
  _DawSubPage _subPage = _DawSubPage.mix;
  int _subBank = 0;
  bool _followLocked = false;
  int _touchResetEpoch = 0;
  _McuNavState _navState = _McuNavState.idle;
  _PendingBankMode _pendingBankMode = _PendingBankMode.none;
  List<String> _pendingBeforeLabels = const [];
  StreamSubscription<McuFeedback>? _feedbackSub;
  Timer? _followDebounceTimer;
  Timer? _pendingStepTimer;
  Timer? _lcdSettleTimer;
  Timer? _cooldownTimer;
  Set<String> _pendingOverlapLabels = const {};
  bool _pendingSawHostSync = false;
  String? _followedTrackId;
  (int, String) _followedStrip = (-1, '');
  bool _followPending = false;

  @override
  void initState() {
    super.initState();
    _feedbackSub = ref
        .read(midiServiceProvider)
        .mcuFeedback
        .listen(_handleMcuFeedback);
  }

  @override
  void dispose() {
    _feedbackSub?.cancel();
    _followDebounceTimer?.cancel();
    _pendingStepTimer?.cancel();
    _lcdSettleTimer?.cancel();
    _cooldownTimer?.cancel();
    super.dispose();
  }

  void _enterAutoFollowCooldown() {
    _followDebounceTimer?.cancel();
    _cooldownTimer?.cancel();
    _navState = _McuNavState.autoFollowCooldown;
    _cooldownTimer = Timer(const Duration(milliseconds: 300), () {
      if (!mounted) return;
      if (_navState == _McuNavState.autoFollowCooldown) {
        _navState = _McuNavState.idle;
      }
    });
  }

  bool get _isOmc =>
      ref.read(effectiveSurfaceProtocolProvider) ==
      SurfaceProtocol.openHostProtocol;

  /// Identifies what a strip shows: the host track, or its LCD name on MCU.
  String _stripIdentity(MidiService midi, int strip) => _isOmc
      ? midi.sharedMixerState.stripAt(strip).trackId
      : midi.mcuLcdStrip(strip)?.stripLabel ?? '';

  bool _hasAnyStripChanged(MidiService midi) {
    for (var s = 0; s < 8 && s < _pendingBeforeLabels.length; s++) {
      if (_stripIdentity(midi, s) != _pendingBeforeLabels[s]) return true;
    }
    return false;
  }

  /// Commits a host bank step and follows the host's track selection.
  void _handleHostMixerChange(MixerState next) {
    if (!mounted) return;
    final bank = next.bank;
    final slot = bank.selectedSlot;
    final followedStrip = (
      slot,
      slot < 0 || slot > 7 ? '' : next.stripAt(slot).trackId,
    );
    final selectionChanged =
        bank.selectedTrackId.isNotEmpty &&
        bank.selectedTrackId != _followedTrackId;
    if (selectionChanged) _followPending = true;
    if (selectionChanged ||
        (_followPending && followedStrip != _followedStrip)) {
      _scheduleHostFollow();
    }
    _followedTrackId = bank.selectedTrackId;
    _followedStrip = followedStrip;

    if (_navState != _McuNavState.manualBankPending) return;
    final midi = ref.read(midiServiceProvider);
    if (!midi.omcCoordinator.isReady) {
      _pendingSawHostSync = true;
    } else if (_hasAnyStripChanged(midi)) {
      _commitPendingBank();
    } else if (_pendingSawHostSync) {
      // The host may answer before it has applied the step; an unchanged bank
      // is final only if it stays that way for a moment.
      _pendingSawHostSync = false;
      _lcdSettleTimer?.cancel();
      _lcdSettleTimer = Timer(
        const Duration(milliseconds: 500),
        _commitPendingBank,
      );
    }
  }

  /// Waits for the selection to settle: hosts pass through other tracks first.
  void _scheduleHostFollow() {
    _followDebounceTimer?.cancel();
    _followDebounceTimer = Timer(
      const Duration(milliseconds: 150),
      _followHostSelection,
    );
  }

  void _followHostSelection() {
    if (!mounted || !_followPending || !_isOmc) return;
    final midi = ref.read(midiServiceProvider);
    final bank = midi.sharedMixerState.bank;
    if (_navState != _McuNavState.idle) {
      _scheduleHostFollow();
      return;
    }
    // A held fader finishes first; its release calls back here.
    if (!widget.isActive || midi.hasHeldMcuFader) return;
    final slot = bank.selectedSlot;
    if (slot < 0 || slot > 7) return;
    // While the bank is moving the strips are still the old ones; their update
    // calls back here.
    if (_stripIdentity(midi, slot) != bank.selectedTrackId) return;
    _followPending = false;
    final target = slot < 4 ? 0 : 1;
    if (target != _subBank) setState(() => _subBank = target);
  }

  void _beginPendingBankMove(MidiService midi, _PendingBankMode mode) {
    _followDebounceTimer?.cancel();
    _pendingStepTimer?.cancel();
    _lcdSettleTimer?.cancel();
    _cooldownTimer?.cancel();
    _followPending = false;
    _pendingSawHostSync = false;
    _pendingBeforeLabels = [
      for (var s = 0; s < 8; s++) _stripIdentity(midi, s),
    ];
    final overlap = <String>{};
    switch (mode) {
      case _PendingBankMode.pageForward:
      case _PendingBankMode.bankForward:
        for (var s = 4; s < 8; s++) {
          final label = _pendingBeforeLabels[s];
          if (label.isNotEmpty) overlap.add(label);
        }
      case _PendingBankMode.pageBackward:
        for (var s = 0; s < 4; s++) {
          final label = _pendingBeforeLabels[s];
          if (label.isNotEmpty) overlap.add(label);
        }
      case _PendingBankMode.bankBackward:
      case _PendingBankMode.none:
        break;
    }
    _pendingOverlapLabels = overlap;
    _pendingBankMode = mode;
    _navState = _McuNavState.manualBankPending;
    setState(() => _touchResetEpoch++);
    // A host session reports the new bank itself; this is only its fallback.
    _pendingStepTimer = Timer(
      Duration(milliseconds: _isOmc ? 1500 : 150),
      _commitPendingBank,
    );
  }

  void _commitPendingBank() {
    if (!mounted || _navState != _McuNavState.manualBankPending) return;
    _pendingStepTimer?.cancel();
    _lcdSettleTimer?.cancel();
    final midi = ref.read(midiServiceProvider);
    final mode = _pendingBankMode;
    _pendingBankMode = _PendingBankMode.none;

    final changed = _hasAnyStripChanged(midi);
    var targetSubBank = _subBank;
    if (changed) {
      switch (mode) {
        case _PendingBankMode.pageForward:
        case _PendingBankMode.bankForward:
          var clamped = false;
          for (var s = 0; s < 4; s++) {
            final label = _stripIdentity(midi, s);
            if (label.isNotEmpty && _pendingOverlapLabels.contains(label)) {
              clamped = true;
              break;
            }
          }
          targetSubBank = clamped ? 1 : 0;
        case _PendingBankMode.pageBackward:
          var clamped = false;
          for (var s = 4; s < 8; s++) {
            final label = _stripIdentity(midi, s);
            if (label.isNotEmpty && _pendingOverlapLabels.contains(label)) {
              clamped = true;
              break;
            }
          }
          targetSubBank = clamped ? 0 : 1;
        case _PendingBankMode.bankBackward:
          targetSubBank = 0;
        case _PendingBankMode.none:
          break;
      }
    }
    _pendingOverlapLabels = const {};
    _enterAutoFollowCooldown();
    setState(() {
      _subBank = targetSubBank;
    });
  }

  void _handleMcuFeedback(McuFeedback event) {
    if (!mounted || !widget.isActive) return;

    if (event is McuLcdFeedback) {
      if (_navState == _McuNavState.manualBankPending &&
          _hasAnyStripChanged(ref.read(midiServiceProvider))) {
        _lcdSettleTimer?.cancel();
        _lcdSettleTimer = Timer(
          const Duration(milliseconds: 45),
          _commitPendingBank,
        );
      }
      return;
    }

    if (event case McuLampFeedback(
      :final note,
      state: McuLampState.on,
    ) when note >= 0x18 && note <= 0x1F) {
      if (_navState != _McuNavState.idle ||
          _followLocked ||
          ref.read(midiServiceProvider).hasHeldMcuFader) {
        return;
      }
      final targetSubBank = (note - 0x18) < 4 ? 0 : 1;
      if (targetSubBank == _subBank) return;
      _followDebounceTimer?.cancel();
      _followDebounceTimer = Timer(const Duration(milliseconds: 150), () {
        if (!mounted ||
            !widget.isActive ||
            _navState != _McuNavState.idle ||
            _followLocked ||
            ref.read(midiServiceProvider).hasHeldMcuFader) {
          return;
        }
        if (_subBank != targetSubBank) {
          setState(() => _subBank = targetSubBank);
        }
      });
    }
  }

  void _syncToSelectedStrip() {
    if (_navState != _McuNavState.idle ||
        _followLocked ||
        !mounted ||
        !widget.isActive) {
      return;
    }
    final midi = ref.read(midiServiceProvider);
    if (midi.hasHeldMcuFader) return;
    for (var s = 0; s < 8; s++) {
      if (midi.mcuLampState(0x18 + s) == McuLampState.on) {
        final targetSubBank = s < 4 ? 0 : 1;
        if (targetSubBank != _subBank) {
          if (SchedulerBinding.instance.schedulerPhase ==
              SchedulerPhase.persistentCallbacks) {
            SchedulerBinding.instance.addPostFrameCallback((_) {
              if (mounted &&
                  _navState == _McuNavState.idle &&
                  _subBank != targetSubBank &&
                  !_followLocked &&
                  !ref.read(midiServiceProvider).hasHeldMcuFader) {
                setState(() => _subBank = targetSubBank);
              }
            });
          } else {
            setState(() => _subBank = targetSubBank);
          }
        }
        return;
      }
    }
  }

  void _onFaderTouchChanged(bool touched) {
    if (touched || ref.read(midiServiceProvider).hasHeldMcuFader) return;
    if (_isOmc) {
      if (_followPending) _scheduleHostFollow();
    } else {
      _syncToSelectedStrip();
    }
  }

  void _toggleFollowLock() {
    setState(() => _followLocked = !_followLocked);
    if (!_followLocked) {
      _followDebounceTimer?.cancel();
      _cooldownTimer?.cancel();
      if (_navState == _McuNavState.autoFollowCooldown) {
        _navState = _McuNavState.idle;
      }
      _syncToSelectedStrip();
    }
  }

  void _stepPageForward(MidiService midi) {
    if (_subBank == 0) {
      _pendingStepTimer?.cancel();
      _lcdSettleTimer?.cancel();
      _followPending = false;
      _enterAutoFollowCooldown();
      setState(() {
        _touchResetEpoch++;
        _subBank = 1;
      });
      return;
    }
    _beginPendingBankMove(midi, _PendingBankMode.pageForward);
    midi.navigateMcuBank(TransportAction.bankRight);
  }

  void _stepPageBackward(MidiService midi) {
    if (_subBank == 1) {
      _pendingStepTimer?.cancel();
      _lcdSettleTimer?.cancel();
      _followPending = false;
      _enterAutoFollowCooldown();
      setState(() {
        _touchResetEpoch++;
        _subBank = 0;
      });
      return;
    }
    _beginPendingBankMove(midi, _PendingBankMode.pageBackward);
    midi.navigateMcuBank(TransportAction.bankLeft);
  }

  void _onBankJumpStart(TransportAction action) {
    final mode = action == TransportAction.bankRight
        ? _PendingBankMode.bankForward
        : _PendingBankMode.bankBackward;
    _beginPendingBankMove(ref.read(midiServiceProvider), mode);
  }

  @override
  Widget build(BuildContext context) {
    final mcuRouteActive = ref.watch(mcuRouteActiveProvider).value ?? false;
    final protocol = ref.watch(effectiveSurfaceProtocolProvider);
    final isOmc = protocol == SurfaceProtocol.openHostProtocol;
    final sharedMixer = isOmc
        ? ref.watch(sharedMixerStateProvider).value
        : null;
    final activeSubPage = isOmc ? _subPage : _DawSubPage.mix;

    if (isOmc) {
      ref.listen(sharedMixerStateProvider, (_, next) {
        if (next.value case final mixer?) _handleHostMixerChange(mixer);
      });
    }

    return LayoutBuilder(
      builder: (context, constraints) {
        final isCompact = constraints.maxWidth < 600;
        final start = isCompact ? _subBank * 4 : 0;
        final count = isCompact ? 4 : 8;

        return Column(
          children: [
            _McuBankBar(
              isCompact: isCompact,
              followLocked: _followLocked,
              enabled: widget.isActive && mcuRouteActive,
              isOmc: isOmc,
              subPage: activeSubPage,
              bankLabel:
                  isOmc &&
                      sharedMixer != null &&
                      (sharedMixer.bank.bankOffset > 0 ||
                          sharedMixer.strips.any((s) => s.present))
                  ? '${sharedMixer.bank.bankOffset + 1}–${sharedMixer.bank.bankOffset + 8}'
                  : null,
              onSelectSubPage: (next) {
                if (_subPage == next) return;
                setState(() {
                  _touchResetEpoch++;
                  _subPage = next;
                });
                if (isOmc) {
                  final scope = switch (next) {
                    _DawSubPage.quickControls =>
                      OmcHostSnapshotScope.quickControls,
                    _DawSubPage.eq => OmcHostSnapshotScope.eq,
                    _DawSubPage.sends => OmcHostSnapshotScope.sends,
                    _DawSubPage.mix => 0,
                  };
                  // Asked on every visit: the host also updates this page
                  // first from then on.
                  if (scope != 0) {
                    ref
                        .read(midiServiceProvider)
                        .requestOmcDomainSnapshot(scope);
                  }
                }
              },
              onToggleFollowLock: _toggleFollowLock,
              onPageForward: () =>
                  _stepPageForward(ref.read(midiServiceProvider)),
              onPageBackward: () =>
                  _stepPageBackward(ref.read(midiServiceProvider)),
              onBankJumpStart: _onBankJumpStart,
            ),
            Expanded(
              // A host mixer that is not live shows its last state, dimmed
              // and untouchable, until the next session loads a fresh one.
              child: IgnorePointer(
                key: const ValueKey('mcu_offline'),
                ignoring: isOmc && !mcuRouteActive,
                child: Opacity(
                  opacity: isOmc && !mcuRouteActive ? 0.4 : 1,
                  child: IndexedStack(
                    index: activeSubPage.index,
                    children: [
                      Container(
                        color: _McuColors.panBg,
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            for (
                              var strip = start;
                              strip < start + count;
                              strip++
                            )
                              Expanded(
                                child: _McuTrackStrip(
                                  key: ValueKey('mcu_strip_$strip'),
                                  strip: strip,
                                  isActive:
                                      widget.isActive &&
                                      activeSubPage == _DawSubPage.mix,
                                  freezeDisplay:
                                      _navState ==
                                      _McuNavState.manualBankPending,
                                  touchResetEpoch: _touchResetEpoch,
                                  onTouchChanged: _onFaderTouchChanged,
                                ),
                              ),
                            Expanded(
                              child: _McuMasterStrip(
                                key: const ValueKey('mcu_strip_master'),
                                isActive:
                                    widget.isActive &&
                                    activeSubPage == _DawSubPage.mix,
                                touchResetEpoch: _touchResetEpoch,
                                onTouchChanged: _onFaderTouchChanged,
                              ),
                            ),
                          ],
                        ),
                      ),
                      OmcQuickControlsPage(
                        isActive:
                            widget.isActive &&
                            activeSubPage == _DawSubPage.quickControls,
                      ),
                      OmcChannelEqPage(
                        isActive:
                            widget.isActive && activeSubPage == _DawSubPage.eq,
                      ),
                      OmcSendsPage(
                        isActive:
                            widget.isActive &&
                            activeSubPage == _DawSubPage.sends,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}

class _McuBankBar extends StatelessWidget {
  const _McuBankBar({
    required this.isCompact,
    required this.followLocked,
    required this.enabled,
    this.isOmc = false,
    this.subPage = _DawSubPage.mix,
    this.bankLabel,
    this.onSelectSubPage,
    required this.onToggleFollowLock,
    required this.onPageForward,
    required this.onPageBackward,
    required this.onBankJumpStart,
  });

  final bool isCompact;
  final bool followLocked;
  final bool enabled;
  final bool isOmc;
  final _DawSubPage subPage;
  final String? bankLabel;
  final ValueChanged<_DawSubPage>? onSelectSubPage;
  final VoidCallback onToggleFollowLock;
  final VoidCallback onPageForward;
  final VoidCallback onPageBackward;
  final ValueChanged<TransportAction> onBankJumpStart;

  @override
  Widget build(BuildContext context) {
    Widget subPageTab(_DawSubPage tab, String label) {
      final selected = subPage == tab;
      return GestureDetector(
        onTap: () => onSelectSubPage?.call(tab),
        behavior: HitTestBehavior.opaque,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 8),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: selected
                ? _McuColors.controlBlue.withValues(alpha: 0.16)
                : Colors.transparent,
            border: Border(
              bottom: BorderSide(
                width: 2,
                color: selected ? _McuColors.controlBlue : Colors.transparent,
              ),
            ),
          ),
          child: Text(
            label,
            style: TextStyle(
              fontSize: 10,
              fontWeight: FontWeight.w700,
              letterSpacing: 0.7,
              color: selected ? _McuColors.controlBlue : _McuColors.secondaryFg,
            ),
          ),
        ),
      );
    }

    return Container(
      height: 44,
      decoration: BoxDecoration(
        color: _McuColors.bankBarBg,
        border: Border(
          bottom: BorderSide(color: Colors.white.withValues(alpha: 0.10)),
        ),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (isOmc) ...[
            subPageTab(_DawSubPage.mix, 'MIX'),
            subPageTab(_DawSubPage.quickControls, 'QC'),
            subPageTab(_DawSubPage.eq, 'EQ'),
            subPageTab(_DawSubPage.sends, 'SENDS'),
            if (bankLabel != null && !isCompact)
              Center(
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  child: Text(
                    'CH $bankLabel',
                    style: const TextStyle(
                      fontSize: 10,
                      fontWeight: FontWeight.w600,
                      color: _McuColors.secondaryFg,
                    ),
                  ),
                ),
              ),
          ],
          Expanded(
            child: _BankActionButton(
              primary: '–8',
              secondary: 'BANK',
              action: TransportAction.bankLeft,
              enabled: enabled,
              onPressStart: () => onBankJumpStart(TransportAction.bankLeft),
            ),
          ),
          if (isCompact)
            Expanded(
              child: _PageStepButton(
                primary: '–4',
                secondary: 'PAGE',
                enabled: enabled,
                onTap: onPageBackward,
              ),
            ),
          if (isCompact)
            Expanded(
              child: _PageStepButton(
                primary: '+4',
                secondary: 'PAGE',
                enabled: enabled,
                onTap: onPageForward,
              ),
            ),
          Expanded(
            child: _BankActionButton(
              primary: '+8',
              secondary: 'BANK',
              action: TransportAction.bankRight,
              enabled: enabled,
              onPressStart: () => onBankJumpStart(TransportAction.bankRight),
            ),
          ),
          // Cubase brings a newly selected track into the bank itself, so a
          // host session has nothing to lock.
          if (isCompact && !isOmc)
            SizedBox(
              width: 52,
              child: Semantics(
                container: true,
                label: followLocked
                    ? 'Auto-follow locked'
                    : 'Auto-follow unlocked',
                child: GestureDetector(
                  onTap: onToggleFollowLock,
                  behavior: HitTestBehavior.opaque,
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(
                        followLocked ? Icons.lock : Icons.lock_open,
                        size: 14,
                        color: followLocked
                            ? _McuColors.secondaryFg
                            : _McuColors.controlBlue,
                      ),
                      const SizedBox(height: 2),
                      Text(
                        followLocked ? 'LOCKED' : 'FOLLOW',
                        maxLines: 1,
                        style: TextStyle(
                          fontSize: 8.5,
                          fontWeight: FontWeight.w600,
                          letterSpacing: 0.8,
                          color: followLocked
                              ? _McuColors.secondaryFg
                              : _McuColors.controlBlue,
                          height: 1.0,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _PageStepButton extends StatelessWidget {
  const _PageStepButton({
    required this.primary,
    required this.secondary,
    required this.enabled,
    required this.onTap,
  });

  final String primary;
  final String secondary;
  final bool enabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: enabled ? onTap : null,
      behavior: HitTestBehavior.opaque,
      child: Opacity(
        opacity: enabled ? 1.0 : 0.4,
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Text(
              primary,
              maxLines: 1,
              style: const TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w700,
                fontFeatures: [FontFeature.tabularFigures()],
                color: _McuColors.controlBlue,
                height: 1.1,
              ),
            ),
            const SizedBox(height: 2),
            Text(
              secondary,
              maxLines: 1,
              style: const TextStyle(
                fontSize: 9,
                fontWeight: FontWeight.w600,
                letterSpacing: 1.2,
                color: _McuColors.secondaryFg,
                height: 1.0,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _BankActionButton extends ConsumerStatefulWidget {
  const _BankActionButton({
    required this.primary,
    required this.secondary,
    required this.action,
    required this.enabled,
    this.onPressStart,
  });

  final String primary;
  final String secondary;
  final TransportAction action;
  final bool enabled;
  final VoidCallback? onPressStart;

  @override
  ConsumerState<_BankActionButton> createState() => _BankActionButtonState();
}

class _BankActionButtonState extends ConsumerState<_BankActionButton> {
  int? _activePointer;
  bool _pressed = false;

  @override
  void didUpdateWidget(covariant _BankActionButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.enabled && _pressed) {
      _release();
    }
  }

  @override
  void dispose() {
    if (_pressed) {
      _release();
    }
    super.dispose();
  }

  void _release() {
    _activePointer = null;
    if (!_pressed) return;
    _pressed = false;
    ref.read(midiServiceProvider).endMcuBankNavigation(widget.action);
  }

  @override
  Widget build(BuildContext context) {
    return Listener(
      behavior: HitTestBehavior.opaque,
      onPointerDown: (event) {
        if (!widget.enabled || _activePointer != null) return;
        _activePointer = event.pointer;
        widget.onPressStart?.call();
        _pressed = ref
            .read(midiServiceProvider)
            .beginMcuBankNavigation(widget.action);
        if (!_pressed) _activePointer = null;
      },
      onPointerUp: (event) {
        if (_activePointer != event.pointer) return;
        _release();
      },
      onPointerCancel: (event) {
        if (_activePointer != event.pointer) return;
        _release();
      },
      child: Opacity(
        opacity: widget.enabled ? 1.0 : 0.4,
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Text(
              widget.primary,
              maxLines: 1,
              style: const TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w700,
                fontFeatures: [FontFeature.tabularFigures()],
                color: _McuColors.neutralFg,
                height: 1.1,
              ),
            ),
            const SizedBox(height: 2),
            Text(
              widget.secondary,
              maxLines: 1,
              style: const TextStyle(
                fontSize: 9,
                fontWeight: FontWeight.w600,
                letterSpacing: 1.2,
                color: _McuColors.secondaryFg,
                height: 1.0,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _McuTrackStrip extends ConsumerStatefulWidget {
  const _McuTrackStrip({
    super.key,
    required this.strip,
    required this.isActive,
    this.freezeDisplay = false,
    required this.touchResetEpoch,
    required this.onTouchChanged,
  });

  final int strip;
  final bool isActive;
  final bool freezeDisplay;
  final int touchResetEpoch;
  final ValueChanged<bool> onTouchChanged;

  @override
  ConsumerState<_McuTrackStrip> createState() => _McuTrackStripState();
}

/// The lowest OMC-HP meter level that is clipping. Cubase's meter runs above
/// 0 dBFS: in Cubase 16 tracks clipped from 0.677 of its range and stayed clean
/// at 0.673, while clipping tracks reached 1.0.
const int _omcClipLevel7 = 87;

class _McuTrackStripState extends ConsumerState<_McuTrackStrip> {
  final ValueNotifier<int?> _liveFaderRaw = ValueNotifier<int?>(null);
  final ValueNotifier<bool> _faderTouched = ValueNotifier<bool>(false);
  final ValueNotifier<int> _liveMeterLevel = ValueNotifier<int>(0);
  final ValueNotifier<bool> _peakAlert = ValueNotifier<bool>(false);
  bool _monitorActive = false;
  String? _cachedTrackName;
  bool _cachedSelLit = false;
  bool _cachedRecLit = false;
  bool _cachedMuteLit = false;
  bool _cachedSoloLit = false;
  Timer? _meterIdleTimer;

  @override
  void didUpdateWidget(covariant _McuTrackStrip oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.isActive && !widget.isActive) {
      _meterIdleTimer?.cancel();
      _liveMeterLevel.value = 0;
      _peakAlert.value = false;
    }
  }

  /// Shows the live meter level, and CLIP while the host reports clipping now: a
  /// new clip, or a level at or above 0 dBFS. The clip light on the meter
  /// stays until it is reset; CLIP goes as soon as the level drops or stops.
  void _showLiveMeter(int level, {required bool clipping}) {
    _liveMeterLevel.value = level;
    _peakAlert.value = clipping;
    _meterIdleTimer?.cancel();
    if (level > 0 || clipping) {
      _meterIdleTimer = Timer(const Duration(milliseconds: 350), () {
        if (!mounted) return;
        _liveMeterLevel.value = 0;
        _peakAlert.value = false;
      });
    }
  }

  @override
  void dispose() {
    _meterIdleTimer?.cancel();
    _liveFaderRaw.dispose();
    _faderTouched.dispose();
    _liveMeterLevel.dispose();
    _peakAlert.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final strip = widget.strip;
    final protocol = ref.watch(effectiveSurfaceProtocolProvider);
    final isOmc = protocol == SurfaceProtocol.openHostProtocol;
    final sharedStrip = isOmc
        ? ref.watch(sharedMixerStripProvider(strip)).value
        : null;
    final lcd = !isOmc
        ? (ref.watch(mcuLcdStripProvider(strip)).value ??
              ref.read(midiServiceProvider).mcuLcdStrip(strip))
        : null;
    final trackName = isOmc
        ? (sharedStrip != null && sharedStrip.title.isNotEmpty
              ? sharedStrip.title
              : (sharedStrip != null && !sharedStrip.present
                    ? '—'
                    : 'CH ${strip + 1}'))
        : ((lcd != null && lcd.stripLabel.isNotEmpty)
              ? lcd.stripLabel
              : 'CH ${strip + 1}');
    final trackAccentColor = isOmc && sharedStrip?.colorRgba != null
        ? Color(sharedStrip!.colorRgba!)
        : null;
    final selLit = isOmc
        ? (sharedStrip?.selected.boolValue ?? false)
        : ref.watch(
            mcuLampLitProvider(
              McuCodec.switchNote(
                McuActionPayload.channelButton(strip, McuChannelButton.select),
              ),
            ),
          );
    final recLit = isOmc
        ? (sharedStrip?.recordEnable.boolValue ?? false)
        : ref.watch(
            mcuLampLitProvider(
              McuCodec.switchNote(
                McuActionPayload.channelButton(
                  strip,
                  McuChannelButton.recordArm,
                ),
              ),
            ),
          );
    final muteLit = isOmc
        ? (sharedStrip?.mute.boolValue ?? false)
        : ref.watch(
            mcuLampLitProvider(
              McuCodec.switchNote(
                McuActionPayload.channelButton(strip, McuChannelButton.mute),
              ),
            ),
          );
    final soloLitLive = isOmc
        ? (sharedStrip?.solo.boolValue ?? false)
        : ref.watch(
            mcuLampLitProvider(
              McuCodec.switchNote(
                McuActionPayload.channelButton(strip, McuChannelButton.solo),
              ),
            ),
          );
    final monitorLit = isOmc
        ? (sharedStrip?.monitor.boolValue ?? false)
        : _monitorActive;
    final monitorSupported =
        !isOmc || (sharedStrip?.monitor.isAvailable ?? false);
    final omcRead = sharedStrip?.automationRead;
    final omcWrite = sharedStrip?.automationWrite;
    final omcEditor = sharedStrip?.editorOpen;
    final omcInstrument = sharedStrip?.instrumentOpen;
    final showExtendedRow =
        isOmc &&
        sharedStrip != null &&
        sharedStrip.present &&
        ((omcRead?.isAvailable ?? false) ||
            (omcWrite?.isAvailable ?? false) ||
            (omcEditor?.isAvailable ?? false) ||
            (omcInstrument?.isAvailable ?? false));
    if (!widget.freezeDisplay) {
      _cachedTrackName = trackName;
      _cachedSelLit = selLit;
      _cachedRecLit = recLit;
      _cachedMuteLit = muteLit;
      _cachedSoloLit = soloLitLive;
    }
    final displayTrackName = widget.freezeDisplay
        ? (_cachedTrackName ?? trackName)
        : trackName;
    final displaySelLit = widget.freezeDisplay ? _cachedSelLit : selLit;
    final displayRecLit = widget.freezeDisplay ? _cachedRecLit : recLit;
    final displayMuteLit = widget.freezeDisplay ? _cachedMuteLit : muteLit;
    final displaySoloLit = widget.freezeDisplay ? _cachedSoloLit : soloLitLive;
    final mcuRouteActive = ref.watch(mcuRouteActiveProvider).value ?? false;
    ref.listen(mcuRouteActiveProvider, (_, next) {
      if (next.value == false) {
        _meterIdleTimer?.cancel();
        _peakAlert.value = false;
        _liveMeterLevel.value = 0;
        if (_monitorActive) {
          setState(() => _monitorActive = false);
        }
      }
    });
    if (isOmc) {
      ref.listen(sharedMixerStripProvider(strip), (previous, next) {
        if (!widget.isActive) return;
        final sharedMeter = next.value?.meter;
        if (sharedMeter == null || !sharedMeter.isAvailable) return;
        final previousMeter = previous?.value?.meter;
        // Other strip changes keep the meter as it was.
        if (identical(previousMeter, sharedMeter)) return;
        final level = (sharedMeter.level * McuMeterState.maxLevel)
            .round()
            .clamp(0, McuMeterState.maxLevel);
        _showLiveMeter(
          level,
          clipping:
              (sharedMeter.overload && !(previousMeter?.overload ?? false)) ||
              sharedMeter.levelCode >= _omcClipLevel7,
        );
      });
    } else {
      ref.listen(mcuMeterProvider(strip), (previous, next) {
        if (!widget.isActive) return;
        final meter = next.value;
        _showLiveMeter(
          meter?.level ?? 0,
          clipping:
              meter != null &&
              ((meter.overload && !(previous?.value?.overload ?? false)) ||
                  meter.aboveRange ||
                  meter.level >= McuMeterState.maxLevel),
        );
      });
    }

    return DecoratedBox(
      position: DecorationPosition.foreground,
      decoration: BoxDecoration(
        border: Border(
          right: BorderSide(color: Colors.white.withValues(alpha: 0.10)),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // 1. Unified Track Name + SEL + optional host color strip
          _McuGateTile(
            payload: McuActionPayload.channelButton(
              strip,
              McuChannelButton.select,
            ),
            isActive: widget.isActive,
            child: Container(
              height: 44,
              decoration: BoxDecoration(
                color: displaySelLit
                    ? _McuColors.selectedHeaderBg
                    : _McuColors.headerBg,
                border: trackAccentColor != null
                    ? Border(top: BorderSide(color: trackAccentColor, width: 3))
                    : null,
              ),
              padding: const EdgeInsets.symmetric(horizontal: 4),
              alignment: Alignment.center,
              child: Text(
                displayTrackName,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w400,
                  color: displaySelLit
                      ? _McuColors.controlBlue
                      : _McuColors.neutralFg,
                  height: 1.1,
                ),
              ),
            ),
          ),

          // 2. Pan V-Pot
          Container(
            height: 56,
            color: _McuColors.panBg,
            alignment: Alignment.center,
            child: SizedBox(
              width: 52,
              height: 52,
              child: EndlessEncoderWidget(
                cc: -1,
                payload: McuActionPayload.vPot(strip),
                sensitivity: isOmc ? 3.0 : 6.0,
                showChannelLabel: false,
                isActive: widget.isActive,
                accentColor: _McuColors.controlBlue,
                continuousVPotArc: true,
                enableVPotPush: false,
              ),
            ),
          ),

          // 3. 2x2 Flush Square Tile Block: REC | MON, M | S
          Row(
            children: [
              Expanded(
                child: _McuGateTile(
                  payload: McuActionPayload.channelButton(
                    strip,
                    McuChannelButton.recordArm,
                  ),
                  isActive: widget.isActive,
                  child: _StripSquareTile(
                    height: 36,
                    bgColor: displayRecLit
                        ? _McuColors.recordTileBg
                        : _McuColors.tileOffBg,
                    barColor: displayRecLit
                        ? Colors.white
                        : _McuColors.recordRed,
                    child: Container(
                      width: 11,
                      height: 11,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: displayRecLit
                            ? _McuColors.recordRed
                            : _McuColors.secondaryFg,
                      ),
                    ),
                  ),
                ),
              ),
              Expanded(
                child: Semantics(
                  container: true,
                  label: monitorLit ? 'Monitor ON' : 'Monitor OFF',
                  child: Opacity(
                    opacity: monitorSupported ? 1.0 : 0.35,
                    child: GestureDetector(
                      onTap:
                          widget.isActive && mcuRouteActive && monitorSupported
                          ? () {
                              final midi = ref.read(midiServiceProvider);
                              if (isOmc) {
                                midi.tapSurfaceStripButton(
                                  strip,
                                  SurfaceStripButton.monitor,
                                );
                              } else {
                                midi.tapMcuSwitch(McuActionPayload.vPot(strip));
                                setState(
                                  () => _monitorActive = !_monitorActive,
                                );
                              }
                            }
                          : null,
                      behavior: HitTestBehavior.opaque,
                      child: _StripSquareTile(
                        height: 36,
                        bgColor: monitorLit
                            ? _McuColors.monitorTileBg
                            : _McuColors.tileOffBg,
                        barColor: monitorLit
                            ? Colors.white
                            : _McuColors.monitorBlue,
                        child: Icon(
                          Icons.volume_up_outlined,
                          size: 15,
                          color: monitorLit
                              ? _McuColors.monitorBlue
                              : _McuColors.secondaryFg,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
          Row(
            children: [
              Expanded(
                child: _McuGateTile(
                  payload: McuActionPayload.channelButton(
                    strip,
                    McuChannelButton.mute,
                  ),
                  isActive: widget.isActive,
                  child: _StripSquareTile(
                    height: 36,
                    bgColor: displayMuteLit
                        ? _McuColors.muteTileBg
                        : _McuColors.tileOffBg,
                    barColor: displayMuteLit
                        ? Colors.white
                        : _McuColors.muteYellow,
                    child: Text(
                      'M',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                        color: displayMuteLit
                            ? _McuColors.muteYellow
                            : _McuColors.secondaryFg,
                        height: 1.0,
                      ),
                    ),
                  ),
                ),
              ),
              Expanded(
                child: _McuGateTile(
                  payload: McuActionPayload.channelButton(
                    strip,
                    McuChannelButton.solo,
                  ),
                  isActive: widget.isActive,
                  child: _StripSquareTile(
                    height: 36,
                    bgColor: displaySoloLit
                        ? _McuColors.soloTileBg
                        : _McuColors.tileOffBg,
                    barColor: displaySoloLit
                        ? Colors.white
                        : _McuColors.soloCoral,
                    child: Text(
                      'S',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                        color: displaySoloLit
                            ? _McuColors.soloCoral
                            : _McuColors.secondaryFg,
                        height: 1.0,
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),

          if (showExtendedRow)
            _OmcExtendedStripRow(
              strip: strip,
              enabled: widget.isActive && mcuRouteActive,
              read: omcRead!,
              write: omcWrite!,
              editor: omcEditor!,
              instrument: omcInstrument!,
            ),

          // 4. Dedicated dB Readout. A host session always shows the fader
          // level here; its audio level is on the meter behind the fader.
          _McuDbReadout(
            rawListenable: _liveFaderRaw,
            touchedListenable: _faderTouched,
            meterLevelListenable: isOmc ? null : _liveMeterLevel,
            peakAlertListenable: _peakAlert,
            exactDisplayText:
                isOmc &&
                    sharedStrip != null &&
                    sharedStrip.volume.display.isNotEmpty
                ? sharedStrip.volume.display
                : null,
            clipLit: sharedStrip?.meter.overload ?? false,
            onClipResetTap: isOmc && mcuRouteActive
                ? () => ref.read(midiServiceProvider).sendOmcActionCode(1)
                : null,
          ),

          // 5. Flat Unified Fader (line only) + Embedded Audio Meter
          Expanded(
            child: Container(
              decoration: BoxDecoration(
                color: _McuColors.wellBg,
                border: Border(
                  top: BorderSide(color: Colors.white.withValues(alpha: 0.10)),
                ),
              ),
              child: Stack(
                children: [
                  Positioned.fill(
                    child: McuMeterBar(
                      strip: strip,
                      embeddedMode: true,
                      isActive: widget.isActive,
                    ),
                  ),
                  const Positioned.fill(child: _UnityHairline()),
                  Positioned.fill(
                    child: McuLineFader(
                      strip: strip,
                      isActive: widget.isActive,
                      freezeDisplay: widget.freezeDisplay,
                      touchResetEpoch: widget.touchResetEpoch,
                      rawValueNotifier: _liveFaderRaw,
                      isTouchedNotifier: _faderTouched,
                      onTouchChanged: widget.onTouchChanged,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _McuMasterStrip extends ConsumerStatefulWidget {
  const _McuMasterStrip({
    super.key,
    required this.isActive,
    required this.touchResetEpoch,
    required this.onTouchChanged,
  });

  final bool isActive;
  final int touchResetEpoch;
  final ValueChanged<bool> onTouchChanged;

  @override
  ConsumerState<_McuMasterStrip> createState() => _McuMasterStripState();
}

class _McuMasterStripState extends ConsumerState<_McuMasterStrip> {
  final ValueNotifier<int?> _liveMasterRaw = ValueNotifier<int?>(null);
  final ValueNotifier<bool> _masterTouched = ValueNotifier<bool>(false);

  @override
  void dispose() {
    _liveMasterRaw.dispose();
    _masterTouched.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isOmc =
        ref.watch(effectiveSurfaceProtocolProvider) ==
        SurfaceProtocol.openHostProtocol;
    final masterStrip = isOmc
        ? ref.watch(sharedMixerStripProvider(8)).value
        : null;
    final masterLabel =
        isOmc && masterStrip != null && masterStrip.title.isNotEmpty
        ? masterStrip.title.toUpperCase()
        : 'STEREO OUT';
    final accentColor = isOmc && masterStrip?.colorRgba != null
        ? Color(masterStrip!.colorRgba!)
        : null;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          height: 44,
          padding: const EdgeInsets.symmetric(horizontal: 4),
          decoration: BoxDecoration(
            color: _McuColors.headerBg,
            border: accentColor != null
                ? Border(top: BorderSide(color: accentColor, width: 3))
                : null,
          ),
          alignment: Alignment.center,
          child: const Text(
            'MASTER',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w400,
              color: _McuColors.neutralFg,
              height: 1.1,
            ),
          ),
        ),
        Container(
          height: 128,
          color: _McuColors.panBg,
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              CustomPaint(
                size: const Size(28, 28),
                painter: _StereoOutIconPainter(),
              ),
              const SizedBox(height: 8),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4),
                child: Text(
                  masterLabel,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 9.5,
                    fontWeight: FontWeight.w600,
                    letterSpacing: 0.8,
                    color: _McuColors.secondaryFg,
                  ),
                ),
              ),
            ],
          ),
        ),
        _McuDbReadout(
          rawListenable: _liveMasterRaw,
          touchedListenable: _masterTouched,
          exactDisplayText:
              isOmc &&
                  masterStrip != null &&
                  masterStrip.volume.display.isNotEmpty
              ? masterStrip.volume.display
              : null,
        ),
        Expanded(
          child: Container(
            decoration: BoxDecoration(
              color: _McuColors.wellBg,
              border: Border(
                top: BorderSide(color: Colors.white.withValues(alpha: 0.10)),
              ),
            ),
            child: Stack(
              children: [
                if (isOmc)
                  Positioned.fill(
                    child: McuMeterBar(
                      strip: 8,
                      embeddedMode: true,
                      isActive: widget.isActive,
                    ),
                  ),
                const Positioned.fill(child: _UnityHairline()),
                Positioned.fill(
                  child: McuLineFader(
                    strip: 8,
                    isActive: widget.isActive,
                    touchResetEpoch: widget.touchResetEpoch,
                    rawValueNotifier: _liveMasterRaw,
                    isTouchedNotifier: _masterTouched,
                    onTouchChanged: widget.onTouchChanged,
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

class _OmcExtendedStripRow extends ConsumerWidget {
  const _OmcExtendedStripRow({
    required this.strip,
    required this.enabled,
    required this.read,
    required this.write,
    required this.editor,
    required this.instrument,
  });

  final int strip;
  final bool enabled;
  final MixerParameterState read;
  final MixerParameterState write;
  final MixerParameterState editor;
  final MixerParameterState instrument;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    Widget badge(
      String label,
      MixerParameterState param,
      Color activeColor,
      SurfaceStripButton button,
    ) {
      final supported = param.isAvailable;
      final active = supported && param.boolValue;
      return Expanded(
        child: GestureDetector(
          onTap: enabled && supported
              ? () => ref
                    .read(midiServiceProvider)
                    .tapSurfaceStripButton(strip, button)
              : null,
          behavior: HitTestBehavior.opaque,
          child: Container(
            height: 20,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: active
                  ? activeColor.withValues(alpha: 0.20)
                  : _McuColors.tileOffBg,
              border: Border(
                top: BorderSide(color: Colors.white.withValues(alpha: 0.06)),
                right: BorderSide(color: Colors.white.withValues(alpha: 0.06)),
              ),
            ),
            child: Text(
              label,
              style: TextStyle(
                fontSize: 9.5,
                fontWeight: FontWeight.w700,
                color: !supported
                    ? _McuColors.secondaryFg.withValues(alpha: 0.25)
                    : active
                    ? activeColor
                    : _McuColors.secondaryFg,
              ),
            ),
          ),
        ),
      );
    }

    return Row(
      children: [
        badge(
          'R',
          read,
          const Color(0xFF66BB6A),
          SurfaceStripButton.automationRead,
        ),
        badge(
          'W',
          write,
          _McuColors.recordRed,
          SurfaceStripButton.automationWrite,
        ),
        badge('e', editor, _McuColors.controlBlue, SurfaceStripButton.editor),
        badge(
          'I',
          instrument,
          const Color(0xFFE9C46A),
          SurfaceStripButton.instrument,
        ),
      ],
    );
  }
}

class _StripSquareTile extends StatelessWidget {
  const _StripSquareTile({
    required this.height,
    required this.bgColor,
    required this.barColor,
    required this.child,
  });

  final double height;
  final Color bgColor;
  final Color barColor;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Container(
      height: height,
      color: bgColor,
      padding: const EdgeInsets.only(top: 6, bottom: 5),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Expanded(child: Center(child: child)),
          Container(width: 16, height: 1, color: barColor),
        ],
      ),
    );
  }
}

class _McuDbReadout extends StatelessWidget {
  const _McuDbReadout({
    required this.rawListenable,
    required this.touchedListenable,
    this.meterLevelListenable,
    this.peakAlertListenable,
    this.exactDisplayText,
    this.clipLit = false,
    this.onClipResetTap,
  });

  final ValueListenable<int?> rawListenable;
  final ValueListenable<bool> touchedListenable;
  final ValueListenable<int>? meterLevelListenable;
  final ValueListenable<bool>? peakAlertListenable;
  final String? exactDisplayText;

  /// Whether the host's clip light is on. It stays on after CLIP has gone.
  final bool clipLit;
  final VoidCallback? onClipResetTap;

  @override
  Widget build(BuildContext context) {
    final merged = Listenable.merge([
      rawListenable,
      touchedListenable,
      ?meterLevelListenable,
      ?peakAlertListenable,
    ]);
    return RepaintBoundary(
      child: GestureDetector(
        // Decided at the tap: the strip is not rebuilt when CLIP goes.
        onTap: onClipResetTap == null
            ? null
            : () {
                if (clipLit || (peakAlertListenable?.value ?? false)) {
                  onClipResetTap!();
                }
              },
        behavior: HitTestBehavior.opaque,
        child: Container(
          height: 36,
          color: _McuColors.dbBg,
          padding: const EdgeInsets.symmetric(horizontal: 2),
          alignment: Alignment.center,
          child: ListenableBuilder(
            listenable: merged,
            builder: (context, _) {
              final touched = touchedListenable.value;
              final raw = rawListenable.value;
              final meterLevel = meterLevelListenable?.value ?? 0;
              final isPeakAlert = peakAlertListenable?.value ?? false;

              final String text;
              final Color targetColor;
              final Duration duration;
              if (touched) {
                text = raw == null
                    ? '—'
                    : ControlValueFormatter.formatMcuDb(raw / 16383.0);
                targetColor = _McuColors.controlBlue;
                duration = Duration.zero;
              } else if (isPeakAlert) {
                text = ControlValueFormatter.formatMcuMeterDb(
                  meterLevel,
                  overload: true,
                );
                targetColor = _McuColors.recordRed;
                duration = Duration.zero;
              } else if (meterLevel > 0) {
                text = ControlValueFormatter.formatMcuMeterDb(meterLevel);
                targetColor = _McuColors.neutralFg;
                duration = const Duration(milliseconds: 500);
              } else {
                text =
                    exactDisplayText ??
                    (raw == null
                        ? '—'
                        : ControlValueFormatter.formatMcuDb(raw / 16383.0));
                targetColor = _McuColors.neutralFg;
                duration = const Duration(milliseconds: 500);
              }

              return FittedBox(
                fit: BoxFit.scaleDown,
                child: AnimatedDefaultTextStyle(
                  duration: duration,
                  curve: Curves.easeOut,
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w700,
                    fontFeatures: const [FontFeature.tabularFigures()],
                    color: targetColor,
                  ),
                  child: Text(text, maxLines: 1),
                ),
              );
            },
          ),
        ),
      ),
    );
  }
}

class _UnityHairline extends StatelessWidget {
  const _UnityHairline();

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final bottom = constraints.maxHeight * (12864 / 16383);
        return Stack(
          children: [
            Positioned(
              left: 0,
              right: 0,
              bottom: bottom,
              child: IgnorePointer(
                child: Container(
                  height: 1,
                  color: Colors.white.withValues(alpha: 0.15),
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}

class _StereoOutIconPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()..color = _McuColors.secondaryFg;
    const bars = [
      (4.0, 8.0, 8.0),
      (8.0, 4.0, 16.0),
      (12.0, 7.0, 10.0),
      (16.0, 3.0, 18.0),
      (20.0, 8.0, 8.0),
    ];
    final sx = size.width / 24.0;
    final sy = size.height / 24.0;
    for (final (x, y, h) in bars) {
      canvas.drawRect(Rect.fromLTWH(x * sx, y * sy, 2.0 * sx, h * sy), paint);
    }
  }

  @override
  bool shouldRepaint(covariant _StereoOutIconPainter oldDelegate) => false;
}

class _McuGateTile extends ConsumerStatefulWidget {
  const _McuGateTile({
    required this.payload,
    required this.isActive,
    required this.child,
  });

  final McuActionPayload payload;
  final bool isActive;
  final Widget child;

  @override
  ConsumerState<_McuGateTile> createState() => _McuGateTileState();
}

class _McuGateTileState extends ConsumerState<_McuGateTile>
    with WidgetsBindingObserver {
  final _gate = MidiGate();
  int? _activePointer;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didUpdateWidget(covariant _McuGateTile oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.isActive) {
      _release();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) {
      _release();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _release();
    super.dispose();
  }

  void _release() {
    _activePointer = null;
    _gate.release();
  }

  @override
  Widget build(BuildContext context) {
    return Listener(
      behavior: HitTestBehavior.opaque,
      onPointerDown: (event) {
        if (!widget.isActive || _activePointer != null) return;
        _activePointer = event.pointer;
        _gate.press(ref.read(midiServiceProvider), widget.payload);
      },
      onPointerUp: (event) {
        if (_activePointer != event.pointer) return;
        _release();
      },
      onPointerCancel: (event) {
        if (_activePointer != event.pointer) return;
        _release();
      },
      child: widget.child,
    );
  }
}

/// Flat line-only MCU fader that writes 14-bit Pitch Bend and releases touch
/// cleanly on page switch, route stop, or app pause.
class McuLineFader extends ConsumerStatefulWidget {
  const McuLineFader({
    super.key,
    required this.strip,
    required this.isActive,
    this.freezeDisplay = false,
    this.touchResetEpoch = 0,
    required this.rawValueNotifier,
    this.isTouchedNotifier,
    this.onTouchChanged,
  });

  final int strip;
  final bool isActive;
  final bool freezeDisplay;
  final int touchResetEpoch;
  final ValueNotifier<int?> rawValueNotifier;
  final ValueNotifier<bool>? isTouchedNotifier;
  final ValueChanged<bool>? onTouchChanged;

  @override
  ConsumerState<McuLineFader> createState() => _McuLineFaderState();
}

class _McuLineFaderState extends ConsumerState<McuLineFader>
    with TickerProviderStateMixin, PerformanceTickerMixin {
  final _midiAction = MidiActionDispatcher();
  final ValueNotifier<double?> _normalizedNotifier = ValueNotifier<double?>(
    null,
  );
  late final Stopwatch _midiThrottleStopwatch;
  int? _activePointerId;

  McuActionPayload get _payload => McuActionPayload.fader(widget.strip);

  @override
  void initState() {
    super.initState();
    initPerformanceMixin();
    _midiThrottleStopwatch = Stopwatch()..start();
    if (_hostPosition() != null) _showHostPosition();
  }

  int? _hostPosition() {
    final midi = ref.read(midiServiceProvider);
    if (ref.read(effectiveSurfaceProtocolProvider) !=
        SurfaceProtocol.openHostProtocol) {
      return midi.mcuFaderValue(widget.strip);
    }
    final volume = midi.sharedMixerState.stripAt(widget.strip).volume;
    return volume.isAvailable ? volume.value14 : null;
  }

  /// Moves the line to the host's position. Readouts listening to it cannot
  /// rebuild mid-build, so they follow after the frame.
  void _showHostPosition() {
    final raw = _hostPosition();
    _normalizedNotifier.value = raw == null
        ? null
        : (raw / 16383).clamp(0.0, 1.0);
    if (SchedulerBinding.instance.schedulerPhase !=
        SchedulerPhase.persistentCallbacks) {
      widget.rawValueNotifier.value = raw;
      return;
    }
    SchedulerBinding.instance.addPostFrameCallback((_) {
      if (mounted && _activePointerId == null) {
        widget.rawValueNotifier.value = _hostPosition();
      }
    });
  }

  @override
  void didUpdateWidget(covariant McuLineFader oldWidget) {
    super.didUpdateWidget(oldWidget);
    if ((oldWidget.isActive && !widget.isActive) ||
        oldWidget.touchResetEpoch != widget.touchResetEpoch) {
      _endTouch(sendFinal: false);
    }
    if (oldWidget.strip != widget.strip ||
        (oldWidget.freezeDisplay && !widget.freezeDisplay)) {
      if (oldWidget.strip != widget.strip) {
        _endTouch(sendFinal: false);
      }
      _showHostPosition();
    }
  }

  @override
  void onAppLifecycleChanged(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) {
      _endTouch(sendFinal: false);
      return;
    }
    if (mounted) _showHostPosition();
  }

  @override
  void dispose() {
    _endTouch(sendFinal: false);
    _normalizedNotifier.dispose();
    disposePerformanceMixin();
    super.dispose();
  }

  void _endTouch({required bool sendFinal}) {
    final wasTouched = _activePointerId != null;
    _activePointerId = null;
    final touchedNotifier = widget.isTouchedNotifier;
    if (touchedNotifier != null && touchedNotifier.value) {
      if (SchedulerBinding.instance.schedulerPhase ==
          SchedulerPhase.persistentCallbacks) {
        SchedulerBinding.instance.addPostFrameCallback((_) {
          touchedNotifier.value = false;
        });
      } else {
        touchedNotifier.value = false;
      }
    }
    if (_midiAction.holdsMcuFader) {
      _midiAction.end(
        mcuPosition: sendFinal ? _normalizedNotifier.value : null,
      );
    }
    if (wasTouched) {
      widget.onTouchChanged?.call(false);
    }
  }

  double _normalizeY(double localY, double height) {
    if (height <= 0) return _normalizedNotifier.value ?? 0.0;
    return (1.0 - (localY / height)).clamp(0.0, 1.0);
  }

  void _updateFromPointer(double localY, double height, {required bool force}) {
    final norm = _normalizeY(localY, height);
    final raw = (norm * 16383).round().clamp(0, 16383);
    _normalizedNotifier.value = norm;
    widget.rawValueNotifier.value = raw;
    if (force || _midiThrottleStopwatch.elapsedMilliseconds >= 8) {
      _midiThrottleStopwatch.reset();
      _midiAction.sendPosition(
        ref.read(midiServiceProvider),
        _payload,
        norm,
        legacyChannel: 0,
        legacyCc: -1,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final isOmc =
        ref.watch(effectiveSurfaceProtocolProvider) ==
        SurfaceProtocol.openHostProtocol;
    if (isOmc) {
      ref.listen(sharedMixerStripProvider(widget.strip), (_, next) {
        if (_activePointerId != null || widget.freezeDisplay) return;
        final volume = next.value?.volume;
        final raw = volume != null && volume.isAvailable
            ? volume.value14
            : null;
        _normalizedNotifier.value = raw == null
            ? null
            : (raw / 16383).clamp(0.0, 1.0);
        widget.rawValueNotifier.value = raw;
      });
    } else {
      ref.listen<AsyncValue<int?>>(mcuFaderProvider(widget.strip), (_, next) {
        if (_activePointerId != null || widget.freezeDisplay) return;
        if (next is AsyncData<int?>) {
          final raw = next.value;
          _normalizedNotifier.value = raw == null
              ? null
              : (raw / 16383).clamp(0.0, 1.0);
          widget.rawValueNotifier.value = raw;
        }
      });
    }

    ref.listen<AsyncValue<bool>>(mcuRouteActiveProvider, (_, next) {
      if (next.value == false) {
        _endTouch(sendFinal: false);
        _normalizedNotifier.value = null;
        widget.rawValueNotifier.value = null;
      }
    });

    final mcuRouteActive = ref.watch(mcuRouteActiveProvider).value ?? false;

    return LayoutBuilder(
      builder: (context, constraints) {
        final height = constraints.maxHeight;

        return Listener(
          behavior: HitTestBehavior.opaque,
          onPointerDown: (event) {
            if (!widget.isActive ||
                !mcuRouteActive ||
                _activePointerId != null) {
              return;
            }
            _activePointerId = event.pointer;
            widget.isTouchedNotifier?.value = true;
            widget.onTouchChanged?.call(true);
            final norm = _normalizeY(event.localPosition.dy, height);
            _midiAction.begin(ref.read(midiServiceProvider), _payload, norm);
            _updateFromPointer(event.localPosition.dy, height, force: true);
          },
          onPointerMove: (event) {
            if (!widget.isActive ||
                _activePointerId != event.pointer ||
                !_midiAction.holdsMcuFader) {
              if (_activePointerId == event.pointer) {
                _endTouch(sendFinal: false);
              }
              return;
            }
            _updateFromPointer(event.localPosition.dy, height, force: false);
          },
          onPointerUp: (event) {
            if (_activePointerId != event.pointer) return;
            if (!widget.isActive || !_midiAction.holdsMcuFader) {
              _endTouch(sendFinal: false);
              return;
            }
            final norm = _normalizeY(event.localPosition.dy, height);
            _normalizedNotifier.value = norm;
            widget.rawValueNotifier.value = (norm * 16383).round().clamp(
              0,
              16383,
            );
            _endTouch(sendFinal: true);
          },
          onPointerCancel: (event) {
            if (_activePointerId != event.pointer) return;
            _endTouch(sendFinal: false);
          },
          child: RepaintBoundary(
            child: ValueListenableBuilder<double?>(
              valueListenable: _normalizedNotifier,
              builder: (context, position, _) => HostValueGlide(
                value: position,
                identity: widget.strip,
                snap: !isOmc || _activePointerId != null,
                builder: (context, norm) {
                  final lineBottom = norm == null
                      ? null
                      : (norm * (height - 2.0).clamp(0.0, height));
                  return Stack(
                    children: [
                      if (lineBottom != null)
                        Positioned(
                          left: 0,
                          right: 0,
                          bottom: lineBottom,
                          child: IgnorePointer(
                            child: Container(
                              height: 2,
                              color: _McuColors.controlBlue,
                            ),
                          ),
                        ),
                    ],
                  );
                },
              ),
            ),
          ),
        );
      },
    );
  }
}
