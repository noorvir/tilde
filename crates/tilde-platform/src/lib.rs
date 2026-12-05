pub mod types;

#[cfg(target_os = "windows")]
pub mod windows;
#[cfg(target_os = "linux")]
pub mod linux;
#[cfg(not(any(target_os = "windows", target_os = "linux")))]
pub mod stub;

use std::path::Path;
use tilde_core::feedback::{Point, Rect};
use types::{
    DisplayInfo, KeyFocus, PickedElement, PlatformCapabilities, RecordedClip, RecordingSource,
    WindowInfo,
};

#[derive(Debug, Clone)]
pub struct PlatformError(pub String);

impl std::fmt::Display for PlatformError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.0)
    }
}

impl std::error::Error for PlatformError {}

/// Native OS operations implemented per platform (Win32/UIA/WGC on Windows, X11/Wayland/AT-SPI2/PipeWire on Linux).
pub trait PlatformBackend: Send + Sync {
    fn capabilities(&self) -> PlatformCapabilities;
    fn list_displays(&self) -> Result<Vec<DisplayInfo>, PlatformError>;
    fn list_windows(&self) -> Result<Vec<WindowInfo>, PlatformError>;
    fn pick_element(&self, point: Point) -> Result<Option<PickedElement>, PlatformError>;
    fn key_focus(&self) -> KeyFocus;
    fn forward_scroll(&self, point: Point, delta_x: f64, delta_y: f64) -> Result<(), PlatformError>;
    fn exclude_window_from_capture(&self, native_handle: usize) -> Result<(), PlatformError>;
    fn set_window_click_through(&self, native_handle: usize, enabled: bool) -> Result<(), PlatformError>;
    fn capture_region_png(&self, rect: Rect) -> Result<Vec<u8>, PlatformError>;
    fn capture_window_png(&self, window_id: u64, area: Rect) -> Result<Vec<u8>, PlatformError>;
    fn start_recording(
        &self,
        source: &RecordingSource,
        output_mp4: &Path,
        include_mic: bool,
    ) -> Result<u64, PlatformError>;
    fn stop_recording(&self, recording_id: u64) -> Result<RecordedClip, PlatformError>;
    fn list_wired_phones(&self) -> Result<Vec<RecordingSource>, PlatformError>;
}

pub fn create_backend() -> Box<dyn PlatformBackend> {
    #[cfg(target_os = "windows")]
    {
        Box::new(windows::WindowsBackend::new())
    }
    #[cfg(target_os = "linux")]
    {
        Box::new(linux::LinuxBackend::new())
    }
    #[cfg(not(any(target_os = "windows", target_os = "linux")))]
    {
        Box::new(stub::StubBackend::new())
    }
}

/// Encodes BGRA32 pixel data (top-down row order) into a valid RGBA PNG buffer.
pub fn encode_bgra_png(bgra: &[u8], width: u32, height: u32) -> Result<Vec<u8>, PlatformError> {
    let expected = (width as usize)
        .checked_mul(height as usize)
        .and_then(|px| px.checked_mul(4))
        .ok_or_else(|| PlatformError("image dimensions overflow".into()))?;
    if bgra.len() < expected {
        return Err(PlatformError(format!(
            "BGRA buffer too small: got {}, need {expected}",
            bgra.len()
        )));
    }
    let mut rgba = Vec::with_capacity(expected);
    for px in bgra[..expected].chunks_exact(4) {
        rgba.extend_from_slice(&[px[2], px[1], px[0], 255]);
    }
    let mut out = Vec::new();
    {
        let mut encoder = png::Encoder::new(&mut out, width, height);
        encoder.set_color(png::ColorType::Rgba);
        encoder.set_depth(png::BitDepth::Eight);
        let mut writer = encoder
            .write_header()
            .map_err(|e| PlatformError(format!("PNG header write failed: {e}")))?;
        writer
            .write_image_data(&rgba)
            .map_err(|e| PlatformError(format!("PNG encode failed: {e}")))?;
    }
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn encode_bgra_png_produces_valid_png_header() {
        // 2x2 BGRA pixels
        let bgra = vec![
            10, 20, 30, 255, 40, 50, 60, 255,
            70, 80, 90, 255, 100, 110, 120, 255,
        ];
        let png_bytes = encode_bgra_png(&bgra, 2, 2).expect("encode png");
        assert_eq!(&png_bytes[..8], b"\x89PNG\r\n\x1a\n");
        let (w, h) = tilde_core::report::png_dimensions(&png_bytes).expect("parse IHDR");
        assert_eq!((w, h), (2, 2));
    }
}
