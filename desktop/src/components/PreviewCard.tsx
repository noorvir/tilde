import { useEffect, useState } from "react";
import { api, type UiSnapshot } from "../ipc";

export function PreviewCard() {
  const [snap, setSnap] = useState<UiSnapshot | null>(null);
  const [index, setIndex] = useState(0);

  useEffect(() => {
    void api.getState().then(setSnap);
    let unlisten: (() => void) | undefined;
    void api.onState(setSnap).then((fn) => {
      unlisten = fn;
    });
    return () => unlisten?.();
  }, []);

  const notes = snap?.notes ?? [];
  const current = notes[index];

  if (!current) {
    return (
      <div style={{ padding: 16, color: "var(--muted)" }}>
        No annotations in this session.
      </div>
    );
  }

  return (
    <div style={{ padding: 12 }}>
      <div className="comment-panel">
        <div style={{ display: "flex", justifyContent: "space-between", alignItems: "center" }}>
          <strong>
            {index + 1} / {notes.length} {current.chip}
          </strong>
          <div style={{ display: "flex", gap: 6 }}>
            <button type="button" disabled={index <= 0} onClick={() => setIndex((i) => Math.max(0, i - 1))}>
              Previous
            </button>
            <button
              type="button"
              disabled={index >= notes.length - 1}
              onClick={() => setIndex((i) => Math.min(notes.length - 1, i + 1))}
            >
              Next
            </button>
          </div>
        </div>
        <label htmlFor="preview-comment" style={{ fontSize: 12, color: "var(--muted)" }}>
          Comment
        </label>
        <textarea
          id="preview-comment"
          value={current.comment}
          onChange={(e) => void api.updateNoteComment(current.id, e.target.value)}
        />
        <div style={{ display: "flex", justifyContent: "space-between" }}>
          <button
            type="button"
            className="danger"
            onClick={() => {
              void api.deleteNote(current.id);
              setIndex((i) => Math.max(0, i - 1));
            }}
          >
            Delete
          </button>
          <button type="button" onClick={() => void api.dispatchFlow("closePreview")}>
            Close
          </button>
        </div>
      </div>
    </div>
  );
}
