// Wireframe tool state inside Draw mode: wireframe components coexist on the same canvas as
// arrows, shapes and text. Choosing the Wireframe tool draws a Card (whose chip switches its
// kind); switching to another Draw tool keeps all wireframe components on screen.

import { convertToExcalidrawElements, restoreElements } from "@excalidraw/excalidraw";
import { isSelectMode, setMoveCursor } from "../cursor.js";
import { isHoveringDraw as hasHoveredDrawShape } from "../draw-state.js";
import { api, taken, live, changeElements, isTextField, post } from "../scene.js";
import { selection, setKindIcons, deleteComponent, selectGroup, showHandles, hideHandles } from "./chip.js";
import { kindNames, kindKeys, wireframeElements, frameOf, changedKind, rebuild } from "./components.js";
import { clearHistory, record, undoWireframe, redoWireframe } from "./history.js";
import { labelled, endLabel } from "./labels.js";
import { stopAdjusting } from "./pointer.js";
import { hideGuides } from "./snap.js";
import { windowOutline, setWireframeWindow } from "./window.js";

// Active wireframe kind being drawn ("card" when the Wireframe tool is chosen), or null when
// another Draw tool or no tool is active.
export let wireframeTool = null;
let lastDrawnGroup = null;

export function setLastDrawnGroup(group) {
  lastDrawnGroup = group;
}

const shortcutToKind = Object.fromEntries(Object.entries(kindKeys).map(([kind, letter]) => [letter.toLowerCase(), kind]));

export function setWireframeTool(kind) {
  wireframeTool = kind;
  hideGuides();
  if (!kind) {
    stopAdjusting();
    if (labelled) endLabel(true);
    selectGroup(null);
    hideHandles();
    setMoveCursor("");
  }
}

export function setWireframeIcons(icons) {
  if (icons) setKindIcons(icons);
}

export function hasWireframes() {
  return live().some((element) => Boolean(element.customData?.tildeWireframe) && !taken.has(element.id));
}

// Wireframe handles and selection are interactive while the Wireframe tool is chosen or while
// any wireframe component is on the canvas.
export function isWireframeEditing() {
  return Boolean(wireframeTool) || hasWireframes();
}

export function resetWireframeSession() {
  wireframeTool = null;
  lastDrawnGroup = null;
  stopAdjusting();
  selectGroup(null);
  if (labelled) endLabel(false);
  hideHandles();
  hideGuides();
  setWireframeWindow(null);
  setMoveCursor("");
  clearHistory();
}

export function setComponentComment(group, text) {
  const comment = (text ?? "").trim() || undefined;
  const frame = frameOf(group);
  if (frame) {
    if (comment !== frame.customData.comment) {
      record();
      rebuild(group, frame, { ...frame.customData, comment });
    }
    showHandles();
    return;
  }
  const element = live().find((candidate) => candidate.id === group && !taken.has(candidate.id) && !candidate.customData?.tildeWireframe);
  if (!element) return;
  if (comment !== element.customData?.comment) {
    record();
    const nextCustomData = { ...(element.customData ?? {}) };
    if (comment) nextCustomData.comment = comment;
    else delete nextCustomData.comment;
    changeElements([element.id], () => ({ customData: Object.keys(nextCustomData).length ? nextCustomData : undefined }));
  }
}

// Restores a saved wireframe or mixed drawing note back onto the canvas for editing.
export function restoreWireframe({ shapes, origin: [left, top] }) {
  const elements = shapes.flatMap((shape) => {
    const isWireframeShape = !shape.color && (Boolean(kindNames[shape.type]) || shape.type === "text");
    if (isWireframeShape) {
      const [x, y, width, height] = shape.rect;
      const data = Object.fromEntries(
        ["text", "comment", "borders", "rows", "columns", "filled", "radius", "key", "parent"]
          .filter((key) => shape[key] !== undefined)
          .map((key) => [key, shape[key]])
      );
      const kind = shape.type === "rectangle" ? "card" : shape.type;
      return wireframeElements(kind, { x: x + left, y: y + top, width, height }, data);
    }
    const color = shape.color ?? "#2F76FF";
    const withComment = (built) => (shape.comment ? built.map((element) => ({ ...element, customData: { ...(element.customData ?? {}), comment: shape.comment } })) : built);
    if (shape.type === "arrow" && shape.from && shape.to) {
      const pts = shape.points?.length >= 2 ? shape.points : [shape.from, shape.to];
      const [x1, y1] = pts[0];
      const rel = pts.map(([px, py]) => [px - x1, py - y1]);
      return withComment(convertToExcalidrawElements([{
        type: "arrow", x: x1 + left, y: y1 + top,
        points: rel,
        strokeColor: color, strokeWidth: 2, roughness: 0,
      }]));
    }
    if (shape.type === "freehand" && shape.points?.length) {
      const [x0, y0] = shape.points[0];
      const points = shape.points.map(([px, py]) => [px - x0, py - y0]);
      return withComment(restoreElements([{
        type: "freedraw", x: x0 + left, y: y0 + top, points,
        pressures: [], simulatePressure: true,
        strokeColor: color, strokeWidth: 2, roughness: 0,
      }], null, { refreshDimensions: true }));
    }
    if (shape.type === "line" && shape.points?.length >= 2) {
      const [x0, y0] = shape.points[0];
      const points = shape.points.map(([px, py]) => [px - x0, py - y0]);
      return withComment(convertToExcalidrawElements([{
        type: "line", x: x0 + left, y: y0 + top, points,
        strokeColor: color, strokeWidth: 2, roughness: 0,
      }]));
    }
    if ((shape.type === "rectangle" || shape.type === "ellipse" || shape.type === "diamond") && shape.rect) {
      const [x, y, width, height] = shape.rect;
      const roundness = shape.type === "rectangle" ? { type: 3 } : undefined;
      return withComment(convertToExcalidrawElements([{
        type: shape.type, x: x + left, y: y + top, width, height,
        strokeColor: color, strokeWidth: 2, roughness: 0,
        ...(roundness ? { roundness } : {}),
      }]));
    }
    if (shape.type === "text" && shape.rect && shape.text) {
      const [x, y, , height] = shape.rect;
      const lines = Math.max(1, shape.text.split("\n").length);
      const fontSize = typeof shape.fontSize === "number" && shape.fontSize > 0
        ? shape.fontSize
        : (height > 0 ? Math.max(8, Math.round(height / (lines * 1.15))) : 20);
      return withComment(convertToExcalidrawElements([{
        type: "text", x: x + left, y: y + top, text: shape.text,
        strokeColor: color, fontFamily: 2, fontSize,
      }]));
    }
    return [];
  });
  api.updateScene({ elements: [...api.getSceneElementsIncludingDeleted(), ...elements], captureUpdate: "NEVER" });
  clearHistory();
}

let sentVersion = "";

export function postChange() {
  const version = api.getSceneElementsIncludingDeleted().map((element) => `${element.id}:${element.version}:${element.isDeleted ? 1 : 0}`).join(",");
  if (version === sentVersion) return;
  sentVersion = version;
  post("canvasChanged");
}

export function finishEdits() {
  if (labelled) endLabel(true);
  selectGroup(null);
  hideHandles();
  hideGuides();
  windowOutline.style.display = "none";
}

// ⌘Z / ⇧⌘Z undo and redo the unified scene; Delete removes a hovered or selected wireframe
// component; single-letter shortcuts (S, C, O, B, G, L, D) switch the hovered, selected, or
// last-drawn wireframe component's kind.
export function keyPressed(event) {
  if (isTextField(event.target)) return;
  const isUndo = event.metaKey && event.key.toLowerCase() === "z";
  if (isUndo) {
    event.stopImmediatePropagation();
    event.preventDefault();
    if (event.shiftKey) redoWireframe();
    else undoWireframe();
    return;
  }
  if (!isWireframeEditing()) return;
  const target = selection.hovered ?? (hasHoveredDrawShape() ? null : selection.selected);
  const isDelete = (event.key === "Backspace" || event.key === "Delete") && !hasHoveredDrawShape() && target;
  if (isDelete) {
    event.stopImmediatePropagation();
    event.preventDefault();
    deleteComponent(target);
    return;
  }
  if (event.metaKey || event.ctrlKey || event.altKey) return;
  const kind = shortcutToKind[event.key.toLowerCase()];
  if (!kind) return;
  const group = target ?? (wireframeTool ? lastDrawnGroup : null);
  const frame = group ? frameOf(group) : null;
  if (!frame || frame.customData.tildeWireframe === "text" || taken.has(frame.id)) return;
  event.stopImmediatePropagation();
  event.preventDefault();
  if (frame.customData.tildeWireframe !== kind) {
    record();
    rebuild(group, frame, changedKind(frame, kind));
    selection.menu = null;
    showHandles();
  }
}
