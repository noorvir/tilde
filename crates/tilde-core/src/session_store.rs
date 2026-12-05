use crate::feedback::Feedback;
use rand::Rng;
use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tokio::sync::Notify;

#[derive(Debug, Clone)]
pub enum SessionState {
    Queued,
    Annotating,
    Sent { feedback: Feedback, folder: Option<PathBuf> },
    Cancelled,
}

impl SessionState {
    pub fn is_finished(&self) -> bool {
        matches!(self, Self::Sent { .. } | Self::Cancelled)
    }

    fn kept(&self) -> Self {
        match self {
            Self::Sent { feedback, folder: Some(folder) } => {
                let mut stripped = feedback.clone();
                for ann in &mut stripped.annotations {
                    ann.image = None;
                    ann.context_image = None;
                }
                Self::Sent {
                    feedback: stripped,
                    folder: Some(folder.clone()),
                }
            }
            other => other.clone(),
        }
    }
}

#[derive(Debug, Clone)]
pub struct Session {
    pub id: String,
    pub client: String,
    pub node: Option<String>,
    pub url: Option<String>,
    pub is_local: bool,
    pub captures_context: bool,
    pub state: SessionState,
    pub note_count: usize,
}

struct Inner {
    sessions: Vec<Session>,
    notifiers: HashMap<String, Arc<Notify>>,
    change_notify: Arc<Notify>,
}

/// Queue of annotation sessions requested by agents or started locally by the user.
#[derive(Clone)]
pub struct SessionStore {
    inner: Arc<Mutex<Inner>>,
}

impl Default for SessionStore {
    fn default() -> Self {
        Self::new()
    }
}

impl SessionStore {
    const FINISHED_LIMIT: usize = 50;

    pub fn new() -> Self {
        Self {
            inner: Arc::new(Mutex::new(Inner {
                sessions: Vec::new(),
                notifiers: HashMap::new(),
                change_notify: Arc::new(Notify::new()),
            })),
        }
    }

    pub fn change_notifier(&self) -> Arc<Notify> {
        self.inner.lock().unwrap().change_notify.clone()
    }

    pub fn active(&self) -> Option<Session> {
        let guard = self.inner.lock().unwrap();
        guard
            .sessions
            .iter()
            .find(|s| matches!(s.state, SessionState::Annotating))
            .cloned()
    }

    pub fn session(&self, id: &str) -> Option<Session> {
        self.inner
            .lock()
            .unwrap()
            .sessions
            .iter()
            .find(|s| s.id == id)
            .cloned()
    }

    pub fn start(
        &self,
        id: Option<String>,
        client: impl Into<String>,
        node: Option<String>,
        url: Option<String>,
        is_local: bool,
        captures_context: bool,
    ) -> Session {
        let mut guard = self.inner.lock().unwrap();
        let has_active = guard
            .sessions
            .iter()
            .any(|s| matches!(s.state, SessionState::Annotating));
        let state = if has_active {
            SessionState::Queued
        } else {
            SessionState::Annotating
        };
        let session = Session {
            id: id.unwrap_or_else(Self::new_id),
            client: client.into(),
            node,
            url,
            is_local,
            captures_context,
            state,
            note_count: 0,
        };
        guard.sessions.push(session.clone());
        guard.change_notify.notify_waiters();
        session
    }

    pub fn update_note_count(&self, count: usize, id: &str) {
        let mut guard = self.inner.lock().unwrap();
        if let Some(s) = guard.sessions.iter_mut().find(|s| s.id == id) {
            s.note_count = count;
        }
    }

    pub fn finish(&self, id: &str, state: SessionState) {
        let mut guard = self.inner.lock().unwrap();
        let kept = state.kept();
        if let Some(s) = guard.sessions.iter_mut().find(|s| s.id == id) {
            s.state = kept;
        }
        // Promote next queued session to annotating.
        if !guard
            .sessions
            .iter()
            .any(|s| matches!(s.state, SessionState::Annotating))
        {
            if let Some(next) = guard
                .sessions
                .iter_mut()
                .find(|s| matches!(s.state, SessionState::Queued))
            {
                next.state = SessionState::Annotating;
            }
        }
        // Cap finished sessions retained in memory.
        let finished_count = guard
            .sessions
            .iter()
            .filter(|s| s.state.is_finished())
            .count();
        if finished_count > Self::FINISHED_LIMIT {
            let mut drop_count = finished_count - Self::FINISHED_LIMIT;
            guard.sessions.retain(|s| {
                if drop_count > 0 && s.state.is_finished() {
                    drop_count -= 1;
                    false
                } else {
                    true
                }
            });
        }
        if let Some(notify) = guard.notifiers.remove(id) {
            notify.notify_waiters();
        }
        guard.change_notify.notify_waiters();
    }

    pub async fn wait(&self, id: &str, node: Option<&str>, seconds: f64) -> Option<SessionState> {
        if !Self::is_session_id(id) {
            return None;
        }
        let notify = {
            let mut guard = self.inner.lock().unwrap();
            let s = guard.sessions.iter().find(|s| s.id == id)?;
            if s.node.as_deref() != node {
                return None;
            }
            if s.state.is_finished() || seconds <= 0.0 {
                return Some(s.state.clone());
            }
            guard
                .notifiers
                .entry(id.to_string())
                .or_insert_with(|| Arc::new(Notify::new()))
                .clone()
        };

        let _ = tokio::time::timeout(Duration::from_secs_f64(seconds), notify.notified()).await;
        self.session(id).map(|s| s.state)
    }

    pub fn new_id() -> String {
        let mut bytes = [0u8; 4];
        rand::thread_rng().fill(&mut bytes);
        bytes.iter().map(|b| format!("{b:02x}")).collect()
    }

    pub fn is_session_id(id: &str) -> bool {
        id.len() == 8 && id.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
    }
}
