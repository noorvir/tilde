// Unified undo and redo for the drawing canvas: snapshots all live elements (both Draw shapes
// and wireframe components) before each change.

import { api, taken } from "../scene.js";
import { showHandles } from "./chip.js";
import { labelled, endLabel } from "./labels.js";

export const wireframeHistory = { undo: [], redo: [] };
let afterRestore = null;
let isEditableTaken = () => false;

export function onHistoryRestore(callback) {
  afterRestore = callback;
}

export function setEditableTaken(predicate) {
  isEditableTaken = predicate;
}

function isHistoryElement(element) {
  return !element.isDeleted && (!taken.has(element.id) || isEditableTaken(element.id));
}

function activeElements(scene) {
  return scene
    .filter(isHistoryElement)
    .map((element) => ({ ...element, locked: false }));
}

function applyOffset(entry) {
  if (!entry.dx && !entry.dy) return entry.elements;
  const { dx, dy } = entry;
  return entry.elements.map((element) => ({ ...element, x: element.x + dx, y: element.y + dy }));
}

export function shiftHistory(dx, dy) {
  for (const stack of [wireframeHistory.undo, wireframeHistory.redo]) {
    for (let i = 0; i < stack.length; i++) {
      stack[i].dx += dx;
      stack[i].dy += dy;
    }
  }
}

export function record(scene = api.getSceneElementsIncludingDeleted()) {
  wireframeHistory.undo.push({ elements: activeElements(scene), dx: 0, dy: 0 });
  if (wireframeHistory.undo.length > 200) wireframeHistory.undo.shift();
  wireframeHistory.redo.length = 0;
}

export function clearHistory() {
  wireframeHistory.undo.length = 0;
  wireframeHistory.redo.length = 0;
}

function restoreScene(from, to) {
  if (labelled) endLabel(true);
  const entry = from.pop();
  if (!entry) return;
  const current = api.getSceneElementsIncludingDeleted();
  to.push({ elements: activeElements(current), dx: 0, dy: 0 });
  // Keep shapes already taken by an earlier note untouched so undo never resurrects or drops them,
  // while still allowing Undo/Redo for shapes actively being edited beside an open comment box.
  const kept = current.filter((element) => !element.isDeleted && taken.has(element.id) && !isEditableTaken(element.id));
  const restored = applyOffset(entry).filter((element) => !taken.has(element.id) || isEditableTaken(element.id));
  api.updateScene({ elements: [...kept, ...restored], appState: { selectedElementIds: {}, selectedLinearElement: null }, captureUpdate: "NEVER" });
  afterRestore?.();
  showHandles();
}

export function undoWireframe() {
  restoreScene(wireframeHistory.undo, wireframeHistory.redo);
}

export function redoWireframe() {
  restoreScene(wireframeHistory.redo, wireframeHistory.undo);
}
