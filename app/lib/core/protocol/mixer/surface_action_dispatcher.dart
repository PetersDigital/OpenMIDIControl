// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

import '../../models/action_payload.dart';
import '../../models/midi_event.dart';
import '../mcu/mcu_codec.dart';
import '../omc_host/omc_host_cc_transport.dart';
import '../omc_host/omc_host_message.dart';
import '../omc_host/omc_host_session.dart';
import 'mixer_state.dart';

enum SurfaceStripButton {
  recordArm,
  solo,
  mute,
  select,
  monitor,
  listen,
  editor,
  instrument,
  vPotPress,
  automationRead,
  automationWrite,
}

sealed class SurfaceAction {
  const SurfaceAction();
}

final class SurfaceVolumeAction extends SurfaceAction {
  const SurfaceVolumeAction({
    required this.strip,
    required this.value14,
    this.isFinal = false,
  });

  final int strip;
  final int value14;
  final bool isFinal;
}

final class SurfacePanAction extends SurfaceAction {
  const SurfacePanAction({
    required this.strip,
    this.deltaSteps = 0,
    this.value14,
    this.isFinal = false,
  });

  final int strip;
  final int deltaSteps;
  final int? value14;
  final bool isFinal;
}

final class SurfaceStripButtonAction extends SurfaceAction {
  const SurfaceStripButtonAction({
    required this.strip,
    required this.button,
    required this.pressed,
  });

  final int strip;
  final SurfaceStripButton button;
  final bool pressed;
}

final class SurfaceTransportButtonAction extends SurfaceAction {
  const SurfaceTransportButtonAction({
    required this.action,
    required this.pressed,
  });

  final TransportAction action;
  final bool pressed;
}

final class SurfaceParameterAction extends SurfaceAction {
  const SurfaceParameterAction({
    required this.domain,
    required this.slot,
    required this.paramIndex,
    required this.value14,
    this.isFinal = false,
    this.isSwitch = false,
  });

  final OmcHostDomain domain;
  final int slot;
  final int paramIndex;
  final int value14;
  final bool isFinal;

  /// A press or release of an on/off parameter. The host answers with its own
  /// state, which must not be filtered out as an echo of the press.
  final bool isSwitch;
}

/// Ownership lease binding an active gesture to its originating route, session,
/// target strip identity, and parameter.
final class SurfaceGestureLease {
  const SurfaceGestureLease({
    required this.routeGeneration,
    required this.hostSessionId,
    required this.trackId,
    required this.domain,
    required this.slot,
    required this.paramIndex,
    required this.owner,
  });

  final int routeGeneration;
  final int hostSessionId;
  final String trackId;
  final OmcHostDomain domain;
  final int slot;
  final int paramIndex;
  final Object owner;

  bool matchesContext({
    required int currentRouteGeneration,
    required int currentHostSessionId,
    required String currentTrackId,
    required Object requester,
  }) =>
      routeGeneration == currentRouteGeneration &&
      hostSessionId == currentHostSessionId &&
      trackId == currentTrackId &&
      identical(owner, requester);
}

final class SurfaceDispatchResult {
  const SurfaceDispatchResult({
    this.midiEvents = const [],
    this.rejected = false,
    this.rejectionReason,
  });

  final List<MidiEvent> midiEvents;
  final bool rejected;
  final String? rejectionReason;
}

/// Translates protocol-independent surface operations into MCU or OMC-HP UMP.
final class SurfaceActionDispatcher {
  SurfaceActionDispatcher({OmcHostSession? omcSession})
    : _omcSession = omcSession ?? OmcHostSession();

  final OmcHostSession _omcSession;
  final Map<int, SurfaceGestureLease> _activeGestures =
      <int, SurfaceGestureLease>{};
  final Map<int, int> _leaseLastUpdatedMs = <int, int>{};

  static int _leaseKey(OmcHostDomain domain, int slot, int paramIndex) =>
      ((domain.id & 0xFF) << 16) | ((slot & 0xFF) << 8) | (paramIndex & 0xFF);

  /// Maps `(domain, slot, paramIndex)` to a non-overlapping 14-bit CC MSB index (`0..31`).
  ///
  /// The LSB always uses `ccMsb + 32` (`32..63`), keeping every extended domain
  /// outside `CC 102..119` and giving distinct addresses per QC bank, EQ band,
  /// and Send slot.
  static int? extendedCcMsb(OmcHostDomain domain, int slot, int paramIndex) {
    switch (domain) {
      case OmcHostDomain.quickControl:
        if (slot < 0 || slot > 1 || paramIndex < 0 || paramIndex > 7) {
          return null;
        }
        return 16 + (slot * 8) + paramIndex;
      case OmcHostDomain.eq:
        if (slot == 4 && paramIndex == 0) return 20;
        if (slot < 0 || slot > 3 || paramIndex < 0 || paramIndex > 4) {
          return null;
        }
        return (slot * 5) + paramIndex;
      case OmcHostDomain.send:
        if (slot < 0 || slot > 7 || paramIndex < 0 || paramIndex > 3) {
          return null;
        }
        return (slot * 4) + paramIndex;
      case OmcHostDomain.mixer:
        if (paramIndex < 0 || paramIndex > 15) return null;
        return 16 + paramIndex;
    }
  }

  bool get hasAnyLease => _activeGestures.isNotEmpty;

  List<SurfaceGestureLease> get activeLeases =>
      List<SurfaceGestureLease>.unmodifiable(_activeGestures.values);

  SurfaceGestureLease? leaseFor(
    OmcHostDomain domain,
    int slot,
    int paramIndex,
  ) => _activeGestures[_leaseKey(domain, slot, paramIndex)];

  bool hasLease(OmcHostDomain domain, int slot, int paramIndex) =>
      _activeGestures.containsKey(_leaseKey(domain, slot, paramIndex));

  void clearLeases() {
    _activeGestures.clear();
    _leaseLastUpdatedMs.clear();
  }

  /// Acquires gesture ownership bound to [routeGeneration], [hostSessionId], and [trackId].
  SurfaceDispatchResult beginGesture({
    required SurfaceProtocol protocol,
    required int routeGeneration,
    required int hostSessionId,
    required String trackId,
    required OmcHostDomain domain,
    required int slot,
    required int paramIndex,
    required Object owner,
    required int nowMs,
    int group = 0,
  }) {
    final key = _leaseKey(domain, slot, paramIndex);
    if (_activeGestures.containsKey(key)) {
      return const SurfaceDispatchResult(
        rejected: true,
        rejectionReason: 'Gesture slot already owned',
      );
    }
    _activeGestures[key] = SurfaceGestureLease(
      routeGeneration: routeGeneration,
      hostSessionId: hostSessionId,
      trackId: trackId,
      domain: domain,
      slot: slot,
      paramIndex: paramIndex,
      owner: owner,
    );
    _leaseLastUpdatedMs[key] = nowMs;

    if (protocol == SurfaceProtocol.mackieControl) {
      if (domain == OmcHostDomain.mixer && paramIndex == 0) {
        return SurfaceDispatchResult(
          midiEvents: [
            McuCodec.switchEvent(
              McuActionPayload.fader(slot),
              true,
              timestamp: nowMs,
              group: group,
            ),
          ],
        );
      }
      return const SurfaceDispatchResult();
    }

    _omcSession.enqueue(
      OmcGestureBeginPayload(
        domain: domain,
        slot: slot,
        paramIndex: paramIndex,
        targetId: trackId,
      ),
      immediatePreempt: true,
    );
    final words = _omcSession.drainOutboundUmp(nowMs, group: group);
    return SurfaceDispatchResult(
      midiEvents: [for (final w in words) MidiEvent(w, nowMs, isFinal: true)],
    );
  }

  /// Releases gesture ownership, rejecting stale routes, sessions, or remapped tracks.
  SurfaceDispatchResult endGesture({
    required SurfaceProtocol protocol,
    required int currentRouteGeneration,
    required int currentHostSessionId,
    required String currentTrackId,
    required OmcHostDomain domain,
    required int slot,
    required int paramIndex,
    required Object owner,
    required int finalValue14,
    bool cancelled = false,
    required int nowMs,
    int group = 0,
  }) {
    final key = _leaseKey(domain, slot, paramIndex);
    final lease = _activeGestures[key];
    if (lease == null) {
      return const SurfaceDispatchResult(
        rejected: true,
        rejectionReason: 'No active gesture lease',
      );
    }
    if (!lease.matchesContext(
      currentRouteGeneration: currentRouteGeneration,
      currentHostSessionId: currentHostSessionId,
      currentTrackId: currentTrackId,
      requester: owner,
    )) {
      _activeGestures.remove(key);
      _leaseLastUpdatedMs.remove(key);
      return const SurfaceDispatchResult(
        rejected: true,
        rejectionReason:
            'Gesture ownership invalidated by route, session, or track change',
      );
    }
    _activeGestures.remove(key);
    _leaseLastUpdatedMs.remove(key);

    if (protocol == SurfaceProtocol.mackieControl) {
      if (domain == OmcHostDomain.mixer && paramIndex == 0) {
        return SurfaceDispatchResult(
          midiEvents: [
            McuCodec.faderPosition(
              slot,
              finalValue14.clamp(0, McuCodec.faderMax),
              timestamp: nowMs,
              group: group,
              isFinal: true,
            ),
            McuCodec.switchEvent(
              McuActionPayload.fader(slot),
              false,
              timestamp: nowMs,
              group: group,
            ),
          ],
        );
      }
      return const SurfaceDispatchResult();
    }

    final words = _omcSession.flushImmediateRelease(
      domain: domain,
      slot: slot,
      paramIndex: paramIndex,
      finalValue14: finalValue14,
      cancelled: cancelled,
      nowMs: nowMs,
      group: group,
    );
    return SurfaceDispatchResult(
      midiEvents: [for (final w in words) MidiEvent(w, nowMs, isFinal: true)],
    );
  }

  /// Translates a discrete or continuous [SurfaceAction] into protocol events.
  SurfaceDispatchResult dispatch({
    required SurfaceProtocol protocol,
    required SurfaceAction action,
    required int nowMs,
    int group = 0,
    int? currentRouteGeneration,
    int? currentHostSessionId,
    String? currentTrackId,
    Object? owner,
  }) {
    switch (action) {
      case SurfaceVolumeAction(:final strip, :final value14, :final isFinal):
        if (owner != null &&
            currentRouteGeneration != null &&
            currentHostSessionId != null &&
            currentTrackId != null) {
          final lease =
              _activeGestures[_leaseKey(OmcHostDomain.mixer, strip, 0)];
          if (lease != null &&
              !lease.matchesContext(
                currentRouteGeneration: currentRouteGeneration,
                currentHostSessionId: currentHostSessionId,
                currentTrackId: currentTrackId,
                requester: owner,
              )) {
            return const SurfaceDispatchResult(
              rejected: true,
              rejectionReason: 'Active fader gesture target changed',
            );
          }
          if (lease != null) {
            _leaseLastUpdatedMs[_leaseKey(OmcHostDomain.mixer, strip, 0)] =
                nowMs;
          }
        }
        final clamped = value14.clamp(0, 16383);
        if (protocol == SurfaceProtocol.mackieControl) {
          return SurfaceDispatchResult(
            midiEvents: [
              McuCodec.faderPosition(
                strip,
                clamped,
                timestamp: nowMs,
                group: group,
                isFinal: isFinal,
              ),
            ],
          );
        }
        return SurfaceDispatchResult(
          midiEvents: [
            MidiEvent(
              OmcHostCcFraming.buildPitchBendUmp(strip, clamped, group: group),
              nowMs,
              isFinal: isFinal,
              acceptFeedback: true,
            ),
          ],
        );

      case SurfacePanAction(
        :final strip,
        :final deltaSteps,
        :final value14,
        :final isFinal,
      ):
        if (protocol == SurfaceProtocol.mackieControl) {
          return SurfaceDispatchResult(
            midiEvents: McuCodec.vPotTurn(
              strip,
              deltaSteps,
              timestamp: nowMs,
              group: group,
            ),
          );
        }
        final v14 = (value14 ?? 8192).clamp(0, 16383);
        final msb = (v14 >>> 7) & 0x7F;
        final lsb = v14 & 0x7F;
        return SurfaceDispatchResult(
          midiEvents: [
            MidiEvent(
              OmcHostCcFraming.buildCcUmp(
                strip,
                OmcHostCcConstants.panMsbCc,
                msb,
                group: group,
              ),
              nowMs,
              isFinal: isFinal,
            ),
            MidiEvent(
              OmcHostCcFraming.buildCcUmp(
                strip,
                OmcHostCcConstants.panLsbCc,
                lsb,
                group: group,
              ),
              nowMs,
              isFinal: isFinal,
            ),
          ],
        );

      case SurfaceStripButtonAction(
        :final strip,
        :final button,
        :final pressed,
      ):
        if (protocol == SurfaceProtocol.mackieControl) {
          final mcuBtn = switch (button) {
            SurfaceStripButton.recordArm => McuChannelButton.recordArm,
            SurfaceStripButton.solo => McuChannelButton.solo,
            SurfaceStripButton.mute => McuChannelButton.mute,
            SurfaceStripButton.select => McuChannelButton.select,
            _ => null,
          };
          if (mcuBtn != null) {
            return SurfaceDispatchResult(
              midiEvents: [
                McuCodec.switchEvent(
                  McuActionPayload.channelButton(strip, mcuBtn),
                  pressed,
                  timestamp: nowMs,
                  group: group,
                ),
              ],
            );
          }
          if (button == SurfaceStripButton.vPotPress) {
            return SurfaceDispatchResult(
              midiEvents: [
                McuCodec.switchEvent(
                  McuActionPayload.vPot(strip),
                  pressed,
                  timestamp: nowMs,
                  group: group,
                ),
              ],
            );
          }
          return const SurfaceDispatchResult(
            rejected: true,
            rejectionReason: 'Button not supported by Mackie Control',
          );
        }
        return SurfaceDispatchResult(
          midiEvents: [
            MidiEvent(
              0x20000000 |
                  ((group & 0x0F) << 24) |
                  ((pressed ? 0x90 : 0x80) << 16) |
                  ((strip & 0x0F) << 16) |
                  ((button.index & 0x7F) << 8) |
                  (pressed ? 127 : 0),
              nowMs,
              isFinal: true,
              acceptFeedback: true,
            ),
          ],
        );

      case SurfaceTransportButtonAction(:final action, :final pressed):
        if (protocol == SurfaceProtocol.mackieControl) {
          return SurfaceDispatchResult(
            midiEvents: [
              McuCodec.switchEvent(
                McuActionPayload.transport(action),
                pressed,
                timestamp: nowMs,
                group: group,
              ),
            ],
          );
        }
        return SurfaceDispatchResult(
          midiEvents: [
            MidiEvent(
              0x20000000 |
                  ((group & 0x0F) << 24) |
                  ((pressed ? 0x90 : 0x80) << 16) |
                  (OmcHostCcConstants.transportChannel << 16) |
                  ((action.index & 0x7F) << 8) |
                  (pressed ? 127 : 0),
              nowMs,
              isFinal: true,
              acceptFeedback: true,
            ),
          ],
        );

      case SurfaceParameterAction(
        :final domain,
        :final slot,
        :final paramIndex,
        :final value14,
        :final isFinal,
        :final isSwitch,
      ):
        if (protocol == SurfaceProtocol.mackieControl) {
          return const SurfaceDispatchResult(
            rejected: true,
            rejectionReason: 'Extended parameter domain requires OMC-HP',
          );
        }
        final ch = switch (domain) {
          OmcHostDomain.mixer => slot.clamp(0, 8),
          OmcHostDomain.quickControl => OmcHostCcConstants.quickControlChannel,
          OmcHostDomain.eq => OmcHostCcConstants.eqChannel,
          OmcHostDomain.send => OmcHostCcConstants.sendChannel,
        };
        final clamped = value14.clamp(0, 16383);
        final ccMsb = extendedCcMsb(domain, slot, paramIndex);
        if (ccMsb == null) {
          return const SurfaceDispatchResult(
            rejected: true,
            rejectionReason: 'Extended parameter slot/index out of range',
          );
        }
        return SurfaceDispatchResult(
          midiEvents: [
            MidiEvent(
              OmcHostCcFraming.buildCcUmp(
                ch,
                ccMsb,
                (clamped >>> 7) & 0x7F,
                group: group,
              ),
              nowMs,
              isFinal: isFinal,
              acceptFeedback: isSwitch,
            ),
            MidiEvent(
              OmcHostCcFraming.buildCcUmp(
                ch,
                ccMsb + 32,
                clamped & 0x7F,
                group: group,
              ),
              nowMs,
              isFinal: isFinal,
              acceptFeedback: isSwitch,
            ),
          ],
        );
    }
  }

  /// Releases all currently tracked gesture leases (e.g., disconnect or cancel).
  List<MidiEvent> releaseAllLeases({
    required SurfaceProtocol protocol,
    required int nowMs,
    int group = 0,
    bool cancelled = true,
    bool emitRelease = true,
    int fallbackValue14 = 0,
  }) {
    if (_activeGestures.isEmpty) return const <MidiEvent>[];
    final entries = _activeGestures.entries.toList(growable: false);
    _activeGestures.clear();
    _leaseLastUpdatedMs.clear();
    if (!emitRelease) return const <MidiEvent>[];

    final out = <MidiEvent>[];
    for (final entry in entries) {
      final lease = entry.value;
      if (protocol == SurfaceProtocol.mackieControl) {
        if (lease.domain == OmcHostDomain.mixer && lease.paramIndex == 0) {
          out.add(
            McuCodec.switchEvent(
              McuActionPayload.fader(lease.slot),
              false,
              timestamp: nowMs,
              group: group,
            ),
          );
        }
      } else {
        final words = _omcSession.flushImmediateRelease(
          domain: lease.domain,
          slot: lease.slot,
          paramIndex: lease.paramIndex,
          finalValue14: fallbackValue14,
          cancelled: cancelled,
          nowMs: nowMs,
          group: group,
        );
        for (final w in words) {
          out.add(MidiEvent(w, nowMs, isFinal: true));
        }
      }
    }
    return out;
  }

  /// Expires leases whose last activity exceeded [timeoutMs] to recover abandoned touches.
  List<MidiEvent> expireAbandonedLeases({
    required int nowMs,
    required int timeoutMs,
    required SurfaceProtocol protocol,
    int group = 0,
    int fallbackValue14 = 0,
  }) {
    if (_activeGestures.isEmpty) return const <MidiEvent>[];
    final expiredKeys = <int>[];
    for (final entry in _activeGestures.entries) {
      final lastMs = _leaseLastUpdatedMs[entry.key] ?? nowMs;
      if (nowMs - lastMs >= timeoutMs) {
        expiredKeys.add(entry.key);
      }
    }
    if (expiredKeys.isEmpty) return const <MidiEvent>[];

    final out = <MidiEvent>[];
    for (final key in expiredKeys) {
      final lease = _activeGestures.remove(key)!;
      _leaseLastUpdatedMs.remove(key);
      if (protocol == SurfaceProtocol.openHostProtocol) {
        final words = _omcSession.flushImmediateRelease(
          domain: lease.domain,
          slot: lease.slot,
          paramIndex: lease.paramIndex,
          finalValue14: fallbackValue14,
          cancelled: true,
          nowMs: nowMs,
          group: group,
        );
        for (final w in words) {
          out.add(MidiEvent(w, nowMs, isFinal: true));
        }
      }
    }
    return out;
  }
}
