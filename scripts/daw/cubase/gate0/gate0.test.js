// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');

const bindings = new Map();
const sent = [];
const logged = [];
const detected = {};
let followVisibility;
const ports = { input: {}, output: {} };
const bank = {
    excludeInputChannels() { return this; },
    excludeOutputChannels() { return this; },
    includeOutputChannels() { return this; },
    setFollowVisibility(enabled) { followVisibility = enabled; return this; },
    makeMixerBankChannel() { return { mValue: { mVolume: {}, mPan: {}, mMonitorEnable: {} } }; }
};
const page = {
    mHostAccess: {
        mMixConsole: { makeMixerBankZone: () => bank },
        mTrackSelection: { mMixerChannel: bank.makeMixerBankChannel() },
        mTransport: { mTimeDisplay: { mPrimary: { mTransportLocator: {} } } }
    },
    makeValueBinding() {}
};
const driver = {
    mPorts: {
        makeMidiInput: () => ports.input,
        makeMidiOutput: () => ports.output
    },
    makeDetectionUnit() {
        return {
            detectPortPair(input, output) {
                assert.equal(input, ports.input);
                assert.equal(output, ports.output);
                return {
                    expectInputNameEquals: (name) => { detected.input = name; },
                    expectOutputNameEquals: (name) => { detected.output = name; }
                };
            }
        };
    },
    mSurface: {
        makeCustomValueVariable() {
            const variable = {};
            variable.mMidiBinding = {
                setInputPort() { return this; },
                bindToControlChange(channel, controller) {
                    bindings.set(channel * 128 + controller, variable);
                }
            };
            return variable;
        }
    },
    mMapping: { makePage: () => page }
};
const sandbox = {
    console: { log: (line) => logged.push(line) },
    require(name) {
        assert.equal(name, 'midiremote_api_v1');
        return { makeDeviceDriver: () => driver };
    }
};
ports.output.sendMidi = (device, message) => sent.push(Array.from(message));
vm.runInNewContext(
    fs.readFileSync(path.join(__dirname, 'PetersDigital_OMC-Gate0.js'), 'utf8'),
    sandbox
);
const device = {};
assert.equal(followVisibility, true);
assert.deepEqual(detected, {
    input: 'OpenMIDIControl Gate 0 (A)',
    output: 'OpenMIDIControl Gate 0 (A)'
});
const mapping = {};
driver.mOnActivate(device);
page.mOnActivate(device, mapping);
assert.ok(logged.includes('OMC_GATE0 device_activate {"probeVersion":"' + sandbox.probeVersion + '"}'));

if (process.argv.includes('--vectors')) {
    const vectors = {
        raw: [...Array.from({ length: 128 }, (_, value) => [116, value]), [116, 0], [116, 0]],
        interleaved: [[116, 7], [117, 7], [116, 7, 14], [116, 7], [117, 0], [116, 0, 14], [116, 0], [117, 0]],
        unicode: sandbox.frameMessages(1, Array.from(Buffer.from('é🎹'))),
        missing: sandbox.frameMessages(2, Array.from(Buffer.from('loss'))).filter(([cc]) => cc !== 107),
        retry: sandbox.frameMessages(3, Array.from(Buffer.from('loss')))
            .concat(sandbox.frameMessages(4, Array.from(Buffer.from('loss')))),
        snapshot: [[118, 127]],
        volumes: [[118, 126]],
        combined: [[118, 125]],
        mixer: [[118, 121]],
        command1: sandbox.frameMessages(80, [0x47, 0x30, 42]),
        command1Retry: sandbox.frameMessages(81, [0x47, 0x30, 42]),
        command2: sandbox.frameMessages(82, [0x47, 0x30, 43]),
        held: [[117, 127, 14]],
        sampleHeld: [[118, 127, 14]],
        release: [[119, 127, 14]]
    };
    for (const [name, messages] of Object.entries(vectors)) {
        const words = Array.from(messages, ([cc, value, channel = 15]) =>
            '0x' + (0x20b00000 + (channel << 16) + (cc << 8) + value).toString(16));
        console.log(name + ' ' + words.join(' '));
    }
    process.exit(0);
}

const lastValues = new Map();
function deliver(messages) {
    for (const [cc, value, channel = 15] of messages) {
        const address = channel * 128 + cc;
        // Model Cubase suppressing repeated values at the same CC address.
        if (lastValues.get(address) === value) continue;
        lastValues.set(address, value);
        bindings.get(address).mOnProcessValueChange(device, value / 127);
    }
}

const unicode = Array.from(Buffer.from('é🎹'));
deliver([[116, 7], [116, 7, 14], [116, 7]]);
assert.deepEqual(logged.filter((line) => line.startsWith('OMC_GATE0 raw_cc ')), [
    'OMC_GATE0 raw_cc {"channel":16,"cc":116,"value":7}',
    'OMC_GATE0 raw_cc {"channel":15,"cc":116,"value":7}'
]);
deliver(sandbox.frameMessages(1, unicode));
assert.deepEqual(sent.pop(), [0xbf, 116, 1]);
assert.ok(logged.some((line) => line.includes('"bytes":[' + unicode.join(',') + ']')));
deliver(sandbox.frameMessages(2, unicode).filter(([cc]) => cc !== 107));
assert.equal(sent.length, 0);
assert.ok(logged.some((line) => line === 'OMC_GATE0 frame_incomplete 2'));
deliver(sandbox.frameMessages(3, unicode));
// After a drop, a single phase flip can still reproduce the last delivered slot value.
assert.equal(sent.length, 0);
assert.ok(logged.some((line) => line === 'OMC_GATE0 frame_incomplete 3'));
deliver(sandbox.frameMessages(4, unicode));
assert.deepEqual(sent.pop(), [0xbf, 116, 4]);
const corrupted = Array.from(sandbox.frameMessages(5, unicode));
corrupted[1][1] ^= 1;
deliver(corrupted);
assert.equal(sent.length, 0);
assert.ok(logged.some((line) => line === 'OMC_GATE0 frame_invalid 5'));
const timeDisplay = page.mHostAccess.mTransport.mTimeDisplay;
timeDisplay.mOnChangeTempoBPM(device, mapping, 120);
timeDisplay.mPrimary.mTransportLocator.mOnChange(device, mapping, '1.1.1.0', 'Bars+Beats');
deliver([[118, 127]]);
for (let tick = 0; tick < 20; tick++) driver.mOnIdle(device);
assert.ok(logged.some((line) => line.startsWith('OMC_GATE0 snapshot_queued ')));
assert.ok(logged.some((line) => line.includes('"transport":{"bpm":120,"time":"1.1.1.0","format":"Bars+Beats"}')));
assert.ok(logged.some((line) => line === 'OMC_GATE0 snapshot_sent {}'));
assert.equal(sent.length % 14, 0);
sent.length = 0;
const firstStrip = sandbox.strips[0];
firstStrip.channel.getUniqueIDString = () => 'track-1';
firstStrip.surfaces.volume.getProcessValue = () => 0.25;
firstStrip.channel.mValue.mVolume.mOnProcessValueChange(device, mapping, 0.5);
firstStrip.channel.mValue.mVolume.mOnDisplayValueChange(device, mapping, '-6.00', 'dB');
deliver([[118, 126]]);
for (let tick = 0; tick < 20; tick++) driver.mOnIdle(device);
const volumeBytes = [];
for (let offset = 0; offset < sent.length; offset += 14) {
    const symbols = sent.slice(offset + 1, offset + 13).map(([, , value]) => value & 63);
    const bytes = sandbox.unpack(symbols);
    volumeBytes.push(...bytes.slice(1, 1 + bytes[0]));
}
const decodedVolumes = JSON.parse(Buffer.from(volumeBytes).toString('utf8'));
assert.deepEqual(decodedVolumes[0], [4096, 8192, '-6.00']);
assert.equal(decodedVolumes[1], null);
sent.length = 0;
deliver([[118, 125]]);
driver.mOnIdle(device);
assert.equal(sent.length, 4 * 14);
assert.ok(logged.some((line) => line.includes('"fixture":"combined"') && line.includes('"framesPerIdle":4')));
sent.length = 0;
deliver([[117, 127, 14], [118, 127, 14]]);
assert.deepEqual(sent.splice(-2), [[0xbf, 119, 1], [0xbf, 119, 2]]);
firstStrip.channel.getUniqueIDString = () => 'track-9';
deliver([[118, 126, 14], [119, 127, 14], [118, 125, 14]]);
assert.deepEqual(sent.splice(-3), [[0xbf, 119, 3], [0xbf, 119, 5], [0xbf, 119, 4]]);
for (let tick = 0; tick < 30; tick++) driver.mOnIdle(device);
sent.length = 0;
deliver([[118, 123]]);
assert.deepEqual(sent.pop(), [0xbf, 118, 123]);
deliver([[116, 126], [117, 127], [116, 0, 14], [116, 126], [116, 0], [118, 124]]);
driver.mOnIdle(device);
const sweepBytes = [];
assert.equal(sent.length, 3 * 14);
for (let offset = 0; offset < sent.length; offset += 14) {
    const symbols = sent.slice(offset + 1, offset + 13).map(([, , value]) => value & 63);
    const bytes = sandbox.unpack(symbols);
    sweepBytes.push(...bytes.slice(1, 1 + bytes[0]));
}
assert.deepEqual(JSON.parse(Buffer.from(sweepBytes).toString('utf8')), [126, 255, 256, 0]);
sent.length = 0;
deliver([[118, 122]]);
driver.mOnIdle(device);
assert.equal(sent.length, 14);
const versionBytes = sandbox.unpack(sent.slice(1, 13).map(([, , value]) => value & 63));
assert.equal(JSON.parse(Buffer.from(versionBytes.slice(1, 1 + versionBytes[0])).toString('utf8')),
    sandbox.probeVersion);
sent.length = 0;
firstStrip.channel.mOnTitleChange(device, mapping, 'Audio 🎹');
firstStrip.channel.mOnColorChange(device, mapping, 0.2, 0.4, 0.6, 1, true);
firstStrip.channel.getRuntimeID = () => 7;
firstStrip.access = { isMixerChannelVisible: (activeMapping, id) => {
    assert.equal(activeMapping, mapping);
    assert.equal(id, 7);
    return false;
} };
firstStrip.surfaces.pan.getProcessValue = () => 0.5;
firstStrip.channel.mValue.mPan.mOnProcessValueChange(device, mapping, 0.5);
firstStrip.channel.mValue.mPan.mOnDisplayValueChange(device, mapping, 'C', '');
firstStrip.surfaces.monitor.getProcessValue = () => 1;
deliver([[118, 121]]);
for (let tick = 0; tick < 30; tick++) driver.mOnIdle(device);
const mixerBytes = [];
assert.equal(sent.length % 14, 0);
for (let offset = 0; offset < sent.length; offset += 14) {
    const frame = sent.slice(offset, offset + 14);
    const marker = frame[0][2];
    const symbols = frame.slice(1, 13).map(([, , value]) => value & 63);
    const bytes = sandbox.unpack(symbols);
    assert.equal(bytes[8], sandbox.checksum(marker, bytes, 8));
    mixerBytes.push(...bytes.slice(1, 1 + bytes[0]));
}
const [mixer, transport] = JSON.parse(Buffer.from(mixerBytes).toString('utf8'));
assert.equal(mixer.length, 10);
assert.deepEqual(mixer[0].slice(0, 5), [
    'track-9', null, null, 'Audio 🎹', { rgba: [0.2, 0.4, 0.6, 1], active: true }
]);
assert.deepEqual(mixer[0][5][1], [8192, 8192, null, 'C', '']);
assert.deepEqual(mixer[0][5][5], [16383, null, null, null, null]);
assert.equal(mixer[0][6], false);
assert.equal(mixer[1], null);
assert.equal(transport.time, '1.1.1.0');
assert.equal(transport.bpm, 120);
const denseMixer = Array.from({ length: 10 }, (_, index) => {
    const bound = {};
    const values = {};
    sandbox.mixerFixtureFields.forEach((field, fieldIndex) => {
        const process = fieldIndex < 2 ? 0.61 : 0;
        const display = fieldIndex < 2 ? '-2.06' : 'Off';
        bound[field] = { process, display };
        values[field] = { callback: process, display, units: '' };
    });
    return sandbox.mixerFixture({
        channel: { id: String(index).padStart(32, '0'), index, type: 'AudioChannel' },
        callbacks: { title: 'Stationary audio track 🎹 ' + index, values },
        bound
    });
});
assert.deepEqual(JSON.parse(JSON.stringify(denseMixer[0][5][0])), [9994, '-2.06', '']);
const denseFixture = [denseMixer, transport];
const denseFixtureBytes = Buffer.byteLength(JSON.stringify(denseFixture));
assert.ok(denseFixtureBytes <= 4096);
const state = sandbox.session(device);
assert.ok(state.queue.length === 0);
sandbox.queueFixture(state, 'mixer', denseFixture, 4);
assert.equal(state.queue.length, Math.ceil(denseFixtureBytes / 7));
state.queue.length = 0;
sent.length = 0;
sandbox.queueFixture(state, 'mixer', 'x'.repeat(4096), 4);
assert.equal(state.queue.length, 0);
assert.deepEqual(sent, [[0xbf, 119, 121]]);
sent.length = 0;
deliver(sandbox.frameMessages(80, [0x47, 0x30, 42]));
deliver(sandbox.frameMessages(81, [0x47, 0x30, 42]));
deliver(sandbox.frameMessages(82, [0x47, 0x30, 43]));
deliver(sandbox.frameMessages(83, [0x47, 0x30, 42]));
assert.deepEqual(sent, [
    [0xbf, 116, 80], [0xbf, 120, 1],
    [0xbf, 116, 81], [0xbf, 120, 1],
    [0xbf, 116, 82], [0xbf, 120, 2],
    [0xbf, 116, 83], [0xbf, 120, 2]
]);
sent.length = 0;
deliver(sandbox.frameMessages(84, [0x47, 0x30, 44]).filter(([cc]) => cc !== 107));
assert.equal(state.commandCount, 2);
assert.deepEqual(sent, []);
firstStrip.channel.mOnTitleChange(device, mapping, 'OMC GATE0 FADER');
firstStrip.surfaces.write = { getProcessValue: () => 0 };
const faderWrites = [];
firstStrip.surfaces.volume.setProcessValue = (activeDevice, value) => {
    assert.equal(activeDevice, device);
    faderWrites.push(value);
};
deliver([[117, 126, 14], [120, 1, 14], [120, 2, 14]]);
assert.deepEqual(faderWrites, [0.21875, 0.25]);
assert.deepEqual(sent.splice(-3), [[0xbf, 119, 1], [0xbf, 119, 6], [0xbf, 119, 7]]);
firstStrip.surfaces.write.getProcessValue = () => 1;
deliver([[120, 1, 14]]);
assert.deepEqual(sent.pop(), [0xbf, 119, 8]);
firstStrip.surfaces.write.getProcessValue = () => 0;
firstStrip.channel.getUniqueIDString = () => 'replacement-track';
deliver([[120, 2, 14], [120, 1, 14]]);
assert.deepEqual(sent.splice(-2), [[0xbf, 119, 3], [0xbf, 119, 3]]);
assert.deepEqual(faderWrites, [0.21875, 0.25]);
page.mOnDeactivate(device, mapping);
driver.mOnDeactivate(device);
assert.equal(sandbox.session(device).commandCount, 0);
console.log('Gate 0 mock checks passed');
