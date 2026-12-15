# Open Host Protocol (`OMC-HP`) v1.0 Specification

`OMC-HP` is a DAW-independent, bidirectional MIDI control surface protocol carried over standard MIDI channel messages and dedicated CC framing (`CC 102–119`). It uses no manufacturer SysEx ID, behaves identically in open-source and commercial builds, and decouples mixer rendering from DAW-specific adapters.

- **Protocol Version:** `1.0` (`major = 1`, `minor = 0`, encoded as `0x10`)
- **Primary Transport Model:** Dedicated Surface endpoint (Network MIDI 2.0 or USB MIDI); single-endpoint shared mode reserves the negotiated OMC-HP addresses.

---

## 1. Channel & Controller Allocation

### 1.1 MIDI Channels (0-indexed on wire; 1-indexed in DAWs)

| Wire Ch | DAW Ch | Traffic Class | Purpose |
| --- | --- | --- | --- |
| `0–7` | `1–8` | Continuous / Voice | Channel strips `0–7`: 14-bit Pitch Bend faders, `CC 10`/`CC 42` high-res pan, Note On/Off strip switches & LED feedback |
| `8` | `9` | Continuous / Voice | Master strip: 14-bit Pitch Bend volume, `CC 10`/`CC 42` pan, Note On/Off switches & feedback |
| `9` | `10` | Reliable / Voice | Global transport & bank/channel navigation (`Note On/Off` + LED feedback) |
| `10–12` | `11–13` | Continuous / Voice | Extended parameter pages: `Ch 11` Quick Controls, `Ch 12` EQ, `Ch 13` Sends (outside `CC 102–119`) |
| `13` | `14` | Transient | Metering (`CC 1–9` levels `0–127`, `CC 10–18` clip flags `0`/`127`) |
| `14` | `15` | Reliable Control | Session negotiation, `GESTURE_BEGIN`/`GESTURE_END`, `ACTION`, `ACK`/`NACK`, `PING`/`PONG`, `GOODBYE` |
| `15` | `16` | Reliable Metadata | `SNAPSHOT_REQUEST`, `SNAPSHOT_BEGIN`, `STRIP_STATE`, `PARAMETER_STATE`, `TRANSPORT_STATE`, `BANK_STATE`, `SNAPSHOT_END`, `DELTA` |

### 1.2 Reserved Framing Controllers (`CC 102–119`)

On a dedicated Surface endpoint, `CC 102–119` on `Ch 15` (`lane 0`) and `Ch 16` (`lane 1`) are reserved for OMC-HP framing:

| CC | Name | Direction | Purpose |
| --- | --- | --- | --- |
| `102–113` | `DATA_0..DATA_11` | Bidirectional | 12 × 6-bit packed symbols (`(symbol6 & 0x3F) \| (phaseBit << 6)`) |
| `114` | `FRAME_BEGIN` | Bidirectional | Start of CC frame; value `0..127` is `frameMarker` (`phaseBit = frameMarker & 1`) |
| `115` | `FRAME_END` | Bidirectional | End of CC frame; value `0..127` must match `FRAME_BEGIN` `frameMarker` |
| `116` | `FRAME_ACK` | Bidirectional | Fast link-layer ACK echoing accepted `frameMarker` (`0..127`) |
| `117` | `FRAME_NACK` | Bidirectional | Fast link-layer NACK echoing rejected/incomplete `frameMarker` (`0..127`) |
| `118–119` | `RESERVED` | Bidirectional | Reserved for future OMC-HP link extensions |

### 1.3 Routing Exclusivity

- **Dual-route mode (recommended):** Generic MIDI runs on its own endpoint (e.g., USB) and OMC-HP Surface runs on a separate endpoint (e.g., Network MIDI 2.0). Identical CC/channel numbers on the Generic endpoint remain unrestricted.
- **Shared single-endpoint mode:** When Generic MIDI and OMC-HP share one physical endpoint and UMP group, `CC 102–119` on channels `15–16` (`14–15`), channels `1–10` (`0–9`) strip/transport addresses, and channel `14` (`13`) metering CCs are reserved; conflicting Generic mappings must be rejected with a clear settings warning.

### 1.4 Raw Strip & Transport Switch/LED Map

Button presses and live LED feedback on `Ch 1–10` use raw 3-byte `Note On`/`Note Off` (`0x90` / `0x80`) messages directly (`velocity > 0` = ON, `velocity == 0` = OFF) rather than 14-CC framed `DELTA` envelopes. This eliminates framing overhead for instant tactile/LED response while `STRIP_STATE` and `TRANSPORT_STATE` snapshots remain authoritative on initial sync and bank switches.

- **Channels 1–9 (wire `0–8`, Strips `0–7` + Master `8`):**
  - `0`: `recordArm`
  - `1`: `solo`
  - `2`: `mute`
  - `3`: `select`
  - `4`: `monitor`
  - `5`: `listen`
  - `6`: `editorOpen`
  - `7`: `instrumentOpen`
  - `8`: `vPotPress` (pan center/reset; clip reset is reliable `ACTION_CODE 1`)
  - `9`: `automationRead`
  - `10`: `automationWrite`
- **Channel 10 (wire `9`, Global Transport & Navigation):**
  - `0`: `play` (LED)
  - `1`: `stop` (LED)
  - `2`: `record` (LED)
  - `3`: `cycle` (LED)
  - `4–13`: rewind, fast-forward, bank/channel/marker/punch/click triggers (`0..3` carry live transport LED feedback).

Holding a button keeps its note on, so transport keys such as rewind and fast-forward run until release.

### 1.5 Extended Parameters (`Ch 11–13`)

- Values travel both ways as 14-bit pairs: MSB on `CC 0–31`, LSB on the same controller `+ 32`. Hosts stream these live while a value moves.
- **On/off parameters** (EQ band and bypass, Send enable and pre/post) are buttons, not absolute values. The app sends a press (`16383`) and then a release (`0`). The host flips its own current state when the MSB rises, ignores the LSB and the release, and reports the result on the same address.

### 1.6 Edge Spacing

Some hosts, Cubase included, keep only the newest value per address within one processing tick. A press and release that arrive together look like a lone release. Senders must leave at least `45 ms` between edges on one address; other addresses are unaffected.

> [!NOTE]
> On MIDI 2.0 Channel Voice (`MT=0x4`) Note On/Off UMPs, velocity is carried in the 16-bit `word1 >>> 16` field (`noteVelocity16`), not in `word0 & 0xFF` (`attributeType`).

---

## 2. Four Traffic Classes & Scheduling Rules

1. **Reliable Control (`Ch 15`, `lane 0`):** Session handshake, `GESTURE_BEGIN`/`GESTURE_END`, discrete `ACTION`, `ACK`/`NACK`, `PING`/`PONG`, `GOODBYE`. Preempts metadata queuing. `GESTURE_BEGIN` and `GESTURE_END` go out immediately, without waiting for the ACK of an earlier control message or for metadata retries; an overtaken message is repeated after them, unless it is a touch or release of the same control. During Cubase playback this lane can lag more than a second behind the continuous values, so the `GESTURE_END` of a fader or of a Quick Control, EQ or Send slider only ends the touch: the app sends the last position as a live value before it (pitch bend or `Ch 11–13` CC pair), and the Cubase adapter does not apply `finalValue14` for them.
2. **Reliable Metadata (`Ch 16`, `lane 1`):** `SNAPSHOT_REQUEST`, `SNAPSHOT_BEGIN`, `STRIP_STATE`, `PARAMETER_STATE`, `TRANSPORT_STATE`, `BANK_STATE`, `SNAPSHOT_END`, `DELTA`. Bounded to `4096` bytes per assembled message; one outstanding reliable message per logical lane initially. Host adapters prioritize a live metadata queue (e.g., user-triggered `BANK_STATE` and live `DELTA`s) ahead of bulk snapshot streaming, and scoped on-demand `SNAPSHOT_REQUEST` (`scopeFlags`) lets the client fetch `mixer | transport` on bank switches and `quickControls`/`eq`/`sends` on demand when switching sub-pages. Over Network MIDI 2.0 (`M2-124-UM`), `NetworkMidi2Session` uses a `512`-slot UDP reorder/replay window, allowing host adapters to keep up to `16` CC frames (`224` CCs) in flight without triggering UDP session resets. The Cubase adapter sends the next frames as the app's `FRAME_ACK`s arrive, because Cubase runs `mOnIdle` only about every 110 ms. One `FRAME_ACK` covers every earlier frame, and idle ticks release the window after 80 ms if confirmations are lost. Only `BANK_STATE` names the selected track; SELECT lamps change just the strip.
3. **Continuous Controls (`Ch 1–9`, `Ch 11–13`):** 14-bit Pitch Bend (`0..16383`) for faders and 14-bit `CC 10` (MSB) + `CC 42` (LSB) pairs for pan. Intermediate values coalesce; final values (`isFinal = true`) flush immediately, also the position of a fader or slider at release. Incomplete or stale MSB/LSB pairs are discarded. After a release the app keeps a fader or slider at the released position until the host reports that position on each path (continuous values, then `DELTA` text), or for at most `1.5 s` and `4 s`; values sent before the release cannot move it back.
4. **Transient Feedback (`Ch 14`):** Single-CC meters (`CC 1–9`) and clip indicators (`CC 10–18`). Best-effort, zero metadata allocation, independent of snapshot completeness.

---

## 3. Link-Layer CC Framing (`CC 102–117`)

Each CC frame encodes **9 bytes** `[b0..b8]` into 12 × 6-bit symbols (`CC 102..113`) between `CC 114` (`frameMarker`) and `CC 115` (`frameMarker`):

1. **Packing (`9 bytes → 12 symbols`):** For `i = 0, 3, 6`:
   - `w = (b[i] << 16) | (b[i + 1] << 8) | b[i + 2]`
   - Symbols: `(w >> 18) & 0x3F`, `(w >> 12) & 0x3F`, `(w >> 6) & 0x3F`, `w & 0x3F`.
   - Wire CC value: `symbol6 | ((frameMarker & 1) << 6)`.
   - Alternating `frameMarker & 1` flips bit 6 on every frame so host controller-value deduplication and stock Windows controller thinning never suppress repeated payload bytes.
2. **9-byte Frame Layout:**
   - `b0` (`frameHeader`):
     - `bits 0..2`: `chunkLen` (`0..7` valid payload bytes in `b1..b7`)
     - `bit 3` (`0x08`): `isFirst` (`1` on first CC frame of message envelope)
     - `bit 4` (`0x10`): `isLast` (`1` on final CC frame of message envelope)
     - `bits 5..7`: `txTag3` (`0..7` rolling 3-bit message tag)
   - `b1..b7`: Payload chunk (`chunkLen` bytes; trailing pad bytes must be `0x00`).
   - `b8`: `CRC-8/ATM` (`poly = 0x07`, `init = frameMarker`) over `[b0..b7]`.
3. **Link-layer Validation:**
   - A receiver accepts a CC frame only if `FRAME_BEGIN` and `FRAME_END` markers match, all 12 symbols arrived with `(ccVal >> 6) == (frameMarker & 1)`, `chunkLen <= 7`, and `b8 == crc8(frameMarker, b[0..7])`.
   - On success, emit `FRAME_ACK` (`CC 116 = frameMarker`). On incomplete or CRC-8 failure, emit `FRAME_NACK` (`CC 117 = frameMarker`).
   - The app sends one frame per lane and waits for its `FRAME_ACK` before the next, for at most `120 ms`, so a lost ACK never stalls the lane. A `FRAME_NACK` drops the unsent rest of that message and retries it once. Only `CC 102–115` on `Ch 15–16` wait; `CC 116–117` and all raw voice messages are sent immediately.
4. **Message Reassembly:**
   - `isFirst == 1` starts/resets the lane buffer and records `txTag3`.
   - Subsequent frames must have `isFirst == 0`, matching `txTag3`, and total assembled size `<= 4096` bytes.
   - `isLast == 1` triggers full envelope validation (including CRC-16) before any state commit.

---

## 4. Binary Message Envelope (`<= 4096` bytes)

All multi-byte integers in the message envelope are **unsigned big-endian** (unless explicitly signed two's complement, e.g. `i16`/`i8`).

| Offset | Size | Field | Description |
| --- | --- | --- | --- |
| `0` | `1` | `versionByte` | `(major << 4) \| minor` (`0x10` for `v1.0`) |
| `1` | `1` | `messageType` | Message family ID (`0x01..0x14`) |
| `2` | `2` | `sessionId` | Active session ID (`1..65535`; `0` allowed for pre-session `HELLO`/`NACK`/`GOODBYE`) |
| `4` | `2` | `sequence` | Per-sender sequence (`0..65535`, wraps modulo `65536`) |
| `6` | `1` | `fragmentIndex` | `0`-based fragment index (`0` for unfragmented messages) |
| `7` | `1` | `fragmentCount` | Total fragments (`1` for unfragmented messages; must be `>= 1` and `fragmentIndex < fragmentCount`) |
| `8` | `2` | `bodyLength` | Byte length of `body` (`0..4084`, `12 + bodyLength <= 4096`) |
| `10` | `bodyLength` | `body` | Message-family payload |
| `10 + bodyLength` | `2` | `crc16` | **CRC-16/CCITT-FALSE** (`poly = 0x1021`, `init = 0xFFFF`) over bytes `0 .. 10 + bodyLength - 1` (standard check: `"123456789"` → `0x29B1`) |

### 4.1 String Encoding (`str8`)

- `uint8 byteLength` (`0..255`) followed by `byteLength` strict UTF-8 bytes.
- Decoders **must reject** invalid UTF-8 sequences (do not silently substitute replacement characters during frame validation).

---

## 5. Message Families (`0x01..0x14`)

| ID | Family | Lane | Body Layout |
| --- | --- | --- | --- |
| `0x01` | `HELLO` | Control | `clientMajor(u8)`, `clientMinor(u8)`, `requestedCaps(u32)`, `clientName(str8)` |
| `0x02` | `WELCOME` | Control | `hostMajor(u8)`, `hostMinor(u8)`, `assignedSessionId(u16)`, `capabilities(u32)`, `adapterName(str8)`, `hostVersion(str8)` (the version of the adapter script, not of the DAW) |
| `0x03` | `CAPABILITIES` | Control | `capabilities(u32)`, `stripCount(u8)`, `quickControlCount(u8)`, `eqBandCount(u8)`, `sendCount(u8)` |
| `0x04` | `SNAPSHOT_REQUEST` | Metadata | `scopeFlags(u8)`, `reason(u8)` |
| `0x05` | `SNAPSHOT_BEGIN` | Metadata | `revision(u32)`, `stripCount(u8)`, `scopeFlags(u8)` |
| `0x06` | `STRIP_STATE` | Metadata | `revision(u32)`, `slot(u8)`, `present(u8)`; if `present == 1`: `channelType(u8)`, `mixerIndex(i16)`, `availabilityMask(u16)`, `flags(u16)`, `colorRgba(4×u8)`, `trackId(str8)`, `title(str8)`, `volume14(u16)`, `volumeDisplay(str8)`, `pan14(u16)`, `panDisplay(str8)` |
| `0x07` | `PARAMETER_STATE` | Metadata | `revision(u32)`, `domain(u8)`, `slot(u8)`, `paramIndex(u8)`, `availability(u8)`, `value14(u16)`, `label(str8)`, `display(str8)`, `units(str8)` |
| `0x08` | `TRANSPORT_STATE` | Metadata | `revision(u32)`, `flags(u8)`, `bpmX100(u32)`, `timeString(str8)`, `timeFormat(str8)` |
| `0x09` | `BANK_STATE` | Metadata | `revision(u32)`, `bankOffset(u16)`, `totalVisibleTracks(u16)`, `followLocked(u8)`, `selectedSlot(i8)`, `selectedTrackId(str8)` |
| `0x0A` | `SNAPSHOT_END` | Metadata | `revision(u32)`, `itemCount(u16)` |
| `0x0B` | `DELTA` | Metadata | `revision(u32)`, `kind(u8)`, `slot(u8)`, `fieldOrParam(u8)`, `availability(u8)`, `value14(u16)`, `text(str8)`, `units(str8)` |
| `0x0C` | `GESTURE_BEGIN` | Control | `targetDomain(u8)`, `slot(u8)`, `paramIndex(u8)`, `targetId(str8)` |
| `0x0D` | `GESTURE_VALUE` | Control/Meta | `targetDomain(u8)`, `slot(u8)`, `paramIndex(u8)`, `value14(u16)`, `revision(u16)` |
| `0x0E` | `GESTURE_END` | Control | `targetDomain(u8)`, `slot(u8)`, `paramIndex(u8)`, `finalValue14(u16)`, `cancelled(u8)` |
| `0x0F` | `ACTION` | Control | `actionCode(u8)`, `slot(u8)`, `paramIndex(u8)`, `arg(i16)`, `targetId(str8)` |
| `0x10` | `ACK` | Control | `ackedSequence(u16)`, `ackedType(u8)`, `status(u8)` |
| `0x11` | `NACK` | Control | `nackedSequence(u16)`, `nackedType(u8)`, `errorCode(u8)`, `detail(str8)` |
| `0x12` | `PING` | Control | `nonce(u32)` |
| `0x13` | `PONG` | Control | `nonce(u32)`, `uptimeMs(u32)` |
| `0x14` | `GOODBYE` | Control | `reason(u8)` |

### 5.1 Version Negotiation & Error Codes

- Major versions must match (`clientMajor == 1`). If an adapter receives an incompatible `major` version in `HELLO`, it responds with `NACK(errorCode = unsupportedMajor, detail = "expected major 1")` and refuses session establishment.
- Minor versions are backwards-compatible; both sides advertise optional functionality via the `capabilities` 32-bit bitmask (`meter`, `clip`, `monitor`, `listen`, `quickControls`, `eq`, `sends`, `editorOpen`, `instrumentOpen`, `trackColors`, `timeDisplay`, `followLock`, `automationWriteGuard`).

### 5.2 Session, Deduplication & Retry Rules

- **Session scoping:** Every non-`HELLO` message in an established session must carry the active `sessionId`. Messages from a superseded `sessionId` (including stale `ACK`/`NACK`) are discarded.
- **Sequence wrap-around:** Sequences use unsigned 16-bit arithmetic (`0..65535`). Modular distance `(a - b) & 0xFFFF` distinguishes fresh advances (`1..32767`) from stale/replayed sequences.
- **Action deduplication:** Discrete `ACTION` / `GESTURE_BEGIN` / `GESTURE_END` operations are deduplicated per `(sessionId, sequence)`. A replayed `(sessionId, sequence)` returns `ACK(status = duplicate)` without re-executing side effects.
- **Bounded retries:** Each reliable lane keeps at most one unacknowledged message outstanding, tracks monotonic timestamps (`Stopwatch`), retries on `FRAME_NACK` or timeout with bounded backoff, and declares retry exhaustion after the configured attempt cap.
- **`SNAPSHOT_REQUEST` reasons:** `0` initial, `1` route reconnect, `2` adapter reload, `3` bank change, `4` revision gap, `5` foreground recovery, `6` domain load, `7` manual resync. Strip edits pause during a bank change, because their targets are moving. A domain load leaves the mixer usable.
- **Live text:** `DELTA` and `PARAMETER_STATE` carry display text during a move, at most every `60 ms` per control. The raw voice value is authoritative: receivers apply only the text while a control is held or was moved within the last `350 ms`.
- **Snapshot atomicity:** A receiver stages `STRIP_STATE`, `PARAMETER_STATE`, `BANK_STATE`, and `TRANSPORT_STATE` between `SNAPSHOT_BEGIN(revision)` and `SNAPSHOT_END(revision, itemCount)`, buffers matching-revision `DELTA`s, and commits only when `itemCount` matches and `SNAPSHOT_END` validates. `SNAPSHOT_BEGIN` and `SNAPSHOT_END` preserve `scopeFlags` so scoped snapshots merge only their requested domains without clearing unrelated domains (for example, `+8 BANK` with `mixer | transport` preserves cached QC/EQ/Sends until refreshed).
