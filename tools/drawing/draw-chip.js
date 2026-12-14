// Compact hover pill (Comment + Delete) for untaken Draw shapes, with explicit chip state.

import { cursorRing } from "./cursor.js";
import { boundsOf, outlineOf, untakenDrawShapes } from "./draw-geometry.js";
import { activeChipId, drawState, hoveredDrawId, isPressed } from "./draw-state.js";
import { api, live, post, taken } from "./scene.js";
import { selection, trashIcon } from "./wireframe/chip.js";
import { clamp } from "./wireframe/components.js";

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
let lastDrawChipHTML = "";
let lastDrawChipSize = null;

export const isDrawChip = (target) => Boolean(target?.closest?.("[data-draw-chip]"));
export const isDrawChipAt = (x, y) => isDrawChip(document.elementFromPoint(x, y));

export function cancelDrawChipHide() {
  if (drawState.chip.kind === "hiding") {
    clearTimeout(drawState.chip.timer);
    drawState.chip = { kind: "shown", id: drawState.chip.id, over: false };
  }
}

export function hideDrawChip() {
  if (drawState.chip.kind === "hiding") {
    clearTimeout(drawState.chip.timer);
  }
  drawState.chip = { kind: "hidden" };
  drawChip.style.display = "none";
}

export function scheduleDrawChipHide() {
  if (drawState.chip.kind !== "shown") return;
  const { id } = drawState.chip;
  const timer = setTimeout(() => {
    if (drawState.chip.kind === "hiding" && drawState.chip.timer === timer) {
      drawState.chip = { kind: "hidden" };
      refreshDrawChip();
    }
  }, 220);
  drawState.chip = { kind: "hiding", id, timer };
}

export function clearDrawChipOver() {
  if (drawState.chip.kind === "shown" && drawState.chip.over) {
    drawState.chip = { kind: "shown", id: drawState.chip.id, over: false };
  }
}

function drawChipMarkup(hasComment) {
  const comment = `<span data-draw-action="comment" role="button" aria-label="Comment" title="Comment" style="${drawChipButton}"><svg width="14" height="14" viewBox="0 0 14 14" aria-hidden="true"><path d="M2.5 3.5h9v6h-5l-3 2.5v-2.5h-1z" fill="${hasComment ? "#fff" : "none"}" stroke="#fff" stroke-width="1.3" stroke-linejoin="round"/></svg></span>`;
  const remove = `<span data-draw-action="delete" role="button" aria-label="Delete" title="Delete" style="${drawChipButton}"><svg width="14" height="14" viewBox="0 0 16 16" fill="none" stroke="#fff" stroke-width="1.3" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">${trashIcon}</svg></span>`;
  return `${comment}${remove}`;
}

export function selectedDrawShape() {
  if (!api) return null;
  const shapes = untakenDrawShapes();
  const selected = api.getAppState().selectedElementIds ?? {};
  const liveSelected = shapes.filter((element) => selected[element.id]);
  if (liveSelected.length === 1) return liveSelected[0];
  const committed = shapes.filter((element) => drawState.committedSelectedIds[element.id]);
  return committed.length === 1 ? committed[0] : null;
}

function activeDrawChipElement() {
  if (!api || drawState.editing || isPressed() || drawState.clickArrow || selection.hovered || selection.menu || api.getAppState().editingTextElement) {
    return null;
  }
  const shapes = untakenDrawShapes();
  const hoveredId = hoveredDrawId();
  if (hoveredId) {
    const hovered = shapes.find((element) => element.id === hoveredId);
    if (hovered) return hovered;
  }
  if (drawState.chip.kind === "hiding" || (drawState.chip.kind === "shown" && drawState.chip.over)) {
    const graced = shapes.find((element) => element.id === drawState.chip.id);
    if (graced) return graced;
  }
  return selectedDrawShape();
}

export function showDrawChip(element) {
  if (!element || drawState.editing || isPressed() || drawState.clickArrow || selection.hovered || selection.menu || api?.getAppState().editingTextElement) {
    drawChip.style.display = "none";
    return;
  }
  if (drawState.chip.kind === "hiding") {
    clearTimeout(drawState.chip.timer);
  }
  const over = drawState.chip.kind === "shown" && drawState.chip.id === element.id && drawState.chip.over;
  drawState.chip = { kind: "shown", id: element.id, over };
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
    hideDrawChip();
    return;
  }
  showDrawChip(element);
}

export function openDrawComment(element) {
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

export function handleDrawChipPointer(event, onDelete) {
  if (!isDrawChip(event.target)) return;
  cancelDrawChipHide();
  if (drawState.chip.kind === "shown") {
    drawState.chip = { kind: "shown", id: drawState.chip.id, over: true };
  }
  event.stopImmediatePropagation();
  event.preventDefault();
  cursorRing.style.display = "none";
  if (event.type !== "pointerdown") return;
  const id = activeChipId();
  const element = id ? live().find((candidate) => candidate.id === id && !taken.has(candidate.id) && !candidate.customData?.tildeWireframe) : null;
  if (!element) {
    hideDrawChip();
    return;
  }
  const action = event.target.closest("[data-draw-action]")?.dataset.drawAction;
  if (action === "delete") {
    onDelete(element.id);
    return;
  }
  if (action === "comment") {
    openDrawComment(element);
  }
}
