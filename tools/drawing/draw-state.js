// Canonical state for Draw mode. Every cross-module state machine lives here as an
// explicit tagged object so hover editing, the hover pill, and pointer presses cannot drift.

export const drawState = {
  drawingTool: "arrow",
  drawColor: "#2F76FF",
  // Shapes being edited while their comment box is open, or null.
  editing: null,
  // Click-started arrow waiting for its second click: { id, sceneBefore } | null.
  clickArrow: null,
  // Explicitly selected untaken Draw shapes, restored when hover leaves another shape.
  committedSelectedIds: {},
  // { kind: "idle" } | { kind: "hovering", id: string, switchedTool: boolean }
  hover: { kind: "idle" },
  // { kind: "hidden" } | { kind: "shown", id: string, over: boolean } | { kind: "hiding", id: string, timer: number }
  chip: { kind: "hidden" },
  // { kind: "idle" } | { kind: "noToolDrag" } | { kind: "active", at, idsAtPress, sceneBefore, onShape, noTool }
  press: { kind: "idle" },
  lastPointer: null,
  hasGroup: false,
  hasWireframeGroup: false,
  isSettling: false,
};

export const hoveredDrawId = () => (drawState.hover.kind === "hovering" ? drawState.hover.id : null);
export const isHoveringDraw = () => drawState.hover.kind === "hovering";
export const isHoverEditingDraw = () => drawState.hover.kind === "hovering" && drawState.hover.switchedTool;
export const isPressed = () => drawState.press.kind === "active";
export const isNoToolDragging = () => drawState.press.kind === "noToolDrag" || (drawState.press.kind === "active" && drawState.press.noTool);
export const activeChipId = () => (drawState.chip.kind === "hidden" ? null : drawState.chip.id);
