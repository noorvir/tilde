import { invoke } from "@tauri-apps/api/core";
import { listen, type UnlistenFn } from "@tauri-apps/api/event";

export interface Rect {
  x: number;
  y: number;
  width: number;
  height: number;
}

export interface NativeElement {
  app: string;
  bundle_id: string | null;
  window: string | null;
  role: string;
  title: string | null;
  value: string | null;
  label: string | null;
  identifier: string | null;
  url: string | null;
  path: string[];
}

export type Target =
  | { kind: "region" }
  | { kind: "drawing"; shapes: string }
  | { kind: "recording"; video: string; seconds: number; source: string }
  | {
      kind: "element";
      element:
        | ({ kind: "native" } & NativeElement)
        | {
            kind: "web";
            url: string;
            title: string;
            tag: string;
            selector: string;
            text: string;
            html: string;
            components: string[];
            source: string | null;
            styles: string;
          };
    };

export type RecordingSource =
  | { kind: "screen"; displayId: string; name: string }
  | { kind: "window"; windowId: number; title: string }
  | { kind: "phone"; deviceId: string; name: string };

export interface DraftNote {
  id: string;
  comment: string;
  chip: string;
  frame: Rect;
  target: Target;
  unfinished: boolean;
}

export interface UiSnapshot {
  sessionId: string | null;
  client: string | null;
  mode: string;
  isDrawing: boolean;
  isWireframe: boolean;
  isPaused: boolean;
  isRecording: boolean;
  isRecordingActive: boolean;
  panel: string | null;
  question: string | null;
  notes: DraftNote[];
  mcpPort: number;
  mcpUrl: string;
}

export interface PlatformCapabilities {
  os: string;
  displayServer: string;
  accessibilityPicking: boolean;
  windowStackTracking: boolean;
  nonActivatingOverlays: boolean;
  clickThroughPassthrough: boolean;
  scrollForwarding: boolean;
  captureSelfExclusion: boolean;
  hardwareVideoEncoding: boolean;
  wiredIphoneCapture: boolean;
  chromiumCookieImport: boolean;
  notes: string[];
}

export interface HarnessRow {
  id: string;
  name: string;
  status: "installed" | "notInstalled" | "notFound" | { failed: string };
  configPath: string;
}

export interface PickedElement {
  frame: Rect;
  chip: string;
  details: string[];
  element: NativeElement;
}

export const api = {
  getState: () => invoke<UiSnapshot>("get_state"),
  getCapabilities: () => invoke<PlatformCapabilities>("get_capabilities"),
  startLocalSession: () => invoke<UiSnapshot>("start_local_session"),
  dispatchFlow: (event: string, commentHasText?: boolean) =>
    invoke<[UiSnapshot, string[]]>("dispatch_flow_event", {
      event,
      commentHasText,
    }),
  pickElement: (x: number, y: number) =>
    invoke<PickedElement | null>("pick_element", { x, y }),
  addNote: (payload: { comment: string; chip: string; frame: Rect; target: Target }) =>
    invoke<UiSnapshot>("add_note", payload),
  updateNoteComment: (id: string, comment: string) =>
    invoke<UiSnapshot>("update_note_comment", { id, comment }),
  deleteNote: (id: string) => invoke<UiSnapshot>("delete_note", { id }),
  sendSession: () => invoke<string>("send_session"),
  startRecording: (source: RecordingSource, includeMic: boolean) =>
    invoke<UiSnapshot>("start_recording", { source, includeMic }),
  stopRecording: () => invoke<UiSnapshot>("stop_recording"),
  listHarnesses: () => invoke<HarnessRow[]>("list_harnesses"),
  installHarness: (harness: string) => invoke<HarnessRow[]>("install_harness", { harness }),
  uninstallHarness: (harness: string) => invoke<HarnessRow[]>("uninstall_harness", { harness }),
  onState: (cb: (snap: UiSnapshot) => void): Promise<UnlistenFn> =>
    listen<UiSnapshot>("tilde:state", (ev) => cb(ev.payload)),
};

/** Ensures loading spinners remain visible for at least 1000ms to prevent flicker. */
export async function withMinSpinner<T>(work: () => Promise<T>): Promise<T> {
  const started = performance.now();
  try {
    const result = await work();
    return result;
  } finally {
    const elapsed = performance.now() - started;
    if (elapsed < 1000) {
      await new Promise((resolve) => setTimeout(resolve, 1000 - elapsed));
    }
  }
}
