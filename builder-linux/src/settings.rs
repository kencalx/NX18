//! Persistent user settings for NX18 Builder for Linux (`$XDG_CONFIG_HOME/nx18-builder/settings.json`
//! or `~/.config/nx18-builder/settings.json`).
//! Security rule: never log or display the contents of `prod.keys` or its full path in logs.

use serde::{Deserialize, Serialize};
use std::ffi::OsStr;
use std::fs;
use std::path::{Path, PathBuf};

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

pub fn resolve_settings_path_from(
    xdg_config_home: Option<&OsStr>,
    home: Option<&OsStr>,
    appdata: Option<&OsStr>,
) -> Option<PathBuf> {
    if let Some(xdg) = xdg_config_home.filter(|v| !v.is_empty()) {
        return Some(PathBuf::from(xdg).join("nx18-builder").join("settings.json"));
    }
    if let Some(home) = home.filter(|v| !v.is_empty()) {
        return Some(
            PathBuf::from(home)
                .join(".config")
                .join("nx18-builder")
                .join("settings.json"),
        );
    }
    if let Some(appdata) = appdata.filter(|v| !v.is_empty()) {
        return Some(
            PathBuf::from(appdata)
                .join("NX18")
                .join("Builder")
                .join("settings.json"),
        );
    }
    None
}

impl BuilderSettings {
    pub fn settings_path() -> Option<PathBuf> {
        let xdg = std::env::var_os("XDG_CONFIG_HOME");
        let home = std::env::var_os("HOME");
        let appdata = std::env::var_os("APPDATA");
        resolve_settings_path_from(xdg.as_deref(), home.as_deref(), appdata.as_deref())
    }

    pub fn load_from(path: &Path) -> Self {
        let Ok(text) = fs::read_to_string(path) else {
            return Self::default();
        };
        serde_json::from_str(&text).unwrap_or_default()
    }

    pub fn save_to(&self, path: &Path) {
        if let Some(parent) = path.parent() {
            #[cfg(unix)]
            {
                use std::os::unix::fs::DirBuilderExt;
                let _ = fs::DirBuilder::new()
                    .recursive(true)
                    .mode(0o700)
                    .create(parent);
            }
            #[cfg(not(unix))]
            {
                let _ = fs::create_dir_all(parent);
            }
        }
        let Ok(json) = serde_json::to_string_pretty(self) else {
            return;
        };
        #[cfg(unix)]
        {
            use std::io::Write;
            use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
            if let Ok(mut f) = fs::OpenOptions::new()
                .create(true)
                .write(true)
                .truncate(true)
                .mode(0o600)
                .open(path)
            {
                let _ = f.write_all(json.as_bytes());
                let _ = f.set_permissions(fs::Permissions::from_mode(0o600));
            }
        }
        #[cfg(not(unix))]
        {
            let _ = fs::write(path, json);
        }
    }

    pub fn load() -> Self {
        let Some(p) = Self::settings_path() else {
            return Self::default();
        };
        Self::load_from(&p)
    }

    pub fn save(&self) {
        let Some(p) = Self::settings_path() else {
            return;
        };
        self.save_to(&p);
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn resolves_xdg_then_home_then_appdata() {
        assert_eq!(
            resolve_settings_path_from(
                Some(OsStr::new("/tmp/xdg")),
                Some(OsStr::new("/home/alice")),
                Some(OsStr::new("/appdata")),
            ),
            Some(PathBuf::from("/tmp/xdg/nx18-builder/settings.json"))
        );
        assert_eq!(
            resolve_settings_path_from(
                Some(OsStr::new("")),
                Some(OsStr::new("/home/alice")),
                None,
            ),
            Some(PathBuf::from("/home/alice/.config/nx18-builder/settings.json"))
        );
        assert_eq!(
            resolve_settings_path_from(None, Some(OsStr::new("/home/alice")), None),
            Some(PathBuf::from("/home/alice/.config/nx18-builder/settings.json"))
        );
        assert_eq!(
            resolve_settings_path_from(None, None, Some(OsStr::new("C:/Users/alice/AppData/Roaming"))),
            Some(PathBuf::from("C:/Users/alice/AppData/Roaming/NX18/Builder/settings.json"))
        );
        assert_eq!(resolve_settings_path_from(None, None, None), None);
    }

    #[test]
    fn saves_and_loads_with_restricted_mode_on_unix() {
        let dir = tempfile::Builder::new()
            .prefix("nx18_settings_test_")
            .tempdir()
            .unwrap();
        let path = dir.path().join("cfg").join("nx18-builder").join("settings.json");
        let s = BuilderSettings {
            prod_keys_path: Some("/nonexistent/prod.keys".to_string()),
            last_output_dir: Some("/games/nx".to_string()),
            default_compress_zstd: false,
            default_playable_mode: true,
        };
        s.save_to(&path);

        let loaded = BuilderSettings::load_from(&path);
        assert_eq!(loaded.prod_keys_path.as_deref(), Some("/nonexistent/prod.keys"));
        assert_eq!(loaded.last_output_dir.as_deref(), Some("/games/nx"));
        assert!(!loaded.default_compress_zstd);
        assert!(loaded.default_playable_mode);

        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let file_mode = fs::metadata(&path).unwrap().permissions().mode() & 0o777;
            assert_eq!(file_mode, 0o600, "settings.json must be mode 0600 on Unix");
            let dir_mode = fs::metadata(path.parent().unwrap()).unwrap().permissions().mode() & 0o777;
            assert_eq!(dir_mode, 0o700, "settings dir must be mode 0700 on Unix");
        }
    }
}
