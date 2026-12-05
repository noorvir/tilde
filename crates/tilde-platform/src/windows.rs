//! Windows native backend using Win32, UI Automation, GDI/WGC capture, and Media Foundation/FFmpeg.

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
use tilde_core::feedback::{friendly_role_name, NativeElement, Point, Rect};

use windows::Win32::Foundation::{BOOL, HWND, LPARAM, POINT, RECT};
use windows::Win32::Graphics::Gdi::{
    BitBlt, CreateCompatibleBitmap, CreateCompatibleDC, DeleteDC, DeleteObject, EnumDisplayMonitors,
    GetDC, GetDIBits, GetMonitorInfoW, ReleaseDC, SelectObject, BITMAPINFO, BITMAPINFOHEADER,
    BI_RGB, DIB_RGB_COLORS, HDC, HMONITOR, MONITORINFOEXW, SRCCOPY,
};
use windows::Win32::System::Com::{
    CoCreateInstance, CoInitializeEx, CLSCTX_INPROC_SERVER, COINIT_MULTITHREADED,
};
use windows::Win32::System::Threading::{
    OpenProcess, QueryFullProcessImageNameW, PROCESS_NAME_WIN32, PROCESS_QUERY_LIMITED_INFORMATION,
};
use windows::Win32::UI::Accessibility::{CUIAutomation, IUIAutomation};
use windows::Win32::UI::Input::KeyboardAndMouse::{
    SendInput, INPUT, INPUT_0, INPUT_MOUSE, MOUSEEVENTF_HWHEEL, MOUSEEVENTF_WHEEL, MOUSEINPUT,
};
use windows::Win32::UI::WindowsAndMessaging::{
    EnumWindows, GetWindowLongPtrW, GetWindowRect, GetWindowTextLengthW, GetWindowTextW,
    GetWindowThreadProcessId, IsWindowVisible, SetWindowDisplayAffinity, SetWindowLongPtrW,
    GWL_EXSTYLE, WDA_EXCLUDEFROMCAPTURE, WS_EX_LAYERED, WS_EX_NOACTIVATE, WS_EX_TRANSPARENT,
};

struct ActiveRecording {
    child: Child,
    output: PathBuf,
    started_at: Instant,
}

pub struct WindowsBackend {
    recordings: Mutex<HashMap<u64, ActiveRecording>>,
    next_recording_id: Mutex<u64>,
}

impl Default for WindowsBackend {
    fn default() -> Self {
        Self::new()
    }
}

impl WindowsBackend {
    pub fn new() -> Self {
        Self {
            recordings: Mutex::new(HashMap::new()),
            next_recording_id: Mutex::new(1),
        }
    }

    fn process_name(pid: u32) -> String {
        unsafe {
            let Ok(handle) = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid) else {
                return format!("pid:{pid}");
            };
            let mut buf = [0u16; 260];
            let mut len = buf.len() as u32;
            let ok = QueryFullProcessImageNameW(
                handle,
                PROCESS_NAME_WIN32,
                windows::core::PWSTR(buf.as_mut_ptr()),
                &mut len,
            )
            .is_ok();
            let _ = windows::Win32::Foundation::CloseHandle(handle);
            if !ok {
                return format!("pid:{pid}");
            }
            let full = String::from_utf16_lossy(&buf[..len as usize]);
            Path::new(&full)
                .file_stem()
                .and_then(|s| s.to_str())
                .unwrap_or(&full)
                .to_string()
        }
    }
}

impl PlatformBackend for WindowsBackend {
    fn capabilities(&self) -> PlatformCapabilities {
        PlatformCapabilities {
            os: "windows".into(),
            display_server: DisplayServer::Windows,
            accessibility_picking: true,
            window_stack_tracking: true,
            non_activating_overlays: true,
            click_through_passthrough: true,
            scroll_forwarding: true,
            capture_self_exclusion: true,
            hardware_video_encoding: true,
            wired_iphone_capture: false,
            chromium_cookie_import: false,
            notes: vec![
                "Uses Win32 WS_EX_NOACTIVATE/WS_EX_TRANSPARENT overlays, SetWindowDisplayAffinity capture exclusion, and UI Automation element picking.".into(),
                "Chrome v127+ App-Bound Encryption blocks direct third-party cookie decryption; sign in directly inside Tilde browser or import via extension.".into(),
                "Wired iPhone USB capture requires an optional usbmuxd/QuickTime helper binary on Windows.".into(),
            ],
        }
    }

    fn list_displays(&self) -> Result<Vec<DisplayInfo>, PlatformError> {
        unsafe extern "system" fn callback(
            monitor: HMONITOR,
            _: HDC,
            _: *mut RECT,
            data: LPARAM,
        ) -> BOOL {
            let list = &mut *(data.0 as *mut Vec<DisplayInfo>);
            let mut info = MONITORINFOEXW::default();
            info.monitorInfo.cbSize = std::mem::size_of::<MONITORINFOEXW>() as u32;
            if GetMonitorInfoW(monitor, &mut info.monitorInfo as *mut _).as_bool() {
                let r = info.monitorInfo.rcMonitor;
                let end = info
                    .szDevice
                    .iter()
                    .position(|&c| c == 0)
                    .unwrap_or(info.szDevice.len());
                let name = String::from_utf16_lossy(&info.szDevice[..end]);
                list.push(DisplayInfo {
                    id: format!("{}", monitor.0 as usize),
                    name,
                    frame: Rect {
                        x: r.left as f64,
                        y: r.top as f64,
                        width: (r.right - r.left) as f64,
                        height: (r.bottom - r.top) as f64,
                    },
                    scale_factor: 1.0,
                    is_primary: (info.monitorInfo.dwFlags & 1) != 0,
                });
            }
            BOOL(1)
        }

        let mut displays = Vec::new();
        unsafe {
            let _ = EnumDisplayMonitors(
                HDC::default(),
                None,
                Some(callback),
                LPARAM(&mut displays as *mut _ as isize),
            );
        }
        Ok(displays)
    }

    fn list_windows(&self) -> Result<Vec<WindowInfo>, PlatformError> {
        unsafe extern "system" fn callback(hwnd: HWND, data: LPARAM) -> BOOL {
            if !IsWindowVisible(hwnd).as_bool() {
                return BOOL(1);
            }
            let mut rect = RECT::default();
            if GetWindowRect(hwnd, &mut rect).is_err() {
                return BOOL(1);
            }
            let w = rect.right - rect.left;
            let h = rect.bottom - rect.top;
            if w < 30 || h < 30 {
                return BOOL(1);
            }
            let mut pid = 0u32;
            GetWindowThreadProcessId(hwnd, Some(&mut pid));
            if pid == std::process::id() {
                return BOOL(1);
            }
            let len = GetWindowTextLengthW(hwnd);
            let title = if len > 0 {
                let mut buf = vec![0u16; (len + 1) as usize];
                let read = GetWindowTextW(hwnd, &mut buf);
                Some(String::from_utf16_lossy(&buf[..read as usize]))
            } else {
                None
            };
            let list = &mut *(data.0 as *mut Vec<WindowInfo>);
            list.push(WindowInfo {
                id: hwnd.0 as u64,
                pid,
                app: WindowsBackend::process_name(pid),
                title,
                frame: Rect {
                    x: rect.left as f64,
                    y: rect.top as f64,
                    width: w as f64,
                    height: h as f64,
                },
                is_visible: true,
            });
            BOOL(1)
        }

        let mut windows_list = Vec::new();
        unsafe {
            let _ = EnumWindows(Some(callback), LPARAM(&mut windows_list as *mut _ as isize));
        }
        Ok(windows_list)
    }

    fn pick_element(&self, point: Point) -> Result<Option<PickedElement>, PlatformError> {
        unsafe {
            let _ = CoInitializeEx(None, COINIT_MULTITHREADED);
            let automation: IUIAutomation =
                CoCreateInstance(&CUIAutomation, None, CLSCTX_INPROC_SERVER)
                    .map_err(|e| PlatformError(format!("UI Automation init failed: {e}")))?;
            let el = match automation.ElementFromPoint(POINT {
                x: point.x.round() as i32,
                y: point.y.round() as i32,
            }) {
                Ok(e) => e,
                Err(_) => return Ok(None),
            };
            let rect = el.CurrentBoundingRectangle().unwrap_or_default();
            let width = (rect.right - rect.left) as f64;
            let height = (rect.bottom - rect.top) as f64;
            if width < 1.0 || height < 1.0 {
                return Ok(None);
            }
            let name = el.CurrentName().ok().map(|b| b.to_string()).filter(|s| !s.is_empty());
            let role = el
                .CurrentLocalizedControlType()
                .ok()
                .map(|b| b.to_string())
                .unwrap_or_else(|| "Element".into());
            let auto_id = el
                .CurrentAutomationId()
                .ok()
                .map(|b| b.to_string())
                .filter(|s| !s.is_empty());
            let pid = el.CurrentProcessId().unwrap_or(0) as u32;
            let app = Self::process_name(pid);
            let chip = friendly_role_name(&role);
            let frame = Rect {
                x: rect.left as f64,
                y: rect.top as f64,
                width,
                height,
            };
            let mut details = vec![format!("{chip}  {}×{}", width.round() as i64, height.round() as i64)];
            if let Some(n) = &name {
                details.push(n.clone());
            }
            details.push(app.clone());
            Ok(Some(PickedElement {
                frame,
                chip,
                details,
                element: NativeElement {
                    app,
                    bundle_id: None,
                    window: None,
                    role,
                    title: name,
                    value: None,
                    label: None,
                    identifier: auto_id,
                    url: None,
                    path: vec![],
                },
                window: None,
            }))
        }
    }

    fn key_focus(&self) -> KeyFocus {
        unsafe {
            let _ = CoInitializeEx(None, COINIT_MULTITHREADED);
            let Ok(automation): Result<IUIAutomation, _> =
                CoCreateInstance(&CUIAutomation, None, CLSCTX_INPROC_SERVER)
            else {
                return KeyFocus::Unknown;
            };
            let Ok(el) = automation.GetFocusedElement() else {
                return KeyFocus::Other;
            };
            if el.CurrentProcessId().unwrap_or(0) as u32 == std::process::id() {
                return KeyFocus::Tilde;
            }
            let ctrl = el.CurrentControlType().map(|c| c.0).unwrap_or(0);
            // UIA_EditControlTypeId (50004) or UIA_DocumentControlTypeId (50030)
            if ctrl == 50004 || ctrl == 50030 {
                KeyFocus::Text
            } else {
                KeyFocus::Other
            }
        }
    }

    fn forward_scroll(&self, _point: Point, delta_x: f64, delta_y: f64) -> Result<(), PlatformError> {
        unsafe {
            let mut inputs = Vec::new();
            if delta_y.abs() > 0.01 {
                inputs.push(INPUT {
                    r#type: INPUT_MOUSE,
                    Anonymous: INPUT_0 {
                        mi: MOUSEINPUT {
                            mouseData: (delta_y * 120.0) as i32 as u32,
                            dwFlags: MOUSEEVENTF_WHEEL,
                            ..Default::default()
                        },
                    },
                });
            }
            if delta_x.abs() > 0.01 {
                inputs.push(INPUT {
                    r#type: INPUT_MOUSE,
                    Anonymous: INPUT_0 {
                        mi: MOUSEINPUT {
                            mouseData: (delta_x * 120.0) as i32 as u32,
                            dwFlags: MOUSEEVENTF_HWHEEL,
                            ..Default::default()
                        },
                    },
                });
            }
            if !inputs.is_empty() {
                SendInput(&inputs, std::mem::size_of::<INPUT>() as i32);
            }
        }
        Ok(())
    }

    fn exclude_window_from_capture(&self, native_handle: usize) -> Result<(), PlatformError> {
        unsafe {
            let hwnd = HWND(native_handle as *mut _);
            SetWindowDisplayAffinity(hwnd, WDA_EXCLUDEFROMCAPTURE)
                .map_err(|e| PlatformError(format!("SetWindowDisplayAffinity failed: {e}")))
        }
    }

    fn set_window_click_through(&self, native_handle: usize, enabled: bool) -> Result<(), PlatformError> {
        unsafe {
            let hwnd = HWND(native_handle as *mut _);
            let current = GetWindowLongPtrW(hwnd, GWL_EXSTYLE);
            let mut next = current | (WS_EX_LAYERED.0 as isize) | (WS_EX_NOACTIVATE.0 as isize);
            if enabled {
                next |= WS_EX_TRANSPARENT.0 as isize;
            } else {
                next &= !(WS_EX_TRANSPARENT.0 as isize);
            }
            SetWindowLongPtrW(hwnd, GWL_EXSTYLE, next);
        }
        Ok(())
    }

    fn capture_region_png(&self, rect: Rect) -> Result<Vec<u8>, PlatformError> {
        let w = rect.width.round().max(1.0) as i32;
        let h = rect.height.round().max(1.0) as i32;
        let x = rect.x.round() as i32;
        let y = rect.y.round() as i32;
        unsafe {
            let screen_dc = GetDC(HWND::default());
            let mem_dc = CreateCompatibleDC(screen_dc);
            let bitmap = CreateCompatibleBitmap(screen_dc, w, h);
            let old = SelectObject(mem_dc, bitmap);
            let _ = BitBlt(mem_dc, 0, 0, w, h, screen_dc, x, y, SRCCOPY);
            let mut bmi = BITMAPINFO {
                bmiHeader: BITMAPINFOHEADER {
                    biSize: std::mem::size_of::<BITMAPINFOHEADER>() as u32,
                    biWidth: w,
                    biHeight: -h,
                    biPlanes: 1,
                    biBitCount: 32,
                    biCompression: BI_RGB.0,
                    ..Default::default()
                },
                ..Default::default()
            };
            let mut pixels = vec![0u8; (w * h * 4) as usize];
            GetDIBits(mem_dc, bitmap, 0, h as u32, Some(pixels.as_mut_ptr() as *mut _), &mut bmi, DIB_RGB_COLORS);
            SelectObject(mem_dc, old);
            let _ = DeleteObject(bitmap);
            let _ = DeleteDC(mem_dc);
            ReleaseDC(HWND::default(), screen_dc);
            crate::encode_bgra_png(&pixels, w as u32, h as u32)
        }
    }

    fn capture_window_png(&self, _window_id: u64, area: Rect) -> Result<Vec<u8>, PlatformError> {
        self.capture_region_png(area)
    }

    fn start_recording(
        &self,
        source: &RecordingSource,
        output_mp4: &Path,
        include_mic: bool,
    ) -> Result<u64, PlatformError> {
        let mut cmd = Command::new("ffmpeg");
        cmd.args(["-y", "-f", "gdigrab", "-framerate", "30"]);
        match source {
            RecordingSource::Window { title, .. } => {
                cmd.args(["-i", &format!("title={title}")]);
            }
            _ => {
                cmd.args(["-i", "desktop"]);
            }
        }
        if include_mic {
            cmd.args(["-f", "dshow", "-i", "audio=default"]);
        }
        cmd.args(["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p"])
            .arg(output_mp4)
            .stdin(Stdio::piped())
            .stdout(Stdio::null())
            .stderr(Stdio::null());
        let child = cmd
            .spawn()
            .map_err(|e| PlatformError(format!("failed to start Windows recorder (ffmpeg): {e}")))?;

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
