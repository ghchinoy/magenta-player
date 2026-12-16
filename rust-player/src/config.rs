//! XDG configuration (`config.toml`) plus small path helpers shared across the app.

use serde::{Deserialize, Serialize};
use std::path::PathBuf;

/// Configuration Structure for XDG Config Support
///
/// `#[serde(default)]` at the struct level means any field missing from an
/// older config.toml (e.g. after we add a new field in a later version) is
/// filled in from `AppConfig::default()` below, rather than failing to parse
/// -- which would otherwise silently fall through to load_config()'s
/// from-scratch AppConfig::default() + save_config(), wiping out the user's
/// existing saved model path, prompt, etc. Always add new fields with this
/// safety in mind.
#[derive(Serialize, Deserialize, Debug, Clone)]
#[serde(default)]
pub struct AppConfig {
    pub model: Option<String>,
    pub resources: String,
    pub prompt: String,
    pub temperature: f32,
    pub topk: u32,
    pub midi_gate: bool,
    /// CFG weight for the text/style prompt (MusicCoCa). Higher = more adherent to the prompt.
    pub cfg_text: f32,
    /// CFG weight for MIDI note conditioning.
    pub cfg_notes: f32,
    /// CFG weight for drum conditioning.
    pub cfg_drums: f32,
    /// Suppress drums entirely, independent of the style prompt.
    pub drumless: bool,
    /// Output gain in dB (0.0 = unity gain / no change).
    pub volume_db: f32,
    /// Default directory for --record output WAV files.
    pub output_dir: String,
}

impl Default for AppConfig {
    fn default() -> Self {
        Self {
            model: None,
            resources: "~/Documents/Magenta/magenta-rt-v3/resources".to_string(),
            prompt: "ambient lofi chords with acoustic guitar".to_string(),
            temperature: 1.3,
            topk: 40,
            midi_gate: false,
            // Match the C++ engine's own factory defaults (mlx_engine.cpp).
            cfg_text: 3.0,
            cfg_notes: 5.0,
            cfg_drums: 1.0,
            drumless: false,
            volume_db: 0.0,
            output_dir: "~/Documents/Magenta/magenta-rt-v3/recordings".to_string(),
        }
    }
}

pub fn get_config_path() -> PathBuf {
    let mut path = dirs::config_dir().expect("❌ Error: Failed to find config directory");
    path.push("magenta-rust-player");
    path.push("config.toml");
    path
}

pub fn load_config() -> AppConfig {
    let path = get_config_path();
    load_config_from_path(&path)
}

pub(crate) fn load_config_from_path(path: &std::path::Path) -> AppConfig {
    if !path.exists() {
        return AppConfig::default();
    }
    match std::fs::read_to_string(path) {
        Ok(content) => match toml::from_str::<AppConfig>(&content) {
            Ok(config) => config,
            Err(err) => {
                eprintln!(
                    "[WARNING] Failed to parse {} ({}); using defaults in memory without overwriting your file.",
                    path.display(),
                    err
                );
                AppConfig::default()
            }
        },
        Err(err) => {
            eprintln!(
                "[WARNING] Failed to read {} ({}); using defaults in memory.",
                path.display(),
                err
            );
            AppConfig::default()
        }
    }
}

pub fn save_config(config: &AppConfig) -> std::io::Result<()> {
    let path = get_config_path();
    save_config_to_path(config, &path)
}

pub(crate) fn save_config_to_path(config: &AppConfig, path: &std::path::Path) -> std::io::Result<()> {
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent)?;
    }
    let content = toml::to_string_pretty(config)
        .map_err(|e| std::io::Error::new(std::io::ErrorKind::InvalidData, e))?;
    std::fs::write(path, content)
}

/// Expands a leading `~` or `~/` in a path string to the user's home directory.
pub fn expand_tilde(path: &str) -> String {
    if path == "~" {
        if let Some(home) = dirs::home_dir() {
            return home.display().to_string();
        }
    } else if let Some(stripped) = path.strip_prefix("~/") {
        if let Some(home) = dirs::home_dir() {
            return format!("{}/{}", home.display(), stripped);
        }
    }
    path.to_string()
}

/// Per mrt2-integration.md: the `resources/` directory (MusicCoCa +
/// SpectroStream assets) is a sibling of the model file somewhere up the
/// tree, not nested inside it, and at an unspecified depth (varies by how
/// the user organized their model downloads) -- so we walk up from the
/// model's parent directory looking for a `resources/` dir rather than
/// hardcoding a level count.
pub fn find_resources_near_model(model_path: &str) -> Option<String> {
    let mut dir = std::path::Path::new(model_path).parent()?.to_path_buf();
    loop {
        let candidate = dir.join("resources");
        if candidate.is_dir() {
            return Some(candidate.to_string_lossy().to_string());
        }
        if !dir.pop() {
            return None;
        }
    }
}

/// Resolves the effective resources directory:
/// 1. Explicit configured path if it exists on disk.
/// 2. Sibling `resources/` walked up from `model_path` (if provided).
/// 3. Standard `magenta-rt-v3/resources` (honoring `MAGENTA_HOME` if set).
/// 4. Legacy `magenta-rt-v2/resources` fallback if present on disk.
pub fn resolve_resources_path(configured: &str, model_path: Option<&str>) -> String {
    let expanded = expand_tilde(configured);
    if std::path::Path::new(&expanded).is_dir() {
        return expanded;
    }
    if let Some(model) = model_path {
        if let Some(found) = find_resources_near_model(&expand_tilde(model)) {
            return found;
        }
    }
    if let Ok(home_override) = std::env::var("MAGENTA_HOME") {
        if !home_override.is_empty() {
            let candidate = std::path::Path::new(&home_override).join("resources");
            if candidate.is_dir() {
                return candidate.to_string_lossy().to_string();
            }
        }
    }
    for rel in [
        "~/Documents/Magenta/magenta-rt-v3/resources",
        "~/Documents/Magenta/magenta-rt-v2/resources",
    ] {
        let candidate = expand_tilde(rel);
        if std::path::Path::new(&candidate).is_dir() {
            return candidate;
        }
    }
    expanded
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn expand_tilde_handles_bare_and_subpath() {
        let home = dirs::home_dir().expect("home dir available").display().to_string();
        assert_eq!(expand_tilde("~"), home);
        assert_eq!(expand_tilde("~/models/mrt2"), format!("{}/models/mrt2", home));
        assert_eq!(expand_tilde("/tmp/absolute"), "/tmp/absolute");
    }

    #[test]
    fn load_config_does_not_clobber_invalid_toml() {
        let tmp = std::env::temp_dir().join(format!(
            "magenta-rust-config-test-{}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&tmp);
        std::fs::create_dir_all(&tmp).unwrap();
        let cfg_path = tmp.join("config.toml");
        let broken = "prompt = [not valid toml\n";
        std::fs::write(&cfg_path, broken).unwrap();

        let loaded = load_config_from_path(&cfg_path);
        assert_eq!(loaded.temperature, AppConfig::default().temperature);
        assert_eq!(std::fs::read_to_string(&cfg_path).unwrap(), broken);

        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[test]
    fn save_and_reload_round_trips_config() {
        let tmp = std::env::temp_dir().join(format!(
            "magenta-rust-config-rt-{}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&tmp);
        let cfg_path = tmp.join("nested/config.toml");
        let cfg = AppConfig {
            prompt: "warm Rhodes piano".to_string(),
            volume_db: -4.5,
            ..Default::default()
        };
        save_config_to_path(&cfg, &cfg_path).unwrap();

        let reloaded = load_config_from_path(&cfg_path);
        assert_eq!(reloaded.prompt, "warm Rhodes piano");
        assert!((reloaded.volume_db - (-4.5)).abs() < 1e-6);

        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[test]
    fn resolve_resources_path_falls_back_to_model_sibling() {
        let tmp = std::env::temp_dir().join(format!(
            "magenta-rust-res-test-{}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&tmp);
        let resources = tmp.join("resources");
        let model_dir = tmp.join("models/mrt2_small");
        std::fs::create_dir_all(&resources).unwrap();
        std::fs::create_dir_all(&model_dir).unwrap();
        let model_file = model_dir.join("mrt2_small.mlxfn");

        let resolved = resolve_resources_path(
            "/nonexistent/magenta/resources",
            Some(model_file.to_str().unwrap()),
        );
        assert_eq!(resolved, resources.to_string_lossy());

        let _ = std::fs::remove_dir_all(&tmp);
    }
}
