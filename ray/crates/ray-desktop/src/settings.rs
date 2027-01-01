//! Persistent user settings for NX18 Ray Desktop (Windows `%APPDATA%\NX18\Ray\settings.json`,
//! Linux `$XDG_CONFIG_HOME/NX18/Ray/settings.json`).
//! Never log or display `prod.keys` contents or secret tokens.

use nx18_ray_core::social::DEFAULT_RELAY_URL;
use serde::{Deserialize, Serialize};
use std::fs;
use std::path::PathBuf;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RaySettings {
    #[serde(default)]
    pub prod_keys_path: Option<String>,
    #[serde(default)]
    pub last_output_dir: Option<String>,
    #[serde(default = "default_true")]
    pub default_compress_zstd: bool,
    #[serde(default = "default_true")]
    pub default_playable_mode: bool,
    #[serde(default = "default_relay")]
    pub social_relay_url: String,
    #[serde(default = "default_codec")]
    pub preferred_stream_codec: String,
    #[serde(default = "default_bitrate")]
    pub stream_bitrate_kbps: u32,
    #[serde(default = "default_60")]
    pub stream_fps: u16,
    #[serde(default)]
    pub stream_720p: bool,
    #[serde(default)]
    pub stream_hdr: bool,
    #[serde(default = "default_true")]
    pub stream_mute_mac_audio: bool,
    #[serde(default = "default_post_fx")]
    pub stream_post_fx: String,
    #[serde(default)]
    pub ui_scale: f32,
}

fn default_true() -> bool { true }
fn default_relay() -> String { DEFAULT_RELAY_URL.to_string() }
fn default_codec() -> String { "auto".to_string() }
fn default_post_fx() -> String { "off".to_string() }
fn default_bitrate() -> u32 { 25000 }
fn default_60() -> u16 { 60 }

impl Default for RaySettings {
    fn default() -> Self {
        Self {
            prod_keys_path: None,
            last_output_dir: None,
            default_compress_zstd: true,
            default_playable_mode: true,
            social_relay_url: default_relay(),
            preferred_stream_codec: default_codec(),
            stream_bitrate_kbps: default_bitrate(),
            stream_fps: default_60(),
            stream_720p: false,
            stream_hdr: false,
            stream_mute_mac_audio: true,
            stream_post_fx: default_post_fx(),
            ui_scale: 0.0,
        }
    }
}

impl RaySettings {
    pub fn data_dir() -> PathBuf {
        let base = std::env::var_os("APPDATA")
            .or_else(|| std::env::var_os("XDG_CONFIG_HOME"))
            .or_else(|| std::env::var_os("HOME").map(|h| PathBuf::from(h).join(".config").into_os_string()))
            .map(PathBuf::from)
            .unwrap_or_else(|| PathBuf::from("."));
        base.join("NX18").join("Ray")
    }

    pub fn settings_path() -> PathBuf {
        Self::data_dir().join("settings.json")
    }

    pub fn load() -> Self {
        let p = Self::settings_path();
        if let Ok(text) = fs::read_to_string(&p) {
            if let Ok(s) = serde_json::from_str(&text) {
                return s;
            }
        }
        // Migrate legacy Builder settings on first Ray launch if present.
        let legacy = Self::data_dir().parent().map(|par| par.join("Builder").join("settings.json"));
        if let Some(lp) = legacy {
            if let Ok(text) = fs::read_to_string(lp) {
                if let Ok(mut s) = serde_json::from_str::<Self>(&text) {
                    if s.social_relay_url.is_empty() {
                        s.social_relay_url = default_relay();
                    }
                    s.save();
                    return s;
                }
            }
        }
        Self::default()
    }

    pub fn save(&self) {
        let dir = Self::data_dir();
        let _ = fs::create_dir_all(&dir);
        if let Ok(json) = serde_json::to_string_pretty(self) {
            let tmp = dir.join(".settings.json.tmp");
            let dst = Self::settings_path();
            if fs::write(&tmp, json).is_ok() && fs::rename(&tmp, &dst).is_ok() {
                #[cfg(unix)]
                {
                    use std::os::unix::fs::PermissionsExt;
                    let _ = fs::set_permissions(&dst, fs::Permissions::from_mode(0o600));
                }
            }
        }
    }

    pub fn valid_keys_path(&self) -> Option<PathBuf> {
        let raw = self.prod_keys_path.as_deref()?.trim();
        if raw.is_empty() {
            return None;
        }
        let p = PathBuf::from(raw);
        if p.is_file() { Some(p) } else { None }
    }
}
