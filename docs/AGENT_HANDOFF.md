# Agent Handoff Guide

> [!WARNING]
> Keep this guide version- and milestone-agnostic. Put release-specific plans, bench procedures, build details, and acceptance criteria in the roadmap or the relevant qualification document. Link to those sources from this guide when needed.

Privacy-safe, version-agnostic onboarding reference for AI agents working on **OpenMIDIControl**.

## 1. Where to Read Current State

Always inspect the repository's live sources of truth rather than assuming versions or roadmap status:

- **Version & release tracking:** `.version` (`CURRENT_STABLE_RELEASE_VERSION`, `NEXT_PLANNED_VERSION`) and `app/pubspec.yaml` (`version:`).
- **Roadmap & current focus:** `IMPLEMENTATION.md` and `docs/V0.7.x-V0.8.x_IMPLEMENTATION.md`.
- **Release history:** `CHANGELOG.md`.
- **Architecture & invariants:** `ARCHITECTURE.md`, `AGENTS.md`, and `docs/HOST_PROTOCOL.md` (`OMC-HP` specification).
- **Bench / HITL qualification records:** `docs/*_QUALIFICATION_FINDINGS.md`.

## 2. Local Development Environment (Windows / PowerShell)

- **Shell:** Windows PowerShell (`powershell` / `pwsh`). Use PowerShell cmdlets and syntax (no bash `&&` / `||` or POSIX flags).
- **Windows / Bitdefender & Sandbox execution habits:**
  - Prefer single-purpose commands over chained multi-step inline `powershell.exe -Command "..."` one-liners.
  - Never use `-WindowStyle Hidden`.
  - Run `flutter`, `dart`, `.\gradlew.bat`, and `adb` commands with `BypassSandbox: true` on Windows (SDKs and caches live outside the workspace).
  - Always pass `--suppress-analytics` to `dart` / `flutter` commands when needed, and scope `dart format` strictly to `app/lib app/test app/tool`.
- **UI & Android build rules:**
  - Always import `package:material_ui/material_ui.dart` (never `package:flutter/material.dart`).
  - Keep `android.builtInKotlin=false` and `android.newDsl=false` in `app/android/gradle.properties` until upstream Flutter plugins migrate.
- **Testing before building:** Always complete and verify all tests pass before running `flutter build apk`.
- **Standard verification & build commands:**
  - `dart --suppress-analytics format app/lib app/test app/tool`
  - `Set-Location app; flutter --suppress-analytics analyze --fatal-infos`
  - `Set-Location app; flutter --suppress-analytics test`
  - `Set-Location app/android; .\gradlew.bat :app:testDebugUnitTest` (always module-qualify `:app:`)
  - `node scripts/daw/cubase/tests/driver.test.js`
  - `Set-Location app; flutter --suppress-analytics build apk --debug`
  - `adb -s <DEVICE_ID> install -r app/build/app/outputs/flutter-apk/app-debug.apk`

## 3. Hardware-in-the-Loop (HITL) Bench Setup

- **Find connected Android devices:** Run `adb devices` to obtain `<DEVICE_ID>` (never hardcode device serials in docs or code).
- **Find Windows MIDI Services endpoints:** Run `midi enumerate endpoints -i` on Windows 11 to obtain `<ENDPOINT_ID>`.
- **USB MIDI 1.0 vs. native UMP (`MT=0x4`):** A direct USB-C cable to Windows may enumerate as a MIDI 1.0 byte-stream endpoint depending on the device/OS; test native 64-bit `MT=0x4` UMP separately with a virtual UMP peer or a compatible USB UMP host/device.
- **Cubase Studio Setup:** In Cubase (`Studio Setup -> MIDI Port Setup`), uncheck **"In 'All MIDI Inputs'"** on the dedicated Surface MIDI port (`OpenMIDIControl Surface` for Network MIDI 2.0 / `OMC-HP`, or the MCU port for legacy Mackie Control) so Generic MIDI traffic does not leak into the control surface.
- **Windows MIDI Services Translation:** Windows MIDI Services (`midisrv.exe`) transparently translates Cubase's MIDI 1.0 MIDI Remote API ↔ Network MIDI 2.0 (`M2-124-UM` / `MT=0x4` UMP).

## 4. Protocol Scope & Boundaries

- **Primary Surface Protocol:** Open Host Protocol (`OMC-HP`, see `docs/HOST_PROTOCOL.md`) over Network MIDI 2.0 (default) or USB, backed by DAW Remote drivers (e.g., `scripts/daw/cubase/`).
- **Legacy Fallback:** Mackie Control (MCU) remains supported as a legacy fallback; HUI remains dropped.
- **Check qualification docs before implementing workarounds:** Review `docs/*_QUALIFICATION_FINDINGS.md` for known DAW/transport quirks and active HITL findings before adding protocol workarounds.

## 5. Commit, GPG & Workflow Conventions

- **Conventional Commits:** `type(scope): summary` (use forward slashes for multiple scopes, e.g. `feat(ui/mcu): ...`; enforced by Commitlint + Husky).
- **Commit descriptions:** Every commit body must use hyphenated bullet lines (`- ...`), with each line `<= 90` characters.
- **GPG signing:** Never use `--no-gpg-sign`. Wait for the user to enter their GPG passphrase when prompted.
- **Confirmation & questions:** Always prompt and wait for user confirmation before committing. When the user asks a question, advise first and wait for confirmation before proceeding to code or tasks.
- **License headers:** Every new `.dart`, `.kt`, `.py`, `.ps1`, `.sh`, or `.yml` source file must start with the dual-license SPDX header (`GPL-3.0-or-later OR LicenseRef-Commercial`) as its very first content (see `AGENTS.md`).
