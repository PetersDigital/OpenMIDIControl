// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

const assert = require('assert');
const fs = require('fs');
const Module = require('module');
const path = require('path');

const Omc = require('../omc_host_codec_es5');
const driverPath = path.join(__dirname, '..', 'PetersDigital_OpenMIDIControl.js');
const fixture = JSON.parse(
  fs.readFileSync(path.join(__dirname, '..', 'fixtures', 'mock_session_fixture.json'), 'utf8')
);

function assertStrictEs5(sourceText) {
  // Verify no modern syntax or forbidden browser/Node runtime facilities.
  const withoutComments = sourceText
    .replace(/\/\*[\s\S]*?\*\//g, '')
    .replace(/\/\/.*$/gm, '')
    .replace(/'(?:\\.|[^'])*'/g, "''");
  const forbidden = [
    /\blet\s+/,
    /\bconst\s+/,
    /=>/,
    /`/,
    /\bclass\s+/,
    /\bPromise\b/,
    /\bsetTimeout\b/,
    /\bsetInterval\b/,
    /\bwindow\b/,
    /\bprocess\b/,
  ];
  for (const rx of forbidden) {
    assert.strictEqual(
      rx.test(withoutComments),
      false,
      `Forbidden ES6+/runtime token matched ${rx}`
    );
  }
}

function createMockMidiremote() {
  const detectionRules = [];
  const bindings = [];
  const commandBindings = [];
  const actionBindings = [];
  const customVars = [];
  const midiInHandlers = {};
  const sentMidi = [];
  let allowClipReset = true;
  let bankShiftCount = 0;

  function makeValueVar(name, initialVal = 0) {
    let val = initialVal;
    const sv = {
      name,
      mMidiBinding: {
        setInputPort() {
          return {
            bindToControlChange(ch, cc) {
              midiInHandlers[`cc:${ch}:${cc}`] = sv;
            },
            bindToPitchBend(ch) {
              midiInHandlers[`pb:${ch}`] = sv;
            },
            bindToNote(ch, note) {
              midiInHandlers[`note:${ch}:${note}`] = sv;
            },
          };
        },
      },
      getProcessValue() {
        return val;
      },
      setProcessValue(device, v) {
        val = v;
        if (typeof sv.mOnProcessValueChange === 'function') {
          sv.mOnProcessValueChange(device, v);
        }
        for (const b of bindings) {
          if (b.surface === sv) {
            b.host.setProcess(v, device);
          }
        }
        for (const ab of actionBindings) {
          if (ab.surface === sv && v >= 0.5) {
            ab.action.trigger();
          }
        }
        for (const cb of commandBindings) {
          if (cb.surface === sv && v >= 0.5 && cb.canPerform()) {
            cb.triggered++;
          }
        }
      },
      getDisplayValue() {
        for (const b of bindings) {
          if (b.surface === sv) return b.host.display();
        }
        return '';
      },
    };
    customVars.push(sv);
    return sv;
  }

  function makeHostVal(initial = 0, initialDisplay = '') {
    let p = initial;
    let d = initialDisplay;
    const hv = {
      mOnProcessValueChange: null,
      mOnDisplayValueChange: null,
      setProcess(nextP) {
        p = nextP;
      },
      emit(device, nextP, nextD) {
        p = nextP;
        if (nextD !== undefined) d = nextD;
        if (typeof hv.mOnProcessValueChange === 'function') {
          hv.mOnProcessValueChange(device, {}, p);
        }
        if (nextD !== undefined && typeof hv.mOnDisplayValueChange === 'function') {
          hv.mOnDisplayValueChange(device, {}, d, '');
        }
      },
      display() {
        return d;
      },
      process() {
        return p;
      },
    };
    return hv;
  }

  const bankChannels = [];
  function makeChannel(slotData) {
    const data = slotData || null;
    const ch = {
      _data: data,
      mValue: {
        mVolume: makeHostVal(data ? data.volume : 0, data ? data.volumeDisplay : ''),
        mPan: makeHostVal(data ? data.pan : 0.5, data ? data.panDisplay : ''),
        mMute: makeHostVal(data && data.mute ? 1 : 0),
        mSolo: makeHostVal(data && data.solo ? 1 : 0),
        mRecordEnable: makeHostVal(data && data.record ? 1 : 0),
        mMonitorEnable: makeHostVal(data && data.monitor ? 1 : 0),
        mSelected: makeHostVal(data && data.selected ? 1 : 0),
        mAutomationRead: makeHostVal(data && data.read ? 1 : 0),
        mAutomationWrite: makeHostVal(data && data.write ? 1 : 0),
        mVUMeter: makeHostVal(data ? data.meter : 0),
        mVUMeterClip: makeHostVal(data && data.clip ? 1 : 0),
        mEditorOpen: makeHostVal(data && data.editor ? 1 : 0),
        mInstrumentOpen: makeHostVal(data && data.instrument ? 1 : 0),
      },
      getUniqueIDString() {
        return ch._data ? ch._data.id : '';
      },
      getRuntimeID() {
        return ch._data ? ch._data : null;
      },
      mOnTitleChange: null,
      mOnColorChange: null,
    };
    return ch;
  }

  for (let i = 0; i < 8; i++) {
    bankChannels.push(makeChannel(fixture.strips[i] || null));
  }
  const masterChannel = makeChannel(fixture.master);
  const trackQcs = Array.from({ length: 8 }, (_, i) => makeHostVal(i === 0 ? 0.5 : 0, i === 0 ? '50%' : ''));
  const focusedQcs = Array.from({ length: 8 }, (_, i) => makeHostVal(i === 0 ? 0.25 : 0, i === 0 ? '25%' : ''));
  const eqBands = [0, 1, 2, 3].map(() => ({
    mOn: makeHostVal(1, 'On'),
    mFreq: makeHostVal(0.4, '400 Hz'),
    mGain: makeHostVal(0.5, '0.0 dB'),
    mQ: makeHostVal(0.25, '1.20'),
    mFilterType: makeHostVal(0, 'Bell'),
  }));
  const sendSlots = Array.from({ length: 8 }, () => ({
    mLevel: makeHostVal(0.6, '-6.0 dB'),
    mOn: makeHostVal(1, 'On'),
    mPrePost: makeHostVal(0, 'Post'),
    mPan: makeHostVal(0.5, 'C'),
  }));
  let selectedIdOverride = null;
  const selectedChannel = {
    mOnTitleChange: null,
    getUniqueIDString() {
      if (selectedIdOverride !== null) return selectedIdOverride;
      return bankChannels[0]._data ? bankChannels[0]._data.id : '';
    },
    mQuickControls: { getByIndex(i) { return trackQcs[i]; } },
    mChannelEQ: {
      mBand1: eqBands[0],
      mBand2: eqBands[1],
      mBand3: eqBands[2],
      mBand4: eqBands[3],
      mBypass: makeHostVal(0, 'Off'),
    },
    mSends: { getByIndex(i) { return sendSlots[i]; } },
  };

  let bankCursor = 0;
  let masterCursor = 0;
  const transportValues = {
    mStart: makeHostVal(0),
    mStop: makeHostVal(0),
    mRecord: makeHostVal(0),
    mCycleActive: makeHostVal(0),
    mRewind: makeHostVal(0),
    mForward: makeHostVal(0),
    mMetronomeActive: makeHostVal(0),
  };

  const page = {
    mHostAccess: {
      mMixConsole: {
        makeMixerBankZone(name) {
          const isMaster = name.indexOf('Master') >= 0;
          return {
            excludeInputChannels() { return this; },
            excludeOutputChannels() { return this; },
            includeOutputChannels() { return this; },
            setFollowVisibility() {},
            makeMixerBankChannel() {
              if (isMaster) return masterCursor++ === 0 ? masterChannel : makeChannel(null);
              return bankChannels[bankCursor++];
            },
            mAction: {
              mPrevBank: { trigger() { bankShiftCount--; } },
              mNextBank: { trigger() { bankShiftCount++; } },
              mShiftLeft: { trigger() { bankShiftCount--; } },
              mShiftRight: { trigger() { bankShiftCount++; } },
              mResetBank: { trigger() { bankShiftCount = 0; } },
            },
          };
        },
      },
      makeDirectAccess(ch) {
        return {
          activate() {},
          deactivate() {},
          getObjectTitle(_, rt) { return rt.title; },
          getMixerChannelIndex(_, rt) { return rt.mixerIndex; },
          getObjectTypeName(_, rt) { return rt.type; },
        };
      },
      mTrackSelection: {
        mMixerChannel: selectedChannel,
        mAction: {
          mPrevTrack: { trigger() {} },
          mNextTrack: { trigger() {} },
        },
      },
      mFocusedQuickControls: { getByIndex(i) { return focusedQcs[i]; } },
      mTransport: {
        mValue: transportValues,
        mTimeDisplay: {
          mOnChangeTempoBPM: null,
          mPrimary: {
            mTransportLocator: { mOnChange: null },
          },
        },
      },
    },
    makeValueBinding(surface, host) {
      const b = { surface, host, setTypeToggle() { return b; } };
      bindings.push(b);
      surface._boundValue = host.process();
      return b;
    },
    makeActionBinding(surface, action) {
      const ab = { surface, action };
      actionBindings.push(ab);
      return ab;
    },
    makeCommandBinding(surface, category, name) {
      const cb = {
        surface,
        category,
        name,
        triggered: 0,
        canPerform() { return allowClipReset; },
      };
      commandBindings.push(cb);
      return cb;
    },
    mOnActivate: null,
    mOnDeactivate: null,
  };

  // Sync initial bound values to customVars cleanly.
  function syncInitialValues() {
    for (const b of bindings) {
      b.surface._initial = b.host.process();
    }
  }

  const driver = {
    mPorts: {
      makeMidiInput(name) { return { name }; },
      makeMidiOutput(name) {
        return {
          name,
          sendMidi(_, bytes) {
            sentMidi.push(bytes);
          },
        };
      },
    },
    makeDetectionUnit() {
      return {
        detectPortPair() {
          const rule = {
            inEq: null,
            outEq: null,
            inContains: null,
            outContains: null,
            expectInputNameEquals(n) { rule.inEq = n; },
            expectOutputNameEquals(n) { rule.outEq = n; },
            expectInputNameContains(n) { rule.inContains = n; },
            expectOutputNameContains(n) { rule.outContains = n; },
          };
          detectionRules.push(rule);
          return rule;
        },
      };
    },
    mMapping: { makePage() { return page; } },
    mSurface: {
      makeCustomValueVariable(name) { return makeValueVar(name, 0); },
    },
    mOnActivate: null,
    mOnDeactivate: null,
    mOnIdle: null,
  };

  return {
    api: { makeDeviceDriver() { return driver; } },
    driver,
    page,
    bankChannels,
    masterChannel,
    selectedChannel,
    trackQcs,
    focusedQcs,
    eqBands,
    sendSlots,
    setSelectedIdOverride: (v) => { selectedIdOverride = v; },
    midiInHandlers,
    sentMidi,
    detectionRules,
    commandBindings,
    transportValues,
    syncInitialValues,
    getBankShiftCount: () => bankShiftCount,
    setAllowClipReset: (v) => { allowClipReset = v; },
    sendControlEnvelope(device, bytes, markerStart = 1) {
      const encoded = Omc.encodeEnvelopeFrames(bytes, Omc.CONTROL_CHANNEL, markerStart, 1, 0);
      for (const frame of encoded.frames) {
        for (const word of frame) {
          const ch = (word >>> 16) & 0x0F;
          const cc = (word >>> 8) & 0x7F;
          const val = word & 0x7F;
          const sv = midiInHandlers[`cc:${ch}:${cc}`];
          if (sv && sv.mOnProcessValueChange) {
            sv.mOnProcessValueChange(device, val / 127);
          }
        }
      }
      return encoded.nextMarker;
    },
  };
}

function loadDriverWithMock(mock) {
  const originalLoad = Module._load;
  delete require.cache[require.resolve(driverPath)];
  Module._load = function (request, parent, isMain) {
    if (request === 'midiremote_api_v1') return mock.api;
    return originalLoad.call(this, request, parent, isMain);
  };
  try {
    require(driverPath);
  } finally {
    Module._load = originalLoad;
  }
}

function drainEnvelopes(mock) {
  const rxControl = Omc.makeLaneReceiver(Omc.CONTROL_CHANNEL, 0);
  const rxMeta = Omc.makeLaneReceiver(Omc.METADATA_CHANNEL, 0);
  const envelopes = [];
  const raw = mock.sentMidi.splice(0, mock.sentMidi.length);
  for (const bytes of raw) {
    const status = bytes[0] & 0xF0;
    const ch = bytes[0] & 0x0F;
    if (status !== 0xB0) continue;
    const rx = ch === Omc.CONTROL_CHANNEL ? rxControl : (ch === Omc.METADATA_CHANNEL ? rxMeta : null);
    if (!rx) continue;
    const ev = rx.handleCc(bytes[1], bytes[2]);
    if (ev && ev.kind === 'envelope') {
      envelopes.push(ev.envelope);
    }
  }
  return { envelopes, raw };
}

(function run() {
  const src = fs.readFileSync(driverPath, 'utf8');
  assertStrictEs5(src);

  const mock = createMockMidiremote();
  loadDriverWithMock(mock);

  // Sync mocked initial values into custom surface vars cleanly.
  for (let i = 0; i < 8; i++) {
    const data = fixture.strips[i];
    if (!data) continue;
    mock.bankChannels[i].mValue.mVolume.emit({}, data.volume, data.volumeDisplay);
    mock.bankChannels[i].mValue.mPan.emit({}, data.pan, data.panDisplay);
  }
  mock.masterChannel.mValue.mVolume.emit({}, fixture.master.volume, fixture.master.volumeDisplay);
  mock.masterChannel.mValue.mPan.emit({}, fixture.master.pan, fixture.master.panDisplay);

  // 1. Verify detection rules exclude unrelated/generic USB endpoints.
  assert.strictEqual(mock.detectionRules.length, 2);
  assert.strictEqual(mock.detectionRules[0].inContains, 'OpenMIDIControl Surface');
  assert.strictEqual(mock.detectionRules[1].inContains, 'OpenMIDIControl-');

  const device = { id: 'dev-1' };
  const mapping = { id: 'map-1' };
  mock.driver.mOnActivate(device);
  mock.page.mOnActivate(device, mapping);

  // Sync bound surface values so getProcessValue() reflects fixture volumes.
  mock.bankChannels[0].mValue.mVolume.emit(device, fixture.strips[0].volume, fixture.strips[0].volumeDisplay);
  mock.bankChannels[1].mValue.mPan.emit(device, fixture.strips[1].pan, fixture.strips[1].panDisplay);

  // 2. Handshake HELLO -> WELCOME
  let marker = mock.sendControlEnvelope(
    device,
    Omc.encodeEnvelope({
      type: Omc.MSG.HELLO,
      sessionId: 0,
      sequence: 1,
      payload: {
        clientMajor: 1,
        clientMinor: 0,
        requestedCapabilities: 0x1FFF,
        clientName: 'TestClient',
      },
    }),
    1
  );
  mock.driver.mOnIdle(device);
  let out = drainEnvelopes(mock);
  const welcome = out.envelopes.find((e) => e.type === Omc.MSG.WELCOME);
  assert(welcome, 'WELCOME should be returned after HELLO');
  const sessionId = welcome.payload.assignedSessionId;

  // 3. Atomic snapshot + host-formatted MIDI pan 'Off' + empty final-bank slots
  marker = mock.sendControlEnvelope(
    device,
    Omc.encodeEnvelope({
      type: Omc.MSG.SNAPSHOT_REQUEST,
      sessionId,
      sequence: 2,
      payload: { scopeFlags: 0xFF, reason: 0 },
    }),
    marker
  );
  for (let i = 0; i < 120; i++) mock.driver.mOnIdle(device);
  const snap = drainEnvelopes(mock).envelopes;
  assert.strictEqual(snap[0].type, Omc.MSG.SNAPSHOT_BEGIN);
  assert.strictEqual(snap[snap.length - 1].type, Omc.MSG.SNAPSHOT_END);
  const strip0 = snap.find((e) => e.type === Omc.MSG.STRIP_STATE && e.payload.slot === 0);
  const strip1 = snap.find((e) => e.type === Omc.MSG.STRIP_STATE && e.payload.slot === 1);
  const strip7 = snap.find((e) => e.type === Omc.MSG.STRIP_STATE && e.payload.slot === 7);
  const master = snap.find((e) => e.type === Omc.MSG.STRIP_STATE && e.payload.slot === 8);
  assert.strictEqual(strip0.payload.title, 'Lead Vox');
  assert.strictEqual(strip1.payload.panDisplay, 'Off');
  assert.strictEqual(strip7.payload.present, false);
  assert.strictEqual(master.payload.title, 'Stereo Out');

  // 4. Mid-snapshot identity change restarts snapshot atomically.
  marker = mock.sendControlEnvelope(
    device,
    Omc.encodeEnvelope({
      type: Omc.MSG.SNAPSHOT_REQUEST,
      sessionId,
      sequence: 3,
      payload: { scopeFlags: 0xFF, reason: 0 },
    }),
    marker
  );
  mock.driver.mOnIdle(device); // Sends first 4 frames of rev 2.
  mock.bankChannels[0]._data = { ...mock.bankChannels[0]._data, id: 'tr-aud-99', title: 'Renamed Vox' };
  for (let i = 0; i < 120; i++) mock.driver.mOnIdle(device);
  const restarted = drainEnvelopes(mock).envelopes;
  const begins = restarted.filter((e) => e.type === Omc.MSG.SNAPSHOT_BEGIN);
  assert(begins.length >= 2, 'Mid-snapshot track change should restart snapshot');
  const lastEnd = restarted[restarted.length - 1];
  assert.strictEqual(lastEnd.type, Omc.MSG.SNAPSHOT_END);
  assert.strictEqual(lastEnd.payload.revision, begins[begins.length - 1].payload.revision);

  // Reset track 0 back to tr-aud-01 for touch tests.
  mock.bankChannels[0]._data = fixture.strips[0];
  mock.bankChannels[0].mOnTitleChange(device, mapping, 'Lead Vox');
  for (let i = 0; i < 120; i++) mock.driver.mOnIdle(device);
  drainEnvelopes(mock);

  // 5. Gesture ownership, deferred bank shift on active touch, and remap veto
  marker = mock.sendControlEnvelope(
    device,
    Omc.encodeEnvelope({
      type: Omc.MSG.GESTURE_BEGIN,
      sessionId,
      sequence: 10,
      payload: { domain: 0, slot: 0, paramIndex: 0, targetId: 'tr-aud-01' },
    }),
    marker
  );
  mock.driver.mOnIdle(device);
  const ackBegin = drainEnvelopes(mock).envelopes.find((e) => e.type === Omc.MSG.ACK);
  assert(ackBegin, 'GESTURE_BEGIN should be acknowledged');

  // Bank shift during active touch is deferred.
  marker = mock.sendControlEnvelope(
    device,
    Omc.encodeEnvelope({
      type: Omc.MSG.ACTION,
      sessionId,
      sequence: 11,
      payload: { actionCode: 5, slot: 0, paramIndex: 0, arg: 0, targetId: '' },
    }),
    marker
  );
  mock.driver.mOnIdle(device);
  assert.strictEqual(mock.getBankShiftCount(), 0, 'Bank shift must defer while touched');

  // Writing while holding valid target succeeds; remap vetoes write.
  mock.midiInHandlers['pb:0'].mOnProcessValueChange(device, 0.25);
  assert(Math.abs(mock.bankChannels[0].mValue.mVolume.process() - 0.25) < 0.01);

  mock.bankChannels[0]._data = { ...fixture.strips[0], id: 'tr-remapped' };
  mock.midiInHandlers['pb:0'].mOnProcessValueChange(device, 0.9);
  assert(Math.abs(mock.bankChannels[0].mValue.mVolume.process() - 0.25) < 0.01, 'Remapped track must veto write');

  // Release ends touch and flushes deferred bank shift.
  marker = mock.sendControlEnvelope(
    device,
    Omc.encodeEnvelope({
      type: Omc.MSG.GESTURE_END,
      sessionId,
      sequence: 12,
      payload: { domain: 0, slot: 0, paramIndex: 0, finalValue14: 4096, cancelled: false },
    }),
    marker
  );
  mock.driver.mOnIdle(device);
  assert.strictEqual(mock.getBankShiftCount(), 1, 'Deferred bank shift should flush on release');
  drainEnvelopes(mock);

  // 6. Clip reset checks canPerform().
  mock.setAllowClipReset(false);
  marker = mock.sendControlEnvelope(
    device,
    Omc.encodeEnvelope({
      type: Omc.MSG.ACTION,
      sessionId,
      sequence: 13,
      payload: { actionCode: 1, slot: 0, paramIndex: 0, arg: 0, targetId: '' },
    }),
    marker
  );
  mock.driver.mOnIdle(device);
  assert.strictEqual(mock.commandBindings[0].triggered, 0);
  const clipNack = drainEnvelopes(mock).envelopes.find((e) => e.type === Omc.MSG.NACK);
  assert(clipNack, 'Unavailable clip reset should NACK when canPerform() is false');

  mock.setAllowClipReset(true);
  marker = mock.sendControlEnvelope(
    device,
    Omc.encodeEnvelope({
      type: Omc.MSG.ACTION,
      sessionId,
      sequence: 14,
      payload: { actionCode: 1, slot: 0, paramIndex: 0, arg: 0, targetId: '' },
    }),
    marker
  );
  mock.driver.mOnIdle(device);
  assert.strictEqual(mock.commandBindings[0].triggered, 1);
  drainEnvelopes(mock);

  // 7. Extended QC, EQ, Sends snapshot items, 14-bit CC writes, and selected-track remap veto.
  mock.trackQcs[0].mOnTitleChange(device, {}, 'QC', 'Drive');
  mock.eqBands[0].mFreq.mOnTitleChange(device, {}, 'Band 1 Freq', 'Freq');
  mock.sendSlots[0].mLevel.mOnTitleChange(device, {}, 'Hall Verb', 'Level');

  marker = mock.sendControlEnvelope(
    device,
    Omc.encodeEnvelope({
      type: Omc.MSG.SNAPSHOT_REQUEST,
      sessionId,
      sequence: 15,
      payload: { scopeFlags: 0xFF, reason: 1 },
    }),
    marker
  );
  for (let i = 0; i < 120; i++) mock.driver.mOnIdle(device);
  const extSnap = drainEnvelopes(mock).envelopes;
  const paramStates = extSnap.filter((e) => e.type === Omc.MSG.PARAMETER_STATE).map((e) => e.payload);
  assert(paramStates.some((p) => p.domain === 1 && p.slot === 0 && p.paramIndex === 0 && p.label === 'Drive'));
  assert(paramStates.some((p) => p.domain === 1 && p.slot === 1 && p.paramIndex === 0));
  assert(paramStates.some((p) => p.domain === 2 && p.slot === 0 && p.paramIndex === 1 && p.display === '400 Hz'));
  assert(paramStates.some((p) => p.domain === 3 && p.slot === 0 && p.paramIndex === 0 && p.label === 'Hall Verb'));

  // Focused QC slot 1 param 0 uses Ch 11 (idx 10) MSB 24 / LSB 56.
  mock.midiInHandlers['cc:10:24'].mOnProcessValueChange(device, 1.0);
  mock.midiInHandlers['cc:10:56'].mOnProcessValueChange(device, 1.0);
  assert(Math.abs(mock.focusedQcs[0].process() - 1.0) < 0.001, 'Focused QC CC write failed');

  // EQ Band 2 Gain (slot 1, param 2 -> cc 7 / 39) uses Ch 12 (idx 11).
  mock.midiInHandlers['cc:11:7'].mOnProcessValueChange(device, 0.5);
  mock.midiInHandlers['cc:11:39'].mOnProcessValueChange(device, 0);
  assert(Math.abs(mock.eqBands[1].mGain.process() - (64 << 7) / 16383) < 0.01, 'EQ CC write failed');

  // Send 3 PrePost (slot 2, param 2 -> cc 10 / 42) uses Ch 13 (idx 12).
  mock.midiInHandlers['cc:12:10'].mOnProcessValueChange(device, 1.0);
  mock.midiInHandlers['cc:12:42'].mOnProcessValueChange(device, 1.0);
  assert.strictEqual(mock.sendSlots[2].mPrePost.process(), 1, 'Send Pre/Post toggle CC write failed');

  // Held gesture on EQ checks selected track ID and vetoes on selection change.
  const armedTrackId = mock.selectedChannel.getUniqueIDString();
  marker = mock.sendControlEnvelope(
    device,
    Omc.encodeEnvelope({
      type: Omc.MSG.GESTURE_BEGIN,
      sessionId,
      sequence: 16,
      payload: { domain: 2, slot: 0, paramIndex: 1, targetId: armedTrackId },
    }),
    marker
  );
  mock.driver.mOnIdle(device);
  assert(drainEnvelopes(mock).envelopes.some((e) => e.type === Omc.MSG.ACK));

  mock.setSelectedIdOverride('other-selected-track');
  mock.midiInHandlers['cc:11:1'].mOnProcessValueChange(device, 1.0);
  mock.midiInHandlers['cc:11:33'].mOnProcessValueChange(device, 1.0);
  assert(Math.abs(mock.eqBands[0].mFreq.process() - 0.4) < 0.01, 'Selected-track switch must veto held EQ write');

  // Toggling mEditorOpen / mInstrumentOpen emits live DELTA fields 10 and 11.
  mock.bankChannels[0].mValue.mEditorOpen.emit(device, 0.0);
  mock.bankChannels[0].mValue.mEditorOpen.emit(device, 1.0);
  mock.bankChannels[0].mValue.mInstrumentOpen.emit(device, 0.0);
  mock.bankChannels[0].mValue.mInstrumentOpen.emit(device, 1.0);
  for (let i = 0; i < 6; i++) mock.driver.mOnIdle(device);
  const editorDeltas = drainEnvelopes(mock).envelopes.filter((e) => e.type === Omc.MSG.DELTA);
  assert(
    editorDeltas.some((e) => e.payload.fieldOrParam === 10),
    'mEditorOpen should emit DELTA fieldOrParam 10'
  );
  assert(
    editorDeltas.some((e) => e.payload.fieldOrParam === 11),
    'mInstrumentOpen should emit DELTA fieldOrParam 11'
  );

  console.log('PASS: Cubase ES5 production driver verification passed');
}());
