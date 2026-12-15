// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:app/core/models/action_payload.dart';
import 'package:app/core/models/layout_models.dart';
import 'package:app/core/models/page_templates.dart';
import 'package:app/core/models/widget_style.dart';
import 'package:collection/collection.dart';
import 'dart:math' as math;

// All control state is now managed directly within LayoutState using the expanded LayoutControl model.
// This removes the need for page-specific override providers and complex synchronization logic.

// ---------------------------------------------------------------------------
// Layout State
// ---------------------------------------------------------------------------

class LayoutState {
  final List<LayoutPage> pages;
  final int activePageIndex;
  final bool isPerformanceLocked;

  LayoutState({
    required this.pages,
    required this.activePageIndex,
    required this.isPerformanceLocked,
  }) : assert(
         pages.isEmpty ? activePageIndex == 0 : activePageIndex >= 0,
         'Page index cannot be negative',
       ),
       assert(
         pages.isEmpty ? activePageIndex == 0 : activePageIndex < pages.length,
         'Page index out of bounds',
       );

  LayoutState copyWith({
    List<LayoutPage>? pages,
    int? activePageIndex,
    bool? isPerformanceLocked,
  }) {
    return LayoutState(
      pages: pages ?? this.pages,
      activePageIndex: activePageIndex ?? this.activePageIndex,
      isPerformanceLocked: isPerformanceLocked ?? this.isPerformanceLocked,
    );
  }

  LayoutPage? get activePage => pages.isEmpty ? null : pages[activePageIndex];

  LayoutControl? getControlById(String id) {
    for (final page in pages) {
      for (final control in page.controls) {
        if (control.id == id) return control;
      }
    }
    return null;
  }
}

/// Outcome status of stamping a [PageTemplate] onto an existing active page.
enum TemplateStampStatus {
  stamped,
  noActivePage,
  insufficientSpace,

  /// The active page is the DAW mixer, which draws its own layout.
  fixedLayout,
}

/// Result returned by [LayoutStateNotifier.stampTemplateOnActivePage].
class TemplateStampResult {
  final TemplateStampStatus status;
  final int addedCount;
  final int? originX;
  final int? originY;

  const TemplateStampResult._({
    required this.status,
    this.addedCount = 0,
    this.originX,
    this.originY,
  });

  const TemplateStampResult.stamped({
    required int addedCount,
    required int originX,
    required int originY,
  }) : this._(
         status: TemplateStampStatus.stamped,
         addedCount: addedCount,
         originX: originX,
         originY: originY,
       );

  const TemplateStampResult.noActivePage()
    : this._(status: TemplateStampStatus.noActivePage);

  const TemplateStampResult.insufficientSpace()
    : this._(status: TemplateStampStatus.insufficientSpace);

  const TemplateStampResult.fixedLayout()
    : this._(status: TemplateStampStatus.fixedLayout);

  bool get isSuccess => status == TemplateStampStatus.stamped;
}

class LayoutStateNotifier extends Notifier<LayoutState> {
  int _idSequence = 0;

  String _nextUniqueSuffix() {
    _idSequence += 1;
    final timestamp = DateTime.now().millisecondsSinceEpoch;
    final randomSuffix = math.Random().nextInt(1000000);
    return '${timestamp}_${randomSuffix}_$_idSequence';
  }

  @override
  LayoutState build() {
    return LayoutState(
      pages: _buildDefaultPages(),
      activePageIndex: 0,
      isPerformanceLocked: false,
    );
  }

  static List<LayoutPage> _buildDefaultPages() {
    return [
      _buildFaderPage(),
      _buildXyPage(),
      _buildPadsPage(),
      _buildUtilityPage(),
      FactoryPageTemplates.byId(PageTemplateId.mcuMixer8Track).instantiatePage(
        pageId: 'page_mixer_default',
        idSuffix: 'default_mixer',
      ),
    ];
  }

  LayoutPage _buildBlankPage(PageType type, String name) {
    final timestamp = DateTime.now().millisecondsSinceEpoch;
    final randomSuffix = math.Random().nextInt(1000000);
    final pageId = 'page_${timestamp}_$randomSuffix';
    final List<LayoutControl> controls = [];
    int gridColumns = 8;
    int gridRows = 4;

    switch (type) {
      case PageType.fader:
        gridColumns = 8;
        gridRows = 4;
        for (int i = 0; i < 2; i++) {
          controls.add(
            LayoutControl(
              id: 'fader_${timestamp}_${randomSuffix}_$i',
              type: ControlType.fader,
              defaultCc: -1,
              channel: -1,
              customName: 'UNASSIGNED',
              x: i * 4,
              y: 0,
              width: 4,
              height: 4,
            ),
          );
        }
        break;
      case PageType.xyPad:
        gridColumns = 8;
        gridRows = 4;
        controls.add(
          LayoutControl(
            id: 'xy_main_${timestamp}_$randomSuffix',
            type: ControlType.xyPad,
            defaultCc: -1,
            secondaryCc: -1,
            channel: -1,
            invertY: true,
            customName: 'UNASSIGNED',
            x: 0,
            y: 0,
            width: 8,
            height: 4,
          ),
        );
        break;
      case PageType.drumPad:
        gridColumns = 8;
        gridRows = 4;
        for (int i = 0; i < 8; i++) {
          final int col = i % 2;
          final int row = i ~/ 2;
          controls.add(
            LayoutControl(
              id: 'pad_${timestamp}_${randomSuffix}_$i',
              type: ControlType.drumPad,
              defaultCc: -1,
              channel: -1,
              customName: 'UNASSIGNED',
              x: col * 4,
              y: row,
              width: 4,
              height: 1,
            ),
          );
        }
        break;
      case PageType.utility:
        gridColumns = 8;
        gridRows = 6;
        // Encoders
        for (int i = 0; i < 4; i++) {
          final int col = i % 2;
          final int row = i ~/ 2;
          controls.add(
            LayoutControl(
              id: 'encoder_${timestamp}_${randomSuffix}_$i',
              type: ControlType.encoder,
              defaultCc: -1,
              channel: -1,
              customName: 'UNASSIGNED',
              x: col * 4,
              y: row,
              width: 4,
              height: 1,
            ),
          );
        }
        // Toggles
        for (int i = 0; i < 4; i++) {
          final int col = i % 2;
          final int row = i ~/ 2;
          controls.add(
            LayoutControl(
              id: 'toggle_${timestamp}_${randomSuffix}_$i',
              type: ControlType.toggle,
              defaultCc: -1,
              channel: -1,
              customName: 'UNASSIGNED',
              x: col * 4,
              y: 2 + row,
              width: 4,
              height: 1,
            ),
          );
        }
        // Triggers
        for (int i = 0; i < 4; i++) {
          final int col = i % 2;
          final int row = i ~/ 2;
          controls.add(
            LayoutControl(
              id: 'trigger_${timestamp}_${randomSuffix}_$i',
              type: ControlType.trigger,
              defaultCc: -1,
              channel: -1,
              customName: 'UNASSIGNED',
              x: col * 4,
              y: 4 + row,
              width: 4,
              height: 1,
            ),
          );
        }
        break;
    }

    return LayoutPage(
      id: pageId,
      type: type,
      name: name,
      controls: controls,
      gridColumns: gridColumns,
      gridRows: gridRows,
    );
  }

  static LayoutPage _buildFaderPage() {
    return LayoutPage(
      id: 'page_0',
      type: PageType.fader,
      name: 'FADER',
      gridColumns: 8,
      gridRows: 4,
      controls: [
        LayoutControl(
          id: 'fader_0',
          type: ControlType.fader,
          defaultCc: 1,
          channel: 0,
          customName: 'CC1\nDYNAMICS',
          x: 0,
          y: 0,
          width: 4,
          height: 4,
        ),
        LayoutControl(
          id: 'fader_1',
          type: ControlType.fader,
          defaultCc: 11,
          channel: 0,
          customName: 'CC11\nEXPRESSION',
          x: 4,
          y: 0,
          width: 4,
          height: 4,
        ),
      ],
    );
  }

  static LayoutPage _buildXyPage() {
    return LayoutPage(
      id: 'page_1',
      type: PageType.xyPad,
      name: 'XY',
      gridColumns: 8,
      gridRows: 4,
      controls: [
        LayoutControl(
          id: 'xy_main',
          type: ControlType.xyPad,
          defaultCc: 1, // X-axis
          secondaryCc: LayoutControl.defaultXySecondaryCc,
          channel: 0,
          invertY:
              true, // Default to true for standard DAW behavior (bottom=0, top=127)
          customName: 'XY PAD',
          x: 0,
          y: 0,
          width: 8,
          height: 4,
        ),
      ],
    );
  }

  static LayoutPage _buildPadsPage() {
    final names = [
      'KICK 1',
      'SNARE 1',
      'SNARE 2',
      'CLAP',
      'SNARE 3',
      'TOM 1',
      'HAT C',
      'TOM 2',
    ];
    return LayoutPage(
      id: 'page_2',
      type: PageType.drumPad,
      name: 'PADS',
      gridColumns: 8,
      gridRows: 4,
      controls: List.generate(8, (index) {
        final int col = index % 2;
        final int row = index ~/ 2;
        return LayoutControl(
          id: 'pad_$index',
          type: ControlType.drumPad,
          defaultCc: 36 + index,
          channel: 9,
          customName: names[index],
          x: col * 4,
          y: row,
          width: 4,
          height: 1,
        );
      }),
    );
  }

  static LayoutPage _buildUtilityPage() {
    return LayoutPage(
      id: 'page_3',
      type: PageType.utility,
      name: 'UTILITY',
      gridColumns: 8,
      gridRows: 6,
      controls: [
        // Encoders (Row 0 & 1)
        LayoutControl(
          id: 'encoder_0',
          type: ControlType.encoder,
          defaultCc: 24,
          channel: 0,
          customName: 'ENC 1',
          x: 0,
          y: 0,
          width: 4,
          height: 1,
        ),
        LayoutControl(
          id: 'encoder_1',
          type: ControlType.encoder,
          defaultCc: 25,
          channel: 0,
          customName: 'ENC 2',
          x: 4,
          y: 0,
          width: 4,
          height: 1,
        ),
        LayoutControl(
          id: 'encoder_2',
          type: ControlType.encoder,
          defaultCc: 26,
          channel: 0,
          customName: 'ENC 3',
          x: 0,
          y: 1,
          width: 4,
          height: 1,
        ),
        LayoutControl(
          id: 'encoder_3',
          type: ControlType.encoder,
          defaultCc: 27,
          channel: 0,
          customName: 'ENC 4',
          x: 4,
          y: 1,
          width: 4,
          height: 1,
        ),
        // Toggle Buttons (Row 2 & 3)
        LayoutControl(
          id: 'toggle_0',
          type: ControlType.toggle,
          defaultCc: 24,
          channel: 0,
          customName: 'TOGGLE 1',
          x: 0,
          y: 2,
          width: 4,
          height: 1,
        ),
        LayoutControl(
          id: 'toggle_1',
          type: ControlType.toggle,
          defaultCc: 25,
          channel: 0,
          customName: 'TOGGLE 2',
          x: 4,
          y: 2,
          width: 4,
          height: 1,
        ),
        LayoutControl(
          id: 'toggle_2',
          type: ControlType.toggle,
          defaultCc: 26,
          channel: 0,
          customName: 'TOGGLE 3',
          x: 0,
          y: 3,
          width: 4,
          height: 1,
        ),
        LayoutControl(
          id: 'toggle_3',
          type: ControlType.toggle,
          defaultCc: 27,
          channel: 0,
          customName: 'TOGGLE 4',
          x: 4,
          y: 3,
          width: 4,
          height: 1,
        ),
        // Trigger Buttons (Row 4 & 5)
        LayoutControl(
          id: 'trigger_0',
          type: ControlType.trigger,
          defaultCc: 28,
          channel: 0,
          customName: 'TRIG 1',
          x: 0,
          y: 4,
          width: 4,
          height: 1,
        ),
        LayoutControl(
          id: 'trigger_1',
          type: ControlType.trigger,
          defaultCc: 29,
          channel: 0,
          customName: 'TRIG 2',
          x: 4,
          y: 4,
          width: 4,
          height: 1,
        ),
        LayoutControl(
          id: 'trigger_2',
          type: ControlType.trigger,
          defaultCc: 30,
          channel: 0,
          customName: 'TRIG 3',
          x: 0,
          y: 5,
          width: 4,
          height: 1,
        ),
        LayoutControl(
          id: 'trigger_3',
          type: ControlType.trigger,
          defaultCc: 31,
          channel: 0,
          customName: 'TRIG 4',
          x: 4,
          y: 5,
          width: 4,
          height: 1,
        ),
      ],
    );
  }

  void togglePerformanceLock() {
    state = state.copyWith(isPerformanceLocked: !state.isPerformanceLocked);
  }

  void setPageIndex(int index) {
    state = state.copyWith(activePageIndex: index);
  }

  void updateControlLabel(String controlId, String label) {
    final updatedPages = state.pages.map((page) {
      final updatedControls = page.controls.map((control) {
        if (control.id == controlId) {
          return control.copyWith(customName: label);
        }
        return control;
      }).toList();
      return page.copyWith(controls: updatedControls);
    }).toList();
    state = state.copyWith(pages: updatedPages);
  }

  void overwriteActivePage(LayoutPage newPage) {
    if (state.pages.isEmpty) return;
    final updatedPages = [...state.pages];
    updatedPages[state.activePageIndex] = newPage;
    state = state.copyWith(pages: updatedPages);
  }

  void overwriteAllPages(List<LayoutPage> pages) {
    if (pages.isEmpty) return;
    state = state.copyWith(pages: pages, activePageIndex: 0);
  }

  void updateControl(
    String controlId, {
    int? channel,
    int? identifier,
    String? name,
    int? secondaryIdentifier,
    bool? invertX,
    bool? invertY,
  }) {
    final updatedPages = state.pages.map((page) {
      final updatedControls = page.controls.map((control) {
        if (control.id == controlId) {
          return control.copyWith(
            channel: channel,
            defaultCc: identifier,
            customName: name,
            secondaryCc: secondaryIdentifier,
            invertX: invertX,
            invertY: invertY,
          );
        }
        return control;
      }).toList();
      return page.copyWith(controls: updatedControls);
    }).toList();
    state = state.copyWith(pages: updatedPages);
  }

  /// Saves a typed assignment and its editor settings in one state update.
  void updateControlActions(
    String controlId, {
    required ActionPayload? payload,
    ActionPayload? secondaryPayload,
    bool clearSecondary = false,
    String? name,
    bool? invertX,
    bool? invertY,
    WidgetStyle? style,
    bool clearStyle = false,
    int? latchDurationMs,
  }) {
    _editControl(
      controlId,
      (control) => control.withActions(
        payload: payload,
        secondaryPayload: secondaryPayload,
        clearSecondary: clearSecondary,
        customName: name,
        invertX: invertX,
        invertY: invertY,
        style: style,
        clearStyle: clearStyle,
        latchDurationMs: latchDurationMs,
      ),
    );
  }

  void _editControl(
    String controlId,
    LayoutControl Function(LayoutControl) edit,
  ) {
    final pages = state.pages;
    List<LayoutPage>? updatedPages;
    for (var pageIndex = 0; pageIndex < pages.length; pageIndex++) {
      final page = pages[pageIndex];
      final controls = page.controls;
      List<LayoutControl>? updatedControls;
      for (var index = 0; index < controls.length; index++) {
        final control = controls[index];
        if (control.id != controlId) continue;
        final updated = edit(control);
        if (updated == control) continue;
        (updatedControls ??= [...controls])[index] = updated;
      }
      if (updatedControls != null) {
        (updatedPages ??= [...pages])[pageIndex] = page.copyWith(
          controls: updatedControls,
        );
      }
    }
    if (updatedPages != null) state = state.copyWith(pages: updatedPages);
  }

  void resetControl(String controlId) {
    final defaultPages = _buildDefaultPages();
    LayoutControl? defaultControl;
    int pageIdx = -1;
    int controlIdx = -1;

    for (int p = 0; p < defaultPages.length; p++) {
      final idx = defaultPages[p].controls.indexWhere((c) => c.id == controlId);
      if (idx != -1) {
        defaultControl = defaultPages[p].controls[idx];
        pageIdx = p;
        controlIdx = idx;
        break;
      }
    }

    if (defaultControl == null) return;

    final updatedPages = [...state.pages];
    final updatedControls = [...updatedPages[pageIdx].controls];
    updatedControls[controlIdx] = defaultControl;
    updatedPages[pageIdx] = updatedPages[pageIdx].copyWith(
      controls: updatedControls,
    );
    state = state.copyWith(pages: updatedPages);
  }

  void resetPage(String pageId) {
    final pageIndex = state.pages.indexWhere((p) => p.id == pageId);
    if (pageIndex == -1) return;

    LayoutPage defaultPage;
    if (pageId == 'page_0') {
      defaultPage = _buildFaderPage();
    } else if (pageId == 'page_1') {
      defaultPage = _buildXyPage();
    } else if (pageId == 'page_2') {
      defaultPage = _buildPadsPage();
    } else if (pageId == 'page_3') {
      defaultPage = _buildUtilityPage();
    } else {
      // For custom pages, reset is equivalent to clear
      clearPage(pageId);
      return;
    }

    final updatedPages = [...state.pages];
    updatedPages[pageIndex] = defaultPage;
    state = state.copyWith(pages: updatedPages);
  }

  void updatePageGridAndName(
    String pageId, {
    String? name,
    int? gridColumns,
    int? gridRows,
  }) {
    final pageIndex = state.pages.indexWhere((p) => p.id == pageId);
    if (pageIndex == -1) return;

    final page = state.pages[pageIndex];
    final int newCols = gridColumns ?? page.gridColumns;
    final int newRows = gridRows ?? page.gridRows;

    // Adjust controls to fit within the new grid dimensions
    final updatedControls = page.controls.map((control) {
      int newWidth = math.min(newCols, control.width);
      int newHeight = math.min(newRows, control.height);
      int newX = math.max(0, math.min(newCols - newWidth, control.x));
      int newY = math.max(0, math.min(newRows - newHeight, control.y));
      return control.copyWith(
        x: newX,
        y: newY,
        width: newWidth,
        height: newHeight,
      );
    }).toList();

    final updatedPages = [...state.pages];
    updatedPages[pageIndex] = page.copyWith(
      name: name ?? page.name,
      gridColumns: newCols,
      gridRows: newRows,
      controls: updatedControls,
    );
    state = state.copyWith(pages: updatedPages);
  }

  int _getMinWidth(ControlType type) {
    switch (type) {
      case ControlType.fader:
        return 2;
      case ControlType.xyPad:
        return 4;
      default:
        return 1;
    }
  }

  int _getMinHeight(ControlType type) {
    switch (type) {
      case ControlType.fader:
        return 2;
      case ControlType.xyPad:
        return 2;
      default:
        return 1;
    }
  }

  void updateControlSpatialData(
    String pageId,
    String controlId, {
    int? x,
    int? y,
    int? width,
    int? height,
  }) {
    final pageIndex = state.pages.indexWhere((p) => p.id == pageId);
    if (pageIndex == -1) return;

    final page = state.pages[pageIndex];
    final controlIndex = page.controls.indexWhere((c) => c.id == controlId);
    if (controlIndex == -1) return;

    final control = page.controls[controlIndex];

    int newX = control.x;
    int newY = control.y;
    int newWidth = control.width;
    int newHeight = control.height;

    final bool isResizing = width != null || height != null;

    if (isResizing) {
      newWidth = width ?? control.width;
      newHeight = height ?? control.height;

      // Apply minimum size thresholds
      final int minW = _getMinWidth(control.type);
      final int minH = _getMinHeight(control.type);
      newWidth = math.max(minW, newWidth);
      newHeight = math.max(minH, newHeight);

      // Max size is page grid dimensions
      newWidth = math.min(page.gridColumns, newWidth);
      newHeight = math.min(page.gridRows, newHeight);

      // Clamp to remaining space to the right/bottom (anchoring top-left x, y)
      newWidth = math.min(page.gridColumns - control.x, newWidth);
      newHeight = math.min(page.gridRows - control.y, newHeight);
    } else {
      // Action: Move/Drag
      newX = x ?? control.x;
      newY = y ?? control.y;

      // Clamp coordinates to grid boundaries while preserving width/height
      newX = math.max(0, math.min(page.gridColumns - newWidth, newX));
      newY = math.max(0, math.min(page.gridRows - newHeight, newY));
    }

    // Collision & neighbor resolution state
    final Map<String, LayoutControl> updatedNeighbors = {};

    // Helper for horizontal push-and-shrink during resize
    bool pushResizeHorizontal(
      int startX,
      int endX,
      int y1,
      int y2,
      Set<String> activeIds,
    ) {
      for (final neighbor in page.controls) {
        if (neighbor.id == controlId || activeIds.contains(neighbor.id)) {
          continue;
        }

        final current = updatedNeighbors[neighbor.id] ?? neighbor;

        final bool verticalOverlap =
            math.max(y1, current.y) < math.min(y2, current.y + current.height);
        if (!verticalOverlap) continue;

        // Check if neighbor was touching the resized control's right edge originally,
        // or if it falls within the newly expanded region [startX, endX)
        final bool isAdjacent = neighbor.x == control.x + control.width;
        final bool isOverlapped = current.x >= startX && current.x < endX;

        if (isAdjacent || isOverlapped) {
          int neighborNewX = endX;
          int neighborNewWidth = (neighbor.x + neighbor.width) - endX;

          final int minNeighborW = _getMinWidth(neighbor.type);
          if (neighborNewWidth < minNeighborW) {
            neighborNewWidth = minNeighborW;
          }

          if (neighborNewX + neighborNewWidth > page.gridColumns) {
            return false;
          }

          updatedNeighbors[neighbor.id] = current.copyWith(
            x: neighborNewX,
            width: neighborNewWidth,
          );

          final nextActive = {...activeIds, neighbor.id};
          if (!pushResizeHorizontal(
            neighborNewX,
            neighborNewX + neighborNewWidth,
            current.y,
            current.y + current.height,
            nextActive,
          )) {
            return false;
          }
        }
      }
      return true;
    }

    // Helper for vertical push-and-shrink during resize
    bool pushResizeVertical(
      int startY,
      int endY,
      int x1,
      int x2,
      Set<String> activeIds,
    ) {
      for (final neighbor in page.controls) {
        if (neighbor.id == controlId || activeIds.contains(neighbor.id)) {
          continue;
        }

        final current = updatedNeighbors[neighbor.id] ?? neighbor;

        final bool horizontalOverlap =
            math.max(x1, current.x) < math.min(x2, current.x + current.width);
        if (!horizontalOverlap) continue;

        // Check if neighbor was touching the resized control's bottom edge originally,
        // or if it falls within the newly expanded region [startY, endY)
        final bool isAdjacent = neighbor.y == control.y + control.height;
        final bool isOverlapped = current.y >= startY && current.y < endY;

        if (isAdjacent || isOverlapped) {
          int neighborNewY = endY;
          int neighborNewHeight = (neighbor.y + neighbor.height) - endY;

          final int minNeighborH = _getMinHeight(neighbor.type);
          if (neighborNewHeight < minNeighborH) {
            neighborNewHeight = minNeighborH;
          }

          if (neighborNewY + neighborNewHeight > page.gridRows) {
            return false;
          }

          updatedNeighbors[neighbor.id] = current.copyWith(
            y: neighborNewY,
            height: neighborNewHeight,
          );

          final nextActive = {...activeIds, neighbor.id};
          if (!pushResizeVertical(
            neighborNewY,
            neighborNewY + neighborNewHeight,
            current.x,
            current.x + current.width,
            nextActive,
          )) {
            return false;
          }
        }
      }
      return true;
    }

    // Helper for horizontal push during move/drag (dimensions preserved)
    bool pushMoveHorizontal(
      int startX,
      int endX,
      int y1,
      int y2,
      Set<String> activeIds,
      bool movingRight,
    ) {
      for (final neighbor in page.controls) {
        if (neighbor.id == controlId || activeIds.contains(neighbor.id)) {
          continue;
        }

        final current = updatedNeighbors[neighbor.id] ?? neighbor;

        final bool verticalOverlap =
            math.max(y1, current.y) < math.min(y2, current.y + current.height);
        if (!verticalOverlap) continue;

        if (movingRight) {
          if (current.x >= startX && current.x < endX) {
            int neighborNewX = endX;
            if (neighborNewX + current.width > page.gridColumns) {
              return false;
            }
            updatedNeighbors[neighbor.id] = current.copyWith(x: neighborNewX);
            final nextActive = {...activeIds, neighbor.id};
            if (!pushMoveHorizontal(
              neighborNewX,
              neighborNewX + current.width,
              current.y,
              current.y + current.height,
              nextActive,
              movingRight,
            )) {
              return false;
            }
          }
        } else {
          // Moving left
          if (current.x + current.width > startX && current.x <= endX) {
            int neighborNewX = startX - current.width;
            if (neighborNewX < 0) {
              return false;
            }
            updatedNeighbors[neighbor.id] = current.copyWith(x: neighborNewX);
            final nextActive = {...activeIds, neighbor.id};
            if (!pushMoveHorizontal(
              neighborNewX,
              neighborNewX + current.width,
              current.y,
              current.y + current.height,
              nextActive,
              movingRight,
            )) {
              return false;
            }
          }
        }
      }
      return true;
    }

    // Helper for vertical push during move/drag (dimensions preserved)
    bool pushMoveVertical(
      int startY,
      int endY,
      int x1,
      int x2,
      Set<String> activeIds,
      bool movingDown,
    ) {
      for (final neighbor in page.controls) {
        if (neighbor.id == controlId || activeIds.contains(neighbor.id)) {
          continue;
        }

        final current = updatedNeighbors[neighbor.id] ?? neighbor;

        final bool horizontalOverlap =
            math.max(x1, current.x) < math.min(x2, current.x + current.width);
        if (!horizontalOverlap) continue;

        if (movingDown) {
          if (current.y >= startY && current.y < endY) {
            int neighborNewY = endY;
            if (neighborNewY + current.height > page.gridRows) {
              return false;
            }
            updatedNeighbors[neighbor.id] = current.copyWith(y: neighborNewY);
            final nextActive = {...activeIds, neighbor.id};
            if (!pushMoveVertical(
              neighborNewY,
              neighborNewY + current.height,
              current.x,
              current.x + current.width,
              nextActive,
              movingDown,
            )) {
              return false;
            }
          }
        } else {
          // Moving up
          if (current.y + current.height > startY && current.y <= endY) {
            int neighborNewY = startY - current.height;
            if (neighborNewY < 0) {
              return false;
            }
            updatedNeighbors[neighbor.id] = current.copyWith(y: neighborNewY);
            final nextActive = {...activeIds, neighbor.id};
            if (!pushMoveVertical(
              neighborNewY,
              neighborNewY + current.height,
              current.x,
              current.x + current.width,
              nextActive,
              movingDown,
            )) {
              return false;
            }
          }
        }
      }
      return true;
    }

    // Run propagation checks depending on action (resize vs move)
    if (width != null || height != null) {
      // Action: Resize
      if (width != null && newWidth != control.width) {
        if (!pushResizeHorizontal(
          newX,
          newX + newWidth,
          newY,
          newY + newHeight,
          {controlId},
        )) {
          return; // Reject if constraint failed
        }
      }
      if (height != null && newHeight != control.height) {
        if (!pushResizeVertical(newY, newY + newHeight, newX, newX + newWidth, {
          controlId,
        })) {
          return; // Reject if constraint failed
        }
      }
    } else if (x != null || y != null) {
      // Action: Move/Drag
      if (x != null && newX != control.x) {
        final bool movingRight = newX > control.x;
        final int startLimit = movingRight ? control.x : newX;
        final int endLimit = movingRight
            ? newX + control.width
            : control.x + control.width;
        if (!pushMoveHorizontal(
          startLimit,
          endLimit,
          newY,
          newY + control.height,
          {controlId},
          movingRight,
        )) {
          return; // Reject if constraint failed
        }
      }
      if (y != null && newY != control.y) {
        final bool movingDown = newY > control.y;
        final int startLimit = movingDown ? control.y : newY;
        final int endLimit = movingDown
            ? newY + control.height
            : control.y + control.height;
        if (!pushMoveVertical(
          startLimit,
          endLimit,
          newX,
          newX + control.width,
          {controlId},
          movingDown,
        )) {
          return; // Reject if constraint failed
        }
      }
    }

    final updatedControl = control.copyWith(
      x: newX,
      y: newY,
      width: newWidth,
      height: newHeight,
    );

    final updatedControls = page.controls.map((c) {
      if (c.id == controlId) return updatedControl;
      return updatedNeighbors[c.id] ?? c;
    }).toList();

    final updatedPages = [...state.pages];
    updatedPages[pageIndex] = page.copyWith(controls: updatedControls);

    state = state.copyWith(pages: updatedPages);
  }

  /// Returns `false` when there is no page or its layout is fixed.
  bool addControlToActivePage(ControlType type, {int? x, int? y}) {
    if (state.pages.isEmpty) return false;

    final pageIndex = state.activePageIndex;
    final page = state.pages[pageIndex];
    if (page.isDawMixer) return false;

    int defaultWidth = 1;
    int defaultHeight = 1;

    switch (type) {
      case ControlType.fader:
        defaultWidth = 2;
        defaultHeight = 3;
        break;
      case ControlType.xyPad:
        defaultWidth = 4;
        defaultHeight = 2;
        break;
      case ControlType.drumPad:
      case ControlType.aftertouchPad:
      case ControlType.latchPad:
      case ControlType.encoder:
      case ControlType.trigger:
      case ControlType.toggle:
        defaultWidth = 1;
        defaultHeight = 1;
        break;
    }

    int startX = x ?? 0;
    int startY = y ?? 0;

    // Find the first available empty grid cell if x and y are not provided
    if (x == null || y == null) {
      bool found = false;
      for (int r = 0; r <= page.gridRows - defaultHeight && !found; r++) {
        for (int c = 0; c <= page.gridColumns - defaultWidth && !found; c++) {
          bool overlaps = false;
          for (final control in page.controls) {
            // Check intersection
            if (c < control.x + control.width &&
                c + defaultWidth > control.x &&
                r < control.y + control.height &&
                r + defaultHeight > control.y) {
              overlaps = true;
              break;
            }
          }
          if (!overlaps) {
            startX = c;
            startY = r;
            found = true;
          }
        }
      }

      // If no space is found, just overlap at 0,0 (or clamp it)
      if (!found) {
        startX = 0;
        startY = 0;
      }
    }

    // Clamp coordinates to grid boundaries while taking width/height into account
    startX = math.max(0, math.min(page.gridColumns - defaultWidth, startX));
    startY = math.max(0, math.min(page.gridRows - defaultHeight, startY));

    final newControl = LayoutControl(
      id: '${type.name}_${DateTime.now().millisecondsSinceEpoch}',
      type: type,
      defaultCc: -1,
      channel: -1,
      x: startX,
      y: startY,
      width: defaultWidth,
      height: defaultHeight,
    );

    final updatedControls = [...page.controls, newControl];
    final updatedPages = [...state.pages];
    updatedPages[pageIndex] = page.copyWith(controls: updatedControls);

    state = state.copyWith(pages: updatedPages);
    return true;
  }

  void clearPage(String pageId) {
    final pageIndex = state.pages.indexWhere((p) => p.id == pageId);
    if (pageIndex == -1) return;
    final page = state.pages[pageIndex];
    final updatedControls = page.controls.map(_clearControlActions).toList();

    final updatedPages = [...state.pages];
    updatedPages[pageIndex] = page.copyWith(controls: updatedControls);
    state = state.copyWith(pages: updatedPages);
  }

  void clearControl(String controlId) {
    _editControl(controlId, _clearControlActions);
  }

  static LayoutControl _clearControlActions(LayoutControl control) =>
      control.withActions(
        payload: null,
        clearSecondary: true,
        customName: 'Unassigned',
        invertX: false,
        invertY: false,
      );

  LayoutControl? deleteControl(String pageId, String controlId) {
    final pageIndex = state.pages.indexWhere((p) => p.id == pageId);
    if (pageIndex == -1) return null;

    final page = state.pages[pageIndex];
    final control = page.controls.firstWhereOrNull((c) => c.id == controlId);
    if (control == null) return null;

    final updatedControls = page.controls
        .where((c) => c.id != controlId)
        .toList();

    final updatedPages = [...state.pages];
    updatedPages[pageIndex] = page.copyWith(controls: updatedControls);

    state = state.copyWith(pages: updatedPages);
    return control;
  }

  void restoreControl(String pageId, LayoutControl control) {
    final pageIndex = state.pages.indexWhere((p) => p.id == pageId);
    if (pageIndex == -1) return;

    final page = state.pages[pageIndex];

    // Avoid duplicates if it's already there
    if (page.controls.any((c) => c.id == control.id)) return;

    final updatedControls = [...page.controls, control];

    final updatedPages = [...state.pages];
    updatedPages[pageIndex] = page.copyWith(controls: updatedControls);

    state = state.copyWith(pages: updatedPages);
  }

  static bool _rectanglesOverlap(
    int ax,
    int ay,
    int aw,
    int ah,
    LayoutControl b,
  ) {
    return ax < b.x + b.width &&
        ax + aw > b.x &&
        ay < b.y + b.height &&
        ay + ah > b.y;
  }

  /// Checks whether [template] fits inside [page] at ([originX], [originY])
  /// without overlapping any existing controls.
  static bool canStampTemplate(
    LayoutPage page,
    PageTemplate template, {
    required int originX,
    required int originY,
  }) {
    if (!template.isValid || originX < 0 || originY < 0) return false;
    for (final spec in template.controls) {
      final sx = spec.x + originX;
      final sy = spec.y + originY;
      if (sx < 0 ||
          sy < 0 ||
          sx + spec.width > page.gridColumns ||
          sy + spec.height > page.gridRows) {
        return false;
      }
      for (final existing in page.controls) {
        if (_rectanglesOverlap(sx, sy, spec.width, spec.height, existing)) {
          return false;
        }
      }
    }
    return true;
  }

  void addPage(PageType type, String name) {
    final newPage = _buildBlankPage(type, name);
    final updatedPages = [...state.pages, newPage];
    state = state.copyWith(
      pages: updatedPages,
      activePageIndex: updatedPages.length - 1,
    );
  }

  /// Appends a new page instantiated from [template] and selects it.
  LayoutPage addPageFromTemplate(PageTemplate template, {String? customName}) {
    final suffix = _nextUniqueSuffix();
    final newPage = template.instantiatePage(
      pageId: 'page_$suffix',
      idSuffix: suffix,
      customName: customName,
    );
    final updatedPages = [...state.pages, newPage];
    state = state.copyWith(
      pages: updatedPages,
      activePageIndex: updatedPages.length - 1,
    );
    return newPage;
  }

  /// Stamps [template] controls onto the active page without colliding with
  /// existing controls.
  ///
  /// When [originX] and [originY] are provided, validates that exact origin;
  /// otherwise scans top-to-bottom, left-to-right for the first open slot.
  TemplateStampResult stampTemplateOnActivePage(
    PageTemplate template, {
    int? originX,
    int? originY,
  }) {
    if (state.pages.isEmpty) {
      return const TemplateStampResult.noActivePage();
    }

    final pageIndex = state.activePageIndex;
    final page = state.pages[pageIndex];
    if (page.isDawMixer) return const TemplateStampResult.fixedLayout();

    int? resolvedX;
    int? resolvedY;

    if (originX != null && originY != null) {
      if (canStampTemplate(
        page,
        template,
        originX: originX,
        originY: originY,
      )) {
        resolvedX = originX;
        resolvedY = originY;
      }
    } else if (template.isValid) {
      final maxRow = page.gridRows - template.boundingHeight;
      final maxCol = page.gridColumns - template.boundingWidth;
      for (var r = 0; r <= maxRow && resolvedX == null; r++) {
        for (var c = 0; c <= maxCol; c++) {
          if (canStampTemplate(page, template, originX: c, originY: r)) {
            resolvedX = c;
            resolvedY = r;
            break;
          }
        }
      }
    }

    if (resolvedX == null || resolvedY == null) {
      return const TemplateStampResult.insufficientSpace();
    }

    final suffix = _nextUniqueSuffix();
    final stampedControls = template.instantiateControls(
      idSuffix: suffix,
      xOffset: resolvedX,
      yOffset: resolvedY,
    );
    final updatedPages = [...state.pages];
    updatedPages[pageIndex] = page.copyWith(
      controls: [...page.controls, ...stampedControls],
    );
    state = state.copyWith(pages: updatedPages);

    return TemplateStampResult.stamped(
      addedCount: stampedControls.length,
      originX: resolvedX,
      originY: resolvedY,
    );
  }

  LayoutPage? removePage(int index) {
    if (index < 0 || index >= state.pages.length) return null;

    final updatedPages = [...state.pages];
    final removedPage = updatedPages.removeAt(index);

    int newActiveIndex = 0;
    if (updatedPages.isNotEmpty) {
      if (state.activePageIndex == index) {
        newActiveIndex = (index >= updatedPages.length)
            ? updatedPages.length - 1
            : index;
      } else if (state.activePageIndex > index) {
        newActiveIndex = state.activePageIndex - 1;
      } else {
        newActiveIndex = state.activePageIndex;
      }
    }

    state = state.copyWith(
      pages: updatedPages,
      activePageIndex: newActiveIndex,
    );

    return removedPage;
  }

  void restorePage(int index, LayoutPage page) {
    final updatedPages = [...state.pages];

    // Clamp the index safely
    int safeIndex = index;
    if (safeIndex < 0) safeIndex = 0;
    if (safeIndex > updatedPages.length) safeIndex = updatedPages.length;

    updatedPages.insert(safeIndex, page);

    // Set activePageIndex to the newly restored index for immediate visual feedback
    state = state.copyWith(pages: updatedPages, activePageIndex: safeIndex);
  }

  void reorderPages(int oldIndex, int newIndex) {
    if (oldIndex < 0 || oldIndex >= state.pages.length) return;
    if (newIndex < 0 || newIndex >= state.pages.length) return;

    // If the item was dropped back to its original position, do nothing.
    if (oldIndex == newIndex) return;

    final updatedPages = [...state.pages];
    final page = updatedPages.removeAt(oldIndex);
    updatedPages.insert(newIndex, page);

    int newActiveIndex = state.activePageIndex;
    if (state.activePageIndex == oldIndex) {
      newActiveIndex = newIndex;
    } else if (state.activePageIndex > oldIndex &&
        state.activePageIndex <= newIndex) {
      newActiveIndex = state.activePageIndex - 1;
    } else if (state.activePageIndex < oldIndex &&
        state.activePageIndex >= newIndex) {
      newActiveIndex = state.activePageIndex + 1;
    }

    state = state.copyWith(
      pages: updatedPages,
      activePageIndex: newActiveIndex,
    );
  }

  void applyDrumPreset(String pageId, String preset) {
    final pageIndex = state.pages.indexWhere((p) => p.id == pageId);
    if (pageIndex == -1) return;

    final existingPage = state.pages[pageIndex];
    final updatedControls = [...existingPage.controls];

    if (preset == 'MPC') {
      final notes = [37, 36, 42, 82, 40, 38, 46, 44];
      final names = [
        'SIDE STICK',
        'KICK',
        'HI-HAT C',
        'SHAKER',
        'SNARE 2',
        'SNARE 1',
        'HI-HAT O',
        'HI-HAT P',
      ];
      for (int i = 0; i < updatedControls.length && i < notes.length; i++) {
        updatedControls[i] = updatedControls[i].copyWith(
          defaultCc: notes[i],
          customName: names[i],
        );
      }
    } else if (preset == 'Ableton') {
      final notes = [36, 37, 38, 39, 40, 41, 42, 43];
      final names = [
        'KICK 1',
        'SNARE 1',
        'SNARE 2',
        'CLAP',
        'SNARE 3',
        'TOM 1',
        'HAT C',
        'TOM 2',
      ];
      for (int i = 0; i < updatedControls.length && i < notes.length; i++) {
        updatedControls[i] = updatedControls[i].copyWith(
          defaultCc: notes[i],
          customName: names[i],
        );
      }
    }

    final updatedPages = [...state.pages];
    updatedPages[pageIndex] = existingPage.copyWith(controls: updatedControls);
    state = state.copyWith(pages: updatedPages);
  }

  void resetToDefault() {
    state = LayoutState(
      pages: _buildDefaultPages(),
      activePageIndex: 0,
      isPerformanceLocked: false,
    );
  }
}

final layoutStateProvider = NotifierProvider<LayoutStateNotifier, LayoutState>(
  LayoutStateNotifier.new,
);
