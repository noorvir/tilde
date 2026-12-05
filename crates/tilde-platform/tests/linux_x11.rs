#![cfg(target_os = "linux")]

use std::process::Command;
use std::thread;
use std::time::Duration;
use tilde_core::feedback::{Point, Rect};
use tilde_core::report::png_dimensions;
use tilde_platform::linux::LinuxBackend;
use tilde_platform::types::RecordingSource;
use tilde_platform::PlatformBackend;
use x11rb::connection::Connection;
use x11rb::protocol::xproto::{
    AtomEnum, ConnectionExt, CreateWindowAux, PropMode, WindowClass,
};
use x11rb::wrapper::ConnectionExt as _;

fn has_x11_display() -> bool {
    std::env::var("DISPLAY")
        .map(|v| !v.is_empty())
        .unwrap_or(false)
}

#[test]
fn linux_x11_backend_lists_picks_captures_and_records_live_display() {
    if !has_x11_display() {
        eprintln!("skipping live X11 test because DISPLAY is unset");
        return;
    }

    let (conn, screen_num) = x11rb::connect(None).expect("connect to X11");
    let screen = &conn.setup().roots[screen_num];

    // Map a solid teal (#20A090) fixture window at (120, 140), size 320x220.
    let win = conn.generate_id().expect("alloc window id");
    let aux = CreateWindowAux::new()
        .background_pixel(0x0020_a090)
        .override_redirect(1);
    conn.create_window(
        screen.root_depth,
        win,
        screen.root,
        120,
        140,
        320,
        220,
        0,
        WindowClass::INPUT_OUTPUT,
        0,
        &aux,
    )
    .expect("create fixture window");

    let title = b"Tilde X11 Fixture";
    conn.change_property8(
        PropMode::REPLACE,
        win,
        AtomEnum::WM_NAME,
        AtomEnum::STRING,
        title,
    )
    .expect("set WM_NAME");
    conn.map_window(win).expect("map fixture window");
    conn.flush().expect("flush X11");
    thread::sleep(Duration::from_millis(120));

    let backend = LinuxBackend::new();

    let displays = backend.list_displays().expect("list displays");
    assert!(!displays.is_empty());
    assert!(displays[0].frame.width >= 320.0);
    assert!(displays[0].frame.height >= 220.0);

    let windows = backend.list_windows().expect("list windows");
    let fixture = windows
        .iter()
        .find(|w| w.id == win as u64)
        .expect("fixture window should appear in list_windows");
    assert_eq!(fixture.title.as_deref(), Some("Tilde X11 Fixture"));
    assert_eq!(fixture.frame.width, 320.0);
    assert_eq!(fixture.frame.height, 220.0);

    let picked = backend
        .pick_element(Point { x: 240.0, y: 220.0 })
        .expect("pick element")
        .expect("fixture window should be picked");
    assert_eq!(picked.chip, "window");
    assert_eq!(picked.element.title.as_deref(), Some("Tilde X11 Fixture"));

    let png_bytes = backend
        .capture_region_png(Rect {
            x: 130.0,
            y: 150.0,
            width: 80.0,
            height: 60.0,
        })
        .expect("capture region png");
    let (w, h) = png_dimensions(&png_bytes).expect("valid PNG header");
    assert_eq!((w, h), (80, 60));

    let decoder = png::Decoder::new(png_bytes.as_slice());
    let mut reader = decoder.read_info().expect("decode PNG");
    let mut rgba = vec![0u8; reader.output_buffer_size()];
    let info = reader.next_frame(&mut rgba).expect("read PNG frame");
    let bytes = &rgba[..info.buffer_size()];
    let teal_pixels = bytes
        .chunks_exact(4)
        .filter(|px| px[0] == 0x20 && px[1] == 0xa0 && px[2] == 0x90)
        .count();
    assert!(
        teal_pixels > 1000,
        "expected captured region to contain fixture teal pixels, found {teal_pixels}"
    );

    backend
        .set_window_click_through(win as usize, true)
        .expect("enable XShape click-through");
    backend
        .set_window_click_through(win as usize, false)
        .expect("disable XShape click-through");
    backend
        .forward_scroll(Point { x: 240.0, y: 220.0 }, 0.0, -1.0)
        .expect("forward scroll via XTest");

    if Command::new("ffmpeg").arg("-version").output().is_ok() {
        let tmp = std::env::temp_dir().join(format!("tilde-x11-test-{}.mp4", std::process::id()));
        let rec_id = backend
            .start_recording(
                &RecordingSource::Window {
                    window_id: win as u64,
                    title: "Tilde X11 Fixture".into(),
                },
                &tmp,
                false,
            )
            .expect("start ffmpeg x11grab recording");
        thread::sleep(Duration::from_millis(800));
        let clip = backend.stop_recording(rec_id).expect("stop recording");
        assert!(clip.video.exists(), "recorded mp4 should exist");
        let size = std::fs::metadata(&clip.video).expect("mp4 metadata").len();
        assert!(size > 512, "recorded mp4 should contain video frames, got {size} bytes");
        assert!(clip.poster_png.is_some(), "recording should capture poster PNG");
        let _ = std::fs::remove_file(&clip.video);
    }

    let _ = conn.destroy_window(win);
    let _ = conn.flush();
}
