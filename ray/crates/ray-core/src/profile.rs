//! NX18 Profile (`name.txt`, `picture.jpg`, `profile.stamp`), GW21 validation,
//! and Linked-Mac / Standalone identity synchronization.

use anyhow::{bail, Result};
use base64::engine::general_purpose::STANDARD as B64;
use base64::Engine;
use serde::{Deserialize, Serialize};
use std::fs;
use std::path::{Path, PathBuf};

pub const MAX_NAME_CHARS: usize = 10;
pub const MAX_NAME_UTF8_BYTES: usize = 32;
pub const NAME_REFUSAL: &str = "Letters, digits, spaces and - ' . _ only, up to 10 characters.";

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct Nx18Profile {
    pub name: String,
    pub picture_base64: Option<String>,
    pub stamp_generation: u64,
    pub stamp_device: String,
    pub linked_to_mac: bool,
    pub linked_mac_name: Option<String>,
}

impl Default for Nx18Profile {
    fn default() -> Self {
        Self {
            name: "Player".to_string(),
            picture_base64: None,
            stamp_generation: 0,
            stamp_device: uuid::Uuid::new_v4().to_string().to_uppercase(),
            linked_to_mac: false,
            linked_mac_name: None,
        }
    }
}

/// Validates and trims a GW21 NX18 profile nickname (1–10 chars, <= 32 UTF-8 bytes).
/// Returns `Ok("")` for empty input (caller displays `"Player"`), or `Err` on invalid chars.
pub fn clean_profile_name(raw: &str) -> Result<String> {
    let t = raw.trim();
    if t.is_empty() {
        return Ok(String::new());
    }
    if t.chars().count() > MAX_NAME_CHARS || t.len() > MAX_NAME_UTF8_BYTES {
        bail!(NAME_REFUSAL);
    }
    for ch in t.chars() {
        let ok = ch.is_alphanumeric()
            || matches!(ch, ' ' | '-' | '\'' | '.' | '_')
            || is_combining_mark(ch);
        if !ok {
            bail!(NAME_REFUSAL);
        }
    }
    Ok(t.to_string())
}

fn is_combining_mark(ch: char) -> bool {
    let cp = ch as u32;
    (0x0300..=0x036F).contains(&cp)
        || (0x1AB0..=0x1AFF).contains(&cp)
        || (0x1DC0..=0x1DFF).contains(&cp)
        || (0x20D0..=0x20FF).contains(&cp)
        || (0xFE20..=0xFE2F).contains(&cp)
}

pub fn parse_stamp(line: &str) -> Option<(u64, String)> {
    let first = line.lines().next()?.trim();
    let mut parts = first.splitn(2, ' ');
    let gen = parts.next()?.parse::<u64>().ok()?;
    let dev = parts.next().unwrap_or("").trim().to_string();
    Some((gen, dev))
}

impl Nx18Profile {
    pub fn store_path(data_dir: &Path) -> PathBuf {
        data_dir.join("profile.json")
    }

    pub fn load(data_dir: &Path) -> Self {
        let p = Self::store_path(data_dir);
        fs::read_to_string(&p)
            .ok()
            .and_then(|s| serde_json::from_str::<Self>(&s).ok())
            .unwrap_or_default()
    }

    pub fn save(&self, data_dir: &Path) -> Result<()> {
        fs::create_dir_all(data_dir)?;
        let p = Self::store_path(data_dir);
        let tmp = data_dir.join(".profile.json.tmp");
        let data = serde_json::to_vec_pretty(self)?;
        fs::write(&tmp, data)?;
        fs::rename(&tmp, &p)?;
        // Also mirror plain NX18 folder layout (`name.txt`, `picture.jpg`, `profile.stamp`)
        let prof_dir = data_dir.join("Profile");
        let _ = fs::create_dir_all(&prof_dir);
        let _ = fs::write(prof_dir.join("name.txt"), format!("{}\n", self.name));
        if let Some(b64) = &self.picture_base64 {
            if let Ok(bytes) = B64.decode(b64) {
                let _ = fs::write(prof_dir.join("picture.jpg"), bytes);
            }
        } else {
            let _ = fs::remove_file(prof_dir.join("picture.jpg"));
        }
        let _ = fs::write(
            prof_dir.join("profile.stamp"),
            format!("{} {}\n", self.stamp_generation, self.stamp_device),
        );
        Ok(())
    }

    pub fn set_name(&mut self, raw: &str) -> Result<()> {
        let cleaned = clean_profile_name(raw)?;
        self.name = if cleaned.is_empty() {
            "Player".to_string()
        } else {
            cleaned
        };
        self.stamp_generation = self.stamp_generation.saturating_add(1);
        Ok(())
    }

    pub fn set_picture_bytes(&mut self, bytes: &[u8]) -> Result<()> {
        if bytes.len() < 16 || bytes.len() > 1_048_576 {
            bail!("Profile picture must be between 16 bytes and 1 MiB.");
        }
        self.picture_base64 = Some(B64.encode(bytes));
        self.stamp_generation = self.stamp_generation.saturating_add(1);
        Ok(())
    }

    pub fn clear_picture(&mut self) {
        self.picture_base64 = None;
        self.stamp_generation = self.stamp_generation.saturating_add(1);
    }

    pub fn picture_bytes(&self) -> Option<Vec<u8>> {
        self.picture_base64
            .as_deref()
            .and_then(|s| B64.decode(s).ok())
    }
}
