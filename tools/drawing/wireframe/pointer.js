// What the pointer does in wireframe mode: a drag draws a component, also in another, or with
// no tool moves one; the chip and the top grip move one too, a corner handle resizes one from
// that corner, and ⌥ and a drag copies one with its children, or the whole selection that it
// is in. A click selects one and a double-click edits its text. A drag on the text of the
// selected component, with any tool, moves the text off it as a free text, which moves as a
// component does. The Text
// tool's click types a component's text, or a free text where there is no component. A
// component drawn fully inside another is its child: it moves with it, and alone. ⌘ or ⌃ and
// a click adds a component to the selection, or takes it out.

import { setMoveCursor, cursorRing, isSelectMode } from "../cursor.js";
import { clearDrawSelection, editing, exitDrawHoverSync, hideDrawChip, isDrawHit, isHoveringDraw, isPressed, refreshDrawChip } from "../draw-mode.js";
import { api, post, postPointer, live } from "../scene.js";
import { typeMenu, selection, selectedFrames, isHandle, deleteComponent, selectGroup, toggleSelected, showHandles, hideHandles } from "./chip.js";
import { kindNames, newData, changedKind, changedData, wireframeElements, frameOf, componentAt, rebuild } from "./components.js";
import { copiesOf, descendantsOf, newKey, outerOf, setKey } from "./groups.js";
import { record } from "./history.js";
import { labelField, labelled, editText, endLabel, isDoubleClick } from "./labels.js";
import { textAt, textBox, textHeight } from "./look.js";
import { isWireframeEditing, setLastDrawnGroup, wireframeTool } from "./mode.js";
import { snapLines, nearest, nearestOf, hideGuides, showGuides } from "./snap.js";

// The press that may draw a component: the elements before it, its place, its time and the tool
// it draws with. A tool key right after the release can change the tool before the shape is done.
let wireframePress = null;
// The move or resize under way.
export let adjusting = null;
// The pointer is over a component that moves: a press there draws nothing.
export let isOverComponent = false;
let hoverHideTimer = null;

function cancelHoverHide() {
  if (hoverHideTimer) {
    clearTimeout(hoverHideTimer);
    hoverHideTimer = null;
  }
}

// ⌘ or ⌃ with a click: the click adds to the selection.
const addsToSelection = (event) => event.metaKey || event.ctrlKey;
// The secondary button opens the context menu. ⌃ and a click is no secondary press here.
const isSecondary = (event) => event.button === 2 && !event.ctrlKey;

// ⌃ and a click on a component adds it to the selection, as ⌘ does: no context menu opens.
export function controlClick(event) {
  if (!isWireframeEditing() || editing || !event.ctrlKey || !componentAt(event.clientX, event.clientY)) return;
  event.stopImmediatePropagation();
  event.preventDefault();
}

export function pointerCameBack(x, y) {
  if (editing || (!isWireframeEditing() && !isSelectMode) || adjusting) return;
  const target = document.elementFromPoint(x, y) ?? document.body;
  target.dispatchEvent(new PointerEvent("pointermove", {
    bubbles: true, cancelable: true, composed: true, view: window, clientX: x, clientY: y, pointerId: 1, pointerType: "mouse", isPrimary: true,
  }));
}

// The mode ended: no move is under way.
export function stopAdjusting() {
  cancelHoverHide();
  adjusting = null;
}

// With no tool, whether a press at this point is for the page: on a component or its handles,
// or anywhere while text is typed or a component moves. Tilde lets every other press through
// to the app behind.
export function takesPointer(x, y) {
  return Boolean(labelled || adjusting || componentAt(x, y) || isHandle(document.elementFromPoint(x, y)));
}

// The pointer went through to the app behind, which gets its moves meanwhile: as over empty
// space here, no component is under it, and a press there ends the selection.
export function pointerWentThrough(isPress) {
  isOverComponent = false;
  lastPointer = null;
  if (isPress) {
    cancelHoverHide();
    selectGroup(null);
    hideHandles();
    return;
  }
  if (selection.hovered && !selection.menu && !hoverHideTimer) {
    hoverHideTimer = setTimeout(() => {
      hoverHideTimer = null;
      if (!selection.menu) {
        selection.hovered = null;
        showHandles();
        refreshDrawChip();
      }
    }, 220);
  } else if (!selection.menu && !hoverHideTimer) {
    hideHandles();
  }
}

export function wireframeReleased(onSettled) {
  const press = wireframePress;
  wireframePress = null;
  setTimeout(() => {
    try {
      finishWireframeShape(press);
    } finally {
      onSettled?.();
    }
  }, 0);
}

function finishWireframeShape(press) {
  if (!press) return;
  const created = live().filter((element) => !press.ids.has(element.id));
  const box = created.find((element) => element.type === "rectangle" && !element.customData);
  const rest = api.getSceneElementsIncludingDeleted().filter((element) => element.id !== box?.id);
  // Excalidraw keeps no rectangle for a click.
  if (!box || box.width < 4 || box.height < 4) {
    if (box) api.updateScene({ elements: rest, appState: { selectedElementIds: {} }, captureUpdate: "NEVER" });
    if (!wireframeTool) return;
    const component = live().filter((element) => {
      const { x, y } = press;
      return element.customData?.tildeWireframe && x >= element.x && x <= element.x + element.width && y >= element.y && y <= element.y + element.height;
    }).pop();
    if (press.adds) {
      if (component) toggleSelected(component.groupIds[0]);
      return;
    }
    selectGroup(component?.groupIds[0] ?? null);
    if (component && isDoubleClick(component.groupIds[0], press.time)) editText(component);
    return;
  }
  // Fully inside another component, it is that one's child.
  const outer = outerOf(box);
  const parent = outer && (outer.customData.key ?? newKey());
  const data = parent ? { ...newData(press.tool), parent } : newData(press.tool);
  record(rest);
  const createdElements = wireframeElements(press.tool, box, data);
  api.updateScene({ elements: [...rest, ...createdElements], appState: { selectedElementIds: {} }, captureUpdate: "NEVER" });
  setLastDrawnGroup(createdElements[0]?.groupIds[0] ?? null);
  if (outer) setKey(outer, parent);
}

// `corner` of a resize: "nw", "ne", "sw" or "se", the one that the pointer moves.
function startAdjusting(event, frame, mode, from, corner = null) {
  hideDrawChip();
  clearDrawSelection();
  selection.hovered = frame.groupIds[0];
  const menuBefore = selection.menu;
  selection.menu = null;
  const isCopy = mode === "move" && from !== "text" && event.altKey;
  // Its children, and theirs, move with it; a text that leaves moves alone.
  const others = mode === "move" && from !== "text" ? descendantsOf(frame) : [];
  adjusting = {
    mode, from, corner, start: { x: event.clientX, y: event.clientY }, pressedAt: event.timeStamp, moved: false, menuBefore,
    before: api.getSceneElementsIncludingDeleted(), isCopy, adds: addsToSelection(event), ...moving(frame, others),
  };
  event.target.setPointerCapture?.(event.pointerId);
  cursorRing.style.display = "none";
  showHandles();
}

// What a move or a resize changes: the component that the pointer has, as it was at the
// press, and the `others` that move with it.
function moving(frame, others) {
  const part = ({ groupIds: [group], x, y, width, height, customData }) => ({ group, rect: { x, y, width, height }, data: customData });
  return { ...part(frame), others: others.map(part) };
}

// What ⌥ and a drag on `frame` copies: the selection that it is in, or it alone, each with its
// children and theirs. `frame` is the first.
function copiedWith(frame) {
  const selected = selectedFrames();
  const roots = selected.some((other) => other.id === frame.id) ? selected.filter((other) => other.id !== frame.id) : [];
  const all = [frame, ...roots].flatMap((root) => [root, ...descendantsOf(root)]);
  return all.filter((member, index) => all.findIndex((other) => other.id === member.id) === index);
}

// Asks Tilde to open its native comment panel for this component.
export function openComponentComment(group) {
  const frame = frameOf(group);
  if (!frame) return;
  selection.menu = null;
  showHandles();
  const chipLabel = kindNames[frame.customData.tildeWireframe] || "Wireframe";
  post(`componentComment:${JSON.stringify({
    group,
    chip: chipLabel,
    comment: frame.customData.comment ?? "",
    rect: [frame.x, frame.y, frame.width, frame.height],
  })}`);
}

// The component a press on it moves, or with ⌥ copies. While a tool is chosen a press draws,
// also on a component, so that one can be drawn in another: a component then moves by its chip.
// A free text moves with any tool.
function movableAt(event) {
  const component = componentAt(event.clientX, event.clientY);
  const isFreeText = component?.customData.tildeWireframe === "text";
  return component && (isSelectMode || event.altKey || isFreeText) ? component : null;
}

// The text of a component leaves it: a free text in the same place, which moves from now on.
function freeText() {
  const { group, rect, data } = adjusting;
  const { text, ...rest } = data;
  rebuild(group, rect, rest);
  const free = wireframeElements("text", textBox({ ...rect, customData: data }), { text });
  api.updateScene({ elements: [...api.getSceneElementsIncludingDeleted(), ...free], captureUpdate: "NEVER" });
  const [frame] = free;
  Object.assign(adjusting, { group: frame.groupIds[0], rect: { x: frame.x, y: frame.y, width: frame.width, height: frame.height }, data: frame.customData });
  selection.hovered = adjusting.group;
}

function adjust(event) {
  const { start } = adjusting;
  const pointer = { x: event.clientX, y: event.clientY };
  const dx = pointer.x - start.x;
  const dy = pointer.y - start.y;
  if (!adjusting.moved && Math.hypot(dx, dy) >= 3) {
    adjusting.moved = true;
    record(adjusting.before);
    // The copies go on top, grouped as the originals, and move; the originals stay.
    if (adjusting.isCopy) {
      const [copy, ...others] = copiesOf(copiedWith(frameOf(adjusting.group)));
      api.updateScene({ elements: [...api.getSceneElementsIncludingDeleted(), copy, ...others], captureUpdate: "NEVER" });
      Object.assign(adjusting, moving(copy, others));
      selection.hovered = adjusting.group;
    }
    if (adjusting.from === "text") freeText();
  }
  if (!adjusting.moved) return;
  const { mode, rect, data, group, others } = adjusting;
  postPointer(pointer.x, pointer.y);
  const lines = event.metaKey ? { x: [], y: [] } : snapLines(pointer, [group, ...others.map((other) => other.group)]);
  let next;
  let snapX;
  let snapY;
  let point;
  if (mode === "move") {
    next = { ...rect, x: rect.x + dx, y: rect.y + dy };
    snapX = nearestOf(lines.x, [next.x, next.x + next.width / 2, next.x + next.width]);
    snapY = nearestOf(lines.y, [next.y, next.y + next.height / 2, next.y + next.height]);
    next.x += snapX?.shift ?? 0;
    next.y += snapY?.shift ?? 0;
    point = { x: snapX?.value ?? pointer.x, y: snapY?.value ?? pointer.y };
  } else {
    // The corner follows the pointer, and the opposite one stays: the component is never
    // smaller than 16 × 12, and never turns over.
    const isLeft = adjusting.corner.includes("w");
    const isTop = adjusting.corner.includes("n");
    const fixed = { x: isLeft ? rect.x + rect.width : rect.x, y: isTop ? rect.y + rect.height : rect.y };
    const corner = { x: (isLeft ? rect.x : rect.x + rect.width) + dx, y: (isTop ? rect.y : rect.y + rect.height) + dy };
    snapX = nearest(lines.x, corner.x);
    snapY = nearest(lines.y, corner.y);
    point = { x: snapX?.value ?? corner.x, y: snapY?.value ?? corner.y };
    const width = Math.max(16, isLeft ? fixed.x - point.x : point.x - fixed.x);
    const height = Math.max(12, isTop ? fixed.y - point.y : point.y - fixed.y);
    next = { ...rect, x: isLeft ? fixed.x - width : fixed.x, y: isTop ? fixed.y - height : fixed.y, width, height };
  }
  showGuides(snapX, snapY, point);
  rebuild(group, next, data);
  for (const other of others) rebuild(other.group, { ...other.rect, x: other.rect.x + next.x - rect.x, y: other.rect.y + next.y - rect.y }, other.data);
  showHandles();
}

// Takes the pointer events of the handles and of a move or resize under way; over the canvas,
// shows the handles of the component under the pointer.
function editWireframe(event) {
  if (adjusting) {
    event.stopImmediatePropagation();
    event.preventDefault();
    if (event.type === "pointermove") adjust(event);
    if (event.type === "pointerup") {
      const { from, moved, menuBefore, pressedAt, adds } = adjusting;
      const frame = frameOf(adjusting.group);
      adjusting = null;
      hideGuides();
      // A click on a component or its text selects it; a double-click types its text.
      if (!moved && frame && adds && (from === "body" || from === "text")) {
        toggleSelected(frame.groupIds[0]);
      } else if (!moved && frame && (from === "body" || from === "text")) {
        selectGroup(frame.groupIds[0]);
        if (isDoubleClick(frame.groupIds[0], pressedAt)) editText(frame);
      }
      // A click on the grip selects the component.
      if (!moved && frame && from === "grip") selectGroup(frame.groupIds[0]);
      // A click on the chip's name opens the kinds dropdown, or closes it.
      if (!moved && frame && from === "chip" && kindNames[frame.customData.tildeWireframe]) selection.menu = menuBefore === "kinds" ? null : "kinds";
      showHandles();
    }
    return true;
  }
  if (event.type === "pointerdown" && labelled && event.target !== labelField) {
    endLabel(true);
  }
  if (!isHandle(event.target)) {
    if (event.type === "pointerdown" && isDrawHit(event.clientX, event.clientY, event.target, false)) {
      cancelHoverHide();
      if (!selection.menu) selection.hovered = null;
      selectGroup(null);
      hideHandles();
      return false;
    }
    if (event.type === "pointermove" && !isPressed && isDrawHit(event.clientX, event.clientY, event.target, true)) {
      cancelHoverHide();
      if (selection.hovered && !selection.menu) {
        selection.hovered = null;
        showHandles();
      }
      isOverComponent = false;
      setMoveCursor("");
      return false;
    }
    // A press on the selected component's text, with any tool, may move the text off it; ⌥
    // still copies the component.
    const textOwner = textAt(event.clientX, event.clientY);
    const texted = textOwner && textOwner.groupIds[0] === selection.selected && !event.altKey ? textOwner : null;
    if (event.type === "pointerdown" && texted) {
      event.stopImmediatePropagation();
      event.preventDefault();
      startAdjusting(event, texted, "move", "text");
      return true;
    }
    if (event.type === "pointerdown") {
      cancelHoverHide();
      const component = movableAt(event);
      if (component) {
        event.stopImmediatePropagation();
        event.preventDefault();
        startAdjusting(event, component, "move", "body");
        return true;
      }
      hideHandles();
    }
    if (event.type === "pointermove" && !isPressed) {
      const prevHovered = selection.hovered;
      const prevMenu = selection.menu;
      const group = componentAt(event.clientX, event.clientY)?.groupIds[0] ?? null;
      if (selection.menu) {
        // Keep the open style menu anchored while the pointer moves across the gap to it.
        cancelHoverHide();
      } else if (group) {
        cancelHoverHide();
        hideDrawChip();
        selection.hovered = group;
      } else if (selection.hovered && !hoverHideTimer) {
        // Short grace window so moving diagonally from the component to the chip keeps it visible.
        hoverHideTimer = setTimeout(() => {
          hoverHideTimer = null;
          if (!selection.menu) {
            selection.hovered = null;
            showHandles();
            refreshDrawChip();
          }
        }, 220);
      }
      const isMovable = (Boolean(movableAt(event)) || Boolean(texted)) && !labelled;
      isOverComponent = isMovable;
      let cursor = isSelectMode && !isHoveringDraw() ? "default" : "";
      if (isMovable) cursor = event.altKey ? "copy" : "move";
      setMoveCursor(cursor);
      if (selection.hovered !== prevHovered || selection.menu !== prevMenu) showHandles();
    }
    return false;
  }
  cancelHoverHide();
  hideDrawChip();
  if (isHoveringDraw()) exitDrawHoverSync();
  event.stopImmediatePropagation();
  event.preventDefault();
  cursorRing.style.display = "none";
  hideGuides();
  const group = selection.hovered ?? selection.selected;
  const frame = group ? frameOf(group) : null;
  if (event.type !== "pointerdown" || !frame) return true;
  // The Comment button opens Tilde's native comment panel for this component.
  if (event.target.closest("[data-menu=comment]")) {
    openComponentComment(group);
    return true;
  }
  const action = event.target.closest("[data-action]")?.dataset.action;
  if (action === "delete") {
    deleteComponent(group);
    return true;
  }
  if (action) {
    record();
    rebuild(group, frame, changedData(frame, action));
    showHandles();
    return true;
  }
  const kind = event.target.closest("[data-kind]")?.dataset.kind;
  if (kind) {
    if (frame.customData.tildeWireframe !== kind) {
      record();
      rebuild(group, frame, changedKind(frame, kind));
    }
    // Keep the menu open so rows/cols, fill, or borders can be adjusted right away.
    showHandles();
    return true;
  }
  if (typeMenu.contains(event.target)) return true;
  const corner = event.target.closest("[data-corner]")?.dataset.corner;
  if (corner) {
    startAdjusting(event, frame, "resize", "corner", corner);
    return true;
  }
  startAdjusting(event, frame, "move", event.target.closest("#tilde-grip") ? "grip" : "chip");
  return true;
}

const retargeted = new WeakSet();
export const isResent = (event) => retargeted.has(event);

// Sends Excalidraw a copy of a pointer event at `point`, without ⌘, in place of the event.
function resend(event, point) {
  event.stopImmediatePropagation();
  const copy = new PointerEvent(event.type, {
    bubbles: true, cancelable: true, composed: true, view: window,
    clientX: point.x, clientY: point.y, screenX: event.screenX + point.x - event.clientX, screenY: event.screenY + point.y - event.clientY,
    pointerId: event.pointerId, pointerType: event.pointerType, isPrimary: event.isPrimary, button: event.button, buttons: event.buttons,
    pressure: event.pressure, width: event.width, height: event.height,
    shiftKey: event.shiftKey, altKey: event.altKey, ctrlKey: event.ctrlKey, metaKey: false,
  });
  retargeted.add(copy);
  event.target.dispatchEvent(copy);
}

let lastPointer = null;

export function snapAgain() {
  if (!isWireframeEditing() || !lastPointer?.target.isConnected) return;
  lastPointer.target.dispatchEvent(new PointerEvent("pointermove", lastPointer.init));
}

export function snapPointer(event) {
  if (retargeted.has(event)) return;
  const active = isWireframeEditing() && !editing;
  if (!active && !adjusting && !labelled) return;
  if (active) {
    lastPointer = {
      target: event.target,
      init: {
        bubbles: true, cancelable: true, composed: true, view: window,
        clientX: event.clientX, clientY: event.clientY, screenX: event.screenX, screenY: event.screenY,
        pointerId: event.pointerId, pointerType: event.pointerType, isPrimary: event.isPrimary, button: event.button, buttons: event.buttons,
        pressure: event.pressure, width: event.width, height: event.height,
        shiftKey: event.shiftKey, altKey: event.altKey, ctrlKey: event.ctrlKey, metaKey: event.metaKey,
      },
    };
  }
  if (isSecondary(event)) {
    if (isSelectMode && componentAt(event.clientX, event.clientY)) {
      event.stopImmediatePropagation();
      event.preventDefault();
    }
    return;
  }
  if (editWireframe(event)) return;
  if (isSelectMode) {
    // Press was not on a wireframe component: clear wireframe selection and let Draw's selection handler run.
    if (event.type === "pointerdown") selectGroup(null);
    hideGuides();
    return;
  }
  if (!wireframeTool) return;
  if (isDrawHit(event.clientX, event.clientY, event.target, event.type !== "pointerdown")) {
    hideGuides();
    return;
  }
  if (event.type === "pointerdown") {
    if (isHoveringDraw()) exitDrawHoverSync();
    wireframePress = { ids: new Set(api.getSceneElementsIncludingDeleted().map((element) => element.id)), x: event.clientX, y: event.clientY, time: event.timeStamp, tool: wireframeTool, adds: addsToSelection(event) };
  }
  const tool = api?.getAppState().activeTool.type;
  const pointer = { x: event.clientX, y: event.clientY };
  if (tool !== "rectangle" || editing || labelled || isOverComponent) {
    hideGuides();
    return;
  }
  if (event.metaKey) {
    hideGuides();
    resend(event, pointer);
    return;
  }
  const lines = snapLines(pointer);
  const x = nearest(lines.x, pointer.x);
  const y = nearest(lines.y, pointer.y);
  const point = { x: x?.value ?? pointer.x, y: y?.value ?? pointer.y };
  showGuides(x, y, point);
  if (x || y) resend(event, point);
}
