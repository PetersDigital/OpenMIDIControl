// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

import '../router/nodes/sink_node.dart';

/// Router-facing transport boundary. The wired backend delegates to Android's
/// native MIDI bridge and the network backend delegates to its UDP isolate.
abstract class MidiPortBackend extends SinkNode {
  void dispose();
}
