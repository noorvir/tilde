// The bridge to Tilde: the functions that Tilde calls, and the keys and the focus that Tilde
// must know of.

import { isContextMenuOpen } from "./context-menu.js";
import { isSelectMode, setOverLabel } from "./cursor.js";
import { isDrawChipAt } from "./draw-chip.js";
import { isDrawHit } from "./draw-geometry.js";
import { clearDrawHover, drawSelection } from "./draw-hover.js";
import { cancelClickArrow, setTool, editShapes, endEditing, resetEditing, setColor, setNoTool, deselect, endGroup, pointerLeft, groupChanged } from "./draw-mode.js";
import { drawState, isNoToolDragging } from "./draw-state.js";
import { api, taken, post, live, changeElements, describe, withGroups, isTextField } from "./scene.js";
import { selection, showHandles } from "./wireframe/chip.js";
import { frameOf } from "./wireframe/components.js";
import { clearHistory, undoWireframe, redoWireframe } from "./wireframe/history.js";
import { drawLook } from "./wireframe/look.js";
import { setWireframeIcons, setWireframeTool, setLastDrawnGroup, resetWireframeSession, restoreWireframe, finishEdits, setComponentComment } from "./wireframe/mode.js";
import { snapAgain, takesPointer as wireframeTakesPointer, pointerCameBack, pointerWentThrough as wireframePointerWentThrough } from "./wireframe/pointer.js";
import { setSnapTargets, showGuides, hideGuides } from "./wireframe/snap.js";
import { setWireframeWindow } from "./wireframe/window.js";

function shapesOf(ids) {
  const wanted = new Set(ids);
  return JSON.stringify(live().filter((element) => wanted.has(element.id)).map(describe));
}

function clear() {
  resetEditing();
  resetWireframeSession();
  taken.clear();
  api.updateScene({ elements: [], captureUpdate: "NEVER" });
  api.history.clear();
  drawLook();
  drawSelection();
  groupChanged();
}

// The shapes drawn and not taken yet, as `takeNewShapes` gives them; they stay as they are.
function newShapes() {
  return JSON.stringify(live().filter((element) => !taken.has(element.id)).map(describe));
}

// The shapes drawn since the last call, in points from the top left of the canvas.
function takeNewShapes() {
  const editor = document.querySelector(".excalidraw-wysiwyg");
  if (editor) editor.blur();
  finishEdits();
  setLastDrawnGroup(null);
  const elements = live().filter((element) => !taken.has(element.id));
  if (!elements.length) return "[]";
  elements.forEach((element) => taken.add(element.id));
  // No outline in the note's pictures.
  clearDrawHover(true);
  api.updateScene({ appState: { selectedElementIds: {}, selectedLinearElement: null }, captureUpdate: "NEVER" });
  drawSelection();
  api.history.clear();
  clearHistory();
  drawLook();
  groupChanged();
  return JSON.stringify(elements.map(describe));
}

function undoCanvas() {
  undoWireframe();
}

function redoCanvas() {
  redoWireframe();
}

// With the other elements of each shape's group.
function remove(ids) {
  changeElements(withGroups(ids), () => ({ isDeleted: true }));
}

// Removes all untaken shapes in place without serializing them back to Swift.
function discardNewShapes() {
  const ids = live().filter((element) => !taken.has(element.id)).map((element) => element.id);
  if (ids.length) remove(ids);
}

// The lines under the pointer, which Tilde found after the pointer got there.
function setSnapTargetsHere(targets) {
  setSnapTargets(targets);
  snapAgain();
}

// Whether a canvas-owned item (shape stroke/handle/chip, wireframe component/handle, open
// context menu, or active text editor) is at this point, in points from the top left of the canvas.
function hasCanvasItem(x, y) {
  if (isContextMenuOpen() || api?.getAppState().editingTextElement) return true;
  return wireframeTakesPointer(x, y) || isNoToolDragging() || isDrawChipAt(x, y) || isDrawHit(x, y, null, false);
}

// Whether a press at this point, in points from the top left of the canvas, is for the page.
// With a tool, every press is; with none, only presses on wireframe components, their handles,
// or Draw shapes' strokes/handles/chip (letting hollow interiors pass through to apps behind).
function takesPointer(x, y) {
  if (!isSelectMode) return true;
  return hasCanvasItem(x, y);
}

// The pointer went through the canvas to a window behind, such as one of Tilde's own.
function pointerWentThrough(isPress) {
  pointerLeft();
  if (isPress) deselect();
  wireframePointerWentThrough(isPress);
}

const previewBackground = document.createElement("img");
previewBackground.style.cssText = "position:fixed;left:0;top:0;z-index:1;pointer-events:none";

// Renders a fixed composition over a background image for UI contract tests.
async function showPreview({ shapes, state, background, size: [width, height] }) {
  resetWireframeSession();
  setWireframeTool("card");
  api.updateScene({ elements: [], captureUpdate: "NEVER" });
  restoreWireframe({ shapes, origin: [0, 0] });
  const [first, ...rest] = api.getSceneElements().filter((element) => element.customData?.tildeWireframe);
  const group = first?.groupIds[0] ?? null;
  const frame = group ? frameOf(group) : null;
  selection.menu = state === "borders" ? "kinds" : null;
  selection.hovered = state === "hovered" || state === "dragging" ? group : null;
  selection.selected = state === "selected" || state === "several" || state === "borders" ? group : null;
  selection.more = state === "several" ? rest.slice(0, 2).map((element) => element.groupIds[0]) : [];
  hideGuides();
  if (state === "dragging" && frame) {
    showGuides({ value: frame.x, own: true }, { value: frame.y }, { x: frame.x, y: frame.y });
  }
  showHandles();
  drawLook();
  const image = new Image();
  image.src = background;
  await image.decode();
  Object.assign(previewBackground.style, { width: `${width}px`, height: `${height}px` });
  previewBackground.src = background;
  if (!previewBackground.isConnected) document.body.prepend(previewBackground);
}

window.tildeDraw = {
  setTool, editShapes, endEditing, endGroup, setOverLabel, setColor, setNoTool, deselect,
  shapesOf, clear, newShapes, takeNewShapes, remove, discardNewShapes, takesPointer, hasCanvasItem, pointerWentThrough, pointerCameBack,
  setWireframeIcons, resetWireframe: resetWireframeSession, setComponentComment, undoCanvas, redoCanvas, restoreWireframe,
  setWireframeWindow, setSnapTargets: setSnapTargetsHere, showPreview,
};

// Tilde takes its own keys before the page; it must know when a text field here has the
// keyboard.
export function focusChanged(event) {
  post(event.type === "focusin" && isTextField(event.target) ? "typing" : "notTyping");
}

// Excalidraw's own one-key tools would change the tool behind the HUD's back.
export function swallowToolKey(event) {
  if (isTextField(event.target) || event.metaKey || event.ctrlKey || event.altKey) return;
  if (/^[a-z0-9 ]$/i.test(event.key)) {
    event.stopPropagation();
    event.preventDefault();
  }
}

// Esc reaches Tilde unless the style menu or an in-progress click-arrow is open.
export function escapePressed(event) {
  if (event.key !== "Escape") return;
  if (isTextField(event.target)) return;
  event.preventDefault();
  if (selection.menu) {
    event.stopPropagation();
    selection.menu = null;
    showHandles();
    return;
  }
  if (drawState.clickArrow) {
    event.stopPropagation();
    cancelClickArrow();
    return;
  }
  groupChanged();
  post("escape");
}
