//! Persistent user settings for NX18 Builder for Windows (`%APPDATA%\NX18\Builder\settings.json`).
//! Security rule: never log or display the contents of `prod.keys` or its full path in logs.

use serde::{Deserialize, Serialize};
use std::fs;
use std::path::PathBuf;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct BuilderSettings {
    #[serde(default)]
    pub prod_keys_path: Option<String>,
    #[serde(default)]
    pub last_output_dir: Option<String>,
    #[serde(default = "default_true")]
    pub default_compress_zstd: bool,
    #[serde(default = "default_true")]
    pub default_playable_mode: bool,
}

fn default_true() -> bool {
    true
}

impl Default for BuilderSettings {
    fn default() -> Self {
        Self {
            prod_keys_path: None,
            last_output_dir: None,
            default_compress_zstd: true,
            default_playable_mode: true,
        }
    }
}

impl BuilderSettings {
    pub fn settings_path() -> Option<PathBuf> {
        let base = std::env::var_os("APPDATA")
            .or_else(|| std::env::var_os("XDG_CONFIG_HOME"))
            .map(PathBuf::from)?;
        Some(base.join("NX18").join("Builder").join("settings.json"))
    }

    pub fn load() -> Self {
        let Some(p) = Self::settings_path() else {
            return Self::default();
        };
        let Ok(text) = fs::read_to_string(&p) else {
            return Self::default();
        };
        serde_json::from_str(&text).unwrap_or_default()
    }

    pub fn save(&self) {
        let Some(p) = Self::settings_path() else {
            return;
        };
        if let Some(parent) = p.parent() {
            let _ = fs::create_dir_all(parent);
        }
        if let Ok(json) = serde_json::to_string_pretty(self) {
            let _ = fs::write(&p, json);
        }
    }

    pub fn valid_keys_path(&self) -> Option<PathBuf> {
        let raw = self.prod_keys_path.as_deref()?.trim();
        if raw.is_empty() {
            return None;
        }
        let p = PathBuf::from(raw);
        if p.is_file() {
            Some(p)
        } else {
            None
        }
    }
}
