// Groups: a parent component and its children, which have the parent's `key` in their data as
// `parent`. A component drawn fully inside another is its child, and Group in the context menu
// makes the selected components children of the one under the pointer. A parent moves with
// its children and theirs, and is deleted and copied with them; a child moves and is deleted
// alone, and its copy has the same parent.
// Ungroup takes a component from its parent and its own children from it.

import { live, taken, changeElements } from "../scene.js";
import { wireframeElements } from "./components.js";
import { record } from "./history.js";

// Those that can still change: not the ones that Done took, which stay until their note is saved.
const components = () => live().filter((element) => element.customData?.tildeWireframe && !taken.has(element.id));

export const newKey = () => `component-${Math.random().toString(36).slice(2)}`;

export function childrenOf(frame) {
  const { key } = frame.customData;
  return key ? components().filter((element) => element.customData.parent === key) : [];
}

// The children of `frame`, and theirs: what moves and goes with it.
export function descendantsOf(frame) {
  return childrenOf(frame).flatMap((child) => [child, ...descendantsOf(child)]);
}

function changeData(frames, change) {
  changeElements(frames.map((frame) => frame.id), (element) => ({ customData: change(element.customData) }));
}

// A parent's key, which its children have.
export function setKey(frame, key) {
  if (frame.customData.key !== key) changeData([frame], (data) => ({ ...data, key }));
}

// Makes `frames` children of the component with `key`; with none, of no component.
function setParent(frames, key) {
  const changed = frames.filter((frame) => frame.customData.parent !== key);
  changeData(changed, ({ parent: _, ...data }) => (key ? { ...data, parent: key } : data));
}

// Copies of `frames`, each in the place of its original, grouped as they are: a parent's copy
// is the parent of its children's copies, and the copy of a child whose parent is not copied
// is a child of that parent too.
export function copiesOf(frames) {
  const keys = new Map(frames.filter((frame) => frame.customData.key).map((frame) => [frame.customData.key, newKey()]));
  return frames.map(({ x, y, width, height, customData: { key, parent, ...data } }) => {
    if (key) data.key = keys.get(key);
    if (parent) data.parent = keys.get(parent) ?? parent;
    return wireframeElements(data.tildeWireframe, { x, y, width, height }, data)[0];
  });
}

// The smallest component that `rect` is fully inside, if any. A free text holds nothing.
const contains = (outer, inner) => outer.x <= inner.x && outer.y <= inner.y
  && outer.x + outer.width >= inner.x + inner.width && outer.y + outer.height >= inner.y + inner.height;

export function outerOf(rect) {
  const outers = components().filter((element) => element.customData.tildeWireframe !== "text" && contains(element, rect));
  return outers.sort((a, b) => a.width * a.height - b.width * b.height)[0];
}

// The parent of `frames` when grouped: the component that encloses all others (largest by area if
// several match), or else the largest component by area.
export function groupParent(frames) {
  if (!frames.length) return null;
  const enclosing = frames.filter((outer) => frames.every((inner) => inner.id === outer.id || contains(outer, inner)));
  const candidates = enclosing.length ? enclosing : frames;
  return candidates.reduce((best, frame) => (frame.width * frame.height > best.width * best.height ? frame : best));
}

// Group has something to do: one of `frames` is not a child of `parent` yet.
export function canGroup(parent, frames) {
  const { key } = parent.customData;
  return frames.some((frame) => frame.id !== parent.id && (!key || frame.customData.parent !== key));
}

// The other components of `frames` become children of `parent`. One of them that `parent` was
// in no longer has it: no component is in itself.
export function groupUnder(parent, frames) {
  record();
  const key = parent.customData.key ?? newKey();
  const children = frames.filter((frame) => frame.id !== parent.id);
  setKey(parent, key);
  if (children.some((child) => descendantsOf(child).some((inner) => inner.id === parent.id))) setParent([parent]);
  setParent(children, key);
}

// In a group, for its group badge: a child, or a parent with a child. Also one that Done took.
export function isInGroup(frame) {
  const { key, parent } = frame.customData;
  return Boolean(parent) || Boolean(key && live().some((element) => element.customData?.parent === key));
}

export const canUngroup = (frame) => Boolean(frame.customData.parent) || childrenOf(frame).length > 0;

export function ungroup(frame) {
  record();
  setParent([frame, ...childrenOf(frame)]);
}
