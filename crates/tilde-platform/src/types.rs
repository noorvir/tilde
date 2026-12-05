use serde::{Deserialize, Serialize};
use std::path::PathBuf;
use tilde_core::feedback::{NativeElement, Rect};

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DisplayInfo {
    pub id: String,
    pub name: String,
    pub frame: Rect,
    pub scale_factor: f64,
    pub is_primary: bool,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WindowInfo {
    pub id: u64,
    pub pid: u32,
    pub app: String,
    pub title: Option<String>,
    pub frame: Rect,
    pub is_visible: bool,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PickedElement {
    pub frame: Rect,
    pub chip: String,
    pub details: Vec<String>,
    pub element: NativeElement,
    pub window: Option<WindowInfo>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase", rename_all_fields = "camelCase")]
pub enum RecordingSource {
    Screen { display_id: String, name: String },
    Window { window_id: u64, title: String },
    Phone { device_id: String, name: String },
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RecordedClip {
    pub video: PathBuf,
    pub seconds: f64,
    pub poster_png: Option<Vec<u8>>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum KeyFocus {
    Tilde,
    Text,
    Other,
    Unknown,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum DisplayServer {
    X11,
    Wayland,
    Macos,
}

/// Reports live OS feature support and honest platform constraints (such as Wayland compositor limits).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PlatformCapabilities {
    pub os: String,
    pub display_server: DisplayServer,
    pub accessibility_picking: bool,
    pub window_stack_tracking: bool,
    pub non_activating_overlays: bool,
    pub click_through_passthrough: bool,
    pub scroll_forwarding: bool,
    pub capture_self_exclusion: bool,
    pub hardware_video_encoding: bool,
    pub wired_iphone_capture: bool,
    pub chromium_cookie_import: bool,
    pub notes: Vec<String>,
}
