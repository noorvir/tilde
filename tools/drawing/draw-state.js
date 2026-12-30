// Draw-layer state shared across draw-*.js (tool, hover-editing, hover pill, and press state).
// Wireframe-specific mode and selection state lives in tools/drawing/wireframe/.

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
  untakenShapeCount: 0,
  isSettling: false,
};

export const hoveredDrawId = () => (drawState.hover.kind === "hovering" ? drawState.hover.id : null);
export const isHoveringDraw = () => drawState.hover.kind === "hovering";
export const isHoverEditingDraw = () => drawState.hover.kind === "hovering" && drawState.hover.switchedTool;
export const isPressed = () => drawState.press.kind === "active";
export const isNoToolDragging = () => drawState.press.kind === "noToolDrag" || (drawState.press.kind === "active" && drawState.press.noTool);
export const activeChipId = () => (drawState.chip.kind === "hidden" ? null : drawState.chip.id);
