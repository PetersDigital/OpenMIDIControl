// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:app/core/models/midi_event.dart';
import 'package:app/core/protocol/omc_host/omc_host_capabilities.dart';
import 'package:app/core/protocol/omc_host/omc_host_cc_transport.dart';
import 'package:app/core/protocol/omc_host/omc_host_codec.dart';
import 'package:app/core/protocol/omc_host/omc_host_message.dart';
import 'package:app/core/protocol/omc_host/omc_host_protocol_node.dart';
import 'package:app/core/protocol/omc_host/omc_host_session.dart';
import 'package:app/core/protocol/omc_host/omc_host_snapshot.dart';
import 'package:flutter_test/flutter_test.dart';

List<int> _hexToBytes(String hex) {
  final out = <int>[];
  for (var i = 0; i < hex.length; i += 2) {
    out.add(int.parse(hex.substring(i, i + 2), radix: 16));
  }
  return out;
}

String _bytesToHex(List<int> bytes) =>
    bytes.map((b) => (b & 0xFF).toRadixString(16).padLeft(2, '0')).join();

void main() {
  group('OMC-HP Cross-Language Golden Vectors (ES5 <-> Dart)', () {
    final vectorsFile = File(
      '../scripts/daw/cubase/omc_host_golden_vectors.json',
    );
    final goldenJson =
        jsonDecode(vectorsFile.readAsStringSync()) as Map<String, dynamic>;
    final vectors = (goldenJson['vectors'] as List<dynamic>)
        .cast<Map<String, dynamic>>();

    test('CRC-16/CCITT-FALSE matches standard 123456789 check', () {
      final crc = OmcHostCodec.crc16CcittFalse(utf8.encode('123456789'));
      expect(crc.toRadixString(16), goldenJson['crc16Check123456789']);
    });

    test('all ES5 golden vectors decode and re-encode identically in Dart', () {
      expect(vectors.length, 21);
      for (final vector in vectors) {
        final name = vector['name'] as String;
        final expectedHex = vector['envelopeHex'] as String;
        final rawBytes = _hexToBytes(expectedHex);

        final decoded = OmcHostCodec.decodeEnvelope(rawBytes);
        expect(decoded.isOk, isTrue, reason: '$name should decode cleanly');

        final reEncoded = OmcHostCodec.encodeEnvelope(decoded.envelope!);
        expect(
          _bytesToHex(reEncoded),
          expectedHex,
          reason: '$name Dart re-encode must match ES5 byte for byte',
        );

        final channel = vector['channel'] as int;
        final startMarker = vector['startMarker'] as int;
        final txTag3 = vector['txTag3'] as int;
        final expectedNextMarker = vector['nextMarker'] as int;
        final expectedFrames = (vector['frames'] as List<dynamic>)
            .map(
              (frame) => (frame as List<dynamic>)
                  .map((w) => int.parse((w as String).substring(2), radix: 16))
                  .toList(),
            )
            .toList();

        final dartFrames = OmcHostCcFraming.encodeEnvelopeFrames(
          reEncoded,
          channel: channel,
          startMarker: startMarker,
          txTag3: txTag3,
        );
        expect(dartFrames.nextMarker, expectedNextMarker, reason: name);
        expect(dartFrames.frames, expectedFrames, reason: name);

        // Deliver ES5 CC frames through Dart receiver simulating controller thinning.
        final receiver = OmcHostCcLaneReceiver(channel: channel);
        final lastCcValues = <int, int>{};
        OmcHostLaneEvent? lastEvent;
        for (final frame in expectedFrames) {
          for (final word in frame) {
            final cc = (word >>> 8) & 0x7F;
            final val = word & 0x7F;
            if (lastCcValues[cc] == val) continue;
            lastCcValues[cc] = val;
            final ev = receiver.handleCc(cc, val);
            if (ev != null) lastEvent = ev;
          }
        }
        expect(lastEvent, isA<OmcHostLaneEnvelopeReady>(), reason: name);
        final ready = lastEvent! as OmcHostLaneEnvelopeReady;
        expect(
          _bytesToHex(OmcHostCodec.encodeEnvelope(ready.envelope)),
          expectedHex,
          reason: '$name CC reassembly must match original envelope',
        );
      }
    });
  });

  group('OMC-HP Conformance Edge Cases', () {
    test('sequence wrap-around 65535 -> 0 and modular comparison', () {
      final session = OmcHostSession();
      for (var i = 0; i < 65535; i++) {
        session.allocateSequence();
      }
      expect(session.allocateSequence(), 65535);
      expect(session.allocateSequence(), 0);
      expect(OmcHostSession.isSequenceNewer(0, 65535), isTrue);
      expect(OmcHostSession.isSequenceNewer(10, 65530), isTrue);
      expect(OmcHostSession.isSequenceNewer(65535, 0), isFalse);
    });

    test(
      'repeated identical payloads succeed under CC thinning via phase bit',
      () {
        final envelope = OmcHostEnvelope(
          sessionId: 7,
          sequence: 1,
          payload: const OmcStripStatePayload(
            revision: 1,
            slot: 2,
            present: false,
          ),
        );
        final bytes = OmcHostCodec.encodeEnvelope(envelope);
        final f1 = OmcHostCcFraming.encodeEnvelopeFrames(
          bytes,
          channel: OmcHostCcConstants.metadataChannel,
          startMarker: 0,
          txTag3: 1,
        );
        final f2 = OmcHostCcFraming.encodeEnvelopeFrames(
          bytes,
          channel: OmcHostCcConstants.metadataChannel,
          startMarker: f1.nextMarker,
          txTag3: 2,
        );

        final receiver = OmcHostCcLaneReceiver(
          channel: OmcHostCcConstants.metadataChannel,
        );
        final lastValues = <int, int>{};
        var envelopesReceived = 0;
        for (final frame in [...f1.frames, ...f2.frames]) {
          for (final word in frame) {
            final cc = (word >>> 8) & 0x7F;
            final val = word & 0x7F;
            if (lastValues[cc] == val) continue;
            lastValues[cc] = val;
            final ev = receiver.handleCc(cc, val);
            if (ev is OmcHostLaneEnvelopeReady) envelopesReceived++;
          }
        }
        expect(envelopesReceived, 2);
      },
    );

    test(
      'multilingual & emoji UTF-8 round-trips and invalid UTF-8 fails closed',
      () {
        final env = OmcHostEnvelope(
          sessionId: 9,
          sequence: 5,
          payload: const OmcStripStatePayload(
            revision: 12,
            slot: 0,
            present: true,
            channelType: OmcHostChannelType.audio,
            mixerIndex: 1,
            availabilityMask: 0x0FFF,
            flags: OmcHostStripFlag.monitor | OmcHostStripFlag.selected,
            colorRgba: 0x112233FF,
            trackId: 'track-utf8',
            title: 'Café 🎹 عربي テスト',
            volume14: 12864,
            volumeDisplay: '0.00',
            pan14: 8192,
            panDisplay: 'C',
          ),
        );
        final bytes = OmcHostCodec.encodeEnvelope(env);
        final decoded = OmcHostCodec.decodeEnvelope(bytes);
        expect(decoded.isOk, isTrue);
        final strip = decoded.envelope!.payload as OmcStripStatePayload;
        expect(strip.title, 'Café 🎹 عربي テスト');

        // Construct HELLO with invalid UTF-8 bytes in clientName.
        final badBody = [1, 0, 0, 0, 0, 1, 3, 0xFF, 0xFE, 0xFD];
        final raw = [
          0x10,
          OmcHostMessageType.hello.id,
          0,
          0,
          0,
          1,
          0,
          1,
          0,
          badBody.length,
          ...badBody,
        ];
        final crc = OmcHostCodec.crc16CcittFalse(raw);
        raw.addAll([(crc >>> 8) & 0xFF, crc & 0xFF]);
        final badResult = OmcHostCodec.decodeEnvelope(raw);
        expect(badResult.isOk, isFalse);
        expect(badResult.error, OmcHostDecodeError.invalidUtf8);
      },
    );

    test(
      'corrupted CRC-8, CRC-16, missing symbol, and txTag mismatch fail closed',
      () {
        final bytes = OmcHostCodec.encodeEnvelope(
          const OmcHostEnvelope(
            sessionId: 42,
            sequence: 3,
            payload: OmcTransportStatePayload(
              revision: 1,
              flags: 1,
              bpmX100: 12000,
              timeString: '1.1.1.0',
              timeFormat: 'Bars+Beats',
            ),
          ),
        );
        // Corrupt CRC-16.
        final badCrcBytes = Uint8List.fromList(bytes);
        badCrcBytes[badCrcBytes.length - 1] ^= 0xFF;
        expect(
          OmcHostCodec.decodeEnvelope(badCrcBytes).error,
          OmcHostDecodeError.crcMismatch,
        );

        final framed = OmcHostCcFraming.encodeEnvelopeFrames(
          bytes,
          channel: OmcHostCcConstants.metadataChannel,
          startMarker: 0,
          txTag3: 1,
        );

        // Missing symbol in frame 0 -> link NACK.
        final receiverMissing = OmcHostCcLaneReceiver(
          channel: OmcHostCcConstants.metadataChannel,
        );
        OmcHostLaneEvent? missingEv;
        final firstFrame = framed.frames.first;
        for (var i = 0; i < firstFrame.length; i++) {
          if (i == 4) continue;
          final w = firstFrame[i];
          missingEv = receiverMissing.handleCc((w >>> 8) & 0x7F, w & 0x7F);
        }
        expect(missingEv, isA<OmcHostLaneLinkFeedback>());
        final nackMsg = missingEv! as OmcHostLaneLinkFeedback;
        expect((nackMsg.replyUmp >>> 8) & 0x7F, OmcHostCcConstants.frameNackCc);

        // Reordered symbols within a valid frame still decode cleanly.
        final receiverReorder = OmcHostCcLaneReceiver(
          channel: OmcHostCcConstants.metadataChannel,
        );
        OmcHostLaneEvent? reorderEv;
        for (final frame in framed.frames) {
          final reordered = [
            frame.first,
            ...frame.sublist(1, 13).reversed,
            frame.last,
          ];
          for (final w in reordered) {
            final ev = receiverReorder.handleCc((w >>> 8) & 0x7F, w & 0x7F);
            if (ev != null) reorderEv = ev;
          }
        }
        expect(reorderEv, isA<OmcHostLaneEnvelopeReady>());

        // Continuation frame with mismatched txTag3 aborts assembly.
        expect(framed.frames.length, greaterThan(1));
        final receiverTagMismatch = OmcHostCcLaneReceiver(
          channel: OmcHostCcConstants.metadataChannel,
        );
        for (final w in framed.frames.first) {
          receiverTagMismatch.handleCc((w >>> 8) & 0x7F, w & 0x7F);
        }
        final wrongTagFrames = OmcHostCcFraming.encodeEnvelopeFrames(
          bytes,
          channel: OmcHostCcConstants.metadataChannel,
          startMarker: 5,
          txTag3: 6,
        );
        OmcHostLaneEvent? mismatchEv;
        for (final w in wrongTagFrames.frames[1]) {
          final ev = receiverTagMismatch.handleCc((w >>> 8) & 0x7F, w & 0x7F);
          if (ev != null) mismatchEv = ev;
        }
        expect(mismatchEv, isA<OmcHostLaneLinkFeedback>());
        expect(
          ((mismatchEv! as OmcHostLaneLinkFeedback).replyUmp >>> 8) & 0x7F,
          OmcHostCcConstants.frameNackCc,
        );
      },
    );

    test('maximum 4096-byte envelope succeeds and 4097 bytes is rejected', () {
      // Build a 4096-byte raw envelope (bodyLength = 4084).
      final bodyLen = OmcHostCodec.maxBodyBytes;
      final rawMax = Uint8List(OmcHostCodec.maxEnvelopeBytes);
      rawMax[0] = OmcHostVersion.current.encoded;
      rawMax[1] = OmcHostMessageType.snapshotBegin.id;
      rawMax[7] = 1; // fragmentCount
      rawMax[8] = (bodyLen >>> 8) & 0xFF;
      rawMax[9] = bodyLen & 0xFF;
      final crc = OmcHostCodec.crc16CcittFalse(
        rawMax,
        0,
        OmcHostCodec.headerBytes + bodyLen,
      );
      rawMax[OmcHostCodec.maxEnvelopeBytes - 2] = (crc >>> 8) & 0xFF;
      rawMax[OmcHostCodec.maxEnvelopeBytes - 1] = crc & 0xFF;

      // Verify CC framing accepts 4096 bytes.
      final framed4k = OmcHostCcFraming.encodeEnvelopeFrames(
        rawMax,
        channel: OmcHostCcConstants.metadataChannel,
        startMarker: 0,
        txTag3: 0,
      );
      final receiver = OmcHostCcLaneReceiver(
        channel: OmcHostCcConstants.metadataChannel,
      );
      OmcHostLaneEvent? last;
      for (final frame in framed4k.frames) {
        for (final w in frame) {
          final ev = receiver.handleCc((w >>> 8) & 0x7F, w & 0x7F);
          if (ev != null) last = ev;
        }
      }
      // Malformed body because SNAPSHOT_BEGIN expects 6 bytes, but envelope size
      // assembly reached 4096 and failed only at body schema validation (not tooLarge).
      expect(last, isA<OmcHostLaneLinkFeedback>());
      expect(
        (last! as OmcHostLaneLinkFeedback).decodeError,
        OmcHostDecodeError.malformedBody,
      );

      final oversized = Uint8List(OmcHostCodec.maxEnvelopeBytes + 1);
      expect(
        OmcHostCodec.decodeEnvelope(oversized).error,
        OmcHostDecodeError.tooLarge,
      );
    });

    test('session replacement, stale ACKs, retry exhaustion, and immediate release', () {
      final session = OmcHostSession(maxAttempts: 3, baseRetryMs: 250);
      final helloUmp = session.beginHandshake(clientName: 'Galaxy', nowMs: 100);
      expect(helloUmp, isNotEmpty);
      expect(session.lifecycle, OmcHostSessionLifecycle.negotiating);

      // Incompatible major rejected cleanly.
      final badRes = session.handleInbound(
        const OmcHostEnvelope(
          sessionId: 0,
          sequence: 0,
          payload: OmcNackPayload(
            nackedSequence: 0,
            nackedTypeId: 0x01,
            errorCode: OmcHostErrorCode.unsupportedMajor,
            detail: 'expected major 1',
          ),
        ),
      );
      expect(session.lifecycle, OmcHostSessionLifecycle.incompatible);
      expect(badRes.events.single, isA<OmcHostSessionIncompatible>());

      // Cold handshake starts with marker 1 (avoids Cubase initial-0 CC suppression).
      expect(helloUmp.first & 0x7F, 1);

      // Establish session 10, then replace with session 11.
      session.beginHandshake(clientName: 'Galaxy', nowMs: 200);
      session.handleInbound(
        const OmcHostEnvelope(
          sessionId: 10,
          sequence: 0,
          payload: OmcWelcomePayload(
            hostMajor: 1,
            hostMinor: 0,
            assignedSessionId: 10,
            capabilities: 0x1FFF,
            adapterName: 'Cubase',
            hostVersion: '15.0.40',
          ),
        ),
      );
      expect(session.sessionId, 10);
      expect(session.lifecycle, OmcHostSessionLifecycle.ready);

      // PING/PONG resolves control inflight so subsequent control messages drain.
      session.enqueue(const OmcPingPayload(0xABCD));
      expect(session.drainOutboundUmp(205), isNotEmpty);
      expect(session.hasInflight(OmcHostLane.control), isTrue);
      session.handleInbound(
        const OmcHostEnvelope(
          sessionId: 10,
          sequence: 0,
          payload: OmcPongPayload(nonce: 0xABCD, uptimeMs: 100),
        ),
      );
      expect(session.hasInflight(OmcHostLane.control), isFalse);

      // Queue metadata request so Metadata lane is inflight.
      session.enqueue(const OmcSnapshotRequestPayload());
      final metaUmp = session.drainOutboundUmp(210);
      expect(metaUmp, isNotEmpty);
      expect(session.hasInflight(OmcHostLane.metadata), isTrue);

      // Immediate release during active metadata transfer goes out on Control lane immediately.
      final releaseUmp = session.flushImmediateRelease(
        domain: OmcHostDomain.mixer,
        slot: 0,
        paramIndex: 0,
        finalValue14: 9352,
        nowMs: 215,
      );
      expect(releaseUmp, isNotEmpty);
      expect(
        (releaseUmp.first >>> 16) & 0x0F,
        OmcHostCcConstants.controlChannel,
      );
      expect(session.hasInflight(OmcHostLane.control), isTrue);

      // Stale session ACK/message dropped.
      final stale = session.handleInbound(
        OmcHostEnvelope(
          sessionId: 9,
          sequence: 0,
          payload: const OmcAckPayload(
            ackedSequence: 0,
            ackedType: OmcHostMessageType.snapshotRequest,
          ),
        ),
      );
      expect(stale.events.single, isA<OmcHostStaleDropped>());

      // Stale sequence ACK dropped.
      final staleAck = session.handleInbound(
        OmcHostEnvelope(
          sessionId: 10,
          sequence: 1,
          payload: const OmcAckPayload(
            ackedSequence: 999,
            ackedType: OmcHostMessageType.gestureEnd,
          ),
        ),
      );
      expect(staleAck.events.single, isA<OmcHostStaleDropped>());

      // Retransmission exhaustion on Control lane (attempt 1 @215, attempt 2 @465, attempt 3 @965, exhaust @1715).
      final p1 = session.pollRetries(465);
      expect(p1.retryUmp, isNotEmpty);
      expect(p1.events, isEmpty);
      final p2 = session.pollRetries(965);
      expect(p2.retryUmp, isNotEmpty);
      expect(p2.events, isEmpty);
      final p3 = session.pollRetries(1715);
      expect(p3.retryUmp, isEmpty);
      final exhaustedLanes = p3.events
          .whereType<OmcHostRetryExhausted>()
          .map((e) => e.lane)
          .toSet();
      expect(exhaustedLanes, {OmcHostLane.control, OmcHostLane.metadata});
      expect(session.hasInflight(OmcHostLane.control), isFalse);
      expect(session.hasInflight(OmcHostLane.metadata), isFalse);

      // Inbound ACTION deduplication per (sessionId, sequence).
      const inboundAction = OmcHostEnvelope(
        sessionId: 10,
        sequence: 7,
        payload: OmcActionPayload(
          actionCode: 1,
          slot: 0,
          paramIndex: 0,
          arg: 1,
          targetId: 'track-1',
        ),
      );
      final first = session.handleInbound(inboundAction);
      expect(
        (first.events.single as OmcHostInboundAccepted).duplicate,
        isFalse,
      );
      final dup = session.handleInbound(inboundAction);
      expect((dup.events.single as OmcHostInboundAccepted).duplicate, isTrue);
      expect(
        (OmcHostCodec.decodeEnvelope(dup.replyEnvelopeBytes!).envelope!.payload
                as OmcAckPayload)
            .status,
        OmcHostAckStatus.duplicate,
      );
    });

    test(
      'high-res CC pairs, continuous coalescing, snapshot stager, and router node',
      () {
        // High-res Pan pair discards orphaned or timed-out LSB.
        final pairTracker = OmcHostHighResCcPairTracker(pairTimeoutMs: 40);
        expect(
          pairTracker.consume(
            channel: 0,
            cc: OmcHostCcConstants.panLsbCc,
            value7: 64,
            nowMs: 10,
          ),
          isNull,
        );
        expect(
          pairTracker.consume(
            channel: 0,
            cc: OmcHostCcConstants.panMsbCc,
            value7: 64,
            nowMs: 20,
          ),
          isNull,
        );
        expect(
          pairTracker.consume(
            channel: 0,
            cc: OmcHostCcConstants.panLsbCc,
            value7: 0,
            nowMs: 30,
          ),
          8192,
        );
        expect(
          pairTracker.consume(
            channel: 0,
            cc: OmcHostCcConstants.panMsbCc,
            value7: 64,
            nowMs: 40,
          ),
          isNull,
        );
        expect(
          pairTracker.consume(
            channel: 0,
            cc: OmcHostCcConstants.panLsbCc,
            value7: 1,
            nowMs: 100,
          ),
          isNull,
        );

        // Coalescing flushes finals immediately.
        final coalescer = OmcHostContinuousCoalescer(minIntervalMs: 8);
        expect(
          coalescer.submit(
            domain: OmcHostDomain.mixer,
            slot: 0,
            paramIndex: 0,
            value14: 1000,
            isFinal: false,
            nowMs: 10,
          ),
          1000,
        );
        expect(
          coalescer.submit(
            domain: OmcHostDomain.mixer,
            slot: 0,
            paramIndex: 0,
            value14: 2000,
            isFinal: false,
            nowMs: 12,
          ),
          isNull,
        );
        expect(
          coalescer.submit(
            domain: OmcHostDomain.mixer,
            slot: 0,
            paramIndex: 0,
            value14: 3000,
            isFinal: true,
            nowMs: 14,
          ),
          3000,
        );
        expect(coalescer.drainDue(30), isEmpty);

        // Snapshot stager commits atomically on matching SNAPSHOT_END.
        final stager = OmcHostSnapshotStager();
        expect(
          stager.consume(
            const OmcHostEnvelope(
              sessionId: 5,
              sequence: 0,
              payload: OmcSnapshotBeginPayload(
                revision: 1,
                stripCount: 1,
                scopeFlags: OmcHostSnapshotScope.all,
              ),
            ),
          ),
          isNull,
        );
        stager.consume(
          const OmcHostEnvelope(
            sessionId: 5,
            sequence: 1,
            payload: OmcStripStatePayload(revision: 1, slot: 0, present: false),
          ),
        );
        stager.consume(
          const OmcHostEnvelope(
            sessionId: 5,
            sequence: 2,
            payload: OmcDeltaPayload(
              revision: 1,
              kind: OmcHostDeltaKind.stripField,
              slot: 0,
              fieldOrParam: 0,
              availability: OmcHostValueAvailability.available,
              value14: 9352,
              text: '-6.00',
              units: 'dB',
            ),
          ),
        );
        final committed = stager.consume(
          const OmcHostEnvelope(
            sessionId: 5,
            sequence: 3,
            payload: OmcSnapshotEndPayload(revision: 1, itemCount: 1),
          ),
        );
        expect(committed, isNotNull);
        expect(committed!.strips.length, 1);
        expect(committed.bufferedDeltas.length, 1);

        // Protocol node routing isolation & shared-endpoint address reservation.
        expect(
          isReservedOmcHostAddress(channel: 15, status: 0xB0, data1: 114),
          isTrue,
        );
        expect(
          isReservedOmcHostAddress(channel: 0, status: 0xB0, data1: 74),
          isFalse,
        );

        final laneEvents = <OmcHostLaneEvent>[];
        final feedbackEvents = <OmcHostRouterFeedback>[];
        final genericEvents = <MidiEvent>[];
        final node = OmcHostProtocolNode(
          sourceId: 'net-surface',
          group: 0,
          onLaneEvent: laneEvents.add,
          onFeedback: feedbackEvents.add,
          onGenericEvents: genericEvents.addAll,
        );
        node.execute([
          MidiEvent(
            OmcHostCcFraming.buildCcUmp(OmcHostCcConstants.meterChannel, 1, 99),
            10,
            sourceId: 'net-surface',
          ),
          MidiEvent(
            OmcHostCcFraming.buildPitchBendUmp(0, 9352),
            11,
            sourceId: 'net-surface',
          ),
          MidiEvent(
            OmcHostCcFraming.buildCcUmp(0, 74, 64),
            12,
            sourceId: 'usb-generic',
          ),
        ]);
        expect(feedbackEvents.length, 2);
        expect(feedbackEvents[0], isA<OmcHostMeterFeedback>());
        expect(feedbackEvents[1], isA<OmcHostFaderFeedback>());
        expect(genericEvents.single.sourceId, 'usb-generic');
      },
    );
  });
}
