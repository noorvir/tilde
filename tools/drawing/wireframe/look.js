// The look of wireframe components: an SVG over the canvas in the construction style (dashed
// lines, corner ticks, by-kind colours, light fill and faded/blurred screen underneath).
// Each has square corners, a plain inner block in place of its content, the lines that make
// its kind, and optional centred text.

import { api, live, post, taken } from "../scene.js";
import { clamp, newData, orderedComponents, rowsOf } from "./components.js";
import { isInGroup } from "./groups.js";
import { wireframeTool } from "./mode.js";

// Each group of kinds has a colour, and a dark one for its edges, inner block and active tag.
const palettes = {
  blue: { name: "blue", main: "#2F7BF6", dark: "#1D5BD8" },
  teal: { name: "teal", main: "#0E9384", dark: "#0A6E63" },
  orange: { name: "orange", main: "#E0660F", dark: "#B34E08" },
};
const paletteOfKind = { table: palettes.teal, list: palettes.teal, button: palettes.orange, dropdown: palettes.orange };

const FILL = 0.06;
const FADE = 0.58;
const STROKE_WIDTH = 1.4;
const DASH = "5 4";

export function paletteOf(kind) {
  return paletteOfKind[kind] ?? palettes.blue;
}

function node(name, attributes = {}) {
  const element = document.createElementNS("http://www.w3.org/2000/svg", name);
  for (const [key, value] of Object.entries(attributes)) element.setAttribute(key, value);
  return element;
}

export const lookLayer = node("svg", { id: "tilde-look", "aria-hidden": "true" });
lookLayer.style.cssText = "position:fixed;left:0;top:0;width:0;height:0;pointer-events:none;z-index:3;overflow:visible;display:none";
const defs = node("defs");
const unders = node("g");
const tops = node("g");
lookLayer.append(defs, unders, tops);

// Suppresses redundant repaints while Draw's Text tool momentarily hides container shapes.
let suspended = false;
export function setLookSuspended(value) {
  suspended = value;
}

export const badgeSize = 22;

export function tagTop({ y }) {
  return y >= badgeSize + 4 ? y - badgeSize - 4 : y + 4;
}

const isComponent = (element) => element.customData?.tildeWireframe && element.customData.tildeWireframe !== "text";

export function shownTagWidth(frame) {
  return isComponent(frame) && isInGroup(frame) ? badgeSize : 0;
}

const OCCLUSION_PAD = 30;

function overlapsRect(a, b) {
  return a.x - OCCLUSION_PAD < b.x + b.width
    && a.x + a.width + OCCLUSION_PAD > b.x
    && a.y - OCCLUSION_PAD < b.y + b.height
    && a.y + a.height + OCCLUSION_PAD > b.y;
}

// Non-text wireframe components stacked above `frame` that overlap its visual bounds (including text).
export function occludersAbove(frame) {
  if (!api || !frame) return [];
  const ordered = orderedComponents(live().filter((element) => Boolean(element.customData?.tildeWireframe)));
  const index = ordered.findIndex((element) => element.id === frame.id);
  if (index < 0) return [];
  const frameBounds = visualBoundsOf({ kind: frame.customData?.tildeWireframe, rect: frame, data: frame.customData ?? {} });
  const result = [];
  for (let i = index + 1; i < ordered.length; i++) {
    const other = ordered[i];
    const kind = other.customData?.tildeWireframe;
    if (kind === "text") continue;
    if (overlapsRect(frameBounds, other)) result.push({ rect: other, isEllipse: kind === "ellipse" });
  }
  return result;
}

export function isPointOccluded(x, y, frame) {
  for (const { rect, isEllipse } of occludersAbove(frame)) {
    if (isEllipse) {
      const rx = rect.width / 2;
      const ry = rect.height / 2;
      if (rx <= 0 || ry <= 0) continue;
      const dx = (x - (rect.x + rx)) / rx;
      const dy = (y - (rect.y + ry)) / ry;
      if (dx * dx + dy * dy <= 1) return true;
    } else if (x >= rect.x && x <= rect.x + rect.width && y >= rect.y && y <= rect.y + rect.height) {
      return true;
    }
  }
  return false;
}

function buildMask(id, bounds, occluders) {
  const mask = node("mask", { id, maskUnits: "userSpaceOnUse", x: bounds.x, y: bounds.y, width: bounds.width, height: bounds.height });
  mask.appendChild(node("rect", { x: bounds.x, y: bounds.y, width: bounds.width, height: bounds.height, fill: "white" }));
  for (const { rect, isEllipse } of occluders) {
    if (isEllipse) {
      mask.appendChild(node("ellipse", { cx: rect.x + rect.width / 2, cy: rect.y + rect.height / 2, rx: rect.width / 2, ry: rect.height / 2, fill: "black" }));
    } else {
      mask.appendChild(node("rect", { x: rect.x, y: rect.y, width: rect.width, height: rect.height, fill: "black" }));
    }
  }
  return mask;
}

const textFont = { size: 13, family: "-apple-system,system-ui,sans-serif" };
const measure = document.createElement("canvas").getContext("2d");
measure.font = `${textFont.size}px ${textFont.family}`;
export const textHeight = 18;

const textWidthCache = new Map();

export function textWidth(text) {
  let width = textWidthCache.get(text);
  if (width !== undefined) return width;
  width = Math.ceil(measure.measureText(text).width);
  if (textWidthCache.size > 512) textWidthCache.clear();
  textWidthCache.set(text, width);
  return width;
}

export function textCentre({ x, y, width, height, customData }) {
  if (customData.tildeWireframe !== "table") return { x: x + width / 2, y: y + height / 2 };
  const { header } = rowsOf("table", { width, height }, customData);
  return { x: x + width / 2, y: y + header / 2 };
}

export function textBox(frame) {
  const centre = textCentre(frame);
  const width = textWidth(frame.customData.text) + 4;
  return { x: centre.x - width / 2, y: centre.y - textHeight / 2, width, height: textHeight };
}

export function textAt(x, y) {
  const ordered = orderedComponents(live().filter((element) => Boolean(element.customData?.tildeWireframe)));
  for (let i = ordered.length - 1; i >= 0; i--) {
    const frame = ordered[i];
    if (!isComponent(frame) || !frame.customData.text || taken.has(frame.id) || frame.customData.typing === "text") continue;
    const box = textBox(frame);
    if (x < box.x || x > box.x + box.width || y < box.y || y > box.y + box.height) continue;
    if (isPointOccluded(x, y, frame)) continue;
    return frame;
  }
  return undefined;
}

function textNode({ x, y, anchor, colour }, text) {
  const textElement = node("text", {
    x, y, "text-anchor": anchor, "dominant-baseline": "central", "font-size": textFont.size, "font-family": textFont.family, fill: colour,
    stroke: "#FFFFFF", "stroke-width": 3, "stroke-linejoin": "round", "paint-order": "stroke",
  });
  textElement.textContent = text;
  return textElement;
}

let shown = [];

export function drawLook() {
  if (!api || suspended) return;
  const liveElements = live();
  const parentKeys = new Set();
  for (let i = 0; i < liveElements.length; i++) {
    const parent = liveElements[i].customData?.parent;
    if (parent) parentKeys.add(parent);
  }
  const wireframeElementsList = orderedComponents(liveElements.filter((element) => Boolean(element.customData?.tildeWireframe)));
  const components = wireframeElementsList.map((element) => {
    const kind = element.customData.tildeWireframe;
    const { key, parent } = element.customData;
    const isGrouped = Boolean(parent) || Boolean(key && parentKeys.has(key));
    return { id: element.id, version: element.version, kind, rect: element, data: element.customData, isGrouped };
  });
  const drawing = api.getAppState().newElement;
  if (wireframeTool && drawing?.type === "rectangle" && !drawing.customData) {
    components.push({
      id: drawing.id, version: drawing.version, kind: wireframeTool, rect: drawing, data: newData(wireframeTool), isGrouped: false,
    });
  }

  const shownById = new Map(shown.map((entry) => [entry.id, entry]));
  const next = components.map((component) => {
    const old = shownById.get(component.id);
    const isNested = components.some((other) => other.kind !== "text" && contains(other.rect, component.rect));
    if (old?.version === component.version && old.isGrouped === component.isGrouped && old.isNested === isNested) return old;
    return { id: component.id, version: component.version, isGrouped: component.isGrouped, isNested, ...componentNodes(component, isNested) };
  });
  const isSameOrder = next.length === shown.length && next.every((entry, index) => entry.id === shown[index].id);
  if (isSameOrder) {
    next.forEach((entry, index) => {
      if (entry === shown[index]) return;
      shown[index].under.replaceWith(entry.under);
      shown[index].top.replaceWith(entry.top);
    });
  } else {
    unders.replaceChildren(...next.map((entry) => entry.under));
    tops.replaceChildren(...next.map((entry) => entry.top));
  }
  shown = next;
  const bounds = sizeLookLayer(components);
  applyOcclusionMasks(components, next, bounds);
  postUnder(components);
}

let lastMaskKey = "";

function visualBoundsOf({ kind, rect, data }) {
  if (!data.text) return rect;
  let x0 = rect.x;
  let y0 = rect.y;
  let x1 = rect.x + rect.width;
  let y1 = rect.y + rect.height;
  if (kind === "text") {
    x1 = Math.max(x1, rect.x + textWidth(data.text) + 8);
  } else {
    const box = textBox(rect);
    x0 = Math.min(x0, box.x);
    x1 = Math.max(x1, box.x + box.width);
    y0 = Math.min(y0, box.y);
    y1 = Math.max(y1, box.y + box.height);
  }
  return { x: x0, y: y0, width: x1 - x0, height: y1 - y0 };
}

function applyOcclusionMasks(components, entries, bounds) {
  if (!bounds) {
    if (lastMaskKey) {
      lastMaskKey = "";
      defs.replaceChildren();
    }
    return;
  }
  const masks = [];
  const maskSpecs = [];
  for (let i = 0; i < components.length; i++) {
    const component = components[i];
    const componentBounds = visualBoundsOf(component);
    const occluders = [];
    for (let j = i + 1; j < components.length; j++) {
      const other = components[j];
      if (other.kind === "text") continue;
      if (overlapsRect(componentBounds, other.rect)) {
        occluders.push({ rect: other.rect, isEllipse: other.kind === "ellipse" });
      }
    }
    const entry = entries[i];
    if (occluders.length) {
      const id = `tilde-occ-${i}`;
      const spec = `${id}:${occluders.map(({ rect, isEllipse }) => `${rect.x},${rect.y},${rect.width},${rect.height},${isEllipse ? 1 : 0}`).join(";")}`;
      maskSpecs.push(spec);
      masks.push({ id, occluders });
      const attr = `url(#${id})`;
      if (entry.under.getAttribute("mask") !== attr) entry.under.setAttribute("mask", attr);
      if (entry.top.getAttribute("mask") !== attr) entry.top.setAttribute("mask", attr);
    } else {
      if (entry.under.hasAttribute("mask")) entry.under.removeAttribute("mask");
      if (entry.top.hasAttribute("mask")) entry.top.removeAttribute("mask");
    }
  }
  const key = `${bounds.x},${bounds.y},${bounds.width},${bounds.height}|${maskSpecs.join("|")}`;
  if (key === lastMaskKey) return;
  lastMaskKey = key;
  defs.replaceChildren(...masks.map(({ id, occluders }) => buildMask(id, bounds, occluders)));
}

let lastLookBounds = "";
let currentLookBounds = null;

function sizeLookLayer(components) {
  if (!components.length) {
    if (lastLookBounds !== "none") {
      lastLookBounds = "none";
      currentLookBounds = null;
      lookLayer.style.display = "none";
    }
    return null;
  }
  let minX = Infinity, minY = Infinity, maxX = -Infinity, maxY = -Infinity;
  for (let i = 0; i < components.length; i++) {
    const { kind, rect, data, isGrouped } = components[i];
    let x0 = rect.x;
    let y0 = rect.y;
    let x1 = rect.x + rect.width;
    let y1 = rect.y + rect.height;
    if (kind !== "text" && isGrouped) {
      y0 = Math.min(y0, tagTop(rect));
      x1 = Math.max(x1, rect.x + badgeSize);
    }
    if (data.text) {
      if (kind === "text") {
        x1 = Math.max(x1, rect.x + textWidth(data.text) + 8);
      } else {
        const box = textBox(rect);
        x0 = Math.min(x0, box.x);
        x1 = Math.max(x1, box.x + box.width);
        y0 = Math.min(y0, box.y);
        y1 = Math.max(y1, box.y + box.height);
      }
    }
    if (x0 < minX) minX = x0;
    if (y0 < minY) minY = y0;
    if (x1 > maxX) maxX = x1;
    if (y1 > maxY) maxY = y1;
  }
  const pad = 16;
  const bx = Math.floor(minX - pad);
  const by = Math.floor(minY - pad);
  const bw = Math.max(1, Math.ceil(maxX + pad) - bx);
  const bh = Math.max(1, Math.ceil(maxY + pad) - by);
  const key = `${bx},${by},${bw},${bh}`;
  if (key !== lastLookBounds) {
    lastLookBounds = key;
    currentLookBounds = { x: bx, y: by, width: bw, height: bh };
    lookLayer.style.display = "";
    lookLayer.style.left = `${bx}px`;
    lookLayer.style.top = `${by}px`;
    lookLayer.style.width = `${bw}px`;
    lookLayer.style.height = `${bh}px`;
    lookLayer.setAttribute("viewBox", `${bx} ${by} ${bw} ${bh}`);
  }
  return currentLookBounds;
}

function contains(outer, inner) {
  const isLarger = outer.width * outer.height > inner.width * inner.height;
  return isLarger && outer.x <= inner.x && outer.y <= inner.y && outer.x + outer.width >= inner.x + inner.width && outer.y + outer.height >= inner.y + inner.height;
}

let sentUnder = "[]";

function postUnder(components) {
  const shapes = components.filter(({ kind, data }) => kind !== "text" && data.filled !== false).map(({ kind, rect }) => {
    const values = [rect.x, rect.y, rect.width, rect.height].map((value) => Math.round(value * 10) / 10);
    return [...values, kind === "ellipse" ? 1 : 0];
  });
  const text = JSON.stringify(shapes);
  if (text === sentUnder) return;
  sentUnder = text;
  post(`under:${text}`);
}

function componentNodes({ kind, rect: { x, y, width, height }, data, isGrouped }, isNested) {
  const { main, dark } = paletteOf(kind);
  const under = node("g");
  const top = node("g");
  const add = (name, attributes) => top.appendChild(node(name, attributes));
  if (kind === "text") {
    if (data.typing !== "text") top.append(textNode({ x: x + 2, y: y + height / 2, anchor: "start", colour: dark }, data.text));
    return { under, top };
  }
  const isEllipse = kind === "ellipse";
  const isFilled = data.filled !== false;
  const borders = data.borders ?? [];
  const shape = (attributes) => {
    if (isEllipse) return node("ellipse", { cx: x + width / 2, cy: y + height / 2, rx: width / 2, ry: height / 2, ...attributes });
    return node("rect", { x, y, width, height, ...attributes });
  };
  const line = (x1, y1, x2, y2, lineWidth = 1) => add("line", { x1, y1, x2, y2, stroke: main, "stroke-width": lineWidth, "stroke-dasharray": DASH });
  const pad = clamp(Math.min(width, height) * 0.2, 4, 12);
  const innerBox = (boxWidth) => {
    const boxHeight = height - 2 * pad;
    if (!isFilled || boxWidth < 4 || boxHeight < 4) return;
    const tint = { fill: dark, "fill-opacity": FILL * 0.6 };
    if (isEllipse) add("ellipse", { cx: x + width / 2, cy: y + height / 2, rx: boxWidth / 2, ry: boxHeight / 2, ...tint });
    else add("rect", { x: x + pad, y: y + pad, width: boxWidth, height: boxHeight, ...tint });
  };

  if (isFilled) under.append(shape({ fill: "#FFFFFF", "fill-opacity": FADE }));
  if (isNested) drawGap({ x, y, width, height }, borders, isEllipse, { add });
  if (isFilled) {
    top.append(shape({ fill: main, "fill-opacity": FILL }));
  }
  drawBorders({ x, y, width, height }, borders, isEllipse, { top, add, line, shape, main });

  if (kind === "table") {
    const { header, rows, columns } = rowsOf(kind, { width, height }, data);
    const row = (height - header) / rows;
    const column = width / columns;
    line(x, y + header, x + width, y + header, STROKE_WIDTH);
    for (let index = 1; index < rows; index++) line(x, y + header + index * row, x + width, y + header + index * row);
    for (let index = 1; index < columns; index++) line(x + index * column, y, x + index * column, y + height);
  } else if (kind === "list") {
    const { rows } = rowsOf(kind, { width, height }, data);
    const row = height / rows;
    for (let index = 1; index < rows; index++) line(x, y + index * row, x + width, y + index * row);
  } else if (kind === "dropdown") {
    innerBox(width - 34 - 2 * pad);
    add("path", { d: `M${x + width - 22} ${y + height / 2 - 3}l6 6 6-6`, fill: "none", stroke: dark, "stroke-width": 1.5 });
    line(x + width - 34, y, x + width - 34, y + height);
  } else if (kind === "button") {
    if (width > 12 && height > 12) add("rect", { x: x + 6, y: y + 6, width: width - 12, height: height - 12, fill: main, "fill-opacity": Math.min(1, 0.25 + FILL * 2) });
  } else {
    innerBox(width - 2 * pad);
  }

  if (data.text && data.typing !== "text") {
    const centre = textCentre({ x, y, width, height, customData: data });
    top.append(textNode({ ...centre, anchor: "middle", colour: dark }, data.text));
  }
  if (isGrouped) {
    const topY = tagTop({ y });
    add("rect", { x, y: topY, width: badgeSize, height: badgeSize, rx: 6, ry: 6, fill: main });
    add("path", {
      "data-group-mark": "",
      d: `M${x + 6.5} ${topY + 6.5}h6v6h-6zM${x + 9.5} ${topY + 9.5}h6v6h-6z`,
      fill: "none", stroke: "#FFFFFF", "stroke-width": 1.1,
    });
  }
  return { under, top };
}

function drawGap({ x, y, width, height }, borders, isEllipse, { add }) {
  if (!borders.length) return;
  const gap = { fill: "none", stroke: "#FFFFFF", "stroke-width": 2.5 };
  const out = STROKE_WIDTH / 2 + 1.25;
  const left = x - out;
  const top = y - out;
  const right = x + width + out;
  const bottom = y + height + out;
  if (isEllipse) {
    add("ellipse", { cx: x + width / 2, cy: y + height / 2, rx: width / 2 + out, ry: height / 2 + out, ...gap });
  } else if (borders.length === 4) {
    add("rect", { x: left, y: top, width: right - left, height: bottom - top, ...gap });
  } else {
    const end = 1.25;
    const sides = { top: [left - end, top, right + end, top], bottom: [left - end, bottom, right + end, bottom], left: [left, top - end, left, bottom + end], right: [right, top - end, right, bottom + end] };
    for (const side of borders) {
      const [x1, y1, x2, y2] = sides[side];
      add("line", { x1, y1, x2, y2, ...gap });
    }
  }
}

function drawBorders({ x, y, width, height }, borders, isEllipse, { top, add, line, shape, main }) {
  if (!borders.length) return;
  const right = x + width;
  const bottom = y + height;
  if (isEllipse) {
    top.append(shape({ fill: "none", stroke: main, "stroke-width": STROKE_WIDTH, "stroke-dasharray": DASH }));
  } else if (borders.length === 4) {
    add("rect", { x, y, width, height, fill: "none", stroke: main, "stroke-width": STROKE_WIDTH, "stroke-dasharray": DASH });
  } else {
    const sides = { top: [x, y, right, y], bottom: [x, bottom, right, bottom], left: [x, y, x, bottom], right: [right, y, right, bottom] };
    for (const side of borders) line(...sides[side], STROKE_WIDTH);
  }
  const corners = [[x, y, 1, 1, "top", "left"], [right, y, -1, 1, "top", "right"], [x, bottom, 1, -1, "bottom", "left"], [right, bottom, -1, -1, "bottom", "right"]];
  for (const [cornerX, cornerY, signX, signY, sideY, sideX] of corners) {
    if (!isEllipse && !(borders.includes(sideY) && borders.includes(sideX))) continue;
    const d = `M${cornerX - 6 * signX} ${cornerY}H${cornerX + 10 * signX}M${cornerX} ${cornerY - 6 * signY}V${cornerY + 10 * signY}`;
    add("path", { d, stroke: main, "stroke-width": 1.5, fill: "none" });
  }
}
