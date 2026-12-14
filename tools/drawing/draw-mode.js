// Draw mode: the tool, the group of shapes that one comment gets (Esc ends it), the shapes
// that are edited while their comment is open, and the arrow that a click starts.

import { flushSync } from "react-dom";
import { cursorRing, isSelectMode, setMoveCursor, setSelectMode } from "./cursor.js";
import { api, taken, post, postPointer, live, changeElements, isTextField } from "./scene.js";
import { isHandle, selectGroup, selection, trashIcon } from "./wireframe/chip.js";
import { clamp, componentAt, kindNames } from "./wireframe/components.js";
import { onHistoryRestore, record, setEditableTaken } from "./wireframe/history.js";
import { setLookSuspended } from "./wireframe/look.js";
import { setWireframeTool, wireframeTool } from "./wireframe/mode.js";
import { isOverComponent, isResent, wireframeReleased } from "./wireframe/pointer.js";
import { isWireframeSnapped } from "./wireframe/snap.js";

let drawingTool = "arrow";
// The shapes being edited while their comment is open; nothing else can change meanwhile.
export let editing = null;
let isPressOnShape = false;
let pressAt = null;
// The elements that were there at the press: the others are what the press drew.
let idsAtPress = new Set();
let sceneBeforePress = null;
let sceneBeforeText = null;
// An arrow started by a click, whose end follows the pointer until the next click.
export let clickArrow = null;
// A press/drag on a Draw shape while no tool is active (Excalidraw's selection tool).
let noToolDragging = false;
export const isNoToolDragging = () => noToolDragging;
// Untaken Draw shape currently hovered for immediate move/resize handles.
let hoveredDrawId = null;
// True while a Draw tool is temporarily switched to Excalidraw's selection tool for hovering/editing a Draw shape.
let hoverEditingDraw = false;
// Draw shapes explicitly selected (by drawing or clicking), restored when hover moves off another shape.
let committedSelectedIds = {};
let lastPointer = null;
export const isHoveringDraw = () => Boolean(hoveredDrawId);

// Compact hover pill (Comment + Delete) for untaken Draw shapes, matching wireframe #tilde-chip.
export const drawChip = document.createElement("div");
drawChip.id = "tilde-draw-chip";
drawChip.dataset.drawChip = "";
drawChip.style.cssText = "position:fixed;z-index:9998;display:none;align-items:center;gap:2px;height:22px;padding:0 4px;border-radius:11px;background:rgba(26,26,26,.96);color:#fff;font:600 11px -apple-system,sans-serif;user-select:none;white-space:nowrap";
export const drawChipStyle = document.createElement("style");
drawChipStyle.textContent = `
#tilde-draw-chip::before { content: ""; position: absolute; left: -6px; right: -6px; }
#tilde-draw-chip[data-side="below"]::before { top: -4px; height: 4px; }
#tilde-draw-chip[data-side="above"]::before { bottom: -4px; height: 4px; }
#tilde-draw-chip [data-draw-action]:hover { background: rgba(255,255,255,.16); }
`;
const drawChipButton = "display:flex;align-items:center;justify-content:center;min-width:18px;height:18px;padding:0 2px;border-radius:5px;cursor:pointer";
const drawChipNames = { arrow: "Arrow", rectangle: "Rectangle", ellipse: "Circle", freedraw: "Freehand", text: "Text" };
let drawChipId = null;
let drawChipHideTimer = null;
let isOverDrawChip = false;
let lastDrawChipHTML = "";
let lastDrawChipSize = null;

export const isDrawChip = (target) => Boolean(target?.closest?.("[data-draw-chip]"));
export const isDrawChipAt = (x, y) => isDrawChip(document.elementFromPoint(x, y));

function cancelDrawChipHide() {
  if (drawChipHideTimer) {
    clearTimeout(drawChipHideTimer);
    drawChipHideTimer = null;
  }
}

export function hideDrawChip() {
  cancelDrawChipHide();
  isOverDrawChip = false;
  drawChipId = null;
  drawChip.style.display = "none";
}

function scheduleDrawChipHide() {
  if (!drawChipId || drawChipHideTimer) return;
  drawChipHideTimer = setTimeout(() => {
    drawChipHideTimer = null;
    drawChipId = null;
    refreshDrawChip();
  }, 220);
}

function drawChipMarkup(hasComment) {
  const comment = `<span data-draw-action="comment" role="button" aria-label="Comment" title="Comment" style="${drawChipButton}"><svg width="14" height="14" viewBox="0 0 14 14" aria-hidden="true"><path d="M2.5 3.5h9v6h-5l-3 2.5v-2.5h-1z" fill="${hasComment ? "#fff" : "none"}" stroke="#fff" stroke-width="1.3" stroke-linejoin="round"/></svg></span>`;
  const remove = `<span data-draw-action="delete" role="button" aria-label="Delete" title="Delete" style="${drawChipButton}"><svg width="14" height="14" viewBox="0 0 16 16" fill="none" stroke="#fff" stroke-width="1.3" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">${trashIcon}</svg></span>`;
  return `${comment}${remove}`;
}

function selectedDrawShape() {
  if (!api) return null;
  const shapes = untakenDrawShapes();
  const selected = api.getAppState().selectedElementIds ?? {};
  const liveSelected = shapes.filter((element) => selected[element.id]);
  if (liveSelected.length === 1) return liveSelected[0];
  const committed = shapes.filter((element) => committedSelectedIds[element.id]);
  return committed.length === 1 ? committed[0] : null;
}

function activeDrawChipElement() {
  if (!api || editing || isPressed || clickArrow || selection.hovered || selection.menu || api.getAppState().editingTextElement) {
    return null;
  }
  const shapes = untakenDrawShapes();
  if (hoveredDrawId) {
    const hovered = shapes.find((element) => element.id === hoveredDrawId);
    if (hovered) return hovered;
  }
  if ((isOverDrawChip || drawChipHideTimer) && drawChipId) {
    const graced = shapes.find((element) => element.id === drawChipId);
    if (graced) return graced;
  }
  return selectedDrawShape();
}

function showDrawChip(element) {
  if (!element || editing || isPressed || clickArrow || selection.hovered || selection.menu || api?.getAppState().editingTextElement) {
    drawChip.style.display = "none";
    return;
  }
  drawChipId = element.id;
  const html = drawChipMarkup(Boolean(element.customData?.comment));
  if (lastDrawChipHTML !== html) {
    lastDrawChipHTML = html;
    drawChip.innerHTML = html;
    lastDrawChipSize = null;
  }
  drawChip.style.display = "flex";
  if (!lastDrawChipSize) {
    const rect = drawChip.getBoundingClientRect();
    lastDrawChipSize = { width: rect.width, height: rect.height };
  }
  const { width, height } = lastDrawChipSize;
  const [boxLeft, boxTop, boxWidth, boxHeight] = outlineOf(element);
  let side = "above";
  const left = boxLeft + boxWidth - width;
  let top = boxTop - 4 - height;
  if (top < 0) {
    side = "below";
    top = boxTop + boxHeight + 4;
  }
  drawChip.dataset.side = side;
  Object.assign(drawChip.style, {
    left: `${clamp(left, 0, Math.max(0, window.innerWidth - width))}px`,
    top: `${clamp(top, 0, Math.max(0, window.innerHeight - height))}px`,
  });
}

export function refreshDrawChip() {
  const element = activeDrawChipElement();
  if (!element) {
    cancelDrawChipHide();
    isOverDrawChip = false;
    drawChipId = null;
    drawChip.style.display = "none";
    return;
  }
  showDrawChip(element);
}

function openDrawComment(element) {
  const [left, top, right, bottom] = boundsOf(element);
  const rect = [left, top, Math.max(1, right - left), Math.max(1, bottom - top)];
  post(`componentComment:${JSON.stringify({
    group: element.id,
    chip: drawChipNames[element.type] ?? "Drawing",
    comment: element.customData?.comment ?? "",
    rect,
  })}`);
}

export function openDrawCommentById(id) {
  const element = id ? live().find((candidate) => candidate.id === id && !taken.has(candidate.id) && !candidate.customData?.tildeWireframe) : null;
  if (element) openDrawComment(element);
  else post("addComment");
}

function deleteDrawShape(id) {
  const ids = new Set([id]);
  record();
  delete committedSelectedIds[id];
  const wasHovered = hoveredDrawId === id;
  const elements = api.getSceneElementsIncludingDeleted().map((element) => {
    if (!ids.has(element.id) && !ids.has(element.containerId)) return element;
    return { ...element, isDeleted: true, version: element.version + 1, versionNonce: Math.floor(Math.random() * 2 ** 31) };
  });
  hideDrawChip();
  api.updateScene({ elements, appState: { selectedElementIds: {}, selectedLinearElement: null }, captureUpdate: "IMMEDIATELY" });
  if (wasHovered || hoverEditingDraw) exitDrawHover();
}

export function drawChipPointer(event) {
  if (!isDrawChip(event.target)) return;
  cancelDrawChipHide();
  isOverDrawChip = true;
  event.stopImmediatePropagation();
  event.preventDefault();
  cursorRing.style.display = "none";
  if (event.type !== "pointerdown") return;
  const id = drawChipId;
  const element = id ? live().find((candidate) => candidate.id === id && !taken.has(candidate.id) && !candidate.customData?.tildeWireframe) : null;
  if (!element) {
    hideDrawChip();
    return;
  }
  const action = event.target.closest("[data-draw-action]")?.dataset.drawAction;
  if (action === "delete") {
    deleteDrawShape(element.id);
    return;
  }
  if (action === "comment") {
    openDrawComment(element);
  }
}

// A release whose new element Tilde has not yet finished.
let isSettling = false;

function lockNonDrawElements() {
  const toLock = live().filter((element) => (element.customData?.tildeWireframe || taken.has(element.id)) && !element.locked).map((element) => element.id);
  if (toLock.length) changeElements(toLock, () => ({ locked: true }));
}

function unlockAllElements() {
  const toUnlock = live().filter((element) => element.locked).map((element) => element.id);
  if (toUnlock.length) changeElements(toUnlock, () => ({ locked: false }));
}

function liveCommittedSelectedIds() {
  const alive = new Set(live().filter((element) => !taken.has(element.id) && !element.customData?.tildeWireframe).map((element) => element.id));
  return Object.fromEntries(Object.keys(committedSelectedIds).filter((id) => alive.has(id)).map((id) => [id, true]));
}

function linearEditorFor(selectedIds) {
  const ids = Object.keys(selectedIds);
  if (ids.length !== 1) return null;
  const element = live().find((candidate) => candidate.id === ids[0]);
  return element?.type === "arrow" ? new globalThis.TildeLinearElementEditor(element) : null;
}

function runSync(sync, fn) {
  if (sync) flushSync(fn);
  else fn();
}

function restoreActiveDrawTool() {
  api.setActiveTool({ type: wireframeTool ? "rectangle" : drawingTool, locked: true });
}

function enterDrawHover(element, sync = false) {
  const needsToolSwitch = !isSelectMode && !hoverEditingDraw;
  const committed = isSelectMode ? liveCommittedSelectedIds() : {};
  const keepMulti = isSelectMode && Boolean(committed[element.id]) && Object.keys(committed).length > 1;
  const selectedElementIds = keepMulti ? committed : { [element.id]: true };
  const currentSelected = api.getAppState().selectedElementIds ?? {};
  const selectionMatches = Object.keys(selectedElementIds).length === Object.keys(currentSelected).length
    && Object.keys(selectedElementIds).every((id) => Boolean(currentSelected[id]));
  const needsSelection = hoveredDrawId !== element.id || !selectionMatches;
  hoveredDrawId = element.id;
  if (needsToolSwitch) {
    hoverEditingDraw = true;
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
  if (!isPressed) {
    cancelDrawChipHide();
    showDrawChip(element);
  }
}

function exitDrawHover(sync = false, clearCommitted = false) {
  const wasHovered = Boolean(hoveredDrawId);
  const wasHoverEditing = hoverEditingDraw;
  hoveredDrawId = null;
  hoverEditingDraw = false;
  if (clearCommitted) {
    committedSelectedIds = {};
    hideDrawChip();
  } else if (wasHovered) {
    scheduleDrawChipHide();
  }
  if (!wasHovered && !wasHoverEditing) return;
  const nextSelected = clearCommitted ? {} : liveCommittedSelectedIds();
  if (wasHoverEditing && !editing && !isSelectMode) unlockAllElements();
  if (isSelectMode && !isOverComponent) setMoveCursor("default");
  const nextLinear = isSelectMode ? linearEditorFor(nextSelected) : null;
  runSync(sync, () => {
    if (wasHoverEditing && !editing && !isSelectMode) {
      restoreActiveDrawTool();
    }
    api.updateScene({ appState: { selectedElementIds: nextSelected, selectedLinearElement: nextLinear }, captureUpdate: "NEVER" });
  });
  if (!clearCommitted && !wasHovered) refreshDrawChip();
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
  committedSelectedIds = {};
  if (hoveredDrawId || hoverEditingDraw) {
    exitDrawHover(true, true);
    return;
  }
  if (api && Object.keys(api.getAppState().selectedElementIds).length) {
    api.updateScene({ appState: { selectedElementIds: {}, selectedLinearElement: null }, captureUpdate: "NEVER" });
  }
}

export function isDrawHit(x, y, target = null, allowGlide = false) {
  if (!api || editing || clickArrow || api.getAppState().editingTextElement) return false;
  return Boolean(hitDrawAt(x, y, target, allowGlide));
}

export function drawHitAt(x, y) {
  if (!api || editing || clickArrow || api.getAppState().editingTextElement) return null;
  return hitDrawAt(x, y, null, false);
}

export function hasHoveredDrawShape() {
  return Boolean(hoveredDrawId);
}

function syncDrawHover(x, y, target = null) {
  if (!api || editing || clickArrow || isPressed || api.getAppState().editingTextElement) return;
  const hit = hitDrawAt(x, y, target, true);
  if (hit) {
    cancelDrawChipHide();
    if (hoveredDrawId !== hit.id || (!isSelectMode && !hoverEditingDraw)) enterDrawHover(hit);
    else if (drawChipId !== hit.id || drawChip.style.display === "none") showDrawChip(hit);
  } else {
    if (hoveredDrawId || hoverEditingDraw) exitDrawHover();
    if (drawChipId && drawChipId !== selectedDrawShape()?.id) scheduleDrawChipHide();
    else refreshDrawChip();
  }
}

setEditableTaken((id) => Boolean(editing?.has(id)));

onHistoryRestore(() => {
  hideDrawChip();
  hoveredDrawId = null;
  lastNudgeAt = 0;
  const wasHoverEditing = hoverEditingDraw;
  hoverEditingDraw = false;
  committedSelectedIds = {};
  if (editing) {
    selectEdited();
    post("edited");
    return;
  }
  if (isSelectMode) {
    lockNonDrawElements();
    if (!isOverComponent) setMoveCursor("default");
  } else if (wasHoverEditing && !editing) {
    restoreActiveDrawTool();
  }
});

export function cancelClickArrow() {
  if (!clickArrow) return;
  const { id } = clickArrow;
  clickArrow = null;
  changeElements([id], () => ({ isDeleted: true }));
  api.updateScene({ appState: { multiElement: null, newElement: null, selectedLinearElement: null, selectedElementIds: {} }, captureUpdate: "NEVER" });
}

// The tool that draws from now on; while a shape is edited, it waits for the end of the edit.
export function useTool(type) {
  drawingTool = type;
  if (!editing) api.setActiveTool({ type, locked: true });
}

export function setTool(type, kind) {
  cancelClickArrow();
  setSelectMode(false);
  noToolDragging = false;
  hideDrawChip();
  hoveredDrawId = null;
  hoverEditingDraw = false;
  committedSelectedIds = {};
  if (!editing) unlockAllElements();
  if (type === "wireframe") {
    const wireframeKind = kind && kindNames[kind] ? kind : "card";
    drawingTool = "wireframe";
    setWireframeTool(wireframeKind);
    api.updateScene({
      appState: {
        currentItemStrokeColor: "transparent", currentItemStrokeStyle: "solid", currentItemStrokeWidth: 1,
        currentItemBackgroundColor: "transparent", currentItemRoundness: "sharp", selectedElementIds: {}, selectedLinearElement: null,
      },
      captureUpdate: "NEVER",
    });
    if (!editing) api.setActiveTool({ type: "rectangle", locked: true });
    return;
  }
  setWireframeTool(null);
  api.updateScene({
    appState: {
      currentItemStrokeColor: drawColor, currentItemStrokeStyle: "solid", currentItemStrokeWidth: 2,
      currentItemRoundness: "round", selectedElementIds: {}, selectedLinearElement: null,
    },
    captureUpdate: "NEVER",
  });
  useTool(type);
}

// Only these shapes can change, with the handles of the selection tool, and no shape can be drawn.
export function editShapes(ids) {
  hideDrawChip();
  hoveredDrawId = null;
  hoverEditingDraw = false;
  committedSelectedIds = {};
  editing = new Set(ids);
  changeElements(live().filter((element) => !editing.has(element.id)).map((element) => element.id), () => ({ locked: true }));
  api.setActiveTool({ type: "selection" });
  selectEdited();
}

export function endEditing() {
  if (!editing) return;
  editing = null;
  hideDrawChip();
  hoveredDrawId = null;
  hoverEditingDraw = false;
  committedSelectedIds = {};
  changeElements(live().map((element) => element.id), () => ({ locked: false }));
  api.updateScene({ appState: { selectedElementIds: {}, selectedLinearElement: null }, captureUpdate: "NEVER" });
  setTool(drawingTool);
}

// The session ended: no shape is edited.
export function resetEditing() {
  editing = null;
  hideDrawChip();
  hoveredDrawId = null;
  hoverEditingDraw = false;
  committedSelectedIds = {};
}

// Whether Draw has shapes that no comment has taken yet: Esc then ends the group and opens
// its comment. Tilde gets each change.
export let hasGroup = false;
let hasWireframeGroup = false;

export function groupChanged() {
  if (!api || isSettling) return;
  const appState = api.getAppState();
  const unfinished = new Set([clickArrow?.id, appState.newElement?.id, appState.multiElement?.id, appState.editingTextElement?.id]);
  const untaken = live().filter((element) => !taken.has(element.id) && !unfinished.has(element.id));
  // Post wireframe presence before group presence so Tilde never sees a freshly drawn
  // wireframe component as a non-wireframe Draw group in between the two messages.
  const hasWF = !editing && untaken.some((element) => Boolean(element.customData?.tildeWireframe));
  if (hasWF !== hasWireframeGroup) {
    hasWireframeGroup = hasWF;
    post(hasWF ? "hasWireframes" : "noWireframes");
  }
  const isGroup = !editing && untaken.length > 0;
  if (isGroup !== hasGroup) {
    hasGroup = isGroup;
    post(isGroup ? "group" : "noGroup");
  }
  if (endsGroup && hasGroup) {
    endsGroup = false;
    post("addComment");
  }
}

// ↩ came: the group's comment opens once there is a group, such as when the shape that a press
// draws is finished, for up to a second.
let endsGroup = false;

// Draw's colour.
export let drawColor = "#2F76FF";

export function setColor(color) {
  drawColor = color;
  if (wireframeTool) return;
  api.updateScene({ appState: { currentItemStrokeColor: color }, captureUpdate: "NEVER" });
}

// No tool: nothing draws until one is chosen; Draw shapes stay editable via Excalidraw's
// selection tool while wireframe components and taken shapes stay locked out of it.
export function setNoTool() {
  cancelClickArrow();
  setSelectMode(true);
  setWireframeTool(null);
  noToolDragging = false;
  hideDrawChip();
  hoveredDrawId = null;
  hoverEditingDraw = false;
  if (!editing) {
    lockNonDrawElements();
    api.setActiveTool({ type: "selection" });
    committedSelectedIds = liveCommittedSelectedIds();
    api.updateScene({
      appState: { selectedElementIds: committedSelectedIds, selectedLinearElement: linearEditorFor(committedSelectedIds) },
      captureUpdate: "NEVER",
    });
    refreshDrawChip();
  }
}

// Delete and Backspace in Draw: the selected shapes, with their text, as one change that Undo
// brings back. The shapes of saved notes stay.
export function deleteSelected() {
  const selected = api.getAppState().selectedElementIds;
  const ids = new Set(live().filter((element) => selected[element.id] && !taken.has(element.id)).map((element) => element.id));
  if (!ids.size) return;
  record();
  for (const id of ids) delete committedSelectedIds[id];
  const wasHovered = hoveredDrawId && ids.has(hoveredDrawId);
  const elements = api.getSceneElementsIncludingDeleted().map((element) => {
    if (!ids.has(element.id) && !ids.has(element.containerId)) return element;
    return { ...element, isDeleted: true, version: element.version + 1, versionNonce: Math.floor(Math.random() * 2 ** 31) };
  });
  api.updateScene({ elements, appState: { selectedElementIds: {}, selectedLinearElement: null }, captureUpdate: "IMMEDIATELY" });
  if (drawChipId && ids.has(drawChipId)) hideDrawChip();
  if (wasHovered) exitDrawHover();
}

export function deleteDrawElement(id) {
  const selected = api.getAppState().selectedElementIds;
  if (selected[id]) {
    deleteSelected();
    return;
  }
  const target = live().find((element) => element.id === id && !taken.has(element.id));
  if (!target) return;
  record();
  delete committedSelectedIds[id];
  const wasHovered = hoveredDrawId === id;
  const elements = api.getSceneElementsIncludingDeleted().map((element) => {
    if (element.id !== id && element.containerId !== id) return element;
    return { ...element, isDeleted: true, version: element.version + 1, versionNonce: Math.floor(Math.random() * 2 ** 31) };
  });
  api.updateScene({ elements, appState: { selectedElementIds: {}, selectedLinearElement: null }, captureUpdate: "IMMEDIATELY" });
  if (drawChipId === id) hideDrawChip();
  if (wasHovered) exitDrawHover();
}

const arrowKeys = new Set(["ArrowUp", "ArrowDown", "ArrowLeft", "ArrowRight"]);
let lastNudgeAt = 0;

export function nudgeKey(event) {
  if (!api || isTextField(event.target) || !arrowKeys.has(event.key)) return;
  const selected = api.getAppState().selectedElementIds ?? {};
  const hasDrawSelection = live().some((element) => (
    selected[element.id]
    && (!taken.has(element.id) || editing?.has(element.id))
    && !element.customData?.tildeWireframe
  ));
  if (!hasDrawSelection) return;
  const now = Date.now();
  if (!event.repeat && now - lastNudgeAt > 500) {
    record();
  }
  lastNudgeAt = now;
  if (editing) {
    setTimeout(() => {
      if (editing) post("edited");
    }, 0);
  }
}

export function deleteKey(event) {
  if (isTextField(event.target) || (event.key !== "Backspace" && event.key !== "Delete")) return;
  const selected = api?.getAppState().selectedElementIds ?? {};
  if (!Object.keys(selected).length) return;
  event.stopPropagation();
  event.preventDefault();
  deleteSelected();
}

export function deselect() {
  cancelClickArrow();
  hideDrawChip();
  committedSelectedIds = {};
  if (hoveredDrawId || hoverEditingDraw) {
    exitDrawHover(false, true);
    return;
  }
  api.updateScene({ appState: { selectedElementIds: {}, selectedLinearElement: null }, captureUpdate: "NEVER" });
}

// With no tool nothing draws: presses on Draw shapes (or their handles) go to Excalidraw's
// selection tool so they can be selected, moved and resized; presses on empty space are blocked
// from starting a marquee box and clear Draw's selection.
export function clearPointerPress() {
  isPressed = false;
  noToolDragging = false;
}

export function blockPressWithNoTool(event) {
  if (!isSelectMode || editing || isTextField(event.target)) return;
  if (noToolDragging) {
    if (event.type === "pointerup") noToolDragging = false;
    return;
  }
  if (event.type === "pointermove") return;
  if (event.type === "pointerdown") {
    const hit = hitDrawAt(event.clientX, event.clientY, event.target, false);
    if (hit) {
      if (event.button === 0) noToolDragging = true;
      if (event.shiftKey) {
        const committed = liveCommittedSelectedIds();
        hoveredDrawId = null;
        hideDrawChip();
        flushSync(() => {
          api.updateScene({ appState: { selectedElementIds: committed, selectedLinearElement: linearEditorFor(committed) }, captureUpdate: "NEVER" });
        });
      } else if (hoveredDrawId !== hit.id) {
        enterDrawHover(hit, true);
      }
      return;
    }
    event.stopImmediatePropagation();
    event.preventDefault();
    hideDrawChip();
    hoveredDrawId = null;
    committedSelectedIds = {};
    if (!isOverComponent) setMoveCursor("default");
    api.updateScene({ appState: { selectedElementIds: {}, selectedLinearElement: null }, captureUpdate: "NEVER" });
    return;
  }
  event.stopImmediatePropagation();
  event.preventDefault();
}

export let isPressed = false;

const cursorTools = new Set(["arrow", "rectangle", "ellipse", "freedraw", "text"]);

function showCursorRing(event) {
  const tool = hoverEditingDraw || hoveredDrawId ? "selection" : (wireframeTool ? "rectangle" : drawingTool);
  const isShown = cursorTools.has(tool) && !isSelectMode && !editing && !hoverEditingDraw && !hoveredDrawId
    && !clickArrow && !isPressed && !isWireframeSnapped && !isHandle(event.target) && !isDrawChip(event.target)
    && !api?.getAppState().editingTextElement && !(wireframeTool && isOverComponent);
  cursorRing.style.display = isShown ? "block" : "none";
  if (!isShown) return;
  // Wireframe shapes have their own colours: the ring is Tilde's blue.
  const color = wireframeTool ? "#2F76FF" : drawColor;
  cursorRing.style.borderColor = color;
  cursorRing.style.background = `color-mix(in srgb, ${color} 25%, transparent)`;
  cursorRing.style.left = `${event.clientX}px`;
  cursorRing.style.top = `${event.clientY}px`;
}

// The pointer moved: Tilde gets its place, Draw hover handles update, and the rings show.
export function pointerMoved(event) {
  if (!isDrawChip(event.target)) isOverDrawChip = false;
  lastPointer = { x: event.clientX, y: event.clientY, target: event.target };
  postPointer(event.clientX, event.clientY);
  syncDrawHover(event.clientX, event.clientY, event.target);
  showCursorRing(event);
}

export function pointerLeft() {
  isOverDrawChip = false;
  lastPointer = null;
  cursorRing.style.display = "none";
  if (!isPressed) {
    exitDrawHover();
    if (drawChipId && drawChipId !== selectedDrawShape()?.id) scheduleDrawChipHide();
    else refreshDrawChip();
  }
}

function selectEdited() {
  const element = live().find((candidate) => editing.has(candidate.id));
  const selectedLinearElement = element?.type === "arrow" && editing.size === 1 ? new globalThis.TildeLinearElementEditor(element) : null;
  const selectedElementIds = Object.fromEntries([...editing].map((id) => [id, true]));
  api.updateScene({ appState: { selectedElementIds, selectedLinearElement }, captureUpdate: "NEVER" });
}

function distanceToSegment(x, y, [ax, ay], [bx, by]) {
  const lengthSquared = (bx - ax) ** 2 + (by - ay) ** 2;
  const along = lengthSquared ? Math.max(0, Math.min(1, ((x - ax) * (bx - ax) + (y - ay) * (by - ay)) / lengthSquared)) : 0;
  return Math.hypot(x - ax - along * (bx - ax), y - ay - along * (by - ay));
}

// Whether a point is on a shape, within `reach`: near an arrow's line, or in a box around another shape.
function isOnShape(element, x, y, reach) {
  if (element.type === "arrow") {
    const points = element.points.map(([px, py]) => [element.x + px, element.y + py]);
    return points.slice(1).some((point, index) => distanceToSegment(x, y, points[index], point) <= reach);
  }
  const [left, top, right, bottom] = boundsOf(element);
  return x >= left - reach && x <= right + reach && y >= top - reach && y <= bottom + reach;
}

// Left, top, right and bottom of a shape, with the points of a line.
function boundsOf(element) {
  const xs = element.points?.map(([px]) => element.x + px) ?? [element.x, element.x + element.width];
  const ys = element.points?.map(([, py]) => element.y + py) ?? [element.y, element.y + element.height];
  return [Math.min(...xs), Math.min(...ys), Math.max(...xs), Math.max(...ys)];
}

// The wings of a line's arrowheads, as Excalidraw draws them: about 25 pt back from the tip,
// 20° to each side, shorter on a short last segment.
function arrowheadPoints(element) {
  const points = element.points.map(([px, py]) => [element.x + px, element.y + py]);
  const ends = [];
  if (element.endArrowhead) ends.push([points[points.length - 1], points[points.length - 2]]);
  if (element.startArrowhead) ends.push([points[0], points[1]]);
  return ends.flatMap(([tip, before]) => {
    if (!before) return [];
    const angle = Math.atan2(before[1] - tip[1], before[0] - tip[0]);
    const length = Math.min(25, Math.hypot(before[0] - tip[0], before[1] - tip[1]) / 2);
    return [-1, 1].map((side) => [tip[0] + length * Math.cos(angle + side * Math.PI / 9), tip[1] + length * Math.sin(angle + side * Math.PI / 9)]);
  });
}

// Tilde's dashed outline around each selected shape in Draw, so the user sees what Delete
// removes. Excalidraw outlines a selection only with its selection tool. The box holds the
// drawn shape, with arrowheads and stroke, and a margin; a flat shape gets a minimum size.
export const selectionLayer = document.createElement("div");
selectionLayer.style.cssText = "position:fixed;left:0;top:0;width:0;height:0;overflow:visible;pointer-events:none;z-index:9997;display:none";
let shownOutlines = "";

function outlineOf(element) {
  let [left, top, right, bottom] = boundsOf(element);
  for (const [x, y] of element.type === "arrow" ? arrowheadPoints(element) : []) {
    left = Math.min(left, x);
    top = Math.min(top, y);
    right = Math.max(right, x);
    bottom = Math.max(bottom, y);
  }
  const reach = element.strokeWidth / 2 + 6;
  const minimum = 28;
  const centre = [(left + right) / 2, (top + bottom) / 2];
  const width = Math.max(right - left + 2 * reach, minimum);
  const height = Math.max(bottom - top + 2 * reach, minimum);
  return [centre[0] - width / 2, centre[1] - height / 2, width, height].map(Math.round);
}

export function drawSelection() {
  if (hoveredDrawId && !isPressed && !live().some((element) => element.id === hoveredDrawId && !taken.has(element.id))) {
    clearDrawHover();
  }
  refreshDrawChip();
  const selected = !api || editing ? {} : api.getAppState().selectedElementIds;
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

// Whether a press at this point belongs to the shapes being edited, with room for their handles.
function isOnEditedShape(x, y) {
  return live().some((element) => editing.has(element.id) && isOnShape(element, x, y, 18));
}

// Tight stroke/border hit test for a Draw shape so hollow interiors of rectangles and ellipses
// stay free for drawing new shapes inside them.
function isOnShapeBody(element, x, y, reach = 8) {
  if (element.type === "arrow" || element.type === "line" || element.type === "freedraw") {
    const points = element.points.map(([px, py]) => [element.x + px, element.y + py]);
    if (!points.length) return false;
    if (points.length === 1) return Math.hypot(x - points[0][0], y - points[0][1]) <= reach;
    const hitReach = Math.max(reach, 10);
    return points.slice(1).some((point, index) => distanceToSegment(x, y, points[index], point) <= hitReach);
  }
  const [left, top, right, bottom] = boundsOf(element);
  if (element.type === "rectangle") {
    if (x < left - reach || x > right + reach || y < top - reach || y > bottom + reach) return false;
    if (element.backgroundColor && element.backgroundColor !== "transparent") return true;
    if (right - left <= 2 * reach || bottom - top <= 2 * reach) return true;
    return !(x > left + reach && x < right - reach && y > top + reach && y < bottom - reach);
  }
  if (element.type === "ellipse") {
    const cx = (left + right) / 2;
    const cy = (top + bottom) / 2;
    const rx = (right - left) / 2;
    const ry = (bottom - top) / 2;
    const inOuter = ((x - cx) / (rx + reach)) ** 2 + ((y - cy) / (ry + reach)) ** 2 <= 1;
    if (!inOuter) return false;
    if (element.backgroundColor && element.backgroundColor !== "transparent") return true;
    if (rx <= reach || ry <= reach) return true;
    return ((x - cx) / (rx - reach)) ** 2 + ((y - cy) / (ry - reach)) ** 2 >= 1;
  }
  return x >= left - reach && x <= right + reach && y >= top - reach && y <= bottom + reach;
}

// Excalidraw's corner resize handles (centered 6px outside bounds) or linear endpoint handles.
function isOnShapeHandles(element, x, y) {
  if (element.type === "arrow" || element.type === "line") {
    const points = element.points.map(([px, py]) => [element.x + px, element.y + py]);
    return points.some(([px, py]) => Math.hypot(x - px, y - py) <= 14);
  }
  const [left, top, right, bottom] = boundsOf(element);
  const corners = [
    [left - 6, top - 6],
    [right + 6, top - 6],
    [left - 6, bottom + 6],
    [right + 6, bottom + 6],
  ];
  return corners.some(([cx, cy]) => Math.abs(x - cx) <= 8 && Math.abs(y - cy) <= 8);
}

// Bounding box of a Draw shape (including arrowheads for arrows), padded by `reach`.
function isInShapeBox(element, x, y, reach = 8) {
  let [left, top, right, bottom] = boundsOf(element);
  if (element.type === "arrow") {
    for (const [ax, ay] of arrowheadPoints(element)) {
      left = Math.min(left, ax);
      top = Math.min(top, ay);
      right = Math.max(right, ax);
      bottom = Math.max(bottom, ay);
    }
  }
  return x >= left - reach && x <= right + reach && y >= top - reach && y <= bottom + reach;
}

function untakenDrawShapes() {
  const appState = api?.getAppState();
  const unfinished = new Set([clickArrow?.id, appState?.newElement?.id, appState?.multiElement?.id, appState?.editingTextElement?.id]);
  return live().filter((element) => !taken.has(element.id) && !element.customData?.tildeWireframe && !unfinished.has(element.id));
}

function hitDrawAt(x, y, target = null, forHover = false) {
  if (isHandle(target)) return null;
  const shapes = untakenDrawShapes();
  if (!shapes.length) return null;
  const wf = componentAt(x, y);

  // Direct hit on a Draw shape's stroke/border/text (Draw paints above wireframes in #root z-index 4).
  const bodyHit = shapes.filter((element) => isOnShapeBody(element, x, y, 8)).pop();
  if (bodyHit) return bodyHit;

  // Hit on resize/endpoint handles of the hovered or selected Draw shape.
  if (hoveredDrawId) {
    const hovered = shapes.find((element) => element.id === hoveredDrawId);
    if (hovered && isOnShapeHandles(hovered, x, y)) return hovered;
  }
  const handleHit = shapes.filter((element) => committedSelectedIds[element.id] && isOnShapeHandles(element, x, y)).pop();
  if (handleHit) return handleHit;

  if (!forHover || wf) return null;

  // Hover anywhere inside a Draw shape's bounding box (+8px padding) when no wireframe sits under
  // the pointer. Direct stroke/border/text hits and handle hits already won above `wf`.
  return shapes.filter((element) => isInShapeBox(element, x, y, 8)).pop() ?? null;
}

// The Draw shape not taken yet under a point (full bounding box + 8px padding), for pointer
// capture in no-tool mode so moving across an arrow's box toward its pill never passes through.
export function shapeAt(x, y) {
  return untakenDrawShapes().filter((element) => isInShapeBox(element, x, y, 8)).pop();
}

// Whether a point hits a currently selected or hovered Draw shape's bounding box or handles.
export function isOnSelectedDrawShape(x, y) {
  const selected = api?.getAppState().selectedElementIds ?? {};
  return untakenDrawShapes().some((element) => (selected[element.id] || element.id === hoveredDrawId) && (isInShapeBox(element, x, y, 8) || isOnShapeHandles(element, x, y)));
}

// Excalidraw puts the text of a click inside the shape under it; a label starts at the click
// instead. The shapes are out of the scene only while Excalidraw takes the press.
const containerTypes = new Set(["rectangle", "ellipse", "diamond", "arrow"]);
let hiddenForText = [];

export function hideShapesForText(event) {
  const appState = api?.getAppState();
  if (event.button !== 0 || appState?.activeTool.type !== "text" || appState.editingTextElement || editing) return;
  sceneBeforeText = api.getSceneElementsIncludingDeleted().map((element) => ({ ...element }));
  hiddenForText = live().filter((element) => containerTypes.has(element.type) && !element.customData?.tildeWireframe).map((element) => element.id);
  if (!hiddenForText.length) return;
  setLookSuspended(true);
  changeElements(hiddenForText, () => ({ isDeleted: true }));
  api.updateScene({ appState: { selectedElementIds: {} }, captureUpdate: "NEVER" });
  // Also when Excalidraw stops the press from going on.
  setTimeout(showShapesAgain, 0);
}

export function showShapesAgain() {
  if (!hiddenForText.length) return;
  const ids = hiddenForText;
  hiddenForText = [];
  changeElements(ids, () => ({ isDeleted: false }));
  setLookSuspended(false);
}

export function captureTextBeforeEdit(event) {
  if (!api || !event.target?.classList?.contains("excalidraw-wysiwyg") || sceneBeforeText) return;
  sceneBeforeText = api.getSceneElementsIncludingDeleted().map((element) => ({ ...element }));
}

export function commitTextHistory(event) {
  if (!event.target?.classList?.contains("excalidraw-wysiwyg")) return;
  const before = sceneBeforeText;
  sceneBeforeText = null;
  setTimeout(() => {
    if (before) {
      const beforeLive = before.filter((e) => !e.isDeleted);
      const beforeVersions = new Map(beforeLive.map((e) => [e.id, e.version]));
      const currentLive = live();
      const liveIds = new Set(currentLive.map((e) => e.id));
      // Only select edited/created text elements: hideShapesForText/showShapesAgain bump version
      // on unrelated container shapes (rectangles, ellipses, arrows) while text editing starts.
      const changed = currentLive.filter((e) => e.type === "text" && beforeVersions.get(e.id) !== e.version && !taken.has(e.id) && !e.customData?.tildeWireframe);
      const deletedText = beforeLive.some((e) => e.type === "text" && !taken.has(e.id) && !e.customData?.tildeWireframe && !liveIds.has(e.id));
      if (changed.length || deletedText) {
        record(before);
        committedSelectedIds = Object.fromEntries(changed.map((e) => [e.id, true]));
        api.updateScene({ appState: { selectedElementIds: committedSelectedIds }, captureUpdate: "NEVER" });
      }
    }
    if (lastPointer && !isPressed) syncDrawHover(lastPointer.x, lastPointer.y, lastPointer.target);
    else if (!isPressed) {
      exitDrawHover();
      refreshDrawChip();
    }
  }, 0);
}

// ↩ ends the label being typed, as a click away does; ⇧↩ is a new line.
export function enterEndsText(event) {
  if (event.key !== "Enter" || event.shiftKey || event.metaKey || !event.target.classList?.contains("excalidraw-wysiwyg")) return;
  event.stopPropagation();
  event.preventDefault();
  event.target.blur();
}

// ↩ ends Draw's group and opens its comment. Tilde takes ↩ first; it comes here when Tilde had
// not heard of the group yet, as right after a release. Excalidraw would edit the selected
// shape's text instead.
export function enterEndsGroup(event) {
  if (event.key !== "Enter" || event.shiftKey || event.metaKey || event.altKey || event.ctrlKey || editing || isTextField(event.target)) return;
  event.stopPropagation();
  event.preventDefault();
  endGroup();
}

// Asks for the group's comment once the release has settled, so the group is known: ↩ can come
// before the release does. Tilde calls it for ↩ in another app while Draw is on.
export function endGroup() {
  if (editing) return;
  endsGroup = true;
  setTimeout(groupChanged, 0);
  setTimeout(() => {
    endsGroup = false;
  }, 1000);
}

// A press: beside the shapes that are edited, it is a click away for Tilde.
export function pointerPressed(event) {
  if (event.button === 0) isPressed = true;
  hideDrawChip();
  cursorRing.style.display = "none";
  pressAt = { x: event.clientX, y: event.clientY };
  const all = api?.getSceneElementsIncludingDeleted() ?? [];
  idsAtPress = new Set(all.map((element) => element.id));
  if (!clickArrow) sceneBeforePress = all.map((element) => ({ ...element }));
  isPressOnShape = true;
  if (editing && !isOnEditedShape(event.clientX, event.clientY)) {
    isPressOnShape = false;
    event.stopPropagation();
    event.preventDefault();
    if (editing) post("clickAway");
    return;
  }
  const appState = api?.getAppState();
  if (!editing && !isSelectMode && !clickArrow && !appState?.editingTextElement && event.button === 0) {
    const hit = hitDrawAt(event.clientX, event.clientY, event.target, false);
    if (hit) {
      selectGroup(null);
      if (!hoverEditingDraw || hoveredDrawId !== hit.id) enterDrawHover(hit, true);
    } else if (hoverEditingDraw) {
      exitDrawHover(true);
    }
  }
}

function linePoints(start, end) {
  return { x: start.x, y: start.y, width: Math.abs(end.x - start.x), height: Math.abs(end.y - start.y), points: [[0, 0], [end.x - start.x, end.y - start.y]], lastCommittedPoint: null };
}

function finishClickArrow(element, event) {
  const from = { x: element.x, y: element.y };
  const to = { x: event.clientX, y: event.clientY };
  if (Math.hypot(to.x - from.x, to.y - from.y) < 4) {
    cancelClickArrow();
    return;
  }
  if (sceneBeforePress) {
    record(sceneBeforePress);
    sceneBeforePress = null;
  }
  clickArrow = null;
  changeElements([element.id], () => linePoints(from, to));
  // The new arrow is selected, so Delete removes it, and immediately editable on hover.
  committedSelectedIds = { [element.id]: true };
  api.updateScene({ appState: { multiElement: null, newElement: null, selectedLinearElement: null, selectedElementIds: committedSelectedIds }, captureUpdate: "NEVER" });
  syncDrawHover(event.clientX, event.clientY, event.target);
}

// Excalidraw applies a drag's moves once a frame, and loses a move that came while the frame
// waited if that frame comes before the release: on a slow page a shape would end short of the
// release. So a release away from the press comes after a move to its place, which Excalidraw
// applies with the release. A copy that wireframe mode sends in place of the release has had
// its move.
export function moveToRelease(event) {
  if (!isPressed || isResent(event) || (event.clientX === pressAt.x && event.clientY === pressAt.y)) return;
  event.target.dispatchEvent(new PointerEvent("pointermove", {
    bubbles: true, cancelable: true, composed: true, view: window,
    clientX: event.clientX, clientY: event.clientY, screenX: event.screenX, screenY: event.screenY,
    pointerId: event.pointerId, pointerType: event.pointerType, isPrimary: event.isPrimary, button: -1, buttons: 1,
    pressure: 0.5, width: event.width, height: event.height,
    shiftKey: event.shiftKey, altKey: event.altKey, ctrlKey: event.ctrlKey, metaKey: event.metaKey,
  }));
}

// The release: Excalidraw has finished a shape, or the edit of one. A new shape joins the group,
// and the tool stays for the next one.
export function pointerReleased(event) {
  isPressed = false;
  if (wireframeTool && !hoverEditingDraw) {
    // Hold groupChanged until finishWireframeShape converts Excalidraw's raw rectangle into a
    // wireframe component; otherwise onChange posts "group" without "hasWireframes".
    isSettling = true;
    wireframeReleased(() => {
      isSettling = false;
      groupChanged();
    });
    return;
  }
  if (!isPressOnShape) return;
  // A click with the text tool opens Excalidraw's text field, which Esc or a click away ends.
  if (!editing && api.getAppState().activeTool.type === "text") return;
  // After Excalidraw has finished the shape. Until then a click's element is no group's: it
  // becomes a click arrow, or it goes.
  isSettling = true;
  setTimeout(() => {
    isSettling = false;
    settleRelease(event);
    groupChanged();
  }, 0);
}

function settleRelease(event) {
  const created = live().filter((element) => !taken.has(element.id) && !idsAtPress.has(element.id));
  if (clickArrow) {
    const arrow = live().find((element) => element.id === clickArrow.id);
    if (arrow) finishClickArrow(arrow, event);
    else clickArrow = null;
    return;
  }
  const isClick = Math.hypot(event.clientX - pressAt.x, event.clientY - pressAt.y) < 4;
  if (created.length && isClick && api.getAppState().activeTool.type === "arrow") {
    clickArrow = { id: created[created.length - 1].id };
    return;
  }
  // With the other tools, a click without a drag draws nothing.
  if (created.length && isClick) {
    sceneBeforePress = null;
    changeElements(created.map((element) => element.id), () => ({ isDeleted: true }));
    api.updateScene({ appState: { multiElement: null, newElement: null, selectedLinearElement: null, selectedElementIds: {} }, captureUpdate: "NEVER" });
    return;
  }
  if (created.length) {
    if (sceneBeforePress) {
      record(sceneBeforePress);
      sceneBeforePress = null;
    }
    selectGroup(null);
    // The new shape is selected, so Delete removes it, and immediately editable under the pointer.
    committedSelectedIds = Object.fromEntries(created.map((element) => [element.id, true]));
    api.updateScene({ appState: { selectedElementIds: committedSelectedIds }, captureUpdate: "NEVER" });
    syncDrawHover(event.clientX, event.clientY, event.target);
  } else if (api.getAppState().activeTool.type === "selection") {
    if (api.getAppState().editingTextElement) {
      if (!sceneBeforeText && sceneBeforePress) sceneBeforeText = sceneBeforePress;
      sceneBeforePress = null;
      return;
    }
    if (sceneBeforePress) {
      const beforeVersions = new Map(sceneBeforePress.filter((e) => !e.isDeleted).map((e) => [e.id, e.version]));
      if (live().some((e) => beforeVersions.get(e.id) !== e.version)) record(sceneBeforePress);
      sceneBeforePress = null;
    }
    // A press beside the handles clears the selection; the shape stays in edit mode.
    if (editing && !api.getAppState().selectedElementIds[[...editing][0]]) selectEdited();
    if (editing) {
      post("edited");
      return;
    }
    const selected = api.getAppState().selectedElementIds;
    committedSelectedIds = Object.fromEntries(
      live().filter((e) => selected[e.id] && !taken.has(e.id) && !e.customData?.tildeWireframe).map((e) => [e.id, true])
    );
    if (Object.keys(committedSelectedIds).length) selectGroup(null);
    syncDrawHover(event.clientX, event.clientY, event.target);
  }
}
