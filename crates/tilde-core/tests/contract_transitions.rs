use serde_json::Value;
use std::collections::BTreeSet;
use std::fs;
use std::path::PathBuf;
use tilde_core::feedback::{Annotation, Element, Feedback, NativeElement, Rect, Target};
use tilde_core::flow::{
    Activity, AfterClip, Canvas, Clip, Effect, Event, Facts, Mode, Open, OtherMode, Panel,
    PauseReason, Question, SessionFlow,
};
use tilde_core::http::LoopbackMcpHttp;
use tilde_core::installer::{install, status, uninstall, Harness, InstallConfig, InstallStatus, TargetOs};
use tilde_core::mcp::{Caller, JsonRpcRequest, McpReply, McpServer};
use tilde_core::report::{is_report_id, report_text, save_to_inbox};
use tilde_core::session_store::{SessionState, SessionStore};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpStream;
use uuid::Uuid;

fn parse_flow_and_facts(v: &Value) -> (SessionFlow, Facts) {
    let obj = v.as_object().expect("state must be object");
    let mut facts = Facts::default();
    if let Some(n) = obj.get("notes").and_then(Value::as_i64) {
        facts.notes = n;
    }
    if let Some(b) = obj.get("commentHasText").and_then(Value::as_bool) {
        facts.comment_has_text = b;
    }
    if let Some(b) = obj.get("commentIsOnDrawing").and_then(Value::as_bool) {
        facts.comment_is_on_drawing = b;
    }
    if let Some(b) = obj.get("wireframesOn").and_then(Value::as_bool) {
        facts.wireframes_on = b;
    }
    if let Some(b) = obj.get("toolIsDown").and_then(Value::as_bool) {
        facts.tool_is_down = b;
    }

    let chooses_in_picker = obj.get("choosesInPicker").and_then(Value::as_bool).unwrap_or(false);
    let last_operation = obj.get("lastOperation").and_then(Value::as_i64).unwrap_or(0);
    let operation = obj.get("operation").and_then(Value::as_i64).unwrap_or(0);
    let mode_str = obj.get("mode").and_then(Value::as_str).unwrap_or("annotating");

    let mode = match mode_str {
        "idle" => Mode::Idle,
        "sent" => Mode::Sent { operation },
        "sending" => {
            let return_to = obj
                .get("returnTo")
                .map(|r| match parse_flow_and_facts(r).0.mode {
                    Mode::Open(o) => o,
                    _ => Open::default(),
                })
                .unwrap_or_default();
            Mode::Sending { operation, return_to }
        }
        "annotating" | "recording" | "picking" => Mode::Open(parse_open(obj, mode_str, operation)),
        other => panic!("unknown mode: {other}"),
    };

    (
        SessionFlow {
            mode,
            chooses_in_picker,
            last_operation,
        },
        facts,
    )
}

fn parse_open(obj: &serde_json::Map<String, Value>, mode_str: &str, operation: i64) -> Open {
    let mut pauses = BTreeSet::new();
    if let Some(arr) = obj.get("pauses").and_then(Value::as_array) {
        for p in arr {
            pauses.insert(serde_json::from_value::<PauseReason>(p.clone()).unwrap());
        }
    }
    let canvas = if obj.get("wireframe").and_then(Value::as_bool).unwrap_or(false) {
        Some(Canvas::Wireframe)
    } else if obj.get("drawing").and_then(Value::as_bool).unwrap_or(false) {
        Some(Canvas::Draw)
    } else {
        None
    };
    let panel = obj
        .get("panel")
        .filter(|v| !v.is_null())
        .map(|v| serde_json::from_value::<Panel>(v.clone()).unwrap());
    let question = obj
        .get("question")
        .filter(|v| !v.is_null())
        .map(|v| serde_json::from_value::<Question>(v.clone()).unwrap());

    let activity = match mode_str {
        "recording" => {
            let clip_str = obj.get("clip").and_then(Value::as_str).unwrap_or("ready");
            let clip = match clip_str {
                "ready" => Clip::Ready,
                "starting" => Clip::Starting { operation },
                "recording" => Clip::Recording,
                "paused" => Clip::Paused,
                "finishing" => {
                    let then_str = obj.get("then").and_then(Value::as_str).unwrap_or("stay");
                    let then = match then_str {
                        "stay" => AfterClip::Stay,
                        "send" => AfterClip::Send,
                        "annotating" => AfterClip::SwitchTo(OtherMode::Annotating),
                        "draw" => AfterClip::SwitchTo(OtherMode::Draw),
                        "wireframe" => AfterClip::SwitchTo(OtherMode::Wireframe),
                        other => panic!("unknown then: {other}"),
                    };
                    Clip::Finishing { operation, then }
                }
                other => panic!("unknown clip: {other}"),
            };
            Activity::Recording(clip)
        }
        "picking" => Activity::Picking {
            is_picker_open: obj.get("pickerOpen").and_then(Value::as_bool).unwrap_or(false),
        },
        _ => Activity::Annotating,
    };

    Open {
        activity,
        pauses,
        canvas,
        panel,
        question,
    }
}

fn encode_flow(flow: &SessionFlow) -> serde_json::Map<String, Value> {
    let mut m = serde_json::Map::new();
    m.insert("choosesInPicker".into(), Value::Bool(flow.chooses_in_picker));
    m.insert("lastOperation".into(), Value::Number(flow.last_operation.into()));
    match &flow.mode {
        Mode::Idle => {
            m.insert("mode".into(), Value::String("idle".into()));
        }
        Mode::Sent { operation } => {
            m.insert("mode".into(), Value::String("sent".into()));
            m.insert("operation".into(), Value::Number((*operation).into()));
        }
        Mode::Sending { operation, return_to } => {
            m.insert("mode".into(), Value::String("sending".into()));
            m.insert("operation".into(), Value::Number((*operation).into()));
            let inner = SessionFlow {
                mode: Mode::Open(return_to.clone()),
                chooses_in_picker: false,
                last_operation: 0,
            };
            m.insert("returnTo".into(), Value::Object(encode_flow(&inner)));
        }
        Mode::Open(open) => {
            let pauses: Vec<Value> = open
                .pauses
                .iter()
                .map(|p| serde_json::to_value(p).unwrap())
                .collect();
            m.insert("pauses".into(), Value::Array(pauses));
            m.insert("drawing".into(), Value::Bool(open.is_drawing()));
            m.insert("wireframe".into(), Value::Bool(open.canvas == Some(Canvas::Wireframe)));
            m.insert(
                "panel".into(),
                open.panel.map(|p| serde_json::to_value(p).unwrap()).unwrap_or(Value::Null),
            );
            m.insert(
                "question".into(),
                open.question.map(|q| serde_json::to_value(q).unwrap()).unwrap_or(Value::Null),
            );
            match &open.activity {
                Activity::Annotating => {
                    m.insert("mode".into(), Value::String("annotating".into()));
                }
                Activity::Picking { is_picker_open } => {
                    m.insert("mode".into(), Value::String("picking".into()));
                    m.insert("pickerOpen".into(), Value::Bool(*is_picker_open));
                }
                Activity::Recording(clip) => {
                    m.insert("mode".into(), Value::String("recording".into()));
                    match clip {
                        Clip::Ready => {
                            m.insert("clip".into(), Value::String("ready".into()));
                        }
                        Clip::Starting { operation } => {
                            m.insert("clip".into(), Value::String("starting".into()));
                            m.insert("operation".into(), Value::Number((*operation).into()));
                        }
                        Clip::Recording => {
                            m.insert("clip".into(), Value::String("recording".into()));
                        }
                        Clip::Paused => {
                            m.insert("clip".into(), Value::String("paused".into()));
                        }
                        Clip::Finishing { operation, then } => {
                            m.insert("clip".into(), Value::String("finishing".into()));
                            m.insert("operation".into(), Value::Number((*operation).into()));
                            let then_str = match then {
                                AfterClip::Stay => "stay",
                                AfterClip::Send => "send",
                                AfterClip::SwitchTo(OtherMode::Annotating) => "annotating",
                                AfterClip::SwitchTo(OtherMode::Draw) => "draw",
                                AfterClip::SwitchTo(OtherMode::Wireframe) => "wireframe",
                            };
                            m.insert("then".into(), Value::String(then_str.into()));
                        }
                    }
                }
            }
        }
    }
    m
}

/// Runs the exact Swift contract transition table (`Tests/Contract/transitions/*.json`) against Rust SessionFlow.
#[test]
fn matches_swift_session_flow_transition_contracts() {
    let dir = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../Tests/Contract/transitions");
    let mut checked = 0usize;

    for file in ["session.json", "notes.json"] {
        let path = dir.join(file);
        let raw = fs::read_to_string(&path).expect("read contract json");
        let rows: Vec<Value> = serde_json::from_str(&raw).expect("parse contract rows");
        for row in rows {
            if row.get("state").is_none() || row.get("event").is_none() {
                continue;
            }
            let name = row["name"].as_str().unwrap_or("<unnamed>");
            let (mut flow, facts) = parse_flow_and_facts(&row["state"]);
            let event_str = row["event"].as_str().unwrap();
            let event = Event::parse(event_str).unwrap();
            let actual_effects = flow.handle(event, facts);

            let expect = &row["expect"];
            if let Some(exp_effects) = expect.get("effects").and_then(Value::as_array) {
                let expected: Vec<Effect> = exp_effects
                    .iter()
                    .map(|e| serde_json::from_value(e.clone()).unwrap())
                    .collect();
                assert_eq!(actual_effects, expected, "effects mismatch on '{name}' ({file})");
            }
            if let Some(exp_state) = expect.get("state").and_then(Value::as_object) {
                let actual_map = encode_flow(&flow);
                for (k, exp_val) in exp_state {
                    if k == "notes" {
                        continue;
                    }
                    let got = actual_map.get(k).cloned().unwrap_or(Value::Null);
                    assert_eq!(&got, exp_val, "state.{k} mismatch on '{name}' ({file}): full={actual_map:?}");
                }
            }
            checked += 1;
        }
    }
    assert!(checked >= 150, "expected >= 150 session contract rows, got {checked}");
}

#[tokio::test]
async fn mcp_initialize_start_finish_and_http_roundtrip() {
    let tmp = tempfile::tempdir().unwrap();
    let store = SessionStore::new();
    let mcp = McpServer::new(store.clone(), "secret-token".into(), Some(tmp.path().to_path_buf()), None);
    let server = LoopbackMcpHttp::bind(0, mcp.clone()).await.unwrap();
    let port = server.port();
    tokio::spawn(server.serve());

    // Initialize over HTTP
    let init_body = r#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","clientInfo":{"name":"codex-mcp-client"}}}"#;
    let resp = send_http(port, "secret-token", init_body).await;
    assert!(resp.starts_with("HTTP/1.1 200 OK"), "{resp}");
    assert!(resp.contains("Mcp-Session-Id:"));
    assert!(resp.contains("start_annotation") || resp.contains("instructions"));

    // Reject missing token
    let unauth = send_http(port, "wrong-token", init_body).await;
    assert!(unauth.starts_with("HTTP/1.1 401"), "{unauth}");

    // Direct tool call + user finish
    let call_req: JsonRpcRequest = serde_json::from_str(
        r#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"start_annotation","arguments":{"wait_seconds":0}}}"#,
    )
    .unwrap();
    let McpReply::Message { body, .. } = mcp.receive(call_req, Caller::default()).await else {
        panic!("expected message reply");
    };
    let v: Value = serde_json::from_slice(&body).unwrap();
    assert!(v["result"]["content"][0]["text"].as_str().unwrap().contains("session_id:"));

    let active = store.active().unwrap();
    let feedback = Feedback::new(vec![Annotation {
        id: Uuid::new_v4(),
        comment: "Make button wider".into(),
        target: Target::Element(Element::Native(NativeElement {
            app: "Firefox".into(),
            bundle_id: None,
            window: Some("Docs".into()),
            role: "Button".into(),
            title: Some("Save".into()),
            value: None,
            label: None,
            identifier: None,
            url: None,
            path: vec!["Toolbar".into(), "Save".into()],
        })),
        frame: Rect { x: 10.0, y: 20.0, width: 120.0, height: 32.0 },
        image: Some(b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR\x00\x00\x00\x64\x00\x00\x00\x20".to_vec()),
        context_image: None,
    }]);
    let saved_folder = save_to_inbox(&feedback, &active.id, None, tmp.path()).unwrap();
    let folder_name = saved_folder.file_name().unwrap().to_str().unwrap();
    assert!(is_report_id(folder_name));
    assert!(report_text(&feedback, Some(&saved_folder), None).contains("Make button wider"));

    store.finish(
        &active.id,
        SessionState::Sent {
            feedback,
            folder: Some(saved_folder),
        },
    );
    let wait_state = store.wait(&active.id, None, 1.0).await.unwrap();
    assert!(matches!(wait_state, SessionState::Sent { .. }));
}

#[test]
fn installer_handles_windows_and_linux_paths() {
    for os in [TargetOs::Linux, TargetOs::Windows] {
        let tmp = tempfile::tempdir().unwrap();
        let cfg = InstallConfig {
            home: tmp.path().to_path_buf(),
            appdata: Some(tmp.path().join("AppData/Roaming")),
            mcp_url: "http://127.0.0.1:4193/mcp".into(),
            bearer_token: "tok123".into(),
            os,
        };
        for &harness in Harness::ALL {
            install(&cfg, harness).unwrap();
            assert_eq!(status(&cfg, harness), InstallStatus::Installed, "{os:?} {harness:?}");
            assert!(cfg.skill_file_path(harness).exists());
            uninstall(&cfg, harness).unwrap();
            assert_eq!(status(&cfg, harness), InstallStatus::NotInstalled, "{os:?} {harness:?}");
        }
    }
}

async fn send_http(port: u16, token: &str, body: &str) -> String {
    let mut s = TcpStream::connect(("127.0.0.1", port)).await.unwrap();
    let req = format!(
        "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nAuthorization: Bearer {token}\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{body}",
        body.len()
    );
    s.write_all(req.as_bytes()).await.unwrap();
    let mut resp = Vec::new();
    s.read_to_end(&mut resp).await.unwrap();
    String::from_utf8_lossy(&resp).to_string()
}
