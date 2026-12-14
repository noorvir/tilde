// What a wireframe component is: its kinds, its data, and the components in the scene. Each
// component is one element in a group of its own, made again whole when its place or its data
// changes; wireframe/look.js draws it.

import { convertToExcalidrawElements } from "@excalidraw/excalidraw";
import { api, taken, live } from "../scene.js";

// In the bar's order. Rectangle is only for older notes, which show it as Card.
export const kindNames = {
  section: "Section", card: "Card", ellipse: "Circle", button: "Button", table: "Table", list: "List", dropdown: "Dropdown", rectangle: "Rectangle",
};
export const kindOrder = ["section", "card", "ellipse", "button", "table", "list", "dropdown"];
export const kindKeys = { section: "S", card: "C", ellipse: "O", button: "B", table: "G", list: "L", dropdown: "D" };

export const clamp = (value, low, high) => Math.max(low, Math.min(high, value));

// The rows (and a table's header and columns) of a component: as many as `data` says, else as
// many as fit its size. They always fill it.
export function rowsOf(kind, { width, height }, data) {
  if (kind === "table") {
    const header = clamp(height * 0.14, 18, 34);
    const rows = data.rows ?? clamp(Math.round((height - header) / 32), 1, 30);
    return { header, rows, columns: data.columns ?? clamp(Math.floor(width / 110), 2, 5) };
  }
  return { rows: data.rows ?? clamp(Math.round(height / 40), 1, 30) };
}

export const allBorders = ["top", "right", "bottom", "left"];
// A new ellipse is filled as the last one set.
let isFilled = true;

export function newData(kind) {
  const data = { borders: allBorders };
  if (kind === "ellipse") data.filled = isFilled;
  return data;
}

// A component in the scene: one element as large as it, which nothing of Excalidraw draws, with
// its kind and `data` (text, borders, rows, columns, fill). The look layer draws it. A
// free text is one too, of kind "text", as large as its text.
export function wireframeElements(kind, { x, y, width, height }, data, groupIds = [`wireframe-${Math.random().toString(36).slice(2)}`]) {
  const [frame] = convertToExcalidrawElements([{
    type: "rectangle", x, y, width, height, roughness: 0, strokeWidth: 1, fillStyle: "solid", strokeStyle: "solid",
    strokeColor: "transparent", backgroundColor: "transparent", roundness: null,
  }]);
  return [{ ...frame, groupIds, customData: { ...data, tildeWireframe: kind } }];
}

// A new kind keeps the rect, the text, and the fill or rows where the new kind has them.
export function changedKind(frame, kind) {
  const old = frame.customData;
  const data = { ...newData(kind), tildeWireframe: kind, text: old.text, comment: old.comment };
  if (old.borders) data.borders = old.borders;
  if (old.radius) data.radius = old.radius;
  if (old.key) data.key = old.key;
  if (old.parent) data.parent = old.parent;
  if ("filled" in data && old.filled !== undefined) data.filled = old.filled;
  if ((kind === "table" || kind === "list") && old.rows !== undefined) data.rows = old.rows;
  return data;
}

// The data of a component after a press on one of its chip's controls.
export function changedData(frame, action) {
  const data = { ...frame.customData };
  const [name, value] = action.split(":");
  if (name === "border" && value === "all") {
    data.borders = data.borders?.length === 4 ? [] : allBorders;
  } else if (name === "border") {
    const current = data.borders ?? [];
    const borders = current.includes(value) ? current.filter((border) => border !== value) : [...current, value];
    data.borders = allBorders.filter((border) => borders.includes(border));
  } else if (name === "filled") {
    data.filled = !data.filled;
    isFilled = data.filled;
  } else {
    const count = rowsOf(data.tildeWireframe, frame, data)[name];
    data[name] = clamp(count + Number(value), 1, name === "columns" ? 8 : 30);
  }
  return data;
}

export function frameOf(group) {
  return live().find((element) => element.customData?.tildeWireframe && element.groupIds[0] === group);
}

// Wireframe components sorted in paint order so every child stacks directly above its own parent
// while preserving scene order across unrelated roots and sibling groups.
export function orderedComponents(elements) {
  const byKey = new Map();
  for (const element of elements) {
    const key = element.customData?.key;
    if (key) byKey.set(key, element);
  }
  const childrenByParentId = new Map();
  const roots = [];
  const isCycle = (element, parent) => {
    const seen = new Set([element.id]);
    let cur = parent;
    while (cur) {
      if (seen.has(cur.id)) return true;
      seen.add(cur.id);
      const pk = cur.customData?.parent;
      cur = pk ? byKey.get(pk) : null;
    }
    return false;
  };
  for (const element of elements) {
    const parentKey = element.customData?.parent;
    const parent = parentKey ? byKey.get(parentKey) : null;
    if (parent && !isCycle(element, parent)) {
      let list = childrenByParentId.get(parent.id);
      if (!list) {
        list = [];
        childrenByParentId.set(parent.id, list);
      }
      list.push(element);
    } else {
      roots.push(element);
    }
  }
  const result = [];
  const emit = (node) => {
    result.push(node);
    const children = childrenByParentId.get(node.id);
    if (children) {
      for (const child of children) emit(child);
    }
  };
  for (const root of roots) emit(root);
  return result;
}

export function componentAt(x, y) {
  const candidates = orderedComponents(live().filter((element) => element.customData?.tildeWireframe && !taken.has(element.id)));
  return candidates.filter((element) => {
    if (x < element.x || x > element.x + element.width || y < element.y || y > element.y + element.height) return false;
    if (element.customData.tildeWireframe === "ellipse") {
      const rx = element.width / 2;
      const ry = element.height / 2;
      if (rx <= 0 || ry <= 0) return false;
      const dx = (x - (element.x + rx)) / rx;
      const dy = (y - (element.y + ry)) / ry;
      return dx * dx + dy * dy <= 1;
    }
    return true;
  }).pop();
}

// A component made again whole in `rect`, with `data` (kind, text, borders), at the same place
// in the stack.
export function rebuild(group, rect, data) {
  const all = api.getSceneElementsIncludingDeleted();
  const index = all.findIndex((element) => element.groupIds.includes(group));
  const rest = all.filter((element) => !element.groupIds.includes(group));
  rest.splice(index, 0, ...wireframeElements(data.tildeWireframe, rect, data, [group]));
  api.updateScene({ elements: rest, captureUpdate: "NEVER" });
}
