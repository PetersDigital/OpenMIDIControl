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

## Architecture & Design Notes

- **One Value per Tick:** Cubase keeps only the newest value per MIDI address within one processing tick. Senders wait for `FRAME_ACK` between frames and leave 45 ms between button edges. Bank actions triggered by the script are held for the same time.
- **Live Values:** `Ch 11–13` values stream as raw 14-bit CCs while they move. Display text follows at most every 60 ms per control, starting with the page open in the app. Extended on/off parameters flip the host's real state on the press.
- **Arrow Keys:** Run the Cubase key commands `Navigate` → `Up`/`Down`/`Left`/`Right`.
- **Native Toggle & Raw Note LED Bindings:** Strip and transport switches bind MIDI inputs directly via `mMidiBinding.setInputPort(input).bindToNote(...)` paired with `makeValueBinding(...).setTypeToggle()` (omitting `.setTypeToggle()` on `mSelected`). Button LED feedback is emitted immediately as raw 3-byte `Note On` (`0x90`) messages in `mOnProcessValueChange`, avoiding 14-CC metadata framing overhead.
- **Dual Metadata Queues & Pacing:** `txLiveMetaQueue` (user-triggered `BANK_STATE` and live `DELTA`s) preempts bulk `txMetadataQueue` snapshot streaming. `MAX_FRAMES_IN_FLIGHT = 16` (`224` CCs) pairs with the app's `512`-slot `NetworkMidi2Session` reorder window.
- **Output Timing:** Cubase runs `mOnIdle` only about every 110 ms, so `serviceOutput` also runs from host callbacks and incoming app messages. Each stream keeps its own cap (timecode 50 ms, display text 60 ms, meters 33 ms). A strip change starts a snapshot once the strips have stood still for 60 ms; a title Cubase merely repeats does not. Idle also polls for values that moved without a callback.
- **14-bit Controls & Metering:** Pan (`CC 10`/`CC 42`) and extended pages (`Ch 11` QC, `Ch 12` EQ, `Ch 13` Sends) wire both MSB and LSB. `mVUMeter` includes a 30 Hz poll fallback.
- **Windows MIDI Services Translation:** Cubase's `midiremote_api_v1` is MIDI 1.0-shaped; Windows MIDI Services (`midisrv.exe`) transparently translates MIDI 1.0 ↔ UMP / Network MIDI 2.0 (`M2-124-UM`).
- **Reload Scripts & Port Isolation:** `OpenMIDIControl` matches only explicit `OpenMIDIControl Surface` / `OpenMIDIControl-` ports. Third-party SysEx-only scripts (such as stock Arturia MiniLab 3 without port-name filters) can claim Android's `MIDI function` port during Cubase's Reload Scripts sweep unless filtered by port name.

## Verification

Run the ES5 syntax check, golden codec vector tests, and full mock MIDI Remote driver tests:

```powershell
node --check scripts/daw/cubase/PetersDigital_OpenMIDIControl.js
node scripts/daw/cubase/omc_host_codec.test.js
node scripts/daw/cubase/tests/driver.test.js
```
