// Draw hover-editing state machine and dashed selection outline layer.

import { flushSync } from "react-dom";
import { isSelectMode, setMoveCursor } from "./cursor.js";
import { cancelDrawChipHide, hideDrawChip, refreshDrawChip, scheduleDrawChipHide, selectedDrawShape, showDrawChip } from "./draw-chip.js";
import { hitDrawAt, outlineOf } from "./draw-geometry.js";
import { activeChipId, drawState, hoveredDrawId, isHoverEditingDraw, isPressed } from "./draw-state.js";
import { api, changeElements, live, taken } from "./scene.js";
import { wireframeTool } from "./wireframe/mode.js";
import { isOverComponent } from "./wireframe/pointer.js";

export function lockNonDrawElements() {
  const toLock = live().filter((element) => (element.customData?.tildeWireframe || taken.has(element.id)) && !element.locked).map((element) => element.id);
  if (toLock.length) changeElements(toLock, () => ({ locked: true }));
}

export function unlockAllElements() {
  const toUnlock = live().filter((element) => element.locked).map((element) => element.id);
  if (toUnlock.length) changeElements(toUnlock, () => ({ locked: false }));
}

export function liveCommittedSelectedIds() {
  const alive = new Set(live().filter((element) => !taken.has(element.id) && !element.customData?.tildeWireframe).map((element) => element.id));
  return Object.fromEntries(Object.keys(drawState.committedSelectedIds).filter((id) => alive.has(id)).map((id) => [id, true]));
}

export function linearEditorFor(selectedIds) {
  const ids = Object.keys(selectedIds);
  if (ids.length !== 1) return null;
  const element = live().find((candidate) => candidate.id === ids[0]);
  return element?.type === "arrow" ? new globalThis.TildeLinearElementEditor(element) : null;
}

export function restoreActiveDrawTool() {
  api.setActiveTool({ type: wireframeTool ? "rectangle" : drawState.drawingTool, locked: true });
}

function runSync(sync, fn) {
  if (sync) flushSync(fn);
  else fn();
}

export function enterDrawHover(element, sync = false) {
  const wasSwitched = isHoverEditingDraw();
  const needsToolSwitch = !isSelectMode && !wasSwitched;
  const committed = isSelectMode ? liveCommittedSelectedIds() : {};
  const keepMulti = isSelectMode && Boolean(committed[element.id]) && Object.keys(committed).length > 1;
  const selectedElementIds = keepMulti ? committed : { [element.id]: true };
  const currentSelected = api.getAppState().selectedElementIds ?? {};
  const selectionMatches = Object.keys(selectedElementIds).length === Object.keys(currentSelected).length
    && Object.keys(selectedElementIds).every((id) => Boolean(currentSelected[id]));
  const needsSelection = hoveredDrawId() !== element.id || !selectionMatches;
  drawState.hover = { kind: "hovering", id: element.id, switchedTool: wasSwitched || needsToolSwitch };
  if (needsToolSwitch) {
    lockNonDrawElements();
  }
  if (isSelectMode) setMoveCursor("");
  const selectedLinearElement = keepMulti ? null : (element.type === "arrow" ? new globalThis.TildeLinearElementEditor(element) : null);
  runSync(sync, () => {
    if (needsToolSwitch) api.setActiveTool({ type: "selection" });
    if (needsToolSwitch || needsSelection) {
      api.updateScene({ appState: { selectedElementIds, selectedLinearElement }, captureUpdate: "NEVER" });
    }
  });
  if (!isPressed()) {
    cancelDrawChipHide();
    showDrawChip(element);
  }
}

export function exitDrawHover(sync = false, clearCommitted = false) {
  const previous = drawState.hover;
  drawState.hover = { kind: "idle" };
  if (clearCommitted) {
    drawState.committedSelectedIds = {};
    hideDrawChip();
  } else if (previous.kind === "hovering") {
    scheduleDrawChipHide();
  }
  if (previous.kind === "idle") return;
  const nextSelected = clearCommitted ? {} : liveCommittedSelectedIds();
  if (previous.switchedTool && !drawState.editing && !isSelectMode) unlockAllElements();
  if (isSelectMode && !isOverComponent) setMoveCursor("default");
  const nextLinear = isSelectMode ? linearEditorFor(nextSelected) : null;
  runSync(sync, () => {
    if (previous.switchedTool && !drawState.editing && !isSelectMode) {
      restoreActiveDrawTool();
    }
    api.updateScene({ appState: { selectedElementIds: nextSelected, selectedLinearElement: nextLinear }, captureUpdate: "NEVER" });
  });
}

// Resets Draw's local hover, hover-pill, and optionally committed selection state without
// rewriting Excalidraw's tool (for callers that immediately apply their own tool/scene update).
export function resetDrawHoverState({ clearCommitted = true } = {}) {
  const wasHoverEditing = isHoverEditingDraw();
  hideDrawChip();
  drawState.hover = { kind: "idle" };
  if (clearCommitted) drawState.committedSelectedIds = {};
  return wasHoverEditing;
}

export function clearDrawHover(clearCommitted = false) {
  hideDrawChip();
  exitDrawHover(false, clearCommitted);
}

export function exitDrawHoverSync() {
  hideDrawChip();
  exitDrawHover(true, false);
}

export function clearDrawSelection() {
  hideDrawChip();
  drawState.committedSelectedIds = {};
  if (drawState.hover.kind === "hovering") {
    exitDrawHover(true, true);
    return;
  }
  if (api && Object.keys(api.getAppState().selectedElementIds).length) {
    api.updateScene({ appState: { selectedElementIds: {}, selectedLinearElement: null }, captureUpdate: "NEVER" });
  }
}

export function syncDrawHover(x, y, target = null) {
  if (!api || drawState.editing || drawState.clickArrow || isPressed() || api.getAppState().editingTextElement) return;
  const hit = hitDrawAt(x, y, target, true);
  if (hit) {
    cancelDrawChipHide();
    if (hoveredDrawId() !== hit.id || (!isSelectMode && !isHoverEditingDraw())) enterDrawHover(hit);
    else if (activeChipId() !== hit.id || drawState.chip.kind === "hidden") showDrawChip(hit);
  } else {
    if (drawState.hover.kind === "hovering") exitDrawHover();
    const chipId = activeChipId();
    if (chipId && chipId !== selectedDrawShape()?.id) scheduleDrawChipHide();
    else refreshDrawChip();
  }
}

// Tilde's dashed outline around each selected shape in Draw, so the user sees what Delete
// removes. Excalidraw outlines a selection only with its selection tool.
export const selectionLayer = document.createElement("div");
selectionLayer.style.cssText = "position:fixed;left:0;top:0;width:0;height:0;overflow:visible;pointer-events:none;z-index:9997;display:none";
let shownOutlines = "";

export function drawSelection() {
  const hoveredId = hoveredDrawId();
  if (hoveredId && !isPressed() && !live().some((element) => element.id === hoveredId && !taken.has(element.id))) {
    clearDrawHover();
  }
  refreshDrawChip();
  const selected = !api || drawState.editing ? {} : api.getAppState().selectedElementIds;
  const boxes = live().filter((element) => selected[element.id] && !taken.has(element.id) && !element.customData?.tildeWireframe).map(outlineOf);
  const key = JSON.stringify(boxes);
  if (key === shownOutlines) return;
  shownOutlines = key;
  selectionLayer.style.display = boxes.length ? "" : "none";
  selectionLayer.replaceChildren(...boxes.map(([left, top, width, height]) => {
    const outline = document.createElement("div");
    outline.style.cssText = `position:absolute;left:${left}px;top:${top}px;width:${width}px;height:${height}px;border:1.5px dashed #2F76FF;border-radius:4px;box-sizing:border-box`;
    return outline;
  }));
}
