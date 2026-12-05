import { useEffect, useRef, useState } from "react";
import { api, type PickedElement, type Rect, type UiSnapshot } from "../ipc";

export function OverlaySurface() {
  const [snap, setSnap] = useState<UiSnapshot | null>(null);
  const [hover, setHover] = useState<PickedElement | null>(null);
  const [dragRect, setDragRect] = useState<Rect | null>(null);
  const dragStart = useRef<{ x: number; y: number } | null>(null);
  const picking = useRef(false);

  useEffect(() => {
    void api.getState().then(setSnap);
    let unlisten: (() => void) | undefined;
    void api.onState(setSnap).then((fn) => {
      unlisten = fn;
    });
    return () => unlisten?.();
  }, []);

  async function onPointerMove(ev: React.PointerEvent<HTMLDivElement>) {
    if (dragStart.current) {
      const start = dragStart.current;
      const x = Math.min(start.x, ev.clientX);
      const y = Math.min(start.y, ev.clientY);
      setDragRect({
        x,
        y,
        width: Math.abs(ev.clientX - start.x),
        height: Math.abs(ev.clientY - start.y),
      });
      return;
    }
    if (picking.current) return;
    picking.current = true;
    try {
      const picked = await api.pickElement(ev.screenX, ev.screenY);
      setHover(picked);
    } finally {
      picking.current = false;
    }
  }

  function onPointerDown(ev: React.PointerEvent<HTMLDivElement>) {
    dragStart.current = { x: ev.clientX, y: ev.clientY };
    setDragRect(null);
  }

  async function onPointerUp() {
    const start = dragStart.current;
    dragStart.current = null;
    if (dragRect && dragRect.width >= 8 && dragRect.height >= 8) {
      await api.addNote({
        comment: "",
        chip: "Region",
        frame: dragRect,
        target: { kind: "region" },
      });
      setDragRect(null);
      return;
    }
    if (start && hover) {
      await api.addNote({
        comment: "",
        chip: hover.chip,
        frame: hover.frame,
        target: { kind: "region" },
      });
    }
    setDragRect(null);
  }

  return (
    <div
      className="overlay-canvas"
      onPointerMove={(e) => void onPointerMove(e)}
      onPointerDown={onPointerDown}
      onPointerUp={() => void onPointerUp()}
    >
      {hover && !dragRect && (
        <div
          className="highlight-box"
          style={{
            left: hover.frame.x,
            top: hover.frame.y,
            width: hover.frame.width,
            height: hover.frame.height,
          }}
        />
      )}
      {dragRect && (
        <div
          className="highlight-box"
          style={{
            left: dragRect.x,
            top: dragRect.y,
            width: dragRect.width,
            height: dragRect.height,
          }}
        />
      )}
      {snap?.notes.map((note, idx) => (
        <button
          key={note.id}
          type="button"
          className="note-marker"
          style={{ left: note.frame.x + note.frame.width, top: note.frame.y }}
          aria-label={`Open note ${idx + 1}`}
          onClick={(e) => {
            e.stopPropagation();
            void api.dispatchFlow("openPreview");
          }}
        >
          {idx + 1}
        </button>
      ))}
    </div>
  );
}
