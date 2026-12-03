# Agent Handoff Guide

> [!WARNING]
> Keep this guide version- and milestone-agnostic. Put release-specific plans, bench procedures, build details, and acceptance criteria in the roadmap or the relevant qualification document. Link to those sources from this guide when needed.

Privacy-safe, version-agnostic onboarding reference for AI agents working on **OpenMIDIControl**.

## 1. Where to Read Current State

Always inspect the repository's live sources of truth rather than assuming versions or roadmap status:

- **Version & release tracking:** `.version` (`CURRENT_STABLE_RELEASE_VERSION`, `NEXT_PLANNED_VERSION`) and `app/pubspec.yaml` (`version:`).
- **Roadmap & current focus:** `IMPLEMENTATION.md` and `docs/V0.7.x-V0.8.x_IMPLEMENTATION.md`.
- **Release history:** `CHANGELOG.md`.
- **Architecture & invariants:** `ARCHITECTURE.md` and `AGENTS.md`.
- **Bench / HITL qualification records:** `docs/*_QUALIFICATION_FINDINGS.md`.

## 2. Local Development Environment (Windows / PowerShell 7)

- **Shell:** **PowerShell 7 (`pwsh`)** on Windows. Use PowerShell cmdlets and syntax (no bash `&&` / `||` or POSIX flags).
- **Windows / Bitdefender execution habits:**
  - Prefer single-purpose commands over chained multi-step inline `powershell.exe -Command "..."` one-liners.
  - Never use `-WindowStyle Hidden`.
- **UI & Android build rules:**
  - Always import `package:material_ui/material_ui.dart` (never `package:flutter/material.dart`).
  - Keep `android.builtInKotlin=false` and `android.newDsl=false` in `app/android/gradle.properties` until upstream Flutter plugins migrate.
- **Standard verification & build commands:**
  - `Set-Location app; flutter analyze --fatal-infos`
  - `Set-Location app; flutter test`
  - `Set-Location app/android; .\gradlew.bat :app:testDebugUnitTest` (always module-qualify `:app:`)
  - `Set-Location app; flutter build apk --debug`
  - `adb -s <DEVICE_ID> install -r app/build/app/outputs/flutter-apk/app-debug.apk`

## 3. Hardware-in-the-Loop (HITL) Bench Setup

- **Find connected Android devices:** Run `adb devices` to obtain `<DEVICE_ID>` (never hardcode device serials in docs or code).
- **Find Windows MIDI Services endpoints:** Run `midi enumerate endpoints -i` on Windows 11 to obtain `<ENDPOINT_ID>`.
- **USB MIDI 1.0 vs. native UMP (`MT=0x4`):** A direct USB-C cable to Windows may enumerate as a MIDI 1.0 byte-stream endpoint depending on the device/OS; test native 64-bit `MT=0x4` UMP separately with a virtual UMP peer or a compatible USB UMP host/device.
- **Cubase Studio Setup:** In Cubase (`Studio Setup -> MIDI Port Setup`), uncheck **"In 'All MIDI Inputs'"** on the MCU port so Generic MIDI traffic does not leak into Mackie Control.

## 4. Protocol Scope & Deferred Boundaries

- **MCU-only:** HUI protocol support was dropped; OpenMIDIControl is MCU-only moving forward.
- **Check qualification docs before implementing workarounds:** Features that hit legacy Mackie Control protocol limits (e.g., cross-bank auto-follow, MIDI-track pan `OFF`/`-63..+63`, controller-initiated full mixer resync, expanded strip buttons) are intentionally deferred to future transports and the Open Host Protocol (`OMC-HP`) + DAW Remote scripts in `IMPLEMENTATION.md`.

## 5. Commit, GPG & Workflow Conventions

- **Conventional Commits:** `type(scope): summary` (use forward slashes for multiple scopes, e.g. `feat(ui/mcu): ...`; enforced by Commitlint + Husky).
- **Commit descriptions:** Every commit body must use hyphenated bullet lines (`- ...`), with each line `<= 90` characters.
- **GPG signing:** Never use `--no-gpg-sign`. Wait for the user to enter their GPG passphrase when prompted.
- **Confirmation & questions:** Always prompt and wait for user confirmation before committing. When the user asks a question, advise first and wait for confirmation before proceeding to code or tasks.
- **License headers:** Every new `.dart`, `.kt`, `.py`, `.ps1`, `.sh`, or `.yml` source file must start with the dual-license SPDX header (`GPL-3.0-or-later OR LicenseRef-Commercial`) as its very first content (see `AGENTS.md`).
