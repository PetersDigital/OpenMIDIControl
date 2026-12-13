# OpenMIDIControl Cubase / Nuendo MIDI Remote Driver

Production ES5 MIDI Remote driver implementing **Open Host Protocol (`OMC-HP v1.0`)** over Steinberg's `midiremote_api_v1` module for Cubase 14 / 15 / 16+.

## Files

- `PetersDigital_OpenMIDIControl.js` — Main ES5 MIDI Remote driver script (detection, 8-strip + master mixer bank, DirectAccess metadata, host-formatted feedback including MIDI pan `Off`, bounded snapshot streaming with identity-change restart, active-touch veto + deferred banking, 30 Hz metering, and transport).
- `omc_host_codec_es5.js` — Shared ES5 OMC-HP binary codec, 6-bit CC framer (`CC 102–117`), and session manager (shared with Dart golden conformance vectors).
- `fixtures/mock_session_fixture.json` — Deterministic mock Cubase project fixture used by automated tests.
- `tests/driver.test.js` — Mock `midiremote_api_v1` verification suite covering handshake, atomic snapshots, MIDI pan `Off`, touch-remap veto, deferred banking, metering, clip reset `canPerform()`, transport, and ES5 checks.

## Local Installation (Windows)

Copy both `PetersDigital_OpenMIDIControl.js` and `omc_host_codec_es5.js` into Cubase's MIDI Remote Local scripts folder:

```text
%USERPROFILE%\Documents\Steinberg\Cubase\MIDI Remote\Driver Scripts\Local\PetersDigital\OpenMIDIControl\
├── PetersDigital_OpenMIDIControl.js
└── omc_host_codec_es5.js
```

Then in Cubase:

1. Open **Studio -> MIDI Remote Manager -> Scripts** and click **Reload Scripts**.
2. Automatic detection attaches strictly to explicit OpenMIDIControl Surface port pairs (`OpenMIDIControl Surface`, `OpenMIDIControl-*`, or loopback `OpenMIDIControl Gate 0 (A)`). Generic USB ports are intentionally excluded so unrelated MIDI devices are never claimed.
3. For USB peripheral or renamed Windows MIDI ports, click **+** in MIDI Remote Manager, select `PetersDigital / OpenMIDIControl`, and assign the dedicated bidirectional Surface Input/Output ports manually. Keep the Surface port pair excluded from **All MIDI Inputs**.

## Verification

Run the ES5 syntax check, golden codec vector tests, and full mock MIDI Remote driver tests:

```powershell
node --check scripts/daw/cubase/PetersDigital_OpenMIDIControl.js
node scripts/daw/cubase/omc_host_codec.test.js
node scripts/daw/cubase/tests/driver.test.js
```
