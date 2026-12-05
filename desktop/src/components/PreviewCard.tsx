import { useEffect, useState } from "react";
import { api, type UiSnapshot } from "../ipc";

export function PreviewCard() {
  const [snap, setSnap] = useState<UiSnapshot | null>(null);
  const [index, setIndex] = useState(0);
  const [draft, setDraft] = useState("");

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

  useEffect(() => {
    setDraft(current?.comment ?? "");
  }, [current?.id, current?.comment]);

  if (!current) {
    return (
      <div style={{ padding: 16, color: "var(--muted)" }}>
        No annotations in this session.
      </div>
    );
  }

  const isDirty = draft !== current.comment;

  async function saveDraft() {
    if (!current) {
      return;
    }
    const trimmed = draft.trim();
    if (!trimmed) {
      return;
    }
    await api.updateNoteComment(current.id, trimmed);
  }

  return (
    <div style={{ padding: 12 }}>
      <div className="comment-panel">
        <div style={{ display: "flex", justifyContent: "space-between", alignItems: "center" }}>
          <strong>
            {index + 1} / {notes.length} {current.chip}
          </strong>
          <div style={{ display: "flex", gap: 6 }}>
            <button
              type="button"
              disabled={index <= 0}
              onClick={() => setIndex((i) => Math.max(0, i - 1))}
            >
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
          value={draft}
          onChange={(e) => setDraft(e.target.value)}
          onKeyDown={(e) => {
            if ((e.metaKey || e.ctrlKey) && e.key === "Enter") {
              e.preventDefault();
              void saveDraft();
            } else if (e.key === "Escape") {
              e.preventDefault();
              setDraft(current.comment);
            }
          }}
        />
        <div style={{ display: "flex", justifyContent: "space-between", gap: 8 }}>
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
          <div style={{ display: "flex", gap: 8 }}>
            {isDirty && (
              <button type="button" onClick={() => setDraft(current.comment)}>
                Discard
              </button>
            )}
            <button type="button" className="primary" onClick={() => void saveDraft()}>
              Save
            </button>
            <button type="button" onClick={() => void api.dispatchFlow("closePreview")}>
              Close
            </button>
          </div>
        </div>
      </div>
    </div>
  );
}
