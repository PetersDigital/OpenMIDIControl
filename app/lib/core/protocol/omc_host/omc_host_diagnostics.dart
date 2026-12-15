// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

import 'omc_host_capabilities.dart';

/// Running totals for the OMC-HP session, counted since the app started.
///
/// Plain counters, so collecting them costs nothing while performing. The
/// settings page reads them on a timer while its diagnostics are open.
final class OmcHostDiagnostics {
  /// Sessions the host has accepted.
  int sessions = 0;
  OmcHostVersion? protocolVersion;

  /// Snapshots applied, and how long the latest took from request to commit.
  int snapshots = 0;
  int? lastSnapshotMs;

  /// Frames that failed their integrity check here or at the host.
  int damagedReceived = 0;
  int damagedSent = 0;

  /// Messages ignored because they belong to an older session or request.
  int staleDropped = 0;

  /// Times a running session was lost, with the latest reason.
  int recoveries = 0;
  String lastProblem = '';
}
