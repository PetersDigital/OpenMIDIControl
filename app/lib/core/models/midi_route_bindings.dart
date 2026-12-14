// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

enum GenericMidiRoute { wired, network }

enum McuSurfaceRoute { disabled, wired, wiredAuto, network }

/// Active protocol selected for an explicit Surface route.
enum SurfaceProtocol { mackieControl, openHostProtocol }

typedef MidiRouteBindings = ({
  GenericMidiRoute generic,
  McuSurfaceRoute surface,
});

/// Independent persistent protocol choices for wired and network Surface routes.
typedef SurfaceProtocolBindings = ({
  SurfaceProtocol wired,
  SurfaceProtocol network,
});

const defaultMidiRouteBindings = (
  generic: GenericMidiRoute.wired,
  surface: McuSurfaceRoute.network,
);

const defaultSurfaceProtocolBindings = (
  wired: SurfaceProtocol.openHostProtocol,
  network: SurfaceProtocol.openHostProtocol,
);

/// Resolves the effective Surface protocol without changing wired Auto MCU behavior.
SurfaceProtocol? resolveSurfaceProtocol(
  MidiRouteBindings bindings,
  SurfaceProtocolBindings protocols,
) => switch (bindings.surface) {
  McuSurfaceRoute.disabled => null,
  McuSurfaceRoute.wiredAuto => SurfaceProtocol.mackieControl,
  McuSurfaceRoute.wired => protocols.wired,
  McuSurfaceRoute.network => protocols.network,
};
