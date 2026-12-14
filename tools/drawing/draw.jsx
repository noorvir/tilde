// The drawing canvas: Excalidraw with its own interface hidden, driven from Tilde's HUD.
// Build it with tools/drawing/build.sh.
//
// The modules, each with one job:
//   scene.js                 the Excalidraw scene, and what the page posts to Tilde
//   bridge.js                what Tilde calls (window.tildeDraw), and the keys Tilde must know of
//   cursor.js, rings.js      the cursor on the canvas and the rings at the pointer
//   draw-state.js            explicit Draw state machines (hover, chip, press)
//   draw-geometry.js         Draw shape bounds and hit-testing
//   draw-chip.js             compact hover pill (Comment + Delete) for Draw shapes
//   draw-hover.js            Draw hover-editing transitions and dashed selection outlines
//   draw-mode.js             Draw tools, groups, text-edit history, and pointer lifecycle
//   wireframe/mode.js        wireframe mode on and off, a note's components shown again, its keys
//   wireframe/components.js  what a component is: its kinds and its data
//   wireframe/look.js        what a component looks like, in the construction style
//   wireframe/pointer.js     drawing, moving, resizing and copying with the pointer
//   wireframe/chip.js        a component's handles: the chip, its style menu, the corners and the grip
//   wireframe/groups.js      components that move together
//   wireframe/labels.js      component text and free text typed in place
//   wireframe/snap.js        the lines to snap to, and the guides
//   wireframe/history.js     undo and redo
//   wireframe/window.js      the window that the components are on
//
// This file puts their elements in the page and their listeners on it. The order counts: a
// listener that comes first can keep an event from the next ones, and elements with the same
// z-index stack in the order they go in.
import { Excalidraw } from "@excalidraw/excalidraw";
import "./node_modules/@excalidraw/excalidraw/dist/prod/index.css";
import { createRoot } from "react-dom/client";
import { post, setAPI } from "./scene.js";
import { contextMenu, contextMenuKey, contextMenuPointer, contextMenuRequested, contextMenuStyle } from "./context-menu.js";
import { escapePressed, focusChanged, swallowToolKey } from "./bridge.js";
import { cursorRing, labelCursor, moveCursor } from "./cursor.js";
import { drawChip, drawChipStyle } from "./draw-chip.js";
import { drawSelection, selectionLayer } from "./draw-hover.js";
import { blockPressWithNoTool, captureTextBeforeEdit, clearPointerPress, commitTextHistory, deleteKey, drawChipPointer, enterEndsGroup, enterEndsText, groupChanged, hideShapesForText, moveToRelease, nudgeKey, showShapesAgain, pointerLeft, pointerMoved, pointerPressed, pointerReleased } from "./draw-mode.js";
import { chip, chipStyle, corners, grip, handleOutline, otherOutlines, selectionOutline, typeMenu } from "./wireframe/chip.js";
import { labelField } from "./wireframe/labels.js";
import { drawLook, lookLayer } from "./wireframe/look.js";
import { keyPressed, postChange } from "./wireframe/mode.js";
import { controlClick, snapPointer } from "./wireframe/pointer.js";
import { guideLabel, guideX, guideY, snapRing } from "./wireframe/snap.js";
import { windowOutline } from "./wireframe/window.js";

document.addEventListener("DOMContentLoaded", () => {
  document.head.appendChild(labelCursor);
  document.body.append(
    lookLayer, labelField, chipStyle, handleOutline, selectionOutline, otherOutlines, chip, grip, ...corners, typeMenu, moveCursor, windowOutline,
    guideX, guideY, guideLabel, snapRing, cursorRing, selectionLayer, drawChip, drawChipStyle, contextMenu, contextMenuStyle,
  );
});

const pointerEvents = ["pointerdown", "pointermove", "pointerup"];
// Tilde's context menu takes its presses before every other listener.
for (const type of pointerEvents) window.addEventListener(type, contextMenuPointer, true);
// Before Excalidraw opens its menu.
window.addEventListener("contextmenu", controlClick, true);
window.addEventListener("contextmenu", contextMenuRequested);
document.addEventListener("keydown", contextMenuKey, true);
// Before every other listener sees the release.
window.addEventListener("pointerup", moveToRelease, true);
// Draw shape hover pill takes its clicks before wireframe and Excalidraw listeners.
for (const type of pointerEvents) window.addEventListener(type, drawChipPointer, true);
// Wireframe editing takes the pointer before Draw's select-mode handler and Excalidraw.
for (const type of pointerEvents) window.addEventListener(type, snapPointer, true);
for (const type of pointerEvents) window.addEventListener(type, blockPressWithNoTool, true);

// A scroll would move the scene; the canvas has nothing to scroll.
window.addEventListener("wheel", (event) => {
  event.stopPropagation();
  event.preventDefault();
}, { capture: true, passive: false });

document.addEventListener("focusin", focusChanged);
document.addEventListener("focusin", captureTextBeforeEdit);
document.addEventListener("focusout", focusChanged);
document.addEventListener("focusout", commitTextHistory);
document.addEventListener("keydown", keyPressed, true);
document.addEventListener("keydown", swallowToolKey, true);
document.addEventListener("keydown", nudgeKey, true);
document.addEventListener("keydown", deleteKey, true);
document.addEventListener("keydown", escapePressed, true);
document.addEventListener("keydown", enterEndsText, true);
document.addEventListener("keydown", enterEndsGroup, true);

window.addEventListener("pointermove", pointerMoved, true);
document.addEventListener("pointerleave", pointerLeft);
window.addEventListener("pointerdown", pointerPressed, true);
window.addEventListener("pointerup", pointerReleased, true);
window.addEventListener("pointercancel", clearPointerPress, true);
window.addEventListener("blur", clearPointerPress);
// Last before Excalidraw, which takes the press between these two.
window.addEventListener("pointerdown", hideShapesForText, true);
window.addEventListener("pointerdown", showShapesAgain);

const initialData = {
  appState: {
    viewBackgroundColor: "transparent",
    currentItemStrokeColor: "#2F76FF",
    currentItemRoughness: 0,
    currentItemStrokeWidth: 2,
    // Helvetica, for text.
    currentItemFontFamily: 2,
    activeTool: { type: "arrow", locked: true },
  },
};

createRoot(document.getElementById("root")).render(
  <Excalidraw
    initialData={initialData}
    onChange={() => {
      drawLook();
      drawSelection();
      groupChanged();
      postChange();
    }}
    excalidrawAPI={(value) => {
      setAPI(value);
      post("ready");
    }}
  />
);
