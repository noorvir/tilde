// Editing a component after it is drawn. Over one, it shows as selected: with no tool a drag
// anywhere on it moves it (with a tool a drag draws in it, and its chip or grip moves it), ⌥ and
// a drag moves a copy, and a double-click edits its text. A chip above its top right moves it too:
// a click on its name opens the kinds dropdown (with single-letter shortcuts), its Borders button
// opens the borders, its Comment button opens Tilde's comment panel, its other controls set the
// rows and columns of a table or list or the fill of an ellipse, and its trash can deletes it. A
// handle at each corner resizes it, and its opposite corner stays; a grip at the middle of its
// top edge moves it. Moves and resizes snap. ⌘ or ⌃ and a click adds a component to the selection,
// or takes it out: each selected one has an outline, as have the children that move with one. A
// parent is deleted with them. Only components not sent yet can change; each change can be undone.

import { editing } from "../draw-mode.js";
import { live, changeElements } from "../scene.js";
import { rowsOf, allBorders, kindNames, kindOrder, kindKeys, frameOf, clamp } from "./components.js";
import { descendantsOf } from "./groups.js";
import { record } from "./history.js";
import { labelled } from "./labels.js";
import { paletteOf, setActiveTag, shownTagWidth, tagHeight, tagTop } from "./look.js";
import { isWireframeEditing } from "./mode.js";

const menuStyle = "position:fixed;z-index:10000;display:none;flex-direction:column;padding:4px;border-radius:10px;background:rgba(26,26,26,.96);color:#fff;font:600 11px -apple-system,sans-serif;user-select:none";

export const handleOutline = document.createElement("div");
handleOutline.style.cssText = "position:fixed;pointer-events:none;z-index:9997;display:none;border:1px solid #2F76FF";
export const chip = document.createElement("div");
chip.id = "tilde-chip";
chip.dataset.wireframeHandle = "";
chip.style.cssText = "position:fixed;z-index:9999;display:none;align-items:center;gap:2px;height:22px;padding:0 4px 0 8px;border-radius:11px;background:rgba(26,26,26,.96);color:#fff;font:600 11px -apple-system,sans-serif;cursor:move;user-select:none;white-space:nowrap";
// A square on each corner, with the cursor of its diagonal. Over the grip: where the two meet on
// a narrow component, the corners win.
const cornerNames = ["nw", "ne", "sw", "se"];
const cornerStyle = "position:fixed;width:10px;height:10px;margin:-6px 0 0 -6px;border:1.5px solid #2F76FF;border-radius:2px;background:#fff";
export const corners = cornerNames.map((corner) => {
  const handle = document.createElement("div");
  handle.dataset.wireframeHandle = "";
  handle.dataset.corner = corner;
  const cursor = corner === "nw" || corner === "se" ? "nwse-resize" : "nesw-resize";
  handle.style.cssText = `${cornerStyle};z-index:9999;display:none;cursor:${cursor}`;
  return handle;
});

// Where a corner of a component is.
function cornerPoint(frame, corner) {
  return { x: corner.includes("w") ? frame.x : frame.x + frame.width, y: corner.includes("n") ? frame.y : frame.y + frame.height };
}
// The grip that moves a component: a short bar in the component's colour, with square corners
// as its tag has, on the middle of its top edge.
export const grip = document.createElement("div");
grip.id = "tilde-grip";
grip.dataset.wireframeHandle = "";
grip.title = "Move";
grip.style.cssText = "position:fixed;z-index:9998;display:none;box-sizing:border-box;width:24px;height:8px;padding:2px 6px;flex-direction:column;justify-content:space-between;cursor:move";
grip.innerHTML = '<span style="height:1px;background:#fff"></span><span style="height:1px;background:#fff"></span>';
const gripSize = { width: 24, height: 8 };
export const typeMenu = document.createElement("div");
typeMenu.id = "tilde-kinds";
typeMenu.dataset.wireframeHandle = "";
typeMenu.style.cssText = menuStyle;
export const bordersMenu = document.createElement("div");
bordersMenu.id = "tilde-borders";
bordersMenu.dataset.wireframeHandle = "";
bordersMenu.setAttribute("role", "menu");
bordersMenu.style.cssText = menuStyle;
export const selectionOutline = document.createElement("div");
const selectionStyle = "position:fixed;pointer-events:none;z-index:9997;border:2px solid #2F76FF;margin:-1px 0 0 -1px";
selectionOutline.style.cssText = `${selectionStyle};display:none`;
// What shows the whole selection: the outline of each other selected component, as the first
// one's, a square on each corner of every selected one, as the handles', and a thin outline of
// each child that moves with a selected one.
export const otherOutlines = document.createElement("div");
otherOutlines.id = "tilde-outlines";
// The chip stands a little away from the component, clear of Technical's offset edge; a strip
// as wide as the chip fills the gap, so the pointer reaches the chip without leaving the
// component, and its handles stay.
export const chipStyle = document.createElement("style");
chipStyle.textContent = `
#tilde-chip::before { content: ""; position: absolute; left: -6px; right: -6px; }
#tilde-chip[data-side="below"]::before { top: -8px; height: 8px; }
#tilde-chip[data-side="above"]::before { bottom: -8px; height: 8px; }
#tilde-chip [data-menu]:hover, #tilde-chip [data-action]:hover, #tilde-kinds [data-kind]:hover, #tilde-kinds [data-action]:hover { background: rgba(255,255,255,.16); }
`;
const gap = { below: 4, above: 4 };

// The component under the pointer, the component that a click selected (its handles show
// while the pointer is not over another one), the other selected ones, and the chip's menu
// that is open: "kinds", "borders" or null.
export const selection = { hovered: null, selected: null, more: [], menu: null };

export const selectedFrames = () => [...selection.more, selection.selected].map((group) => group && frameOf(group)).filter(Boolean);

export const isHandle = (target) => Boolean(target?.closest?.("[data-wireframe-handle]"));
// The bar's symbol for each kind, as image URLs from Tilde.
let kindIcons = {};

export function setKindIcons(icons) {
  kindIcons = icons;
}

const chipButton = "display:flex;align-items:center;justify-content:center;min-width:18px;height:18px;padding:0 2px;border-radius:5px;cursor:pointer";

// A square with the sides that are on drawn bold.
function bordersIcon(borders, size = 16) {
  const lines = { top: "M3 3H13", right: "M13 3V13", bottom: "M3 13H13", left: "M3 3V13" };
  const sides = allBorders.map((side) => {
    const isOn = borders.includes(side);
    return `<path d="${lines[side]}" stroke="${isOn ? "#fff" : "rgba(255,255,255,.3)"}" stroke-width="${isOn ? 2.5 : 1}" stroke-linecap="round"/>`;
  }).join("");
  return `<svg width="${size}" height="${size}" viewBox="0 0 16 16" aria-hidden="true">${sides}</svg>`;
}

// The button that opens the borders, with the borders that are on.
function bordersButton(borders) {
  const isOpen = selection.menu === "borders";
  const background = isOpen ? "background:rgba(255,255,255,.2);" : "";
  return `<span data-menu="borders" role="button" aria-haspopup="menu" aria-expanded="${isOpen}" aria-label="Borders" title="Borders" style="${chipButton};${background}gap:2px;margin-left:4px;padding:0 4px">${bordersIcon(borders)}<span aria-hidden="true">▾</span></span>`;
}

// The button that opens the comment, filled while the component has one.
function commentButton(hasComment) {
  const isOpen = selection.menu === "comment";
  const background = isOpen ? "background:rgba(255,255,255,.2);" : "";
  const bubble = `<svg width="14" height="14" viewBox="0 0 14 14" aria-hidden="true"><path d="M2.5 3.5h9v6h-5l-3 2.5v-2.5h-1z" fill="${hasComment ? "#fff" : "none"}" stroke="#fff" stroke-width="1.3" stroke-linejoin="round"/></svg>`;
  return `<span data-menu="comment" role="button" aria-label="Comment" aria-expanded="${isOpen}" title="Comment" style="${chipButton};${background}margin-left:2px">${bubble}</span>`;
}

// − and + around a count of rows or columns inside the kind dropdown.
function menuStepper(name, label, value) {
  const stepBtn = "display:inline-flex;align-items:center;justify-content:center;width:20px;height:20px;border-radius:5px;cursor:pointer;background:rgba(255,255,255,.1)";
  return `<div style="display:flex;align-items:center;justify-content:space-between;gap:12px;padding:4px 8px">
    <span style="opacity:.75">${label}</span>
    <span style="display:inline-flex;align-items:center;gap:4px">
      <span data-action="${name}:-1" title="Fewer ${name}" style="${stepBtn}">−</span>
      <span style="min-width:18px;text-align:center;font-family:ui-monospace,Menlo,monospace">${value}</span>
      <span data-action="${name}:1" title="More ${name}" style="${stepBtn}">+</span>
    </span>
  </div>`;
}

function menuFillToggle(isOn) {
  const square = `<svg width="12" height="12"><rect x="1" y="1" width="10" height="10" rx="2" fill="${isOn ? "#fff" : "none"}" stroke="#fff" stroke-width="1.5"/></svg>`;
  return `<span data-action="filled" title="Filled or outline" style="display:flex;align-items:center;gap:8px;padding:5px 8px;border-radius:6px;cursor:pointer">${square}<span>${isOn ? "Filled" : "Outline"}</span></span>`;
}

function kindOptions(frame) {
  const data = frame.customData;
  const kind = data.tildeWireframe;
  const divider = `<span role="separator" style="height:1px;margin:4px 6px;background:rgba(255,255,255,.14)"></span>`;
  if (kind === "table") {
    const counts = rowsOf(kind, frame, data);
    return divider + menuStepper("rows", "Rows", counts.rows) + menuStepper("columns", "Cols", counts.columns);
  }
  if (kind === "list") {
    const counts = rowsOf(kind, frame, data);
    return divider + menuStepper("rows", "Rows", counts.rows);
  }
  if (kind === "ellipse") {
    return divider + menuFillToggle(data.filled);
  }
  return "";
}

function chipControls(frame) {
  const data = frame.customData;
  const kind = data.tildeWireframe;
  if (kind === "text") return commentButton(Boolean(data.comment));
  return bordersButton(data.borders ?? []) + commentButton(Boolean(data.comment));
}

// All borders, then each side, each on or off.
function borderItems(borders) {
  const rows = [
    { action: "border:all", name: "All borders", isOn: borders.length === 4, icon: bordersIcon(borders.length === 4 ? allBorders : [], 14) },
    ...allBorders.map((side) => ({
      action: `border:${side}`, name: `${side[0].toUpperCase()}${side.slice(1)}`, isOn: borders.includes(side), icon: bordersIcon([side], 14),
    })),
  ];
  const items = rows.map(({ action, name, isOn, icon }) => {
    const check = `<span aria-hidden="true" style="width:12px;margin-left:auto;text-align:right">${isOn ? "✓" : ""}</span>`;
    return `<span data-action="${action}" role="menuitemcheckbox" aria-checked="${isOn}" style="display:flex;align-items:center;gap:8px;padding:5px 8px;border-radius:6px;cursor:pointer;min-width:116px">${icon}${name}${check}</span>`;
  });
  const separator = `<span role="separator" style="height:1px;margin:3px 6px;background:rgba(255,255,255,.14)"></span>`;
  return [items[0], separator, ...items.slice(1)].join("");
}

// The trash can of Delete, here and in the context menu, in a 16 × 16 box.
export const trashIcon = '<path d="M3 4.5h10M6.5 4.5V3h3v1.5M4.5 4.5l.7 9h5.6l.7-9"/>';
const deleteButton = `<span data-action="delete" role="button" aria-label="Delete" title="Delete" style="${chipButton};margin-left:6px"><svg width="14" height="14" viewBox="0 0 16 16" fill="none" stroke="#fff" stroke-width="1.3" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">${trashIcon}</svg></span>`;

// With its children, and theirs.
export function deleteComponent(group) {
  const frame = frameOf(group);
  if (!frame) return;
  record();
  changeElements([frame, ...descendantsOf(frame)].map((element) => element.id), () => ({ isDeleted: true }));
  hideHandles();
}

export function selectGroup(group) {
  selection.selected = group;
  selection.more = [];
  showHandles();
}

// The component joins the selection, with the handles, or leaves it.
export function toggleSelected(group) {
  const selected = selectedFrames().map((frame) => frame.groupIds[0]);
  const others = selected.filter((other) => other !== group);
  const next = selected.includes(group) ? others : [...others, group];
  selection.selected = next.pop() ?? null;
  selection.more = next;
  showHandles();
}

// Every selected component looks selected, also while the handles are on another one: its
// outline, and the squares on its corners; a free text has none. The squares only show; the
// component with the handles has those in their place.
let lastOutlinesHTML = "";
let lastChipHTML = "";
let lastChipSize = null;
let lastTypeMenuHTML = "";
let lastBordersMenuHTML = "";

function drawOtherOutlines(isShown) {
  const selected = isShown ? selectedFrames() : [];
  const ids = new Set(selected.map((frame) => frame.id));
  const mates = selected.flatMap(descendantsOf).filter((frame, index, all) => !ids.has(frame.id) && all.indexOf(frame) === index);
  const place = ({ x, y, width, height }) => `left:${x}px;top:${y}px;width:${width}px;height:${height}px`;
  const outlines = selected.slice(0, -1).map((frame) => `<div style="${selectionStyle};${place(frame)}"></div>`);
  const mateOutlines = mates.map((frame) => `<div style="position:fixed;pointer-events:none;z-index:9997;box-sizing:border-box;border:1px solid #2F76FF;${place(frame)}"></div>`);
  const handled = selection.hovered ?? selection.selected;
  const squares = selected.filter((frame) => frame.customData.tildeWireframe !== "text" && frame.groupIds[0] !== handled).flatMap((frame) => cornerNames.map((corner) => {
    const { x, y } = cornerPoint(frame, corner);
    return `<span data-selected-corner style="${cornerStyle};pointer-events:none;z-index:9998;left:${x}px;top:${y}px"></span>`;
  }));
  const content = [...outlines, ...mateOutlines, ...squares].join("");
  if (otherOutlines.innerHTML !== content) otherOutlines.innerHTML = content;
}

// A press on a chip's button that opens a menu: it opens that menu, or closes it when it is open.
export function toggleMenu(menu) {
  selection.menu = selection.menu === menu ? null : menu;
  showHandles();
}

export function showHandles() {
  const active = isWireframeEditing();
  const selected = selection.selected ? frameOf(selection.selected) : null;
  const isSelectionShown = Boolean(selected && active && !labelled && !editing);
  selectionOutline.style.display = isSelectionShown ? "block" : "none";
  if (isSelectionShown) {
    Object.assign(selectionOutline.style, { left: `${selected.x}px`, top: `${selected.y}px`, width: `${selected.width}px`, height: `${selected.height}px` });
  }
  drawOtherOutlines(isSelectionShown);
  const group = selection.hovered ?? selection.selected;
  const frame = group ? frameOf(group) : null;
  const isShown = Boolean(frame && active && !labelled && !editing);
  // A free text has no size of its own to change, and moves by a drag on it.
  const isFreeText = frame?.customData.tildeWireframe === "text";
  setActiveTag(isShown && selection.hovered ? selection.hovered : null);
  handleOutline.style.display = isShown ? "block" : "none";
  chip.style.display = isShown ? "flex" : "none";
  for (const handle of corners) handle.style.display = isShown && !isFreeText ? "block" : "none";
  grip.style.display = isShown && !isFreeText ? "flex" : "none";
  typeMenu.style.display = isShown && selection.menu === "kinds" ? "flex" : "none";
  bordersMenu.style.display = isShown && selection.menu === "borders" ? "flex" : "none";
  if (!isShown) return;
  const kind = frame.customData.tildeWireframe;
  Object.assign(handleOutline.style, { left: `${frame.x}px`, top: `${frame.y}px`, width: `${frame.width}px`, height: `${frame.height}px` });
  for (const handle of corners) {
    const { x, y } = cornerPoint(frame, handle.dataset.corner);
    Object.assign(handle.style, { left: `${x}px`, top: `${y}px` });
  }
  const lead = isFreeText ? `<span style="margin-right:4px">⠿ Text</span>` : `<span data-menu="kinds" title="Change kind" style="margin-right:4px">⠿ ${kindNames[kind]} ▾</span>`;
  const content = `${lead}${chipControls(frame)}${deleteButton}`;
  if (lastChipHTML !== content) { lastChipHTML = content; chip.innerHTML = content; lastChipSize = null; }
  placeChip(frame);
  placeGrip(frame);

  if (selection.menu === "kinds") {
    const values = kindOrder.includes(kind) ? kindOrder : [...kindOrder, kind];
    const items = values.filter((value) => kindNames[value]).map((value) => {
      const name = kindNames[value];
      const background = value === kind ? "background:rgba(255,255,255,.2);" : "";
      const icon = kindIcons[value] ? `<img src="${kindIcons[value]}" style="max-width:16px;max-height:14px;pointer-events:none">` : "";
      const iconSlot = `<span style="display:flex;justify-content:center;width:18px">${icon}</span>`;
      const shortcut = kindKeys[value] ? `<span style="margin-left:auto;padding-left:14px;opacity:.5;font:600 10px ui-monospace,Menlo,monospace">${kindKeys[value]}</span>` : "";
      return `<span data-kind="${value}" style="${background}display:flex;align-items:center;gap:8px;padding:5px 8px;border-radius:6px;cursor:pointer">${iconSlot}${name}${shortcut}</span>`;
    }).join("") + kindOptions(frame);
    if (lastTypeMenuHTML !== items) { lastTypeMenuHTML = items; typeMenu.innerHTML = items; }
    placeMenu(typeMenu, chip.querySelector("[data-menu=kinds]"));
  }
  if (selection.menu === "borders") {
    const items = borderItems(frame.customData.borders ?? []);
    if (lastBordersMenuHTML !== items) { lastBordersMenuHTML = items; bordersMenu.innerHTML = items; }
    placeMenu(bordersMenu, chip.querySelector("[data-menu=borders]"));
  }
}

// The chip sits flush on the same baseline as the label tag (4 pt above the component),
// right-aligned with its right edge, and never covers the label tag. If there is no room above
// or beside the tag without leaving the screen, it moves just below the component.
function placeChip(frame) {
  if (!lastChipSize) { const rect = chip.getBoundingClientRect(); lastChipSize = { width: rect.width, height: rect.height }; }
  const { width, height } = lastChipSize;
  const minLeftAfterTag = frame.x + shownTagWidth(frame) + 6;
  let side = "above";
  let left = Math.max(frame.x + frame.width - width, minLeftAfterTag);
  let top = frame.y - gap.above - height;
  if (top < 0 || left + width > window.innerWidth) {
    if (top < 0) {
      side = "below";
      top = frame.y + frame.height + gap.below;
    } else if (window.innerWidth - width < minLeftAfterTag) {
      // Near the right edge where clamping left would cover the tag: drop below instead.
      side = "below";
      top = frame.y + frame.height + gap.below;
      left = frame.x + frame.width - width;
    }
  }
  chip.dataset.side = side;
  Object.assign(chip.style, {
    left: `${clamp(left, 0, window.innerWidth - width)}px`,
    top: `${clamp(top, 0, window.innerHeight - height)}px`,
  });
}

// The grip sits on the top edge, at its middle, from 2 points above it, where the tag and a chip
// above the component end, so it never covers them. A tag inside the component, at the top of
// the screen, pushes it right, or under the tag where there is no room.
function placeGrip(frame) {
  grip.style.background = paletteOf(frame.customData.tildeWireframe).main;
  let left = frame.x + frame.width / 2 - gripSize.width / 2;
  let top = frame.y - 2;
  const tag = { left: frame.x, right: frame.x + shownTagWidth(frame), top: tagTop(frame), bottom: tagTop(frame) + tagHeight };
  const isOverTag = (x, y) => x < tag.right && x + gripSize.width > tag.left && y < tag.bottom && y + gripSize.height > tag.top;
  if (isOverTag(left, top)) {
    const afterTag = tag.right + 4;
    if (afterTag + gripSize.width <= frame.x + frame.width - 8) left = afterTag;
    else top = tag.bottom + 2;
  }
  Object.assign(grip.style, { left: `${left}px`, top: `${top}px` });
}

// A chip's menu opens under its button, or over it where there is no room under it, and stays
// on the screen.
function placeMenu(menu, button) {
  const box = button.getBoundingClientRect();
  const { width, height } = menu.getBoundingClientRect();
  let top = box.bottom + 6;
  if (top + height > window.innerHeight) top = box.top - 6 - height;
  Object.assign(menu.style, {
    left: `${clamp(box.left, 0, window.innerWidth - width)}px`,
    top: `${clamp(top, 0, window.innerHeight - height)}px`,
  });
}

export function hideHandles() {
  selection.hovered = null;
  selection.menu = null;
  showHandles();
}
