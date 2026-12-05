use serde::{Deserialize, Serialize};
use std::path::PathBuf;
use uuid::Uuid;

#[derive(Debug, Clone, Copy, Default, PartialEq, Serialize, Deserialize)]
pub struct Point {
    pub x: f64,
    pub y: f64,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Serialize, Deserialize)]
pub struct Rect {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

impl Rect {
    pub fn max_x(&self) -> f64 {
        self.x + self.width
    }

    pub fn max_y(&self) -> f64 {
        self.y + self.height
    }

    pub fn mid_x(&self) -> f64 {
        self.x + self.width / 2.0
    }

    pub fn mid_y(&self) -> f64 {
        self.y + self.height / 2.0
    }

    pub fn contains(&self, p: Point) -> bool {
        p.x >= self.x && p.x <= self.max_x() && p.y >= self.y && p.y <= self.max_y()
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct PageAnchor {
    pub url: String,
    pub selector: Option<String>,
    pub text: Option<String>,
    pub document_rect: Rect,
    pub scroller: Option<String>,
    pub scroller_offset: Option<Point>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct WebElement {
    pub url: String,
    pub title: String,
    pub tag: String,
    pub selector: String,
    pub text: String,
    pub html: String,
    pub components: Vec<String>,
    pub source: Option<String>,
    pub styles: String,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct NativeElement {
    pub app: String,
    pub bundle_id: Option<String>,
    pub window: Option<String>,
    pub role: String,
    pub title: Option<String>,
    pub value: Option<String>,
    pub label: Option<String>,
    pub identifier: Option<String>,
    pub url: Option<String>,
    pub path: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase")]
pub enum Element {
    Web(WebElement),
    Native(NativeElement),
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase")]
pub enum Target {
    Region,
    Element(Element),
    Drawing { shapes: String },
    Recording { video: PathBuf, seconds: f64, source: String },
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Annotation {
    pub id: Uuid,
    pub comment: String,
    pub target: Target,
    pub frame: Rect,
    #[serde(skip)]
    pub image: Option<Vec<u8>>,
    #[serde(skip)]
    pub context_image: Option<Vec<u8>>,
}

#[derive(Debug, Clone, Default)]
pub struct Feedback {
    pub annotations: Vec<Annotation>,
}

impl Feedback {
    /// Groups annotations on the same web page next to each other in first-seen page order.
    pub fn new(annotations: Vec<Annotation>) -> Self {
        let mut pages: Vec<String> = Vec::new();
        for ann in &annotations {
            if let Target::Element(Element::Web(web)) = &ann.target {
                if !pages.contains(&web.url) {
                    pages.push(web.url.clone());
                }
            }
        }
        let mut indexed: Vec<(usize, Annotation)> = annotations.into_iter().enumerate().collect();
        indexed.sort_by_key(|(idx, ann)| {
            let page_idx = match &ann.target {
                Target::Element(Element::Web(web)) => {
                    pages.iter().position(|u| u == &web.url).unwrap_or(0)
                }
                _ => usize::MAX,
            };
            (page_idx, *idx)
        });
        Self {
            annotations: indexed.into_iter().map(|(_, a)| a).collect(),
        }
    }
}

/// Normalizes platform accessibility roles (macOS AX*, Windows UIA, Linux AT-SPI2) to plain names.
pub fn friendly_role_name(role: &str) -> String {
    match role {
        "AXStaticText" | "Text" | "label" | "static" => "Text".into(),
        "AXButton" | "Button" | "push button" => "Button".into(),
        "AXImage" | "Image" | "image" | "icon" => "Image".into(),
        "AXLink" | "Hyperlink" | "link" => "Link".into(),
        "AXTextField" | "Edit" | "text" | "entry" => "Text field".into(),
        "AXTextArea" | "Document" | "document web" => "Text area".into(),
        "AXCheckBox" | "CheckBox" | "check box" => "Checkbox".into(),
        "AXRadioButton" | "RadioButton" | "radio button" => "Radio button".into(),
        "AXComboBox" | "ComboBox" | "combo box" => "Combo box".into(),
        "AXSlider" | "Slider" | "slider" => "Slider".into(),
        "AXTabGroup" | "Tab" | "page tab list" => "Tabs".into(),
        "AXTable" | "Table" | "table" => "Table".into(),
        "AXList" | "List" | "list" => "List".into(),
        "AXToolbar" | "ToolBar" | "tool bar" => "Toolbar".into(),
        "AXWindow" | "Window" | "frame" | "window" => "Window".into(),
        "AXHeading" | "heading" => "Heading".into(),
        "AXMenuItem" | "MenuItem" | "menu item" => "Menu item".into(),
        "AXGroup" | "Group" | "Pane" | "panel" | "grouping" => "Group".into(),
        other => other.strip_prefix("AX").unwrap_or(other).to_string(),
    }
}
