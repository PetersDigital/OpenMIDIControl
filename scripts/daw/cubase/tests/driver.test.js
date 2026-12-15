// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

const assert = require('assert');
const fs = require('fs');
const Module = require('module');
const path = require('path');

const Omc = require('../omc_host_codec_es5');

// The driver writes to the Cubase Script Console; keep it out of the test output.
const printResult = console.log;
const scriptLog = [];
console.log = (...parts) => { scriptLog.push(parts.join(' ')); };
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
  const detectionUnits = [];
  const bindings = [];
  const commandBindings = [];
  const actionBindings = [];
  const customVars = [];
  const midiInHandlers = {};
  const sentMidi = [];
  let allowClipReset = true;
  let bankShiftCount = 0;
  let echoHostChanges = false;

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
        // A bound surface value mirrors the host, even when no callback fires.
        const bound = bindings.find((b) => b.surface === sv);
        return bound ? bound.host.process() : val;
      },
      setProcessValue(device, v) {
        val = v;
        if (typeof sv.mOnProcessValueChange === 'function') {
          sv.mOnProcessValueChange(device, v);
        }
        for (const b of bindings) {
          if (b.surface !== sv) continue;
          if (!echoHostChanges) {
            b.host.setProcess(v, device);
          } else if (b.toggle) {
            // Cubase toggle bindings flip on a press and ignore the release.
            if (v >= 0.5) b.host.emit(device, b.host.process() >= 0.5 ? 0 : 1);
          } else if (b.host.process() !== v) {
            b.host.emit(device, v);
          }
        }
        // Cubase reads an action once per tick: a press in its release's tick is lost.
        const now = new Date().getTime();
        const repressed = v >= 0.5 && sv._releasedAt === now;
        if (v < 0.5) sv._releasedAt = now;
        for (const ab of actionBindings) {
          if (ab.surface === sv && v >= 0.5 && !repressed) {
            ab.action.trigger();
          }
        }
        for (const cb of commandBindings) {
          if (cb.surface === sv && v >= 0.5 && cb.canPerform(device)) {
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
  const linkedObjects = [];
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
        linkedObjects.push(ch);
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
      const b = {
        surface,
        host,
        toggle: false,
        setTypeToggle() { b.toggle = true; return b; },
      };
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
      // Names from the command list in Cubase 15 and 16 README_v1.html. Cubase accepts
      // any name, but an unknown command never runs.
      const known = ['Mixer / Meters: Reset', 'Navigate / Up', 'Navigate / Down',
        'Navigate / Left', 'Navigate / Right'];
      if (!known.includes(`${category} / ${name}`)) {
        throw new Error(`unknown Cubase command ${category} / ${name}`);
      }
      const cb = {
        surface,
        category,
        name,
        triggered: 0,
        canPerform(activeMapping) {
          // Cubase 16 throws 'expected native object' without the mapping.
          if (!activeMapping) throw new Error('Argument 0: expected native object, got undefined');
          return allowClipReset;
        },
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
      const unit = [];
      detectionUnits.push(unit);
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
          unit.push(rule);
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
    linkedObjects,
    trackQcs,
    focusedQcs,
    eqBands,
    sendSlots,
    setSelectedIdOverride: (v) => { selectedIdOverride = v; },
    midiInHandlers,
    sentMidi,
    detectionRules,
    /** Cubase attaches when every port pair of any one unit finds its own ports. */
    attachesTo(portNames) {
      return detectionUnits.some((unit) =>
        unit.length <= portNames.length &&
        unit.every((rule) => portNames.some((name) =>
          name.includes(rule.inContains) && name.includes(rule.outContains))));
    },
    commandBindings,
    actionBindings,
    transportValues,
    syncInitialValues,
    getBankShiftCount: () => bankShiftCount,
    setAllowClipReset: (v) => { allowClipReset = v; },
    setEchoHostChanges: (v) => { echoHostChanges = v; },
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
  // Output is paced by time, so each idle callback has to take some.
  const realGetTime = Date.prototype.getTime;
  let clock = 500000;
  Date.prototype.getTime = () => clock;
  const driverIdle = mock.driver.mOnIdle;
  mock.driver.mOnIdle = (device) => {
    clock += 20;
    driverIdle(device);
  };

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

  // A reload drops the surface unless a single matching port re-attaches it.
  assert(mock.attachesTo(['OpenMIDIControl Surface 1']), 'network port must re-attach');
  assert(mock.attachesTo(['OpenMIDIControl-1234']), 'prefixed port must re-attach');
  assert(!mock.attachesTo(['MIDI function', 'Minilab3 MIDI']));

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

  // Toggling mEditorOpen / mInstrumentOpen emits raw 3-byte Note LED feedback (notes 6 and 7).
  mock.sentMidi.length = 0;
  mock.bankChannels[0].mValue.mEditorOpen.emit(device, 0.0);
  mock.bankChannels[0].mValue.mEditorOpen.emit(device, 1.0);
  mock.bankChannels[0].mValue.mInstrumentOpen.emit(device, 0.0);
  mock.bankChannels[0].mValue.mInstrumentOpen.emit(device, 1.0);
  assert(
    mock.sentMidi.some((m) => m[0] === 0x90 && m[1] === 6 && m[2] === 127),
    'mEditorOpen should emit raw Note 6 LED on'
  );
  assert(
    mock.sentMidi.some((m) => m[0] === 0x90 && m[1] === 7 && m[2] === 127),
    'mInstrumentOpen should emit raw Note 7 LED on'
  );
  Date.prototype.getTime = realGetTime;
}());

// Live regression scenarios from the v0.7.0 Cubase 16 hardware pass.
(function runLiveRegressions() {
  const realGetTime = Date.prototype.getTime;
  let clock = 1000000;
  Date.prototype.getTime = function () { return clock; };

  function startSession(setup) {
    const mock = createMockMidiremote();
    loadDriverWithMock(mock);
    if (setup) setup(mock);
    const device = { id: 'dev-live' };
    const mapping = { id: 'map-live' };
    mock.driver.mOnActivate(device);
    mock.page.mOnActivate(device, mapping);
    let marker = 1;
    let sequence = 1;
    const rx = {
      control: Omc.makeLaneReceiver(Omc.CONTROL_CHANNEL, 0),
      metadata: Omc.makeLaneReceiver(Omc.METADATA_CHANNEL, 0),
    };
    const s = {
      mock,
      device,
      mapping,
      sessionId: 0,
      send(type, payload) {
        marker = mock.sendControlEnvelope(
          device,
          Omc.encodeEnvelope({ type, sessionId: s.sessionId, sequence: sequence++, payload }),
          marker
        );
      },
      idle(count = 1, stepMs = 20, each) {
        for (let i = 0; i < count; i++) {
          if (each) each(i);
          clock += stepMs;
          mock.driver.mOnIdle(device);
        }
      },
      /** Returns decoded envelopes plus raw voice messages, in arrival order. */
      take() {
        const envelopes = [];
        const raw = [];
        for (const bytes of mock.sentMidi.splice(0, mock.sentMidi.length)) {
          const ch = bytes[0] & 0x0F;
          const framed = (bytes[0] & 0xF0) === 0xB0 &&
            (ch === Omc.CONTROL_CHANNEL || ch === Omc.METADATA_CHANNEL);
          if (!framed) {
            raw.push(bytes);
            continue;
          }
          const lane = ch === Omc.CONTROL_CHANNEL ? rx.control : rx.metadata;
          const ev = lane.handleCc(bytes[1], bytes[2]);
          if (ev && ev.kind === 'envelope') envelopes.push(ev.envelope);
        }
        return { envelopes, raw };
      },
      note(ch, note, on) {
        mock.midiInHandlers[`note:${ch}:${note}`].setProcessValue(device, on ? 1 : 0);
      },
      confirmMetadata(marker) {
        mock.midiInHandlers[`cc:${Omc.METADATA_CHANNEL}:116`]
          .mOnProcessValueChange(device, marker / 127);
      },
      cc(ch, cc, value7) {
        mock.midiInHandlers[`cc:${ch}:${cc}`].setProcessValue(device, value7 / 127);
      },
    };
    s.send(Omc.MSG.HELLO, {
      clientMajor: 1, clientMinor: 0, requestedCapabilities: 0x1FFF, clientName: 'Live',
    });
    s.idle();
    s.sessionId = s.take().envelopes.find((e) => e.type === Omc.MSG.WELCOME)
      .payload.assignedSessionId;
    s.send(Omc.MSG.SNAPSHOT_REQUEST, { scopeFlags: 0x03, reason: 0 });
    s.idle(60);
    s.take();
    mock.setEchoHostChanges(true);
    return s;
  }

  /** A project of numbered tracks that the 8-strip bank can move across. */
  function useProject(mock, count, selected) {
    const tracks = Array.from({ length: count }, (_, i) => ({
      ...fixture.strips[0], id: `trk-${i}`, title: `Track ${i}`, mixerIndex: i + 1,
    }));
    const project = { tracks, offset: 0, steps: 0, selected, device: null, mapping: null };
    const last = Math.max(0, count - 8);
    project.show = (offset) => {
      project.offset = Math.max(0, Math.min(last, offset));
      mock.bankChannels.forEach((ch, i) => {
        ch._data = tracks[project.offset + i] || null;
        if (project.device && ch.mOnTitleChange) {
          ch.mOnTitleChange(project.device, project.mapping, ch._data ? ch._data.title : '');
        }
      });
    };
    project.select = (id) => {
      project.selected = id;
      mock.setSelectedIdOverride(id);
      if (project.device && mock.selectedChannel.mOnTitleChange) {
        mock.selectedChannel.mOnTitleChange(project.device, project.mapping, id);
      }
    };
    project.visible = () => mock.bankChannels.map((ch) => (ch._data ? ch._data.id : ''));
    mock.selectedChannel.getRuntimeID = () =>
      tracks.find((t) => t.id === project.selected) || { mixerIndex: 999 };
    const moves = { prevBank: -8, nextBank: 8, shiftLeft: -1, shiftRight: 1 };
    for (const ab of mock.actionBindings) {
      const name = ab.surface.name.replace('OMC Action ', '');
      if (moves[name] === undefined) continue;
      ab.action = { trigger() { project.steps++; project.show(project.offset + moves[name]); } };
    }
    project.show(0);
    mock.setSelectedIdOverride(selected);
    return project;
  }

  function startProject(count, selected) {
    let project;
    const s = startSession((mock) => { project = useProject(mock, count, selected); });
    project.device = s.device;
    project.mapping = s.mapping;
    s.project = project;
    return s;
  }

  const action = (s, actionCode) => s.send(Omc.MSG.ACTION, {
    actionCode, slot: 0, paramIndex: 0, arg: 0, targetId: '',
  });

  const locator = (s) =>
    s.mock.page.mHostAccess.mTransport.mTimeDisplay.mPrimary.mTransportLocator;
  const tests = {
    'live updates never interleave with an active snapshot'() {
      const s = startSession();
      s.send(Omc.MSG.SNAPSHOT_REQUEST, { scopeFlags: 0xFF, reason: 0 });
      s.idle(120, 20, (i) => locator(s).mOnChange(s.device, s.mapping, `1.1.1.${i}`, 'bars'));
      const { envelopes } = s.take();
      const begin = envelopes.findIndex((e) => e.type === Omc.MSG.SNAPSHOT_BEGIN);
      const end = envelopes.findIndex((e) => e.type === Omc.MSG.SNAPSHOT_END);
      assert(begin >= 0 && end > begin, 'snapshot must complete during playback');
      const { revision } = envelopes[begin].payload;
      for (const e of envelopes.slice(begin, end + 1)) {
        assert.strictEqual(e.payload.revision, revision);
      }
      assert(
        envelopes.slice(end + 1).some((e) => e.type === Omc.MSG.TRANSPORT_STATE),
        'transport updates resume after the snapshot'
      );
    },

    'a confirmed snapshot does not wait for the idle loop'() {
      const s = startSession();
      s.send(Omc.MSG.SNAPSHOT_REQUEST, { scopeFlags: 0xFF, reason: 0 });
      s.idle();
      let done = false;
      let rounds = 0;
      let largestBurst = 0;
      while (!done && rounds++ < 100) {
        const bytes = s.mock.sentMidi.slice();
        const markers = bytes.filter((m) => m[0] === 0xBF && m[1] === 115).map((m) => m[2]);
        largestBurst = Math.max(largestBurst, markers.length);
        done = s.take().envelopes.some((e) => e.type === Omc.MSG.SNAPSHOT_END);
        // The host sees one value per address and tick, so only the last ACK arrives.
        if (markers.length) s.confirmMetadata(markers[markers.length - 1]);
      }
      assert(done, 'snapshot must finish without further idle callbacks');
      assert(largestBurst <= 16, `unconfirmed frames: ${largestBurst}`);
    },

    'a clip light cleared without a callback goes out in the app'() {
      const s = startSession();
      const clip = s.mock.bankChannels[0].mValue.mVUMeterClip;
      clip.emit(s.device, 1);
      s.idle(5);
      const clipCc = (out) => out.raw.filter((m) => m[0] === 0xBD && m[1] === 10).map((m) => m[2]);
      assert.deepStrictEqual(clipCc(s.take()), [127]);
      // Cubase 16 Reset Meters cleared its clip lights without telling the app.
      clip.setProcess(0);
      s.idle(5);
      assert.deepStrictEqual(clipCc(s.take()), [0]);
    },

    'replies leave at once'() {
      const s = startSession();
      s.send(Omc.MSG.PING, { nonce: 7 });
      assert(s.take().envelopes.some((e) => e.type === Omc.MSG.PONG));
    },

    'timecode, meters and text follow their own callbacks'() {
      const s = startSession();
      clock += 200;
      locator(s).mOnChange(s.device, s.mapping, '5.1.1.0', 'bars');
      clock += 200;
      s.mock.bankChannels[0].mValue.mVUMeter.emit(s.device, 0.5);
      clock += 200;
      s.mock.bankChannels[0].mValue.mVolume.emit(s.device, 0.6, '-7.0');
      const out = s.take();
      assert(out.envelopes.some((e) => e.type === Omc.MSG.TRANSPORT_STATE));
      assert(out.raw.some((m) => m[0] === 0xBD && m[1] === 1 && m[2] === 64));
      assert(out.envelopes.some((e) => e.type === Omc.MSG.DELTA && e.payload.text === '-7.0'));
    },

    'a new selection does not restart a strip snapshot'() {
      const s = startSession();
      s.send(Omc.MSG.SNAPSHOT_REQUEST, { scopeFlags: 0x03, reason: 3 });
      s.idle();
      s.mock.setSelectedIdOverride('track-elsewhere');
      s.idle(30);
      const begins = s.take().envelopes.filter((e) => e.type === Omc.MSG.SNAPSHOT_BEGIN);
      assert.strictEqual(begins.length, 1);
    },

    'a bank that is still moving is sent once it stands still'() {
      const s = startSession();
      s.send(Omc.MSG.SNAPSHOT_REQUEST, { scopeFlags: 0x03, reason: 3 });
      s.idle(8, 20, (i) => {
        s.mock.bankChannels[i].getUniqueIDString = () => `moved-${i}`;
        s.mock.bankChannels[i].mOnTitleChange(s.device, s.mapping, `Moved ${i}`);
      });
      s.idle(30);
      const { envelopes } = s.take();
      const begins = envelopes.filter((e) => e.type === Omc.MSG.SNAPSHOT_BEGIN);
      assert(begins.length <= 2, `snapshots started: ${begins.length}`);
      const end = envelopes.findIndex((e) => e.type === Omc.MSG.SNAPSHOT_END);
      const ids = envelopes.slice(0, end).filter((e) => e.type === Omc.MSG.STRIP_STATE)
        .slice(-9).map((e) => e.payload.trackId);
      assert.deepStrictEqual(ids.slice(0, 8), [0, 1, 2, 3, 4, 5, 6, 7].map((i) => `moved-${i}`));
    },

    'a page request keeps the strip refresh it overtakes'() {
      const s = startSession();
      s.mock.bankChannels[2].getUniqueIDString = () => 'moved-2';
      s.mock.bankChannels[2].mOnTitleChange(s.device, s.mapping, 'Moved');
      s.send(Omc.MSG.SNAPSHOT_REQUEST, { scopeFlags: 0x04, reason: 3 });
      s.idle(40);
      const strips = s.take().envelopes.filter((e) => e.type === Omc.MSG.STRIP_STATE);
      assert(strips.some((e) => e.payload.slot === 2 && e.payload.trackId === 'moved-2'));
    },

    'a selected track outside the bank is reported without a slot'() {
      const s = startSession();
      s.mock.setSelectedIdOverride('track-elsewhere');
      s.idle(5);
      const bank = s.take().envelopes.filter((e) => e.type === Omc.MSG.BANK_STATE).pop();
      assert(bank, 'a new selection must be reported without a SELECT lamp');
      assert.strictEqual(bank.payload.selectedTrackId, 'track-elsewhere');
      assert.strictEqual(bank.payload.selectedSlot, -1);
    },

    'SELECT lamps follow the selection, however Cubase orders its updates'() {
      const s = startSession();
      const lampOf = (slot) => s.mock.bankChannels[slot].mValue.mSelected;
      const lamps = {};
      const readLamps = () => {
        for (const m of s.take().raw) {
          if ((m[0] & 0xF0) === 0x90 && m[1] === 3) lamps[m[0] & 0x0F] = m[2] > 0;
        }
        return Object.keys(lamps).filter((slot) => lamps[slot]).map(Number);
      };
      const select = (slot) =>
        s.mock.setSelectedIdOverride(s.mock.bankChannels[slot].getUniqueIDString());
      const rename = () => s.mock.selectedChannel.mOnTitleChange(s.device, s.mapping, 'Next');
      const clear = (slot) => lampOf(slot).emit(s.device, 0);
      [0, 1, 2, 3].forEach((slot) => {
        lampOf(slot).emit(s.device, 1);
        clear(slot);
      });
      s.idle(5);
      readLamps();

      select(2);
      lampOf(2).emit(s.device, 1);
      s.idle(5);
      assert.deepStrictEqual(readLamps(), [2]);

      // The values read back are already new when the track name changes.
      select(1);
      lampOf(2).setProcess(0);
      lampOf(1).setProcess(1);
      rename();
      clear(2);
      lampOf(1).emit(s.device, 1);
      s.idle(5);
      assert.deepStrictEqual(readLamps(), [1]);

      // The values read back are still old when the track name changes.
      select(3);
      clear(1);
      lampOf(3).emit(s.device, 1);
      lampOf(1).setProcess(1);
      lampOf(3).setProcess(0);
      rename();
      s.idle(5);
      select(0);
      clear(3);
      lampOf(0).emit(s.device, 1);
      s.idle(5);
      assert.deepStrictEqual(readLamps(), [0]);
    },

    'a mute change is not lost when a track name changes first'() {
      const s = startSession();
      const { mMute } = s.mock.bankChannels[1].mValue;
      const on = mMute.process() < 0.5 ? 1 : 0;
      mMute.setProcess(on);
      s.mock.bankChannels[1].mOnTitleChange(s.device, s.mapping, 'Renamed');
      mMute.emit(s.device, on);
      s.idle(60);
      const notes = s.take().raw.filter((m) => m[0] === 0x91 && m[1] === 2).map((m) => m[2]);
      assert.deepStrictEqual(notes, [on ? 127 : 0]);
    },

    'a new selection is reported at once with its own parameters'() {
      const s = startSession();
      s.mock.setSelectedIdOverride(s.mock.bankChannels[1].getUniqueIDString());
      s.mock.trackQcs[2].setProcess(0.9);
      s.mock.bankChannels[1].mValue.mSelected.emit(s.device, 1);
      clock += 100;
      s.mock.selectedChannel.mOnTitleChange(s.device, s.mapping, 'Next');
      const { envelopes } = s.take();
      const bank = envelopes.find((e) => e.type === Omc.MSG.BANK_STATE);
      assert(bank, 'the selection must not wait for the idle loop');
      assert.strictEqual(bank.payload.selectedSlot, 1);
      assert(envelopes.some((e) =>
        (e.type === Omc.MSG.DELTA || e.type === Omc.MSG.PARAMETER_STATE) &&
        e.payload.value14 === Math.round(0.9 * 16383)));
    },

    'a host value that moves without a callback is still sent'() {
      const s = startSession();
      s.mock.bankChannels[3].mValue.mPan.setProcess(0.75);
      s.mock.eqBands[1].mGain.setProcess(0.25);
      s.mock.eqBands[2].mOn.setProcess(0);
      s.idle(5);
      const { raw } = s.take();
      const pan = Math.round(0.75 * 16383);
      assert(raw.some((m) => m[0] === 0xB3 && m[1] === 10 && m[2] === pan >> 7));
      assert(raw.some((m) => m[0] === 0xB3 && m[1] === 42 && m[2] === (pan & 0x7F)));
      assert(raw.some((m) => m[0] === 0xBB && m[1] === 7 && m[2] === 32));
      assert(raw.some((m) => m[0] === 0xBB && m[1] === 10 && m[2] === 0));
      s.idle(5);
      assert.deepStrictEqual(s.take().raw, [], 'a value at rest is sent once');
    },

    'playback timecode is limited to 20 updates per second'() {
      const s = startSession();
      s.idle(50, 20, (i) => locator(s).mOnChange(s.device, s.mapping, `2.1.1.${i}`, 'bars'));
      const count = s.take().envelopes
        .filter((e) => e.type === Omc.MSG.TRANSPORT_STATE).length;
      assert(count >= 15 && count <= 21, `expected at most 20 updates, got ${count}`);
    },

    'extended parameters stream raw 14-bit values while the host moves them'() {
      const s = startSession();
      s.mock.trackQcs[2].emit(s.device, 0.5);
      s.mock.eqBands[1].mGain.emit(s.device, 1);
      s.mock.sendSlots[3].mLevel.emit(s.device, 0);
      const { raw } = s.take();
      const v = Math.round(0.5 * 16383);
      assert.deepStrictEqual(raw, [
        [0xB0 | 10, 18, v >> 7], [0xB0 | 10, 50, v & 0x7F],
        [0xB0 | 11, 7, 127], [0xB0 | 11, 39, 127],
        [0xB0 | 12, 12, 0], [0xB0 | 12, 44, 0],
      ]);
    },

    'display text follows continuous host movement without waiting for rest'() {
      const s = startSession();
      s.idle(30, 20, (i) => {
        s.mock.bankChannels[0].mValue.mVolume.emit(s.device, 0.3 + i / 100, `-${40 - i}.0`);
        s.mock.trackQcs[0].emit(s.device, 0.3 + i / 100, `${i} Hz`);
      });
      const deltas = s.take().envelopes.filter((e) => e.type === Omc.MSG.DELTA);
      const volume = deltas.filter((e) => e.payload.kind === 0 && e.payload.fieldOrParam === 0);
      const qc = deltas.filter((e) => e.payload.kind === 1);
      assert(volume.length >= 5, `volume text updates: ${volume.length}`);
      assert(qc.length >= 5, `QC text updates: ${qc.length}`);
    },

    'display text also follows a drag held in the app, without value echo'() {
      const s = startSession();
      const targetId = s.mock.bankChannels[0].getUniqueIDString();
      s.send(Omc.MSG.GESTURE_BEGIN, { domain: 0, slot: 0, paramIndex: 0, targetId });
      s.idle();
      s.take();
      s.idle(20, 20, (i) => {
        s.mock.midiInHandlers['pb:0'].setProcessValue(s.device, 0.4 + i / 100);
        s.mock.bankChannels[0].mValue.mVolume.emit(s.device, 0.4 + i / 100, `-${30 - i}.0`);
      });
      const out = s.take();
      assert(!out.raw.some((m) => m[0] === 0xE0), 'held fader must not be echoed');
      const texts = out.envelopes
        .filter((e) => e.type === Omc.MSG.DELTA).map((e) => e.payload.text);
      assert(texts.length >= 3, `text updates while held: ${texts.length}`);
    },

    'host value is confirmed once an app write settles'() {
      const s = startSession();
      s.cc(10, 16, 64);
      s.cc(10, 48, 0);
      // A stepped plug-in parameter snaps to its own nearest value.
      s.mock.trackQcs[0].emit(s.device, 0.25, 'Step 1');
      assert(!s.take().raw.some((m) => m[0] === (0xB0 | 10)), 'no echo while guarded');
      s.idle(30);
      const v = Math.round(0.25 * 16383);
      const sent = s.take().raw.filter((m) => m[0] === (0xB0 | 10));
      assert.deepStrictEqual(sent, [[0xB0 | 10, 16, v >> 7], [0xB0 | 10, 48, v & 0x7F]]);
    },

    'a release that arrives after the next drag does not undo it'() {
      const s = startSession();
      const targetId = s.mock.bankChannels[0].getUniqueIDString();
      const key = { domain: 0, slot: 0, paramIndex: 0 };
      const fader = s.mock.midiInHandlers['pb:0'];
      s.send(Omc.MSG.GESTURE_BEGIN, { ...key, targetId });
      fader.setProcessValue(s.device, 0.5);
      // Pitch bends are not confirmed, so the next drag reached Cubase 1.5 s before this
      // release did during playback.
      fader.setProcessValue(s.device, 0.3);
      s.send(Omc.MSG.GESTURE_END, { ...key, finalValue14: Math.round(0.5 * 16383), cancelled: false });
      const volume = s.mock.bankChannels[0].mValue.mVolume.process();
      assert(Math.abs(volume - 0.3) < 0.001, `the fader went back to ${volume}`);
    },

    'a release that arrives after two quick touches does not undo the second'() {
      const s = startSession();
      const targetId = s.mock.bankChannels[0].getUniqueIDString();
      const key = { domain: 0, slot: 0, paramIndex: 0 };
      const fader = s.mock.midiInHandlers['pb:0'];
      // Both touches' positions arrived before the first touch itself, 213 ms apart.
      fader.setProcessValue(s.device, 0.5);
      fader.setProcessValue(s.device, 0.3);
      s.send(Omc.MSG.GESTURE_BEGIN, { ...key, targetId });
      s.send(Omc.MSG.GESTURE_END, { ...key, finalValue14: Math.round(0.5 * 16383), cancelled: false });
      const volume = s.mock.bankChannels[0].mValue.mVolume.process();
      assert(Math.abs(volume - 0.3) < 0.001, `the fader went back to ${volume}`);
    },

    'a slider release that arrives after the next drag does not undo it'() {
      const s = startSession();
      const targetId = s.mock.selectedChannel.getUniqueIDString();
      const key = { domain: 1, slot: 0, paramIndex: 2 };
      const move = (norm) => {
        const v = Math.round(norm * 16383);
        s.mock.midiInHandlers['cc:10:18'].setProcessValue(s.device, (v >> 7) / 127);
        s.mock.midiInHandlers['cc:10:50'].setProcessValue(s.device, (v & 0x7F) / 127);
      };
      s.send(Omc.MSG.GESTURE_BEGIN, { ...key, targetId });
      move(0.5);
      // The next drag's live values reached Cubase before this release did.
      move(0.3);
      s.send(Omc.MSG.GESTURE_END, { ...key, finalValue14: Math.round(0.5 * 16383), cancelled: false });
      const qc = s.mock.trackQcs[2].process();
      assert(Math.abs(qc - 0.3) < 0.001, `the Quick Control went back to ${qc}`);
    },

    'automation that moved a held control is delivered after release'() {
      const s = startSession();
      const targetId = s.mock.bankChannels[0].getUniqueIDString();
      const key = { domain: 0, slot: 0, paramIndex: 0 };
      s.send(Omc.MSG.GESTURE_BEGIN, { ...key, targetId });
      s.mock.bankChannels[0].mValue.mVolume.emit(s.device, 0.75);
      s.send(Omc.MSG.GESTURE_END, { ...key, finalValue14: 0, cancelled: true });
      s.idle(30);
      const bends = s.take().raw.filter((m) => m[0] === 0xE0);
      const v = Math.round(0.75 * 16383);
      assert.deepStrictEqual(bends, [[0xE0, v & 0x7F, v >> 7]]);
    },

    'a repeated release does not end the next touch'() {
      const s = startSession();
      const targetId = s.mock.bankChannels[0].getUniqueIDString();
      const key = { domain: 0, slot: 0, paramIndex: 0 };
      s.send(Omc.MSG.GESTURE_BEGIN, { ...key, targetId });
      const end = Omc.encodeEnvelope({
        type: Omc.MSG.GESTURE_END,
        sessionId: s.sessionId,
        sequence: 500,
        payload: { ...key, finalValue14: 4000, cancelled: false },
      });
      s.mock.sendControlEnvelope(s.device, end, 60);
      s.send(Omc.MSG.GESTURE_BEGIN, { ...key, targetId });
      s.mock.sendControlEnvelope(s.device, end, 90);
      s.idle(30);
      s.take();
      s.mock.bankChannels[0].mValue.mVolume.emit(s.device, 0.9);
      assert(!s.take().raw.some((m) => m[0] === 0xE0), 'second touch must still be held');
    },

    'text of every strip keeps updating while all faders move'() {
      const s = startSession();
      s.idle(100, 20, (i) => {
        for (let slot = 0; slot < 8; slot++) {
          s.mock.bankChannels[slot].mValue.mVolume.emit(s.device, 0.2 + i / 200, `-${i}.${slot}`);
        }
      });
      const perSlot = Array(8).fill(0);
      for (const e of s.take().envelopes) {
        if (e.type === Omc.MSG.DELTA) perSlot[e.payload.slot]++;
      }
      assert(Math.min(...perSlot) >= 8, `updates per strip: ${perSlot}`);
    },

    'every press of an EQ or Send switch flips the real host state once'() {
      const s = startSession();
      const prePost = s.mock.sendSlots[2].mPrePost;
      const press = () => {
        s.cc(12, 10, 127);
        s.cc(12, 42, 127);
        s.idle(3);
        s.cc(12, 10, 0);
        s.cc(12, 42, 0);
        s.idle(3);
      };
      const seen = [];
      for (let i = 0; i < 6; i++) {
        press();
        seen.push(prePost.process());
      }
      assert.deepStrictEqual(seen, [1, 0, 1, 0, 1, 0]);
      // A change made in Cubase must not make the next press a dead one.
      prePost.emit(s.device, 1);
      press();
      assert.strictEqual(prePost.process(), 0);
      const states = s.take().raw
        .filter((m) => m[0] === (0xB0 | 12) && m[1] === 10).map((m) => m[2]);
      assert.deepStrictEqual(states, [127, 0, 127, 0, 127, 0, 127, 0]);
    },

    'a bank shift reloads only the mixer, even with a new selection'() {
      const s = startSession();
      s.mock.setSelectedIdOverride('another-track');
      s.mock.bankChannels[0].mOnTitleChange(s.device, s.mapping, 'Shifted');
      s.idle(60);
      const begins = s.take().envelopes.filter((e) => e.type === Omc.MSG.SNAPSHOT_BEGIN);
      assert.deepStrictEqual(begins.map((e) => e.payload.scopeFlags), [0x03]);
    },

    'strips that Cubase merely announces again are not sent again'() {
      const s = startSession();
      const announce = () => {
        s.mock.bankChannels.forEach((channel) =>
          channel.mOnTitleChange(s.device, s.mapping, channel._data ? channel._data.title : ''));
      };
      announce();
      s.idle(60);
      s.take();
      const begins = () =>
        s.take().envelopes.filter((e) => e.type === Omc.MSG.SNAPSHOT_BEGIN).length;
      announce();
      s.idle(60);
      assert.strictEqual(begins(), 0);

      // A refresh that is already running stays valid too.
      s.send(Omc.MSG.SNAPSHOT_REQUEST, { scopeFlags: 0x03, reason: 3 });
      announce();
      s.idle(60);
      assert.strictEqual(begins(), 1);

      // Another track under the same name is a real change.
      s.mock.bankChannels[2].getUniqueIDString = () => 'other-track';
      announce();
      s.idle(60);
      assert.strictEqual(begins(), 1);
    },

    'a strip change during a touch reloads the mixer after release'() {
      const s = startSession();
      const targetId = s.mock.bankChannels[0].getUniqueIDString();
      const key = { domain: 0, slot: 0, paramIndex: 0 };
      s.send(Omc.MSG.GESTURE_BEGIN, { ...key, targetId });
      s.mock.bankChannels[3].mOnTitleChange(s.device, s.mapping, 'Changed');
      s.idle(20);
      assert(!s.take().envelopes.some((e) => e.type === Omc.MSG.SNAPSHOT_BEGIN));
      s.send(Omc.MSG.GESTURE_END, { ...key, finalValue14: 8000, cancelled: false });
      s.idle(60);
      assert(s.take().envelopes.some((e) => e.type === Omc.MSG.SNAPSHOT_BEGIN));
    },

    'switches changed during a snapshot are repeated after it'() {
      const s = startSession();
      s.send(Omc.MSG.SNAPSHOT_REQUEST, { scopeFlags: 0xFF, reason: 0 });
      s.mock.bankChannels[1].mValue.mMute.emit(s.device, 1);
      const isMuteLit = (m) => m[0] === 0x91 && m[1] === 2 && m[2] === 127;
      assert.strictEqual(s.take().raw.filter(isMuteLit).length, 1);
      s.idle(120);
      assert.strictEqual(s.take().raw.filter(isMuteLit).length, 1);
    },

    'the domain the app asked for is refreshed first on track selection'() {
      const s = startSession();
      s.send(Omc.MSG.SNAPSHOT_REQUEST, { scopeFlags: 0x10, reason: 0 });
      s.idle(60);
      s.take();
      for (const qc of s.mock.trackQcs) qc.mOnTitleChange(s.device, s.mapping, 'QC', 'New QC');
      for (const send of s.mock.sendSlots) {
        send.mLevel.mOnTitleChange(s.device, s.mapping, 'New Bus', 'Level');
      }
      s.idle(80);
      const order = s.take().envelopes
        .filter((e) => e.type === Omc.MSG.PARAMETER_STATE).map((e) => e.payload.domain);
      assert.strictEqual(order.length, 16);
      assert.deepStrictEqual(order.slice(0, 8), [3, 3, 3, 3, 3, 3, 3, 3]);
    },

    'a bank step is a press with a real gap before its release'() {
      const s = startSession();
      const { surface } = s.mock.actionBindings.find(
        (b) => b.surface.name === 'OMC Action nextBank'
      );
      const edges = [];
      const apply = surface.setProcessValue;
      surface.setProcessValue = (device, v) => {
        edges.push([v, clock]);
        apply.call(surface, device, v);
      };
      s.note(9, 7, true);
      s.note(9, 7, false);
      assert.deepStrictEqual(edges.map(([v]) => v), [1]);
      s.idle(10);
      assert.deepStrictEqual(edges.map(([v]) => v), [1, 0]);
      assert(edges[1][1] - edges[0][1] >= 40, `gap ${edges[1][1] - edges[0][1]} ms`);

      // A second step during the gap still counts as its own press.
      edges.length = 0;
      s.note(9, 7, true);
      s.note(9, 7, false);
      s.note(9, 7, true);
      s.idle(10);
      assert.deepStrictEqual(edges.map(([v]) => v), [1, 0, 1, 0]);
    },

    'the bank opens at the selected track'() {
      const s = startProject(24, 'trk-13');
      s.idle(100);
      for (const line of ['script loaded', 'page activated', 'app session', 'follow: start, track trk-13',
        'follow: nextBank', 'follow: stop after 1 steps, track is on strip']) {
        assert(scriptLog.some((l) => l.includes(line)), `Script Console misses: ${line}`);
      }
      assert(s.project.visible().includes('trk-13'), `bank shows ${s.project.visible()}`);
      s.take();
      s.send(Omc.MSG.SNAPSHOT_REQUEST, { scopeFlags: 0x03, reason: 7 });
      s.idle(60);
      const bank = s.take().envelopes.filter((e) => e.type === Omc.MSG.BANK_STATE).pop();
      assert.strictEqual(bank.payload.selectedTrackId, 'trk-13');
      assert(bank.payload.selectedSlot >= 0, 'the selected strip must be lit');
    },

    'the selected track gets no direct link of its own'() {
      // Cubase 16 drops the surface on Reload Scripts while one exists.
      const s = startProject(24, 'trk-13');
      assert(!s.mock.linkedObjects.includes(s.mock.selectedChannel),
        'the strips look the selected track up instead');
      assert(s.mock.linkedObjects.length > 0, 'the strips keep their links');
    },

    'the bank takes every step the selected track needs'() {
      const s = startProject(24, 'trk-20');
      s.idle(100);
      assert(s.project.visible().includes('trk-20'), `bank shows ${s.project.visible()}`);
      assert.strictEqual(s.project.steps, 2);
    },

    'the bank follows a track selected outside it'() {
      const s = startProject(24, 'trk-0');
      s.idle(20);
      s.project.select('trk-20');
      s.idle(100);
      assert(s.project.visible().includes('trk-20'), `bank shows ${s.project.visible()}`);
      s.project.select('trk-3');
      s.idle(100);
      assert(s.project.visible().includes('trk-3'), `bank shows ${s.project.visible()}`);
    },

    'a locked bank stays where it is'() {
      const s = startProject(24, 'trk-0');
      s.idle(20);
      action(s, 2);
      s.idle(5);
      s.project.select('trk-20');
      s.idle(100);
      assert.strictEqual(s.project.offset, 0);
      assert.strictEqual(s.project.steps, 0);
    },

    'a new app session starts with the bank following again'() {
      const s = startProject(24, 'trk-0');
      s.idle(20);
      action(s, 2);
      s.idle(5);
      s.sessionId = 0;
      s.send(Omc.MSG.HELLO, {
        clientMajor: 1, clientMinor: 0, requestedCapabilities: 0x1FFF, clientName: 'Live',
      });
      s.idle();
      s.sessionId = s.take().envelopes.find((e) => e.type === Omc.MSG.WELCOME)
        .payload.assignedSessionId;
      s.project.select('trk-20');
      s.idle(100);
      assert(s.project.visible().includes('trk-20'), `bank shows ${s.project.visible()}`);
    },

    'only instrument tracks offer the instrument button'() {
      const s = startProject(8, 'trk-0');
      // The type names Cubase 16 reported in the Script Console.
      const types = ['AudioChannel', 'Synth', 'SamplerChannel', 'FxChannel', 'MidiChannel',
        'DrumChannel', 'OutputChannel', 'AudioChannel'];
      types.forEach((type, i) => {
        s.mock.bankChannels[i]._data = { ...s.project.tracks[i], type };
        s.mock.bankChannels[i].mOnTitleChange(s.device, s.mapping, `T${i}`);
      });
      s.take();
      s.send(Omc.MSG.SNAPSHOT_REQUEST, { scopeFlags: 0x01, reason: 7 });
      s.idle(80);
      const strips = s.take().envelopes.filter((e) => e.type === Omc.MSG.STRIP_STATE);
      const offers = (slot) => {
        const strip = strips.filter((e) => e.payload.slot === slot).pop();
        return (strip.payload.availabilityMask & (1 << 10)) !== 0;
      };
      assert.deepStrictEqual(types.map((_, i) => offers(i)),
        // Sampler and Drum tracks edit their instrument in the lower zone instead.
        [false, true, false, false, false, false, false, false]);
      const typeOf = (slot) => strips.filter((e) => e.payload.slot === slot).pop().payload.channelType;
      assert.deepStrictEqual(types.map((_, i) => typeOf(i)), [1, 2, 3, 6, 4, 3, 7, 1]);
      assert((strips.filter((e) => e.payload.slot === 0).pop().payload.availabilityMask & (1 << 9)) !== 0,
        'the other buttons stay available');
    },

    'a channel type the script does not know is logged once'() {
      const s = startProject(8, 'trk-0');
      s.mock.bankChannels[3]._data = { ...s.project.tracks[3], type: 'MysteryChannel', title: 'FX 01' };
      s.mock.bankChannels[3].mOnTitleChange(s.device, s.mapping, 'FX 01');
      s.mock.bankChannels[3].mOnTitleChange(s.device, s.mapping, 'FX 01');
      s.idle(20);
      const lines = scriptLog.filter((l) => l.includes('MysteryChannel'));
      assert.strictEqual(lines.length, 1, lines.join(' | '));
      assert(lines[0].includes('FX 01'), lines[0]);
    },

    'banking by hand is not undone'() {
      const s = startProject(24, 'trk-2');
      s.idle(20);
      action(s, 5);
      s.idle(100);
      assert.strictEqual(s.project.offset, 8);
      // A bank press overrides a selection the bank has not reached yet.
      s.project.select('trk-20');
      action(s, 4);
      s.idle(100);
      assert.strictEqual(s.project.offset, 0);
    },

    'the bank stops looking for a track it cannot show'() {
      const s = startProject(24, 'trk-0');
      s.idle(20);
      s.project.select('hidden-track');
      s.idle(200);
      const steps = s.project.steps;
      assert(steps <= 4, `steps taken: ${steps}`);
      s.idle(200);
      assert.strictEqual(s.project.steps, steps, 'the bank must come to rest');
    },

    'arrow buttons run the Cubase navigation commands'() {
      const s = startSession();
      const names = { 8: 'Up', 9: 'Left', 10: 'Right', 11: 'Down' };
      for (const note of Object.keys(names)) {
        const binding = s.mock.commandBindings.find(
          (b) => b.category === 'Navigate' && b.name === names[note]
        );
        assert(binding, `${names[note]} must be bound`);
        s.note(9, note, true);
        s.note(9, note, false);
        assert.strictEqual(binding.triggered, 1);
      }
    },
  };

  const failures = [];
  for (const name of Object.keys(tests)) {
    try {
      tests[name]();
    } catch (e) {
      const detail = String(e.message).split('\n').slice(0, 12).join('\n      ');
      failures.push(`FAIL: ${name}\n      ${detail}`);
    }
  }
  Date.prototype.getTime = realGetTime;
  if (failures.length) {
    console.error(failures.join('\n'));
    process.exit(1);
  }
  printResult('PASS: Cubase ES5 production driver verification passed');
}());
