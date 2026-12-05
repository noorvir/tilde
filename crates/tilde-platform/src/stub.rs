//! Host development/test stub backend when building the cross-platform workspace on macOS
//! (macOS ships the native Swift/AppKit app in Sources/TildeUI).

use crate::types::{
    DisplayInfo, DisplayServer, KeyFocus, PickedElement, PlatformCapabilities, RecordedClip,
    RecordingSource, WindowInfo,
};
use crate::{PlatformBackend, PlatformError};
use std::path::Path;
use tilde_core::feedback::{Point, Rect};

pub struct StubBackend;

impl StubBackend {
    pub fn new() -> Self {
        Self
    }
}

impl PlatformBackend for StubBackend {
    fn capabilities(&self) -> PlatformCapabilities {
        PlatformCapabilities {
            os: std::env::consts::OS.into(),
            display_server: DisplayServer::Macos,
            accessibility_picking: false,
            window_stack_tracking: false,
            non_activating_overlays: false,
            click_through_passthrough: false,
            scroll_forwarding: false,
            capture_self_exclusion: false,
            hardware_video_encoding: false,
            wired_iphone_capture: false,
            chromium_cookie_import: false,
            notes: vec![
                "Running Tauri cross-platform shell on macOS host stub. Ship native Swift Tilde.app on macOS.".into(),
            ],
        }
    }

    fn list_displays(&self) -> Result<Vec<DisplayInfo>, PlatformError> {
        Ok(vec![DisplayInfo {
            id: "main".into(),
            name: "Main Display".into(),
            frame: Rect {
                x: 0.0,
                y: 0.0,
                width: 1440.0,
                height: 900.0,
            },
            scale_factor: 2.0,
            is_primary: true,
        }])
    }

    fn list_windows(&self) -> Result<Vec<WindowInfo>, PlatformError> {
        Ok(vec![])
    }

    fn pick_element(&self, _point: Point) -> Result<Option<PickedElement>, PlatformError> {
        Ok(None)
    }

    fn key_focus(&self) -> KeyFocus {
        KeyFocus::Other
    }

    fn forward_scroll(&self, _point: Point, _delta_x: f64, _delta_y: f64) -> Result<(), PlatformError> {
        Ok(())
    }

    fn exclude_window_from_capture(&self, _native_handle: usize) -> Result<(), PlatformError> {
        Ok(())
    }

    fn set_window_click_through(&self, _native_handle: usize, _enabled: bool) -> Result<(), PlatformError> {
        Ok(())
    }

    fn capture_region_png(&self, _rect: Rect) -> Result<Vec<u8>, PlatformError> {
        Ok(vec![])
    }

    fn capture_window_png(&self, _window_id: u64, _area: Rect) -> Result<Vec<u8>, PlatformError> {
        Ok(vec![])
    }

    fn start_recording(
        &self,
        _source: &RecordingSource,
        _output_mp4: &Path,
        _include_mic: bool,
    ) -> Result<u64, PlatformError> {
        Err(PlatformError("recording uses native Swift ScreenRecorder on macOS".into()))
    }

    fn stop_recording(&self, _recording_id: u64) -> Result<RecordedClip, PlatformError> {
        Err(PlatformError("no active recording".into()))
    }

    fn list_wired_phones(&self) -> Result<Vec<RecordingSource>, PlatformError> {
        Ok(vec![])
    }
}
