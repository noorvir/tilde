use crate::feedback::{Annotation, Element, Feedback, Rect, Target, friendly_role_name};
use chrono::Local;
use std::collections::HashSet;
use std::fs;
use std::io;
use std::path::{Path, PathBuf};

pub fn close_up_label(number: usize) -> String {
    format!("Annotation {number} close-up (primary)")
}

pub fn context_label(number: usize) -> String {
    format!("Annotation {number} context (secondary, only to see where the target sits)")
}

pub fn image_name(number: usize) -> String {
    format!("annotation-{number}.png")
}

pub fn context_image_name(number: usize) -> String {
    format!("annotation-{number}-context.png")
}

pub fn video_name(number: usize) -> String {
    format!("annotation-{number}.mp4")
}

pub fn clip_length(seconds: f64) -> String {
    let total = seconds.round().max(0.0) as u64;
    format!("{}:{:02}", total / 60, total % 60)
}

pub fn is_report_id(name: &str) -> bool {
    let bytes = name.as_bytes();
    if bytes.len() != 28 {
        return false;
    }
    let digit = |i: usize| bytes[i].is_ascii_digit();
    let hex = |i: usize| bytes[i].is_ascii_digit() || (b'a'..=b'f').contains(&bytes[i]);
    digit(0) && digit(1) && digit(2) && digit(3)
        && bytes[4] == b'-'
        && digit(5) && digit(6)
        && bytes[7] == b'-'
        && digit(8) && digit(9)
        && bytes[10] == b'_'
        && digit(11) && digit(12)
        && bytes[13] == b'-'
        && digit(14) && digit(15)
        && bytes[16] == b'-'
        && digit(17) && digit(18)
        && bytes[19] == b'_'
        && (20..28).all(hex)
}

pub fn default_inbox_root() -> PathBuf {
    if let Ok(path) = std::env::var("TILDE_INBOX") {
        if !path.is_empty() {
            return PathBuf::from(path);
        }
    }
    home_dir().join(".tilde").join("inbox")
}

pub fn home_dir() -> PathBuf {
    if let Ok(h) = std::env::var("HOME") {
        if !h.is_empty() {
            return PathBuf::from(h);
        }
    }
    if let Ok(h) = std::env::var("USERPROFILE") {
        if !h.is_empty() {
            return PathBuf::from(h);
        }
    }
    PathBuf::from(".")
}

pub fn report_text(feedback: &Feedback, folder: Option<&Path>, link_folder: Option<&str>) -> String {
    let mut lines = vec![
        format!("# Visual feedback ({} annotations)", feedback.annotations.len()),
        String::new(),
    ];
    let image_prefix = link_folder.map(|f| format!("{f}/")).unwrap_or_default();

    if let Some(place) = link_folder.map(String::from).or_else(|| folder.map(|p| p.display().to_string())) {
        lines.push(format!("Saved to: {place}"));
    }
    lines.push("Screenshots: each annotation has a close-up of the target (primary) and, when captured, a smaller context image of its surroundings with the target outlined in blue. Use the context image only when you need to know where the target sits. Frames are screen coordinates.".into());

    let pages: HashSet<&str> = feedback.annotations.iter().filter_map(page_url).collect();
    let mut last_page: Option<&str> = None;

    for (idx, ann) in feedback.annotations.iter().enumerate() {
        let number = idx + 1;
        if pages.len() > 1 {
            if let Some(page) = page_url(ann) {
                if last_page != Some(page) {
                    lines.push(String::new());
                    lines.push(format!("# Page: {page}"));
                    last_page = Some(page);
                }
            }
        }
        lines.push(String::new());
        lines.push(format!("## {number}. {}", heading(&ann.target)));
        lines.push(String::new());
        for line in ann.comment.lines() {
            lines.push(format!("> {line}"));
        }
        if ann.comment.is_empty() {
            lines.push("> ".into());
        }
        lines.push(String::new());
        lines.extend(details(&ann.target));
        lines.push(format!("- Frame: {}", frame_text(ann.frame)));

        if let Some(image) = &ann.image {
            lines.push(String::new());
            lines.push(format!("{}, {}:", close_up_label(number), size_text(image)));
            lines.push(format!("![annotation {number}]({image_prefix}{})", image_name(number)));
        }
        if let Some(context) = &ann.context_image {
            lines.push(String::new());
            lines.push(format!("{}, {}:", context_label(number), size_text(context)));
            lines.push(format!("![annotation {number} in context]({image_prefix}{})", context_image_name(number)));
        }
        if let Target::Recording { .. } = &ann.target {
            lines.push(String::new());
            lines.push(format!("Video: [{0}]({image_prefix}{0})", video_name(number)));
        }
        if let Target::Element(Element::Web(web)) = &ann.target {
            if !web.html.is_empty() {
                lines.push(String::new());
                lines.push("```html".into());
                lines.push(web.html.clone());
                lines.push("```".into());
            }
        }
    }

    format!("{}\n", lines.join("\n"))
}

pub fn save_to_inbox(feedback: &Feedback, session_id: &str, node: Option<&str>, root: &Path) -> io::Result<PathBuf> {
    let stamp = Local::now().format("%Y-%m-%d_%H-%M-%S").to_string();
    let folder = root.join(format!("{stamp}_{session_id}"));
    create_private_dir(root)?;
    create_private_dir(&folder)?;

    for (idx, ann) in feedback.annotations.iter().enumerate() {
        let n = idx + 1;
        if let Some(img) = &ann.image {
            write_private(&folder.join(image_name(n)), img)?;
        }
        if let Some(ctx) = &ann.context_image {
            write_private(&folder.join(context_image_name(n)), ctx)?;
        }
        if let Target::Recording { video, .. } = &ann.target {
            let dest = folder.join(video_name(n));
            if fs::hard_link(video, &dest).is_err() && video.exists() {
                fs::copy(video, &dest)?;
            }
        }
    }
    if let Some(n) = node {
        write_private(&folder.join(".node"), n.as_bytes())?;
    }

    let text = report_text(feedback, Some(&folder), None);
    write_private(&folder.join("feedback.md"), text.as_bytes())?;
    Ok(folder)
}

pub fn recent_inbox_folders(root: &Path, limit: usize) -> Vec<PathBuf> {
    let Ok(entries) = fs::read_dir(root) else {
        return Vec::new();
    };
    let mut folders: Vec<PathBuf> = entries
        .filter_map(|e| e.ok().map(|e| e.path()))
        .filter(|p| p.join("feedback.md").is_file())
        .collect();
    folders.sort_by(|a, b| b.file_name().cmp(&a.file_name()));
    folders.truncate(limit);
    folders
}

pub fn report_node(folder: &Path) -> Option<String> {
    fs::read_to_string(folder.join(".node")).ok()
}

pub fn inbox_image_names(folder: &Path) -> Vec<String> {
    let Ok(entries) = fs::read_dir(folder) else {
        return Vec::new();
    };
    let files: HashSet<String> = entries
        .filter_map(|e| e.ok())
        .filter_map(|e| e.file_name().into_string().ok())
        .collect();
    let mut numbers: Vec<usize> = files
        .iter()
        .filter_map(|name| {
            let rest = name.strip_prefix("annotation-")?;
            let digits = rest
                .strip_suffix("-context.png")
                .or_else(|| rest.strip_suffix(".png"))?;
            digits.parse::<usize>().ok()
        })
        .collect();
    numbers.sort_unstable();
    numbers.dedup();
    let mut out = Vec::new();
    for n in numbers {
        let primary = image_name(n);
        if files.contains(&primary) {
            out.push(primary);
        }
        let ctx = context_image_name(n);
        if files.contains(&ctx) {
            out.push(ctx);
        }
    }
    out
}

fn page_url(ann: &Annotation) -> Option<&str> {
    match &ann.target {
        Target::Element(Element::Web(w)) => Some(w.url.as_str()),
        Target::Element(Element::Native(n)) => n.url.as_deref(),
        _ => None,
    }
}

fn heading(target: &Target) -> String {
    match target {
        Target::Region => "Screen region".into(),
        Target::Drawing { .. } => "Drawing on the screen".into(),
        Target::Recording { .. } => "Screen recording".into(),
        Target::Element(Element::Web(w)) => format!("Web element on {}", w.url),
        Target::Element(Element::Native(n)) => match &n.bundle_id {
            Some(bid) => format!("Element in {} ({bid})", n.app),
            None => format!("Element in {}", n.app),
        },
    }
}

fn details(target: &Target) -> Vec<String> {
    match target {
        Target::Region => vec![],
        Target::Drawing { shapes } => vec![format!(
            "- Shapes, in points from the `origin` (the top left of the window, or of the screen): `{shapes}`"
        )],
        Target::Recording { seconds, source, .. } => vec![
            format!("- Recorded: {source}"),
            format!("- Length: {}", clip_length(*seconds)),
        ],
        Target::Element(Element::Web(w)) => {
            let mut out = vec![
                format!("- URL: {}", w.url),
                format!("- Selector: `{}`", w.selector),
                format!("- Tag: `<{}>`", w.tag),
            ];
            if !w.text.is_empty() {
                out.push(format!("- Text: \"{}\"", w.text));
            }
            if !w.components.is_empty() {
                out.push(format!("- Components: `{}`", w.components.join(" > ")));
            }
            if let Some(src) = &w.source {
                out.push(format!("- Source: `{src}`"));
            }
            out
        }
        Target::Element(Element::Native(n)) => {
            let mut out = vec![format!("- Role: {}", friendly_role_name(&n.role))];
            if let Some(win) = &n.window {
                out.push(format!("- Window: {win}"));
            }
            if let Some(title) = &n.title {
                out.push(format!("- Title: \"{title}\""));
            }
            if let Some(label) = &n.label {
                out.push(format!("- Label: \"{label}\""));
            }
            if let Some(id) = &n.identifier {
                out.push(format!("- Identifier: `{id}`"));
            }
            if !n.path.is_empty() {
                out.push(format!("- Path: `{}`", n.path.join(" > ")));
            }
            out
        }
    }
}

fn frame_text(r: Rect) -> String {
    format!("x={}, y={}, {}×{}", r.x.round() as i64, r.y.round() as i64, r.width.round() as i64, r.height.round() as i64)
}

pub fn png_dimensions(png: &[u8]) -> Option<(u32, u32)> {
    if png.len() >= 24 && &png[0..8] == b"\x89PNG\r\n\x1a\n" {
        let w = u32::from_be_bytes([png[16], png[17], png[18], png[19]]);
        let h = u32::from_be_bytes([png[20], png[21], png[22], png[23]]);
        return Some((w, h));
    }
    None
}

fn size_text(png: &[u8]) -> String {
    if let Some((w, h)) = png_dimensions(png) {
        return format!("{w}×{h} px");
    }
    format!("{} bytes", png.len())
}

pub fn create_private_dir(dir: &Path) -> io::Result<()> {
    fs::create_dir_all(dir)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = fs::set_permissions(dir, fs::Permissions::from_mode(0o700));
    }
    Ok(())
}

pub fn write_private(path: &Path, data: &[u8]) -> io::Result<()> {
    fs::write(path, data)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = fs::set_permissions(path, fs::Permissions::from_mode(0o600));
    }
    Ok(())
}
