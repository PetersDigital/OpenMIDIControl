# Automated Test Suite Architecture

> [!NOTE]
> This documentation covers the multi-domain test suite for the v0.4.3 layout persistence, dynamic layout engine, and UMP routing/state foundation, including Kotlin native unit tests, Dart unit/widget tests (194+ cases), integration tests, and Windows MIDI Services HITL validation.

The v0.4.3 release builds on the v0.3.0 Universal MIDI Packet (UMP) transport pipeline and v0.4.x dynamic layout engine with full automated coverage for `LayoutDocument`, `LayoutManifest`, `LayoutSchemaMigrator`, `LayoutStorageManager`, `LayoutLibraryModal`, `ManifestEditorModal`, and hardened `.omc` import/export. The suite is separated into three tiers: **Kotlin Native Unit Tests**, **Dart Flutter Unit & Widget Tests**, and **Hardware-in-the-Loop (HITL) / Integration Tests**.

This document outlines how to execute the test suite and the specific scenarios validated.

## v0.5.1 qualification

Run Flutter analysis, the complete Flutter suite, and the module-qualified Android unit suite. See the [v0.5.1 findings](docs/V0.5.1_QUALIFICATION_FINDINGS.md) for the Cubase and Galaxy test matrix and MCU qualification notes (HUI was dropped post-`v0.5.1`; OpenMIDIControl is MCU-only moving forward).

## 1. Phase A: Kotlin Native Transport & Logic Tests

**Target Directory:** `app/android/app/src/test/kotlin/com/petersdigital/openmidicontrol/`
**Test Files:** `MidiParserTest.kt`, `MidiSystemManagerTest.kt`, `UmpPacketTest.kt`
**Runner:** Gradle (JUnit 4 + Coroutines Test)

The native Android byte-parsing logic is architecturally isolated in a testable static object `MidiParser.kt` (extracted from `MainActivity.kt`). This prevents tests from requiring complex Android Service lifecycles (like `MidiManager` or `MidiDeviceService`).

### Scenarios Validated (MidiParser)

- **UMP Heuristic Validation:** Feeds legacy byte streams mixed with system real-time messages. Verifies that the internal heuristic correctly falls back to legacy parsing when the Message Type (MT) nibble fails to align with UMP definitions (MT=0x1 or MT=0x2).
- **Legacy Byte Stream Parsing:** Simulates standard 3-byte legacy CC arrays. Asserts the parser correctly isolates the status byte and reconstructs it into a fully compliant 32-bit UMP integer using Group 0.
- **UMP 32-bit Reconstruction & Group Preservation:** Feeds 4-byte UMP packets representing multi-channel, multi-group CCs. Asserts the bit-shifting logic perfectly extracts the Message Type, Group, Status, CC Number, and Value.
- **Real-Time Spam Filter:** Floods the parser with Timing Clock (0xF8) and Active Sensing (0xFE) UMP packets. Asserts that these messages are silently dropped natively to prevent bridging them to the high-speed Dart streams.
- **Bidirectional Echo Suppression:** Tests the virtual DAW loopback prevention. Simulates an outgoing CC, then immediately receives an incoming virtual MIDI message on the same CC within the `suppressionWindowNs`. Asserts the incoming message is discarded.
- **Batching Loop Bounds:** Simulates a coroutine channel flood (e.g., pushing 150 events into a bounding pool of 100). Asserts that the `while (count + 1 < batch.size)` logic successfully slices the batch exactly at its capacity limit without throwing an `ArrayIndexOutOfBoundsException`.
- **Array Bounds Crash Prevention:** Validates defensive bounds checking (`offset >= 0`, `count % 4 == 0`, `offset + count <= msg.size`) prevents DoS via malformed MIDI packets.

### Scenarios Validated (MidiSystemManager)

- **Failure Reporting:** Validates that the native layer correctly reports port opening failures and connection errors to the Dart layer via MethodChannels.
- **Callback Lifecycle:** Ensures that MIDI callbacks are stored per-transport and successfully unregistered when ports are closed, preventing memory leaks and orphaned receivers.

### How to Run

Navigate to the nested Android directory and execute the Gradle test task (using the specific debug variant to avoid irrelevant release build issues):

```bash
cd app/android
./gradlew :app:testDebugUnitTest
```

Or on Windows PowerShell:

```powershell
cd app/android
.\gradlew.bat :app:testDebugUnitTest
```

> [!TIP]
> Always module-qualify `:app:testDebugUnitTest` on Windows rather than running unqualified `testDebugUnitTest`, which also runs third-party plugin tests (e.g., `:android_file_picker`) that may fail on Windows path separators.
>
> For physical hardware verification on Windows 11 with **Windows MIDI Services (`midi.exe`)**, enumerate the Android USB peripheral ID via `midi enumerate endpoints -i`, inject UMP packets with `midi endpoint send-message --endpoint-id "<ID>" --no-wait 0x20B00140`, and capture outbound UMP packets with microsecond timestamps using `midi endpoint monitor "<ID>" --include-timestamp --capture-to-file out.csv --capture-format csv`. Android Emulators can be used for UI layout checks, but do not emulate USB MIDI peripheral connections.

### Network MIDI 2.0 hardware checks

Keep USB Generic and Network MIDI Surface on separate ports in Cubase. Exclude the Surface input from **All MIDI Inputs**. Check Play/Stop, mixer feedback, track names, meters, timecode, and USB continuity during Wi-Fi loss. Time the UDP session returning and the first fresh MCU feedback separately.

For screen-lock coverage, leave OpenMIDIControl visible with an established session, lock the display for at least 30 seconds, and record the peer's UDP endpoint and packet counters before, during and after locking. Expect the same session and advancing counters while the LAN remains available. Unlock back into the app and verify the screen-off wake lock is released. Separately verify disconnect, LAN loss and normal app switching release the Android foreground service.

The Galaxy S24 Ultra client kept the same Windows MIDI Services session during a 30-second display-off run over Wi-Fi with USB power attached. Windows received 30 packets and sent 46 during the interval. A separate lock and unlock confirmed wake-lock release. Hosted screen lock has automated lifecycle coverage, and unplugged deep idle still needs hardware qualification.

For exact-word checks, select the **OpenMIDIControl Surface** network UMP endpoint and send adjacent values as separate messages. Compare both words in the phone's **Diagnostics** log or the Windows endpoint capture. A live MCU fader provides a touch, MIDI 1.0 pitch-bend, and touch-release check. Use a deterministic sender for adjacent MIDI 2.0 values and the 120 Hz input test. Measure idle and active latency separately and identify the direction and pattern of any injected loss. See the [v0.6.0 bench results](docs/V0.7.x-V0.8.x_IMPLEMENTATION.md#release-qualification).

---

## 2. Phase B: Dart Models & State Unit Tests

**Target Directory:** `app/test/`
**Runner:** Flutter Test

Validates the Phase 3 UMP integration within the core Dart models and Riverpod state architecture, plus comprehensive UI component testing.

### 2.1 Core Models (`midi_event_test.dart`)

#### Scenarios Validated

- **MidiEvent UMP Model:** Validates the new simplified constructor `MidiEvent(ump, timestamp)` replaces the old multi-field constructor.
- **Bitwise Extraction:** Instantiates `MidiEvent` with a raw 32-bit UMP integer. Validates that the bitwise shift getters (`messageType`, `group`, `status`, `channel`, `data1`, `data2`, `legacyStatusByte`) extract the correct values.
- **Riverpod Equality Overrides:** Instantiates multiple `MidiEvent` objects with identical integers and timestamps. Validates `operator ==` and `hashCode` functionality to ensure Riverpod correctly identifies redundant state updates.
- **Legacy Status Byte Extraction:** Tests `legacyStatusByte` getter correctly extracts the combined status+channel byte (e.g., 0xB0 for CC on Channel 1).

#### How to Run

```bash
cd app
flutter test test/midi_event_test.dart
```

### 2.2 MIDI Models (`midi_models_test.dart`)

#### Scenarios Validated

- **MidiPort Parsing:** Validates `MidiPort.fromMap()` correctly extracts port number and name from native maps, with defensive defaults for missing fields.
- **MidiStatus Updates:** Tests USB state transition logic (`CONNECTED`, `DISCONNECTED`) with device metadata preservation.

#### How to Run

```bash
cd app
flutter test test/midi_models_test.dart
```

### 2.3 State Management (`control_state_test.dart`)

#### Scenarios Validated

- **ControlState Immutability:** Validates `ControlState` constructor creates immutable `ccValues` map, defensively copies input to prevent external mutation, and `copyWith()` returns new immutable instances with updated values.
- **CcNotifier State Mutation:** Dispatches a batch of identical CC values into the `CcNotifier`. Asserts that the internal state map reference is strictly maintained (`identical(firstState, secondState) == true`), guaranteeing no unnecessary widget rebuilds occur.
- **CcNotifier Batch Updates:** Tests `updateMultipleCCs()` applies multiple CC changes in a single state update, preventing redundant rebuilds during heavy automation.
- **Value Deduplication:** Validates state updates only trigger on actual value changes (early return if `state.ccValues[cc] == value`).
- **Lazy-Init Map Allocation:** Validates `updateMultipleCCs()` uses single-pass iteration with lazy `Map` initialization — only allocates new state when first change is detected, avoiding double-pass and full-map copy overhead during MIDI bursts.

#### How to Run

```bash
cd app
flutter test test/control_state_test.dart
```

### 2.4 Diagnostics Module (`diagnostics_test.dart`)

#### Scenarios Validated

- **DiagnosticsLoggerNotifier Initialization:** Validates initial state is empty list.
- **Clear Operation:** Tests `clear()` resets state to empty list and is idempotent.
- **Event Logging:** Validates MIDI events are correctly appended to diagnostics log with timestamps.
- **Widget Rendering:** Tests `DiagnosticsConsole` screen renders correctly with log entries table.
- **Auto-Dispose Behavior:** Validates notifier properly disposes on navigation to prevent CPU drain.
- **Disposal Guard:** Validates `_disposed` flag prevents state-write errors when `scheduleFrameCallback` fires after auto-dispose. Also verifies `_pendingUpdate` is reset in `onDispose` to prevent stale state on re-mount.

#### How to Run

```bash
cd app
flutter test test/diagnostics_test.dart
```

### 2.5 Settings Screens (`settings_screen_test.dart`, `midi_settings_screen_test.dart`, `midi_settings_state_test.dart`)

#### Scenarios Validated

- **SettingsScreen Rendering:** Tests app settings screen displays correctly with version info, fader behavior options, and orientation toggle.
- **PackageInfo Integration:** Validates version display uses overridden `packageInfoProvider` for testability.
- **MidiSettingsScreen Rendering:** Tests MIDI settings screen shows port lists, search field, and manual override toggle.
- **USB State Display:** Validates USB connection status banners display correctly based on `midiStatusProvider` state.
- **Port Highlighting:** Tests active port selection with visual highlighting (blue/green indicators).
- **MidiSettingsState Immutability:** Validates state model immutability and `copyWith()` operations.
- **Port Selection Logic:** Tests manual port override toggle and search filtering functionality.

#### How to Run

```bash
cd app
flutter test test/settings_screen_test.dart
flutter test test/midi_settings_screen_test.dart
flutter test test/midi_settings_state_test.dart
```

### 2.6 Main Screen & Fader Components (`open_midi_screen_test.dart`)

#### Scenarios Validated

- **OpenMIDIMainScreen Layout:** Tests responsive layout adaptation between portrait (phone) and landscape (tablet/desktop) modes.
- **HybridTouchFader Widget:** Validates fader rendering with CC labels, DSEG7 readouts, and color cues.
- **Fader Behavior Modes:** Tests Jump, Hybrid, and Catch-up behaviors with drag interactions.
- **Multi-Touch Capture:** Validates pointer capture and relative movement tracking.
- **CC Picker:** Tests long-press CC number selection dialog.
- **Dynamic Connection Island:** Validates the double-tap-hold gesture to expand the status indicator and tap-to-navigate for MIDI settings.
- **Value Deduplication:** Validates state updates only trigger on actual value changes.
- **Monotonic Clock Throttling:** Validates `HybridTouchFader` uses `Stopwatch.elapsedMilliseconds` (not `DateTime.now()`) for MIDI rate limiting, ensuring throttle logic is immune to system clock jumps (NTP sync).

### 2.7 Responsive UI & Transport (`transport_controls_test.dart`)

#### Scenarios Validated

- **Three-Zone Header:** Validates centering of the dynamic island across orientations.
- **Transport Visibility:** Asserts that transport controls auto-toggle based on orientation and manual overrides.
- **Side Panel Docking:** Verifies flyout visibility in landscape and docking position state changes.
- **Offline Overlay:** Confirms the modal triggers correctly on `connectionLost` status.

#### How to Run

```bash
cd app
flutter test test/open_midi_screen_test.dart
```

### 2.8 Preset Persistence & Management (`preset_management_test.dart`)

#### Scenarios Validated

- **OMC Ecosystem Persistence**: Validates that `PresetSnapshot` correctly serializes both `ControlState` and `List<LayoutPage>` mappings to `.omc` format, ensuring full structural persistence.
  - Tests smart content detection during imports to differentiate between full presets and single-page mappings.
- **Ticker Stability Guards**: Asserts that `PerformanceTickerMixin.safeStartTicker` correctly handles redundant start calls or background transitions without crashing the application.
- **Bulk Restoration Logic**: Asserts that `LayoutStateNotifier.overwriteAllPages` atomically replaces the entire active configuration and triggers a single state update.
- **Management Dialogs**: Tests the UI flow for `SavePresetDialog` and `LoadPresetDialog`, verifying that filenames are correctly handled and existing presets can be overwritten.
- **Async Context Safety**: Validates that `context.mounted` guards in preset management dialogs effectively prevent errors during rapid modal transitions or navigation.

#### How to Run

```bash
cd app
flutter test test/preset_management_test.dart
```

---

## 3. Phase C: Flutter Pipeline Integration Tests

**Target Directory:** `app/test/`
**Test File:** `midi_pipeline_integration_test.dart`
**Runner:** Flutter Test (Mocked EventChannel via `TestDefaultBinaryMessengerBinding`)

Validates the end-to-end integration between the mocked JNI EventChannel and the actual `MidiService` mapping logics.

### Scenarios Validated

- **EventChannel Multiplexing (The Hotplug Test):** Simulates a complex environment where high-speed primitive `Int64List` batches are abruptly interrupted by dynamic `Map` payloads (like `usb_state: DISCONNECTED`). Asserts the `MidiService` demultiplexer effectively handles the interleaved types without crashing the main application.
- **High-Frequency Sweep (State Stress Test):** Simulates a 10,000-event CC automation sweep ping-ponging rapidly through the mocked native pipeline. Asserts that the internal Riverpod batch updates accurately process the flood and definitively reflect the final target value in the state tree.
- **UMP Payload Processing:** Validates that `Int64List` batches containing 32-bit UMP integers are correctly decoded into `MidiEvent` objects with proper bitwise extraction.

### How to Run

Navigate to the root flutter app directory and run:

```bash
cd app
flutter test test/midi_pipeline_integration_test.dart
```

---

## 4. Running All Tests

To run the complete test suite:

### Dart Tests Only

```bash
cd app
flutter test
```

### Kotlin Native Tests Only

```bash
cd app/android
./gradlew :app:testDebugUnitTest
```

Or on Windows:

```powershell
cd app/android
.\gradlew.bat :app:testDebugUnitTest
```

### Full Suite (Dart + Kotlin)

```bash
# Run Kotlin tests
cd app/android
./gradlew :app:testDebugUnitTest

# Run Dart tests
cd ../../app
flutter test
```

---

## 5. Test Writing Guidelines

### Kotlin Native Tests (`app/android/app/src/test/kotlin/...`)

```kotlin
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Test

@OptIn(ExperimentalCoroutinesApi::class)
@Test
fun `UMP reconstruction preserves MIDI channel`() = runTest {
    // Arrange
    val umpPacket = byteArrayOf(
        0x20.toByte(), // MT=2 (Channel Voice), Group 0
        0xB0.toByte(), // Status: CC on Channel 1
        0x01.toByte(), // CC Number: 1
        0x40.toByte()  // CC Value: 64
    )
    val channel = Channel<Pair<Long, Long>>(Channel.UNLIMITED)
    val lastSentTime = emptyMap<Int, Long>()

    // Act
    MidiParser.processMidiPayload(
        msg = umpPacket,
        offset = 0,
        count = 4,
        timestamp = System.nanoTime(),
        isVirtual = false,
        incomingEventsChannel = channel,
        suppressionWindowNs = 5_000_000L,
        lastSentTime = lastSentTime,
        isDebug = false
    )
    channel.close()
    val result = channel.receiveCatching()

    // Assert
    assert(result.isSuccess)
    val (reconstructedUmp, _) = result.getOrNull()!!
    assertEquals(0x20B00140L, reconstructedUmp)
}
```

### Dart Unit Tests (`app/test/`)

```dart
import 'package:flutter_test/flutter_test.dart';
import 'package:open_midi_control/core/models/midi_event.dart';

void main() {
  test('MidiEvent extracts fields from 32-bit UMP integer', () {
    // Arrange: CC1, Value 64, Channel 1, Group 0
    final ump = 0x20B00140;

    // Act
    final event = MidiEvent(ump, 12345);

    // Assert
    expect(event.messageType, 2); // Channel Voice
    expect(event.group, 0);
    expect(event.status, 0xB0); // CC status
    expect(event.channel, 0); // Channel 1 (0-indexed)
    expect(event.data1, 0x01); // CC Number 1
    expect(event.data2, 0x40); // CC Value 64
    expect(event.legacyStatusByte, 0xB0);
  });
}
```

### Widget Tests (`app/test/`)

```dart
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:open_midi_control/ui/hybrid_touch_fader.dart';

void main() {
  testWidgets('HybridTouchFader renders with CC label', (tester) async {
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          home: Scaffold(
            body: HybridTouchFader(
              ccNumber: 1,
              behavior: FaderBehavior.jump,
            ),
          ),
        ),
      ),
    );

    expect(find.text('CC 1'), findsOneWidget);
  });
}
```

---

## 6. Conceptual: UMP Fuzzing Tests (future)

> [!NOTE]
> Fuzzing tests are a future addition for stress-testing the UMP parser and transport pipeline once the remaining modular-layout work lands. The following describes the intended structure.

**Target Directory:** `app/android/app/src/androidTest/kotlin/com/petersdigital/openmidicontrol/`
**Test File:** `UmpFuzzTest.kt`
**Runner:** Gradle (Android Instrumentation Tests)

### Overview

Automated fuzzing tests generate random UMP packets to validate reconstruction accuracy and measure latency distribution under stress conditions.

### Scenarios Validated

- **Random UMP Generation:** Generates 10,000 random valid UMP packets (all message types, groups, channels).
- **Reconstruction Accuracy:** Validates 100% accurate reconstruction after byte[] → UMP conversion.
- **Latency Distribution:** Measures p50, p95, p99 latency percentiles.
- **Edge Cases:** Tests boundary conditions (min/max values, all groups 0-15, all channels 0-15).

### Performance Targets

| Metric | Target | Description |
| -------- | -------- | ------------- |
| **p50 Latency** | <0.05ms | Median UMP reconstruction time |
| **p95 Latency** | <0.1ms | 95th percentile latency |
| **p99 Latency** | <0.2ms | Worst-case acceptable latency |
| **GC Allocations** | <100KB/batch | Memory churn per batch |

### Conceptual Implementation

```kotlin
@Test
fun umpFuzzTest() {
    val random = Random(42) // Fixed seed for reproducibility
    val channel = Channel<Pair<Long, Long>>(capacity = 10000)
    val latencies = mutableListOf<Long>()

    repeat(10000) {
        val ump = generateRandomUmp(random)
        val payload = ump.toUmpByteArray()
        val start = System.nanoTime()

        MidiParser.processMidiPayload(
            msg = payload,
            offset = 0,
            count = 4,
            timestamp = start,
            isVirtual = false,
            incomingEventsChannel = channel,
            suppressionWindowNs = 0L,
            lastSentTime = emptyMap(),
            isDebug = false
        )

        val (reconstructed, _) = channel.receive()
        val latency = System.nanoTime() - start
        latencies.add(latency)

        assertEquals(ump, reconstructed)
    }

    // Validate latencies
    latencies.sort()
    val p50 = latencies[latencies.size * 50 / 100]
    val p95 = latencies[latencies.size * 95 / 100]
    val p99 = latencies[latencies.size * 99 / 100]

    assertTrue("p50 < 0.05ms", p50 < 50_000)
    assertTrue("p95 < 0.1ms", p95 < 100_000)
    assertTrue("p99 < 0.2ms", p99 < 200_000)
}
```

---

## 7. Layout Roadmap Coverage (v0.4.x)

When the modular layout editor lands, add tests for drag-and-drop placement, resize interactions, palette insertion, and persistence round-trips so the new editor path stays deterministic.

## 8. Continuous Integration

All tests run automatically on pull requests via GitHub Actions:

- **Flutter Analysis & Tests:** `flutter analyze --fatal-infos` + `flutter test`
- **Kotlin Tests:** `./gradlew :app:testDebugUnitTest`
- **Integration Tests:** `flutter test test/midi_pipeline_integration_test.dart`

Tests must pass before PRs can be merged.

---

## 9. Hardware-in-the-Loop (HITL) Testing

Automated tests cannot replace real hardware validation. The following manual tests are required:

### USB Peripheral Mode Validation

1. Connect Android device to Windows 11 PC via USB-C.
2. Confirm "USB PERIPHERAL MODE ACTIVE" green banner.
3. Select "OpenMIDIControl" as MIDI Input/Output in DAW.
4. Move faders and verify MIDI data reception.
5. Test bi-directional feedback with DAW automation.

### Diagnostics Console

- Access via the debug modal in Settings.
- Real-time event logging with native timestamps.
- Auto-disposes on close to prevent CPU drain.

### Hardware Monitoring (HITL)

```powershell
# Monitor native logs (look for "UMP Reconstruction" or "32-bit Payload")
adb logcat | Select-String "openmidicontrol|PeripheralMidi|MidiReceiver"

# Send test MIDI messages (Windows MIDI Services)
midi endpoint send-message 0x20B00140  # CC1, Value 64
```

---

## 9. Test Coverage Requirements

All contributions must maintain or improve test coverage:

- **Changes to `MidiParser.kt`:** Require Kotlin native unit tests
- **Changes to `MidiEvent` model:** Require Dart unit tests
- **Changes to `ControlState` or `CcNotifier`:** Require Dart state tests
- **UI component changes:** Require widget tests
- **EventChannel bridge modifications:** Require integration tests

Run these commands before pushing:

```bash
# Flutter analysis and tests
cd app
flutter analyze
flutter test

# Kotlin native tests
cd app/android
./gradlew :app:testDebugUnitTest
```
