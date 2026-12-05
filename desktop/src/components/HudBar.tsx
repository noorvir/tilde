import { useEffect, useState } from "react";
import { api, type UiSnapshot, withMinSpinner } from "../ipc";

export function HudBar() {
  const [snap, setSnap] = useState<UiSnapshot | null>(null);
  const [sending, setSending] = useState(false);
  const [notice, setNotice] = useState<string | null>(null);

  useEffect(() => {
    void api.getState().then(setSnap);
    let unlisten: (() => void) | undefined;
    void api.onState(setSnap).then((fn) => {
      unlisten = fn;
    });
    return () => unlisten?.();
  }, []);

  async function trigger(event: string) {
    setNotice(null);
    const [next] = await api.dispatchFlow(event);
    setSnap(next);
  }

  async function handleRecordToggle() {
    setNotice(null);
    try {
      if (snap?.isRecordingActive) {
        const next = await api.stopRecording();
        setSnap(next);
        setNotice("Clip added");
      } else {
        await api.dispatchFlow("toggleRecordingMode");
        const next = await api.startRecording(
          { kind: "screen", displayId: "x11-0", name: "Primary Display" },
          false
        );
        setSnap(next);
        setNotice("Recording screen");
      }
    } catch (err) {
      setNotice(String(err));
    }
  }

  async function handleSend() {
    setSending(true);
    setNotice(null);
    try {
      await withMinSpinner(() => api.sendSession());
      setNotice("Sent");
    } catch (err) {
      setNotice(String(err));
    } finally {
      setSending(false);
    }
  }

  const notesCount = snap?.notes.length ?? 0;
  const isRecordingActive = snap?.isRecordingActive ?? false;

  return (
    <div style={{ padding: 8 }}>
      <div className="hud-pill" role="toolbar" aria-label="Tilde annotation controls">
        <button
          type="button"
          className={snap?.mode === "annotating" && !snap.isDrawing && !snap.isPaused ? "active" : ""}
          onClick={() => void trigger("toggleAnnotating")}
          aria-label="Annotate"
        >
          Annotate
        </button>
        <button
          type="button"
          className={snap?.isDrawing && !snap.isWireframe ? "active" : ""}
          onClick={() => void trigger("startDrawing")}
          aria-label="Draw"
        >
          Draw
        </button>
        <button
          type="button"
          className={snap?.isWireframe ? "active" : ""}
          onClick={() => void trigger("startWireframe")}
          aria-label="Wireframe"
        >
          Wireframe
        </button>
        <button
          type="button"
          className={isRecordingActive ? "danger" : snap?.isRecording ? "active" : ""}
          onClick={() => void handleRecordToggle()}
          aria-label={isRecordingActive ? "Stop recording" : "Record"}
        >
          {isRecordingActive ? "Stop" : "Record"}
        </button>
        <span className="badge" aria-label="Note count">
          {notesCount}
        </span>
        <button
          type="button"
          className="primary"
          disabled={sending || notesCount === 0}
          onClick={() => void handleSend()}
          aria-label="Send"
        >
          <span className={sending ? "btn-label hidden-for-spinner" : "btn-label"}>Send</span>
          {sending && <span className="btn-spinner" aria-hidden="true" />}
        </button>
        <button
          type="button"
          onClick={() => void trigger("requestCancel")}
          aria-label="Close session"
        >
          Close
        </button>
      </div>
      {notice && (
        <div role="status" aria-live="polite" style={{ marginTop: 6, fontSize: 12, color: "var(--muted)" }}>
          {notice}
        </div>
      )}
    </div>
  );
}
