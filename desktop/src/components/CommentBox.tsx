import { useState } from "react";
import { api } from "../ipc";

export function CommentBox() {
  const [text, setText] = useState("");

  async function submit() {
    const trimmed = text.trim();
    if (!trimmed) {
      return;
    }
    await api.addNote({
      comment: trimmed,
      chip: "Note",
      frame: { x: 0, y: 0, width: 100, height: 40 },
      target: { kind: "region" },
    });
    await api.dispatchFlow("submitComment", true);
    setText("");
  }

  function onKeyDown(ev: React.KeyboardEvent<HTMLTextAreaElement>) {
    if ((ev.metaKey || ev.ctrlKey) && ev.key === "Enter") {
      ev.preventDefault();
      void submit();
    } else if (ev.key === "Escape") {
      ev.preventDefault();
      void api.dispatchFlow("escape", text.trim().length > 0);
    }
  }

  return (
    <div style={{ padding: 8 }}>
      <form
        className="comment-panel"
        onSubmit={(e) => {
          e.preventDefault();
          void submit();
        }}
      >
        <label htmlFor="tilde-comment-input" style={{ fontSize: 12, color: "var(--muted)" }}>
          Feedback note
        </label>
        <textarea
          id="tilde-comment-input"
          autoFocus
          value={text}
          onChange={(e) => setText(e.target.value)}
          onKeyDown={onKeyDown}
          placeholder="Describe what should change"
        />
        <div style={{ display: "flex", justifyContent: "flex-end", gap: 8 }}>
          <button
            type="button"
            onClick={() => void api.dispatchFlow("escape", text.trim().length > 0)}
          >
            Cancel
          </button>
          <button type="submit" className="primary">
            Add Note
          </button>
        </div>
      </form>
    </div>
  );
}
