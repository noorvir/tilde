use rand::Rng;
use serde::{Deserialize, Serialize};
use serde_json::json;
use std::path::PathBuf;
use std::sync::Mutex;
use tauri::tray::TrayIconBuilder;
use tauri::{Emitter, Manager, State};
use tilde_core::feedback::{Annotation, Feedback, Point, Rect, Target};
use tilde_core::flow::{Activity, Canvas, Effect, Event, Facts, Mode, SessionFlow};
use tilde_core::http::LoopbackMcpHttp;
use tilde_core::installer::{
    install, status, uninstall, Harness, InstallConfig, InstallStatus, TargetOs,
};
use tilde_core::mcp::McpServer;
use tilde_core::report::{
    create_private_dir, default_inbox_root, home_dir, report_text, save_to_inbox, write_private,
};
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
    #[serde(skip)]
    pub poster_png: Option<Vec<u8>>,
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
    pub is_recording_active: bool,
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
    tracked_session_id: Option<String>,
}

pub struct AppState {
    store: SessionStore,
    backend: Box<dyn PlatformBackend>,
    runtime: Mutex<SessionRuntime>,
    mcp_port: u16,
    local_token: String,
    inbox: PathBuf,
    home: PathBuf,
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
                        Activity::Annotating => "annotating",
                        Activity::Recording(_) => "recording",
                        Activity::Picking { .. } => "picking",
                    };
                    (
                        mode_name.into(),
                        o.is_drawing(),
                        o.canvas == Some(Canvas::Wireframe),
                        !o.pauses.is_empty(),
                        matches!(o.activity, Activity::Recording(_)),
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
            is_recording_active: rt.active_recording.is_some(),
            panel,
            question,
            notes: rt.drafts.clone(),
            mcp_port: self.mcp_port,
            mcp_url: format!("http://127.0.0.1:{}/mcp", self.mcp_port),
        }
    }

    fn sync_from_store(&self) -> UiSnapshot {
        let active = self.store.active();
        let mut rt = self.runtime.lock().unwrap();

        match active {
            Some(session) if rt.tracked_session_id.as_deref() != Some(&session.id) => {
                rt.tracked_session_id = Some(session.id);
                rt.drafts.clear();
                rt.flow = SessionFlow::idle();
                let _ = rt.flow.handle(Event::Begin, Facts::default());
                let _ = rt.flow.handle(Event::ToggleAnnotating, Facts::default());
            }
            None if rt.tracked_session_id.is_some() => {
                rt.tracked_session_id = None;
                rt.drafts.clear();
                rt.flow = SessionFlow::idle();
            }
            _ => {}
        }

        drop(rt);
        self.snapshot()
    }

    fn install_config(&self) -> InstallConfig {
        InstallConfig {
            home: self.home.clone(),
            mcp_url: format!("http://127.0.0.1:{}/mcp", self.mcp_port),
            bearer_token: self.local_token.clone(),
            os: TargetOs::current(),
        }
    }
}

fn sync_windows(app: &tauri::AppHandle, snap: &UiSnapshot) {
    let is_open = snap.session_id.is_some() && snap.mode != "idle" && snap.mode != "sent";
    let show_overlay = is_open && snap.mode == "annotating" && !snap.is_drawing && !snap.is_paused;
    let show_drawing = is_open && snap.is_drawing && !snap.is_paused;

    let display_size = app
        .state::<AppState>()
        .backend
        .list_displays()
        .ok()
        .and_then(|d| d.into_iter().next())
        .map(|d| (d.frame.width.round() as u32, d.frame.height.round() as u32))
        .unwrap_or((1280, 800));

    if let Some(overlay) = app.get_webview_window("overlay") {
        if show_overlay {
            // Avoid exact screen size so X11 window managers do not promote the overlay into
            // the EWMH fullscreen layer above the always-on-top HUD.
            let overlay_h = display_size.1.saturating_sub(1).max(1);
            let _ = overlay.set_position(tauri::Position::Physical(tauri::PhysicalPosition::new(0, 0)));
            let _ = overlay.set_size(tauri::Size::Physical(tauri::PhysicalSize::new(
                display_size.0,
                overlay_h,
            )));
            let _ = overlay.show();
            let _ = overlay.set_focus();
        } else {
            let _ = overlay.hide();
        }
    }

    if let Some(drawing) = app.get_webview_window("drawing") {
        if show_drawing {
            let drawing_h = display_size.1.saturating_sub(1).max(1);
            let _ = drawing.set_position(tauri::Position::Physical(tauri::PhysicalPosition::new(0, 0)));
            let _ = drawing.set_size(tauri::Size::Physical(tauri::PhysicalSize::new(
                display_size.0,
                drawing_h,
            )));
            let _ = drawing.show();
            let _ = drawing.set_focus();
        } else {
            let _ = drawing.hide();
        }
    }

    if let Some(hud) = app.get_webview_window("hud") {
        if is_open {
            let hud_x = ((display_size.0 as i32) - 600).max(16) / 2;
            let _ = hud.set_position(tauri::Position::Physical(tauri::PhysicalPosition::new(hud_x, 12)));
            let _ = hud.set_always_on_top(true);
            let _ = hud.show();
        } else {
            let _ = hud.hide();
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
fn pick_element(
    state: State<'_, AppState>,
    x: f64,
    y: f64,
) -> Result<Option<PickedElement>, String> {
    state
        .backend
        .pick_element(Point { x, y })
        .map_err(|e| e.to_string())
}

#[tauri::command]
fn start_local_session(app: tauri::AppHandle, state: State<'_, AppState>) -> UiSnapshot {
    if state.store.active().is_none() {
        let _ = state.store.start(None, "You", None, None, true, true);
    }
    let snap = state.sync_from_store();
    sync_windows(&app, &snap);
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
            rt.tracked_session_id = None;
            rt.drafts.clear();
            let _ = rt.flow.handle(Event::Ended, Facts::default());
        }
        eff
    };

    let snap = state.snapshot();
    sync_windows(&app, &snap);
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
        poster_png: None,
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
async fn send_session(app: tauri::AppHandle, state: State<'_, AppState>) -> Result<String, String> {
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

    // Hide Tilde's own overlays before capturing so X11 root capture excludes Tilde chrome.
    for label in ["overlay", "drawing", "hud"] {
        if let Some(win) = app.get_webview_window(label) {
            let _ = win.hide();
        }
    }
    #[cfg(target_os = "linux")]
    tokio::time::sleep(std::time::Duration::from_millis(180)).await;

    let annotations: Vec<Annotation> = drafts
        .into_iter()
        .map(|d| {
            let image = d.poster_png.or_else(|| {
                state
                    .backend
                    .capture_region_png(d.frame)
                    .ok()
                    .filter(|b| !b.is_empty())
            });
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
        rt.tracked_session_id = None;
        rt.drafts.clear();
        rt.flow = SessionFlow::idle();
    }

    let snap = state.snapshot();
    sync_windows(&app, &snap);
    let _ = app.emit("tilde:state", &snap);
    Ok(markdown)
}

#[tauri::command]
fn start_recording(
    app: tauri::AppHandle,
    state: State<'_, AppState>,
    source: RecordingSource,
    include_mic: bool,
) -> Result<UiSnapshot, String> {
    let out = std::env::temp_dir().join(format!("tilde-clip-{}.mp4", Uuid::new_v4()));
    let id = state
        .backend
        .start_recording(&source, &out, include_mic)
        .map_err(|e| e.to_string())?;
    state.runtime.lock().unwrap().active_recording = Some(id);
    let snap = state.snapshot();
    let _ = app.emit("tilde:state", &snap);
    Ok(snap)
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
        comment: "Screen recording clip".into(),
        chip: format!("Recording {}", tilde_core::report::clip_length(clip.seconds)),
        frame: Rect::default(),
        target: Target::Recording {
            video: clip.video,
            seconds: clip.seconds,
            source: "Screen".into(),
        },
        unfinished: false,
        poster_png: clip.poster_png,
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
fn install_harness(
    state: State<'_, AppState>,
    harness: Harness,
) -> Result<Vec<HarnessRow>, String> {
    let cfg = state.install_config();
    install(&cfg, harness).map_err(|e| e.to_string())?;
    Ok(list_harnesses(state))
}

#[tauri::command]
fn uninstall_harness(
    state: State<'_, AppState>,
    harness: Harness,
) -> Result<Vec<HarnessRow>, String> {
    let cfg = state.install_config();
    uninstall(&cfg, harness).map_err(|e| e.to_string())?;
    Ok(list_harnesses(state))
}

fn generate_local_token() -> String {
    let mut bytes = [0u8; 24];
    rand::thread_rng().fill(&mut bytes);
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

fn state_dir(home: &PathBuf) -> PathBuf {
    if let Ok(path) = std::env::var("TILDE_STATE_DIR") {
        if !path.is_empty() {
            return PathBuf::from(path);
        }
    }
    home.join(".tilde")
}

fn write_server_descriptor(dir: &PathBuf, port: u16, token: &str) {
    if create_private_dir(dir).is_err() {
        return;
    }
    let payload = json!({
        "port": port,
        "url": format!("http://127.0.0.1:{port}/mcp"),
        "token": token,
    });
    if let Ok(bytes) = serde_json::to_vec_pretty(&payload) {
        let _ = write_private(&dir.join("server.json"), &bytes);
    }
}

pub fn run() {
    let rt = tokio::runtime::Runtime::new().expect("tokio runtime");
    let home = std::env::var("TILDE_HOME")
        .ok()
        .filter(|s| !s.is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(home_dir);
    let inbox = default_inbox_root();
    let token = std::env::var("TILDE_MCP_TOKEN")
        .ok()
        .filter(|s| !s.is_empty())
        .unwrap_or_else(generate_local_token);
    let requested_port: u16 = std::env::var("TILDE_MCP_PORT")
        .ok()
        .and_then(|s| s.parse().ok())
        .unwrap_or(0);

    let store = SessionStore::new();
    let mcp = McpServer::new(store.clone(), token.clone(), Some(inbox.clone()), None);
    let http = rt
        .block_on(LoopbackMcpHttp::bind(requested_port, mcp))
        .expect("bind loopback MCP server");
    let port = http.port();
    let descriptor_dir = state_dir(&home);
    let descriptor_token = token.clone();
    let notifier = store.change_notifier();
    let state = AppState {
        store,
        backend: create_backend(),
        runtime: Mutex::new(SessionRuntime {
            flow: SessionFlow::idle(),
            drafts: Vec::new(),
            active_recording: None,
            tracked_session_id: None,
        }),
        mcp_port: port,
        local_token: token,
        inbox,
        home,
    };

    let rt_handle = rt.handle().clone();

    tauri::Builder::default()
        .manage(state)
        .setup(move |app| {
            let _ = TrayIconBuilder::new().tooltip("Tilde").build(app);

            // Sync Tauri windows whenever an external MCP client starts or ends a session.
            let handle = app.handle().clone();
            rt_handle.spawn(async move {
                loop {
                    notifier.notified().await;
                    let app_state = handle.state::<AppState>();
                    let snap = app_state.sync_from_store();
                    sync_windows(&handle, &snap);
                    let _ = handle.emit("tilde:state", &snap);
                }
            });

            // Start serving MCP and publish server.json only after the session watcher is live.
            rt_handle.spawn(http.serve());
            write_server_descriptor(&descriptor_dir, port, &descriptor_token);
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
