# Architecture

This document defines the current architecture for OpenMIDIControl.

## 1. Purpose

OpenMIDIControl is a touch-first MIDI control surface with strict goals:

- low-latency expressive control
- reliable bidirectional feedback
- deterministic behavior under rapid input
- clear layering so future integrations are optional and isolated

## 2. Core Constraints

- Multi-touch must support simultaneous controls without pointer conflicts.
- MIDI output must remain responsive under high event rates.
- Incoming MIDI must update UI when local touch is inactive.
- Feedback loops must be prevented with value-based deduplication.
- Battery and thermal load must remain stable during long sessions.

## 2.1 Platform & Runtime

- Android 13+ (API 33+) enforced for native MIDI 2.0 Universal MIDI Packets (UMP) compatibility (expanding to iOS/iPadOS/Windows touch displays).
- Flutter UI (Dart) relying on `LayoutBuilder` for responsive adaptation.
- "Absolute/Relative" hybrid touch faders to capture interactions without jarring volume changes.
- Internal state management strictly emitting "Intent" events to remain transport-agnostic.
- **Transport Role Pivot:** shifts the app from a simple "MIDI Host" (controlling hardware) to a **"USB MIDI Peripheral"** (acting as a standard MIDI device for PCs). This pivot utilizes a native `MidiDeviceService` implementation to ensure driverless Windows 11 compatibility.
- Phone UI is portrait-first for expressive fader controls; tablet landscape remains the preferred mode for grid-style pads and extended control surfaces.
- **Snapshots & Layouts:** Dedicated data models (`PresetSnapshot`, `LayoutModels`) save and reload full visual and functional constraints seamlessly.

## 3. System Model

Initial target is wired MIDI with three logical layers:

1. Touch/UI layer
2. MIDI service layer
3. Transport/port adapter layer (Host vs. Peripheral roles)

Each layer can reject duplicate or unsafe events independently. In v0.2.0+, the Transport layer is optimized for **USB Class Compliance**, ensuring that the phone appears as a high-precision controller to the desktop OS.

## 3.1 Evolution (The Master Plan)

The trajectory prioritizes architectural purity and deterministic routing before further UI expansion:

- **Canonical Data Model:** Established a unified **32-bit UMP-ready** payload as the internal source of truth. Formalized the separation between `MidiEvent` (transport) and `ControlState` (UI-facing logic), enforced through strict Map immutability and centralized stream parsing.
- **API 33+ Baseline:** Enforced `minSdk = 33`, `targetSdk = 36`, and `compileSdk = 36` to explicitly require native Android UMP.
- **Native UMP Backend Migration:** Implementing the core UMP transport layer. The native code inherits from `MidiDeviceService` (API 33+) with UMP transport enforced via the `TRANSPORT_UNIVERSAL_MIDI_PACKETS` flag. It uses legacy `MidiDevice` and `MidiPort` classes for client connections to satisfy Android SDK visibility constraints, with manual 32-bit packet reconstruction from `byte[]` buffers.
- **MidiRouter Graph:** Implementing a software Directed Acyclic Graph (DAG) for N-to-N message distribution and logic-based remapping (`SplitNode`, `RemapNode`, `FilterNode`, `SinkNode`).
- **Performance & Thermal Hardening:** Eliminating object allocation churn in the MIDI hot-path through primitive packing, buffer reuse (~2MB/sec allocation reduction), and coalesced state updates.
- **Native Loop Prevention:** Implemented explicit `UsbMode` tracking in the native layer to disable `VirtualMidiService` dispatch when in Peripheral mode, eliminating internal feedback loops.
- **Service Decoupling:** Refactored native logic into a persistent `MidiSystemManager` singleton to decouple MIDI lifecycle from `MainActivity`. This ensures that `PeripheralMidiService` remains active during background transitions and focus changes, with stored callback tracking for safe unregistration during hotplugs.
- **Unique Status Identity:** Refactored the connection status system to use distinct labels (READY, DETECTED, ACTIVE) and unique color tokens for all 7 MIDI states, improving user feedback clarity via the `DynamicConnectionIsland`.
- **SidePanel Docking:** Implemented a side-agnostic flyout architecture for settings and diagnostics in landscape mode, allowing users to dock panels to the left or right of the performance surface.
- **O(1) Rendering Engine:** Refactored the UI to use index-based leaf subscriptions and decoupled Render Pulls, ensuring that high-frequency MIDI events only rebuild specific widgets rather than the entire grid.
- **Snapshot Manager & Persistence**: Integrated a unified persistence architecture where `PresetSnapshot` encapsulates both volatile control values (`ControlState`) and structural layout mappings (`List<LayoutPage>`). This ensures atomic session restoration.
  - **OMC Ecosystem Unification**: Standardized all preset and layout management under the `.omc` format for both internal snapshots and external exports.
- **Layout Schema Versioning & Storage Engine (v0.4.3–v0.4.4)**:
  - **LayoutDocument Envelope**: Versioned root container (`schemaVersion: 2`, `manifest`, `pages`, `activePageIndex`) strictly applied at I/O boundaries to keep the hot-path state manager (`LayoutStateNotifier`) fast and unencumbered.
  - **LayoutSchemaMigrator Pipeline**: Extensible migration pipeline that automatically inspects input JSON, detects legacy unversioned layouts (raw `{ "pages": [...] }`) or `PresetSnapshot` objects (`v0 → v1`) and `v1 → v2` control layouts, synthesizes default manifest metadata and polymorphic `ActionPayload` models (`CcPayload`, `NotePayload`, `PitchBendPayload`, `RelativeCcPayload`, `McuActionPayload`), skips legacy `transportButton` items cleanly, and rejects unsupported/corrupted schemas with `UnsupportedSchemaVersionException`.
  - **LayoutStorageManager Repository**: Local file persistence service managing `.omc` layout files under `<app_documents>/layouts/{id}.omc`, with active document ID tracking persisted via `SharedPreferences` and browsable via `LayoutLibraryModal`.
  - **LayoutDocumentNotifier & State Isolation**: Separate Riverpod notifier managing document envelope metadata, debounced writes (1000ms debounce), and immediate lifecycle flushes on app backgrounding (`appLifecycleStateProvider`), synchronizing with `LayoutStateNotifier` without coupling runtime control interactions to storage I/O.
- **Modular Engine Core & Visual Sovereignty (v0.4.4)**:
  - **Global Header Transport Mappings**: The 9 fixed `HeaderTransportRole` cells in `MidiTransportGrid` are stored globally in `SharedPreferences` (`headerTransportMappingsProvider`) rather than per-`.omc` layout, routing momentary sends through `MidiGate.transport()` with incoming host LED feedback.
  - **Factory Page Templates**: Immutable `PageTemplate` definitions (`page_templates.dart`) materialize controls or stamp entire pages through `LayoutStateNotifier` using existing grid boundary and collision checks.
  - **WidgetStyle Forwarding**: Optional immutable `WidgetStyle` overrides on `LayoutControl` (omitted from JSON when default) are resolved once via `ControlWidgetFactory` and forwarded to controls without adding extra Riverpod subscriptions.
- **Expressive Pads & Scalable Grid Viewport (v0.4.5)**:
  - **Global UI Scale & Coordinate-Preserving Pan**: `globalUiScaleProvider` persists user grid scale (`0.75–1.35`) in `SharedPreferences`; `PerformanceGridViewport` scales the grid via `FittedBox` inside a `ClipRect` so inner local hit coordinates stay invariant across `HybridTouchFader`, `HybridXYPad`, and Edit Mode dragging, with an explicit **Pan grid** overlay toggle when `> 1.0`.
  - **`AftertouchPad` Monotonic Expression**: Emits `Note On` on touch-down (`MidiGate`) and streams vertical `PointerMove` CC expression (`CC 74` default) throttled with a monotonic `Stopwatch` inside an isolated `RepaintBoundary` / `ValueNotifier`, guaranteeing single `Note Off` release on cancel, page switch, reassignment, backgrounding, or disposal.
  - **`LatchPad` Lifecycle-Safe Timed Gates**: Drives timed Note/CC pulses (`500–16000ms`) with a `CustomPainter` + `ValueNotifier` countdown ring guarded by `PerformanceTickerMixin` and `appLifecycleStateProvider` so page switches, backgrounding, and disposal always cancel timers and release active notes cleanly.
- **Basic MCU Protocol & High-Res UMP (v0.5.0)**:
  - **64-Bit `MT=0x4` & 14-Bit Transport**: Native ingress/egress preserves two-word `MT=0x4` MIDI 2.0 Channel Voice packets across split callbacks and versioned Flutter bridge batches, with deterministic down-conversion for MIDI 1.0 routes and channel-normalized Pitch Bend (`0xE0`) echo suppression.
  - **Mackie Control Core (`McuCodec` / `McuProtocolNode`)**: Separates protocol encoding/decoding from UI widgets with port/generation-scoped egress (`sendMcuBatch`), `MT=0x2`/`MT=0x4` host feedback consumption, persistent Generic/MCU mode selection (`midiProtocolModeProvider`), 3×3 header transport role binding, and the 49-control `MCU 8-Track Mixer` template.
  - **Batched Wired USB Controller Writes & Adaptive Readouts**: Coalesces up to 8 complete CC messages per Android write in `MainActivity.kt` (flushing before edges and final values), formats context-aware `<=5`-char tabular readouts via `ControlValueFormatter`, and preserves live MIDI sessions across Android Back/Recents transitions via `PopScope` → `moveTaskToBack(true)` + `HybridTouchFader` resume re-sync.
- **PerformanceTickerMixin Stability**: Centralized lifecycle management for interactive widgets with managed disposal, background recovery, and **safeStartTicker** guards to prevent "already active" or "disposed" assertion crashes during rapid UI updates.
- **Single Source of Truth (SSoT)**: Migrated all UI components to read MIDI identifiers and behaviors directly from the central `LayoutState` notifier, eliminating redundant state synchronization and configuration drift.
- **Network MIDI 2.0 and dual-route routing (v0.6.0).** The router binds Generic MIDI and MCU Surface independently of the layout, dispatches feedback by endpoint, generation, group and direction, and assigns each header gesture to one route generation. A dedicated Dart worker owns UDP timing and recovery and transfers complete UMPs across the isolate boundary. Android provides native DNS-SD and the foreground Wi-Fi lock at target SDK 36. The connection controller remembers the selected host and can suspend a live client socket during a brief app switch, then probe it on return. See the [v0.6.0 transport plan](docs/V0.7.x-V0.8.x_IMPLEMENTATION.md#v060--network-midi-20--dual-route-transports).
- **Android screen lock.** An established Network MIDI session starts a connected-device foreground service while the activity is visible. The Android bridge holds a partial CPU wake lock while the display is locked and releases it on resume, session loss or teardown. The existing UDP worker keeps answering the peer, and discovery and the low-latency Wi-Fi lock continue to follow their lifecycle policy. Android power-management modes can still suspend network access. [Android Doze and App Standby](https://developer.android.com/training/monitoring-device-state/doze-standby)
- **Leaving the app.** With a live session, switching to another app keeps the foreground service and the UDP socket for the user's limit (default 15 minutes; Off, 5, 15, 30 or 60). The worker keeps reading and answering, so Windows keeps its endpoint and the DAW its device. The low-latency Wi-Fi lock is released while away, and the partial CPU wake lock is held only while the screen is off. When the limit runs out, or with Off, the session is paused and released as before. A host mixer that loses its connection keeps its last state on screen, dimmed and inactive, until the next session loads a fresh one.
- **BLE and Open Host API.** Optional BLE MIDI remains deferred. The DAW-agnostic Open Host Protocol (`OMC-HP`) and reference DAW adapters follow in v0.7.0.
- **NDK Fast Path (Conditional, Later)**: High-performance C++ migration will only occur if benchmarks identify Kotlin/JVM as the absolute latency bottleneck after the layout/editor roadmap lands.

Connection lifecycle (text diagram):

```text
INIT -> READY_PROBE -> ACTIVE_STREAM -> RECOVERY (on disconnect) -> INIT
```

## 3.2 Native Android Layer / JNI Bridge

The Native Kotlin layer guarantees UMP traffic by opening ports with the `MidiManager.TRANSPORT_UNIVERSAL_MIDI_PACKETS` flag. Although it interacts with legacy `MidiDevice` and `MidiPort` classes (due to SDK limitations), it enforces a **Manual 32-bit Reconstruction** strategy:

1. **OS Delivery:** The Android OS delivers UMP packets as 4-byte blocks within a standard `ByteArray`.
2. **Reconstruction:** Inside `onSend()`, the Kotlin layer iterates through the buffer in 4-byte chunks, reconstructing 32-bit integers via bitwise shifts (Big-Endian).
3. **Validation:** Strict defensive bounds checking ensuring `count % 4 == 0` and payload alignment.
4. **Dispatch:** Reconstructed 32-bit integers are passed directly across the `EventChannel`, mapping to the Dart `MidiEvent` model.

### 3.2.1 MidiParser Extraction (v0.2.2+)

To enable comprehensive unit testing without requiring Android Service lifecycle mocks, the UMP reconstruction logic was extracted from `MainActivity.kt` into a dedicated, testable static object `MidiParser.kt`.

**Architecture:**

```text
MidiReceiver.onSend() 
  → MidiParser.processMidiPayload()
    → UMP heuristic detection (MT=0x1 or MT=0x2)
    → 32-bit bitwise reconstruction (Big-Endian)
    → Real-time spam filtering (0xF8, 0xFE)
    → Echo suppression (virtual DAW loopback prevention)
    → Channel<Pair<Long, Long>> queue
  → EventChannel dispatch to Dart layer
```

**Benefits:**

- **Testability:** `MidiParser` is a pure Kotlin object with no Android dependencies, enabling fast unit tests via JUnit + Coroutines Test
- **Isolation:** MIDI parsing logic is decoupled from `MidiDeviceService` lifecycle complexity
- **Coverage:** All UMP reconstruction paths, edge cases, and boundary conditions are automatically validated (see `MidiParserTest.kt`)
- **Maintainability:** Single responsibility principle - parsing logic is isolated from JNI bridge code

**Key Functions:**

```kotlin
object MidiParser {
    fun processMidiPayload(
        msg: ByteArray,
        offset: Int,
        count: Int,
        timestamp: Long,
        isVirtual: Boolean,
        incomingEventsChannel: Channel<Pair<Long, Long>>,
        suppressionWindowNs: Long,
        lastSentTime: Map<Int, Long>,
        isDebug: Boolean = false
    )
}
```

The function handles both UMP (32-bit) and legacy (8-bit) MIDI streams, with automatic heuristic detection and graceful fallback.

## 4. Event Semantics

- Internal values are normalized to `0.0..1.0`.
- Outgoing CC values are encoded to `0..127` natively, with 32-bit UMP values used where high-resolution is supported.
- Local touch owns control state while active.
- External MIDI owns control state when touch is inactive.
- On touch release, control returns to external-follow mode immediately.

## 4.1 MIDI 2.0 & UMP Core Architecture

To future-proof the system, OpenMIDIControl adopts a **UMP Core Architecture**:

- **Source of Truth:** Internally, all MIDI data is treated as a **Universal MIDI Packet (UMP)** using 32-bit integer blocks rather than traditional 8-bit byte streams.
- **Native Android Layer:** Enforces UMP mode at the query/open level using the `TRANSPORT_UNIVERSAL_MIDI_PACKETS` transport flag. Virtual routing extends `MidiDeviceService`, while client connections utilize legacy port classes with manual packet reconstruction to maintain SDK compliance.
- **MidiRouter Graph:** The routing engine only handles UMP payloads, ensuring it can process high-resolution (32-bit) data natively without architectural changes.
- **Output Negotiation:** The app uses MIDI-CI (Capability Inquiry) to negotiate with the DAW. If MIDI 2.0 is supported, UMP is sent directly; otherwise, the packet is down-translated to legacy MIDI 1.0 bytes.

## 4.2 MidiRouter Graph

The MidiRouter is a centralized **Directed Acyclic Graph (DAG)** for deterministic N-to-N message routing and transformation:

**Core Components:**

- **Nodes:** `TransformerNode` implementations that process batches of `MidiEvent` payloads. Each node applies a specific transformation (`FilterNode`, `RemapNode`, `SplitNode`, `UiStateSinkNode`, `NativeTransportSinkNode`).
- **Edges:** Directed connections between nodes, validated to prevent cycles (enforced at add-time in `addEdge` via `_canReach()`/`_dfsReach()`).
- **Queue-Based Traversal:** Uses a pre-allocated work queue to avoid deep recursion and maintain consistent processing order.
- **Object Pooling:** Work items are recycled from a pool to reduce garbage collection pressure during high-frequency routing cycles.

**Processing Model:**

```text
process(sourceNodeId, eventBatch)
  → Queue.add(WorkItem(sourceNodeId, eventBatch))
  → while Queue.isNotEmpty:
      → node.process(batch) → processedBatch
      → for each child in edges[node]:
           Queue.add(WorkItem(child, processedBatch))
```

**Key Features:**

- **Cycle Detection:** `_canReach()` / `_dfsReach()` uses depth-first search to check reachability at add-time, preventing infinite routing loops.
- **Batch Processing:** All nodes operate on `List<MidiEvent>` to amortize routing overhead across multiple events.
- **Error Isolation:** Exceptions during processing clear the queue to prevent stale work items from lingering.
- **Deterministic Order:** Queue-based dispatch ensures reproducible routing order regardless of node count.

**TransformerNode Interface:**

```dart
abstract class TransformerNode {
  List<MidiEvent> process(List<MidiEvent> events);
}
```

Implementers can:

- **Filter:** Remove events matching criteria (e.g., velocity < 64).
- **Remap:** Transform CC values, channels, or message types.
- **Split:** Send different events to different child nodes via multiple routing paths.
- **Drop:** Return empty list to suppress downstream processing.

**Example Use Cases (Future):**

- Channel mapper: Remaps all CC messages to a target MIDI channel.
- Velocity transformer: Applies dynamics curves or scaling.
- Protocol adapter: Converts MIDI 1.0 to MIDI 2.0 format (or vice versa).
- Device router: Routes specific CCs to hardware USB ports vs. virtual DAW ports.

## 5. Feedback Loop Prevention

Use value-first suppression, not timing-only suppression.

Required strategy:

1. Cache the last transmitted value per logical control.
2. Cache the last received value per logical control.
3. If incoming value equals recently sent value in a short window, suppress UI mutation.
4. If outgoing value equals recently applied external value in a short window, suppress retransmit.

Recommended defaults:

- Dedup suppression window: 50–100 ms
- Per-control outbound rate cap: 120 Hz max; typical 60 Hz; always send final value on release

## 6. MIDI Protocol Baseline

### 6.1 Required support

- Channel CC (7-bit)
- Basic SysEx framing for project-specific metadata only

### 6.2 SysEx policy

- Keep message schema explicit and versioned.
- Prefer human-readable payload encoding for diagnostics.
- Treat unknown command bytes as non-fatal.

### 6.4 MIDI Device Persistence

In v0.1.5, the app maintains a "Last Known Good" metadata fingerprint. This allows the system to remain robust against Android's dynamic hardware indexing.

- **Reconnection Loop:** `ConnectionLost` -> `DeviceAdded` -> `Metadata Match` -> `Auto-Handshake`.

### 6.5 Global Behavior Engine

The fader behavior logic (Jump/Hybrid/Catch-up) is centralized. It intercepts both local touch deltas and external MIDI CC updates, ensuring that the console logic is consistent regardless of the data source.

### 6.6 Surface discovery and endpoint configuration (v0.5.1)

- Android assembles SysEx7 per port and UMP group. Complete SysEx7 frames and four-word Stream packets use a bounded, generation-tagged control channel alongside the Channel Voice path.
- The selected surface mode and opened transport are independent. Auto detects MCU startup traffic on the selected bidirectional port. (HUI support was dropped post-`v0.5.1`; OpenMIDIControl is MCU-only moving forward.)
- MIDI-CI Discovery is gated by build identity and runs on the selected bidirectional route. UMP Stream discovery reports peer protocol and function blocks. Android owns local framing. A compatible virtual peer can be asked to disable JR timestamps.
- Reconnect clears cached MCU feedback. Host traffic confirms readiness, and individual mixer values remain unknown until fresh feedback arrives. See the [qualification findings](docs/V0.5.1_QUALIFICATION_FINDINGS.md).

### 6.7 MCU displays, metering and bank feedback (v0.5.2)

- `McuSurfaceController` decodes Mackie LCD SysEx (`0x12`, 112 cells), Channel Pressure metering (`0xD0`), V-Pot LED rings (`CC 0x30..0x37`), and 10-digit timecode + 2-char assignment (`CC 0x40..0x4B`).
- `McuMixerSurface` renders 4-track + Master (compact) / 8-track + Master (wide) strips with `ValueNotifier`-isolated meters/faders, cached `McuMeterBar` shaders, leaf `RepaintBoundary` layers, `±4`/`±8` clamped-bank navigation with frozen settle display, and a mutually exclusive `idle`/`manualBankPending`/`autoFollowCooldown` state machine with `FOLLOW`/`LOCKED` and `hasHeldMcuFader` touch veto. See the [v0.5.2 qualification findings](docs/V0.5.2_QUALIFICATION_FINDINGS.md).

## 7. Connection Lifecycle

1. Initialize ports and start listeners.
2. Send optional handshake/ready probe.
3. Enter active stream mode after readiness is confirmed or timeout policy passes.
4. On disconnect, transition to recovery state and retry with backoff.

State machine must be explicit and testable.

## 8. Performance Guardrails

- **Kotlin Coroutine Polling:** High-frequency MIDI events are buffered in a Kotlin `Channel` and batched every 8ms (approx. 120Hz) before dispatching to Flutter.
- **Dual-Path Routing:** Outbound MIDI CC data in Peripheral mode is written directly to physical hardware transport (`MidiInputPort`) via native Kotlin, bypassing the Flutter event loop for minimal latency.
- **Port Collision Hiding:** Physical port 0 is hidden from the Flutter device query to prevent Binder "port already open" crashes, granting exclusive routing access to the native layer.
- **Coalesce rapid touch events:** last-value-wins semantics.
- **Cap outbound send frequency:** per control to avoid thermal spikes.
- **Always send final control value:** on touch release.
- **Keep parsing and dedup operations:** O(1) using `ConcurrentHashMap` caches for thread safety.
- **Strict Coroutine Suspension:** The background MIDI dispatcher strictly suspends on the `incomingEventsChannel` to ensure the thread yields CPU time back to the OS when no data is moving, achieving ~0% idle overhead.
- **Real-Time Message Filtering:** Timing Clock (`0xF8`) and Active Sensing (`0xFE`) messages are discarded at the native entry point (MidiReceiver) to protect the Flutter bridge from high-frequency saturation.
- **Reactive UI Throttling:** UI components (like faders) use Riverpod's `.select()` modifier to filter global state updates, ensuring that only the relevant control rebuilds during multi-channel MIDI traffic.
- **Riverpod Batch Update:** State transitions are batched precisely once per native polling cycle to minimize map churn and UI thread occupancy.
- **Animation Churn Bypass:** External MIDI updates use direct `AnimationController.value` assignment to bypass expensive animation interpolation and cancellation math, relying on the source DAW for temporal smoothing.
- **Centralized Event Parsing:** The `MidiService` handles `EventChannel` decoding exactly once per native polling cycle, distributing a typed `List<MidiEvent>` (unpacked from packed primitives) to all observers to ensure atomic state transitions and 0% redundant parsing.
- **Primitive Packing & Buffer Reuse**: Native-to-Dart transport packs 32-bit UMP and 32-bit millisecond timestamps into single `Long` primitives and reuses pre-allocated `ByteArray` buffers to eliminate object allocation churn (2MB/sec reduction). Millisecond precision is used to extend the 32-bit timestamp wrap-around to ~49 days.
- **Lazy-Init & Snapshotting:** `UiStateSinkNode` and `CcNotifier` use lazy-init `Map` allocation and reusable snapshots for batch updates, minimizing garbage collection during automation bursts.
- **High-Precision Diagnostics:** The diagnostics console uses native platform timestamps (milliseconds) provided by the Android MIDI stack, ensuring the event log order is independent of Dart VM scheduling jitter.
- **Monotonic Clock Throttling:** `HybridTouchFader` uses `Stopwatch.elapsedMilliseconds` (not `DateTime.now()`) for MIDI rate limiting. `DateTime.now()` is non-monotonic and can jump on NTP sync, breaking throttle logic. `Stopwatch` provides reliable monotonic clock for ~120Hz MIDI rate limiting.
- **Lifecycle Flow Collection:** Native MIDI events are collected into a `StateFlow` within the persistent `MidiSystemManager`, allowing the transport to survive `Activity` destruction during rotation or low-memory pressure.
- **Thermal Priority Scheduling:** By flagging the app as an `audio` category, we minimize OS-level background task interference and prevent the Android thermal manager from aggressively down-clocking the CPU during high-frequency MIDI bursts.
- **Lazy-Init Map Allocation:** `CcNotifier.updateMultipleCCs()` uses single-pass iteration with lazy `Map` initialization — only allocates new state when actual changes are detected, avoiding double-pass and full-map copy overhead during MIDI bursts.
- **Diagnostics Disposal Guard:** `DiagnosticsLoggerNotifier` uses `_disposed` flag to prevent state-write errors when `scheduleFrameCallback` fires after auto-dispose. Also resets `_pendingUpdate` in `onDispose` to prevent stale state on re-mount.
- **Headless Compositor Suppression**: `UiStateSinkNode` suppresses all frame callbacks and visual
  update requests when the application is in the background (`isPaused`), preventing GPU/CPU
  wake-ups during inactivity.
- **Lock-Free Native Pipeline**: Native `MidiParser` utilizes `AtomicLong` bit-packing to implement
  a lock-free SPSC ring buffer for 32-bit UMP events, eliminating JNI synchronization overhead.
- **Main.immediate Scheduling**: All native-to-UI notifications leverage `Dispatchers.Main.immediate`
  to skip redundant thread dispatching if already executing on the Android Main Looper.
- **Memory-Efficient Diagnostics**: The diagnostics logging system utilizes a version-tracked ring buffer, avoiding full list re-allocations for UI updates.
- **Paint & Path Caching**: Performance widgets (`EndlessEncoder`, `XYPad`) cache `Paint` and `Path` objects
  to eliminate garbage collection churn during 120Hz UI updates.
- **On-Demand Ticker Lifecycle**: Tickers are strictly lifecycle-bound and only active during physical
  animations (e.g., fader springs), preventing idle CPU consumption.
- **Visibility-Aware Resource Suspension**: Performance widgets (`HybridTouchFader`, `HybridXYPad`, `DrumGridPanel`) explicitly stop MIDI stream listeners, AnimationControllers, and debouncing timers when moved to the background (e.g., inside an `IndexedStack`). This ensures that complex tabbed layouts do not consume CPU/GPU resources for non-visible components.
- **Background Transport Isolate**: Native MIDI transport is decoupled from the main Dart isolate using a dedicated worker isolate. This prevents high-density MIDI bursts from saturating the UI thread and ensures jitter-free processing of native 32-bit UMP packets.
- **Zero-Copy Isolate Communication**: Utilizes `TransferableTypedData` to move MIDI event batches between isolates without memory copying or garbage collection pressure.
- **Persistent MIDI System Manager**: Native MIDI events are captured by a singleton `MidiSystemManager` using Kotlin `StateFlow`, allowing the MIDI transport to persist during Android Activity reconstruction (e.g., orientation changes).
- **Native Object Pooling**: Implements a reusable pool of `LongArray` buffers for native-to-Dart event transit, eliminating allocation churn and reducing peak memory usage during 120Hz automation streams.
- **Stream Throttling**: The `ControlStateNotifier` implements a throttled per-CC update stream, deduplicating high-frequency redundant MIDI events before they are dispatched to the UI bridge.
- **O(1) State Equality**: The `ControlState` model implements equality checks based strictly on a monotonically increasing `version` counter, eliminating $O(N)$ collection comparisons during Riverpod state transitions.
- **Native Deduplication Buffers**: `MainActivity.kt` maintains 16k-entry `IntArray` and `LongArray` buffers to perform O(1) deduplication and rate-limiting for every possible MIDI CC/Channel combination at the native boundary.
- **Performance Evaluation (Planned v0.7.x):** Strict benchmarking of the Kotlin Coroutine pipeline against native DAW integrations and Windows MIDI Services `<1µs` timestamps under full USB + Network + Metering + `OMC-HP` load.
- **C++ Audio Layer (Conditional, Later):** If Kotlin limits are hit, migrate the hot data path to Android's native `AMidi` C API and Dart FFI shared memory. The internal data model is already **32-bit UMP-aligned** (v0.2.1) to support this transition.

### G. Lifecycle & Performance Hardening (v0.3.0)

#### 1. PerformanceTickerMixin

Standardized lifecycle management for high-frequency interactive widgets (`HybridTouchFader`, `HybridXYPad`, `EndlessEncoder`).

- **Managed Disposal**: Automatically cancels `ProviderSubscription` and stops `Ticker` instances when widgets are unmounted or the app enters the background.
- **Riverpod Lifecycle Bridge**: Now utilizes `appLifecycleStateProvider` via Riverpod `listenManual` instead of native `WidgetsBindingObserver`, consolidating lifecycle management and reducing the number of global observers.
- **Resource Recovery**: Centralizes background suspension to pause heavy UI logic during inactivity, significantly reducing idle battery drain.
- **Disposal Guards**: Enforces mandatory `_disposed` checks in all asynchronous callbacks (`addPostFrameCallback`, `scheduleFrameCallback`) to prevent state mutations on unmounted widgets.

#### 2. Monotonic Timing Guards

- **Stopwatch Reliance**: All gesture detection (Double-tap, Long-press) and MIDI rate-limiting must use `Stopwatch.elapsedMilliseconds`.
- **NTP Immunity**: By avoiding `DateTime.now()`, the system is immune to "wall clock" jumps during Network Time Protocol syncs, ensuring deterministic interaction timing.

#### 3. Bounded Object Pooling

The `MidiRouter` DAG implements strictly bounded object pools for `WorkItem` and `MidiEvent` envelopes.

- **Allocation Cap**: `_MAX_POOL_SIZE = 256`.
- **Determinism**: By capping the pool, the engine prevents memory inflation during high-frequency MIDI bursts while maintaining near-zero GC churn on the hot-path.

---

## 9. Error Handling & Stability

- **Native Layer Hardened**: Centralized all unsafe Android MIDI operations (connect, disconnect, send) into a global `safeExecute` wrapper in `Utils.kt`. This ensures that `IOException` or `IllegalStateException` during rapid hot-plugging are logged via the diagnostics system rather than crashing the application.
- **Dead Receiver Quarantine:** Catch `IOException` on hardware writes and isolate disconnected receivers in a quarantine set to prevent infinite Binder crash loops during rapid hotplugging.
- **Zero Build-Phase Mutations**: UI state updates driven by layout changes (e.g., orientation) must be performed in `didChangeMetrics` or `didUpdateWidget`, never inside `build()`. This prevents 1-frame layout "shimmer" caused by double-rebuilds.
- **Capped Work Queues**: The routing engine must process packets in O(1) time relative to the number of nodes. Avoid recursive traversal; use the pre-allocated BFS queue.
- **Invalid MIDI frames:** ignore and continue.
- **Unknown SysEx commands:** log and ignore.
- **Port loss:** preserve UI state, signal disconnected mode, retry connection.

## 10. Version Roadmap

The complete implementation history, current focus, and future version roadmap (v0.1.0 through v1.0.0) is maintained exclusively in [IMPLEMENTATION.md](IMPLEMENTATION.md).

## 11. Verification Checklist

- Two simultaneous touches produce independent MIDI streams.
- No oscillation when host echoes MIDI values.
- UI remains stable during rapid automation feedback.
- CPU/thermal behavior remains acceptable in long sessions.
- Disconnect/reconnect recovers without restart.

## 12. Host Integration Boundary (Cubase)

- Core app remains DAW-agnostic; Cubase adapters are optional modules.
- Host adapter responsibilities:
  - Translate app control events to host-specific scripts/mappings.
  - Provide feedback normalization back to core in normalized `0.0..1.0`.
- Host adapter must not modify core dedup or coalescing rules.

## 13. References

- [README.md](README.md)
- [CONTRIBUTING.md](CONTRIBUTING.md)
- [USERGUIDE.md](USERGUIDE.md)
- [CHANGELOG.md](CHANGELOG.md)
