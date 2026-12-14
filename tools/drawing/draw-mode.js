// Draw mode: the tool, the group of shapes that one comment gets (Esc ends it), the shapes
// that are edited while their comment is open, and the arrow that a click starts.

import { cursorRing, isSelectMode, setSelectMode } from "./cursor.js";
import { api, taken, post, postPointer, live, changeElements, isTextField } from "./scene.js";
import { isHandle } from "./wireframe/chip.js";
import { componentAt, kindNames } from "./wireframe/components.js";
import { record } from "./wireframe/history.js";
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

// A release whose new element Tilde has not yet finished.
let isSettling = false;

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
  if (!editing) {
    const toUnlock = live().filter((element) => element.locked).map((element) => element.id);
    if (toUnlock.length) changeElements(toUnlock, () => ({ locked: false }));
  }
  if (type === "wireframe") {
    const wireframeKind = kind && kindNames[kind] ? kind : "card";
    drawingTool = "wireframe";
    setWireframeTool(wireframeKind);
    api.updateScene({
      appState: {
        currentItemStrokeColor: "transparent", currentItemStrokeStyle: "solid", currentItemStrokeWidth: 1,
        currentItemBackgroundColor: "transparent", currentItemRoundness: "sharp", selectedElementIds: {},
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
      currentItemRoundness: "round", selectedElementIds: {},
    },
    captureUpdate: "NEVER",
  });
  useTool(type);
}

// Only these shapes can change, with the handles of the selection tool, and no shape can be drawn.
export function editShapes(ids) {
  editing = new Set(ids);
  changeElements(live().filter((element) => !editing.has(element.id)).map((element) => element.id), () => ({ locked: true }));
  api.setActiveTool({ type: "selection" });
  selectEdited();
}

export function endEditing() {
  if (!editing) return;
  editing = null;
  changeElements(live().map((element) => element.id), () => ({ locked: false }));
  api.updateScene({ appState: { selectedElementIds: {} }, captureUpdate: "NEVER" });
  setTool(drawingTool);
}

// The session ended: no shape is edited.
export function resetEditing() {
  editing = null;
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
  const isGroup = !editing && untaken.length > 0;
  if (isGroup !== hasGroup) {
    hasGroup = isGroup;
    post(isGroup ? "group" : "noGroup");
  }
  const hasWF = !editing && untaken.some((element) => Boolean(element.customData?.tildeWireframe));
  if (hasWF !== hasWireframeGroup) {
    hasWireframeGroup = hasWF;
    post(hasWF ? "hasWireframes" : "noWireframes");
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
  if (!editing) {
    const toLock = live().filter((element) => (element.customData?.tildeWireframe || taken.has(element.id)) && !element.locked).map((element) => element.id);
    if (toLock.length) changeElements(toLock, () => ({ locked: true }));
    api.setActiveTool({ type: "selection" });
  }
}

// Delete and Backspace in Draw: the selected shapes, with their text, as one change that Undo
// brings back. The shapes of saved notes stay.
export function deleteSelected() {
  const selected = api.getAppState().selectedElementIds;
  const ids = new Set(live().filter((element) => selected[element.id] && !taken.has(element.id)).map((element) => element.id));
  if (!ids.size) return;
  record();
  const elements = api.getSceneElementsIncludingDeleted().map((element) => {
    if (!ids.has(element.id) && !ids.has(element.containerId)) return element;
    return { ...element, isDeleted: true, version: element.version + 1, versionNonce: Math.floor(Math.random() * 2 ** 31) };
  });
  api.updateScene({ elements, appState: { selectedElementIds: {} }, captureUpdate: "IMMEDIATELY" });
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
  api.updateScene({ appState: { selectedElementIds: {} }, captureUpdate: "NEVER" });
}

// With no tool nothing draws: presses on Draw shapes (or their handles) go to Excalidraw's
// selection tool so they can be selected, moved and resized; presses on empty space are blocked
// from starting a marquee box and clear Draw's selection.
export function blockPressWithNoTool(event) {
  if (!isSelectMode || editing) return;
  if (noToolDragging) {
    if (event.type === "pointerup") noToolDragging = false;
    return;
  }
  if (event.type === "pointermove") return;
  if (event.type === "pointerdown") {
    const hitsDraw = Boolean(shapeAt(event.clientX, event.clientY) || isOnSelectedDrawShape(event.clientX, event.clientY));
    if (hitsDraw && !componentAt(event.clientX, event.clientY)) {
      noToolDragging = true;
      return;
    }
    event.stopImmediatePropagation();
    event.preventDefault();
    api.updateScene({ appState: { selectedElementIds: {} }, captureUpdate: "NEVER" });
    return;
  }
  event.stopImmediatePropagation();
  event.preventDefault();
}

export let isPressed = false;

const cursorTools = new Set(["arrow", "rectangle", "ellipse", "freedraw", "text"]);

function showCursorRing(event) {
  const tool = api?.getAppState().activeTool.type;
  const isShown = cursorTools.has(tool) && !isSelectMode && !editing && !clickArrow && !isPressed && !isWireframeSnapped && !isHandle(event.target)
    && !(wireframeTool && isOverComponent);
  cursorRing.style.display = isShown ? "block" : "none";
  if (!isShown) return;
  // Wireframe shapes have their own colours: the ring is Tilde's blue.
  const color = wireframeTool ? "#2F76FF" : api.getAppState().currentItemStrokeColor;
  cursorRing.style.borderColor = color;
  cursorRing.style.background = `color-mix(in srgb, ${color} 25%, transparent)`;
  cursorRing.style.left = `${event.clientX}px`;
  cursorRing.style.top = `${event.clientY}px`;
}

// The pointer moved: Tilde gets its place, and the rings show.
export function pointerMoved(event) {
  postPointer(event.clientX, event.clientY);
  showCursorRing(event);
}

export function pointerLeft() {
  cursorRing.style.display = "none";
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
  const selected = !api || editing || isSelectMode ? {} : api.getAppState().selectedElementIds;
  const boxes = live().filter((element) => selected[element.id] && !element.customData?.tildeWireframe).map(outlineOf);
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

// The Draw shape not taken yet under a point, the top one, for a click with no tool.
export function shapeAt(x, y) {
  return live().filter((element) => !taken.has(element.id) && !element.customData?.tildeWireframe && isOnShape(element, x, y, 8)).pop();
}

// Whether a point hits a currently selected Draw shape or its resize/rotation handles.
export function isOnSelectedDrawShape(x, y) {
  const selected = api?.getAppState().selectedElementIds ?? {};
  return live().some((element) => selected[element.id] && !taken.has(element.id) && !element.customData?.tildeWireframe && isOnShape(element, x, y, 24));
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

export function commitTextHistory(event) {
  if (!event.target?.classList?.contains("excalidraw-wysiwyg") || !sceneBeforeText) return;
  const before = sceneBeforeText;
  sceneBeforeText = null;
  setTimeout(() => {
    const beforeVersions = new Map(before.filter((e) => !e.isDeleted).map((e) => [e.id, e.version]));
    if (live().some((e) => beforeVersions.get(e.id) !== e.version)) record(before);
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
  isPressed = true;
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
  // The new arrow is selected, so Delete removes it.
  api.updateScene({ appState: { multiElement: null, newElement: null, selectedLinearElement: null, selectedElementIds: { [element.id]: true } }, captureUpdate: "NEVER" });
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
  if (wireframeTool) {
    wireframeReleased();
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
    // The new shape is selected, so Delete removes it.
    const selectedElementIds = Object.fromEntries(created.map((element) => [element.id, true]));
    api.updateScene({ appState: { selectedElementIds }, captureUpdate: "NEVER" });
  } else if (api.getAppState().activeTool.type === "selection") {
    if (sceneBeforePress) {
      const beforeVersions = new Map(sceneBeforePress.filter((e) => !e.isDeleted).map((e) => [e.id, e.version]));
      if (live().some((e) => beforeVersions.get(e.id) !== e.version)) record(sceneBeforePress);
      sceneBeforePress = null;
    }
    // A press beside the handles clears the selection; the shape stays in edit mode.
    if (editing && !api.getAppState().selectedElementIds[[...editing][0]]) selectEdited();
    if (editing) post("edited");
  }
}
