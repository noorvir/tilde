// Draw mode: tool lifecycle, shape groups, comment-open shape editing, click-started arrows,
// text-edit undo tracking, deletion/nudging, and pointer press/release coordination.

import { flushSync } from "react-dom";
import { cursorRing, isSelectMode, setMoveCursor, setSelectMode } from "./cursor.js";
import { clearDrawChipOver, handleDrawChipPointer, hideDrawChip, isDrawChip, refreshDrawChip, scheduleDrawChipHide, selectedDrawShape } from "./draw-chip.js";
import { hitDrawAt, isOnEditedShape } from "./draw-geometry.js";
import { enterDrawHover, exitDrawHover, linearEditorFor, liveCommittedSelectedIds, lockNonDrawElements, resetDrawHoverState, restoreActiveDrawTool, syncDrawHover, unlockAllElements } from "./draw-hover.js";
import { activeChipId, drawState, hoveredDrawId, isHoverEditingDraw, isNoToolDragging, isPressed } from "./draw-state.js";
import { api, changeElements, isTextField, live, post, postPointer, taken } from "./scene.js";
import { isHandle, selectGroup } from "./wireframe/chip.js";
import { kindNames } from "./wireframe/components.js";
import { onHistoryRestore, record, setEditableTaken } from "./wireframe/history.js";
import { setLookSuspended } from "./wireframe/look.js";
import { setWireframeTool, wireframeTool } from "./wireframe/mode.js";
import { isOverComponent, isResent, wireframeReleased } from "./wireframe/pointer.js";
import { isWireframeSnapped } from "./wireframe/snap.js";

let sceneBeforeText = null;
// ↩ came: the group's comment opens once there is a group, for up to a second.
let endsGroup = false;
const arrowKeys = new Set(["ArrowUp", "ArrowDown", "ArrowLeft", "ArrowRight"]);
let lastNudgeAt = 0;

setEditableTaken((id) => Boolean(drawState.editing?.has(id)));

onHistoryRestore(() => {
  const wasHoverEditing = resetDrawHoverState({ clearCommitted: true });
  lastNudgeAt = 0;
  if (drawState.editing) {
    selectEdited();
    post("edited");
    return;
  }
  if (isSelectMode) {
    lockNonDrawElements();
    if (!isOverComponent) setMoveCursor("default");
  } else if (wasHoverEditing) {
    restoreActiveDrawTool();
  }
});

// MARK: - Tools and edit mode

export function cancelClickArrow() {
  if (!drawState.clickArrow) return;
  const { id } = drawState.clickArrow;
  drawState.clickArrow = null;
  changeElements([id], () => ({ isDeleted: true }));
  api.updateScene({ appState: { multiElement: null, newElement: null, selectedLinearElement: null, selectedElementIds: {} }, captureUpdate: "NEVER" });
}

// The tool that draws from now on; while a shape is edited, it waits for the end of the edit.
export function useTool(type) {
  drawState.drawingTool = type;
  if (!drawState.editing) api.setActiveTool({ type, locked: true });
}

export function setTool(type, kind) {
  cancelClickArrow();
  setSelectMode(false);
  drawState.press = { kind: "idle" };
  resetDrawHoverState({ clearCommitted: true });
  if (!drawState.editing) unlockAllElements();
  if (type === "wireframe") {
    const wireframeKind = kind && kindNames[kind] ? kind : "card";
    drawState.drawingTool = "wireframe";
    setWireframeTool(wireframeKind);
    api.updateScene({
      appState: {
        currentItemStrokeColor: "transparent", currentItemStrokeStyle: "solid", currentItemStrokeWidth: 1,
        currentItemBackgroundColor: "transparent", currentItemRoundness: "sharp", selectedElementIds: {}, selectedLinearElement: null,
      },
      captureUpdate: "NEVER",
    });
    if (!drawState.editing) api.setActiveTool({ type: "rectangle", locked: true });
    return;
  }
  setWireframeTool(null);
  api.updateScene({
    appState: {
      currentItemStrokeColor: drawState.drawColor, currentItemStrokeStyle: "solid", currentItemStrokeWidth: 2,
      currentItemRoundness: "round", selectedElementIds: {}, selectedLinearElement: null,
    },
    captureUpdate: "NEVER",
  });
  useTool(type);
}

export function setColor(color) {
  drawState.drawColor = color;
  if (wireframeTool) return;
  api.updateScene({ appState: { currentItemStrokeColor: color }, captureUpdate: "NEVER" });
}

// No tool: nothing draws until one is chosen; Draw shapes stay editable via Excalidraw's
// selection tool while wireframe components and taken shapes stay locked out of it.
export function setNoTool() {
  cancelClickArrow();
  setSelectMode(true);
  setWireframeTool(null);
  drawState.press = { kind: "idle" };
  resetDrawHoverState({ clearCommitted: false });
  if (!drawState.editing) {
    lockNonDrawElements();
    api.setActiveTool({ type: "selection" });
    drawState.committedSelectedIds = liveCommittedSelectedIds();
    api.updateScene({
      appState: { selectedElementIds: drawState.committedSelectedIds, selectedLinearElement: linearEditorFor(drawState.committedSelectedIds) },
      captureUpdate: "NEVER",
    });
    refreshDrawChip();
  }
}

// Only these shapes can change, with the handles of the selection tool, and no shape can be drawn.
export function editShapes(ids) {
  resetDrawHoverState({ clearCommitted: true });
  drawState.editing = new Set(ids);
  changeElements(live().filter((element) => !drawState.editing.has(element.id)).map((element) => element.id), () => ({ locked: true }));
  api.setActiveTool({ type: "selection" });
  selectEdited();
}

export function endEditing() {
  if (!drawState.editing) return;
  drawState.editing = null;
  resetDrawHoverState({ clearCommitted: true });
  changeElements(live().map((element) => element.id), () => ({ locked: false }));
  api.updateScene({ appState: { selectedElementIds: {}, selectedLinearElement: null }, captureUpdate: "NEVER" });
  setTool(drawState.drawingTool);
}

export function resetEditing() {
  drawState.editing = null;
  resetDrawHoverState({ clearCommitted: true });
}

function selectEdited() {
  const element = live().find((candidate) => drawState.editing.has(candidate.id));
  const selectedLinearElement = element?.type === "arrow" && drawState.editing.size === 1 ? new globalThis.TildeLinearElementEditor(element) : null;
  const selectedElementIds = Object.fromEntries([...drawState.editing].map((id) => [id, true]));
  api.updateScene({ appState: { selectedElementIds, selectedLinearElement }, captureUpdate: "NEVER" });
}

export function deselect() {
  cancelClickArrow();
  hideDrawChip();
  drawState.committedSelectedIds = {};
  if (drawState.hover.kind === "hovering") {
    exitDrawHover(false, true);
    return;
  }
  api.updateScene({ appState: { selectedElementIds: {}, selectedLinearElement: null }, captureUpdate: "NEVER" });
}

// MARK: - Shape groups and deletion

const labelReach = 24;

function boundsOfElement(element) {
  if (element.type === "arrow" || element.type === "freedraw" || element.type === "line") {
    const pts = element.points;
    if (!pts || !pts.length) return null;
    let minX = Infinity, maxX = -Infinity, minY = Infinity, maxY = -Infinity;
    for (let i = 0; i < pts.length; i++) {
      const x = Math.round(element.x + pts[i][0]);
      const y = Math.round(element.y + pts[i][1]);
      if (x < minX) minX = x;
      if (x > maxX) maxX = x;
      if (y < minY) minY = y;
      if (y > maxY) maxY = y;
    }
    return { minX, minY, maxX, maxY };
  }
  const x = Math.round(element.x);
  const y = Math.round(element.y);
  const w = Math.round(element.width);
  const h = Math.round(element.height);
  return { minX: Math.min(x, x + w), minY: Math.min(y, y + h), maxX: Math.max(x, x + w), maxY: Math.max(y, y + h) };
}

function rectsIntersect(a, b) {
  return a.minX < b.maxX && a.maxX > b.minX && a.minY < b.maxY && a.maxY > b.minY;
}

// Mirrors DrawingShapes.count(of:) in Swift: a text near a shape counts as that shape's label.
function countUntakenShapes(elements) {
  const bodies = [];
  const texts = [];
  for (const element of elements) {
    const box = boundsOfElement(element);
    if (!box) continue;
    if (element.type === "text" && !element.customData?.tildeWireframe) {
      texts.push(box);
    } else {
      bodies.push({
        minX: box.minX - labelReach,
        minY: box.minY - labelReach,
        maxX: box.maxX + labelReach,
        maxY: box.maxY + labelReach,
      });
    }
  }
  let lone = 0;
  for (const textBox of texts) {
    if (!bodies.some((body) => rectsIntersect(body, textBox))) {
      lone += 1;
    }
  }
  return bodies.length + lone;
}

export function groupChanged() {
  if (!api || drawState.isSettling) return;
  const appState = api.getAppState();
  const unfinished = new Set([drawState.clickArrow?.id, appState.newElement?.id, appState.multiElement?.id, appState.editingTextElement?.id]);
  const untaken = live().filter((element) => !taken.has(element.id) && !unfinished.has(element.id));
  // Post wireframe presence and shape count before group presence so Tilde has fresh counts
  // synchronously on Escape without an async JS round-trip.
  const hasWF = !drawState.editing && untaken.some((element) => Boolean(element.customData?.tildeWireframe));
  if (hasWF !== drawState.hasWireframeGroup) {
    drawState.hasWireframeGroup = hasWF;
    post(hasWF ? "hasWireframes" : "noWireframes");
  }
  const shapeCount = (!drawState.editing && untaken.length > 0) ? countUntakenShapes(untaken) : 0;
  if (shapeCount !== drawState.untakenShapeCount) {
    drawState.untakenShapeCount = shapeCount;
    post(`shapeCount:${shapeCount}`);
  }
  const isGroup = !drawState.editing && untaken.length > 0;
  if (isGroup !== drawState.hasGroup) {
    drawState.hasGroup = isGroup;
    post(isGroup ? "group" : "noGroup");
  }
  if (endsGroup && drawState.hasGroup) {
    endsGroup = false;
    post("addComment");
  }
}

export function endGroup() {
  if (drawState.editing) return;
  endsGroup = true;
  setTimeout(groupChanged, 0);
  setTimeout(() => {
    endsGroup = false;
  }, 1000);
}

function deleteDrawIds(ids, exitHoverIfSwitched = false) {
  if (!ids.size) return;
  record();
  for (const id of ids) delete drawState.committedSelectedIds[id];
  const hoveredId = hoveredDrawId();
  const wasHovered = Boolean(hoveredId && ids.has(hoveredId));
  const wasHoverEditing = isHoverEditingDraw();
  const elements = api.getSceneElementsIncludingDeleted().map((element) => {
    if (!ids.has(element.id) && !ids.has(element.containerId)) return element;
    return { ...element, isDeleted: true, version: element.version + 1, versionNonce: Math.floor(Math.random() * 2 ** 31) };
  });
  if (activeChipId() && ids.has(activeChipId())) hideDrawChip();
  api.updateScene({ elements, appState: { selectedElementIds: {}, selectedLinearElement: null }, captureUpdate: "IMMEDIATELY" });
  if (wasHovered || (exitHoverIfSwitched && wasHoverEditing)) exitDrawHover();
}

export function deleteSelected() {
  const selected = api.getAppState().selectedElementIds;
  const ids = new Set(live().filter((element) => selected[element.id] && !taken.has(element.id)).map((element) => element.id));
  deleteDrawIds(ids);
}

export function deleteDrawElement(id) {
  const selected = api.getAppState().selectedElementIds;
  if (selected[id]) {
    deleteSelected();
    return;
  }
  const target = live().find((element) => element.id === id && !taken.has(element.id));
  if (!target) return;
  deleteDrawIds(new Set([id]));
}

export function drawChipPointer(event) {
  handleDrawChipPointer(event, (id) => deleteDrawIds(new Set([id]), true));
}

export function nudgeKey(event) {
  if (!api || isTextField(event.target) || !arrowKeys.has(event.key)) return;
  const selected = api.getAppState().selectedElementIds ?? {};
  const hasDrawSelection = live().some((element) => (
    selected[element.id]
    && (!taken.has(element.id) || drawState.editing?.has(element.id))
    && !element.customData?.tildeWireframe
  ));
  if (!hasDrawSelection) return;
  const now = Date.now();
  if (!event.repeat && now - lastNudgeAt > 500) {
    record();
  }
  lastNudgeAt = now;
  if (drawState.editing) {
    setTimeout(() => {
      if (drawState.editing) post("edited");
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

// MARK: - Text editing undo hooks

// Excalidraw puts the text of a click inside the shape under it; a label starts at the click
// instead. The shapes are out of the scene only while Excalidraw takes the press.
const containerTypes = new Set(["rectangle", "ellipse", "diamond", "arrow"]);
let hiddenForText = [];

export function hideShapesForText(event) {
  const appState = api?.getAppState();
  if (event.button !== 0 || appState?.activeTool.type !== "text" || appState.editingTextElement || drawState.editing) return;
  sceneBeforeText = api.getSceneElementsIncludingDeleted().map((element) => ({ ...element }));
  hiddenForText = live().filter((element) => containerTypes.has(element.type) && !element.customData?.tildeWireframe).map((element) => element.id);
  if (!hiddenForText.length) return;
  setLookSuspended(true);
  changeElements(hiddenForText, () => ({ isDeleted: true }));
  api.updateScene({ appState: { selectedElementIds: {} }, captureUpdate: "NEVER" });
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
      // on unrelated container shapes while text editing starts.
      const changed = currentLive.filter((e) => e.type === "text" && beforeVersions.get(e.id) !== e.version && !taken.has(e.id) && !e.customData?.tildeWireframe);
      const deletedText = beforeLive.some((e) => e.type === "text" && !taken.has(e.id) && !e.customData?.tildeWireframe && !liveIds.has(e.id));
      if (changed.length || deletedText) {
        record(before);
        drawState.committedSelectedIds = Object.fromEntries(changed.map((e) => [e.id, true]));
        api.updateScene({ appState: { selectedElementIds: drawState.committedSelectedIds }, captureUpdate: "NEVER" });
      }
    }
    if (drawState.lastPointer && !isPressed()) {
      syncDrawHover(drawState.lastPointer.x, drawState.lastPointer.y, drawState.lastPointer.target);
    } else if (!isPressed()) {
      exitDrawHover();
      refreshDrawChip();
    }
  }, 0);
}

export function enterEndsText(event) {
  if (event.key !== "Enter" || event.shiftKey || event.metaKey || !event.target.classList?.contains("excalidraw-wysiwyg")) return;
  event.stopPropagation();
  event.preventDefault();
  event.target.blur();
}

export function enterEndsGroup(event) {
  if (event.key !== "Enter" || event.shiftKey || event.metaKey || event.altKey || event.ctrlKey || drawState.editing || isTextField(event.target)) return;
  event.stopPropagation();
  event.preventDefault();
  endGroup();
}

// MARK: - Pointer lifecycle

export function clearPointerPress() {
  drawState.press = { kind: "idle" };
}

// With no tool nothing draws: presses on Draw shapes (or their handles) go to Excalidraw's
// selection tool; presses on empty space are blocked from starting a marquee box and clear selection.
export function blockPressWithNoTool(event) {
  if (!isSelectMode || drawState.editing || isTextField(event.target) || api?.getAppState().editingTextElement) return;
  if (isNoToolDragging()) {
    if (event.type === "pointerup") {
      if (drawState.press.kind === "active") drawState.press.noTool = false;
      else drawState.press = { kind: "idle" };
    }
    return;
  }
  if (event.type === "pointermove") return;
  if (event.type === "pointerdown") {
    const hit = hitDrawAt(event.clientX, event.clientY, event.target, false);
    if (hit) {
      if (event.button === 0) drawState.press = { kind: "noToolDrag" };
      if (event.shiftKey) {
        const committed = liveCommittedSelectedIds();
        resetDrawHoverState({ clearCommitted: false });
        flushSync(() => {
          api.updateScene({ appState: { selectedElementIds: committed, selectedLinearElement: linearEditorFor(committed) }, captureUpdate: "NEVER" });
        });
      } else if (hoveredDrawId() !== hit.id) {
        enterDrawHover(hit, true);
      }
      return;
    }
    event.stopImmediatePropagation();
    event.preventDefault();
    resetDrawHoverState({ clearCommitted: true });
    if (!isOverComponent) setMoveCursor("default");
    api.updateScene({ appState: { selectedElementIds: {}, selectedLinearElement: null }, captureUpdate: "NEVER" });
    return;
  }
  event.stopImmediatePropagation();
  event.preventDefault();
}

const cursorTools = new Set(["arrow", "rectangle", "ellipse", "freedraw", "text"]);

function showCursorRing(event) {
  const hovering = drawState.hover.kind === "hovering";
  const tool = hovering ? "selection" : (wireframeTool ? "rectangle" : drawState.drawingTool);
  const isShown = cursorTools.has(tool) && !isSelectMode && !drawState.editing && !hovering
    && !drawState.clickArrow && !isPressed() && !isWireframeSnapped && !isHandle(event.target) && !isDrawChip(event.target)
    && !api?.getAppState().editingTextElement && !(wireframeTool && isOverComponent);
  cursorRing.style.display = isShown ? "block" : "none";
  if (!isShown) return;
  const color = wireframeTool ? "#2F76FF" : drawState.drawColor;
  cursorRing.style.borderColor = color;
  cursorRing.style.background = `color-mix(in srgb, ${color} 25%, transparent)`;
  cursorRing.style.left = `${event.clientX}px`;
  cursorRing.style.top = `${event.clientY}px`;
}

export function pointerMoved(event) {
  if (!isDrawChip(event.target)) clearDrawChipOver();
  drawState.lastPointer = { x: event.clientX, y: event.clientY, target: event.target };
  postPointer(event.clientX, event.clientY);
  syncDrawHover(event.clientX, event.clientY, event.target);
  showCursorRing(event);
}

export function pointerLeft() {
  clearDrawChipOver();
  drawState.lastPointer = null;
  cursorRing.style.display = "none";
  if (!isPressed()) {
    exitDrawHover();
    const chipId = activeChipId();
    if (chipId && chipId !== selectedDrawShape()?.id) scheduleDrawChipHide();
    else refreshDrawChip();
  }
}

export function pointerPressed(event) {
  const noTool = drawState.press.kind === "noToolDrag";
  hideDrawChip();
  cursorRing.style.display = "none";
  const all = api?.getSceneElementsIncludingDeleted() ?? [];
  const press = {
    kind: "active",
    at: { x: event.clientX, y: event.clientY },
    idsAtPress: new Set(all.map((element) => element.id)),
    sceneBefore: drawState.clickArrow ? null : all.map((element) => ({ ...element })),
    onShape: true,
    noTool,
  };
  if (event.button === 0) {
    drawState.press = press;
  }
  if (drawState.editing && !isOnEditedShape(event.clientX, event.clientY)) {
    press.onShape = false;
    event.stopPropagation();
    event.preventDefault();
    post("clickAway");
    return;
  }
  const appState = api?.getAppState();
  if (!drawState.editing && !isSelectMode && !drawState.clickArrow && !appState?.editingTextElement && event.button === 0) {
    const hit = hitDrawAt(event.clientX, event.clientY, event.target, false);
    if (hit) {
      selectGroup(null);
      if (!isHoverEditingDraw() || hoveredDrawId() !== hit.id) enterDrawHover(hit, true);
    } else if (isHoverEditingDraw()) {
      exitDrawHover(true);
    }
  }
}

function linePoints(start, end) {
  return { x: start.x, y: start.y, width: Math.abs(end.x - start.x), height: Math.abs(end.y - start.y), points: [[0, 0], [end.x - start.x, end.y - start.y]], lastCommittedPoint: null };
}

function finishClickArrow(element, event, sceneBefore) {
  const from = { x: element.x, y: element.y };
  const to = { x: event.clientX, y: event.clientY };
  if (Math.hypot(to.x - from.x, to.y - from.y) < 4) {
    cancelClickArrow();
    return;
  }
  if (sceneBefore) record(sceneBefore);
  drawState.clickArrow = null;
  changeElements([element.id], () => linePoints(from, to));
  drawState.committedSelectedIds = { [element.id]: true };
  api.updateScene({ appState: { multiElement: null, newElement: null, selectedLinearElement: null, selectedElementIds: drawState.committedSelectedIds }, captureUpdate: "NEVER" });
  syncDrawHover(event.clientX, event.clientY, event.target);
}

// Excalidraw applies a drag's moves once a frame; send a move to the release point first so
// fast strokes never end short of the release.
export function moveToRelease(event) {
  if (drawState.press.kind !== "active" || isResent(event) || (event.clientX === drawState.press.at.x && event.clientY === drawState.press.at.y)) return;
  event.target.dispatchEvent(new PointerEvent("pointermove", {
    bubbles: true, cancelable: true, composed: true, view: window,
    clientX: event.clientX, clientY: event.clientY, screenX: event.screenX, screenY: event.screenY,
    pointerId: event.pointerId, pointerType: event.pointerType, isPrimary: event.isPrimary, button: -1, buttons: 1,
    pressure: 0.5, width: event.width, height: event.height,
    shiftKey: event.shiftKey, altKey: event.altKey, ctrlKey: event.ctrlKey, metaKey: event.metaKey,
  }));
}

export function pointerReleased(event) {
  const press = drawState.press;
  drawState.press = { kind: "idle" };
  if (wireframeTool && !isHoverEditingDraw()) {
    // Hold groupChanged until finishWireframeShape converts Excalidraw's raw rectangle into a
    // wireframe component; otherwise onChange posts "group" without "hasWireframes".
    drawState.isSettling = true;
    wireframeReleased(() => {
      drawState.isSettling = false;
      groupChanged();
    });
    return;
  }
  if (press.kind !== "active" || !press.onShape) return;
  if (!drawState.editing && api.getAppState().activeTool.type === "text") return;
  drawState.isSettling = true;
  setTimeout(() => {
    drawState.isSettling = false;
    settleRelease(event, press);
    groupChanged();
  }, 0);
}

function settleRelease(event, press) {
  const created = live().filter((element) => !taken.has(element.id) && !press.idsAtPress.has(element.id));
  if (drawState.clickArrow) {
    const { id, sceneBefore } = drawState.clickArrow;
    const arrow = live().find((element) => element.id === id);
    if (arrow) finishClickArrow(arrow, event, sceneBefore);
    else drawState.clickArrow = null;
    return;
  }
  const isClick = Math.hypot(event.clientX - press.at.x, event.clientY - press.at.y) < 4;
  if (created.length && isClick && api.getAppState().activeTool.type === "arrow") {
    drawState.clickArrow = { id: created[created.length - 1].id, sceneBefore: press.sceneBefore };
    return;
  }
  if (created.length && isClick) {
    changeElements(created.map((element) => element.id), () => ({ isDeleted: true }));
    api.updateScene({ appState: { multiElement: null, newElement: null, selectedLinearElement: null, selectedElementIds: {} }, captureUpdate: "NEVER" });
    return;
  }
  if (created.length) {
    if (press.sceneBefore) record(press.sceneBefore);
    selectGroup(null);
    drawState.committedSelectedIds = Object.fromEntries(created.map((element) => [element.id, true]));
    api.updateScene({ appState: { selectedElementIds: drawState.committedSelectedIds }, captureUpdate: "NEVER" });
    syncDrawHover(event.clientX, event.clientY, event.target);
  } else if (api.getAppState().activeTool.type === "selection") {
    if (api.getAppState().editingTextElement) {
      if (!sceneBeforeText && press.sceneBefore) sceneBeforeText = press.sceneBefore;
      return;
    }
    if (press.sceneBefore) {
      const beforeVersions = new Map(press.sceneBefore.filter((e) => !e.isDeleted).map((e) => [e.id, e.version]));
      if (live().some((e) => beforeVersions.get(e.id) !== e.version)) record(press.sceneBefore);
    }
    if (drawState.editing && !api.getAppState().selectedElementIds[[...drawState.editing][0]]) selectEdited();
    if (drawState.editing) {
      post("edited");
      return;
    }
    const selected = api.getAppState().selectedElementIds;
    drawState.committedSelectedIds = Object.fromEntries(
      live().filter((e) => selected[e.id] && !taken.has(e.id) && !e.customData?.tildeWireframe).map((e) => [e.id, true])
    );
    if (Object.keys(drawState.committedSelectedIds).length) selectGroup(null);
    syncDrawHover(event.clientX, event.clientY, event.target);
  }
}
