import { useEffect, useRef, useState } from "react";
import { api, type PickedElement, type Rect, type Target, type UiSnapshot } from "../ipc";

interface PendingSelection {
  frame: Rect;
  chip: string;
  target: Target;
}

export function OverlaySurface() {
  const [snap, setSnap] = useState<UiSnapshot | null>(null);
  const [hover, setHover] = useState<PickedElement | null>(null);
  const [dragRect, setDragRect] = useState<Rect | null>(null);
  const [pending, setPending] = useState<PendingSelection | null>(null);
  const [draftComment, setDraftComment] = useState("");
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
    if (pending) {
      return;
    }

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

    if (picking.current) {
      return;
    }

    picking.current = true;
    try {
      const picked = await api.pickElement(ev.screenX, ev.screenY);
      setHover(picked);
    } finally {
      picking.current = false;
    }
  }

  function onPointerDown(ev: React.PointerEvent<HTMLDivElement>) {
    if (pending) {
      return;
    }
    dragStart.current = { x: ev.clientX, y: ev.clientY };
    setDragRect(null);
  }

  function onPointerUp() {
    if (pending) {
      return;
    }

    const start = dragStart.current;
    dragStart.current = null;

    if (dragRect && dragRect.width >= 8 && dragRect.height >= 8) {
      setPending({
        frame: dragRect,
        chip: "Region",
        target: { kind: "region" },
      });
      setDraftComment("");
      setDragRect(null);
      return;
    }

    if (start && hover) {
      setPending({
        frame: hover.frame,
        chip: hover.chip,
        target: {
          kind: "element",
          element: { kind: "native", ...hover.element },
        },
      });
      setDraftComment("");
    }
    setDragRect(null);
  }

  async function commitPending() {
    if (!pending) {
      return;
    }
    const comment = draftComment.trim();
    if (!comment) {
      return;
    }
    await api.addNote({
      comment,
      chip: pending.chip,
      frame: pending.frame,
      target: pending.target,
    });
    setPending(null);
    setDraftComment("");
  }

  function cancelPending() {
    setPending(null);
    setDraftComment("");
  }

  const activeBox = pending?.frame ?? dragRect ?? hover?.frame ?? null;

  return (
    <div
      className="overlay-canvas"
      onPointerMove={(e) => void onPointerMove(e)}
      onPointerDown={onPointerDown}
      onPointerUp={onPointerUp}
    >
      {activeBox && (
        <div
          className="highlight-box"
          style={{
            left: activeBox.x,
            top: activeBox.y,
            width: activeBox.width,
            height: activeBox.height,
          }}
        />
      )}

      {pending && (
        <form
          className="comment-panel"
          style={{
            position: "fixed",
            left: Math.min(pending.frame.x, Math.max(16, window.innerWidth - 320)),
            top: Math.min(pending.frame.y + pending.frame.height + 10, Math.max(16, window.innerHeight - 190)),
            width: 300,
          }}
          onPointerDown={(e) => e.stopPropagation()}
          onPointerUp={(e) => e.stopPropagation()}
          onSubmit={(e) => {
            e.preventDefault();
            void commitPending();
          }}
        >
          <label htmlFor="overlay-comment-input" style={{ fontSize: 12, color: "var(--muted)" }}>
            Note for {pending.chip}
          </label>
          <textarea
            id="overlay-comment-input"
            autoFocus
            value={draftComment}
            onChange={(e) => setDraftComment(e.target.value)}
            onKeyDown={(e) => {
              if ((e.metaKey || e.ctrlKey) && e.key === "Enter") {
                e.preventDefault();
                void commitPending();
              } else if (e.key === "Escape") {
                e.preventDefault();
                cancelPending();
              }
            }}
            placeholder="Describe what should change"
          />
          <div style={{ display: "flex", justifyContent: "flex-end", gap: 8 }}>
            <button type="button" onClick={cancelPending}>
              Cancel
            </button>
            <button type="submit" className="primary">
              Add Note
            </button>
          </div>
        </form>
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
