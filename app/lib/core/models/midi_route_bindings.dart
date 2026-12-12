// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

enum GenericMidiRoute { wired, network }

enum McuSurfaceRoute { disabled, wired, wiredAuto, network }

typedef MidiRouteBindings = ({
  GenericMidiRoute generic,
  McuSurfaceRoute surface,
});

const defaultMidiRouteBindings = (
  generic: GenericMidiRoute.wired,
  surface: McuSurfaceRoute.disabled,
);
