// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

/* Cubase MIDI Remote feasibility probe. Only the dedicated loopback auto-detects. */
var probeVersion = '0.2.6';
var api = require('midiremote_api_v1');
var driver = api.makeDeviceDriver('PetersDigital', 'OMC-Gate0', 'Peters Digital');
var input = driver.mPorts.makeMidiInput('Gate 0 input');
var output = driver.mPorts.makeMidiOutput('Gate 0 output');
var loopback = driver.makeDetectionUnit().detectPortPair(input, output);
loopback.expectInputNameEquals('OpenMIDIControl Gate 0 (A)');
loopback.expectOutputNameEquals('OpenMIDIControl Gate 0 (A)');
var page = driver.mMapping.makePage('Gate 0');
var host = page.mHostAccess;
var zone = host.mMixConsole.makeMixerBankZone('Gate 0 strips');
var outputs = host.mMixConsole.makeMixerBankZone('Gate 0 output channels');
var selected = host.mTrackSelection.mMixerChannel;
var timeDisplay = host.mTransport && host.mTransport.mTimeDisplay;
var strips = [];
var sessions = [];
var status = 0xbf;
var beginCc = 114;
var endCc = 115;

zone.excludeInputChannels().excludeOutputChannels();
if (typeof zone.setFollowVisibility === 'function') zone.setFollowVisibility(true);
outputs.includeOutputChannels();

function log(event, detail) {
    console.log('OMC_GATE0 ' + event + ' ' + JSON.stringify(detail));
}

function makeSession(device) {
    return {
        device: device, mapping: null, records: {}, transport: {}, frame: null,
        lastFrame: null, queue: [], framesPerIdle: 1, sequence: 0, idlePrevious: 0,
        idleCount: 0, idleSum: 0, idleMax: 0, heldId: null, rawSweep: null,
        countedCommands: new Array(128), commandCount: 0, heldVolume: null
    };
}

function session(device) {
    for (var index = 0; index < sessions.length; index++) {
        if (sessions[index].device === device) return sessions[index];
    }
    var state = makeSession(device);
    sessions.push(state);
    return state;
}

function read(object, method, args) {
    if (!object || typeof object[method] !== 'function') return null;
    var result = object[method].apply(object, args);
    return result === undefined ? null : result;
}

function send(device, cc, value) {
    output.sendMidi(device, [status, cc, value]);
}

// CRC-8/ATM. The marker is covered so mixed chunks cannot silently validate.
function checksum(marker, bytes, count) {
    var crc = marker;
    for (var index = 0; index < count; index++) {
        crc ^= bytes[index];
        for (var bit = 0; bit < 8; bit++) {
            crc = ((crc << 1) ^ (crc & 128 ? 7 : 0)) & 255;
        }
    }
    return crc;
}

function pack(bytes) {
    var result = [];
    for (var index = 0; index < 9; index += 3) {
        var word = (bytes[index] << 16) | (bytes[index + 1] << 8) | bytes[index + 2];
        result.push(word >> 18, (word >> 12) & 63, (word >> 6) & 63, word & 63);
    }
    return result;
}

function unpack(symbols) {
    var bytes = [];
    for (var index = 0; index < 12; index += 4) {
        var word = (symbols[index] << 18) | (symbols[index + 1] << 12) |
            (symbols[index + 2] << 6) | symbols[index + 3];
        bytes.push(word >> 16, (word >> 8) & 255, word & 255);
    }
    return bytes;
}

function frameMessages(marker, bytes) {
    var body = [bytes.length].concat(bytes);
    while (body.length < 8) body.push(0);
    body.push(checksum(marker, body, 8));
    var symbols = pack(body);
    var messages = [[beginCc, marker]];
    for (var index = 0; index < symbols.length; index++) {
        messages.push([102 + index, symbols[index] | ((marker & 1) << 6)]);
    }
    messages.push([endCc, marker]);
    return messages;
}

function completeFrame(state, marker) {
    var frame = state.frame;
    state.frame = null;
    if (!frame || frame.marker !== marker || frame.count !== 12) {
        log('frame_incomplete', marker);
        return;
    }
    var bytes = unpack(frame.symbols);
    if (bytes[0] > 7 || bytes[8] !== checksum(marker, bytes, 8)) {
        log('frame_invalid', marker);
        return;
    }
    var payload = bytes.slice(1, 1 + bytes[0]);
    log('frame_in', { marker: marker, bytes: payload, repeated: state.lastFrame === marker });
    state.lastFrame = marker;
    send(state.device, 116, marker);
    if (payload.length === 3 && payload[0] === 0x47 && payload[1] === 0x30 &&
        payload[2] > 0 && payload[2] < 128) {
        var commandId = payload[2];
        var firstDelivery = !state.countedCommands[commandId];
        if (firstDelivery) {
            state.countedCommands[commandId] = true;
            state.commandCount++;
        }
        log('command_probe', { id: commandId, marker: marker,
            applied: firstDelivery, count: state.commandCount });
        send(state.device, 120, state.commandCount);
    }
}

function receiveSymbol(state, cc, value) {
    var frame = state.frame;
    if (!frame || (value >> 6) !== (frame.marker & 1)) return;
    var index = cc - 102;
    if (frame.symbols[index] === undefined) frame.count++;
    frame.symbols[index] = value & 63;
}

function recordFor(state, key, id) {
    var record = state.records[key];
    if (!record || record.id !== id) {
        record = { id: id, values: {} };
        if (id) state.records[key] = record;
    }
    return record;
}

function channelId(channel, mapping) {
    return read(channel, 'getUniqueIDString', [mapping]) || null;
}

function inspectChannel(channel, access, mapping) {
    var id = channelId(channel, mapping);
    var runtime = read(channel, 'getRuntimeID', [mapping]);
    return {
        id: id,
        title: id && runtime !== null ? read(access, 'getObjectTitle', [mapping, runtime]) : null,
        index: id && runtime !== null ? read(access, 'getMixerChannelIndex', [mapping, runtime]) : null,
        type: id && runtime !== null ? read(access, 'getObjectTypeName', [mapping, runtime]) : null,
        visible: id && runtime !== null ? read(access, 'isMixerChannelVisible', [mapping, runtime]) : null
    };
}

function watch(channel, key) {
    var access = read(host, 'makeDirectAccess', [channel]);
    var surfaces = {};
    var values = channel.mValue;
    var fields = {
        volume: 'mVolume', pan: 'mPan', mute: 'mMute', solo: 'mSolo',
        record: 'mRecordEnable', monitor: 'mMonitorEnable', selected: 'mSelected',
        read: 'mAutomationRead', write: 'mAutomationWrite', meter: 'mVUMeter',
        clip: 'mVUMeterClip', editor: 'mEditorOpen', instrument: 'mInstrumentOpen'
    };
    channel.mOnTitleChange = function (device, mapping, title) {
        var id = channelId(channel, mapping);
        recordFor(session(device), key, id).title = title;
        log('title', { slot: key, id: id, title: title });
    };
    channel.mOnColorChange = function (device, mapping, r, g, b, a, active) {
        recordFor(session(device), key, channelId(channel, mapping)).color =
            { rgba: [r, g, b, a], active: active };
    };
    Object.keys(fields).forEach(function (field) {
        var value = values[fields[field]];
        if (!value) return;
        var surface = driver.mSurface.makeCustomValueVariable(key + ' ' + field);
        surfaces[field] = surface;
        page.makeValueBinding(surface, value);
        value.mOnProcessValueChange = function (device, mapping, normalized) {
            var record = recordFor(session(device), key, channelId(channel, mapping));
            var parameter = record.values[field] || {};
            parameter.callback = normalized;
            record.values[field] = parameter;
        };
        value.mOnDisplayValueChange = function (device, mapping, text, units) {
            var record = recordFor(session(device), key, channelId(channel, mapping));
            var parameter = record.values[field] || {};
            parameter.display = text;
            parameter.units = units;
            record.values[field] = parameter;
        };
    });
    return { channel: channel, key: key, access: access, surfaces: surfaces };
}

for (var index = 0; index < 8; index++) {
    strips.push(watch(zone.makeMixerBankChannel(), String(index + 1)));
}
strips.push(watch(outputs.makeMixerBankChannel(), 'first-output'));
strips.push(watch(selected, 'selected'));

if (timeDisplay) {
    timeDisplay.mOnChangeTempoBPM = function (device, mapping, bpm) {
        session(device).transport.bpm = bpm;
    };
    if (timeDisplay.mPrimary && timeDisplay.mPrimary.mTransportLocator) {
        timeDisplay.mPrimary.mTransportLocator.mOnChange = function (device, mapping, time, format) {
            var transport = session(device).transport;
            transport.time = time;
            transport.format = format;
        };
    }
}

function volumeFixture(record) {
    if (!record.channel.id) return null;
    var bound = record.bound.volume || {};
    var callback = record.callbacks.values.volume || {};
    // Keep both readings so the bench can detect unprimed or stale bindings.
    return [
        typeof bound.process === 'number' ? Math.round(bound.process * 16383) : null,
        typeof callback.callback === 'number' ? Math.round(callback.callback * 16383) : null,
        callback.display || bound.display || null
    ];
}

function titleFixture(record) {
    return record.callbacks.title || record.channel.title || null;
}

var mixerFixtureFields = [
    'volume', 'pan', 'mute', 'solo', 'record', 'monitor',
    'selected', 'read', 'write', 'meter', 'clip', 'editor', 'instrument'
];

function mixerProcessValue(normalized) {
    return typeof normalized === 'number' ? Math.round(normalized * 16383) : null;
}

function mixerFixture(record) {
    if (!record.channel.id) return null;
    var fields = mixerFixtureFields.map(function (field) {
        var bound = record.bound[field];
        if (!bound) return null;
        var callback = record.callbacks.values[field] || {};
        var boundValue = mixerProcessValue(bound.process);
        var callbackValue = mixerProcessValue(callback.callback);
        var boundDisplay = bound.display == null ? null : bound.display;
        var callbackDisplay = callback.display == null ? null : callback.display;
        var units = callback.units == null ? null : callback.units;
        if (boundValue === callbackValue && boundDisplay === callbackDisplay) {
            return [boundValue, boundDisplay, units];
        }
        return [boundValue, callbackValue, boundDisplay, callbackDisplay, units];
    });
    return [record.channel.id, record.channel.index, record.channel.type,
        titleFixture(record), record.callbacks.color || null, fields, record.channel.visible];
}

function snapshot(state, fixtureType) {
    if (!state.mapping || state.queue.length) {
        log('snapshot_busy', { mapped: Boolean(state.mapping), queue: state.queue.length });
        return;
    }
    var mapping = state.mapping;
    var records = strips.map(function (strip) {
        var channel = inspectChannel(strip.channel, strip.access, mapping);
        var cached = recordFor(state, strip.key, channel.id);
        var bound = {};
        if (channel.id) {
            Object.keys(strip.surfaces).forEach(function (field) {
                var surface = strip.surfaces[field];
                bound[field] = {
                    process: read(surface, 'getProcessValue', [state.device]),
                    display: read(surface, 'getDisplayValue', [state.device])
                };
            });
        }
        return { slot: strip.key, channel: channel, callbacks: cached, bound: bound };
    });
    log('snapshot', { strips: records, transport: state.transport });
    if (fixtureType === 'mixer') {
        queueFixture(state, fixtureType,
            [records.map(mixerFixture), state.transport], 4);
        return;
    }
    // Preserve the smaller fixtures for transport comparisons.
    var fixture = records.map(function (record) {
        if (fixtureType === 'volumes') return volumeFixture(record);
        if (fixtureType === 'combined') return [titleFixture(record), volumeFixture(record)];
        return titleFixture(record);
    });
    queueFixture(state, fixtureType, fixture, fixtureType === 'combined' ? 4 : 1);
}

function queueFixture(state, fixtureType, fixture, framesPerIdle) {
    var encoded = encodeURIComponent(JSON.stringify(fixture));
    var bytes = [];
    for (var index = 0; index < encoded.length; index++) {
        if (encoded.charAt(index) === '%') {
            bytes.push(parseInt(encoded.substr(index + 1, 2), 16));
            index += 2;
        } else {
            bytes.push(encoded.charCodeAt(index));
        }
        if (bytes.length > 4096) {
            log('snapshot_fixture_too_large', bytes.length);
            if (fixtureType === 'mixer') send(state.device, 119, 121);
            return;
        }
    }
    state.framesPerIdle = framesPerIdle;
    log('snapshot_queued', { fixture: fixtureType, bytes: bytes.length,
        firstMarker: state.sequence, framesPerIdle: state.framesPerIdle });
    for (var offset = 0; offset < bytes.length; offset += 7) {
        state.queue.push(frameMessages(state.sequence, bytes.slice(offset, offset + 7)));
        state.sequence = (state.sequence + 1) & 127;
    }
}

for (var cc = 102; cc <= 118; cc++) {
    bindInput(cc);
}

var secondChannel = driver.mSurface.makeCustomValueVariable('Gate 0 channel 15 CC 116');
secondChannel.mMidiBinding.setInputPort(input).bindToControlChange(14, 116);
secondChannel.mOnProcessValueChange = function (device, normalized) {
    logRaw(session(device), 15, 116, Math.round(normalized * 127));
};

bindTouchProbe(117, 'arm');
bindTouchProbe(118, 'sample');
bindTouchProbe(119, 'release');
bindTouchProbe(120, 'fader_write');

function probeFaderWrite(state, request, current) {
    var strip = strips[0];
    var volume = strip.surfaces.volume;
    var channel = inspectChannel(strip.channel, strip.access, state.mapping);
    var title = recordFor(state, strip.key, current).title || channel.title;
    if (title !== 'OMC GATE0 FADER' || !volume ||
        typeof volume.setProcessValue !== 'function' ||
        read(strip.surfaces.write, 'getProcessValue', [state.device]) !== 0) return 8;
    if (request === 2 && state.heldVolume !== null) {
        volume.setProcessValue(state.device, state.heldVolume);
        state.heldVolume = null;
        return 7;
    }
    if (request !== 1 || state.heldVolume !== null) return 8;
    var start = read(volume, 'getProcessValue', [state.device]);
    if (typeof start !== 'number' || !isFinite(start) || start < 0 || start > 1) return 8;
    state.heldVolume = start;
    volume.setProcessValue(state.device, start >= 1 / 32 ? start - 1 / 32 : start + 1 / 32);
    return 6;
}

function bindTouchProbe(cc, action) {
    var surface = driver.mSurface.makeCustomValueVariable('Gate 0 touch ' + action);
    surface.mMidiBinding.setInputPort(input).bindToControlChange(14, cc);
    surface.mOnProcessValueChange = function (device, normalized) {
        if (normalized === 0) return;
        var state = session(device);
        var current = state.mapping ? channelId(strips[0].channel, state.mapping) : null;
        if (action === 'arm') {
            state.heldId = current;
            state.heldVolume = null;
        }
        var wouldWrite = Boolean(current && state.heldId === current);
        // 1: armed, 2: same target, 3: remapped target, 4: no hold, 5: released.
        var result = !state.heldId ? 4 : wouldWrite ? 2 : 3;
        if (action === 'arm' && wouldWrite) result = 1;
        if (action === 'fader_write' && wouldWrite) {
            result = probeFaderWrite(state, Math.round(normalized * 127), current);
        }
        log('touch_probe', { action: action, held: state.heldId, current: current,
            wouldWrite: wouldWrite, result: result });
        if (action === 'release') {
            state.heldId = null;
            state.heldVolume = null;
            result = 5;
        }
        send(device, 119, result);
    };
}

function logRaw(state, channel, cc, value) {
    if (state.rawSweep && state.rawSweep.length < 256) {
        // Each callback fits in one number while preserving address and order.
        var address = channel === 15 ? 2 : cc - 116;
        state.rawSweep.push(address * 128 + value);
    }
    log('raw_cc', { channel: channel, cc: cc, value: value });
}

function bindInput(cc) {
    var surface = driver.mSurface.makeCustomValueVariable('Gate 0 CC ' + cc);
    surface.mMidiBinding.setInputPort(input).bindToControlChange(15, cc);
    surface.mOnProcessValueChange = function (device, normalized) {
        var state = session(device);
        var value = Math.round(normalized * 127);
        if (cc < beginCc) {
            receiveSymbol(state, cc, value);
        } else if (cc === beginCc) {
            state.frame = { marker: value, symbols: [], count: 0 };
        } else if (cc === endCc) {
            completeFrame(state, value);
        } else if (cc === 116 || cc === 117) {
            logRaw(state, 16, cc, value);
        } else if (cc === 118) {
            if (value === 121) {
                snapshot(state, 'mixer');
            } else if (value === 122) {
                if (!state.queue.length) queueFixture(state, 'version', probeVersion, 4);
            } else if (value === 123) {
                state.rawSweep = [];
                send(device, 118, 123);
            } else if (value === 124 && state.rawSweep && !state.queue.length) {
                queueFixture(state, 'raw_sweep', state.rawSweep, 4);
                state.rawSweep = null;
            } else {
                snapshot(state, value === 126 ? 'volumes' : value === 125 ? 'combined' : 'titles');
            }
        }
    };
}

driver.mOnActivate = function (device) {
    session(device);
    log('device_activate', { probeVersion: probeVersion });
};
driver.mOnDeactivate = function (device) {
    sessions = sessions.filter(function (state) { return state.device !== device; });
    log('device_deactivate', {});
};
page.mOnActivate = function (device, mapping) {
    var state = session(device);
    state.mapping = mapping;
    strips.forEach(function (strip) { read(strip.access, 'activate', [mapping]); });
    log('mapping_activate', {
        directAccess: Boolean(strips[0].access),
        plainConversion: Boolean(strips[0].access && strips[0].access.convertParameterProcessValueToPlain),
        selectedIdentity: typeof selected.getUniqueIDString === 'function',
        displayGetter: Boolean(strips[0].surfaces.volume &&
            typeof strips[0].surfaces.volume.getDisplayValue === 'function')
    });
};
page.mOnDeactivate = function (device, mapping) {
    strips.forEach(function (strip) { read(strip.access, 'deactivate', [mapping]); });
    var state = session(device);
    state.mapping = null;
    state.records = {};
    state.transport = {};
    state.queue = [];
    state.frame = null;
    state.lastFrame = null;
    state.heldId = null;
    state.heldVolume = null;
    state.rawSweep = null;
    log('mapping_deactivate', {});
};
driver.mOnIdle = function (device) {
    var state = session(device);
    // Wall clock is diagnostic only. The probe never schedules from this sample.
    var now = new Date().getTime();
    var elapsed = now - state.idlePrevious;
    if (state.idlePrevious && elapsed >= 0) {
        state.idleCount++;
        state.idleSum += elapsed;
        state.idleMax = Math.max(state.idleMax, elapsed);
        if (state.idleCount === 256) {
            log('idle', { count: state.idleCount, meanMs: state.idleSum / 256, maxMs: state.idleMax });
            state.idleCount = state.idleSum = state.idleMax = 0;
        }
    }
    state.idlePrevious = now;
    if (!state.queue.length) return;
    for (var frame = 0; frame < state.framesPerIdle && state.queue.length; frame++) {
        state.queue.shift().forEach(function (message) { send(device, message[0], message[1]); });
    }
    if (!state.queue.length) log('snapshot_sent', {});
};
