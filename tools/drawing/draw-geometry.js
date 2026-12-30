// Pure geometry, bounding boxes, and hit-testing for untaken Draw shapes.

import { api, live, taken } from "./scene.js";
import { drawState, hoveredDrawId } from "./draw-state.js";
import { isHandle } from "./wireframe/chip.js";
import { componentAt } from "./wireframe/components.js";

export function distanceToSegment(x, y, [ax, ay], [bx, by]) {
  const lengthSquared = (bx - ax) ** 2 + (by - ay) ** 2;
  const along = lengthSquared ? Math.max(0, Math.min(1, ((x - ax) * (bx - ax) + (y - ay) * (by - ay)) / lengthSquared)) : 0;
  return Math.hypot(x - ax - along * (bx - ax), y - ay - along * (by - ay));
}

// Left, top, right and bottom of a shape, with the points of a line.
export function boundsOf(element) {
  const pts = element.points;
  if (!pts || !pts.length) {
    const x1 = element.x;
    const x2 = element.x + element.width;
    const y1 = element.y;
    const y2 = element.y + element.height;
    return [x1 < x2 ? x1 : x2, y1 < y2 ? y1 : y2, x1 > x2 ? x1 : x2, y1 > y2 ? y1 : y2];
  }
  const ex = element.x;
  const ey = element.y;
  let minX = ex + pts[0][0];
  let maxX = minX;
  let minY = ey + pts[0][1];
  let maxY = minY;
  for (let i = 1; i < pts.length; i++) {
    const px = ex + pts[i][0];
    const py = ey + pts[i][1];
    if (px < minX) minX = px;
    else if (px > maxX) maxX = px;
    if (py < minY) minY = py;
    else if (py > maxY) maxY = py;
  }
  return [minX, minY, maxX, maxY];
}

// The wings of a line's arrowheads, as Excalidraw draws them: about 25 pt back from the tip,
// 20° to each side, shorter on a short last segment.
export function arrowheadPoints(element) {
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

// Selection outline box around a shape, including arrowheads, stroke, and padding.
export function outlineOf(element) {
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

function distanceToSegmentSq(x, y, ax, ay, bx, by) {
  const dx = bx - ax;
  const dy = by - ay;
  const lengthSquared = dx * dx + dy * dy;
  const along = lengthSquared ? Math.max(0, Math.min(1, ((x - ax) * dx + (y - ay) * dy) / lengthSquared)) : 0;
  const rx = x - ax - along * dx;
  const ry = y - ay - along * dy;
  return rx * rx + ry * ry;
}

// Whether a point is on a shape, within `reach`: near an arrow's line, or in a box around another shape.
export function isOnShape(element, x, y, reach) {
  if (element.type === "arrow") {
    const pts = element.points;
    if (!pts || pts.length < 2) return false;
    const ex = element.x;
    const ey = element.y;
    const reachSq = reach * reach;
    for (let i = 1; i < pts.length; i++) {
      if (distanceToSegmentSq(x, y, ex + pts[i - 1][0], ey + pts[i - 1][1], ex + pts[i][0], ey + pts[i][1]) <= reachSq) return true;
    }
    return false;
  }
  const [left, top, right, bottom] = boundsOf(element);
  return x >= left - reach && x <= right + reach && y >= top - reach && y <= bottom + reach;
}

// Whether a press at this point belongs to the shapes being edited, with room for their handles.
export function isOnEditedShape(x, y) {
  return live().some((element) => drawState.editing.has(element.id) && isOnShape(element, x, y, 18));
}

// Tight stroke/border hit test for a Draw shape so hollow interiors of rectangles and ellipses
// stay free for drawing new shapes inside them.
export function isOnShapeBody(element, x, y, reach = 8) {
  if (element.type === "arrow" || element.type === "line" || element.type === "freedraw") {
    const pts = element.points;
    if (!pts || !pts.length) return false;
    const ex = element.x;
    const ey = element.y;
    if (pts.length === 1) {
      const dx = x - (ex + pts[0][0]);
      const dy = y - (ey + pts[0][1]);
      return dx * dx + dy * dy <= reach * reach;
    }
    const hitReach = Math.max(reach, 10);
    const hitReachSq = hitReach * hitReach;
    for (let i = 1; i < pts.length; i++) {
      if (distanceToSegmentSq(x, y, ex + pts[i - 1][0], ey + pts[i - 1][1], ex + pts[i][0], ey + pts[i][1]) <= hitReachSq) return true;
    }
    return false;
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
export function isOnShapeHandles(element, x, y) {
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
export function isInShapeBox(element, x, y, reach = 8) {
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

export function untakenDrawShapes() {
  const appState = api?.getAppState();
  const unfinished = new Set([drawState.clickArrow?.id, appState?.newElement?.id, appState?.multiElement?.id, appState?.editingTextElement?.id]);
  return live().filter((element) => !taken.has(element.id) && !element.customData?.tildeWireframe && !unfinished.has(element.id));
}

export function hitDrawAt(x, y, target = null, forHover = false) {
  if (isHandle(target)) return null;
  const shapes = untakenDrawShapes();
  if (!shapes.length) return null;
  const wf = componentAt(x, y);

  // Direct hit on a Draw shape's stroke/border/text (Draw paints above wireframes in #root z-index 4).
  const bodyHit = shapes.filter((element) => isOnShapeBody(element, x, y, 8)).pop();
  if (bodyHit) return bodyHit;

  // Hit on resize/endpoint handles of the hovered or selected Draw shape.
  const hoveredId = hoveredDrawId();
  if (hoveredId) {
    const hovered = shapes.find((element) => element.id === hoveredId);
    if (hovered && isOnShapeHandles(hovered, x, y)) return hovered;
  }
  const handleHit = shapes.filter((element) => drawState.committedSelectedIds[element.id] && isOnShapeHandles(element, x, y)).pop();
  if (handleHit) return handleHit;

  if (!forHover || wf) return null;

  // Hover anywhere inside a Draw shape's bounding box (+8px padding) when no wireframe sits under
  // the pointer. Direct stroke/border/text hits and handle hits already won above `wf`.
  return shapes.filter((element) => isInShapeBox(element, x, y, 8)).pop() ?? null;
}

export function isDrawHit(x, y, target = null, allowGlide = false) {
  if (!api || drawState.editing || drawState.clickArrow || api.getAppState().editingTextElement) return false;
  return Boolean(hitDrawAt(x, y, target, allowGlide));
}

export function drawHitAt(x, y) {
  if (!api || drawState.editing || drawState.clickArrow || api.getAppState().editingTextElement) return null;
  return hitDrawAt(x, y, null, false);
}
