use crate::feedback::Feedback;
use crate::report::{
    close_up_label, context_image_name, context_label, default_inbox_root, image_name,
    inbox_image_names, is_report_id, recent_inbox_folders, report_node, report_text,
};
use crate::session_store::{SessionState, SessionStore};
use crate::skill::TILDE_SKILL_BODY;
use base64::Engine;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::HashMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use tokio::sync::mpsc;
use uuid::Uuid;

const SUPPORTED_VERSIONS: &[&str] = &["2024-11-05", "2025-03-26", "2025-06-18", "2025-11-25"];
const DEFAULT_WAIT_SECONDS: f64 = 45.0;
const MAX_WAIT_SECONDS: f64 = 600.0;

#[derive(Debug, Clone, Default)]
pub struct Caller {
    pub session: Option<String>,
    pub node: Option<String>,
    pub user_agent: Option<String>,
}

#[derive(Debug, Clone, Deserialize)]
pub struct JsonRpcRequest {
    pub id: Option<Value>,
    pub method: Option<String>,
    pub params: Option<Value>,
}

pub enum McpReply {
    None,
    Message { body: Vec<u8>, session: Option<String> },
    Stream(mpsc::Receiver<Vec<u8>>),
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct SavedClient {
    id: String,
    name: String,
    node: Option<String>,
}

/// Transport-free MCP JSON-RPC 2.0 server shared across macOS, Windows, and Linux.
#[derive(Clone)]
pub struct McpServer {
    store: SessionStore,
    inbox: PathBuf,
    local_token: String,
    clients: Arc<Mutex<HashMap<String, SavedClient>>>,
    clients_file: Option<PathBuf>,
}

impl McpServer {
    pub fn new(store: SessionStore, local_token: String, inbox: Option<PathBuf>, clients_file: Option<PathBuf>) -> Self {
        let mut map = HashMap::new();
        if let Some(path) = &clients_file {
            if let Ok(data) = fs::read_to_string(path) {
                if let Ok(saved) = serde_json::from_str::<Vec<SavedClient>>(&data) {
                    for c in saved {
                        map.insert(c.id.clone(), c);
                    }
                }
            }
        }
        Self {
            store,
            inbox: inbox.unwrap_or_else(default_inbox_root),
            local_token,
            clients: Arc::new(Mutex::new(map)),
            clients_file,
        }
    }

    pub fn local_token(&self) -> &str {
        &self.local_token
    }

    pub fn parse_error() -> Vec<u8> {
        Self::error(Value::Null, -32700, "Parse error")
    }

    pub fn error(id: Value, code: i64, message: &str) -> Vec<u8> {
        serde_json::to_vec(&json!({
            "jsonrpc": "2.0",
            "id": id,
            "error": { "code": code, "message": message }
        }))
        .unwrap_or_default()
    }

    pub fn end_session(&self, session_id: &str, node: Option<&str>) {
        let mut guard = self.clients.lock().unwrap();
        if guard.get(session_id).and_then(|c| c.node.as_deref()) == node {
            guard.remove(session_id);
            self.persist_clients(&guard);
        }
    }

    pub async fn receive(&self, req: JsonRpcRequest, caller: Caller) -> McpReply {
        let (Some(id), Some(method)) = (req.id, req.method) else {
            return McpReply::None;
        };
        let params = req.params.unwrap_or_else(|| json!({}));

        match method.as_str() {
            "initialize" => self.handle_initialize(id, &params, caller.node),
            "ping" => McpReply::Message {
                body: Self::result(id, json!({})),
                session: None,
            },
            "tools/list" => McpReply::Message {
                body: Self::result(id, json!({ "tools": Self::tools_schema() })),
                session: None,
            },
            "tools/call" => self.handle_tool_call(id, &params, &caller).await,
            "resources/list" => McpReply::Message {
                body: Self::result(id, json!({ "resources": self.resources(caller.node.as_deref()) })),
                session: None,
            },
            "resources/read" => {
                let uri = params.get("uri").and_then(Value::as_str).unwrap_or("");
                match self.read_resource(uri, caller.node.as_deref()) {
                    Some(contents) => McpReply::Message {
                        body: Self::result(id, json!({ "contents": contents })),
                        session: None,
                    },
                    None => McpReply::Message {
                        body: Self::error(id, -32002, &format!("Resource not found: {uri}")),
                        session: None,
                    },
                }
            }
            other => McpReply::Message {
                body: Self::error(id, -32601, &format!("Method not found: {other}")),
                session: None,
            },
        }
    }

    fn handle_initialize(&self, id: Value, params: &Value, node: Option<String>) -> McpReply {
        let requested = params.get("protocolVersion").and_then(Value::as_str).unwrap_or("");
        let version = if SUPPORTED_VERSIONS.contains(&requested) {
            requested
        } else {
            SUPPORTED_VERSIONS[SUPPORTED_VERSIONS.len() - 1]
        };
        let info = params.get("clientInfo");
        let name = info
            .and_then(|i| i.get("title").or_else(|| i.get("name")))
            .and_then(Value::as_str)
            .unwrap_or("Agent");
        let display = Self::display_name(name);
        let session_id = Uuid::new_v4().to_string();
        {
            let mut guard = self.clients.lock().unwrap();
            guard.insert(
                session_id.clone(),
                SavedClient {
                    id: session_id.clone(),
                    name: display,
                    node,
                },
            );
            self.persist_clients(&guard);
        }
        let body = Self::result(
            id,
            json!({
                "protocolVersion": version,
                "capabilities": { "tools": {}, "resources": {} },
                "serverInfo": { "name": "tilde", "version": "0.3.10" },
                "instructions": TILDE_SKILL_BODY,
            }),
        );
        McpReply::Message {
            body,
            session: Some(session_id),
        }
    }

    async fn handle_tool_call(&self, id: Value, params: &Value, caller: &Caller) -> McpReply {
        let call = match ToolCall::parse(params) {
            Ok(c) => c,
            Err(msg) => {
                return McpReply::Message {
                    body: Self::result(id, Self::tool_error(&msg)),
                    session: None,
                };
            }
        };
        let client = self.resolve_client(caller);
        let progress_token = params
            .get("_meta")
            .and_then(|m| m.get("progressToken"))
            .cloned();

        if let (Some(token), true) = (progress_token, call.waits_for_user()) {
            let (tx, rx) = mpsc::channel(16);
            let server = self.clone();
            tokio::spawn(async move {
                let waited_id = call.waited_session().map(String::from);
                let client_node = client.node.clone();
                let store = server.store.clone();
                let tx_tick = tx.clone();
                let ticker = tokio::spawn(async move {
                    let mut progress: u64 = 0;
                    loop {
                        let session = waited_id
                            .as_deref()
                            .and_then(|sid| store.session(sid))
                            .filter(|s| s.node == client_node)
                            .or_else(|| store.active());
                        let notes = session.map(|s| s.note_count).unwrap_or(0);
                        let msg = match notes {
                            0 => "Tilde is open on the user's screen, waiting for annotations".into(),
                            1 => "Tilde is open on the user's screen: 1 note so far".into(),
                            n => format!("Tilde is open on the user's screen: {n} notes so far"),
                        };
                        let note = serde_json::to_vec(&json!({
                            "jsonrpc": "2.0",
                            "method": "notifications/progress",
                            "params": { "progressToken": token, "progress": progress, "message": msg }
                        }))
                        .unwrap_or_default();
                        if tx_tick.send(note).await.is_err() {
                            break;
                        }
                        progress += 1;
                        tokio::time::sleep(std::time::Duration::from_secs(2)).await;
                    }
                });

                let content = server.run_tool(call, &client).await;
                ticker.abort();
                let _ = tx.send(Self::result(id, content)).await;
            });
            return McpReply::Stream(rx);
        }

        let content = self.run_tool(call, &client).await;
        McpReply::Message {
            body: Self::result(id, content),
            session: None,
        }
    }

    async fn run_tool(&self, call: ToolCall, client: &SavedClient) -> Value {
        match call {
            ToolCall::Start {
                url,
                captures_context,
                wait_seconds,
            } => {
                let session = self.store.start(
                    None,
                    client.name.clone(),
                    client.node.clone(),
                    url,
                    false,
                    captures_context,
                );
                let state = self
                    .store
                    .wait(&session.id, client.node.as_deref(), wait_seconds)
                    .await;
                self.tool_result(&session.id, state)
            }
            ToolCall::Wait {
                session,
                wait_seconds,
            } => {
                let state = self
                    .store
                    .wait(&session, client.node.as_deref(), wait_seconds)
                    .await;
                self.tool_result(&session, state)
            }
            ToolCall::Report { id } => match self.saved_report(&id, client.node.as_deref()) {
                Some((report, images)) => {
                    let mut content = vec![json!({ "type": "text", "text": report })];
                    for (name, bytes) in images {
                        content.push(json!({ "type": "text", "text": name }));
                        content.push(Self::image_block(&bytes));
                    }
                    json!({ "content": content })
                }
                None => Self::tool_error(&format!("No Tilde report with id {id}")),
            },
        }
    }

    fn tool_result(&self, session_id: &str, state: Option<SessionState>) -> Value {
        let Some(state) = state else {
            return Self::tool_error(&format!("Unknown session_id: {session_id}"));
        };
        match state {
            SessionState::Queued => Self::text_result(&format!(
                "Queued behind another annotation session. session_id: {session_id}. Call wait_for_annotation with this session_id to keep waiting."
            )),
            SessionState::Annotating => Self::text_result(&format!(
                "The user is still annotating. session_id: {session_id}. Call wait_for_annotation with this session_id to keep waiting."
            )),
            SessionState::Cancelled => Self::text_result(&format!(
                "The user cancelled the annotation session {session_id} without sending feedback."
            )),
            SessionState::Sent { feedback, folder } => {
                let hydrated = Self::with_saved_images(feedback, folder.as_deref());
                let mut content = vec![json!({
                    "type": "text",
                    "text": report_text(&hydrated, folder.as_deref(), None)
                })];
                for (i, ann) in hydrated.annotations.iter().enumerate() {
                    let n = i + 1;
                    if let Some(img) = &ann.image {
                        content.push(json!({ "type": "text", "text": close_up_label(n) }));
                        content.push(Self::image_block(img));
                    }
                    if let Some(ctx) = &ann.context_image {
                        content.push(json!({ "type": "text", "text": context_label(n) }));
                        content.push(Self::image_block(ctx));
                    }
                }
                json!({ "content": content })
            }
        }
    }

    fn with_saved_images(mut feedback: Feedback, folder: Option<&Path>) -> Feedback {
        let Some(dir) = folder else {
            return feedback;
        };
        for (idx, ann) in feedback.annotations.iter_mut().enumerate() {
            let n = idx + 1;
            if ann.image.is_none() {
                ann.image = fs::read(dir.join(image_name(n))).ok();
            }
            if ann.context_image.is_none() {
                ann.context_image = fs::read(dir.join(context_image_name(n))).ok();
            }
        }
        feedback
    }

    fn resources(&self, node: Option<&str>) -> Vec<Value> {
        let folders = self.report_folders(node, 10);
        if folders.is_empty() {
            return vec![];
        }
        let mut out = vec![json!({
            "uri": "tilde://feedback/latest",
            "name": "latest",
            "title": "Latest Tilde feedback",
            "description": "The annotations and screenshots the user sent most recently.",
            "mimeType": "text/markdown"
        })];
        for folder in folders {
            let name = folder
                .file_name()
                .and_then(|s| s.to_str())
                .unwrap_or("")
                .to_string();
            let title = format!("Tilde feedback {name}");
            out.push(json!({
                "uri": format!("tilde://feedback/{name}"),
                "name": name,
                "title": title,
                "description": title,
                "mimeType": "text/markdown"
            }));
        }
        out
    }

    fn read_resource(&self, uri: &str, node: Option<&str>) -> Option<Vec<Value>> {
        let id = uri.strip_prefix("tilde://feedback/")?;
        let (report, images) = self.saved_report(id, node)?;
        let mut contents = vec![json!({
            "uri": uri,
            "mimeType": "text/markdown",
            "text": report
        })];
        for (name, data) in images {
            let b64 = base64::engine::general_purpose::STANDARD.encode(data);
            contents.push(json!({
                "uri": format!("{uri}/{name}"),
                "mimeType": "image/png",
                "blob": b64
            }));
        }
        Some(contents)
    }

    fn saved_report(&self, id: &str, node: Option<&str>) -> Option<(String, Vec<(String, Vec<u8>)>)> {
        let folder = if id == "latest" {
            self.report_folders(node, 1).into_iter().next()?
        } else if is_report_id(id) {
            self.inbox.join(id)
        } else {
            return None;
        };
        let report = fs::read_to_string(folder.join("feedback.md")).ok()?;
        let images = inbox_image_names(&folder)
            .into_iter()
            .map(|name| {
                let data = fs::read(folder.join(&name)).unwrap_or_default();
                (name, data)
            })
            .collect();
        Some((report, images))
    }

    fn report_folders(&self, node: Option<&str>, limit: usize) -> Vec<PathBuf> {
        match node {
            None => recent_inbox_folders(&self.inbox, limit),
            Some(target) => recent_inbox_folders(&self.inbox, usize::MAX)
                .into_iter()
                .filter(|f| report_node(f).as_deref() == Some(target))
                .take(limit)
                .collect(),
        }
    }

    fn resolve_client(&self, caller: &Caller) -> SavedClient {
        if let Some(sid) = &caller.session {
            let guard = self.clients.lock().unwrap();
            if let Some(c) = guard.get(sid) {
                if c.node == caller.node {
                    return c.clone();
                }
            }
        }
        let name = caller
            .user_agent
            .as_deref()
            .and_then(Self::known_name)
            .unwrap_or("Agent")
            .to_string();
        SavedClient {
            id: String::new(),
            name,
            node: caller.node.clone(),
        }
    }

    pub fn display_name(name: &str) -> String {
        Self::known_name(name).unwrap_or(name).to_string()
    }

    pub fn known_name(name: &str) -> Option<&'static str> {
        let lower = name.to_lowercase();
        const KNOWN: &[(&str, &str)] = &[
            ("claude-code", "Claude Code"),
            ("claude code", "Claude Code"),
            ("claude", "Claude"),
            ("codex", "Codex"),
            ("rmcp", "Codex"),
            ("cursor", "Cursor"),
            ("windsurf", "Windsurf"),
            ("devin", "Windsurf"),
            ("gemini", "Gemini CLI"),
            ("visual studio code", "VS Code"),
            ("vscode", "VS Code"),
            ("copilot", "VS Code"),
        ];
        KNOWN
            .iter()
            .find(|(m, _)| lower.contains(m))
            .map(|(_, display)| *display)
    }

    fn persist_clients(&self, clients: &HashMap<String, SavedClient>) {
        if let Some(path) = &self.clients_file {
            if let Some(parent) = path.parent() {
                let _ = fs::create_dir_all(parent);
            }
            let list: Vec<&SavedClient> = clients.values().collect();
            if let Ok(bytes) = serde_json::to_vec(&list) {
                let _ = fs::write(path, bytes);
            }
        }
    }

    fn text_result(msg: &str) -> Value {
        json!({ "content": [{ "type": "text", "text": msg }] })
    }

    fn tool_error(msg: &str) -> Value {
        json!({ "content": [{ "type": "text", "text": msg }], "isError": true })
    }

    fn image_block(data: &[u8]) -> Value {
        let b64 = base64::engine::general_purpose::STANDARD.encode(data);
        json!({ "type": "image", "data": b64, "mimeType": "image/png" })
    }

    fn result(id: Value, result: Value) -> Vec<u8> {
        serde_json::to_vec(&json!({ "jsonrpc": "2.0", "id": id, "result": result })).unwrap_or_default()
    }

    fn tools_schema() -> Value {
        let wait_seconds = json!({
            "type": "number",
            "description": "How long to wait for the user before returning (0-600, default 45)."
        });
        json!([
            {
                "name": "start_annotation",
                "annotations": { "title": "Ask the user for visual feedback", "readOnlyHint": false, "destructiveHint": false, "openWorldHint": false },
                "description": "Opens Tilde for the user. Only when the user asks for it. Call first, no preamble. Returns the feedback (a report, and per annotation a close-up and a context screenshot), or a session_id that is still in progress.",
                "inputSchema": {
                    "type": "object",
                    "properties": {
                        "url": { "type": "string", "description": "Web page to open in Tilde's browser, such as http://localhost:3000." },
                        "context": { "type": "string", "enum": ["window", "none"], "description": "\"window\" (default) adds a screenshot of the window around each annotation. \"none\" sends only close-ups." },
                        "wait_seconds": wait_seconds
                    }
                }
            },
            {
                "name": "get_report",
                "annotations": { "title": "Read a Tilde report", "readOnlyHint": true, "openWorldHint": false },
                "description": "Reads a sent Tilde feedback report and its screenshots by id.",
                "inputSchema": {
                    "type": "object",
                    "properties": {
                        "id": { "type": "string", "description": "The report folder name in ~/.tilde/inbox/." }
                    },
                    "required": ["id"]
                }
            },
            {
                "name": "wait_for_annotation",
                "annotations": { "title": "Wait for visual feedback", "readOnlyHint": true, "openWorldHint": false },
                "description": "Waits for the user's feedback. Returns the feedback, a cancellation, or that the user is still annotating.",
                "inputSchema": {
                    "type": "object",
                    "properties": {
                        "session_id": { "type": "string", "description": "Session id returned by start_annotation." },
                        "wait_seconds": wait_seconds
                    },
                    "required": ["session_id"]
                }
            }
        ])
    }
}

enum ToolCall {
    Start {
        url: Option<String>,
        captures_context: bool,
        wait_seconds: f64,
    },
    Wait {
        session: String,
        wait_seconds: f64,
    },
    Report {
        id: String,
    },
}

impl ToolCall {
    fn parse(params: &Value) -> Result<Self, String> {
        let name = params.get("name").and_then(Value::as_str).unwrap_or("");
        let args = params.get("arguments").unwrap_or(&Value::Null);
        let wait_seconds = args
            .get("wait_seconds")
            .and_then(Value::as_f64)
            .unwrap_or(DEFAULT_WAIT_SECONDS)
            .clamp(0.0, MAX_WAIT_SECONDS);

        match name {
            "start_annotation" => {
                let url = if let Some(text) = args.get("url").and_then(Value::as_str) {
                    let lower = text.to_lowercase();
                    if !(lower.starts_with("http://") || lower.starts_with("https://")) {
                        return Err(format!("Invalid url: {text}. Use an http or https address."));
                    }
                    Some(text.to_string())
                } else {
                    None
                };
                let context = args.get("context").and_then(Value::as_str).unwrap_or("window");
                if context != "window" && context != "none" {
                    return Err(format!("Invalid context: {context}. Use \"window\" or \"none\"."));
                }
                Ok(Self::Start {
                    url,
                    captures_context: context == "window",
                    wait_seconds,
                })
            }
            "wait_for_annotation" => {
                let session = args
                    .get("session_id")
                    .and_then(Value::as_str)
                    .ok_or_else(|| "session_id is required".to_string())?
                    .to_string();
                Ok(Self::Wait {
                    session,
                    wait_seconds,
                })
            }
            "get_report" => Ok(Self::Report {
                id: args
                    .get("id")
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .to_string(),
            }),
            other => Err(format!("Unknown tool: {other}")),
        }
    }

    fn waits_for_user(&self) -> bool {
        match self {
            Self::Start { wait_seconds, .. } | Self::Wait { wait_seconds, .. } => *wait_seconds > 0.0,
            Self::Report { .. } => false,
        }
    }

    fn waited_session(&self) -> Option<&str> {
        match self {
            Self::Wait { session, .. } => Some(session.as_str()),
            _ => None,
        }
    }
}
