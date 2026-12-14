# AGENTS.md

OpenMIDIControl is a performance-first, multi-touch MIDI control surface built with Flutter/Dart (UI) and Kotlin (native Android MIDI layer). Current development branch (`dev`): **v0.6.0 – Network MIDI 2.0 & Dual-Route Transports** implemented (next focus: **v0.7.0 – Open Host Protocol (`OMC-HP`), Macro Engine & Reference DAW Adapters**; optional BLE MIDI in `v0.6.1`). See [IMPLEMENTATION.md](IMPLEMENTATION.md) for the full roadmap, [ARCHITECTURE.md](ARCHITECTURE.md) for system design, and [docs/AGENT_HANDOFF.md](docs/AGENT_HANDOFF.md) for new-session onboarding and HITL bench setup.

## Project Structure

```text
OpenMIDIControl/
├── app/                          # Flutter application root
│   ├── android/                  # Android native Kotlin layer
│   │   └── app/src/main/kotlin/  # MainActivity.kt, MidiPortBackend, services
│   ├── lib/                      # Dart source code
│   │   ├── core/models/          # MidiEvent, ControlState
│   │   └── ui/                   # Screens, widgets, services
│   ├── test/                     # Widget and unit tests
│   ├── assets/fonts/             # DSEG7Modern, Inter, Space Grotesk
│   └── pubspec.yaml              # Dependencies & version
├── docs/                         # Additional documentation
├── references/                   # Reference materials (read-only)
├── scripts/                      # Python build/deploy/development scripts
├── .version                      # Version tracking for CD workflows
├── AGENTS.md                     # AI agent development guidelines
├── ARCHITECTURE.md               # System architecture & constraints
├── CHANGELOG.md                  # Version history (SemVer)
├── CONTRIBUTING.md               # Contribution guidelines
├── DESIGN.md                     # Design system ("The Console")
├── IMPLEMENTATION.md             # Implementation roadmap
└── README.md                     # Project overview & getting started
```

### Key Components

| File / Directory | Purpose |
| --- | --- |
| `app/lib/core/models/midi_event.dart` | Immutable 32-bit UMP-ready MIDI event model |
| `app/lib/core/models/control_state.dart` | Scalable Riverpod state for UI controls |
| `app/lib/core/models/layout_document.dart` | Versioned `.omc` layout document envelope & manifest |
| `app/lib/core/models/layout_schema_migrator.dart` | Automated schema migration pipeline (`v0 → v1 → v2`) |
| `app/lib/core/models/action_payload.dart` | Polymorphic MIDI action payloads (CC, Note, Pitch Bend, Relative CC, MCU) |
| `app/lib/core/models/page_templates.dart` | Immutable factory page templates & control stamp blueprints |
| `app/lib/core/models/widget_style.dart` | Per-control visual style (`WidgetStyle`, curated palette, typography) |
| `app/lib/core/managers/layout_storage_manager.dart` | Local `.omc` layout repository & persistence |
| `app/lib/core/protocol/mcu/mcu_codec.dart` | Pure-Dart Mackie Control encoder/decoder (`MT=0x2` & `MT=0x4`) |
| `app/lib/core/protocol/mcu/mcu_protocol_node.dart` | Stateful `TransformerNode` isolating MCU inbound feedback |
| `app/lib/core/utils/control_value_formatter.dart` | Adaptive ≤5-char tabular readouts (MCU dB, V-Pot pan, bend, CC, note) |
| `app/lib/ui/midi_settings_state.dart` | Persistent Generic/MCU selector & MCU stream providers |
| `app/lib/ui/global_ui_scale_state.dart` | Persistent `globalUiScale` notifier (`0.75–1.35`) in `SharedPreferences` |
| `app/lib/ui/header_transport_state.dart` | Global 9-slot header transport persistence & role state |
| `app/lib/ui/open_midi_screen.dart` | Main performance screen |
| `app/lib/ui/hybrid_touch_fader.dart` | Expressive fader (Jump/Hybrid/Catch-up) |
| `app/lib/ui/widgets/performance_grid_viewport.dart` | Coordinate-preserving scaled & panned performance grid viewport |
| `app/lib/ui/widgets/aftertouch_pad.dart` | Expressive Y-axis CC modulation pad with Note gate |
| `app/lib/ui/widgets/latch_pad.dart` | Timed CC/Note latch trigger with countdown ring |
| `app/lib/ui/midi_settings_screen.dart` | Port configuration with active highlighting |
| `app/lib/ui/diagnostics/` | Real-time MIDI event logger |
| `app/android/.../MainActivity.kt` | JNI bridge & `MidiPortBackend` implementation |
| `app/android/.../MidiParser.kt` | Isolated 32-bit UMP reconstruction & echo suppression |
| `app/android/.../MidiSystemManager.kt` | Persistent native MIDI lifecycle singleton |
| `app/android/.../VirtualMidiService.kt` | Virtual MIDI device for local routing |
| `app/android/.../PeripheralMidiService.kt` | USB class compliance service |

## Context & Token Efficiency (AI Agent Execution)

- **Ignore Build & Cache Directories.** Never read or search inside `app/.dart_tool/`, `app/build/`, `app/android/.gradle/`, `app/android/app/build/`, `node_modules/`, or `**/__pycache__/`.
- **Targeted Verification First.** During iterative implementation, run `flutter analyze --fatal-infos <modified_path>` and `flutter test <specific_test_file>` before running the full suite.
- **Scoped Edits.** Only read files directly referenced by the active milestone in `IMPLEMENTATION.md` or `docs/AGENT_HANDOFF.md`. Apply minimal, in-place diffs to existing code.
- **v0.6.0 Boundary.** Keep wireless MIDI transport adapters isolated behind `MidiPortBackend`. Preserve core `MidiRouter` DAG behavior and existing USB peripheral contracts.

## Build & Test Commands

### Prerequisites

- Flutter 3.x (SDK `>=3.41.0`; current toolchain baseline: Flutter `3.50.1` / Dart `3.14.0`)
- Java 21 JDK (`flutter config --jdk-dir <jdk21-path>`)
- Android Studio / Android SDK (Gradle `9.5.0`, AGP `9.3.1`, KGP `2.4.20`, `compileSdk = 36`)
- Physical Android device with USB MIDI support (API `33+`) for MIDI HITL testing *(Android Emulator can be used for UI checks, but does not emulate USB MIDI peripheral mode properly)*
- Windows MIDI Services (`midi.exe`) on Windows 11 for UMP HITL testing
- Python 3.9+ (for scripts)
- Node.js (for commitlint + husky, optional but recommended)

### Setup

```powershell
cd app
flutter pub get
```

### Run

```bash
python scripts/run_debug.py    # debug — interactive device picker
python scripts/run_release.py  # release — requires configured scripts/.env.py
```

```bash
flutter devices          # list connected devices
flutter run -d <id>      # run on a specific device
flutter build apk --release
```

### Release keystore

```powershell
Copy-Item -Path scripts/.env.example.ps1 -Destination scripts/.env.ps1
# Fill in keystore Base64 and credentials (provided by maintainer)
```

### Analyze & Test

> **Windows Sandbox Note:** Run `flutter`, `dart`, and `.\gradlew.bat` commands with `BypassSandbox: true` (they access SDKs and caches outside the workspace and fail with `Access is denied` in the sandbox). Scope formatting to `dart --suppress-analytics format app/lib app/test app/tool` (never `dart format app` or `dart format .`).

```powershell
# Inside app/
flutter analyze --fatal-infos
flutter test

# Inside app/android/ (always module-qualify :app: on Windows to avoid 3rd-party plugin test path issues)
.\gradlew.bat :app:testDebugUnitTest
```

## Code Style

- **Material UI Imports (Flutter 3.50+):** Always import `package:material_ui/material_ui.dart` (`material_ui: ^1.11.1`) instead of the deprecated `package:flutter/material.dart`.
- **Architecture:** `MidiEvent` (transport) is strictly separated from `ControlState` (UI-facing Riverpod state). All state models are immutable.
- **Native UMP (v0.3.0+):** The native layer enforces 32-bit Universal MIDI Packets (UMP). To ensure absolute compatibility, Android builds must explicitly hardcode `minSdk = 33`, `targetSdk = 36`, and `compileSdk = 36` directly in `app/android/app/build.gradle.kts`, overriding and ignoring `flutter.minSdkVersion` variables.
  - Developers must implement **manual 32-bit reconstruction** from `byte[]` buffers in `MidiReceiver.onSend()`.
  - Builds must use Java 21 (`sourceCompatibility = JavaVersion.VERSION_21`, `compileSdk = 36`), Gradle `9.5.0`, AGP `9.3.1`, and KGP `2.4.20`.
  - Keep `android.builtInKotlin=false` and `android.newDsl=false` in `app/android/gradle.properties` until upstream Flutter plugins (e.g., `shared_preferences_android`) migrate to AGP Built-in Kotlin.
- **DAG Routing:** The core routing engine is a Directed Acyclic Graph (`MidiRouter`). Never use deep recursion for event traversal; strictly use pre-allocated work queues (`Queue<WorkItem>`) and object pooling to maintain determinism and reduce allocation churn.
- **Monotonic Clocks for Timing:** Use `Stopwatch.elapsedMilliseconds` (not `DateTime.now()`) for all MIDI throttling and rate-limiting logic. `DateTime.now()` is non-monotonic and can jump on NTP sync, breaking throttle guarantees.
- **Primitive Packing & Thermal Stability:** Do not use `Pair` or objects to bundle UMP payloads and timestamps. Pack them into `Long` primitives to prevent garbage collection spikes (`~2MB/sec` allocation reduction) that cause thermal churn.
- **Lazy-Init State Updates:** When batching multiple state changes (e.g., `updateMultipleCCs`), use lazy `Map` initialization with single-pass iteration — only allocate new state when the first actual change is detected. Avoid double-pass patterns (check-then-copy).
- **Disposal Guards:** Notifiers using `scheduleFrameCallback` or similar async callbacks must check a `_disposed` flag before writing state. Always reset pending flags in `onDispose` to prevent stale state on re-mount.
- **Versioning:** SemVer (`MAJOR.MINOR.PATCH`). See `.version` file for CD workflow tracking.
  - Workflows read `pubspec.yaml` first, then check if `v{version}` exists as a git tag. If the tag exists, fall back to `.version`'s `NEXT_PLANNED_VERSION`.
  - When bumping `app/pubspec.yaml` version, **always update `.version`** to match.
  - Tag generation steps use `working-directory: '.'` to access `.version` at the repo root (job default is `app/`).
  - Refer to [IMPLEMENTATION.md](IMPLEMENTATION.md) for planned future versions and their scope when deciding the next version number.
- **Commits:** Conventional Commits — `feat(scope): description`, `fix(scope): description`.
  - Multiple scopes: use forward slashes — `feat(ui/midi): …`. **No hyphens between scopes.**
  - Commit descriptions must use hyphenated bullet lines (`- ...`), keeping each line `<= 90` characters.
  - Never use `--no-gpg-sign`; wait for the user to enter their GPG passphrase and confirm before committing.
  - **Enforced via Commitlint + Husky**: Invalid commit messages will be rejected automatically.
  - Setup: Run `npm install` after cloning to install git hooks.
  - **Recommended**: Use `python scripts/commit.py` for interactive commit creation with validation.
- **State machines:** Prefer explicit, deterministic state machines for touch capture, MIDI feedback sync, and feedback loop prevention.
- **Concurrency:** Use Kotlin Coroutines with strict suspension (no busy-wait). Do not introduce blocking I/O on MIDI threads.
- **Dependencies:** Avoid heavy new dependencies without justification.
- **References:** Do **not** modify or add code under `references/`. Host-specific adapters live in the core codebase, not there.

## Testing Instructions

### Automated Test Suite (v0.2.2+)

The v0.2.2 release includes a comprehensive test suite with 10+ test files covering native layer, models, state, UI components, and integration tests. \
See [TESTING.md](TESTING.md) for complete documentation and commands for all dart and native tests.

### Manual Testing

1. Connect Android device to Windows 11 PC via USB-C.
2. Confirm **"USB PERIPHERAL READY"** or **"USB HOST CONNECTED"** banner.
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
adb logcat | Select-String -Pattern "openmidicontrol|PeripheralMidi|MidiReceiver"

# List Windows MIDI Services UMP endpoints with IDs (Android peripheral appears as "MIDI function")
midi enumerate endpoints -i

# Send test 32-bit UMP messages (Windows MIDI Services)
midi endpoint send-message --endpoint-id "<ENDPOINT_ID>" --no-wait 0x20B00140  # Ch1 CC1 = 64
midi endpoint send-message --endpoint-id "<ENDPOINT_ID>" --no-wait 0x20903C7F  # Ch1 Note On C4 vel 127

# Capture outbound UMP packets with microsecond timestamps to CSV
midi endpoint monitor "<ENDPOINT_ID>" --include-timestamp --capture-to-file midi_capture.csv --capture-format csv
```

## PR Instructions

- **Do not implement features without an issue or an explicit plan step.**
- One concern per PR — keep changes small and reviewable.
- Always update docs (README / ARCHITECTURE / CHANGELOG) when behavior changes.
- Default promotion path is `feature/fix -> dev -> beta/rc -> main`.

### Checklist

- [ ] Conventional Commit title (enforced by Commitlint)
- [ ] Tests added/updated (where applicable)
- [ ] Docs updated (README/ARCHITECTURE/CHANGELOG)
- [ ] No secrets in code or configs
- [ ] PR opened as draft
- [ ] Assignee: @dencelkbabu
- [ ] Reviewers: @dencelkbabu + @copilot-pull-request-reviewer + @gemini-code-assist
- [ ] Labels: `draft`, `needs review`

### GitHub CLI

```bash
git checkout -b <branch>
git push -u origin <branch>
gh pr create --base dev --head <branch> \
  --title "<conventional-commit-title>" \
  --body "<description>" \
  --draft --assignee dencelkbabu --reviewer dencelkbabu \
  --label "draft,needs review"
gh pr view --web
```

## Agent Priorities

When making decisions, agents must prioritize in this order:

1. Low-latency, low-jitter MIDI event handling
2. Reliable MIDI behavior and deterministic state
3. Multi-touch correctness
4. Battery and thermal stability on Android

## Safety & Compliance

- Do not include proprietary SDKs or copied code from restricted sources.
- Avoid bundling anything that would violate the dual-licensing intent (GPL-3.0 / commercial).

## License Headers (Mandatory for AI Agents)

**Every new source file you create MUST include the dual-license header as the very first content.**

This is a hard requirement. CI will fail without it.

### Dart Files (`.dart`)

```dart
// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

import 'package:material_ui/material_ui.dart';
```

### Kotlin Files (`.kt`)

```kotlin
// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

package com.petersdigital.openmidicontrol
```

### Python Scripts (`.py`)

```python
# Copyright (c) 2026 Peters Digital
# SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial
```

### PowerShell Scripts (`.ps1`)

```powershell
# Copyright (c) 2026 Peters Digital
# SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial
```

### Shell Scripts (`.sh`)

```bash
#!/bin/bash
# Copyright (c) 2026 Peters Digital
# SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial
```

### YAML Files (`.yml`)

```yaml
# Copyright (c) 2026 Peters Digital
# SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial
```

**Rules:**

- The header must be the **first content** in the file (after shebang `#!` if present)
- Do NOT place headers after imports, packages, or other declarations
- Apply to all new `.dart`, `.kt`, `.py`, `.ps1`, `.sh`, `.yml` files you create
- Excluded: generated files (`.g.dart`), build outputs, simple configs (`pubspec.yaml`)
- Note: `.py` is the preferred script format for cross-platform compatibility. Legacy `.ps1` files are being migrated to `.py`.

See [CONTRIBUTING.md](CONTRIBUTING.md) and [docs/LICENSING.md](docs/LICENSING.md) for full licensing policy.
