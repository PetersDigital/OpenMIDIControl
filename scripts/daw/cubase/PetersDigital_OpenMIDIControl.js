// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

/*
 * Production Cubase / Nuendo MIDI Remote ES5 Driver for OpenMIDIControl (OMC-HP v1.0)
 * Targets Cubase 14/15/16+ via midiremote_api_v1 using pure ES5 syntax.
 */

var api = require('midiremote_api_v1');
var Omc = require('./omc_host_codec_es5');

var DRIVER_VERSION = '0.7.0';
var ADAPTER_NAME = 'OpenMIDIControl Cubase';

var METER_CHANNEL = 13;
var SEND_CHANNEL = 12;
var EQ_CHANNEL = 11;
var QC_CHANNEL = 10;
var TRANSPORT_CHANNEL = 9;
var MASTER_CHANNEL = 8;
var STRIP_COUNT = 8;
var TOTAL_SLOTS = 9;
var QC_COUNT = 8;
var EQ_BAND_COUNT = 4;
var EQ_BYPASS_SLOT = 4;
var SEND_COUNT = 8;
var PAN_MSB_CC = 10;
var PAN_LSB_CC = 42;
var METER_MIN_INTERVAL_MS = 33; // ~30 Hz cap
var GESTURE_LEASE_MS = 30000;
var BASE_SNAPSHOT_ITEM_COUNT = 11; // 9 strips + bank + transport
var MAX_FRAMES_PER_IDLE = 4;

var PARAM_AVAIL = {
    UNKNOWN: 0,
    UNAVAILABLE: 1,
    DISABLED: 2,
    AVAILABLE: 3
};

var DOMAIN = {
    MIXER: 0,
    QUICK_CONTROL: 1,
    EQ: 2,
    SEND: 3
};

var ACTION_CODE = {
    CLIP_RESET: 1,
    TOGGLE_FOLLOW_LOCK: 2,
    FIRST_BANK_RESET: 3,
    BANK_PREV: 4,
    BANK_NEXT: 5,
    CHANNEL_LEFT: 6,
    CHANNEL_RIGHT: 7
};

var STRIP_BUTTON = {
    RECORD_ARM: 0,
    SOLO: 1,
    MUTE: 2,
    SELECT: 3,
    MONITOR: 4,
    LISTEN: 5,
    EDITOR: 6,
    INSTRUMENT: 7,
    VPOT_PRESS: 8
};

var TRANSPORT_ACTION = {
    PLAY: 0,
    STOP: 1,
    RECORD: 2,
    CYCLE: 3,
    REWIND: 4,
    FAST_FORWARD: 5,
    BANK_LEFT: 6,
    BANK_RIGHT: 7,
    UP: 8,
    LEFT: 9,
    RIGHT: 10,
    DOWN: 11,
    CHANNEL_LEFT: 12,
    CHANNEL_RIGHT: 13
};

var CHANNEL_TYPE_MAP = {
    Audio: 1,
    Instrument: 2,
    Sampler: 3,
    MIDI: 4,
    Group: 5,
    FX: 6,
    Output: 7
};

var STRIP_FLAG = {
    MUTE: 1 << 0,
    SOLO: 1 << 1,
    RECORD: 1 << 2,
    MONITOR: 1 << 3,
    LISTEN: 1 << 4,
    SELECTED: 1 << 5,
    AUTOMATION_READ: 1 << 6,
    AUTOMATION_WRITE: 1 << 7,
    CLIP: 1 << 8,
    EDITOR_OPEN: 1 << 9,
    INSTRUMENT_OPEN: 1 << 10
};

var TRANSPORT_FLAG = {
    PLAYING: 1 << 0,
    RECORDING: 1 << 1,
    CYCLE: 1 << 2,
    METRONOME: 1 << 3
};

var CAPABILITIES_MASK = 0x1FFF;

var driver = api.makeDeviceDriver('PetersDigital', 'OpenMIDIControl', 'Peters Digital');
var input = driver.mPorts.makeMidiInput('OMC-HP input');
var output = driver.mPorts.makeMidiOutput('OMC-HP output');

function registerDetectionRules() {
    var detection = driver.makeDetectionUnit();
    // Explicit named bidirectional endpoint rules only (never match generic USB MIDI or Gate 0 loopback).
    var numberedSurface = detection.detectPortPair(input, output);
    if (typeof numberedSurface.expectInputNameContains === 'function' &&
        typeof numberedSurface.expectOutputNameContains === 'function') {
        numberedSurface.expectInputNameContains('OpenMIDIControl Surface');
        numberedSurface.expectOutputNameContains('OpenMIDIControl Surface');
    } else {
        numberedSurface.expectInputNameEquals('OpenMIDIControl Surface');
        numberedSurface.expectOutputNameEquals('OpenMIDIControl Surface');
    }

    var prefixedSurface = detection.detectPortPair(input, output);
    if (typeof prefixedSurface.expectInputNameContains === 'function' &&
        typeof prefixedSurface.expectOutputNameContains === 'function') {
        prefixedSurface.expectInputNameContains('OpenMIDIControl-');
        prefixedSurface.expectOutputNameContains('OpenMIDIControl-');
    }
}
registerDetectionRules();

var page = driver.mMapping.makePage('OpenMIDIControl');
var host = page.mHostAccess;

var bankZone = host.mMixConsole.makeMixerBankZone('OpenMIDIControl Bank');
if (typeof bankZone.excludeInputChannels === 'function') {
    bankZone.excludeInputChannels();
}
if (typeof bankZone.excludeOutputChannels === 'function') {
    bankZone.excludeOutputChannels();
}
if (typeof bankZone.setFollowVisibility === 'function') {
    bankZone.setFollowVisibility(true);
}

var masterZone = host.mMixConsole.makeMixerBankZone('OpenMIDIControl Master');
if (typeof masterZone.includeOutputChannels === 'function') {
    masterZone.includeOutputChannels();
}

var selectedHostChannel = host.mTrackSelection ? host.mTrackSelection.mMixerChannel : null;
var timeDisplay = host.mTransport ? host.mTransport.mTimeDisplay : null;

var slots = [];
var extParamDefs = [];
var extParamDefsByKey = {};
var sessions = [];
var nextSessionId = 1;

function safeCall(target, method, args) {
    if (!target || typeof target[method] !== 'function') return null;
    try {
        return target[method].apply(target, args || []);
    } catch (e) {
        return null;
    }
}

function nowMs() {
    return new Date().getTime();
}

function clamp14(v) {
    var n = Math.round(v);
    if (n < 0) return 0;
    if (n > 16383) return 16383;
    return n;
}

function normalizeTo14(normalized) {
    if (typeof normalized !== 'number' || !isFinite(normalized)) return 0;
    return clamp14(normalized * 16383);
}

function normalizeTo7(normalized) {
    if (typeof normalized !== 'number' || !isFinite(normalized)) return 0;
    var n = Math.round(normalized * 127);
    if (n < 0) return 0;
    if (n > 127) return 127;
    return n;
}

function rgbaToUint32(r, g, b, a, active) {
    if (active === false) return 0x8FA0B0FF;
    function toByte(v, fallback) {
        if (typeof v !== 'number' || !isFinite(v)) return fallback;
        var scaled = v <= 1 ? Math.round(v * 255) : Math.round(v);
        if (scaled < 0) return 0;
        if (scaled > 255) return 255;
        return scaled;
    }
    var r8 = toByte(r, 143);
    var g8 = toByte(g, 160);
    var b8 = toByte(b, 176);
    var a8 = toByte(a, 255);
    return (((r8 & 0xFF) << 24) | ((g8 & 0xFF) << 16) | ((b8 & 0xFF) << 8) | (a8 & 0xFF)) >>> 0;
}

function createEmptyCacheSlot(slotIndex) {
    return {
        slot: slotIndex,
        trackId: '',
        title: '',
        channelType: 0,
        mixerIndex: -1,
        colorRgba: 0x8FA0B0FF,
        volume14: 0,
        volumeDisplay: '',
        pan14: 8192,
        panDisplay: '',
        mute: false,
        solo: false,
        record: false,
        monitor: false,
        listen: false,
        selected: false,
        read: false,
        write: false,
        clip: false,
        editor: false,
        instrument: false,
        meter7: 0,
        dirtyMeter: false,
        dirtyClip: false,
        dirtyVolumeDelta: false,
        dirtyPanDelta: false,
        lastVolumeMoveMs: 0,
        lastPanMoveMs: 0
    };
}

function makeDeviceState(device) {
    var slotCaches = [];
    var i;
    for (i = 0; i < TOTAL_SLOTS; i++) {
        slotCaches.push(createEmptyCacheSlot(i));
    }
    return {
        device: device,
        mapping: null,
        controlRx: Omc.makeLaneReceiver(Omc.CONTROL_CHANNEL, 0),
        metadataRx: Omc.makeLaneReceiver(Omc.METADATA_CHANNEL, 0),
        hostSession: Omc.makeHostSession(ADAPTER_NAME, DRIVER_VERSION, CAPABILITIES_MASK),
        txControlQueue: [],
        txLiveMetaQueue: [],
        txMetadataQueue: [],
        controlMarker: 0,
        metadataMarker: 0,
        txTag3: 0,
        seq: 0,
        revision: 0,
        lastMeterTxMs: 0,
        slots: slotCaches,
        extParams: {},
        extMsb: { 10: {}, 11: {}, 12: {} },
        extLsb: { 10: {}, 11: {}, 12: {} },
        panMsb: [null, null, null, null, null, null, null, null, null],
        panLsb: [0, 0, 0, 0, 0, 0, 0, 0, 0],
        heldTouches: {},
        remoteWriteGuardUntilMs: {},
        pendingBankAction: null,
        pendingSnapshotDelayIdles: 0,
        pendingSnapshotScopeFlags: 0xFF,
        lastExtSnapshotTrackId: '',
        activeSnapshot: null,
        bank: {
            bankOffset: 0,
            totalVisibleTracks: 0,
            followLocked: false,
            selectedSlot: -1,
            selectedTrackId: ''
        },
        transport: {
            playing: false,
            recording: false,
            cycle: false,
            metronome: false,
            bpmX100: 12000,
            timeString: '1.1.1.0',
            timeFormat: 'bars'
        },
        dirtyTransport: false,
        dirtyBank: false,
        dirtySnapshotRestart: false
    };
}

function getState(device) {
    for (var i = 0; i < sessions.length; i++) {
        if (sessions[i].device === device) return sessions[i];
    }
    var state = makeDeviceState(device);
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

function sendPitchBend(device, channel, value14) {
    var clamped = clamp14(value14);
    var lsb = clamped & 0x7F;
    var msb = (clamped >>> 7) & 0x7F;
    output.sendMidi(device, [0xE0 | (channel & 0x0F), lsb, msb]);
}

function sendCc(device, channel, cc, value7) {
    output.sendMidi(device, [0xB0 | (channel & 0x0F), cc & 0x7F, value7 & 0x7F]);
}

function nextSequence(state) {
    var s = state.seq;
    state.seq = (state.seq + 1) & 0xFFFF;
    return s;
}

function queueEnvelope(state, channel, envelopeBytes, isLivePriority) {
    var isControl = channel === Omc.CONTROL_CHANNEL;
    var marker = isControl ? state.controlMarker : state.metadataMarker;
    var encoded = Omc.encodeEnvelopeFrames(envelopeBytes, channel, marker, state.txTag3, 0);
    if (isControl) {
        state.controlMarker = encoded.nextMarker;
    } else {
        state.metadataMarker = encoded.nextMarker;
    }
    state.txTag3 = (state.txTag3 + 1) & 0x07;
    var targetQueue = isControl
        ? state.txControlQueue
        : (isLivePriority ? state.txLiveMetaQueue : state.txMetadataQueue);
    for (var i = 0; i < encoded.frames.length; i++) {
        targetQueue.push(encoded.frames[i]);
    }
}

function sendEnvelope(state, channel, type, payload, isLivePriority) {
    var sessionId = state.hostSession.sessionId();
    var bytes = Omc.encodeEnvelope({
        major: Omc.PROTOCOL_MAJOR,
        minor: Omc.PROTOCOL_MINOR,
        type: type,
        sessionId: sessionId,
        sequence: nextSequence(state),
        fragmentIndex: 0,
        fragmentCount: 1,
        payload: payload
    });
    queueEnvelope(state, channel, bytes, isLivePriority);
}

function buildStripDescriptor(channel, key, isMaster) {
    var access = host && typeof host.makeDirectAccess === 'function'
        ? safeCall(host, 'makeDirectAccess', [channel])
        : null;
    var values = channel.mValue;
    var fields = {
        volume: 'mVolume',
        pan: 'mPan',
        mute: 'mMute',
        solo: 'mSolo',
        record: 'mRecordEnable',
        monitor: 'mMonitorEnable',
        listen: 'mListen',
        selected: 'mSelected',
        read: 'mAutomationRead',
        write: 'mAutomationWrite',
        meter: 'mVUMeter',
        clip: 'mVUMeterClip',
        editor: 'mEditorOpen',
        instrument: 'mInstrumentOpen'
    };
    var surfaces = {};
    var slotIndex = isMaster ? MASTER_CHANNEL : Number(key);
    var availabilityMask = 0;

    function bitForField(name) {
        if (name === 'volume' || name === 'mute') return STRIP_FLAG.MUTE;
        if (name === 'solo') return STRIP_FLAG.SOLO;
        if (name === 'record') return STRIP_FLAG.RECORD;
        if (name === 'monitor') return STRIP_FLAG.MONITOR;
        if (name === 'listen') return STRIP_FLAG.LISTEN;
        if (name === 'selected') return STRIP_FLAG.SELECTED;
        if (name === 'read') return STRIP_FLAG.AUTOMATION_READ;
        if (name === 'write') return STRIP_FLAG.AUTOMATION_WRITE;
        if (name === 'clip') return STRIP_FLAG.CLIP;
        if (name === 'editor') return STRIP_FLAG.EDITOR_OPEN;
        if (name === 'instrument') return STRIP_FLAG.INSTRUMENT_OPEN;
        return 0;
    }

    channel.mOnTitleChange = function (device, mapping, title) {
        var state = getState(device);
        var cache = state.slots[slotIndex];
        cache.title = title || '';
        refreshSlotMetadata(state, mapping, slotIndex);
        emitBankOrRestartSnapshot(state);
    };

    channel.mOnColorChange = function (device, mapping, r, g, b, a, active) {
        var state = getState(device);
        state.slots[slotIndex].colorRgba = rgbaToUint32(r, g, b, a, active);
    };

    var fieldNames = Object.keys(fields);
    for (var i = 0; i < fieldNames.length; i++) {
        (function (field) {
            var valObj = values ? values[fields[field]] : null;
            if (!valObj) return;
            availabilityMask |= bitForField(field);
            var surface = driver.mSurface.makeCustomValueVariable(
                'OMC Strip ' + slotIndex + ' ' + field
            );
            surfaces[field] = surface;
            page.makeValueBinding(surface, valObj);

            valObj.mOnProcessValueChange = function (device, mapping, normalized) {
                var state = getState(device);
                var cache = state.slots[slotIndex];
                if (field === 'volume') {
                    cache.volume14 = normalizeTo14(normalized);
                    cache.lastVolumeMoveMs = nowMs();
                    if (state.hostSession.sessionId() !== 0 &&
                        !isEchoGuarded(state, DOMAIN.MIXER, slotIndex, 0, nowMs())) {
                        sendPitchBend(device, slotIndex, cache.volume14);
                    }
                } else if (field === 'pan') {
                    cache.pan14 = normalizeTo14(normalized);
                    cache.lastPanMoveMs = nowMs();
                    if (state.hostSession.sessionId() !== 0 &&
                        !isEchoGuarded(state, DOMAIN.MIXER, slotIndex, 1, nowMs())) {
                        sendCc(device, slotIndex, PAN_MSB_CC, (cache.pan14 >>> 7) & 0x7F);
                        sendCc(device, slotIndex, PAN_LSB_CC, cache.pan14 & 0x7F);
                    }
                } else if (field === 'meter') {
                    cache.meter7 = normalizeTo7(normalized);
                    cache.dirtyMeter = true;
                } else if (field === 'clip') {
                    var nextClip = normalized >= 0.5;
                    if (cache.clip !== nextClip) {
                        cache.clip = nextClip;
                        cache.dirtyClip = true;
                    }
                } else {
                    var boolVal = normalized >= 0.5;
                    if (cache[field] !== boolVal) {
                        cache[field] = boolVal;
                        if (field === 'selected' && boolVal) {
                            updateBankState(state, mapping);
                        }
                        if (state.hostSession.sessionId() !== 0 && !state.activeSnapshot) {
                            var flagCode = flagFieldIndex(field);
                            if (flagCode >= 0) {
                                emitStripFieldDelta(state, slotIndex, flagCode, 3, boolVal ? 1 : 0, '');
                            }
                        }
                    }
                }
            };

            valObj.mOnDisplayValueChange = function (device, mapping, text) {
                var state = getState(device);
                var cache = state.slots[slotIndex];
                if (field === 'volume') {
                    cache.volumeDisplay = text || '';
                    if (state.hostSession.sessionId() !== 0 && !state.activeSnapshot &&
                        !isEchoGuarded(state, DOMAIN.MIXER, slotIndex, 0, nowMs())) {
                        cache.dirtyVolumeDelta = true;
                    }
                } else if (field === 'pan') {
                    // Preserve host's actual 'Off'/'C'/pan strings verbatim without fabricating values.
                    cache.panDisplay = text == null ? '' : String(text);
                    if (state.hostSession.sessionId() !== 0 && !state.activeSnapshot &&
                        !isEchoGuarded(state, DOMAIN.MIXER, slotIndex, 1, nowMs())) {
                        cache.dirtyPanDelta = true;
                    }
                }
            };
        }(fieldNames[i]));
    }

    return {
        slot: slotIndex,
        channel: channel,
        access: access,
        surfaces: surfaces,
        availabilityMask: availabilityMask
    };
}

function flagFieldIndex(field) {
    if (field === 'mute') return 2;
    if (field === 'solo') return 3;
    if (field === 'record') return 4;
    if (field === 'monitor') return 5;
    if (field === 'listen') return 6;
    if (field === 'selected') return 7;
    if (field === 'read') return 8;
    if (field === 'write') return 9;
    if (field === 'editor') return 10;
    if (field === 'instrument') return 11;
    return -1;
}

for (var sIdx = 0; sIdx < STRIP_COUNT; sIdx++) {
    slots.push(buildStripDescriptor(bankZone.makeMixerBankChannel(), String(sIdx), false));
}
slots.push(buildStripDescriptor(masterZone.makeMixerBankChannel(), 'master', true));

function extParamKey(domain, slot, paramIndex) {
    return domain + ':' + slot + ':' + paramIndex;
}

function getOrCreateExtParamCache(state, def) {
    var cached = state.extParams[def.key];
    if (!cached) {
        cached = {
            domain: def.domain,
            slot: def.slot,
            paramIndex: def.paramIndex,
            availability: PARAM_AVAIL.AVAILABLE,
            value14: 0,
            label: def.defaultLabel,
            display: '',
            units: '',
            isToggle: !!def.isToggle,
            dirtyDelta: false,
            dirtyLabel: false,
            lastMoveMs: 0
        };
        state.extParams[def.key] = cached;
    }
    return cached;
}

function registerExtendedParam(domain, slot, paramIndex, hostVal, options) {
    if (!hostVal) return;
    var opts = options || {};
    var key = extParamKey(domain, slot, paramIndex);
    var defaultLabel = opts.defaultLabel || '';
    var sv = driver.mSurface.makeCustomValueVariable(
        'OMC Ext ' + domain + ' ' + slot + ' ' + paramIndex
    );
    var binding = page.makeValueBinding(sv, hostVal);
    if (opts.isToggle && binding && typeof binding.setTypeToggle === 'function') {
        binding.setTypeToggle();
    }
    var def = {
        key: key,
        domain: domain,
        slot: slot,
        paramIndex: paramIndex,
        defaultLabel: defaultLabel,
        isFocusedQc: !!opts.isFocusedQc,
        isToggle: !!opts.isToggle,
        surface: sv,
        hostVal: hostVal
    };
    extParamDefs.push(def);
    extParamDefsByKey[key] = def;

    hostVal.mOnTitleChange = function (device, mapping, objectTitle, valueTitle) {
        var state = getState(device);
        var cache = getOrCreateExtParamCache(state, def);
        var title = opts.preferObjectTitle
            ? (objectTitle ? String(objectTitle) : (valueTitle ? String(valueTitle) : ''))
            : (valueTitle ? String(valueTitle) : (objectTitle ? String(objectTitle) : ''));
        if (!title && defaultLabel) {
            title = defaultLabel;
        }
        if (cache.label !== title) {
            cache.label = title;
            if (state.hostSession.sessionId() !== 0 && !state.activeSnapshot &&
                (def.isToggle || !isEchoGuarded(state, domain, slot, paramIndex, nowMs()))) {
                cache.dirtyLabel = true;
                cache.dirtyDelta = true;
                cache.lastMoveMs = 0;
            }
        }
    };

    hostVal.mOnProcessValueChange = function (device, mapping, normalized) {
        var state = getState(device);
        var cache = getOrCreateExtParamCache(state, def);
        var nextVal14 = normalizeTo14(normalized);
        var prevBool = cache.value14 >= 8192;
        var nextBool = nextVal14 >= 8192;
        cache.value14 = nextVal14;
        if (def.isToggle) {
            if (state.hostSession.sessionId() !== 0 && !state.activeSnapshot && prevBool !== nextBool) {
                cache.dirtyDelta = true;
                cache.lastMoveMs = 0;
            }
            return;
        }
        cache.lastMoveMs = nowMs();
        if (state.hostSession.sessionId() !== 0 && !state.activeSnapshot &&
            !isEchoGuarded(state, domain, slot, paramIndex, nowMs())) {
            cache.dirtyDelta = true;
        }
    };

    hostVal.mOnDisplayValueChange = function (device, mapping, text, units) {
        var state = getState(device);
        var cache = getOrCreateExtParamCache(state, def);
        cache.display = text == null ? '' : String(text);
        if (units != null) {
            cache.units = String(units);
        }
        if (def.isToggle) return;
        cache.lastMoveMs = nowMs();
        if (state.hostSession.sessionId() !== 0 && !state.activeSnapshot &&
            !isEchoGuarded(state, domain, slot, paramIndex, nowMs())) {
            cache.dirtyDelta = true;
        }
    };
}

function bindExtendedHostDomains() {
    var i;
    if (selectedHostChannel && selectedHostChannel.mQuickControls &&
        typeof selectedHostChannel.mQuickControls.getByIndex === 'function') {
        for (i = 0; i < QC_COUNT; i++) {
            registerExtendedParam(
                DOMAIN.QUICK_CONTROL,
                0,
                i,
                selectedHostChannel.mQuickControls.getByIndex(i),
                { defaultLabel: 'QC ' + (i + 1) }
            );
        }
    }
    if (host.mFocusedQuickControls &&
        typeof host.mFocusedQuickControls.getByIndex === 'function') {
        for (i = 0; i < QC_COUNT; i++) {
            registerExtendedParam(
                DOMAIN.QUICK_CONTROL,
                1,
                i,
                host.mFocusedQuickControls.getByIndex(i),
                { defaultLabel: 'Focused ' + (i + 1), isFocusedQc: true }
            );
        }
    }
    if (selectedHostChannel && selectedHostChannel.mChannelEQ) {
        var eq = selectedHostChannel.mChannelEQ;
        var eqBands = [eq.mBand1, eq.mBand2, eq.mBand3, eq.mBand4];
        for (var b = 0; b < EQ_BAND_COUNT; b++) {
            var band = eqBands[b];
            if (!band) continue;
            registerExtendedParam(DOMAIN.EQ, b, 0, band.mOn, { defaultLabel: 'Band ' + (b + 1), isToggle: true });
            registerExtendedParam(DOMAIN.EQ, b, 1, band.mFreq, { defaultLabel: 'Freq' });
            registerExtendedParam(DOMAIN.EQ, b, 2, band.mGain, { defaultLabel: 'Gain' });
            registerExtendedParam(DOMAIN.EQ, b, 3, band.mQ, { defaultLabel: 'Q' });
            if (band.mFilterType) {
                registerExtendedParam(DOMAIN.EQ, b, 4, band.mFilterType, { defaultLabel: 'Type' });
            }
        }
        if (eq.mBypass) {
            registerExtendedParam(DOMAIN.EQ, EQ_BYPASS_SLOT, 0, eq.mBypass, { defaultLabel: 'EQ Bypass', isToggle: true });
        }
    }
    if (selectedHostChannel && selectedHostChannel.mSends &&
        typeof selectedHostChannel.mSends.getByIndex === 'function') {
        for (var s = 0; s < SEND_COUNT; s++) {
            var sendSlot = selectedHostChannel.mSends.getByIndex(s);
            if (!sendSlot) continue;
            registerExtendedParam(DOMAIN.SEND, s, 0, sendSlot.mLevel, {
                defaultLabel: 'Send ' + (s + 1),
                preferObjectTitle: true
            });
            if (sendSlot.mOn) {
                registerExtendedParam(DOMAIN.SEND, s, 1, sendSlot.mOn, { defaultLabel: 'On', isToggle: true });
            }
            if (sendSlot.mPrePost) {
                registerExtendedParam(DOMAIN.SEND, s, 2, sendSlot.mPrePost, { defaultLabel: 'Pre/Post', isToggle: true });
            }
            if (sendSlot.mPan) {
                registerExtendedParam(DOMAIN.SEND, s, 3, sendSlot.mPan, { defaultLabel: 'Pan' });
            }
        }
    }
    if (selectedHostChannel) {
        selectedHostChannel.mOnTitleChange = function (device, mapping, title) {
            var state = getState(device);
            var prevSelected = state.bank.selectedTrackId;
            updateBankState(state, mapping);
            if (state.hostSession.sessionId() !== 0 &&
                state.bank.selectedTrackId !== prevSelected) {
                refreshExtendedParameters(state, mapping, true);
                state.lastExtSnapshotTrackId = state.bank.selectedTrackId;
            }
        };
    }
}
bindExtendedHostDomains();

// Action triggers for banking and commands bound via MIDI Remote actions/commands.
var actionSurfaces = {};
function bindBankAction(name, actionObj) {
    if (!actionObj) return;
    var sv = driver.mSurface.makeCustomValueVariable('OMC Action ' + name);
    page.makeActionBinding(sv, actionObj);
    actionSurfaces[name] = sv;
}

if (bankZone.mAction) {
    bindBankAction('prevBank', bankZone.mAction.mPrevBank);
    bindBankAction('nextBank', bankZone.mAction.mNextBank);
    bindBankAction('shiftLeft', bankZone.mAction.mShiftLeft);
    bindBankAction('shiftRight', bankZone.mAction.mShiftRight);
    bindBankAction('resetBank', bankZone.mAction.mResetBank);
}
if (host.mTrackSelection && host.mTrackSelection.mAction) {
    bindBankAction('prevTrack', host.mTrackSelection.mAction.mPrevTrack);
    bindBankAction('nextTrack', host.mTrackSelection.mAction.mNextTrack);
}

var clipResetSurface = driver.mSurface.makeCustomValueVariable('OMC Command Clip Reset');
var clipResetBinding = page.makeCommandBinding
    ? safeCall(page, 'makeCommandBinding', [clipResetSurface, 'Mixer', 'Reset Meters'])
    : null;
if (!clipResetBinding && page.makeCommandBinding) {
    clipResetBinding = safeCall(page, 'makeCommandBinding', [clipResetSurface, 'Mixer', 'Reset Peaks']);
}
if (clipResetBinding) {
    actionSurfaces.clipReset = clipResetSurface;
    actionSurfaces.clipResetBinding = clipResetBinding;
}

var transportSurfaces = {};
function bindTransportValue(key, actionIdx, hostVal) {
    if (!hostVal) return;
    var sv = driver.mSurface.makeCustomValueVariable('OMC Transport ' + key);
    var binding = page.makeValueBinding(sv, hostVal);
    if (binding && typeof binding.setTypeToggle === 'function' &&
        (key === 'cycle' || key === 'metronome' || key === 'record' || key === 'play')) {
        binding.setTypeToggle();
    }
    hostVal.mOnProcessValueChange = function (device, mapping, normalized) {
        var state = getState(device);
        var next = normalized >= 0.5;
        if (state.transport[key] !== next) {
            state.transport[key] = next;
            state.dirtyTransport = true;
        }
    };
    transportSurfaces[actionIdx] = { key: key, surface: sv, hostVal: hostVal };
}

if (host.mTransport && host.mTransport.mValue) {
    var tv = host.mTransport.mValue;
    bindTransportValue('play', TRANSPORT_ACTION.PLAY, tv.mStart);
    bindTransportValue('stop', TRANSPORT_ACTION.STOP, tv.mStop);
    bindTransportValue('record', TRANSPORT_ACTION.RECORD, tv.mRecord);
    bindTransportValue('cycle', TRANSPORT_ACTION.CYCLE, tv.mCycleActive);
    bindTransportValue('rewind', TRANSPORT_ACTION.REWIND, tv.mRewind);
    bindTransportValue('fastForward', TRANSPORT_ACTION.FAST_FORWARD, tv.mForward);
    bindTransportValue('metronome', 99, tv.mMetronomeActive);
}

if (timeDisplay) {
    timeDisplay.mOnChangeTempoBPM = function (device, mapping, bpm) {
        var state = getState(device);
        var nextBpm = Math.round((bpm || 120) * 100);
        if (state.transport.bpmX100 !== nextBpm) {
            state.transport.bpmX100 = nextBpm;
            state.dirtyTransport = true;
        }
    };
    if (timeDisplay.mPrimary && timeDisplay.mPrimary.mTransportLocator) {
        timeDisplay.mPrimary.mTransportLocator.mOnChange = function (device, mapping, time, format) {
            var state = getState(device);
            var tStr = time == null ? '' : String(time);
            var fStr = format == null ? '' : String(format);
            if (state.transport.timeString !== tStr || state.transport.timeFormat !== fStr) {
                state.transport.timeString = tStr;
                state.transport.timeFormat = fStr;
                state.dirtyTransport = true;
            }
        };
    }
}

function readTrackId(slotIndex, mapping) {
    if (!mapping || slotIndex < 0 || slotIndex >= TOTAL_SLOTS) return '';
    var desc = slots[slotIndex];
    var id = safeCall(desc.channel, 'getUniqueIDString', [mapping]);
    return id ? String(id) : '';
}

function readSelectedTrackId(mapping) {
    if (!mapping || !selectedHostChannel) return '';
    var id = safeCall(selectedHostChannel, 'getUniqueIDString', [mapping]);
    return id ? String(id) : '';
}

function readTargetId(domain, slot, mapping) {
    if (domain === DOMAIN.MIXER) return readTrackId(slot, mapping);
    return readSelectedTrackId(mapping);
}

function refreshExtendedParameters(state, mapping, emitChanged) {
    if (!mapping) return;
    var hasSelected = readSelectedTrackId(mapping).length > 0;
    for (var i = 0; i < extParamDefs.length; i++) {
        var def = extParamDefs[i];
        var cache = getOrCreateExtParamCache(state, def);
        var prevAvail = cache.availability;
        var prevVal = cache.value14;
        var prevDisp = cache.display;
        var pVal = safeCall(def.surface, 'getProcessValue', [state.device]);
        if (typeof pVal === 'number') {
            cache.value14 = normalizeTo14(pVal);
        }
        var dVal = safeCall(def.surface, 'getDisplayValue', [state.device]);
        if (dVal != null) {
            cache.display = String(dVal);
        }
        cache.availability = (hasSelected || def.isFocusedQc)
            ? PARAM_AVAIL.AVAILABLE
            : PARAM_AVAIL.UNAVAILABLE;
        if (emitChanged && state.hostSession.sessionId() !== 0 && !state.activeSnapshot) {
            if (cache.availability !== prevAvail ||
                cache.value14 !== prevVal ||
                cache.display !== prevDisp) {
                if (cache.availability !== prevAvail) cache.dirtyLabel = true;
                cache.dirtyDelta = true;
                cache.lastMoveMs = 0;
            }
        }
    }
}

function refreshSlotMetadata(state, mapping, slotIndex) {
    var desc = slots[slotIndex];
    var cache = state.slots[slotIndex];
    if (!mapping) return;
    var id = readTrackId(slotIndex, mapping);
    cache.trackId = id;
    if (!id) {
        cache.title = '';
        cache.channelType = 0;
        cache.mixerIndex = -1;
        return;
    }
    if (desc.access) {
        var runtime = safeCall(desc.channel, 'getRuntimeID', [mapping]);
        if (runtime !== null) {
            var title = safeCall(desc.access, 'getObjectTitle', [mapping, runtime]);
            if (title) cache.title = String(title);
            var idx = safeCall(desc.access, 'getMixerChannelIndex', [mapping, runtime]);
            cache.mixerIndex = typeof idx === 'number' ? idx : -1;
            var typeName = safeCall(desc.access, 'getObjectTypeName', [mapping, runtime]);
            cache.channelType = typeName && CHANNEL_TYPE_MAP[typeName] ? CHANNEL_TYPE_MAP[typeName] : 0;
        }
    }
    var volSurface = desc.surfaces.volume;
    if (volSurface) {
        var pVal = safeCall(volSurface, 'getProcessValue', [state.device]);
        if (typeof pVal === 'number') cache.volume14 = normalizeTo14(pVal);
        var dVal = safeCall(volSurface, 'getDisplayValue', [state.device]);
        if (dVal != null) cache.volumeDisplay = String(dVal);
    }
    var panSurface = desc.surfaces.pan;
    if (panSurface) {
        var panP = safeCall(panSurface, 'getProcessValue', [state.device]);
        if (typeof panP === 'number') cache.pan14 = normalizeTo14(panP);
        var panD = safeCall(panSurface, 'getDisplayValue', [state.device]);
        if (panD != null) cache.panDisplay = String(panD);
    }
    function syncBool(fieldName) {
        var sv = desc.surfaces[fieldName];
        if (!sv) return;
        var v = safeCall(sv, 'getProcessValue', [state.device]);
        if (typeof v === 'number') cache[fieldName] = v >= 0.5;
    }
    syncBool('mute');
    syncBool('solo');
    syncBool('record');
    syncBool('monitor');
    syncBool('listen');
    syncBool('selected');
    syncBool('read');
    syncBool('write');
    syncBool('clip');
    syncBool('editor');
    syncBool('instrument');
}

function updateBankState(state, mapping) {
    if (!mapping) return;
    var firstIdx = -1;
    var selectedSlot = -1;
    for (var i = 0; i < STRIP_COUNT; i++) {
        refreshSlotMetadata(state, mapping, i);
        var c = state.slots[i];
        if (c.trackId && firstIdx < 0 && c.mixerIndex >= 0) {
            firstIdx = c.mixerIndex;
        }
        if (c.selected && c.trackId) {
            selectedSlot = i;
        }
    }
    var selectedId = selectedHostChannel
        ? (safeCall(selectedHostChannel, 'getUniqueIDString', [mapping]) || '')
        : '';
    state.bank.bankOffset = firstIdx >= 0 ? firstIdx : 0;
    state.bank.selectedSlot = selectedSlot;
    state.bank.selectedTrackId = selectedId ? String(selectedId) : '';
    state.dirtyBank = true;
}

function packStripFlags(cache) {
    var flags = 0;
    if (cache.mute) flags |= STRIP_FLAG.MUTE;
    if (cache.solo) flags |= STRIP_FLAG.SOLO;
    if (cache.record) flags |= STRIP_FLAG.RECORD;
    if (cache.monitor) flags |= STRIP_FLAG.MONITOR;
    if (cache.listen) flags |= STRIP_FLAG.LISTEN;
    if (cache.selected) flags |= STRIP_FLAG.SELECTED;
    if (cache.read) flags |= STRIP_FLAG.AUTOMATION_READ;
    if (cache.write) flags |= STRIP_FLAG.AUTOMATION_WRITE;
    if (cache.clip) flags |= STRIP_FLAG.CLIP;
    if (cache.editor) flags |= STRIP_FLAG.EDITOR_OPEN;
    if (cache.instrument) flags |= STRIP_FLAG.INSTRUMENT_OPEN;
    return flags;
}

function packTransportFlags(t) {
    var flags = 0;
    if (t.playing) flags |= TRANSPORT_FLAG.PLAYING;
    if (t.recording) flags |= TRANSPORT_FLAG.RECORDING;
    if (t.cycle) flags |= TRANSPORT_FLAG.CYCLE;
    if (t.metronome) flags |= TRANSPORT_FLAG.METRONOME;
    return flags;
}

function touchKey(domain, slot, paramIndex) {
    return domain + ':' + slot + ':' + paramIndex;
}

function hasAnyActiveTouch(state) {
    return Object.keys(state.heldTouches).length > 0;
}

function isTouchActive(state, domain, slot, paramIndex) {
    return !!state.heldTouches[touchKey(domain, slot, paramIndex)];
}

function isEchoGuarded(state, domain, slot, paramIndex, tNow) {
    var key = touchKey(domain, slot, paramIndex);
    if (state.heldTouches[key]) return true;
    var guardUntil = state.remoteWriteGuardUntilMs[key] || 0;
    return guardUntil > tNow;
}

function sendNack(state, envelope, errorCode, detail) {
    sendEnvelope(state, Omc.CONTROL_CHANNEL, Omc.MSG.NACK, {
        nackedSequence: envelope.sequence,
        nackedTypeId: envelope.type,
        errorCode: errorCode,
        detail: detail || ''
    });
}

function emitExtendedParameterDelta(state, cache, includeLabel) {
    if (state.hostSession.sessionId() === 0 || state.activeSnapshot) return;
    var rev = ++state.revision;
    if (includeLabel) {
        sendEnvelope(state, Omc.METADATA_CHANNEL, Omc.MSG.PARAMETER_STATE, {
            revision: rev,
            domain: cache.domain,
            slot: cache.slot,
            paramIndex: cache.paramIndex,
            availability: cache.availability,
            value14: cache.value14,
            label: cache.label || '',
            display: cache.display || '',
            units: cache.units || ''
        }, true);
        return;
    }
    var packedSlot = ((cache.domain & 0x0F) << 4) | (cache.slot & 0x0F);
    sendEnvelope(state, Omc.METADATA_CHANNEL, Omc.MSG.DELTA, {
        revision: rev,
        kind: 1,
        slot: packedSlot,
        fieldOrParam: cache.paramIndex,
        availability: cache.availability,
        value14: cache.value14,
        text: cache.display || '',
        units: cache.units || ''
    }, true);
}

function scopeIncludesDomain(scopeFlags, domain) {
    if (domain === DOMAIN.QUICK_CONTROL) return (scopeFlags & 0x04) !== 0;
    if (domain === DOMAIN.EQ) return (scopeFlags & 0x08) !== 0;
    if (domain === DOMAIN.SEND) return (scopeFlags & 0x10) !== 0;
    return false;
}

function enqueueSnapshot(state, scopeFlags) {
    if (!state.mapping || state.hostSession.sessionId() === 0) return;
    var flags = scopeFlags == null ? 0xFF : scopeFlags;
    state.txMetadataQueue = [];
    state.pendingSnapshotDelayIdles = 0;
    var rev = ++state.revision;
    var capturedIds = [];
    var i;
    for (i = 0; i < TOTAL_SLOTS; i++) {
        refreshSlotMetadata(state, state.mapping, i);
        capturedIds.push(state.slots[i].trackId);
    }
    updateBankState(state, state.mapping);
    if ((flags & 0x1C) !== 0) {
        refreshExtendedParameters(state, state.mapping, false);
        state.lastExtSnapshotTrackId = state.bank.selectedTrackId;
    }
    state.dirtyBank = false;
    state.dirtyTransport = false;

    state.activeSnapshot = {
        revision: rev,
        trackIds: capturedIds,
        selectedTrackId: state.bank.selectedTrackId,
        scopeFlags: scopeFlags || 0xFF
    };

    sendEnvelope(state, Omc.METADATA_CHANNEL, Omc.MSG.SNAPSHOT_BEGIN, {
        revision: rev,
        stripCount: TOTAL_SLOTS,
        scopeFlags: scopeFlags || 0xFF
    });

    var itemCount = 1; // BANK_STATE
    if ((flags & 0x01) !== 0) {
        for (i = 0; i < TOTAL_SLOTS; i++) {
            state.slots[i].dirtyVolumeDelta = false;
            state.slots[i].dirtyPanDelta = false;
            var c = state.slots[i];
            var mask = slots[i].availabilityMask;
            var isPresent = c.trackId.length > 0;
            sendEnvelope(state, Omc.METADATA_CHANNEL, Omc.MSG.STRIP_STATE, {
                revision: rev,
                slot: i,
                present: isPresent,
                channelType: c.channelType,
                mixerIndex: c.mixerIndex,
                availabilityMask: isPresent ? mask : 0,
                flags: isPresent ? packStripFlags(c) : 0,
                colorRgba: c.colorRgba,
                trackId: c.trackId,
                title: c.title,
                volume14: c.volume14,
                volumeDisplay: c.volumeDisplay,
                pan14: c.pan14,
                panDisplay: c.panDisplay
            });
            itemCount++;
        }
    }
    for (i = 0; i < extParamDefs.length; i++) {
        if (!scopeIncludesDomain(flags, extParamDefs[i].domain)) continue;
        var pCache = getOrCreateExtParamCache(state, extParamDefs[i]);
        pCache.dirtyDelta = false;
        pCache.dirtyLabel = false;
        // Skip empty unassigned Send slots to keep snapshots responsive over 4-frame/idle pacing.
        if (pCache.domain === DOMAIN.SEND && !pCache.label && !pCache.display &&
            !pCache.units && pCache.value14 === 0) {
            continue;
        }
        sendEnvelope(state, Omc.METADATA_CHANNEL, Omc.MSG.PARAMETER_STATE, {
            revision: rev,
            domain: pCache.domain,
            slot: pCache.slot,
            paramIndex: pCache.paramIndex,
            availability: pCache.availability,
            value14: pCache.value14,
            label: pCache.label || '',
            display: pCache.display || '',
            units: pCache.units || ''
        });
        itemCount++;
    }

    sendEnvelope(state, Omc.METADATA_CHANNEL, Omc.MSG.BANK_STATE, {
        revision: rev,
        bankOffset: state.bank.bankOffset,
        totalVisibleTracks: state.bank.totalVisibleTracks,
        followLocked: state.bank.followLocked,
        selectedSlot: state.bank.selectedSlot,
        selectedTrackId: state.bank.selectedTrackId
    });

    if ((flags & 0x02) !== 0) {
        sendEnvelope(state, Omc.METADATA_CHANNEL, Omc.MSG.TRANSPORT_STATE, {
            revision: rev,
            flags: packTransportFlags(state.transport),
            bpmX100: state.transport.bpmX100,
            timeString: state.transport.timeString,
            timeFormat: state.transport.timeFormat
        });
        itemCount++;
    }

    sendEnvelope(state, Omc.METADATA_CHANNEL, Omc.MSG.SNAPSHOT_END, {
        revision: rev,
        itemCount: itemCount
    });
    state._snapStartMs = nowMs();
    console.log('[OMC-DBG] SNAPSHOT start rev=' + rev + ' items=' + itemCount + ' frames=' + state.txMetadataQueue.length);
}

function emitBankOrRestartSnapshot(state) {
    if (state.hostSession.sessionId() === 0 || !state.mapping) return;
    if (state.activeSnapshot) {
        state.dirtySnapshotRestart = true;
        return;
    }
    if (hasAnyActiveTouch(state)) {
        // Verify active held targets did not remap; mark suspended if changed.
        var keys = Object.keys(state.heldTouches);
        for (var i = 0; i < keys.length; i++) {
            var h = state.heldTouches[keys[i]];
            var currentId = readTargetId(h.domain, h.slot, state.mapping);
            if (currentId !== h.targetId) {
                h.suspended = true;
            }
        }
        return;
    }
    state.pendingSnapshotScopeFlags =
        readSelectedTrackId(state.mapping) === state.lastExtSnapshotTrackId ? 0x03 : 0xFF;
    state.pendingSnapshotDelayIdles = 2;
}

function emitStripFieldDelta(state, slot, fieldOrParam, availability, value14, text) {
    if (state.hostSession.sessionId() === 0 || state.activeSnapshot) return;
    var rev = ++state.revision;
    sendEnvelope(state, Omc.METADATA_CHANNEL, Omc.MSG.DELTA, {
        revision: rev,
        kind: 0,
        slot: slot,
        fieldOrParam: fieldOrParam,
        availability: availability,
        value14: value14,
        text: text || '',
        units: fieldOrParam === 0 ? 'dB' : ''
    }, true);
}

function triggerSurfaceAction(state, key) {
    var sv = actionSurfaces[key];
    if (!sv || typeof sv.setProcessValue !== 'function') return false;
    sv.setProcessValue(state.device, 1);
    sv.setProcessValue(state.device, 0);
    return true;
}

function canPerformCommand(binding) {
    if (!binding) return true;
    if (typeof binding.canPerform === 'function') {
        return !!binding.canPerform();
    }
    return true;
}

function applyContinuousWrite(state, domain, slot, paramIndex, value14) {
    if (!state.mapping) return false;
    var key = touchKey(domain, slot, paramIndex);
    var held = state.heldTouches[key];
    var currentId = readTargetId(domain, slot, state.mapping);
    if (!currentId) return false;
    if (held) {
        if (held.suspended || held.targetId !== currentId) {
            held.suspended = true;
            return false;
        }
        held.lastTouchMs = nowMs();
    }
    if (domain === DOMAIN.MIXER) {
        if (slot < 0 || slot >= TOTAL_SLOTS) return false;
        var desc = slots[slot];
        var fieldName = paramIndex === 0 ? 'volume' : (paramIndex === 1 ? 'pan' : null);
        if (!fieldName) return false;
        var sv = desc.surfaces[fieldName];
        if (!sv || typeof sv.setProcessValue !== 'function') return false;
        state.remoteWriteGuardUntilMs[key] = nowMs() + 350;
        if (paramIndex === 0) state.slots[slot].dirtyVolumeDelta = false;
        else state.slots[slot].dirtyPanDelta = false;
        sv.setProcessValue(state.device, clamp14(value14) / 16383);
        return true;
    }
    var extDef = extParamDefsByKey[extParamKey(domain, slot, paramIndex)];
    if (!extDef || !extDef.surface || typeof extDef.surface.setProcessValue !== 'function') {
        return false;
    }
    if (!extDef.isToggle) {
        state.remoteWriteGuardUntilMs[key] = nowMs() + 350;
        var extCached = state.extParams[extDef.key];
        if (extCached) {
            extCached.dirtyDelta = false;
            extCached.dirtyLabel = false;
        }
    }
    var val14 = clamp14(value14);
    var normVal = extDef.isToggle ? (val14 >= 8192 ? 1 : 0) : (val14 / 16383);
    extDef.surface.setProcessValue(state.device, normVal);
    return true;
}

function executeActionCode(state, payload, envelope) {
    var code = payload.actionCode;
    if (code === ACTION_CODE.CLIP_RESET) {
        if (!canPerformCommand(actionSurfaces.clipResetBinding)) {
            sendNack(state, envelope, Omc.ERR.UNSPECIFIED, 'Clip reset unavailable');
            return;
        }
        if (triggerSurfaceAction(state, 'clipReset')) {
            for (var i = 0; i < TOTAL_SLOTS; i++) {
                state.slots[i].clip = false;
                state.slots[i].dirtyClip = true;
            }
        }
        return;
    }
    if (code === ACTION_CODE.TOGGLE_FOLLOW_LOCK) {
        state.bank.followLocked = !state.bank.followLocked;
        state.dirtyBank = true;
        return;
    }
    if (hasAnyActiveTouch(state)) {
        state.pendingBankAction = code;
        return;
    }
    if (code === ACTION_CODE.FIRST_BANK_RESET) {
        triggerSurfaceAction(state, 'resetBank');
    } else if (code === ACTION_CODE.BANK_PREV) {
        triggerSurfaceAction(state, 'prevBank');
    } else if (code === ACTION_CODE.BANK_NEXT) {
        triggerSurfaceAction(state, 'nextBank');
    } else if (code === ACTION_CODE.CHANNEL_LEFT) {
        triggerSurfaceAction(state, 'shiftLeft');
    } else if (code === ACTION_CODE.CHANNEL_RIGHT) {
        triggerSurfaceAction(state, 'shiftRight');
    }
}

function flushPendingBankAction(state) {
    if (hasAnyActiveTouch(state) || !state.pendingBankAction) return;
    var code = state.pendingBankAction;
    state.pendingBankAction = null;
    executeActionCode(state, { actionCode: code }, { sequence: 0, type: Omc.MSG.ACTION });
}

function handleInboundEnvelope(state, channel, envelope) {
    var payload = envelope.payload;
    var sessionId = state.hostSession.sessionId();

    if (envelope.type === Omc.MSG.HELLO) {
        var resHello = state.hostSession.handleEnvelope(envelope, nextSessionId);
        if (resHello.accepted) {
            nextSessionId = nextSessionId >= 65535 ? 1 : nextSessionId + 1;
            state.txControlQueue = [];
            state.txLiveMetaQueue = [];
            state.txMetadataQueue = [];
            state.heldTouches = {};
            state.remoteWriteGuardUntilMs = {};
            state.pendingBankAction = null;
            state.pendingSnapshotDelayIdles = 0;
            state.activeSnapshot = null;
        }
        console.log('[OMC-DBG] HELLO accepted=' + resHello.accepted + ' sid=' + state.hostSession.sessionId());
        if (resHello.replyBytes) {
            queueEnvelope(state, Omc.CONTROL_CHANNEL, resHello.replyBytes);
        }
        return;
    }

    if (sessionId === 0 || envelope.sessionId !== sessionId) {
        console.log('[OMC-DBG] DROP stale env type=' + envelope.type + ' envSid=' + envelope.sessionId + ' curSid=' + sessionId);
        return;
    }

    console.log('[OMC-DBG] RX sid=' + sessionId + ' type=' + envelope.type);

    if (envelope.type === Omc.MSG.GOODBYE) {
        state.txControlQueue = [];
        state.txMetadataQueue = [];
        state.heldTouches = {};
        state.remoteWriteGuardUntilMs = {};
        state.pendingBankAction = null;
        state.pendingSnapshotDelayIdles = 0;
        state.activeSnapshot = null;
        return;
    }

    if (envelope.type === Omc.MSG.PING) {
        sendEnvelope(state, Omc.CONTROL_CHANNEL, Omc.MSG.PONG, {
            nonce: payload.nonce,
            uptimeMs: nowMs() & 0x7FFFFFFF
        });
        return;
    }

    if (envelope.type === Omc.MSG.SNAPSHOT_REQUEST) {
        enqueueSnapshot(state, payload.scopeFlags);
        return;
    }

    var res = state.hostSession.handleEnvelope(envelope, nextSessionId);

    if (envelope.type === Omc.MSG.GESTURE_BEGIN && res.accepted && !res.duplicate) {
        var currentTrackId = readTargetId(payload.domain, payload.slot, state.mapping);
        if (!currentTrackId || currentTrackId !== payload.targetId) {
            sendNack(state, envelope, Omc.ERR.REMAPPED_TARGET, 'Target track changed');
            return;
        }
        state.heldTouches[touchKey(payload.domain, payload.slot, payload.paramIndex)] = {
            domain: payload.domain,
            slot: payload.slot,
            paramIndex: payload.paramIndex,
            targetId: currentTrackId,
            suspended: false,
            lastTouchMs: nowMs()
        };
    } else if (envelope.type === Omc.MSG.GESTURE_VALUE && res.accepted) {
        if (!applyContinuousWrite(state, payload.domain, payload.slot, payload.paramIndex, payload.value14)) {
            sendNack(state, envelope, Omc.ERR.REMAPPED_TARGET, 'Target remapped or unavailable');
            return;
        }
    } else if (envelope.type === Omc.MSG.GESTURE_END && res.accepted) {
        var endKey = touchKey(payload.domain, payload.slot, payload.paramIndex);
        var heldEntry = state.heldTouches[endKey];
        delete state.heldTouches[endKey];
        state.remoteWriteGuardUntilMs[endKey] = nowMs() + 250;
        if (heldEntry && !heldEntry.suspended && !payload.cancelled) {
            var verifiedId = readTargetId(payload.domain, payload.slot, state.mapping);
            if (verifiedId === heldEntry.targetId) {
                applyContinuousWrite(
                    state,
                    payload.domain,
                    payload.slot,
                    payload.paramIndex,
                    payload.finalValue14
                );
            }
        }
        flushPendingBankAction(state);
    } else if (envelope.type === Omc.MSG.ACTION && res.accepted && !res.duplicate) {
        executeActionCode(state, payload, envelope);
    }

    if (res.replyBytes) {
        queueEnvelope(state, Omc.CONTROL_CHANNEL, res.replyBytes);
    }
}

function bindProtocolLane(channel) {
    var ccOrder = [114];
    var i;
    for (i = 102; i <= 113; i++) ccOrder.push(i);
    ccOrder.push(115, 116, 117);
    for (i = 0; i < ccOrder.length; i++) {
        (function (controller) {
            var sv = driver.mSurface.makeCustomValueVariable(
                'OMC-HP ch' + (channel + 1) + ' cc' + controller
            );
            sv.mMidiBinding.setInputPort(input).bindToControlChange(channel, controller);
            sv.mOnProcessValueChange = function (device, normalized) {
                var state = getState(device);
                var rx = channel === Omc.CONTROL_CHANNEL ? state.controlRx : state.metadataRx;
                var val7 = Math.round(normalized * 127);
                var ev = rx.handleCc(controller, val7);
                if (!ev) return;
                if (ev.kind === 'link_nack') {
                    console.log('[OMC-DBG] link_nack ch=' + channel + ' cc=' + controller + ' v=' + val7 + ' err=' + (ev.error || ''));
                    sendWord(device, ev.replyUmp);
                } else if (ev.kind === 'link_ack') {
                    sendWord(device, ev.replyUmp);
                } else if (ev.kind === 'envelope') {
                    sendWord(device, ev.ackUmp);
                    handleInboundEnvelope(state, channel, ev.envelope);
                }
            };
        }(ccOrder[i]));
    }
}
bindProtocolLane(Omc.CONTROL_CHANNEL);
bindProtocolLane(Omc.METADATA_CHANNEL);

// Bind fast real-time voice inputs (Pitch Bend faders, 14-bit pan CCs, strip & transport notes).
for (var slotCh = 0; slotCh < TOTAL_SLOTS; slotCh++) {
    (function (ch) {
        var faderIn = driver.mSurface.makeCustomValueVariable('OMC-HP fader in ch' + ch);
        faderIn.mMidiBinding.setInputPort(input).bindToPitchBend(ch);
        faderIn.mOnProcessValueChange = function (device, normalized) {
            var state = getState(device);
            if (state.hostSession.sessionId() === 0) return;
            applyContinuousWrite(state, DOMAIN.MIXER, ch, 0, normalizeTo14(normalized));
        };

        var panMsbIn = driver.mSurface.makeCustomValueVariable('OMC-HP pan msb ch' + ch);
        panMsbIn.mMidiBinding.setInputPort(input).bindToControlChange(ch, PAN_MSB_CC);
        panMsbIn.mOnProcessValueChange = function (device, normalized) {
            var state = getState(device);
            state.panMsb[ch] = normalizeTo7(normalized);
            if (state.hostSession.sessionId() === 0) return;
            var lsb = state.panLsb[ch] == null ? 0 : state.panLsb[ch];
            applyContinuousWrite(state, DOMAIN.MIXER, ch, 1, ((state.panMsb[ch] & 0x7F) << 7) | (lsb & 0x7F));
        };

        var panLsbIn = driver.mSurface.makeCustomValueVariable('OMC-HP pan lsb ch' + ch);
        panLsbIn.mMidiBinding.setInputPort(input).bindToControlChange(ch, PAN_LSB_CC);
        panLsbIn.mOnProcessValueChange = function (device, normalized) {
            var state = getState(device);
            state.panLsb[ch] = normalizeTo7(normalized);
            if (state.hostSession.sessionId() === 0) return;
            var msb = state.panMsb[ch] == null ? 64 : state.panMsb[ch];
            applyContinuousWrite(state, DOMAIN.MIXER, ch, 1, ((msb & 0x7F) << 7) | (state.panLsb[ch] & 0x7F));
        };

        function bindStripNote(note, field, isToggle, onPressFn) {
            var noteIn = driver.mSurface.makeCustomValueVariable(
                'OMC-HP strip ' + ch + ' btn ' + note
            );
            noteIn.mMidiBinding.setInputPort(input).bindToNote(ch, note);
            noteIn.mOnProcessValueChange = function (device, normalized) {
                var state = getState(device);
                if (state.hostSession.sessionId() === 0 || normalized < 0.5) return;
                if (onPressFn) {
                    onPressFn(state);
                    return;
                }
                var sv = slots[ch].surfaces[field];
                if (!sv || typeof sv.setProcessValue !== 'function') return;
                if (isToggle) {
                    sv.setProcessValue(device, state.slots[ch][field] ? 0 : 1);
                } else {
                    sv.setProcessValue(device, 1);
                }
            };
        }

        bindStripNote(STRIP_BUTTON.RECORD_ARM, 'record', true);
        bindStripNote(STRIP_BUTTON.SOLO, 'solo', true);
        bindStripNote(STRIP_BUTTON.MUTE, 'mute', true);
        bindStripNote(STRIP_BUTTON.SELECT, 'selected', false);
        bindStripNote(STRIP_BUTTON.MONITOR, 'monitor', true);
        bindStripNote(STRIP_BUTTON.LISTEN, 'listen', true);
        bindStripNote(STRIP_BUTTON.EDITOR, 'editor', true);
        bindStripNote(STRIP_BUTTON.INSTRUMENT, 'instrument', true);
        bindStripNote(STRIP_BUTTON.AUTOMATION_READ, 'read', true);
        bindStripNote(STRIP_BUTTON.AUTOMATION_WRITE, 'write', true);
        bindStripNote(STRIP_BUTTON.VPOT_PRESS, 'pan', false, function (state) {
            applyContinuousWrite(state, DOMAIN.MIXER, ch, 1, 8192);
        });
    }(slotCh));
}

function bindTransportNote(note, actionName) {
    var sv = driver.mSurface.makeCustomValueVariable('OMC-HP transport btn ' + note);
    sv.mMidiBinding.setInputPort(input).bindToNote(TRANSPORT_CHANNEL, note);
    sv.mOnProcessValueChange = function (device, normalized) {
        var state = getState(device);
        if (state.hostSession.sessionId() === 0 || normalized < 0.5) return;
        if (actionName === 'prevBank' || actionName === 'nextBank' ||
            actionName === 'shiftLeft' || actionName === 'shiftRight') {
            if (hasAnyActiveTouch(state)) {
                state.pendingBankAction =
                    actionName === 'prevBank' ? ACTION_CODE.BANK_PREV :
                    actionName === 'nextBank' ? ACTION_CODE.BANK_NEXT :
                    actionName === 'shiftLeft' ? ACTION_CODE.CHANNEL_LEFT :
                    ACTION_CODE.CHANNEL_RIGHT;
                return;
            }
            triggerSurfaceAction(state, actionName);
            return;
        }
        var tBinding = transportSurfaces[note];
        if (!tBinding || typeof tBinding.surface.setProcessValue !== 'function') return;
        if (note === TRANSPORT_ACTION.RECORD) {
            tBinding.surface.setProcessValue(device, state.transport.recording ? 0 : 1);
        } else if (note === TRANSPORT_ACTION.CYCLE) {
            tBinding.surface.setProcessValue(device, state.transport.cycle ? 0 : 1);
        } else {
            tBinding.surface.setProcessValue(device, 1);
        }
    };
}

bindTransportNote(TRANSPORT_ACTION.PLAY, 'play');
bindTransportNote(TRANSPORT_ACTION.STOP, 'stop');
bindTransportNote(TRANSPORT_ACTION.RECORD, 'record');
bindTransportNote(TRANSPORT_ACTION.CYCLE, 'cycle');
bindTransportNote(TRANSPORT_ACTION.REWIND, 'rewind');
bindTransportNote(TRANSPORT_ACTION.FAST_FORWARD, 'fastForward');
bindTransportNote(TRANSPORT_ACTION.BANK_LEFT, 'prevBank');
bindTransportNote(TRANSPORT_ACTION.BANK_RIGHT, 'nextBank');
bindTransportNote(TRANSPORT_ACTION.CHANNEL_LEFT, 'shiftLeft');
bindTransportNote(TRANSPORT_ACTION.CHANNEL_RIGHT, 'shiftRight');

function bindExtendedCcChannel(channel, domain, minMsbCc, maxMsbCc, decodeFn) {
    for (var ccIdx = minMsbCc; ccIdx <= maxMsbCc; ccIdx++) {
        (function (msbCc) {
            var target = decodeFn(msbCc);
            var msbIn = driver.mSurface.makeCustomValueVariable(
                'OMC-HP ext msb ch' + channel + ' cc' + msbCc
            );
            msbIn.mMidiBinding.setInputPort(input).bindToControlChange(channel, msbCc);
            msbIn.mOnProcessValueChange = function (device, normalized) {
                var state = getState(device);
                state.extMsb[channel][msbCc] = normalizeTo7(normalized);
                if (state.hostSession.sessionId() === 0) return;
                var lsbVal = state.extLsb[channel][msbCc] == null ? 0 : state.extLsb[channel][msbCc];
                var val14 = ((state.extMsb[channel][msbCc] & 0x7F) << 7) | (lsbVal & 0x7F);
                applyContinuousWrite(state, domain, target.slot, target.paramIndex, val14);
            };

            var lsbCc = msbCc + 32;
            var lsbIn = driver.mSurface.makeCustomValueVariable(
                'OMC-HP ext lsb ch' + channel + ' cc' + lsbCc
            );
            lsbIn.mMidiBinding.setInputPort(input).bindToControlChange(channel, lsbCc);
            lsbIn.mOnProcessValueChange = function (device, normalized) {
                var state = getState(device);
                state.extLsb[channel][msbCc] = normalizeTo7(normalized);
                if (state.hostSession.sessionId() === 0) return;
                var msbVal = state.extMsb[channel][msbCc] == null ? 0 : state.extMsb[channel][msbCc];
                var val14 = ((msbVal & 0x7F) << 7) | (state.extLsb[channel][msbCc] & 0x7F);
                applyContinuousWrite(state, domain, target.slot, target.paramIndex, val14);
            };
        }(ccIdx));
    }
}

bindExtendedCcChannel(QC_CHANNEL, DOMAIN.QUICK_CONTROL, 16, 31, function (cc) {
    var rel = cc - 16;
    return { slot: (rel >>> 3) & 1, paramIndex: rel & 7 };
});
bindExtendedCcChannel(EQ_CHANNEL, DOMAIN.EQ, 0, 20, function (cc) {
    if (cc === 20) return { slot: EQ_BYPASS_SLOT, paramIndex: 0 };
    return { slot: Math.floor(cc / 5), paramIndex: cc % 5 };
});
bindExtendedCcChannel(SEND_CHANNEL, DOMAIN.SEND, 0, 31, function (cc) {
    return { slot: (cc >>> 2) & 7, paramIndex: cc & 3 };
});

driver.mOnActivate = function (device) {
    getState(device);
};

driver.mOnDeactivate = function (device) {
    sessions = sessions.filter(function (s) { return s.device !== device; });
};

page.mOnActivate = function (device, mapping) {
    var state = getState(device);
    state.mapping = mapping;
    for (var i = 0; i < slots.length; i++) {
        safeCall(slots[i].access, 'activate', [mapping]);
        refreshSlotMetadata(state, mapping, i);
    }
    updateBankState(state, mapping);
    refreshExtendedParameters(state, mapping);
    if (state.hostSession.sessionId() !== 0) {
        enqueueSnapshot(state, 0xFF);
    }
};

page.mOnDeactivate = function (device, mapping) {
    for (var i = 0; i < slots.length; i++) {
        safeCall(slots[i].access, 'deactivate', [mapping]);
    }
    var state = getState(device);
    state.mapping = null;
    state.controlRx.reset();
    state.metadataRx.reset();
    state.txControlQueue = [];
    state.txMetadataQueue = [];
    state.heldTouches = {};
    state.pendingBankAction = null;
    state.activeSnapshot = null;
};

driver.mOnIdle = function (device) {
    var state = getState(device);
    var tNow = nowMs();

    // Expire abandoned host-side touch leases so deferred bank shifts can reconcile.
    var touchKeys = Object.keys(state.heldTouches);
    for (var k = 0; k < touchKeys.length; k++) {
        var entry = state.heldTouches[touchKeys[k]];
        if (tNow - entry.lastTouchMs >= GESTURE_LEASE_MS) {
            delete state.heldTouches[touchKeys[k]];
        }
    }
    flushPendingBankAction(state);

    // Check if strip identities changed mid-snapshot; restart atomically if so.
    if (state.activeSnapshot && state.mapping) {
        var changed = state.dirtySnapshotRestart;
        if (!changed) {
            if (readSelectedTrackId(state.mapping) !== state.activeSnapshot.selectedTrackId) {
                changed = true;
            }
        }
        if (!changed) {
            for (var s = 0; s < TOTAL_SLOTS; s++) {
                if (readTrackId(s, state.mapping) !== state.activeSnapshot.trackIds[s]) {
                    changed = true;
                    break;
                }
            }
        }
        if (changed) {
            state.dirtySnapshotRestart = false;
            enqueueSnapshot(state, state.activeSnapshot.scopeFlags);
        }
    }

    // Drain high-priority control replies immediately.
    while (state.txControlQueue.length) {
        var ctlFrame = state.txControlQueue.shift();
        for (var cIdx = 0; cIdx < ctlFrame.length; cIdx++) {
            sendWord(device, ctlFrame[cIdx]);
        }
    }

    // Stream bounded 30 Hz meters & clip indicators independently of snapshot transfer.
    if (state.hostSession.sessionId() !== 0 && tNow - state.lastMeterTxMs >= METER_MIN_INTERVAL_MS) {
        state.lastMeterTxMs = tNow;
        for (var m = 0; m < TOTAL_SLOTS; m++) {
            var slotCache = state.slots[m];
            var meterSv = slots[m].surfaces.meter;
            if (meterSv) {
                var polledMeter = safeCall(meterSv, 'getProcessValue', [device]);
                if (typeof polledMeter === 'number') {
                    var polled7 = normalizeTo7(polledMeter);
                    if (polled7 !== slotCache.meter7) {
                        slotCache.meter7 = polled7;
                        slotCache.dirtyMeter = true;
                    }
                }
            }
            if (slotCache.dirtyMeter) {
                slotCache.dirtyMeter = false;
                sendCc(device, METER_CHANNEL, m + 1, slotCache.meter7);
            }
            if (slotCache.dirtyClip) {
                slotCache.dirtyClip = false;
                sendCc(device, METER_CHANNEL, m + 10, slotCache.clip ? 127 : 0);
            }
        }
    }

    // Flush change-driven transport & bank deltas when no full snapshot is inflight.
    if (state.hostSession.sessionId() !== 0) {
        if (state.dirtyTransport) {
            state.dirtyTransport = false;
            sendEnvelope(state, Omc.METADATA_CHANNEL, Omc.MSG.TRANSPORT_STATE, {
                revision: ++state.revision,
                flags: packTransportFlags(state.transport),
                bpmX100: state.transport.bpmX100,
                timeString: state.transport.timeString,
                timeFormat: state.transport.timeFormat
            }, true);
        }
        if (state.dirtyBank && !hasAnyActiveTouch(state)) {
            state.dirtyBank = false;
            sendEnvelope(state, Omc.METADATA_CHANNEL, Omc.MSG.BANK_STATE, {
                revision: ++state.revision,
                bankOffset: state.bank.bankOffset,
                totalVisibleTracks: state.bank.totalVisibleTracks,
                followLocked: state.bank.followLocked,
                selectedSlot: state.bank.selectedSlot,
                selectedTrackId: state.bank.selectedTrackId
            }, true);
        }
    }

    if (state.pendingSnapshotDelayIdles > 0 && state.hostSession.sessionId() !== 0 && state.mapping) {
        state.pendingSnapshotDelayIdles--;
        if (state.pendingSnapshotDelayIdles === 0 && !state.activeSnapshot && !hasAnyActiveTouch(state)) {
            enqueueSnapshot(state, state.pendingSnapshotScopeFlags);
        }
    }

    // Drain coalesced continuous parameter/display deltas after an 80 ms settle window.
    if (state.hostSession.sessionId() !== 0 && !state.activeSnapshot &&
        state.pendingSnapshotDelayIdles === 0) {
        for (var ds = 0; ds < TOTAL_SLOTS; ds++) {
            var dCache = state.slots[ds];
            if (dCache.dirtyVolumeDelta &&
                tNow - dCache.lastVolumeMoveMs >= 80 &&
                !isEchoGuarded(state, DOMAIN.MIXER, ds, 0, tNow)) {
                dCache.dirtyVolumeDelta = false;
                emitStripFieldDelta(state, ds, 0, 3, dCache.volume14, dCache.volumeDisplay);
            }
            if (dCache.dirtyPanDelta &&
                tNow - dCache.lastPanMoveMs >= 80 &&
                !isEchoGuarded(state, DOMAIN.MIXER, ds, 1, tNow)) {
                dCache.dirtyPanDelta = false;
                emitStripFieldDelta(state, ds, 1, 3, dCache.pan14, dCache.panDisplay);
            }
        }
        var extKeys = Object.keys(state.extParams);
        for (var ek = 0; ek < extKeys.length; ek++) {
            var ep = state.extParams[extKeys[ek]];
            if (ep.dirtyDelta &&
                (ep.isToggle ||
                    (tNow - ep.lastMoveMs >= 80 &&
                        !isEchoGuarded(state, ep.domain, ep.slot, ep.paramIndex, tNow)))) {
                var incLabel = ep.dirtyLabel;
                ep.dirtyDelta = false;
                ep.dirtyLabel = false;
                emitExtendedParameterDelta(state, ep, incLabel);
            }
        }
    }

    // Drain priority live metadata frames first, then bulk snapshot frames within MAX_FRAMES_PER_IDLE.
    var sentFrames = 0;
    while (state.txLiveMetaQueue.length && sentFrames < MAX_FRAMES_PER_IDLE) {
        var liveFrame = state.txLiveMetaQueue.shift();
        for (var lfIdx = 0; lfIdx < liveFrame.length; lfIdx++) {
            sendWord(device, liveFrame[lfIdx]);
        }
        sentFrames++;
    }
    while (state.txMetadataQueue.length && sentFrames < MAX_FRAMES_PER_IDLE) {
        var metaFrame = state.txMetadataQueue.shift();
        for (var fIdx = 0; fIdx < metaFrame.length; fIdx++) {
            sendWord(device, metaFrame[fIdx]);
        }
        sentFrames++;
    }
    if (!state.txMetadataQueue.length && state.activeSnapshot) {
        console.log('[OMC-DBG] SNAPSHOT done rev=' + state.activeSnapshot.revision + ' ms=' + (nowMs() - (state._snapStartMs || nowMs())));
        state.activeSnapshot = null;
    }
};
