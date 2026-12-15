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
var MAX_FRAMES_IN_FLIGHT = 16;       // Metadata frames sent ahead of the app's confirmation
var FRAME_CONFIRM_TIMEOUT_MS = 80;   // Idle fallback when confirmations are lost
var BANK_SETTLE_MS = 60;             // Strips must stand still this long before a snapshot
var TRANSPORT_MIN_INTERVAL_MS = 50;  // Timecode cap so playback leaves room for display text
var TEXT_MIN_INTERVAL_MS = 60;       // Per-control display text cap while a value is moving
var WRITE_GUARD_MS = 350;            // Suppresses value echo after an app write
var ACTION_HOLD_MS = 45;             // Cubase can miss a press released in the same tick
var FOLLOW_STEP_TIMEOUT_MS = 400;    // A bank that does not move by then is at its end
var FOLLOW_MAX_STEPS = 128;          // Bank steps taken to reach one selected track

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
    VPOT_PRESS: 8,
    AUTOMATION_READ: 9,
    AUTOMATION_WRITE: 10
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

/**
 * Protocol channel types by the name getObjectTypeName returns, as Cubase 16 reported
 * them. A Drum track plays samples like a Sampler track. Other names keep type 0 and
 * are logged once.
 */
var CHANNEL_TYPE_INSTRUMENT = 2;
var CHANNEL_TYPE_SAMPLER = 3;
var CHANNEL_TYPE_MAP = {
    AudioChannel: 1,
    Synth: CHANNEL_TYPE_INSTRUMENT,
    DrumChannel: CHANNEL_TYPE_SAMPLER,
    SamplerChannel: CHANNEL_TYPE_SAMPLER,
    MidiChannel: 4,
    FxChannel: 6,
    OutputChannel: 7
};

/** Channel type names Cubase returned that CHANNEL_TYPE_MAP lacks, logged once each. */
var unknownTypeNames = {};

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
    // Explicit named bidirectional endpoint rules only (never match generic USB MIDI or Gate 0 loopback).
    // Each name needs its own unit: Cubase requires every port pair within one unit to match.
    var numberedSurface = driver.makeDetectionUnit().detectPortPair(input, output);
    if (typeof numberedSurface.expectInputNameContains === 'function' &&
        typeof numberedSurface.expectOutputNameContains === 'function') {
        numberedSurface.expectInputNameContains('OpenMIDIControl Surface');
        numberedSurface.expectOutputNameContains('OpenMIDIControl Surface');
    } else {
        numberedSurface.expectInputNameEquals('OpenMIDIControl Surface');
        numberedSurface.expectOutputNameEquals('OpenMIDIControl Surface');
    }

    var prefixedSurface = driver.makeDetectionUnit().detectPortPair(input, output);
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
log('script loaded');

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

/** Writes rare events to the MIDI Remote Script Console (Studio > MIDI Remote Manager). */
function log(message) {
    if (typeof console === 'undefined' || !console || typeof console.log !== 'function') return;
    var t = nowMs() % 100000;
    console.log('[OMC ' + DRIVER_VERSION + ' ' + t + '] ' + message);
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
        hostTitle: null,
        sentIdentity: null,
        announced: {},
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
        lastVolumeTextMs: 0,
        lastPanTextMs: 0,
        confirmVolume: false,
        confirmPan: false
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
        framesInFlight: [],
        lastFrameConfirmMs: 0,
        seq: 0,
        revision: 0,
        lastMeterTxMs: 0,
        pressedActions: {},
        actionReleasedAtMs: 0,
        lastTransportTxMs: 0,
        slots: slotCaches,
        extParams: {},
        extMsb: { 10: {}, 11: {}, 12: {} },
        extLsb: { 10: {}, 11: {}, 12: {} },
        panMsb: [null, null, null, null, null, null, null, null, null],
        panLsb: [0, 0, 0, 0, 0, 0, 0, 0, 0],
        heldTouches: {},
        remoteWriteGuardUntilMs: {},
        pendingBankAction: null,
        pendingSnapshotScopeFlags: 0,
        stripsChangedMs: 0,
        focusScopeFlags: 0,
        stripTextCursor: 0,
        extTextCursor: 0,
        activeSnapshot: null,
        snapshotSwitches: {},
        bank: {
            bankOffset: 0,
            totalVisibleTracks: 0,
            followLocked: false,
            selectedSlot: -1,
            selectedTrackId: ''
        },
        follow: {
            targetId: '',
            firstAtStep: -1,
            stepAtMs: 0,
            steps: 0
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
        dirtyBank: false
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

function sendNote(device, channel, note, velocity) {
    output.sendMidi(device, [0x90 | (channel & 0x0F), note & 0x7F, velocity & 0x7F]);
}

function stripNoteForField(field) {
    if (field === 'record') return STRIP_BUTTON.RECORD_ARM;
    if (field === 'solo') return STRIP_BUTTON.SOLO;
    if (field === 'mute') return STRIP_BUTTON.MUTE;
    if (field === 'selected') return STRIP_BUTTON.SELECT;
    if (field === 'monitor') return STRIP_BUTTON.MONITOR;
    if (field === 'listen') return STRIP_BUTTON.LISTEN;
    if (field === 'editor') return STRIP_BUTTON.EDITOR;
    if (field === 'instrument') return STRIP_BUTTON.INSTRUMENT;
    if (field === 'read') return STRIP_BUTTON.AUTOMATION_READ;
    if (field === 'write') return STRIP_BUTTON.AUTOMATION_WRITE;
    return -1;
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
        var renamed = cache.hostTitle !== title;
        cache.hostTitle = title;
        cache.title = title || '';
        state.stripsChangedMs = nowMs();
        refreshSlotMetadata(state, mapping, slotIndex);
        // Cubase announces every strip again on many edits, such as switching a Send.
        if (renamed || stripIdentity(cache) !== cache.sentIdentity) emitBankOrRestartSnapshot(state);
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
            var btnNote = stripNoteForField(field);
            if (btnNote >= 0 && surface.mMidiBinding) {
                surface.mMidiBinding.setInputPort(input).bindToNote(slotIndex, btnNote);
            }
            surfaces[field] = surface;
            var binding = page.makeValueBinding(surface, valObj);
            if (btnNote >= 0 && field !== 'selected' &&
                binding && typeof binding.setTypeToggle === 'function') {
                binding.setTypeToggle();
            }

            valObj.mOnProcessValueChange = function (device, mapping, normalized) {
                var state = getState(device);
                var cache = state.slots[slotIndex];
                if (field === 'volume') {
                    cache.volume14 = normalizeTo14(normalized);
                    cache.dirtyVolumeDelta = true;
                    if (isEchoGuarded(state, DOMAIN.MIXER, slotIndex, 0, nowMs())) {
                        cache.confirmVolume = true;
                    } else if (state.hostSession.sessionId() !== 0) {
                        sendPitchBend(device, slotIndex, cache.volume14);
                    }
                } else if (field === 'pan') {
                    cache.pan14 = normalizeTo14(normalized);
                    cache.dirtyPanDelta = true;
                    if (isEchoGuarded(state, DOMAIN.MIXER, slotIndex, 1, nowMs())) {
                        cache.confirmPan = true;
                    } else if (state.hostSession.sessionId() !== 0) {
                        sendCc(device, slotIndex, PAN_MSB_CC, (cache.pan14 >>> 7) & 0x7F);
                        sendCc(device, slotIndex, PAN_LSB_CC, cache.pan14 & 0x7F);
                    }
                } else if (field === 'meter') {
                    cache.meter7 = normalizeTo7(normalized);
                    cache.dirtyMeter = true;
                    serviceOutput(state, device);
                } else if (field === 'clip') {
                    cache.announced.clip = true;
                    var nextClip = normalized >= 0.5;
                    if (cache.clip !== nextClip) {
                        cache.clip = nextClip;
                        cache.dirtyClip = true;
                    }
                } else {
                    var boolVal = normalized >= 0.5;
                    var isFirst = !cache.announced[field];
                    cache.announced[field] = true;
                    if (isFirst || cache[field] !== boolVal) {
                        cache[field] = boolVal;
                        if (field === 'selected' && boolVal) {
                            followSelection(state, mapping);
                        }
                        if (state.hostSession.sessionId() !== 0 && btnNote >= 0) {
                            sendNote(device, slotIndex, btnNote, boolVal ? 127 : 0);
                            if (state.activeSnapshot) {
                                // The snapshot in flight was captured earlier; repeat this switch after it.
                                state.snapshotSwitches[slotIndex + ':' + btnNote] = field;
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
                    cache.dirtyVolumeDelta = true;
                } else if (field === 'pan') {
                    // Preserve host's actual 'Off'/'C'/pan strings verbatim without fabricating values.
                    cache.panDisplay = text == null ? '' : String(text);
                    cache.dirtyPanDelta = true;
                }
                serviceOutput(state, device);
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
            confirm: false,
            lastTextMs: 0
        };
        state.extParams[def.key] = cached;
    }
    return cached;
}

/** MSB controller for an extended parameter; its LSB is always 32 higher. */
function extMsbCc(domain, slot, paramIndex) {
    if (domain === DOMAIN.QUICK_CONTROL) return 16 + slot * 8 + paramIndex;
    if (domain === DOMAIN.EQ) return slot === EQ_BYPASS_SLOT ? 20 : slot * 5 + paramIndex;
    return slot * 4 + paramIndex;
}

function sendExtendedValue(device, cache) {
    var channel = cache.domain === DOMAIN.QUICK_CONTROL ? QC_CHANNEL
        : (cache.domain === DOMAIN.EQ ? EQ_CHANNEL : SEND_CHANNEL);
    var cc = extMsbCc(cache.domain, cache.slot, cache.paramIndex);
    sendCc(device, channel, cc, (cache.value14 >>> 7) & 0x7F);
    sendCc(device, channel, cc + 32, cache.value14 & 0x7F);
}

function registerExtendedParam(domain, slot, paramIndex, hostVal, options) {
    if (!hostVal) return;
    var opts = options || {};
    var key = extParamKey(domain, slot, paramIndex);
    var defaultLabel = opts.defaultLabel || '';
    var sv = driver.mSurface.makeCustomValueVariable(
        'OMC Ext ' + domain + ' ' + slot + ' ' + paramIndex
    );
    // Switches stay absolute: the press handler flips the host's real state itself.
    page.makeValueBinding(sv, hostVal);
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
            cache.dirtyLabel = true;
            cache.dirtyDelta = true;
        }
    };

    hostVal.mOnProcessValueChange = function (device, mapping, normalized) {
        var state = getState(device);
        var cache = getOrCreateExtParamCache(state, def);
        cache.value14 = normalizeTo14(normalized);
        cache.dirtyDelta = true;
        if (!def.isToggle && isEchoGuarded(state, domain, slot, paramIndex, nowMs())) {
            cache.confirm = true;
        } else if (state.hostSession.sessionId() !== 0) {
            sendExtendedValue(device, cache);
        }
    };

    hostVal.mOnDisplayValueChange = function (device, mapping, text, units) {
        var state = getState(device);
        var cache = getOrCreateExtParamCache(state, def);
        cache.display = text == null ? '' : String(text);
        if (units != null) {
            cache.units = String(units);
        }
        if (!def.isToggle) cache.dirtyDelta = true;
        serviceOutput(state, device);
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
            followSelection(state, mapping);
            serviceOutput(state, device);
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
// The name Cubase 15 and 16 list in README_v1.html. Cubase binds any name, but an
// unknown command never runs.
var clipResetBinding = page.makeCommandBinding
    ? safeCall(page, 'makeCommandBinding', [clipResetSurface, 'Mixer', 'Meters: Reset'])
    : null;
if (clipResetBinding) {
    actionSurfaces.clipReset = clipResetSurface;
    actionSurfaces.clipResetBinding = clipResetBinding;
}

var transportSurfaces = {};
function bindTransportValue(key, actionIdx, hostVal) {
    if (!hostVal) return;
    var sv = driver.mSurface.makeCustomValueVariable('OMC Transport ' + key);
    if (actionIdx >= 0 && actionIdx <= 5 && sv.mMidiBinding) {
        sv.mMidiBinding.setInputPort(input).bindToNote(TRANSPORT_CHANNEL, actionIdx);
    }
    var binding = page.makeValueBinding(sv, hostVal);
    if (binding && typeof binding.setTypeToggle === 'function' &&
        (key === 'cycle' || key === 'metronome' || key === 'record' || key === 'play' || key === 'stop')) {
        binding.setTypeToggle();
    }
    hostVal.mOnProcessValueChange = function (device, mapping, normalized) {
        var state = getState(device);
        var next = normalized >= 0.5;
        if (state.transport[key] !== next) {
            state.transport[key] = next;
            if (state.hostSession.sessionId() !== 0 && actionIdx >= 0 && actionIdx <= 5) {
                sendNote(device, TRANSPORT_CHANNEL, actionIdx, next ? 127 : 0);
            } else {
                state.dirtyTransport = true;
            }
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
                serviceOutput(state, device);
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
        if (emitChanged && (cache.availability !== prevAvail ||
            cache.value14 !== prevVal || cache.display !== prevDisp)) {
            if (cache.availability !== prevAvail) cache.dirtyLabel = true;
            cache.dirtyDelta = true;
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
            if (typeName && !CHANNEL_TYPE_MAP[typeName] && !unknownTypeNames[typeName]) {
                unknownTypeNames[typeName] = true;
                log('unknown channel type: ' + typeName + ' (' + cache.title + ')');
            }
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
    // Read values can be older or newer than the callbacks. Storing one would hide the
    // next change from the app, so they only fill in what Cubase has not announced yet.
    function syncBool(fieldName) {
        var sv = desc.surfaces[fieldName];
        if (!sv || cache.announced[fieldName]) return;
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

/**
 * Buttons a strip offers: only an Instrument track opens its instrument. Sampler and
 * Drum tracks edit theirs in the lower zone, so Cubase's instrument button does nothing.
 */
function stripAvailability(mask, channelType) {
    var hasInstrument = channelType === 0 || channelType === CHANNEL_TYPE_INSTRUMENT;
    return hasInstrument ? mask : (mask & ~STRIP_FLAG.INSTRUMENT_OPEN);
}

function stripIdentity(cache) {
    return [cache.trackId, cache.mixerIndex, cache.channelType, cache.title].join('\n');
}

function updateBankState(state, mapping) {
    if (!mapping) return;
    var firstIdx = -1;
    var selectedSlot = -1;
    var selectedId = readSelectedTrackId(mapping);
    for (var i = 0; i < STRIP_COUNT; i++) {
        refreshSlotMetadata(state, mapping, i);
        var c = state.slots[i];
        if (c.trackId && firstIdx < 0 && c.mixerIndex >= 0) {
            firstIdx = c.mixerIndex;
        }
        // SELECT lamps lag behind a moving bank, so the track's identity decides.
        if (c.trackId && (selectedId ? c.trackId === selectedId : c.selected)) {
            selectedSlot = i;
        }
    }
    state.bank.bankOffset = firstIdx >= 0 ? firstIdx : 0;
    state.bank.selectedSlot = selectedSlot;
    state.bank.selectedTrackId = selectedId;
    state.dirtyBank = true;
}

/** Reports the selected track; a different one brings its own parameter values. */
function followSelection(state, mapping) {
    var prevSelected = state.bank.selectedTrackId;
    updateBankState(state, mapping);
    if (state.bank.selectedTrackId !== prevSelected) {
        armFollow(state);
        if (state.hostSession.sessionId() !== 0) {
            refreshExtendedParameters(state, mapping, true);
        }
    }
}

function readMixerIndex(access, channel, mapping) {
    if (!access || !channel || !mapping) return -1;
    var runtime = safeCall(channel, 'getRuntimeID', [mapping]);
    if (runtime === null || runtime === undefined) return -1;
    var idx = safeCall(access, 'getMixerChannelIndex', [mapping, runtime]);
    return typeof idx === 'number' ? idx : -1;
}

/** Brings the selected track onto a strip, unless the app locked the bank. */
function armFollow(state) {
    var follow = state.follow;
    follow.targetId = state.bank.selectedTrackId;
    follow.firstAtStep = -1;
    follow.steps = 0;
    if (follow.targetId) log('follow: start, track ' + follow.targetId);
}

function stopFollow(state, reason) {
    if (state.follow.targetId) {
        log('follow: stop after ' + state.follow.steps + ' steps, ' + (reason || 'bank button'));
    }
    state.follow.targetId = '';
}

/** Moves the bank one step at a time until the selected track is on a strip. */
function stepFollow(state, tNow) {
    var follow = state.follow;
    var mapping = state.mapping;
    if (!follow.targetId || !mapping) return;
    if (state.bank.followLocked || readSelectedTrackId(mapping) !== follow.targetId) {
        stopFollow(state, state.bank.followLocked ? 'locked' : 'selection changed');
        return;
    }
    var first = -1;
    var last = -1;
    for (var i = 0; i < STRIP_COUNT; i++) {
        var id = readTrackId(i, mapping);
        if (!id) continue;
        if (id === follow.targetId) {
            stopFollow(state, 'track is on strip ' + (i + 1));
            return;
        }
        var idx = readMixerIndex(slots[i].access, slots[i].channel, mapping);
        if (idx < 0) continue;
        if (first < 0 || idx < first) first = idx;
        if (idx > last) last = idx;
    }
    if (hasAnyActiveTouch(state) || Object.keys(state.pressedActions).length > 0) return;
    // A press in the tick of the last release is lost, so the next step waits.
    if (tNow - state.actionReleasedAtMs < ACTION_HOLD_MS) return;
    if (follow.firstAtStep >= 0 && first === follow.firstAtStep) {
        // Cubase moves the bank a little later; one that stays put is at its end.
        if (tNow - follow.stepAtMs >= FOLLOW_STEP_TIMEOUT_MS) stopFollow(state, 'bank did not move');
        return;
    }
    // A direct link to the selected track makes Cubase drop the surface on Reload
    // Scripts, so a strip's link looks the selected track up.
    var target = readMixerIndex(slots[0].access, selectedHostChannel, mapping);
    // A track between the strips is hidden, or no mixer channel: the bank cannot show it.
    if (first < 0 || target < 0 || (target >= first && target <= last) ||
        follow.steps >= FOLLOW_MAX_STEPS) {
        stopFollow(state, 'cannot reach it (strips ' + first + '-' + last + ', track ' + target + ')');
        return;
    }
    var step = target < first ? 'prevBank' : 'nextBank';
    log('follow: ' + step + ' (strips ' + first + '-' + last + ', track ' + target + ')');
    if (!triggerSurfaceAction(state, step)) {
        stopFollow(state, 'no bank action');
        return;
    }
    follow.steps += 1;
    follow.firstAtStep = first;
    follow.stepAtMs = tNow;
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
    state.pendingSnapshotScopeFlags = 0;
    state.snapshotSwitches = {};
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
            c.sentIdentity = stripIdentity(c);
            sendEnvelope(state, Omc.METADATA_CHANNEL, Omc.MSG.STRIP_STATE, {
                revision: rev,
                slot: i,
                present: isPresent,
                channelType: c.channelType,
                mixerIndex: c.mixerIndex,
                availabilityMask: isPresent ? stripAvailability(mask, c.channelType) : 0,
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
}

function emitBankOrRestartSnapshot(state) {
    if (state.hostSession.sessionId() === 0 || !state.mapping) return;
    if (state.activeSnapshot) {
        holdSnapshot(state);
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
    }
    // Selected-track parameters follow through their own live updates, so strips are enough here.
    // It starts once the strips stand still and active touches are released.
    state.pendingSnapshotScopeFlags |= 0x03;
}

/** Drops the unsent rest of an outdated snapshot; a fresh one follows once strips settle. */
function holdSnapshot(state) {
    state.activeSnapshot.outdated = true;
    state.txMetadataQueue = [];
}

/** Scope of a snapshot the app still waits for, so a newer request cannot replace it. */
function unfinishedSnapshotScope(state) {
    return state.pendingSnapshotScopeFlags |
        (state.activeSnapshot ? state.activeSnapshot.scopeFlags : 0);
}

/** Holds a running snapshot when what it describes has changed underneath it. */
function checkSnapshotIdentity(state, tNow) {
    var snapshot = state.activeSnapshot;
    if (!snapshot || snapshot.outdated || !state.mapping) return;
    for (var s = 0; s < TOTAL_SLOTS; s++) {
        if (readTrackId(s, state.mapping) !== snapshot.trackIds[s]) {
            state.stripsChangedMs = tNow;
            holdSnapshot(state);
            return;
        }
    }
    // Strips stay valid when only the selection moves; its parameters do not.
    if ((snapshot.scopeFlags & 0x1C) !== 0 &&
        readSelectedTrackId(state.mapping) !== snapshot.selectedTrackId) {
        holdSnapshot(state);
    }
}

function startSettledSnapshot(state, tNow) {
    if (!state.mapping || tNow - state.stripsChangedMs < BANK_SETTLE_MS) return;
    if (state.activeSnapshot) {
        if (state.activeSnapshot.outdated) enqueueSnapshot(state, unfinishedSnapshotScope(state));
    } else if (state.pendingSnapshotScopeFlags !== 0 && !hasAnyActiveTouch(state)) {
        enqueueSnapshot(state, state.pendingSnapshotScopeFlags);
    }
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
    if (state.pressedActions[key] !== undefined) sv.setProcessValue(state.device, 0);
    sv.setProcessValue(state.device, 1);
    state.pressedActions[key] = nowMs();
    return true;
}

/** Releases host actions once Cubase has had time to notice the press. */
function releaseSurfaceActions(state, force) {
    var keys = Object.keys(state.pressedActions);
    for (var i = 0; i < keys.length; i++) {
        if (!force && nowMs() - state.pressedActions[keys[i]] < ACTION_HOLD_MS) continue;
        delete state.pressedActions[keys[i]];
        actionSurfaces[keys[i]].setProcessValue(state.device, 0);
        state.actionReleasedAtMs = nowMs();
    }
}

/** Cubase needs the active mapping here: without it canPerform throws. */
function canPerformCommand(binding, mapping) {
    if (!binding) return true;
    if (typeof binding.canPerform === 'function') {
        return !!mapping && !!binding.canPerform(mapping);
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
        state.remoteWriteGuardUntilMs[key] = nowMs() + WRITE_GUARD_MS;
        if (paramIndex === 0) state.slots[slot].confirmVolume = true;
        else state.slots[slot].confirmPan = true;
        sv.setProcessValue(state.device, clamp14(value14) / 16383);
        return true;
    }
    var extDef = extParamDefsByKey[extParamKey(domain, slot, paramIndex)];
    if (!extDef || !extDef.surface || typeof extDef.surface.setProcessValue !== 'function') {
        return false;
    }
    if (!extDef.isToggle) {
        state.remoteWriteGuardUntilMs[key] = nowMs() + WRITE_GUARD_MS;
        getOrCreateExtParamCache(state, extDef).confirm = true;
    }
    var val14 = clamp14(value14);
    var normVal = extDef.isToggle ? (val14 >= 8192 ? 1 : 0) : (val14 / 16383);
    extDef.surface.setProcessValue(state.device, normVal);
    return true;
}

function executeActionCode(state, payload, envelope) {
    var code = payload.actionCode;
    if (code === ACTION_CODE.CLIP_RESET) {
        if (!canPerformCommand(actionSurfaces.clipResetBinding, state.mapping)) {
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
        armFollow(state);
        return;
    }
    // Banking by hand wins over following the selection.
    stopFollow(state);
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
            state.pendingSnapshotScopeFlags = 0;
            state.activeSnapshot = null;
            state.framesInFlight = [];
            log('app session ' + state.hostSession.sessionId() + ' started');
            // A lock belongs to the app session that set it.
            state.bank.followLocked = false;
        }
        if (resHello.replyBytes) {
            queueEnvelope(state, Omc.CONTROL_CHANNEL, resHello.replyBytes);
        }
        return;
    }

    if (sessionId === 0 || envelope.sessionId !== sessionId) {
        return;
    }


    if (envelope.type === Omc.MSG.GOODBYE) {
        log('app session ' + sessionId + ' ended');
        state.txControlQueue = [];
        state.txLiveMetaQueue = [];
        state.txMetadataQueue = [];
        state.heldTouches = {};
        state.remoteWriteGuardUntilMs = {};
        state.pendingBankAction = null;
        state.pendingSnapshotScopeFlags = 0;
        state.activeSnapshot = null;
        state.framesInFlight = [];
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
        if ((payload.scopeFlags & 0x01) === 0) {
            // A domain-only request comes from the page on screen; keep its text fresh first.
            state.focusScopeFlags = payload.scopeFlags & 0x1C;
        }
        enqueueSnapshot(state, payload.scopeFlags | unfinishedSnapshotScope(state));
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
    } else if (envelope.type === Omc.MSG.GESTURE_END && res.accepted && !res.duplicate) {
        var endKey = touchKey(payload.domain, payload.slot, payload.paramIndex);
        var heldEntry = state.heldTouches[endKey];
        delete state.heldTouches[endKey];
        state.remoteWriteGuardUntilMs[endKey] = nowMs() + 250;
        // The app sends the last position of a fader or slider as a live value, in order with
        // the next drag. The release comes on the confirmed lane, up to 1.5 s behind them during
        // playback, so its final value would undo a drag that already followed it.
        var endDef = extParamDefsByKey[extParamKey(payload.domain, payload.slot, payload.paramIndex)];
        var sentLive = payload.domain === DOMAIN.MIXER
            ? payload.paramIndex === 0
            : !(endDef && endDef.isToggle);
        if (heldEntry && !heldEntry.suspended && !payload.cancelled && !sentLive) {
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
                    sendWord(device, ev.replyUmp);
                } else if (ev.kind === 'link_ack') {
                    sendWord(device, ev.replyUmp);
                } else if (ev.kind === 'envelope') {
                    sendWord(device, ev.ackUmp);
                    handleInboundEnvelope(state, channel, ev.envelope);
                    serviceOutput(state, device);
                } else if (channel === Omc.METADATA_CHANNEL && ev.marker !== undefined) {
                    confirmFrames(state, ev.marker);
                    serviceOutput(state, device);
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
            stopFollow(state);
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

bindTransportNote(TRANSPORT_ACTION.BANK_LEFT, 'prevBank');
bindTransportNote(TRANSPORT_ACTION.BANK_RIGHT, 'nextBank');
bindTransportNote(TRANSPORT_ACTION.CHANNEL_LEFT, 'shiftLeft');
bindTransportNote(TRANSPORT_ACTION.CHANNEL_RIGHT, 'shiftRight');

function bindNavigationNote(note, commandName) {
    if (!page.makeCommandBinding) return;
    var sv = driver.mSurface.makeCustomValueVariable('OMC Navigate ' + commandName);
    sv.mMidiBinding.setInputPort(input).bindToNote(TRANSPORT_CHANNEL, note);
    safeCall(page, 'makeCommandBinding', [sv, 'Navigate', commandName]);
}
bindNavigationNote(TRANSPORT_ACTION.UP, 'Up');
bindNavigationNote(TRANSPORT_ACTION.DOWN, 'Down');
bindNavigationNote(TRANSPORT_ACTION.LEFT, 'Left');
bindNavigationNote(TRANSPORT_ACTION.RIGHT, 'Right');

function bindExtendedCcChannel(channel, domain, minMsbCc, maxMsbCc, decodeFn) {
    for (var ccIdx = minMsbCc; ccIdx <= maxMsbCc; ccIdx++) {
        (function (msbCc) {
            var target = decodeFn(msbCc);
            var targetKey = extParamKey(domain, target.slot, target.paramIndex);
            function isToggleTarget() {
                return !!extParamDefsByKey[targetKey] && extParamDefsByKey[targetKey].isToggle;
            }
            var msbIn = driver.mSurface.makeCustomValueVariable(
                'OMC-HP ext msb ch' + channel + ' cc' + msbCc
            );
            msbIn.mMidiBinding.setInputPort(input).bindToControlChange(channel, msbCc);
            msbIn.mOnProcessValueChange = function (device, normalized) {
                var state = getState(device);
                var wasPressed = (state.extMsb[channel][msbCc] || 0) >= 64;
                state.extMsb[channel][msbCc] = normalizeTo7(normalized);
                if (state.hostSession.sessionId() === 0) return;
                if (isToggleTarget()) {
                    if (wasPressed || normalized < 0.5) return;
                    var current = getOrCreateExtParamCache(state, extParamDefsByKey[targetKey]);
                    applyContinuousWrite(state, domain, target.slot, target.paramIndex,
                        current.value14 >= 8192 ? 0 : 16383);
                    return;
                }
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
                if (state.hostSession.sessionId() === 0 || isToggleTarget()) return;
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
    log('device activated');
    getState(device);
};

driver.mOnDeactivate = function (device) {
    log('device deactivated');
    sessions = sessions.filter(function (s) { return s.device !== device; });
};

page.mOnActivate = function (device, mapping) {
    log('page activated');
    var state = getState(device);
    state.mapping = mapping;
    for (var i = 0; i < slots.length; i++) {
        safeCall(slots[i].access, 'activate', [mapping]);
        refreshSlotMetadata(state, mapping, i);
    }
    updateBankState(state, mapping);
    armFollow(state);
    refreshExtendedParameters(state, mapping);
    if (state.hostSession.sessionId() !== 0) {
        enqueueSnapshot(state, 0xFF);
    }
};

page.mOnDeactivate = function (device, mapping) {
    log('page deactivated');
    for (var i = 0; i < slots.length; i++) {
        safeCall(slots[i].access, 'deactivate', [mapping]);
    }
    var state = getState(device);
    stopFollow(state, 'page deactivated');
    releaseSurfaceActions(state, true);
    state.mapping = null;
    state.controlRx.reset();
    state.metadataRx.reset();
    state.txControlQueue = [];
    state.txMetadataQueue = [];
    state.heldTouches = {};
    state.pendingBankAction = null;
    state.activeSnapshot = null;
};

function hasLiveRoom(state, limit) {
    return state.txLiveMetaQueue.length < limit;
}

/** Re-sends the host's own value once an app write has settled (stepped or clamped parameters). */
function confirmSettledWrites(state, device, tNow) {
    var i;
    for (i = 0; i < TOTAL_SLOTS; i++) {
        var strip = state.slots[i];
        if (strip.confirmVolume && !isEchoGuarded(state, DOMAIN.MIXER, i, 0, tNow)) {
            strip.confirmVolume = false;
            strip.dirtyVolumeDelta = true;
            sendPitchBend(device, i, strip.volume14);
        }
        if (strip.confirmPan && !isEchoGuarded(state, DOMAIN.MIXER, i, 1, tNow)) {
            strip.confirmPan = false;
            strip.dirtyPanDelta = true;
            sendCc(device, i, PAN_MSB_CC, (strip.pan14 >>> 7) & 0x7F);
            sendCc(device, i, PAN_LSB_CC, strip.pan14 & 0x7F);
        }
    }
    for (i = 0; i < extParamDefs.length; i++) {
        var param = state.extParams[extParamDefs[i].key];
        if (param && param.confirm &&
            !isEchoGuarded(state, param.domain, param.slot, param.paramIndex, tNow)) {
            param.confirm = false;
            param.dirtyDelta = true;
            sendExtendedValue(device, param);
        }
    }
}

/** Reads a surface variable that mirrors the host; returns null while it stands still. */
function pollMovedValue(surface, device, cache, polledKey) {
    var value = safeCall(surface, 'getProcessValue', [device]);
    if (typeof value !== 'number') return null;
    var value14 = normalizeTo14(value);
    var before = cache[polledKey];
    cache[polledKey] = value14;
    return before === undefined || before === value14 ? null : value14;
}

/** Sends host moves that arrived without a value callback, as some mouse drags do. */
function pollSilentMoves(state, device, tNow) {
    if (state.pendingSnapshotScopeFlags !== 0) return;
    var i;
    var moved;
    for (i = 0; i < TOTAL_SLOTS; i++) {
        var strip = state.slots[i];
        var surfaces = slots[i].surfaces;
        moved = pollMovedValue(surfaces.volume, device, strip, 'polledVolume14');
        if (moved !== null && moved !== strip.volume14 &&
            !isEchoGuarded(state, DOMAIN.MIXER, i, 0, tNow)) {
            strip.volume14 = moved;
            strip.volumeDisplay = readDisplay(surfaces.volume, device, strip.volumeDisplay);
            strip.dirtyVolumeDelta = true;
            sendPitchBend(device, i, moved);
        }
        moved = pollMovedValue(surfaces.pan, device, strip, 'polledPan14');
        if (moved !== null && moved !== strip.pan14 &&
            !isEchoGuarded(state, DOMAIN.MIXER, i, 1, tNow)) {
            strip.pan14 = moved;
            strip.panDisplay = readDisplay(surfaces.pan, device, strip.panDisplay);
            strip.dirtyPanDelta = true;
            sendCc(device, i, PAN_MSB_CC, (moved >>> 7) & 0x7F);
            sendCc(device, i, PAN_LSB_CC, moved & 0x7F);
        }
    }
    for (i = 0; i < extParamDefs.length; i++) {
        var def = extParamDefs[i];
        var param = getOrCreateExtParamCache(state, def);
        moved = pollMovedValue(def.surface, device, param, 'polled14');
        if (moved !== null && moved !== param.value14 &&
            !isEchoGuarded(state, def.domain, def.slot, def.paramIndex, tNow)) {
            param.value14 = moved;
            param.display = readDisplay(def.surface, device, param.display);
            param.dirtyDelta = true;
            sendExtendedValue(device, param);
        }
    }
}

function readDisplay(surface, device, fallback) {
    var text = safeCall(surface, 'getDisplayValue', [device]);
    return text == null ? fallback : String(text);
}

/**
 * Streams display text while values move, limited per control and by queue depth.
 * Strips stop at half the queue so moving faders cannot starve parameter text.
 */
function emitLiveText(state, tNow) {
    var i;
    if (state.pendingSnapshotScopeFlags === 0) {
        var firstSlot = state.stripTextCursor;
        for (i = 0; i < TOTAL_SLOTS && hasLiveRoom(state, MAX_FRAMES_IN_FLIGHT / 2); i++) {
            var slot = (firstSlot + i) % TOTAL_SLOTS;
            var strip = state.slots[slot];
            state.stripTextCursor = (slot + 1) % TOTAL_SLOTS;
            if (strip.dirtyVolumeDelta && tNow - strip.lastVolumeTextMs >= TEXT_MIN_INTERVAL_MS) {
                strip.dirtyVolumeDelta = false;
                strip.lastVolumeTextMs = tNow;
                emitStripFieldDelta(state, slot, 0, 3, strip.volume14, strip.volumeDisplay);
            }
            if (strip.dirtyPanDelta && tNow - strip.lastPanTextMs >= TEXT_MIN_INTERVAL_MS) {
                strip.dirtyPanDelta = false;
                strip.lastPanTextMs = tNow;
                emitStripFieldDelta(state, slot, 1, 3, strip.pan14, strip.panDisplay);
            }
        }
    }
    var total = extParamDefs.length;
    var start = state.extTextCursor;
    for (var pass = 0; pass < 2; pass++) {
        for (i = 0; i < total && hasLiveRoom(state, MAX_FRAMES_IN_FLIGHT); i++) {
            var index = (start + i) % total;
            var def = extParamDefs[index];
            if (scopeIncludesDomain(state.focusScopeFlags, def.domain) !== (pass === 0)) continue;
            var param = state.extParams[def.key];
            if (!param || !param.dirtyDelta || tNow - param.lastTextMs < TEXT_MIN_INTERVAL_MS) continue;
            var includeLabel = param.dirtyLabel;
            param.dirtyDelta = false;
            param.dirtyLabel = false;
            param.lastTextMs = tNow;
            state.extTextCursor = (index + 1) % total;
            emitExtendedParameterDelta(state, param, includeLabel);
        }
    }
}

function repeatSnapshotSwitches(state, device) {
    var keys = Object.keys(state.snapshotSwitches);
    for (var i = 0; i < keys.length; i++) {
        var parts = keys[i].split(':');
        var slot = Number(parts[0]);
        var lit = state.slots[slot][state.snapshotSwitches[keys[i]]];
        sendNote(device, slot, Number(parts[1]), lit ? 127 : 0);
    }
    state.snapshotSwitches = {};
}

/**
 * Drops confirmed frames from the window. Cubase keeps only the newest of several
 * confirmations per tick, so one covers everything sent before it.
 */
function confirmFrames(state, marker) {
    var index = state.framesInFlight.indexOf(marker);
    if (index < 0) return;
    state.framesInFlight.splice(0, index + 1);
    state.lastFrameConfirmMs = nowMs();
}

function sendFrame(device, frame) {
    for (var i = 0; i < frame.length; i++) {
        sendWord(device, frame[i]);
    }
}

/** Sends metadata while the app keeps up: live frames first, then the snapshot. */
function pumpMetadata(state, device) {
    while (state.framesInFlight.length < MAX_FRAMES_IN_FLIGHT) {
        var frame = state.txLiveMetaQueue.length
            ? state.txLiveMetaQueue.shift()
            : state.txMetadataQueue.shift();
        if (!frame) break;
        if (!state.framesInFlight.length) state.lastFrameConfirmMs = nowMs();
        sendFrame(device, frame);
        state.framesInFlight.push(frame[frame.length - 1] & 0x7F);
    }
    if (state.activeSnapshot && !state.activeSnapshot.outdated && !state.txMetadataQueue.length) {
        state.activeSnapshot = null;
        repeatSnapshotSwitches(state, device);
    }
}

function emitMeters(state, device, tNow) {
    if (tNow - state.lastMeterTxMs < METER_MIN_INTERVAL_MS) return;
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
        // Reset Meters clears Cubase's clip lights without a callback. Clips themselves
        // arrive through it, so a read only clears a light.
        var clipSv = slots[m].surfaces.clip;
        if (clipSv && slotCache.clip) {
            var polledClip = safeCall(clipSv, 'getProcessValue', [device]);
            if (typeof polledClip === 'number' && polledClip < 0.5) {
                slotCache.clip = false;
                slotCache.dirtyClip = true;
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

function emitTransportAndBank(state, tNow) {
    if (state.dirtyTransport && tNow - state.lastTransportTxMs >= TRANSPORT_MIN_INTERVAL_MS) {
        state.dirtyTransport = false;
        state.lastTransportTxMs = tNow;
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

/**
 * Sends whatever is due. Cubase runs mOnIdle only about every 110 ms, so host
 * callbacks and app messages call this too; every stream keeps its own rate cap.
 */
function serviceOutput(state, device) {
    var tNow = nowMs();
    while (state.txControlQueue.length) {
        sendFrame(device, state.txControlQueue.shift());
    }
    if (state.hostSession.sessionId() === 0) return;
    emitMeters(state, device, tNow);
    startSettledSnapshot(state, tNow);
    if (!state.activeSnapshot) {
        emitTransportAndBank(state, tNow);
        emitLiveText(state, tNow);
    }
    pumpMetadata(state, device);
}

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
    releaseSurfaceActions(state, false);
    flushPendingBankAction(state);

    if (state.hostSession.sessionId() !== 0) {
        checkSnapshotIdentity(state, tNow);
        if (state.mapping && !state.activeSnapshot &&
            readSelectedTrackId(state.mapping) !== state.bank.selectedTrackId) {
            followSelection(state, state.mapping);
        }
        stepFollow(state, tNow);
        pollSilentMoves(state, device, tNow);
        confirmSettledWrites(state, device, tNow);
        if (tNow - state.lastFrameConfirmMs >= FRAME_CONFIRM_TIMEOUT_MS) {
            state.framesInFlight = [];
        }
    }
    serviceOutput(state, device);
};
