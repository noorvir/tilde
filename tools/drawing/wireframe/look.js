// The look of wireframe components: an SVG over the canvas in the construction style (dashed
// lines, corner ticks, by-kind colours, light fill and faded/blurred screen underneath).
// Each has square corners, a plain inner block in place of its content, the lines that make
// its kind, a label tag at its top left (with a group mark when grouped), and optional centred text.

import { api, live, post, taken } from "../scene.js";
import { clamp, newData, rowsOf } from "./components.js";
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
const unders = node("g");
const tops = node("g");
lookLayer.append(unders, tops);

// Suppresses redundant repaints while Draw's Text tool momentarily hides container shapes.
let suspended = false;
export function setLookSuspended(value) {
  suspended = value;
}

export const tagHeight = 22;

export function tagTop({ y }) {
  return y >= tagHeight + 4 ? y - tagHeight - 4 : y + 4;
}

export function tagWidth(text) {
  return text.length * 7 + 10;
}

const groupMark = { size: 9, room: 12 };
const placeholder = "Add label";

let activeGroup = null;

export function setActiveTag(group) {
  if (group === activeGroup) return;
  activeGroup = group;
  drawLook();
}

function tagText(frame, isGrouped = isInGroup(frame)) {
  const label = frame.customData.label;
  const isActive = frame.groupIds[0] === activeGroup;
  if (label) return { text: label, isPlaceholder: false, isActive, isGrouped, isShown: true };
  return { text: placeholder, isPlaceholder: true, isActive, isGrouped, isShown: !taken.has(frame.id) };
}

const widthOf = (tag) => tagWidth(tag.text) + (tag.isGrouped ? groupMark.room : 0);

export function shownTagWidth(frame) {
  return widthOf(tagText(frame));
}

export function tagAt(x, y) {
  return live().filter((element) => isComponent(element) && !taken.has(element.id) && element.customData.typing !== "label").reverse().find((frame) => {
    const top = tagTop(frame);
    return x >= frame.x && x <= frame.x + shownTagWidth(frame) && y >= top && y <= top + tagHeight;
  });
}

const isComponent = (element) => element.customData?.tildeWireframe && element.customData.tildeWireframe !== "text";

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
  return live().filter((element) => isComponent(element) && element.customData.text && !taken.has(element.id) && element.customData.typing !== "text").reverse().find((frame) => {
    const box = textBox(frame);
    return x >= box.x && x <= box.x + box.width && y >= box.y && y <= box.y + box.height;
  });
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
  const components = [];
  for (let i = 0; i < liveElements.length; i++) {
    const element = liveElements[i];
    const kind = element.customData?.tildeWireframe;
    if (!kind) continue;
    const { key, parent } = element.customData;
    const isGrouped = Boolean(parent) || Boolean(key && parentKeys.has(key));
    components.push({
      id: element.id, version: element.version, kind, rect: element, data: element.customData,
      tag: tagText(element, isGrouped),
    });
  }
  const drawing = api.getAppState().newElement;
  if (wireframeTool && drawing?.type === "rectangle" && !drawing.customData) {
    components.push({
      id: drawing.id, version: drawing.version, kind: wireframeTool, rect: drawing, data: newData(wireframeTool),
      tag: { text: placeholder, isPlaceholder: true, isActive: false, isGrouped: false, isShown: true },
    });
  }

  const shownById = new Map(shown.map((entry) => [entry.id, entry]));
  const next = components.map((component) => {
    const old = shownById.get(component.id);
    const isNested = components.some((other) => other.kind !== "text" && contains(other.rect, component.rect));
    const tagKey = `${component.tag.text} ${component.tag.isActive} ${component.tag.isGrouped} ${component.tag.isShown}`;
    if (old?.version === component.version && old.tagKey === tagKey && old.isNested === isNested) return old;
    return { id: component.id, version: component.version, tagKey, isNested, ...componentNodes(component, isNested) };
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
  sizeLookLayer(components);
  postUnder(components);
}

let lastLookBounds = "";

function sizeLookLayer(components) {
  if (!components.length) {
    if (lastLookBounds !== "none") {
      lastLookBounds = "none";
      lookLayer.style.display = "none";
    }
    return;
  }
  let minX = Infinity, minY = Infinity, maxX = -Infinity, maxY = -Infinity;
  for (let i = 0; i < components.length; i++) {
    const { kind, rect, data, tag } = components[i];
    let x0 = rect.x;
    let y0 = kind === "text" ? rect.y : Math.min(rect.y, tagTop(rect));
    let x1 = rect.x + rect.width;
    let y1 = rect.y + rect.height;
    if (kind !== "text" && tag.isShown) {
      x1 = Math.max(x1, rect.x + widthOf(tag));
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
  if (key === lastLookBounds) return;
  lastLookBounds = key;
  lookLayer.style.display = "";
  lookLayer.style.left = `${bx}px`;
  lookLayer.style.top = `${by}px`;
  lookLayer.style.width = `${bw}px`;
  lookLayer.style.height = `${bh}px`;
  lookLayer.setAttribute("viewBox", `${bx} ${by} ${bw} ${bh}`);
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

function componentNodes({ kind, rect: { x, y, width, height }, data, tag }, isNested) {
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

  if (data.typing !== "label" && tag.isShown) {
    const labelTop = tagTop({ y });
    const color = tag.isPlaceholder ? "rgba(255,255,255,.7)" : "#FFFFFF";
    add("rect", { x, y: labelTop, width: widthOf(tag), height: tagHeight, rx: 6, ry: 6, fill: tag.isActive ? dark : main });
    if (tag.text) {
      const text = add("text", { x: x + 6, y: labelTop + 15, "font-size": 11, fill: color, "font-family": "ui-monospace,Menlo,monospace" });
      text.textContent = tag.text;
    }
    if (tag.isGrouped) {
      const left = x + tagWidth(tag.text) - 2;
      add("path", { "data-group-mark": "", d: `M${left + 0.5} ${labelTop + 7}h6v6h-6zM${left + 3.5} ${labelTop + 10}h6v6h-6z`, fill: "none", stroke: color, "stroke-width": 1 });
    }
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
