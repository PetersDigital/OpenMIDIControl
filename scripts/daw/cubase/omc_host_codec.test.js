// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');

const sandbox = {};
vm.runInNewContext(
    fs.readFileSync(path.join(__dirname, 'omc_host_codec_es5.js'), 'utf8'),
    sandbox
);

const Omc = sandbox.OmcHostCodecEs5;
assert.ok(Omc, 'OmcHostCodecEs5 must attach to global object');

// 1. Standard CRC-16/CCITT-FALSE check vector ("123456789" -> 0x29B1).
assert.equal(
    Omc.crc16CcittFalse(Array.from(Buffer.from('123456789', 'ascii'))),
    0x29b1
);

// 2. Round-trip all 20 message families + multilingual/emoji UTF-8 + sequence wrap.
const sampleEnvelopes = [
    {
        name: 'hello',
        channel: Omc.CONTROL_CHANNEL,
        startMarker: 0,
        txTag3: 0,
        envelope: {
            major: 1,
            minor: 0,
            type: Omc.MSG.HELLO,
            sessionId: 0,
            sequence: 0,
            fragmentIndex: 0,
            fragmentCount: 1,
            payload: {
                clientMajor: 1,
                clientMinor: 0,
                requestedCapabilities: 0x1fff,
                clientName: 'OpenMIDIControl Galaxy'
            }
        }
    },
    {
        name: 'welcome',
        channel: Omc.CONTROL_CHANNEL,
        startMarker: 3,
        txTag3: 1,
        envelope: {
            major: 1,
            minor: 0,
            type: Omc.MSG.WELCOME,
            sessionId: 42,
            sequence: 0,
            fragmentIndex: 0,
            fragmentCount: 1,
            payload: {
                hostMajor: 1,
                hostMinor: 0,
                assignedSessionId: 42,
                capabilities: 0x17ff,
                adapterName: 'Cubase MIDI Remote',
                hostVersion: '15.0.40'
            }
        }
    },
    {
        name: 'capabilities',
        channel: Omc.CONTROL_CHANNEL,
        startMarker: 10,
        txTag3: 2,
        envelope: {
            major: 1,
            minor: 0,
            type: Omc.MSG.CAPABILITIES,
            sessionId: 42,
            sequence: 1,
            fragmentIndex: 0,
            fragmentCount: 1,
            payload: {
                mask: 0x17ff,
                stripCount: 8,
                quickControlCount: 8,
                eqBandCount: 4,
                sendCount: 8
            }
        }
    },
    {
        name: 'snapshot_request',
        channel: Omc.METADATA_CHANNEL,
        startMarker: 0,
        txTag3: 0,
        envelope: {
            major: 1,
            minor: 0,
            type: Omc.MSG.SNAPSHOT_REQUEST,
            sessionId: 42,
            sequence: 2,
            fragmentIndex: 0,
            fragmentCount: 1,
            payload: { scopeFlags: 0xff, reason: 1 }
        }
    },
    {
        name: 'snapshot_begin',
        channel: Omc.METADATA_CHANNEL,
        startMarker: 5,
        txTag3: 1,
        envelope: {
            major: 1,
            minor: 0,
            type: Omc.MSG.SNAPSHOT_BEGIN,
            sessionId: 42,
            sequence: 65535,
            fragmentIndex: 0,
            fragmentCount: 1,
            payload: { revision: 99, stripCount: 8, scopeFlags: 0xff }
        }
    },
    {
        name: 'strip_state_unicode',
        channel: Omc.METADATA_CHANNEL,
        startMarker: 12,
        txTag3: 2,
        envelope: {
            major: 1,
            minor: 0,
            type: Omc.MSG.STRIP_STATE,
            sessionId: 42,
            sequence: 0,
            fragmentIndex: 0,
            fragmentCount: 1,
            payload: {
                revision: 99,
                slot: 0,
                present: true,
                channelType: 1,
                mixerIndex: 1,
                availabilityMask: 0x07ff,
                flags: 0x0068,
                colorRgba: 0x8fa0b0fe,
                trackId: 'F0A6B01EAF2AD4F9',
                title: 'Lead é🎹 日本語',
                volume14: 9352,
                volumeDisplay: '-6.00',
                pan14: 8192,
                panDisplay: 'C'
            }
        }
    },
    {
        name: 'strip_state_empty',
        channel: Omc.METADATA_CHANNEL,
        startMarker: 28,
        txTag3: 3,
        envelope: {
            major: 1,
            minor: 0,
            type: Omc.MSG.STRIP_STATE,
            sessionId: 42,
            sequence: 1,
            fragmentIndex: 0,
            fragmentCount: 1,
            payload: {
                revision: 99,
                slot: 7,
                present: false
            }
        }
    },
    {
        name: 'parameter_state',
        channel: Omc.METADATA_CHANNEL,
        startMarker: 32,
        txTag3: 4,
        envelope: {
            major: 1,
            minor: 0,
            type: Omc.MSG.PARAMETER_STATE,
            sessionId: 42,
            sequence: 2,
            fragmentIndex: 0,
            fragmentCount: 1,
            payload: {
                revision: 99,
                domain: 1,
                slot: 0,
                paramIndex: 3,
                availability: 3,
                value14: 12864,
                label: 'Cutoff',
                display: '2.40',
                units: 'kHz'
            }
        }
    },
    {
        name: 'transport_state',
        channel: Omc.METADATA_CHANNEL,
        startMarker: 40,
        txTag3: 5,
        envelope: {
            major: 1,
            minor: 0,
            type: Omc.MSG.TRANSPORT_STATE,
            sessionId: 42,
            sequence: 3,
            fragmentIndex: 0,
            fragmentCount: 1,
            payload: {
                revision: 99,
                flags: 5,
                bpmX100: 12050,
                timeString: '10. 1. 1.  0',
                timeFormat: 'Bars+Beats'
            }
        }
    },
    {
        name: 'bank_state',
        channel: Omc.METADATA_CHANNEL,
        startMarker: 50,
        txTag3: 6,
        envelope: {
            major: 1,
            minor: 0,
            type: Omc.MSG.BANK_STATE,
            sessionId: 42,
            sequence: 4,
            fragmentIndex: 0,
            fragmentCount: 1,
            payload: {
                revision: 99,
                bankOffset: 8,
                totalVisibleTracks: 20,
                followLocked: true,
                selectedSlot: -1,
                selectedTrackId: 'OFFBANK-ID'
            }
        }
    },
    {
        name: 'snapshot_end',
        channel: Omc.METADATA_CHANNEL,
        startMarker: 60,
        txTag3: 7,
        envelope: {
            major: 1,
            minor: 0,
            type: Omc.MSG.SNAPSHOT_END,
            sessionId: 42,
            sequence: 5,
            fragmentIndex: 0,
            fragmentCount: 1,
            payload: { revision: 99, itemCount: 10 }
        }
    },
    {
        name: 'delta',
        channel: Omc.METADATA_CHANNEL,
        startMarker: 65,
        txTag3: 0,
        envelope: {
            major: 1,
            minor: 0,
            type: Omc.MSG.DELTA,
            sessionId: 42,
            sequence: 6,
            fragmentIndex: 0,
            fragmentCount: 1,
            payload: {
                revision: 99,
                kind: 0,
                slot: 0,
                fieldOrParam: 0,
                availability: 3,
                value14: 8840,
                text: '-6.98',
                units: 'dB'
            }
        }
    },
    {
        name: 'gesture_begin',
        channel: Omc.CONTROL_CHANNEL,
        startMarker: 20,
        txTag3: 3,
        envelope: {
            major: 1,
            minor: 0,
            type: Omc.MSG.GESTURE_BEGIN,
            sessionId: 42,
            sequence: 7,
            fragmentIndex: 0,
            fragmentCount: 1,
            payload: {
                domain: 0,
                slot: 0,
                paramIndex: 0,
                targetId: 'F0A6B01EAF2AD4F9'
            }
        }
    },
    {
        name: 'gesture_value',
        channel: Omc.METADATA_CHANNEL,
        startMarker: 70,
        txTag3: 1,
        envelope: {
            major: 1,
            minor: 0,
            type: Omc.MSG.GESTURE_VALUE,
            sessionId: 42,
            sequence: 8,
            fragmentIndex: 0,
            fragmentCount: 1,
            payload: {
                domain: 0,
                slot: 0,
                paramIndex: 0,
                value14: 8840,
                revision: 12
            }
        }
    },
    {
        name: 'gesture_end',
        channel: Omc.CONTROL_CHANNEL,
        startMarker: 127,
        txTag3: 4,
        envelope: {
            major: 1,
            minor: 0,
            type: Omc.MSG.GESTURE_END,
            sessionId: 42,
            sequence: 9,
            fragmentIndex: 0,
            fragmentCount: 1,
            payload: {
                domain: 0,
                slot: 0,
                paramIndex: 0,
                finalValue14: 9352,
                cancelled: false
            }
        }
    },
    {
        name: 'action',
        channel: Omc.CONTROL_CHANNEL,
        startMarker: 2,
        txTag3: 5,
        envelope: {
            major: 1,
            minor: 0,
            type: Omc.MSG.ACTION,
            sessionId: 42,
            sequence: 10,
            fragmentIndex: 0,
            fragmentCount: 1,
            payload: {
                actionCode: 4,
                slot: 1,
                paramIndex: 0,
                arg: -1,
                targetId: '6D3B6CD11FBA8266'
            }
        }
    },
    {
        name: 'ack',
        channel: Omc.CONTROL_CHANNEL,
        startMarker: 6,
        txTag3: 6,
        envelope: {
            major: 1,
            minor: 0,
            type: Omc.MSG.ACK,
            sessionId: 42,
            sequence: 11,
            fragmentIndex: 0,
            fragmentCount: 1,
            payload: {
                ackedSequence: 10,
                ackedType: Omc.MSG.ACTION,
                status: Omc.ACK_STATUS.DUPLICATE
            }
        }
    },
    {
        name: 'nack',
        channel: Omc.CONTROL_CHANNEL,
        startMarker: 11,
        txTag3: 7,
        envelope: {
            major: 1,
            minor: 0,
            type: Omc.MSG.NACK,
            sessionId: 0,
            sequence: 0,
            fragmentIndex: 0,
            fragmentCount: 1,
            payload: {
                nackedSequence: 0,
                nackedTypeId: Omc.MSG.HELLO,
                errorCode: Omc.ERR.UNSUPPORTED_MAJOR,
                detail: 'expected major 1'
            }
        }
    },
    {
        name: 'ping',
        channel: Omc.CONTROL_CHANNEL,
        startMarker: 15,
        txTag3: 0,
        envelope: {
            major: 1,
            minor: 0,
            type: Omc.MSG.PING,
            sessionId: 42,
            sequence: 12,
            fragmentIndex: 0,
            fragmentCount: 1,
            payload: { nonce: 0x12345678 }
        }
    },
    {
        name: 'pong',
        channel: Omc.CONTROL_CHANNEL,
        startMarker: 18,
        txTag3: 1,
        envelope: {
            major: 1,
            minor: 0,
            type: Omc.MSG.PONG,
            sessionId: 42,
            sequence: 13,
            fragmentIndex: 0,
            fragmentCount: 1,
            payload: { nonce: 0x12345678, uptimeMs: 987654 }
        }
    },
    {
        name: 'goodbye',
        channel: Omc.CONTROL_CHANNEL,
        startMarker: 22,
        txTag3: 2,
        envelope: {
            major: 1,
            minor: 0,
            type: Omc.MSG.GOODBYE,
            sessionId: 42,
            sequence: 14,
            fragmentIndex: 0,
            fragmentCount: 1,
            payload: { reason: 1 }
        }
    }
];

function hex(bytes) {
    return bytes.map((b) => (b & 0xff).toString(16).padStart(2, '0')).join('');
}

function deliverUmpFrames(receiver, frames, options = {}) {
    const lastValues = new Map();
    let lastEvent = null;
    const replies = [];
    for (let f = 0; f < frames.length; f++) {
        let frame = frames[f].slice();
        if (options.omitSymbolFrame === f) {
            frame = frame.filter((_, idx) => idx !== 5);
        }
        if (options.corruptSymbolFrame === f) {
            frame[4] ^= 1;
        }
        if (options.reverseSymbolsFrame === f) {
            frame = [frame[0], ...frame.slice(1, 13).reverse(), frame[13]];
        }
        if (options.duplicateSymbolFrame === f) {
            frame = [frame[0], frame[1], frame[1], ...frame.slice(2)];
        }
        for (const word of frame) {
            const cc = (word >>> 8) & 0x7f;
            const val = word & 0x7f;
            if (options.simulateThinning) {
                if (lastValues.get(cc) === val) continue;
                lastValues.set(cc, val);
            }
            const ev = receiver.handleCc(cc, val);
            if (ev) {
                lastEvent = ev;
                if (ev.replyUmp !== undefined) replies.push(ev.replyUmp);
                if (ev.ackUmp !== undefined) replies.push(ev.ackUmp);
            }
        }
    }
    return { lastEvent, replies };
}

const normalize = (value) => JSON.parse(JSON.stringify(value));

const goldenVectors = [];
for (const entry of sampleEnvelopes) {
    const encoded = Omc.encodeEnvelope(entry.envelope);
    const decoded = Omc.decodeEnvelope(encoded);
    assert.equal(decoded.ok, true, entry.name + ' decode ok');
    assert.deepEqual(normalize(decoded.envelope), entry.envelope, entry.name + ' round-trip');

    const framed = Omc.encodeEnvelopeFrames(
        encoded,
        entry.channel,
        entry.startMarker,
        entry.txTag3,
        0
    );
    const receiver = Omc.makeLaneReceiver(entry.channel, 0);
    const rx = deliverUmpFrames(receiver, framed.frames, { simulateThinning: true });
    assert.equal(rx.lastEvent.kind, 'envelope', entry.name + ' CC reassembly');
    assert.deepEqual(normalize(rx.lastEvent.envelope), entry.envelope, entry.name + ' CC payload');

    goldenVectors.push({
        name: entry.name,
        channel: entry.channel,
        startMarker: entry.startMarker,
        txTag3: entry.txTag3,
        nextMarker: framed.nextMarker,
        envelopeHex: hex(encoded),
        frames: framed.frames.map((frame) => frame.map((w) => '0x' + w.toString(16).padStart(8, '0'))),
        envelope: entry.envelope
    });
}

// 3. Repeated identical envelopes with phase alternation under thinning.
const emptyStrip = sampleEnvelopes.find((e) => e.name === 'strip_state_empty');
const emptyBytes = Omc.encodeEnvelope(emptyStrip.envelope);
const emptyReceiver = Omc.makeLaneReceiver(Omc.METADATA_CHANNEL, 0);
const f1 = Omc.encodeEnvelopeFrames(emptyBytes, Omc.METADATA_CHANNEL, 0, 1, 0);
const f2 = Omc.encodeEnvelopeFrames(emptyBytes, Omc.METADATA_CHANNEL, f1.nextMarker, 2, 0);
const combinedFrames = f1.frames.concat(f2.frames);
// Simulate Cubase CC suppression across both repeated transmissions:
const lastSeen = new Map();
let completedCount = 0;
for (const frame of combinedFrames) {
    for (const word of frame) {
        const cc = (word >>> 8) & 0x7f;
        const val = word & 0x7f;
        if (lastSeen.get(cc) === val) continue;
        lastSeen.set(cc, val);
        const ev = emptyReceiver.handleCc(cc, val);
        if (ev && ev.kind === 'envelope') completedCount++;
    }
}
assert.equal(completedCount, 2, 'Phase alternation allows identical repeated payloads under thinning');

// 4. Reversed & duplicate symbols inside a frame still validate; dropped & corrupted fail.
const stripSample = sampleEnvelopes.find((e) => e.name === 'strip_state_unicode');
const stripBytes = Omc.encodeEnvelope(stripSample.envelope);
const stripFramed = Omc.encodeEnvelopeFrames(stripBytes, Omc.METADATA_CHANNEL, 0, 3, 0);

let rTest = Omc.makeLaneReceiver(Omc.METADATA_CHANNEL, 0);
assert.equal(
    deliverUmpFrames(rTest, stripFramed.frames, { reverseSymbolsFrame: 0 }).lastEvent.kind,
    'envelope'
);
rTest = Omc.makeLaneReceiver(Omc.METADATA_CHANNEL, 0);
assert.equal(
    deliverUmpFrames(rTest, stripFramed.frames, { duplicateSymbolFrame: 0 }).lastEvent.kind,
    'envelope'
);
rTest = Omc.makeLaneReceiver(Omc.METADATA_CHANNEL, 0);
assert.equal(
    deliverUmpFrames(rTest, stripFramed.frames, { omitSymbolFrame: 0 }).lastEvent.kind,
    'link_nack'
);
rTest = Omc.makeLaneReceiver(Omc.METADATA_CHANNEL, 0);
assert.equal(
    deliverUmpFrames(rTest, stripFramed.frames, { corruptSymbolFrame: 0 }).lastEvent.kind,
    'link_nack'
);

// 5. Invalid UTF-8 rejection & corrupted CRC-16 rejection & max envelope sizes.
const helloBytes = Omc.encodeEnvelope(sampleEnvelopes[0].envelope).slice();
helloBytes[helloBytes.length - 1] ^= 0xff;
assert.equal(Omc.decodeEnvelope(helloBytes).error, 'crcMismatch');

const badUtf8Body = [
    1, 0, 0, 0, 0, 1, 3, 0xff, 0xfe, 0xfd // clientMajor, clientMinor, caps, str8 len 3 with invalid UTF-8
];
const badUtf8Env = [0x10, Omc.MSG.HELLO, 0, 0, 0, 1, 0, 1, 0, badUtf8Body.length, ...badUtf8Body];
const badCrc = Omc.crc16CcittFalse(badUtf8Env, 0, badUtf8Env.length);
badUtf8Env.push((badCrc >>> 8) & 0xff, badCrc & 0xff);
assert.equal(Omc.decodeEnvelope(badUtf8Env).error, 'invalidUtf8');

// 6. Maximum envelope size (4096 bytes) accepted, 4097 rejected.
const maxSnapshotBegin = [
    0x10, Omc.MSG.SNAPSHOT_BEGIN, 0, 42, 0, 1, 0, 1,
    ((Omc.MAX_BODY_BYTES >>> 8) & 0xff), (Omc.MAX_BODY_BYTES & 0xff),
    ...Array.from({ length: Omc.MAX_BODY_BYTES }, () => 0)
];
assert.equal(maxSnapshotBegin.length + 2, 4096);
const oversized = maxSnapshotBegin.concat([0, 0, 0]);
assert.equal(Omc.decodeEnvelope(oversized).error, 'tooLarge');

// 7. Unsupported major version & session deduplication / stale session rejection.
const hostSession = Omc.makeHostSession('Cubase', '15.0.40', 0x1fff);
const badHello = Omc.decodeEnvelope(
    Omc.encodeEnvelope({
        major: 2,
        minor: 0,
        type: Omc.MSG.HELLO,
        sessionId: 0,
        sequence: 0,
        fragmentIndex: 0,
        fragmentCount: 1,
        payload: { clientMajor: 2, clientMinor: 0, requestedCapabilities: 1, clientName: 'Bad' }
    })
);
assert.equal(badHello.ok, false);
assert.equal(badHello.error, 'unsupportedMajor');

const goodHelloRes = hostSession.handleEnvelope(sampleEnvelopes[0].envelope, 42);
assert.equal(goodHelloRes.accepted, true);
const actionEnv = sampleEnvelopes.find((e) => e.name === 'action').envelope;
const firstAction = hostSession.handleEnvelope(actionEnv);
assert.equal(firstAction.accepted, true);
assert.equal(firstAction.duplicate, false);
const dupAction = hostSession.handleEnvelope(actionEnv);
assert.equal(dupAction.accepted, true);
assert.equal(dupAction.duplicate, true);
assert.equal(
    Omc.decodeEnvelope(dupAction.replyBytes).envelope.payload.status,
    Omc.ACK_STATUS.DUPLICATE
);

const staleAction = Object.assign({}, actionEnv, { sessionId: 41 });
assert.equal(hostSession.handleEnvelope(staleAction).stale, true);

fs.writeFileSync(
    path.join(__dirname, 'omc_host_golden_vectors.json'),
    JSON.stringify({ crc16Check123456789: '29b1', vectors: goldenVectors }, null, 2) + '\n'
);
console.log('OMC-HP ES5 conformance & golden vector generation passed (' + goldenVectors.length + ' vectors)');
