use crate::report::{create_private_dir, write_private};
use crate::skill::{tilde_command_toml, tilde_skill_markdown};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::fs;
use std::io;
use std::path::{Path, PathBuf};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum Harness {
    ClaudeCode,
    Codex,
    Cursor,
    Vscode,
    Gemini,
    Windsurf,
}

impl Harness {
    pub const ALL: &'static [Harness] = &[
        Harness::ClaudeCode,
        Harness::Codex,
        Harness::Cursor,
        Harness::Vscode,
        Harness::Gemini,
        Harness::Windsurf,
    ];

    pub fn display_name(self) -> &'static str {
        match self {
            Harness::ClaudeCode => "Claude Code",
            Harness::Codex => "Codex",
            Harness::Cursor => "Cursor",
            Harness::Vscode => "VS Code",
            Harness::Gemini => "Gemini CLI",
            Harness::Windsurf => "Windsurf (Devin)",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TargetOs {
    Macos,
    Linux,
    Windows,
}

impl TargetOs {
    pub fn current() -> Self {
        if cfg!(target_os = "windows") {
            Self::Windows
        } else if cfg!(target_os = "macos") {
            Self::Macos
        } else {
            Self::Linux
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum InstallStatus {
    Installed,
    NotInstalled,
    NotFound,
    Failed(String),
}

#[derive(Debug, Clone)]
pub struct InstallConfig {
    pub home: PathBuf,
    pub appdata: Option<PathBuf>,
    pub mcp_url: String,
    pub bearer_token: String,
    pub os: TargetOs,
}

impl InstallConfig {
    pub fn mcp_config_path(&self, harness: Harness) -> PathBuf {
        match harness {
            Harness::ClaudeCode => self.home.join(".claude.json"),
            Harness::Codex => self.home.join(".codex").join("config.toml"),
            Harness::Cursor => self.home.join(".cursor").join("mcp.json"),
            Harness::Vscode => match self.os {
                TargetOs::Macos => self.home.join("Library/Application Support/Code/User/mcp.json"),
                TargetOs::Linux => self.home.join(".config/Code/User/mcp.json"),
                TargetOs::Windows => self
                    .appdata
                    .clone()
                    .unwrap_or_else(|| self.home.join("AppData/Roaming"))
                    .join("Code/User/mcp.json"),
            },
            Harness::Gemini => self.home.join(".gemini/settings.json"),
            Harness::Windsurf => self.home.join(".codeium/windsurf/mcp_config.json"),
        }
    }

    pub fn skill_file_path(&self, harness: Harness) -> PathBuf {
        match harness {
            Harness::ClaudeCode => self.home.join(".claude/skills/tilde/SKILL.md"),
            Harness::Codex => self.home.join(".codex/skills/tilde/SKILL.md"),
            Harness::Cursor => self.home.join(".cursor/skills/tilde/SKILL.md"),
            Harness::Vscode => self.home.join(".copilot/skills/tilde/SKILL.md"),
            Harness::Gemini => self.home.join(".gemini/commands/tilde.toml"),
            Harness::Windsurf => self.home.join(".codeium/windsurf/skills/tilde/SKILL.md"),
        }
    }
}

pub fn status(config: &InstallConfig, harness: Harness) -> InstallStatus {
    let path = config.mcp_config_path(harness);
    if !path.exists() {
        let parent_exists = path.parent().map(Path::exists).unwrap_or(false);
        return if parent_exists {
            InstallStatus::NotInstalled
        } else {
            InstallStatus::NotFound
        };
    }
    let Ok(text) = fs::read_to_string(&path) else {
        return InstallStatus::Failed("Cannot read config file".into());
    };
    if harness == Harness::Codex {
        return if text.contains("[mcp_servers.tilde]") && text.contains(&config.mcp_url) {
            InstallStatus::Installed
        } else {
            InstallStatus::NotInstalled
        };
    }
    let Ok(json) = serde_json::from_str::<Value>(&text) else {
        return InstallStatus::Failed("Invalid JSON".into());
    };
    let servers_key = if harness == Harness::Vscode { "servers" } else { "mcpServers" };
    let has_entry = json
        .get(servers_key)
        .and_then(|s| s.get("tilde"))
        .and_then(|e| e.get("url").or_else(|| e.get("serverUrl")))
        .and_then(Value::as_str)
        == Some(config.mcp_url.as_str());
    if has_entry {
        InstallStatus::Installed
    } else {
        InstallStatus::NotInstalled
    }
}

pub fn install(config: &InstallConfig, harness: Harness) -> io::Result<()> {
    let path = config.mcp_config_path(harness);
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent)?;
    }

    if harness == Harness::Codex {
        let mut text = fs::read_to_string(&path).unwrap_or_default();
        text = remove_toml_section(&text, "[mcp_servers.tilde]");
        if !text.is_empty() && !text.ends_with('\n') {
            text.push('\n');
        }
        text.push_str(&format!(
            "\n[mcp_servers.tilde]\nurl = \"{}\"\nhttp_headers = {{ Authorization = \"Bearer {}\" }}\n",
            config.mcp_url, config.bearer_token
        ));
        write_private(&path, text.as_bytes())?;
    } else {
        let mut root: Value = fs::read_to_string(&path)
            .ok()
            .and_then(|s| serde_json::from_str(&s).ok())
            .unwrap_or_else(|| json!({}));
        let servers_key = if harness == Harness::Vscode { "servers" } else { "mcpServers" };
        let url_key = if harness == Harness::Windsurf { "serverUrl" } else { "url" };
        let entry = json!({
            "type": "http",
            url_key: config.mcp_url,
            "headers": {
                "Authorization": format!("Bearer {}", config.bearer_token)
            }
        });
        if !root.is_object() {
            root = json!({});
        }
        let obj = root.as_object_mut().unwrap();
        if !obj.get(servers_key).map(Value::is_object).unwrap_or(false) {
            obj.insert(servers_key.into(), json!({}));
        }
        obj.get_mut(servers_key)
            .unwrap()
            .as_object_mut()
            .unwrap()
            .insert("tilde".into(), entry);
        let formatted = serde_json::to_string_pretty(&root).unwrap() + "\n";
        write_private(&path, formatted.as_bytes())?;
    }

    let skill_path = config.skill_file_path(harness);
    if let Some(parent) = skill_path.parent() {
        create_private_dir(parent)?;
    }
    let content = if harness == Harness::Gemini {
        tilde_command_toml("v1")
    } else {
        tilde_skill_markdown("tilde", "v1")
    };
    fs::write(&skill_path, content)?;
    Ok(())
}

pub fn uninstall(config: &InstallConfig, harness: Harness) -> io::Result<()> {
    let path = config.mcp_config_path(harness);
    if path.exists() {
        let text = fs::read_to_string(&path)?;
        if harness == Harness::Codex {
            let updated = remove_toml_section(&text, "[mcp_servers.tilde]");
            write_private(&path, updated.as_bytes())?;
        } else if let Ok(mut root) = serde_json::from_str::<Value>(&text) {
            let servers_key = if harness == Harness::Vscode { "servers" } else { "mcpServers" };
            if let Some(servers) = root.get_mut(servers_key).and_then(Value::as_object_mut) {
                servers.remove("tilde");
            }
            let formatted = serde_json::to_string_pretty(&root).unwrap() + "\n";
            write_private(&path, formatted.as_bytes())?;
        }
    }
    let skill_path = config.skill_file_path(harness);
    if skill_path.exists() {
        let _ = fs::remove_file(&skill_path);
    }
    Ok(())
}

fn remove_toml_section(text: &str, header: &str) -> String {
    let mut out = Vec::new();
    let mut skipping = false;
    for line in text.lines() {
        let trimmed = line.trim();
        if trimmed == header {
            skipping = true;
            continue;
        }
        if skipping && trimmed.starts_with('[') {
            skipping = false;
        }
        if !skipping {
            out.push(line);
        }
    }
    out.join("\n")
}
