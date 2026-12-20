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
2. Automatic detection attaches strictly to explicit OpenMIDIControl Surface port pairs (names containing `OpenMIDIControl Surface` or `OpenMIDIControl-`). Generic USB ports and the old `OpenMIDIControl Gate 0` test loopbacks are intentionally excluded so unrelated MIDI devices are never claimed.
3. For USB peripheral or renamed Windows MIDI ports, click **+** in MIDI Remote Manager, select `PetersDigital / OpenMIDIControl`, and assign the dedicated bidirectional Surface Input/Output ports manually. Keep the Surface port pair excluded from **All MIDI Inputs**.

## First Run

1. Install the script as above.
2. In **MIDI Remote Manager**, check that `OpenMIDIControl` uses the Surface port for both input and output.
3. If that port pair was used for Mackie Control, remove the Mackie Control device in **Studio Setup**. Only one of them can own the ports.
4. In the app, open **MIDI Ports Configuration**. Set **Surface Protocol** to **Open Host Protocol** and choose the **Surface Route**.
5. For Network MIDI 2.0, connect to the computer once. The app remembers it.
6. In Cubase 16, set **MIDI Technology** to **Windows MIDI Services (preview)** in **Studio Setup**. In that mode Cubase reconnects by itself when the app restarts. Cubase 15 offers only WinRT MIDI, which needs **Reload Scripts** after an app restart (see below).

Afterwards Cubase and the app can start in any order. The **DAW Connection** card shows which part is missing:

| Card shows | Check |
| --- | --- |
| Surface: Not connected | USB cable or Network MIDI 2.0 connection |
| DAW script: No answer | Cubase is running, and the script is enabled and uses the Surface port |
| DAW script: No answer after restarting the app, Cubase 15 | Click **Reload Scripts** in **MIDI Remote Manager -> Scripts** |
| DAW script: needs an update | Install the script that matches the app version, then press **Resync mixer** |
| Wrong or old mixer content | Press **Resync mixer** |

The script writes load, activation, app sessions and bank-follow steps to the **Script Console** (**Studio -> MIDI Remote Manager -> Scripts**).

**Network MIDI 2.0 and a running Cubase:** each time the app's Network MIDI session ends, Windows removes the Surface endpoint and adds it back on the next connection. Cubase 15 and 16 have crashed while handling that change, and after it **Reload Scripts** can drop the surface. Avoid **Disconnect** in the app while Cubase is open, and keep **Stay connected in the background** on. If the surface is gone after a reconnect, restart Cubase: it finds the surface again by name.

**Cubase 15 after an app restart:** in WinRT MIDI mode, Cubase 15 does not reopen the Surface port after it goes away and comes back while Cubase is running, so the app stays at **DAW script: No answer**. Click **Reload Scripts** once. A Cubase restart with the app running needs nothing, and a Surface port that first appears while Cubase 15 runs is opened normally. Cubase 16 in Windows MIDI Services mode has no such gap.

## Architecture & Design Notes

- **One Value per Tick:** Cubase keeps only the newest value per MIDI address within one processing tick. Senders wait for `FRAME_ACK` between frames and leave 45 ms between button edges. Bank actions triggered by the script are held for the same time.
- **Live Values:** `Ch 11–13` values stream as raw 14-bit CCs while they move. Display text follows at most every 60 ms per control, starting with the page open in the app. Extended on/off parameters flip the host's real state on the press.
- **Bank Follows Selection:** Cubase brings a newly selected track into the bank by itself, but not the track selected when it starts. The script steps the bank to that track on start and after each selection. A bank button stops it, and hidden tracks are not followed. A protocol `FOLLOW` lock stops it too; it lasts until the next app session, and the app does not offer it because Cubase follows anyway. The script never makes a direct access to `mTrackSelection.mMixerChannel`: with one, Cubase 16 drops the surface on **Reload Scripts**. Strip 1's direct access looks up the selected track's mixer position instead. Each bank step waits one hold time after the last release, because Cubase misses a press in the same tick.
- **Instrument Button:** Only Instrument tracks offer it. Sampler and Drum tracks edit their instrument in the lower zone, where Cubase's instrument button does nothing, so the script drops it there and on every other track type. Track types come from `getObjectTypeName` (`Synth`, `SamplerChannel`, `DrumChannel`, `AudioChannel`, `MidiChannel`, `FxChannel`, `OutputChannel` in Cubase 16). A Drum track is reported as a Sampler track. A name the script does not know keeps the button and is logged once to the Script Console.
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
