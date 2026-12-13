// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

/* Live Cubase ES5 smoke driver for OMC-HP v1 Phase 1 protocol verification. */
var api = require('midiremote_api_v1');
var Omc = require('./omc_host_codec_es5');

var driver = api.makeDeviceDriver('PetersDigital', 'OMC-HP-Phase1', 'Peters Digital');
var input = driver.mPorts.makeMidiInput('OMC-HP input');
var output = driver.mPorts.makeMidiOutput('OMC-HP output');
var loopback = driver.makeDetectionUnit().detectPortPair(input, output);
loopback.expectInputNameEquals('OpenMIDIControl Gate 0 (A)');
loopback.expectOutputNameEquals('OpenMIDIControl Gate 0 (A)');

var page = driver.mMapping.makePage('OMC-HP Phase 1');
var host = page.mHostAccess;
var zone = host.mMixConsole.makeMixerBankZone('OMC-HP strips');
zone.excludeInputChannels().excludeOutputChannels();
if (typeof zone.setFollowVisibility === 'function') zone.setFollowVisibility(true);

var strip1 = zone.makeMixerBankChannel();
var strip1Vol = driver.mSurface.makeCustomValueVariable('OMC-HP strip 1 volume');
page.makeValueBinding(strip1Vol, strip1.mValue.mVolume);

var strip1Title = '';
var strip1VolDisplay = '';
strip1.mOnTitleChange = function (device, mapping, title) {
    strip1Title = title || '';
};
strip1.mValue.mVolume.mOnDisplayValueChange = function (device, mapping, text) {
    strip1VolDisplay = text || '';
};

var sessions = [];
var nextSessionId = 1;

function getState(device) {
    for (var i = 0; i < sessions.length; i++) {
        if (sessions[i].device === device) return sessions[i];
    }
    var state = {
        device: device,
        mapping: null,
        controlRx: Omc.makeLaneReceiver(Omc.CONTROL_CHANNEL, 0),
        metadataRx: Omc.makeLaneReceiver(Omc.METADATA_CHANNEL, 0),
        hostSession: Omc.makeHostSession('Cubase OMC-HP Phase1', '16.0.5', 0x1FFF),
        txQueue: [],
        controlMarker: 0,
        metadataMarker: 0,
        txTag3: 0,
        snapshotRevision: 0
    };
    sessions.push(state);
    return state;
}

function sendWord(device, word) {
    output.sendMidi(device, [
        (word >>> 16) & 0xFF,
        (word >>> 8) & 0xFF,
        word & 0xFF
    ]);
}

function queueEnvelope(state, channel, envelopeBytes) {
    var marker = channel === Omc.CONTROL_CHANNEL ? state.controlMarker : state.metadataMarker;
    var encoded = Omc.encodeEnvelopeFrames(envelopeBytes, channel, marker, state.txTag3, 0);
    if (channel === Omc.CONTROL_CHANNEL) {
        state.controlMarker = encoded.nextMarker;
    } else {
        state.metadataMarker = encoded.nextMarker;
    }
    state.txTag3 = (state.txTag3 + 1) & 0x07;
    for (var i = 0; i < encoded.frames.length; i++) {
        state.txQueue.push(encoded.frames[i]);
    }
}

function handleInboundEnvelope(state, channel, envelope) {
    var sessionId, seq, res, rev, id, volNorm, vol14;
    if (envelope.type === Omc.MSG.PING) {
        sendEnvelopeReply(state, Omc.CONTROL_CHANNEL, Omc.MSG.PONG, {
            nonce: envelope.payload.nonce,
            uptimeMs: 1234
        });
        return;
    }
    if (envelope.type === Omc.MSG.SNAPSHOT_REQUEST) {
        sessionId = state.hostSession.sessionId();
        if (sessionId === 0 || envelope.sessionId !== sessionId) return;
        rev = ++state.snapshotRevision;
        id = (state.mapping && typeof strip1.getUniqueIDString === 'function')
            ? (strip1.getUniqueIDString(state.mapping) || '')
            : '';
        volNorm = typeof strip1Vol.getProcessValue === 'function'
            ? strip1Vol.getProcessValue(state.device)
            : 0;
        vol14 = typeof volNorm === 'number' ? Math.round(volNorm * 16383) : 0;

        sendEnvelopeReply(state, Omc.METADATA_CHANNEL, Omc.MSG.SNAPSHOT_BEGIN, {
            revision: rev,
            stripCount: 1,
            scopeFlags: envelope.payload.scopeFlags
        });
        sendEnvelopeReply(state, Omc.METADATA_CHANNEL, Omc.MSG.STRIP_STATE, {
            revision: rev,
            slot: 0,
            present: id.length > 0,
            channelType: 1,
            mixerIndex: 1,
            availabilityMask: 0x07FF,
            flags: 0,
            colorRgba: 0x8FA0B0FF,
            trackId: id,
            title: strip1Title,
            volume14: vol14,
            volumeDisplay: strip1VolDisplay,
            pan14: 8192,
            panDisplay: 'C'
        });
        sendEnvelopeReply(state, Omc.METADATA_CHANNEL, Omc.MSG.SNAPSHOT_END, {
            revision: rev,
            itemCount: 1
        });
        return;
    }
    res = state.hostSession.handleEnvelope(envelope, nextSessionId);
    if (envelope.type === Omc.MSG.HELLO && res.accepted) {
        nextSessionId = (nextSessionId >= 65535) ? 1 : nextSessionId + 1;
    }
    if (res.replyBytes) {
        queueEnvelope(state, Omc.CONTROL_CHANNEL, res.replyBytes);
    }
}

var replySeq = 0;
function sendEnvelopeReply(state, channel, type, payload) {
    var seq = replySeq;
    replySeq = (replySeq + 1) & 0xFFFF;
    var bytes = Omc.encodeEnvelope({
        major: Omc.PROTOCOL_MAJOR,
        minor: Omc.PROTOCOL_MINOR,
        type: type,
        sessionId: state.hostSession.sessionId(),
        sequence: seq,
        fragmentIndex: 0,
        fragmentCount: 1,
        payload: payload
    });
    queueEnvelope(state, channel, bytes);
}

function bindLane(channel) {
    for (var cc = 102; cc <= 117; cc++) {
        (function (controller) {
            var v = driver.mSurface.makeCustomValueVariable('OMC-HP ch' + (channel + 1) + ' cc' + controller);
            v.mMidiBinding.setInputPort(input).bindToControlChange(channel, controller);
            v.mOnProcessValueChange = function (device, normalized) {
                var state = getState(device);
                var rx = channel === Omc.CONTROL_CHANNEL ? state.controlRx : state.metadataRx;
                var val = Math.round(normalized * 127);
                var ev = rx.handleCc(controller, val);
                if (!ev) return;
                if (ev.kind === 'link_ack' || ev.kind === 'link_nack') {
                    sendWord(device, ev.replyUmp);
                } else if (ev.kind === 'envelope') {
                    sendWord(device, ev.ackUmp);
                    handleInboundEnvelope(state, channel, ev.envelope);
                }
            };
        }(cc));
    }
}

bindLane(Omc.CONTROL_CHANNEL);
bindLane(Omc.METADATA_CHANNEL);

driver.mOnActivate = function (device) {
    getState(device);
    console.log('OMC_HP_PHASE1 activate');
};
driver.mOnDeactivate = function (device) {
    sessions = sessions.filter(function (s) { return s.device !== device; });
    console.log('OMC_HP_PHASE1 deactivate');
};
page.mOnActivate = function (device, mapping) {
    getState(device).mapping = mapping;
    console.log('OMC_HP_PHASE1 mapping_activate');
};
page.mOnDeactivate = function (device, mapping) {
    var state = getState(device);
    state.mapping = null;
    state.controlRx.reset();
    state.metadataRx.reset();
    state.txQueue = [];
    console.log('OMC_HP_PHASE1 mapping_deactivate');
};
driver.mOnIdle = function (device) {
    var state = getState(device);
    var count = 0;
    while (state.txQueue.length && count < 4) {
        var frame = state.txQueue.shift();
        for (var i = 0; i < frame.length; i++) {
            sendWord(device, frame[i]);
        }
        count++;
    }
};
