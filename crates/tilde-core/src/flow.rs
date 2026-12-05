use serde::{Deserialize, Serialize};
use std::collections::BTreeSet;

/// Pure session state machine, matching Swift `TildeCore.SessionFlow` row-for-row against
/// `Tests/Contract/transitions/*.json`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SessionFlow {
    pub mode: Mode,
    pub chooses_in_picker: bool,
    pub last_operation: i64,
}

impl Default for SessionFlow {
    fn default() -> Self {
        Self {
            mode: Mode::Open(Open::default()),
            chooses_in_picker: false,
            last_operation: 0,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Facts {
    pub notes: i64,
    pub unfinished: i64,
    pub comment_has_text: bool,
    pub comment_is_on_drawing: bool,
    pub wireframes_on: bool,
    pub tool_is_down: bool,
}

impl Default for Facts {
    fn default() -> Self {
        Self {
            notes: 0,
            unfinished: 0,
            comment_has_text: false,
            comment_is_on_drawing: false,
            wireframes_on: true,
            tool_is_down: false,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Mode {
    Idle,
    Open(Open),
    Sending { operation: i64, return_to: Open },
    Sent { operation: i64 },
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Open {
    pub activity: Activity,
    pub pauses: BTreeSet<PauseReason>,
    pub canvas: Option<Canvas>,
    pub panel: Option<Panel>,
    pub question: Option<Question>,
}

impl Default for Open {
    fn default() -> Self {
        Self {
            activity: Activity::Annotating,
            pauses: BTreeSet::new(),
            canvas: None,
            panel: None,
            question: None,
        }
    }
}

impl Open {
    pub fn is_drawing(&self) -> bool {
        self.canvas.is_some()
    }

    pub fn holds_clip(&self) -> bool {
        matches!(
            self.activity,
            Activity::Recording(Clip::Recording | Clip::Paused | Clip::Finishing { .. })
        )
    }

    pub fn clip_in_progress(&self) -> bool {
        matches!(
            self.activity,
            Activity::Recording(Clip::Recording | Clip::Paused)
        )
    }

    pub fn can_pick(&self) -> bool {
        matches!(
            self.activity,
            Activity::Annotating | Activity::Recording(Clip::Ready) | Activity::Picking { .. }
        )
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Activity {
    Annotating,
    Recording(Clip),
    Picking { is_picker_open: bool },
}

impl Activity {
    pub fn is_picking(&self) -> bool {
        matches!(self, Activity::Picking { .. })
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Canvas {
    Draw,
    Wireframe,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Clip {
    Ready,
    Starting { operation: i64 },
    Recording,
    Paused,
    Finishing { operation: i64, then: AfterClip },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AfterClip {
    Stay,
    Send,
    SwitchTo(OtherMode),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum OtherMode {
    Annotating,
    Draw,
    Wireframe,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum PauseReason {
    Hold,
    OtherApp,
    User,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Panel {
    Comment,
    Preview,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Question {
    ClearAll,
    CancelSession,
    DiscardComment,
    DiscardRecording,
    Restore,
    DeleteNote,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Event {
    Begin,
    Ended,
    Escape,
    TogglePause,
    ToggleAnnotating,
    Resume,
    StartShortcut,
    RequestClearAll,
    RequestCancel,
    RequestDeleteNote,
    Restore,
    OpenBrowser,
    DeleteNote,
    EditNote,
    Confirm,
    DismissConfirmation,
    HoldBegan,
    HoldEnded,
    OtherAppInFront,
    ScopeAppInFront,
    OpenComment,
    ClickAway,
    SubmitComment,
    OpenPreview,
    ClosePreview,
    ToggleList,
    StartDrawing,
    FinishDrawing,
    UndoDrawing,
    RedoDrawing,
    ShapeFinished,
    StartWireframe,
    WireframeTaken,
    ToggleRecordingMode,
    Record,
    Stop,
    ClipStarted(i64),
    ClipStartFailed(i64),
    ClipFinished(i64),
    ClipFailed(i64),
    CaptureStopped,
    WindowClosed,
    PickSource,
    OpenPicker,
    Choose,
    Send,
    SendFinished(i64),
    SendFailed(i64),
    SentShown(i64),
    PushFailed,
}

impl Event {
    pub fn parse(text: &str) -> Result<Self, String> {
        let (name, arg) = match text.split_once(':') {
            Some((n, v)) => (n, v.parse::<i64>().unwrap_or(0)),
            None => (text, 0),
        };
        Ok(match name {
            "begin" => Self::Begin,
            "ended" => Self::Ended,
            "escape" => Self::Escape,
            "togglePause" => Self::TogglePause,
            "toggleAnnotating" => Self::ToggleAnnotating,
            "resume" => Self::Resume,
            "startShortcut" => Self::StartShortcut,
            "requestClearAll" => Self::RequestClearAll,
            "requestCancel" => Self::RequestCancel,
            "requestDeleteNote" => Self::RequestDeleteNote,
            "restore" => Self::Restore,
            "openBrowser" => Self::OpenBrowser,
            "deleteNote" => Self::DeleteNote,
            "editNote" => Self::EditNote,
            "confirm" => Self::Confirm,
            "dismissConfirmation" => Self::DismissConfirmation,
            "holdBegan" => Self::HoldBegan,
            "holdEnded" => Self::HoldEnded,
            "otherAppInFront" => Self::OtherAppInFront,
            "scopeAppInFront" => Self::ScopeAppInFront,
            "openComment" => Self::OpenComment,
            "clickAway" => Self::ClickAway,
            "submitComment" => Self::SubmitComment,
            "openPreview" => Self::OpenPreview,
            "closePreview" => Self::ClosePreview,
            "toggleList" => Self::ToggleList,
            "startDrawing" => Self::StartDrawing,
            "finishDrawing" => Self::FinishDrawing,
            "undoDrawing" => Self::UndoDrawing,
            "redoDrawing" => Self::RedoDrawing,
            "shapeFinished" => Self::ShapeFinished,
            "startWireframe" => Self::StartWireframe,
            "wireframeTaken" => Self::WireframeTaken,
            "toggleRecordingMode" => Self::ToggleRecordingMode,
            "record" => Self::Record,
            "stop" => Self::Stop,
            "clipStarted" => Self::ClipStarted(arg),
            "clipStartFailed" => Self::ClipStartFailed(arg),
            "clipFinished" => Self::ClipFinished(arg),
            "clipFailed" => Self::ClipFailed(arg),
            "captureStopped" => Self::CaptureStopped,
            "windowClosed" => Self::WindowClosed,
            "pickSource" => Self::PickSource,
            "openPicker" => Self::OpenPicker,
            "choose" => Self::Choose,
            "send" => Self::Send,
            "sendFinished" => Self::SendFinished(arg),
            "sendFailed" => Self::SendFailed(arg),
            "sentShown" => Self::SentShown(arg),
            "pushFailed" => Self::PushFailed,
            _ => return Err(format!("unknown event: {text}")),
        })
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Effect {
    ApplyPause,
    CloseComposer,
    SaveComment,
    ShowComment,
    ShowPreview,
    ClosePreview,
    ToggleList,
    ShowCanvas,
    KeepDrawing,
    UndoShape,
    RedoShape,
    OpenShapeComment,
    ShowWireframe,
    EndWireframe,
    TakeWireframe,
    PutToolDown,
    KeepKeyboard,
    GiveKeyboardBack,
    TakeKeyboard,
    ShowEscapeNotice,
    ShowOtherAppNotice,
    ClearNotice,
    EndSession,
    CancelSession,
    ClearDrafts,
    RestoreDrafts,
    StartLocalSession,
    ShowHUD,
    DeleteAskedNote,
    AskRestore,
    DeleteNote,
    EditNote,
    PlainClicksOn,
    PlainClicksOff,
    EnterRecording,
    ExitRecording,
    StartClip,
    PauseClip,
    ResumeClip,
    FinishClip,
    AdoptClip,
    KeepClip,
    DropClip,
    ShowStartFailure,
    ShowSaveFailure,
    ShowSourceGone,
    StartPicking,
    StopPicking,
    OpenPicker,
    ClosePicker,
    ApplySource,
    OpenBrowser,
    StartSend,
    FinishSend,
    ShowSendFailure,
    ShowPushFailure,
    HideHUD,
}

impl SessionFlow {
    pub fn idle() -> Self {
        Self {
            mode: Mode::Idle,
            chooses_in_picker: false,
            last_operation: 0,
        }
    }

    pub fn session(&self) -> Option<&Open> {
        match &self.mode {
            Mode::Open(o) | Mode::Sending { return_to: o, .. } => Some(o),
            Mode::Idle | Mode::Sent { .. } => None,
        }
    }

    pub fn overlay_takes_input(&self) -> bool {
        match &self.mode {
            Mode::Open(open) => match open.activity {
                Activity::Annotating => open.pauses.is_empty(),
                Activity::Picking { .. } => true,
                Activity::Recording(_) => false,
            },
            _ => false,
        }
    }

    pub fn can_send(&self, facts: &Facts) -> bool {
        let Mode::Open(open) = &self.mode else {
            return false;
        };
        if open.activity.is_picking() || open.question.is_some() {
            return false;
        }
        match open.activity {
            Activity::Recording(Clip::Starting { .. } | Clip::Finishing { .. }) => false,
            _ => facts.notes > facts.unfinished || open.holds_clip() || open.panel == Some(Panel::Comment),
        }
    }

    pub fn accepts(&self, event: Event, facts: Facts) -> bool {
        let mut next = self.clone();
        let effects = next.handle(event, facts);
        !effects.is_empty() || next != *self
    }

    fn next_operation(&mut self) -> i64 {
        self.last_operation += 1;
        self.last_operation
    }

    pub fn handle(&mut self, event: Event, mut facts: Facts) -> Vec<Effect> {
        match std::mem::replace(&mut self.mode, Mode::Idle) {
            Mode::Idle => self.handle_without_session(event, Mode::Idle),
            Mode::Sent { operation } => {
                if event == Event::SentShown(operation) {
                    self.mode = Mode::Idle;
                    return vec![Effect::HideHUD];
                }
                self.handle_without_session(event, Mode::Sent { operation })
            }
            Mode::Sending { operation, mut return_to } => {
                let mut next_mode = Mode::Sending {
                    operation,
                    return_to: return_to.clone(),
                };
                let effects = match event {
                    Event::SendFinished(op) if op == operation => {
                        let next_op = self.next_operation();
                        next_mode = Mode::Sent { operation: next_op };
                        vec![Effect::FinishSend]
                    }
                    Event::SendFailed(op) if op == operation => {
                        next_mode = Mode::Open(return_to.clone());
                        vec![Effect::ShowSendFailure]
                    }
                    Event::HoldEnded => {
                        let e = end_hold(&mut return_to);
                        next_mode = Mode::Sending { operation, return_to };
                        e
                    }
                    Event::Ended => {
                        next_mode = Mode::Idle;
                        vec![Effect::EndSession]
                    }
                    Event::ClipStarted(_) | Event::ClipFinished(_) => vec![Effect::DropClip],
                    _ => vec![],
                };
                self.mode = next_mode;
                effects
            }
            Mode::Open(mut open) => {
                let mut leaving: Option<Mode> = None;
                let effects = if let Activity::Picking { is_picker_open } = open.activity {
                    self.handle_picking(event, is_picker_open, &mut open, &mut facts, &mut leaving)
                } else if open.question.is_some() && !is_answer(&event) {
                    vec![]
                } else {
                    self.handle_open(event, &mut open, &mut facts, &mut leaving)
                };
                drop_stale_question(&mut open, &facts);
                self.mode = leaving.unwrap_or(Mode::Open(open));
                effects
            }
        }
    }

    fn handle_without_session(&mut self, event: Event, current: Mode) -> Vec<Effect> {
        self.mode = current;
        match event {
            Event::Begin => {
                let mut pauses = BTreeSet::new();
                pauses.insert(PauseReason::User);
                self.mode = Mode::Open(Open {
                    pauses,
                    ..Open::default()
                });
                vec![]
            }
            Event::StartShortcut => vec![Effect::StartLocalSession],
            Event::PushFailed => {
                let op = self.next_operation();
                self.mode = Mode::Sent { operation: op };
                vec![Effect::ShowPushFailure]
            }
            Event::ClipStarted(_) | Event::ClipFinished(_) => vec![Effect::DropClip],
            _ => vec![],
        }
    }

    fn handle_picking(
        &mut self,
        event: Event,
        is_picker_open: bool,
        open: &mut Open,
        facts: &mut Facts,
        leaving: &mut Option<Mode>,
    ) -> Vec<Effect> {
        let back = Activity::Recording(Clip::Ready);
        match event {
            Event::Escape => {
                if is_picker_open {
                    open.activity = Activity::Picking { is_picker_open: false };
                    self.chooses_in_picker = false;
                    return vec![Effect::ClosePicker];
                }
                open.activity = back;
                vec![Effect::StopPicking]
            }
            Event::PickSource => {
                open.activity = back;
                vec![Effect::StopPicking]
            }
            Event::OpenPicker => {
                open.activity = Activity::Picking { is_picker_open: true };
                self.chooses_in_picker = true;
                vec![Effect::OpenPicker]
            }
            Event::ToggleRecordingMode => {
                open.activity = back;
                let mut out = vec![Effect::StopPicking];
                out.extend(self.handle_open(Event::ToggleRecordingMode, open, facts, leaving));
                out
            }
            Event::ToggleAnnotating | Event::StartDrawing | Event::StartWireframe => {
                let mut ready = open.clone();
                ready.activity = back;
                let switched = self.handle_open(event, &mut ready, facts, leaving);
                if switched.is_empty() {
                    return vec![];
                }
                *open = ready;
                let mut out = vec![Effect::StopPicking];
                out.extend(switched);
                out
            }
            Event::Choose => {
                open.activity = back;
                vec![Effect::ApplySource, Effect::StopPicking]
            }
            Event::HoldEnded => end_hold(open),
            Event::ScopeAppInFront => end_other_app_pause(open),
            Event::Ended => {
                *leaving = Some(Mode::Idle);
                vec![Effect::EndSession]
            }
            Event::ClipStarted(_) | Event::ClipFinished(_) => vec![Effect::DropClip],
            _ => vec![],
        }
    }

    fn handle_open(
        &mut self,
        event: Event,
        open: &mut Open,
        facts: &mut Facts,
        leaving: &mut Option<Mode>,
    ) -> Vec<Effect> {
        match event {
            Event::Begin => vec![],
            Event::Ended => {
                *leaving = Some(Mode::Idle);
                vec![Effect::EndSession]
            }
            Event::Escape => self.escape(open, facts),
            Event::TogglePause => toggle_pause(open),
            Event::ToggleAnnotating => self.toggle_annotating(open, facts),
            Event::Resume => {
                if open.activity != Activity::Annotating {
                    return vec![];
                }
                if open.pauses.contains(&PauseReason::User) {
                    toggle_pause(open)
                } else {
                    end_other_app_pause(open)
                }
            }
            Event::StartShortcut => {
                if open.activity == Activity::Annotating && open.pauses.contains(&PauseReason::User) {
                    toggle_pause(open)
                } else {
                    vec![Effect::ShowHUD]
                }
            }
            Event::RequestClearAll => {
                if facts.notes <= 0 {
                    return vec![];
                }
                if open.panel == Some(Panel::Comment) && facts.comment_has_text {
                    return leave_comment(open, facts);
                }
                let closes = if open.panel == Some(Panel::Comment) {
                    close_panel(open)
                } else {
                    vec![]
                };
                open.question = Some(Question::ClearAll);
                closes
            }
            Event::RequestCancel => request_cancel(open, facts),
            Event::Restore => {
                if !open.can_pick() {
                    return vec![];
                }
                if open.panel == Some(Panel::Comment) && facts.comment_has_text {
                    return leave_comment(open, facts);
                }
                let mut closes = finish_drawing_and_panel(open);
                if facts.notes <= 0 {
                    closes.push(Effect::RestoreDrafts);
                    return closes;
                }
                open.question = Some(Question::Restore);
                closes.push(Effect::AskRestore);
                closes
            }
            Event::OpenBrowser => {
                if !open.can_pick() {
                    return vec![];
                }
                if open.panel == Some(Panel::Comment) && facts.comment_has_text {
                    return leave_comment(open, facts);
                }
                let mut out = finish_drawing_and_panel(open);
                out.push(Effect::OpenBrowser);
                out
            }
            Event::DeleteNote => {
                if facts.notes > 0 {
                    vec![Effect::DeleteNote]
                } else {
                    vec![]
                }
            }
            Event::RequestDeleteNote => {
                if facts.notes <= 0 || open.panel != Some(Panel::Preview) || open.activity.is_picking() {
                    return vec![];
                }
                open.question = Some(Question::DeleteNote);
                vec![]
            }
            Event::EditNote => {
                if facts.notes > 0 {
                    vec![Effect::EditNote]
                } else {
                    vec![]
                }
            }
            Event::Confirm => confirm(open),
            Event::DismissConfirmation => dismiss(open),
            Event::HoldBegan => {
                if open.activity != Activity::Annotating
                    || open.panel.is_some()
                    || !open.pauses.is_empty()
                    || open.canvas == Some(Canvas::Wireframe)
                {
                    return vec![];
                }
                open.pauses.insert(PauseReason::Hold);
                vec![Effect::PlainClicksOn, Effect::ApplyPause]
            }
            Event::HoldEnded => end_hold(open),
            Event::OtherAppInFront => {
                if open.activity != Activity::Annotating {
                    return vec![];
                }
                pause_for_other_app(open)
            }
            Event::ScopeAppInFront => end_other_app_pause(open),
            Event::OpenComment => {
                if open.panel == Some(Panel::Comment) {
                    return vec![];
                }
                let mut out = if open.panel == Some(Panel::Preview) {
                    vec![Effect::ClosePreview]
                } else {
                    vec![]
                };
                open.panel = Some(Panel::Comment);
                out.push(Effect::ShowComment);
                out
            }
            Event::ClickAway => {
                if open.panel != Some(Panel::Comment) {
                    return vec![];
                }
                if facts.comment_is_on_drawing && !facts.comment_has_text {
                    return submit_comment(open);
                }
                leave_comment(open, facts)
            }
            Event::SubmitComment => submit_comment(open),
            Event::OpenPreview => {
                if open.panel == Some(Panel::Comment) {
                    return vec![];
                }
                open.panel = Some(Panel::Preview);
                vec![Effect::ShowPreview]
            }
            Event::ClosePreview => close_preview(open),
            Event::ToggleList => vec![Effect::ToggleList],
            Event::StartDrawing => {
                if matches!(open.activity, Activity::Recording(_)) {
                    return self.leave_recording_for(OtherMode::Draw, open, facts);
                }
                if open.activity != Activity::Annotating || open.canvas == Some(Canvas::Draw) {
                    return vec![];
                }
                if open.canvas == Some(Canvas::Wireframe) {
                    open.canvas = Some(Canvas::Draw);
                    open.pauses.remove(&PauseReason::User);
                    return vec![Effect::EndWireframe, Effect::ApplyPause, Effect::ShowCanvas];
                }
                open_canvas(Canvas::Draw, open, facts)
            }
            Event::StartWireframe => {
                if !facts.wireframes_on {
                    return vec![];
                }
                if matches!(open.activity, Activity::Recording(_)) {
                    return self.leave_recording_for(OtherMode::Wireframe, open, facts);
                }
                if open.activity != Activity::Annotating || open.canvas == Some(Canvas::Wireframe) {
                    return vec![];
                }
                if open.canvas == Some(Canvas::Draw) {
                    open.canvas = Some(Canvas::Wireframe);
                    return vec![Effect::ShowWireframe];
                }
                open_wireframe(open, facts)
            }
            Event::ShapeFinished => {
                if open.canvas == Some(Canvas::Draw) && open.panel != Some(Panel::Comment) {
                    vec![Effect::OpenShapeComment]
                } else {
                    vec![]
                }
            }
            Event::UndoDrawing => {
                if open.is_drawing() {
                    vec![Effect::UndoShape]
                } else {
                    vec![]
                }
            }
            Event::RedoDrawing => {
                if open.is_drawing() {
                    vec![Effect::RedoShape]
                } else {
                    vec![]
                }
            }
            Event::FinishDrawing => {
                if open.canvas == Some(Canvas::Wireframe) {
                    vec![Effect::TakeWireframe]
                } else {
                    leave_drawing(open)
                }
            }
            Event::WireframeTaken => {
                if open.canvas == Some(Canvas::Wireframe) {
                    leave_drawing(open)
                } else {
                    vec![]
                }
            }
            Event::ToggleRecordingMode => {
                if matches!(open.activity, Activity::Recording(_)) {
                    return leave_recording(open, facts);
                }
                let mut entered = enter_recording(open, facts);
                if open.activity != Activity::Recording(Clip::Ready) {
                    return entered;
                }
                entered.extend(self.start_picking(open));
                entered
            }
            Event::Record => self.record(open),
            Event::Stop => {
                if !open.clip_in_progress() {
                    return vec![];
                }
                let op = self.next_operation();
                open.activity = Activity::Recording(Clip::Finishing {
                    operation: op,
                    then: AfterClip::Stay,
                });
                vec![Effect::FinishClip]
            }
            Event::ClipStarted(op) => {
                if open.activity != Activity::Recording(Clip::Starting { operation: op }) {
                    return vec![Effect::DropClip];
                }
                open.activity = Activity::Recording(Clip::Recording);
                vec![Effect::AdoptClip]
            }
            Event::ClipStartFailed(op) => {
                if open.activity != Activity::Recording(Clip::Starting { operation: op }) {
                    return vec![];
                }
                open.activity = Activity::Recording(Clip::Ready);
                vec![Effect::ShowStartFailure]
            }
            Event::CaptureStopped => self.end_clip_of_lost_source(open),
            Event::WindowClosed => {
                let mut ended = self.end_clip_of_lost_source(open);
                if open.activity != Activity::Annotating || !open.pauses.is_empty() || open.question.is_some() {
                    return ended;
                }
                ended.extend(toggle_pause(open));
                ended
            }
            Event::ClipFinished(op) => {
                let then = match open.activity {
                    Activity::Recording(Clip::Finishing { operation, then }) if operation == op => then,
                    _ => return vec![Effect::DropClip],
                };
                open.activity = Activity::Recording(Clip::Ready);
                facts.notes += 1;
                let mut out = vec![Effect::KeepClip];
                out.extend(self.after_clip(then, open, facts, leaving));
                out
            }
            Event::ClipFailed(op) => {
                if !matches!(open.activity, Activity::Recording(Clip::Finishing { operation, .. }) if operation == op) {
                    return vec![];
                }
                open.activity = Activity::Recording(Clip::Ready);
                vec![Effect::ShowSaveFailure]
            }
            Event::PickSource => {
                if open.activity != Activity::Recording(Clip::Ready) {
                    return vec![];
                }
                if open.panel == Some(Panel::Comment) && facts.comment_has_text {
                    return leave_comment(open, facts);
                }
                let mut out = finish_drawing_and_panel(open);
                out.extend(self.start_picking(open));
                out
            }
            Event::OpenPicker | Event::Choose => vec![],
            Event::Send => self.send(open, facts, leaving),
            Event::SendFinished(_) | Event::SendFailed(_) | Event::SentShown(_) | Event::PushFailed => vec![],
        }
    }

    fn escape(&mut self, open: &mut Open, facts: &Facts) -> Vec<Effect> {
        if open.panel == Some(Panel::Comment) {
            return if open.question == Some(Question::DiscardComment) {
                keep_writing(open)
            } else {
                leave_comment(open, facts)
            };
        }
        if open.question.is_some() {
            return dismiss(open);
        }
        if open.panel == Some(Panel::Preview) {
            return close_preview(open);
        }
        if open.is_drawing() {
            if !open.pauses.is_empty() {
                return vec![];
            }
            if !facts.tool_is_down {
                return vec![Effect::PutToolDown];
            }
            return if open.canvas == Some(Canvas::Wireframe) {
                vec![Effect::TakeWireframe]
            } else {
                leave_drawing(open)
            };
        }
        if matches!(open.activity, Activity::Recording(_)) {
            return leave_recording(open, facts);
        }
        if open.pauses.is_empty() {
            open.pauses.insert(PauseReason::User);
            return vec![Effect::ApplyPause, Effect::ShowEscapeNotice, Effect::KeepKeyboard];
        }
        request_cancel(open, facts)
    }

    fn toggle_annotating(&mut self, open: &mut Open, facts: &Facts) -> Vec<Effect> {
        if matches!(open.activity, Activity::Recording(_)) {
            return self.leave_recording_for(OtherMode::Annotating, open, facts);
        }
        if open.activity != Activity::Annotating {
            return vec![];
        }
        if open.is_drawing() {
            let mut out = finish_drawing(open);
            out.extend(start_annotating(open));
            return out;
        }
        if open.pauses.contains(&PauseReason::OtherApp) {
            return start_annotating(open);
        }
        toggle_pause(open)
    }

    fn leave_recording_for(&mut self, other: OtherMode, open: &mut Open, facts: &Facts) -> Vec<Effect> {
        if !matches!(
            open.activity,
            Activity::Recording(Clip::Ready | Clip::Recording | Clip::Paused)
        ) {
            return vec![];
        }
        if open.panel == Some(Panel::Comment) && facts.comment_has_text {
            return leave_comment(open, facts);
        }
        if !open.clip_in_progress() {
            let mut out = exit_recording(open);
            out.extend(enter_other(other, open, facts));
            return out;
        }
        let op = self.next_operation();
        open.activity = Activity::Recording(Clip::Finishing {
            operation: op,
            then: AfterClip::SwitchTo(other),
        });
        vec![Effect::FinishClip]
    }

    fn after_clip(
        &mut self,
        then: AfterClip,
        open: &mut Open,
        facts: &mut Facts,
        leaving: &mut Option<Mode>,
    ) -> Vec<Effect> {
        match then {
            AfterClip::Stay => vec![],
            AfterClip::Send => self.send(open, facts, leaving),
            AfterClip::SwitchTo(other) => {
                if open.question.is_some() || (open.panel == Some(Panel::Comment) && facts.comment_has_text) {
                    return vec![];
                }
                let mut out = exit_recording(open);
                out.extend(enter_other(other, open, facts));
                out
            }
        }
    }

    fn end_clip_of_lost_source(&mut self, open: &mut Open) -> Vec<Effect> {
        if !open.clip_in_progress() {
            return vec![];
        }
        let op = self.next_operation();
        open.activity = Activity::Recording(Clip::Finishing {
            operation: op,
            then: AfterClip::Stay,
        });
        vec![Effect::FinishClip, Effect::ShowSourceGone]
    }

    fn record(&mut self, open: &mut Open) -> Vec<Effect> {
        match open.activity {
            Activity::Recording(Clip::Ready) => {
                let op = self.next_operation();
                open.activity = Activity::Recording(Clip::Starting { operation: op });
                vec![Effect::StartClip]
            }
            Activity::Recording(Clip::Recording | Clip::Paused) => toggle_pause(open),
            _ => vec![],
        }
    }

    fn start_picking(&self, open: &mut Open) -> Vec<Effect> {
        open.activity = Activity::Picking {
            is_picker_open: self.chooses_in_picker,
        };
        let mut out = vec![Effect::StartPicking];
        if self.chooses_in_picker {
            out.push(Effect::OpenPicker);
        }
        out
    }

    fn send(&mut self, open: &mut Open, facts: &mut Facts, leaving: &mut Option<Mode>) -> Vec<Effect> {
        if open.activity.is_picking() || open.question.is_some() {
            return vec![];
        }
        if matches!(
            open.activity,
            Activity::Recording(Clip::Starting { .. } | Clip::Finishing { .. })
        ) {
            return vec![];
        }
        let mut effects = Vec::new();
        if open.panel == Some(Panel::Comment) {
            effects = submit_comment(open);
            facts.notes = facts.notes.max(1);
        }
        if open.clip_in_progress() {
            let op = self.next_operation();
            open.activity = Activity::Recording(Clip::Finishing {
                operation: op,
                then: AfterClip::Send,
            });
            effects.push(Effect::FinishClip);
            return effects;
        }
        if facts.notes <= 0 {
            return effects;
        }
        effects.extend(finish_drawing_and_panel(open));
        let op = self.next_operation();
        *leaving = Some(Mode::Sending {
            operation: op,
            return_to: open.clone(),
        });
        effects.push(Effect::StartSend);
        effects
    }
}

fn is_answer(event: &Event) -> bool {
    matches!(
        event,
        Event::Confirm
            | Event::DismissConfirmation
            | Event::Escape
            | Event::Ended
            | Event::HoldEnded
            | Event::OtherAppInFront
            | Event::ScopeAppInFront
            | Event::ClipStarted(_)
            | Event::ClipStartFailed(_)
            | Event::ClipFinished(_)
            | Event::ClipFailed(_)
            | Event::CaptureStopped
            | Event::WindowClosed
    )
}

fn drop_stale_question(open: &mut Open, facts: &Facts) {
    let valid = match open.question {
        Some(Question::DiscardRecording) => open.clip_in_progress(),
        Some(Question::DiscardComment) => open.panel == Some(Panel::Comment),
        Some(Question::ClearAll) => facts.notes > 0,
        Some(Question::CancelSession) => facts.notes > 0 || open.holds_clip(),
        Some(Question::DeleteNote) => facts.notes > 0,
        Some(Question::Restore) | None => true,
    };
    if !valid {
        open.question = None;
    }
}

fn request_cancel(open: &mut Open, facts: &Facts) -> Vec<Effect> {
    if open.panel == Some(Panel::Comment) && facts.comment_has_text {
        return leave_comment(open, facts);
    }
    let mut closes = if open.panel == Some(Panel::Comment) {
        close_panel(open)
    } else {
        vec![]
    };
    if !(facts.notes > 0 || open.holds_clip()) {
        closes.push(Effect::ClearNotice);
        closes.push(Effect::CancelSession);
        return closes;
    }
    open.question = Some(Question::CancelSession);
    closes.push(Effect::ClearNotice);
    closes
}

fn dismiss(open: &mut Open) -> Vec<Effect> {
    if open.question == Some(Question::DiscardComment) {
        return keep_writing(open);
    }
    open.question = None;
    vec![]
}

fn toggle_pause(open: &mut Open) -> Vec<Effect> {
    match open.activity {
        Activity::Recording(Clip::Recording) => {
            open.activity = Activity::Recording(Clip::Paused);
            return vec![Effect::PauseClip];
        }
        Activity::Recording(Clip::Paused) => {
            open.activity = Activity::Recording(Clip::Recording);
            return vec![Effect::ResumeClip];
        }
        Activity::Recording(_) | Activity::Picking { .. } => return vec![],
        Activity::Annotating => {}
    }
    if open.pauses.contains(&PauseReason::User) {
        open.pauses.remove(&PauseReason::User);
        open.pauses.remove(&PauseReason::OtherApp);
        return vec![Effect::ApplyPause, Effect::TakeKeyboard];
    }
    open.pauses.insert(PauseReason::User);
    vec![Effect::ApplyPause, Effect::GiveKeyboardBack, Effect::TakeKeyboard]
}

fn start_annotating(open: &mut Open) -> Vec<Effect> {
    open.pauses.remove(&PauseReason::User);
    open.pauses.remove(&PauseReason::OtherApp);
    vec![Effect::ApplyPause, Effect::TakeKeyboard]
}

fn open_canvas(canvas: Canvas, open: &mut Open, facts: &Facts) -> Vec<Effect> {
    if open.panel == Some(Panel::Comment) && facts.comment_has_text {
        return leave_comment(open, facts);
    }
    let mut out = close_panel(open);
    open.canvas = Some(canvas);
    if open.pauses.contains(&PauseReason::User) {
        open.pauses.remove(&PauseReason::User);
        out.push(Effect::ApplyPause);
    }
    out.push(Effect::ShowCanvas);
    out
}

fn open_wireframe(open: &mut Open, facts: &Facts) -> Vec<Effect> {
    let mut out = open_canvas(Canvas::Wireframe, open, facts);
    if open.canvas == Some(Canvas::Wireframe) {
        out.push(Effect::ShowWireframe);
    }
    out
}

fn enter_other(other: OtherMode, open: &mut Open, facts: &Facts) -> Vec<Effect> {
    match other {
        OtherMode::Annotating => start_annotating(open),
        OtherMode::Draw => open_canvas(Canvas::Draw, open, facts),
        OtherMode::Wireframe => open_wireframe(open, facts),
    }
}

fn leave_drawing(open: &mut Open) -> Vec<Effect> {
    let mut finished = finish_drawing(open);
    if finished.is_empty() {
        return vec![];
    }
    open.pauses.insert(PauseReason::User);
    finished.push(Effect::ApplyPause);
    finished.push(Effect::KeepKeyboard);
    finished
}

fn enter_recording(open: &mut Open, facts: &Facts) -> Vec<Effect> {
    if open.activity != Activity::Annotating {
        return vec![];
    }
    if open.panel == Some(Panel::Comment) && facts.comment_has_text {
        return leave_comment(open, facts);
    }
    let mut out = finish_drawing_and_panel(open);
    open.activity = Activity::Recording(Clip::Ready);
    out.push(Effect::EnterRecording);
    out
}

fn leave_recording(open: &mut Open, facts: &Facts) -> Vec<Effect> {
    match open.activity {
        Activity::Recording(Clip::Recording | Clip::Paused) => {
            if open.panel == Some(Panel::Comment) && facts.comment_has_text {
                return leave_comment(open, facts);
            }
            let closes = if open.panel == Some(Panel::Comment) {
                close_panel(open)
            } else {
                vec![]
            };
            open.question = Some(Question::DiscardRecording);
            closes
        }
        Activity::Recording(Clip::Ready | Clip::Starting { .. }) => exit_recording(open),
        _ => vec![],
    }
}

fn exit_recording(open: &mut Open) -> Vec<Effect> {
    let mut out = close_panel(open);
    open.activity = Activity::Annotating;
    open.pauses.insert(PauseReason::User);
    out.push(Effect::ExitRecording);
    out.push(Effect::ApplyPause);
    out
}

fn confirm(open: &mut Open) -> Vec<Effect> {
    let Some(asked) = open.question.take() else {
        return vec![];
    };
    match asked {
        Question::ClearAll => {
            let mut out = close_panel(open);
            out.push(Effect::ClearDrafts);
            out
        }
        Question::CancelSession => vec![Effect::CancelSession],
        Question::DiscardComment => {
            open.pauses.remove(&PauseReason::User);
            open.panel = None;
            vec![Effect::CloseComposer, Effect::ApplyPause]
        }
        Question::DiscardRecording => exit_recording(open),
        Question::Restore => {
            let mut out = close_panel(open);
            out.push(Effect::RestoreDrafts);
            out
        }
        Question::DeleteNote => vec![Effect::DeleteAskedNote],
    }
}

fn submit_comment(open: &mut Open) -> Vec<Effect> {
    if open.panel != Some(Panel::Comment) {
        return vec![];
    }
    open.panel = None;
    open.question = None;
    vec![Effect::SaveComment]
}

fn leave_comment(open: &mut Open, facts: &Facts) -> Vec<Effect> {
    if !facts.comment_has_text {
        open.panel = None;
        return vec![Effect::CloseComposer];
    }
    open.question = Some(Question::DiscardComment);
    if open.activity == Activity::Annotating {
        open.pauses.insert(PauseReason::User);
    }
    vec![Effect::ApplyPause]
}

fn keep_writing(open: &mut Open) -> Vec<Effect> {
    open.question = None;
    open.pauses.remove(&PauseReason::User);
    vec![Effect::ApplyPause]
}

fn close_preview(open: &mut Open) -> Vec<Effect> {
    if open.panel != Some(Panel::Preview) {
        return vec![];
    }
    open.panel = None;
    vec![Effect::ClosePreview]
}

fn finish_drawing(open: &mut Open) -> Vec<Effect> {
    let Some(canvas) = open.canvas.take() else {
        return vec![];
    };
    if canvas == Canvas::Wireframe {
        vec![Effect::EndWireframe, Effect::KeepDrawing]
    } else {
        vec![Effect::KeepDrawing]
    }
}

fn close_panel(open: &mut Open) -> Vec<Effect> {
    match open.panel.take() {
        Some(Panel::Preview) => vec![Effect::ClosePreview],
        Some(Panel::Comment) => vec![Effect::CloseComposer],
        None => vec![],
    }
}

fn finish_drawing_and_panel(open: &mut Open) -> Vec<Effect> {
    let mut out = close_panel(open);
    out.extend(finish_drawing(open));
    out
}

fn end_hold(open: &mut Open) -> Vec<Effect> {
    if !open.pauses.contains(&PauseReason::Hold) {
        return vec![];
    }
    open.pauses.remove(&PauseReason::Hold);
    vec![Effect::PlainClicksOff, Effect::ApplyPause]
}

fn pause_for_other_app(open: &mut Open) -> Vec<Effect> {
    if open.pauses.contains(&PauseReason::OtherApp) {
        return vec![];
    }
    open.pauses.insert(PauseReason::OtherApp);
    vec![Effect::ApplyPause, Effect::ShowOtherAppNotice]
}

fn end_other_app_pause(open: &mut Open) -> Vec<Effect> {
    if !open.pauses.contains(&PauseReason::OtherApp) {
        return vec![];
    }
    open.pauses.remove(&PauseReason::OtherApp);
    vec![Effect::ApplyPause]
}
