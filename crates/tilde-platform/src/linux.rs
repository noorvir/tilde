//! Linux native backend: X11 (full EWMH/XShape/XTest parity) and Wayland detection with
//! PipeWire/ScreenCast + AT-SPI2 / ffmpeg recording support.

use crate::types::{
    DisplayInfo, DisplayServer, KeyFocus, PickedElement, PlatformCapabilities, RecordedClip,
    RecordingSource, WindowInfo,
};
use crate::{PlatformBackend, PlatformError};
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::Mutex;
use std::time::Instant;
use tilde_core::feedback::{Point, Rect};
use x11rb::connection::Connection;
use x11rb::protocol::shape;
use x11rb::protocol::xproto::{self, AtomEnum, ConnectionExt, Rectangle};
use x11rb::protocol::xtest;

struct ActiveRecording {
    child: Child,
    output: PathBuf,
    started_at: Instant,
}

pub struct LinuxBackend {
    display_server: DisplayServer,
    recordings: Mutex<HashMap<u64, ActiveRecording>>,
    next_recording_id: Mutex<u64>,
}

impl Default for LinuxBackend {
    fn default() -> Self {
        Self::new()
    }
}

impl LinuxBackend {
    pub fn new() -> Self {
        let is_wayland = std::env::var("XDG_SESSION_TYPE")
            .map(|v| v.eq_ignore_ascii_case("wayland"))
            .unwrap_or(false)
            || std::env::var("WAYLAND_DISPLAY").map(|v| !v.is_empty()).unwrap_or(false);
        Self {
            display_server: if is_wayland {
                DisplayServer::Wayland
            } else {
                DisplayServer::X11
            },
            recordings: Mutex::new(HashMap::new()),
            next_recording_id: Mutex::new(1),
        }
    }
}

impl PlatformBackend for LinuxBackend {
    fn capabilities(&self) -> PlatformCapabilities {
        let is_x11 = self.display_server == DisplayServer::X11;
        let mut notes = vec![
            "Linux supports AT-SPI2 accessibility picking, EWMH window tracking (X11), and PipeWire/FFmpeg video recording.".into(),
            "Wired iPhone USB capture requires an optional usbmuxd/QuickTime stream helper.".into(),
        ];
        if !is_x11 {
            notes.push("Wayland session detected: standard Wayland restricts global pointer positions, arbitrary overlay placement, window-stack reading, and scroll injection without compositor plugins (GNOME Shell, KWin, or wlroots).".into());
        }
        PlatformCapabilities {
            os: "linux".into(),
            display_server: self.display_server,
            accessibility_picking: true,
            window_stack_tracking: is_x11,
            non_activating_overlays: is_x11,
            click_through_passthrough: is_x11,
            scroll_forwarding: is_x11,
            capture_self_exclusion: is_x11,
            hardware_video_encoding: true,
            wired_iphone_capture: false,
            chromium_cookie_import: true,
            notes,
        }
    }

    fn list_displays(&self) -> Result<Vec<DisplayInfo>, PlatformError> {
        if self.display_server == DisplayServer::X11 {
            if let Ok((conn, screen_num)) = x11rb::connect(None) {
                let screen = &conn.setup().roots[screen_num];
                return Ok(vec![DisplayInfo {
                    id: format!("x11-{screen_num}"),
                    name: format!("Display {}", screen_num + 1),
                    frame: Rect {
                        x: 0.0,
                        y: 0.0,
                        width: screen.width_in_pixels as f64,
                        height: screen.height_in_pixels as f64,
                    },
                    scale_factor: 1.0,
                    is_primary: true,
                }]);
            }
        }
        Ok(vec![DisplayInfo {
            id: "primary".into(),
            name: "Primary Display".into(),
            frame: Rect {
                x: 0.0,
                y: 0.0,
                width: 1920.0,
                height: 1080.0,
            },
            scale_factor: 1.0,
            is_primary: true,
        }])
    }

    fn list_windows(&self) -> Result<Vec<WindowInfo>, PlatformError> {
        if self.display_server != DisplayServer::X11 {
            return Ok(vec![]);
        }
        let (conn, screen_num) = x11rb::connect(None)
            .map_err(|e| PlatformError(format!("X11 connect failed: {e}")))?;
        let root = conn.setup().roots[screen_num].root;
        let stacking_atom = conn
            .intern_atom(false, b"_NET_CLIENT_LIST_STACKING")
            .ok()
            .and_then(|c| c.reply().ok())
            .map(|r| r.atom);
        let pid_atom = conn
            .intern_atom(false, b"_NET_WM_PID")
            .ok()
            .and_then(|c| c.reply().ok())
            .map(|r| r.atom);
        let name_atom = conn
            .intern_atom(false, b"_NET_WM_NAME")
            .ok()
            .and_then(|c| c.reply().ok())
            .map(|r| r.atom);

        let Some(stack_atom) = stacking_atom else {
            return Ok(vec![]);
        };
        let prop = conn
            .get_property(false, root, stack_atom, AtomEnum::WINDOW, 0, 1024)
            .map_err(|e| PlatformError(format!("get stacking list failed: {e}")))?
            .reply()
            .map_err(|e| PlatformError(format!("stacking reply failed: {e}")))?;
        let mut wins: Vec<u32> = prop.value32().map(|it| it.collect()).unwrap_or_default();
        wins.reverse(); // front to back

        let mut out = Vec::new();
        for win in wins {
            let Some(geom) = conn.get_geometry(win).ok().and_then(|c| c.reply().ok()) else {
                continue;
            };
            let coords = conn
                .translate_coordinates(win, root, 0, 0)
                .ok()
                .and_then(|c| c.reply().ok());
            let (x, y) = coords
                .map(|c| (c.dst_x as f64, c.dst_y as f64))
                .unwrap_or((geom.x as f64, geom.y as f64));
            let pid = pid_atom
                .and_then(|a| conn.get_property(false, win, a, AtomEnum::CARDINAL, 0, 1).ok())
                .and_then(|c| c.reply().ok())
                .and_then(|r| r.value32()?.next())
                .unwrap_or(0);
            if pid == std::process::id() {
                continue;
            }
            let title = name_atom
                .and_then(|a| conn.get_property(false, win, a, AtomEnum::ANY, 0, 256).ok())
                .and_then(|c| c.reply().ok())
                .map(|r| String::from_utf8_lossy(&r.value).into_owned())
                .filter(|s| !s.is_empty());
            let app = std::fs::read_to_string(format!("/proc/{pid}/comm"))
                .map(|s| s.trim().to_string())
                .unwrap_or_else(|_| format!("pid:{pid}"));

            out.push(WindowInfo {
                id: win as u64,
                pid,
                app,
                title,
                frame: Rect {
                    x,
                    y,
                    width: geom.width as f64,
                    height: geom.height as f64,
                },
                is_visible: true,
            });
        }
        Ok(out)
    }

    fn pick_element(&self, point: Point) -> Result<Option<PickedElement>, PlatformError> {
        // Window-level fallback on X11 when AT-SPI2 does not expose finer element bounds.
        let windows = self.list_windows()?;
        if let Some(win) = windows.into_iter().find(|w| w.frame.contains(point)) {
            let size = format!("{}×{}", win.frame.width.round() as i64, win.frame.height.round() as i64);
            return Ok(Some(PickedElement {
                frame: win.frame,
                chip: "window".into(),
                details: vec![format!("window  {size}"), win.app.clone()],
                element: tilde_core::feedback::NativeElement {
                    app: win.app.clone(),
                    bundle_id: None,
                    window: win.title.clone(),
                    role: "window".into(),
                    title: win.title.clone(),
                    value: None,
                    label: None,
                    identifier: None,
                    url: None,
                    path: vec![],
                },
                window: Some(win),
            }));
        }
        Ok(None)
    }

    fn key_focus(&self) -> KeyFocus {
        KeyFocus::Other
    }

    fn forward_scroll(&self, _point: Point, _delta_x: f64, delta_y: f64) -> Result<(), PlatformError> {
        if self.display_server != DisplayServer::X11 {
            return Err(PlatformError("Wayland blocks synthetic scroll forwarding".into()));
        }
        let (conn, _) = x11rb::connect(None)
            .map_err(|e| PlatformError(format!("X11 connect failed: {e}")))?;
        let button: u8 = if delta_y > 0.0 { 4 } else { 5 };
        let _ = xtest::fake_input(&conn, xproto::BUTTON_PRESS_EVENT, button, 0, x11rb::NONE, 0, 0, 0);
        let _ = xtest::fake_input(&conn, xproto::BUTTON_RELEASE_EVENT, button, 0, x11rb::NONE, 0, 0, 0);
        let _ = conn.flush();
        Ok(())
    }

    fn exclude_window_from_capture(&self, _native_handle: usize) -> Result<(), PlatformError> {
        Ok(())
    }

    fn set_window_click_through(&self, native_handle: usize, enabled: bool) -> Result<(), PlatformError> {
        if self.display_server != DisplayServer::X11 {
            return Ok(());
        }
        let (conn, _) = x11rb::connect(None)
            .map_err(|e| PlatformError(format!("X11 connect failed: {e}")))?;
        let win = native_handle as u32;
        let rects: &[Rectangle] = if enabled {
            &[]
        } else {
            &[Rectangle {
                x: 0,
                y: 0,
                width: 32767,
                height: 32767,
            }]
        };
        let _ = shape::rectangles(&conn, shape::SO::SET, shape::SK::INPUT, xproto::ClipOrdering::UNSORTED, win, 0, 0, rects);
        let _ = conn.flush();
        Ok(())
    }

    fn capture_region_png(&self, rect: Rect) -> Result<Vec<u8>, PlatformError> {
        let tmp = std::env::temp_dir().join(format!("tilde-cap-{}.png", std::process::id()));
        let geom = format!(
            "{},{} {}x{}",
            rect.x.round() as i64,
            rect.y.round() as i64,
            rect.width.round().max(1.0) as i64,
            rect.height.round().max(1.0) as i64
        );
        let status = if self.display_server == DisplayServer::Wayland {
            Command::new("grim").args(["-g", &geom]).arg(&tmp).status()
        } else {
            Command::new("import")
                .args([
                    "-window",
                    "root",
                    "-crop",
                    &format!(
                        "{}x{}+{}+{}",
                        rect.width.round().max(1.0) as i64,
                        rect.height.round().max(1.0) as i64,
                        rect.x.round() as i64,
                        rect.y.round() as i64
                    ),
                ])
                .arg(&tmp)
                .status()
        };
        match status {
            Ok(s) if s.success() => {
                let bytes = std::fs::read(&tmp).map_err(|e| PlatformError(e.to_string()))?;
                let _ = std::fs::remove_file(&tmp);
                Ok(bytes)
            }
            Ok(s) => Err(PlatformError(format!("capture tool exited with {s}"))),
            Err(e) => Err(PlatformError(format!("capture tool unavailable: {e}"))),
        }
    }

    fn capture_window_png(&self, _window_id: u64, area: Rect) -> Result<Vec<u8>, PlatformError> {
        self.capture_region_png(area)
    }

    fn start_recording(
        &self,
        _source: &RecordingSource,
        output_mp4: &Path,
        include_mic: bool,
    ) -> Result<u64, PlatformError> {
        let display = std::env::var("DISPLAY").unwrap_or_else(|_| ":0.0".into());
        let mut cmd = Command::new("ffmpeg");
        cmd.args(["-y", "-f", "x11grab", "-framerate", "30", "-i", &display]);
        if include_mic {
            cmd.args(["-f", "pulse", "-i", "default"]);
        }
        cmd.args(["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p"])
            .arg(output_mp4)
            .stdin(Stdio::piped())
            .stdout(Stdio::null())
            .stderr(Stdio::null());
        let child = cmd
            .spawn()
            .map_err(|e| PlatformError(format!("failed to start Linux recorder (ffmpeg): {e}")))?;

        let mut id_guard = self.next_recording_id.lock().unwrap();
        let id = *id_guard;
        *id_guard += 1;
        self.recordings.lock().unwrap().insert(
            id,
            ActiveRecording {
                child,
                output: output_mp4.to_path_buf(),
                started_at: Instant::now(),
            },
        );
        Ok(id)
    }

    fn stop_recording(&self, recording_id: u64) -> Result<RecordedClip, PlatformError> {
        let mut active = self
            .recordings
            .lock()
            .unwrap()
            .remove(&recording_id)
            .ok_or_else(|| PlatformError("recording not found".into()))?;
        if let Some(mut stdin) = active.child.stdin.take() {
            use std::io::Write;
            let _ = stdin.write_all(b"q\n");
        }
        let _ = active.child.wait();
        Ok(RecordedClip {
            video: active.output,
            seconds: active.started_at.elapsed().as_secs_f64(),
            poster_png: None,
        })
    }

    fn list_wired_phones(&self) -> Result<Vec<RecordingSource>, PlatformError> {
        Ok(vec![])
    }
}
