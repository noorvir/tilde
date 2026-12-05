use crate::types::{
    DisplayInfo, DisplayServer, KeyFocus, PickedElement, PlatformCapabilities, RecordedClip,
    RecordingSource, WindowInfo,
};
use crate::{encode_bgra_png, PlatformBackend, PlatformError};
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::Mutex;
use std::time::Instant;
use tilde_core::feedback::{NativeElement, Point, Rect};
use x11rb::connection::Connection;
use x11rb::protocol::shape;
use x11rb::protocol::xproto::{
    self, AtomEnum, ConnectionExt, ImageFormat, MapState, Rectangle,
};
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
            || std::env::var("WAYLAND_DISPLAY")
                .map(|v| !v.is_empty())
                .unwrap_or(false);

        let display_server = if is_wayland && std::env::var("DISPLAY").unwrap_or_default().is_empty()
        {
            DisplayServer::Wayland
        } else {
            DisplayServer::X11
        };

        Self {
            display_server,
            recordings: Mutex::new(HashMap::new()),
            next_recording_id: Mutex::new(1),
        }
    }

    fn x11_window_rect(window_id: u32) -> Option<Rect> {
        let (conn, screen_num) = x11rb::connect(None).ok()?;
        let root = conn.setup().roots[screen_num].root;
        let geom = conn.get_geometry(window_id).ok()?.reply().ok()?;
        let coords = conn
            .translate_coordinates(window_id, root, 0, 0)
            .ok()
            .and_then(|c| c.reply().ok());
        let (x, y) = coords
            .map(|c| (c.dst_x as f64, c.dst_y as f64))
            .unwrap_or((geom.x as f64, geom.y as f64));

        Some(Rect {
            x,
            y,
            width: geom.width as f64,
            height: geom.height as f64,
        })
    }

    fn x11_window_pid<C: Connection>(conn: &C, win: u32, pid_atom: Option<u32>) -> u32 {
        pid_atom
            .and_then(|a| {
                conn.get_property(false, win, a, AtomEnum::CARDINAL, 0, 1)
                    .ok()
            })
            .and_then(|c| c.reply().ok())
            .and_then(|r| r.value32()?.next())
            .unwrap_or(0)
    }

    fn x11_window_title<C: Connection>(
        conn: &C,
        win: u32,
        net_wm_name: Option<u32>,
    ) -> Option<String> {
        let utf8 = net_wm_name
            .and_then(|a| conn.get_property(false, win, a, AtomEnum::ANY, 0, 256).ok())
            .and_then(|c| c.reply().ok())
            .map(|r| String::from_utf8_lossy(&r.value).into_owned())
            .filter(|s| !s.is_empty());

        if utf8.is_some() {
            return utf8;
        }

        conn.get_property(false, win, AtomEnum::WM_NAME, AtomEnum::STRING, 0, 256)
            .ok()
            .and_then(|c| c.reply().ok())
            .map(|r| String::from_utf8_lossy(&r.value).into_owned())
            .filter(|s| !s.is_empty())
    }
}

impl PlatformBackend for LinuxBackend {
    fn capabilities(&self) -> PlatformCapabilities {
        let is_x11 = self.display_server == DisplayServer::X11;
        let mut notes = vec![
            "Linux uses X11 EWMH window tracking, XShape click-through, XTest scroll forwarding, in-process X11 PNG capture, and FFmpeg video recording.".into(),
            "Wired iPhone USB capture requires an optional usbmuxd stream helper.".into(),
        ];
        if !is_x11 {
            notes.push(
                "Wayland session detected: standard Wayland restricts global pointer positions, arbitrary overlay placement, window-stack reading, and scroll injection without compositor plugins (GNOME Shell, KWin, or wlroots)."
                    .into(),
            );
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

        let mut wins: Vec<u32> = stacking_atom
            .and_then(|a| conn.get_property(false, root, a, AtomEnum::WINDOW, 0, 1024).ok())
            .and_then(|c| c.reply().ok())
            .and_then(|p| p.value32().map(|it| it.collect()))
            .unwrap_or_default();

        if wins.is_empty() {
            if let Ok(tree) = conn.query_tree(root).and_then(|c| Ok(c.reply())) {
                if let Ok(reply) = tree {
                    wins = reply.children;
                }
            }
        }
        wins.reverse(); // front to back

        let my_pid = std::process::id();
        let mut out = Vec::new();
        for win in wins {
            let viewable = conn
                .get_window_attributes(win)
                .ok()
                .and_then(|c| c.reply().ok())
                .map(|a| a.map_state == MapState::VIEWABLE)
                .unwrap_or(false);
            if !viewable {
                continue;
            }

            let Some(geom) = conn.get_geometry(win).ok().and_then(|c| c.reply().ok()) else {
                continue;
            };
            if geom.width < 20 || geom.height < 20 {
                continue;
            }

            let coords = conn
                .translate_coordinates(win, root, 0, 0)
                .ok()
                .and_then(|c| c.reply().ok());
            let (x, y) = coords
                .map(|c| (c.dst_x as f64, c.dst_y as f64))
                .unwrap_or((geom.x as f64, geom.y as f64));

            let pid = Self::x11_window_pid(&conn, win, pid_atom);
            if pid != 0 && pid == my_pid {
                continue;
            }

            let title = Self::x11_window_title(&conn, win, name_atom);
            let app = if pid != 0 {
                std::fs::read_to_string(format!("/proc/{pid}/comm"))
                    .map(|s| s.trim().to_string())
                    .unwrap_or_else(|_| format!("pid:{pid}"))
            } else {
                title.clone().unwrap_or_else(|| format!("window:{win}"))
            };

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
        let windows = self.list_windows()?;
        if let Some(win) = windows.into_iter().find(|w| w.frame.contains(point)) {
            let size = format!(
                "{}×{}",
                win.frame.width.round() as i64,
                win.frame.height.round() as i64
            );
            return Ok(Some(PickedElement {
                frame: win.frame,
                chip: "window".into(),
                details: vec![format!("window  {size}"), win.app.clone()],
                element: NativeElement {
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
        if self.display_server != DisplayServer::X11 {
            return KeyFocus::Unknown;
        }
        let Ok((conn, _)) = x11rb::connect(None) else {
            return KeyFocus::Unknown;
        };
        let Ok(focus) = conn.get_input_focus().ok().and_then(|c| c.reply().ok()).ok_or(()) else {
            return KeyFocus::Unknown;
        };
        let pid_atom = conn
            .intern_atom(false, b"_NET_WM_PID")
            .ok()
            .and_then(|c| c.reply().ok())
            .map(|r| r.atom);
        let pid = Self::x11_window_pid(&conn, focus.focus, pid_atom);
        if pid != 0 && pid == std::process::id() {
            KeyFocus::Tilde
        } else {
            KeyFocus::Other
        }
    }

    fn forward_scroll(
        &self,
        _point: Point,
        _delta_x: f64,
        delta_y: f64,
    ) -> Result<(), PlatformError> {
        if self.display_server != DisplayServer::X11 {
            return Err(PlatformError(
                "Wayland blocks synthetic scroll forwarding".into(),
            ));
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

    fn set_window_click_through(
        &self,
        native_handle: usize,
        enabled: bool,
    ) -> Result<(), PlatformError> {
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
        let _ = shape::rectangles(
            &conn,
            shape::SO::SET,
            shape::SK::INPUT,
            xproto::ClipOrdering::UNSORTED,
            win,
            0,
            0,
            rects,
        );
        let _ = conn.flush();
        Ok(())
    }

    fn capture_region_png(&self, rect: Rect) -> Result<Vec<u8>, PlatformError> {
        if self.display_server == DisplayServer::X11 {
            let (conn, screen_num) = x11rb::connect(None)
                .map_err(|e| PlatformError(format!("X11 connect failed: {e}")))?;
            let screen = &conn.setup().roots[screen_num];
            let screen_w = screen.width_in_pixels as i32;
            let screen_h = screen.height_in_pixels as i32;

            let x = (rect.x.round() as i32).clamp(0, (screen_w - 1).max(0));
            let y = (rect.y.round() as i32).clamp(0, (screen_h - 1).max(0));
            let w = (rect.width.round().max(1.0) as i32).min((screen_w - x).max(1));
            let h = (rect.height.round().max(1.0) as i32).min((screen_h - y).max(1));

            let reply = conn
                .get_image(
                    ImageFormat::Z_PIXMAP,
                    screen.root,
                    x as i16,
                    y as i16,
                    w as u16,
                    h as u16,
                    u32::MAX,
                )
                .map_err(|e| PlatformError(format!("X11 get_image failed: {e}")))?
                .reply()
                .map_err(|e| PlatformError(format!("X11 get_image reply failed: {e}")))?;

            return encode_bgra_png(&reply.data, w as u32, h as u32);
        }

        // Wayland fallback via grim.
        let tmp = std::env::temp_dir().join(format!("tilde-cap-{}.png", std::process::id()));
        let geom = format!(
            "{},{} {}x{}",
            rect.x.round() as i64,
            rect.y.round() as i64,
            rect.width.round().max(1.0) as i64,
            rect.height.round().max(1.0) as i64
        );
        let status = Command::new("grim").args(["-g", &geom]).arg(&tmp).status();
        match status {
            Ok(s) if s.success() => {
                let bytes = std::fs::read(&tmp).map_err(|e| PlatformError(e.to_string()))?;
                let _ = std::fs::remove_file(&tmp);
                Ok(bytes)
            }
            Ok(s) => Err(PlatformError(format!("grim exited with {s}"))),
            Err(e) => Err(PlatformError(format!("grim unavailable: {e}"))),
        }
    }

    fn capture_window_png(&self, window_id: u64, area: Rect) -> Result<Vec<u8>, PlatformError> {
        let target = Self::x11_window_rect(window_id as u32).unwrap_or(area);
        self.capture_region_png(target)
    }

    fn start_recording(
        &self,
        source: &RecordingSource,
        output_mp4: &Path,
        include_mic: bool,
    ) -> Result<u64, PlatformError> {
        let display = std::env::var("DISPLAY").unwrap_or_else(|_| ":0.0".into());
        let mut cmd = Command::new("ffmpeg");
        cmd.args(["-y", "-f", "x11grab", "-framerate", "24"]);

        match source {
            RecordingSource::Window { window_id, .. } => {
                if let Some(r) = Self::x11_window_rect(*window_id as u32) {
                    let w = ((r.width.round() as i32).max(2) / 2) * 2;
                    let h = ((r.height.round() as i32).max(2) / 2) * 2;
                    let x = r.x.round().max(0.0) as i32;
                    let y = r.y.round().max(0.0) as i32;
                    cmd.args([
                        "-video_size",
                        &format!("{w}x{h}"),
                        "-i",
                        &format!("{display}+{x},{y}"),
                    ]);
                } else {
                    cmd.args(["-i", &display]);
                }
            }
            _ => {
                cmd.args(["-i", &display]);
            }
        }

        if include_mic {
            cmd.args(["-f", "pulse", "-i", "default"]);
        }

        cmd.args([
            "-c:v",
            "libx264",
            "-preset",
            "ultrafast",
            "-pix_fmt",
            "yuv420p",
        ])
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
            let _ = stdin.flush();
        }

        let _ = active.child.wait();
        let poster_png = self
            .list_displays()
            .ok()
            .and_then(|d| d.into_iter().next())
            .and_then(|d| self.capture_region_png(d.frame).ok());

        Ok(RecordedClip {
            video: active.output,
            seconds: active.started_at.elapsed().as_secs_f64(),
            poster_png,
        })
    }

    fn list_wired_phones(&self) -> Result<Vec<RecordingSource>, PlatformError> {
        Ok(vec![])
    }
}
