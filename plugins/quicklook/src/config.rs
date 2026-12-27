//! Configuration schema and tolerant TOML loading for the Quick Look plugin.

use std::fs;
use std::path::Path;

use serde::{Deserialize, Serialize};

/// Mirror-loaded configuration shared between Maitils Settings and the sandboxed `.appex`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct QuickLookConfig {
    pub enabled: bool,
    pub enable_markdown: bool,
    pub enable_code: bool,
    pub enable_json: bool,
    pub enable_config: bool,
    pub enable_archive: bool,
    pub enable_folder: bool,
    pub enable_binary: bool,
    pub enable_thumbnails: bool,
    pub folder_show_hidden: bool,
    pub folder_preview_readme: bool,
    pub archive_hide_macos_metadata: bool,
    /// `"auto"`, `"light"`, or `"dark"`.
    pub theme: String,
    pub show_line_numbers: bool,
    pub wrap_lines: bool,
    pub font_size_px: i64,
    pub max_file_size_kb: i64,
    pub max_lines: i64,
    pub max_archive_entries: i64,
    pub max_folder_items: i64,
    pub max_hex_bytes: i64,
}

impl Default for QuickLookConfig {
    fn default() -> Self {
        Self {
            enabled: true,
            enable_markdown: true,
            enable_code: true,
            enable_json: true,
            enable_config: true,
            enable_archive: true,
            enable_folder: true,
            enable_binary: true,
            enable_thumbnails: true,
            folder_show_hidden: false,
            folder_preview_readme: true,
            archive_hide_macos_metadata: true,
            theme: "auto".to_string(),
            show_line_numbers: true,
            wrap_lines: false,
            font_size_px: 13,
            max_file_size_kb: 512,
            max_lines: 2000,
            max_archive_entries: 500,
            max_folder_items: 200,
            max_hex_bytes: 4096,
        }
    }
}

impl QuickLookConfig {
    /// Loads configuration from a TOML file, falling back to defaults when missing or malformed.
    pub fn load_from_path(path: Option<&Path>) -> Self {
        let Some(path) = path else {
            return Self::default();
        };
        let Ok(raw) = fs::read_to_string(path) else {
            return Self::default();
        };
        toml::from_str::<Self>(&raw).unwrap_or_default().clamped()
    }

    /// Normalizes numeric and enum settings into safe rendering bounds.
    pub fn clamped(mut self) -> Self {
        self.font_size_px = self.font_size_px.clamp(10, 24);
        self.max_file_size_kb = self.max_file_size_kb.clamp(32, 4096);
        self.max_lines = self.max_lines.clamp(100, 10_000);
        self.max_archive_entries = self.max_archive_entries.clamp(50, 5_000);
        self.max_folder_items = self.max_folder_items.clamp(20, 2_000);
        self.max_hex_bytes = self.max_hex_bytes.clamp(512, 16_384);
        self.theme = match self.theme.trim().to_ascii_lowercase().as_str() {
            "light" => "light".to_string(),
            "dark" => "dark".to_string(),
            _ => "auto".to_string(),
        };
        self
    }

    /// Returns the maximum bytes to read for a single preview.
    pub fn max_bytes(&self) -> usize {
        (self.max_file_size_kb.clamp(32, 4096) as usize) * 1024
    }
}
