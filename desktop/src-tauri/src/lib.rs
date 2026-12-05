use rand::Rng;
use serde::{Deserialize, Serialize};
use std::path::PathBuf;
use std::sync::Mutex;
use tauri::tray::TrayIconBuilder;
use tauri::{Emitter, Manager, State};
use tilde_core::feedback::{Annotation, Feedback, Point, Rect, Target};
use tilde_core::flow::{Effect, Event, Facts, Mode, SessionFlow};
use tilde_core::http::LoopbackMcpHttp;
use tilde_core::installer::{
    install, status, uninstall, Harness, InstallConfig, InstallStatus, TargetOs,
};
use tilde_core::mcp::McpServer;
use tilde_core::report::{default_inbox_root, home_dir, report_text, save_to_inbox};
use tilde_core::session_store::{SessionState, SessionStore};
use tilde_platform::types::{
    DisplayInfo, PickedElement, PlatformCapabilities, RecordingSource, WindowInfo,
};
use tilde_platform::{create_backend, PlatformBackend};
use uuid::Uuid;

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DraftNote {
    pub id: String,
    pub comment: String,
    pub chip: String,
    pub frame: Rect,
    pub target: Target,
    pub unfinished: bool,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct UiSnapshot {
    pub session_id: Option<String>,
    pub client: Option<String>,
    pub mode: String,
    pub is_drawing: bool,
    pub is_wireframe: bool,
    pub is_paused: bool,
    pub is_recording: bool,
    pub panel: Option<String>,
    pub question: Option<String>,
    pub notes: Vec<DraftNote>,
    pub mcp_port: u16,
    pub mcp_url: String,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct HarnessRow {
    pub id: Harness,
    pub name: String,
    pub status: InstallStatus,
    pub config_path: String,
}

struct SessionRuntime {
    flow: SessionFlow,
    drafts: Vec<DraftNote>,
    active_recording: Option<u64>,
}

pub struct AppState {
    store: SessionStore,
    backend: Box<dyn PlatformBackend>,
    runtime: Mutex<SessionRuntime>,
    mcp_port: u16,
    local_token: String,
    inbox: PathBuf,
}

impl AppState {
    fn snapshot(&self) -> UiSnapshot {
        let rt = self.runtime.lock().unwrap();
        let active = self.store.active();
        let (mode, is_drawing, is_wireframe, is_paused, is_recording, panel, question) =
            match &rt.flow.mode {
                Mode::Idle => ("idle".into(), false, false, false, false, None, None),
                Mode::Sending { .. } => ("sending".into(), false, false, false, false, None, None),
                Mode::Sent { .. } => ("sent".into(), false, false, false, false, None, None),
                Mode::Open(o) => {
                    let mode_name = match &o.activity {
                        tilde_core::flow::Activity::Annotating => "annotating",
                        tilde_core::flow::Activity::Recording(_) => "recording",
                        tilde_core::flow::Activity::Picking { .. } => "picking",
                    };
                    (
                        mode_name.into(),
                        o.is_drawing(),
                        o.canvas == Some(tilde_core::flow::Canvas::Wireframe),
                        !o.pauses.is_empty(),
                        matches!(o.activity, tilde_core::flow::Activity::Recording(_)),
                        o.panel.map(|p| format!("{p:?}").to_lowercase()),
                        o.question.map(|q| format!("{q:?}")),
                    )
                }
            };
        UiSnapshot {
            session_id: active.as_ref().map(|s| s.id.clone()),
            client: active.map(|s| s.client),
            mode,
            is_drawing,
            is_wireframe,
            is_paused,
            is_recording,
            panel,
            question,
            notes: rt.drafts.clone(),
            mcp_port: self.mcp_port,
            mcp_url: format!("http://127.0.0.1:{}/mcp", self.mcp_port),
        }
    }

    fn install_config(&self) -> InstallConfig {
        InstallConfig {
            home: home_dir(),
            appdata: std::env::var("APPDATA").ok().map(PathBuf::from),
            mcp_url: format!("http://127.0.0.1:{}/mcp", self.mcp_port),
            bearer_token: self.local_token.clone(),
            os: TargetOs::current(),
        }
    }
}

#[tauri::command]
fn get_state(state: State<'_, AppState>) -> UiSnapshot {
    state.snapshot()
}

#[tauri::command]
fn get_capabilities(state: State<'_, AppState>) -> PlatformCapabilities {
    state.backend.capabilities()
}

#[tauri::command]
fn list_displays(state: State<'_, AppState>) -> Result<Vec<DisplayInfo>, String> {
    state.backend.list_displays().map_err(|e| e.to_string())
}

#[tauri::command]
fn list_windows(state: State<'_, AppState>) -> Result<Vec<WindowInfo>, String> {
    state.backend.list_windows().map_err(|e| e.to_string())
}

#[tauri::command]
fn pick_element(state: State<'_, AppState>, x: f64, y: f64) -> Result<Option<PickedElement>, String> {
    state
        .backend
        .pick_element(Point { x, y })
        .map_err(|e| e.to_string())
}

#[tauri::command]
fn start_local_session(app: tauri::AppHandle, state: State<'_, AppState>) -> UiSnapshot {
    if state.store.active().is_none() {
        let _ = state.store.start(None, "You", None, None, true, true);
        let mut rt = state.runtime.lock().unwrap();
        rt.drafts.clear();
        let _ = rt.flow.handle(Event::Begin, Facts::default());
        let _ = rt.flow.handle(Event::ToggleAnnotating, Facts::default());
    }
    if let Some(hud) = app.get_webview_window("hud") {
        let _ = hud.show();
    }
    let snap = state.snapshot();
    let _ = app.emit("tilde:state", &snap);
    snap
}

#[tauri::command]
fn dispatch_flow_event(
    app: tauri::AppHandle,
    state: State<'_, AppState>,
    event: String,
    comment_has_text: Option<bool>,
) -> Result<(UiSnapshot, Vec<Effect>), String> {
    let parsed = Event::parse(&event)?;
    let effects = {
        let mut rt = state.runtime.lock().unwrap();
        let facts = Facts {
            notes: rt.drafts.len() as i64,
            unfinished: rt.drafts.iter().filter(|d| d.unfinished).count() as i64,
            comment_has_text: comment_has_text.unwrap_or(false),
            ..Facts::default()
        };
        let eff = rt.flow.handle(parsed, facts);
        if eff.contains(&Effect::ClearDrafts) {
            rt.drafts.clear();
        }
        if eff.contains(&Effect::CancelSession) {
            if let Some(active) = state.store.active() {
                state.store.finish(&active.id, SessionState::Cancelled);
            }
            rt.drafts.clear();
            let _ = rt.flow.handle(Event::Ended, Facts::default());
        }
        eff
    };
    let snap = state.snapshot();
    let _ = app.emit("tilde:state", &snap);
    Ok((snap, effects))
}

#[tauri::command]
fn add_note(
    app: tauri::AppHandle,
    state: State<'_, AppState>,
    comment: String,
    chip: String,
    frame: Rect,
    target: Target,
) -> UiSnapshot {
    let note = DraftNote {
        id: Uuid::new_v4().to_string(),
        comment,
        chip,
        frame,
        target,
        unfinished: false,
    };
    {
        let mut rt = state.runtime.lock().unwrap();
        rt.drafts.push(note);
        if let Some(active) = state.store.active() {
            state.store.update_note_count(rt.drafts.len(), &active.id);
        }
    }
    let snap = state.snapshot();
    let _ = app.emit("tilde:state", &snap);
    snap
}

#[tauri::command]
fn update_note_comment(
    app: tauri::AppHandle,
    state: State<'_, AppState>,
    id: String,
    comment: String,
) -> UiSnapshot {
    {
        let mut rt = state.runtime.lock().unwrap();
        if let Some(d) = rt.drafts.iter_mut().find(|d| d.id == id) {
            d.comment = comment;
            d.unfinished = false;
        }
    }
    let snap = state.snapshot();
    let _ = app.emit("tilde:state", &snap);
    snap
}

#[tauri::command]
fn delete_note(app: tauri::AppHandle, state: State<'_, AppState>, id: String) -> UiSnapshot {
    {
        let mut rt = state.runtime.lock().unwrap();
        rt.drafts.retain(|d| d.id != id);
        if let Some(active) = state.store.active() {
            state.store.update_note_count(rt.drafts.len(), &active.id);
        }
    }
    let snap = state.snapshot();
    let _ = app.emit("tilde:state", &snap);
    snap
}

#[tauri::command]
fn send_session(app: tauri::AppHandle, state: State<'_, AppState>) -> Result<String, String> {
    let active = state
        .store
        .active()
        .ok_or_else(|| "No active session".to_string())?;
    let drafts = {
        let rt = state.runtime.lock().unwrap();
        rt.drafts
            .iter()
            .filter(|d| !d.unfinished)
            .cloned()
            .collect::<Vec<_>>()
    };
    if drafts.is_empty() {
        return Err("No finished annotations to send".into());
    }
    let annotations: Vec<Annotation> = drafts
        .into_iter()
        .map(|d| {
            let image = state.backend.capture_region_png(d.frame).ok().filter(|b| !b.is_empty());
            Annotation {
                id: Uuid::parse_str(&d.id).unwrap_or_else(|_| Uuid::new_v4()),
                comment: d.comment,
                target: d.target,
                frame: d.frame,
                image,
                context_image: None,
            }
        })
        .collect();
    let feedback = Feedback::new(annotations);
    let folder = save_to_inbox(&feedback, &active.id, active.node.as_deref(), &state.inbox)
        .map_err(|e| format!("Failed to save report: {e}"))?;
    let markdown = report_text(&feedback, Some(&folder), None);
    state.store.finish(
        &active.id,
        SessionState::Sent {
            feedback,
            folder: Some(folder),
        },
    );
    {
        let mut rt = state.runtime.lock().unwrap();
        rt.drafts.clear();
        rt.flow = SessionFlow::idle();
    }
    let snap = state.snapshot();
    let _ = app.emit("tilde:state", &snap);
    Ok(markdown)
}

#[tauri::command]
fn start_recording(
    state: State<'_, AppState>,
    source: RecordingSource,
    include_mic: bool,
) -> Result<u64, String> {
    let out = std::env::temp_dir().join(format!("tilde-clip-{}.mp4", Uuid::new_v4()));
    let id = state
        .backend
        .start_recording(&source, &out, include_mic)
        .map_err(|e| e.to_string())?;
    state.runtime.lock().unwrap().active_recording = Some(id);
    Ok(id)
}

#[tauri::command]
fn stop_recording(app: tauri::AppHandle, state: State<'_, AppState>) -> Result<UiSnapshot, String> {
    let id = state
        .runtime
        .lock()
        .unwrap()
        .active_recording
        .take()
        .ok_or_else(|| "No active recording".to_string())?;
    let clip = state
        .backend
        .stop_recording(id)
        .map_err(|e| e.to_string())?;
    let note = DraftNote {
        id: Uuid::new_v4().to_string(),
        comment: String::new(),
        chip: format!("Recording {}", tilde_core::report::clip_length(clip.seconds)),
        frame: Rect::default(),
        target: Target::Recording {
            video: clip.video,
            seconds: clip.seconds,
            source: "Screen".into(),
        },
        unfinished: false,
    };
    {
        let mut rt = state.runtime.lock().unwrap();
        rt.drafts.push(note);
    }
    let snap = state.snapshot();
    let _ = app.emit("tilde:state", &snap);
    Ok(snap)
}

#[tauri::command]
fn list_harnesses(state: State<'_, AppState>) -> Vec<HarnessRow> {
    let cfg = state.install_config();
    Harness::ALL
        .iter()
        .map(|&h| HarnessRow {
            id: h,
            name: h.display_name().into(),
            status: status(&cfg, h),
            config_path: cfg.mcp_config_path(h).display().to_string(),
        })
        .collect()
}

#[tauri::command]
fn install_harness(state: State<'_, AppState>, harness: Harness) -> Result<Vec<HarnessRow>, String> {
    let cfg = state.install_config();
    install(&cfg, harness).map_err(|e| e.to_string())?;
    Ok(list_harnesses(state))
}

#[tauri::command]
fn uninstall_harness(state: State<'_, AppState>, harness: Harness) -> Result<Vec<HarnessRow>, String> {
    let cfg = state.install_config();
    uninstall(&cfg, harness).map_err(|e| e.to_string())?;
    Ok(list_harnesses(state))
}

fn generate_local_token() -> String {
    let mut bytes = [0u8; 24];
    rand::thread_rng().fill(&mut bytes);
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

pub fn run() {
    let rt = tokio::runtime::Runtime::new().expect("tokio runtime");
    let store = SessionStore::new();
    let token = generate_local_token();
    let inbox = default_inbox_root();
    let mcp = McpServer::new(store.clone(), token.clone(), Some(inbox.clone()), None);
    let http = rt
        .block_on(LoopbackMcpHttp::bind(0, mcp))
        .expect("bind loopback MCP server");
    let port = http.port();
    rt.spawn(http.serve());

    let state = AppState {
        store,
        backend: create_backend(),
        runtime: Mutex::new(SessionRuntime {
            flow: SessionFlow::idle(),
            drafts: Vec::new(),
            active_recording: None,
        }),
        mcp_port: port,
        local_token: token,
        inbox,
    };

    tauri::Builder::default()
        .manage(state)
        .setup(|app| {
            let _ = TrayIconBuilder::new().tooltip("Tilde").build(app);
            Ok(())
        })
        .invoke_handler(tauri::generate_handler![
            get_state,
            get_capabilities,
            list_displays,
            list_windows,
            pick_element,
            start_local_session,
            dispatch_flow_event,
            add_note,
            update_note_comment,
            delete_note,
            send_session,
            start_recording,
            stop_recording,
            list_harnesses,
            install_harness,
            uninstall_harness,
        ])
        .run(tauri::generate_context!())
        .expect("error running Tilde desktop app");
}
