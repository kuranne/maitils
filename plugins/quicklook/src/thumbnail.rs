//! Lightweight pure-Rust thumbnail content extractor for `MaitilsQuickLookThumbnail.appex`.

use std::fs::File;
use std::io::Read;
use std::path::Path;

use serde::Serialize;

use crate::archive::{detect_archive_magic_label, inspect_archive};
use crate::binary::{has_binary_magic, inspect_binary};
use crate::classifier::{classify_path_with_dir, is_likely_binary, PreviewCategory};
use crate::config::QuickLookConfig;
use crate::renderer::{decode_binary_plist, format_bytes};

const MAX_TEXT_SAMPLE_BYTES: u64 = 16 * 1024;
const MAX_LINES: usize = 18;
const MAX_LINE_CHARS: usize = 54;

/// JSON payload returned across C-ABI to `ThumbnailProvider.swift` for CoreGraphics drawing.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct ThumbnailData {
    pub ok: bool,
    pub skipped: bool,
    pub badge: String,
    pub accent_hex: String,
    pub title: String,
    pub subtitle: String,
    pub lines: Vec<String>,
    pub error: String,
}

impl ThumbnailData {
    fn skipped() -> Self {
        Self {
            ok: true,
            skipped: true,
            badge: String::new(),
            accent_hex: String::new(),
            title: String::new(),
            subtitle: String::new(),
            lines: Vec::new(),
            error: String::new(),
        }
    }

    fn err(msg: impl Into<String>) -> Self {
        Self {
            ok: false,
            skipped: false,
            badge: String::new(),
            accent_hex: String::new(),
            title: String::new(),
            subtitle: String::new(),
            lines: Vec::new(),
            error: msg.into(),
        }
    }
}

/// Extracts compact, fast-to-draw thumbnail metadata and preview lines without full HTML/syntax layout.
pub fn build_thumbnail_data(path: &Path, config: &QuickLookConfig) -> ThumbnailData {
    if !config.enabled || !config.enable_thumbnails || path.is_dir() {
        return ThumbnailData::skipped();
    }

    let mut classified = classify_path_with_dir(path, false);
    if classified.category == PreviewCategory::Unsupported {
        if config.enable_archive {
            if let Some(label) = detect_archive_magic_label(path) {
                classified.category = PreviewCategory::Archive;
                classified.language_label = label;
            }
        }
        if classified.category == PreviewCategory::Unsupported {
            if let Ok(mut f) = File::open(path) {
                let mut probe = [0u8; 72];
                if let Ok(n) = f.read(&mut probe) {
                    if config.enable_config && probe[..n].starts_with(b"bplist") {
                        classified.category = PreviewCategory::Config;
                        classified.language_label = "Plist";
                    } else if config.enable_binary && has_binary_magic(&probe[..n]) {
                        classified.category = PreviewCategory::Binary;
                        classified.language_label = "Binary";
                    }
                }
            }
        }
    }

    let enabled = match classified.category {
        PreviewCategory::Markdown => config.enable_markdown,
        PreviewCategory::Json => config.enable_json,
        PreviewCategory::Config => config.enable_config,
        PreviewCategory::Code => config.enable_code,
        PreviewCategory::Archive => config.enable_archive,
        PreviewCategory::Binary => config.enable_binary,
        PreviewCategory::Folder | PreviewCategory::Unsupported => false,
    };
    if !enabled {
        return ThumbnailData::skipped();
    }

    let title = path
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or("File")
        .to_string();
    let (badge, accent_hex) = badge_and_accent(path, classified.category, classified.language_label);

    match classified.category {
        PreviewCategory::Archive => {
            let file_size = std::fs::metadata(path).map(|m| m.len()).unwrap_or(0);
            let Ok(summary) = inspect_archive(path, 14, config.archive_hide_macos_metadata) else {
                return ThumbnailData::skipped();
            };
            let subtitle = format!("{} items · {}", summary.total_entries, format_bytes(file_size));
            let mut lines = Vec::new();
            for entry in summary.entries.iter().take(14) {
                let prefix = if entry.is_dir { "▸ " } else { "· " };
                lines.push(truncate_chars(&format!("{prefix}{}", entry.path), MAX_LINE_CHARS));
            }
            if lines.is_empty() {
                if let Some(note) = summary.note {
                    lines.push(truncate_chars(&note, MAX_LINE_CHARS));
                } else {
                    lines.push("(empty archive)".into());
                }
            }
            ThumbnailData {
                ok: true,
                skipped: false,
                badge: summary.format_label.to_string(),
                accent_hex: "#F59E0B".into(),
                title,
                subtitle,
                lines,
                error: String::new(),
            }
        }
        PreviewCategory::Binary => {
            let Ok(inspection) = inspect_binary(path, 512) else {
                return ThumbnailData::skipped();
            };
            let m = &inspection.meta;
            let subtitle = format!("{} · {}", m.format_label, m.arch_label);
            let mut lines = vec![truncate_chars(
                &format!("{} · {}", m.file_type, format_bytes(m.file_size)),
                MAX_LINE_CHARS,
            )];
            if m.is_signed {
                lines.push("Signed".into());
            }
            if !m.segments.is_empty() {
                lines.push(truncate_chars(&m.segments.join(" "), MAX_LINE_CHARS));
            }
            lines.push(String::new());
            for (row_idx, chunk) in inspection.sample_bytes.chunks(8).take(10).enumerate() {
                let hex = chunk
                    .iter()
                    .map(|b| format!("{b:02X}"))
                    .collect::<Vec<_>>()
                    .join(" ");
                lines.push(format!("{:04X}: {hex}", row_idx * 8));
            }
            ThumbnailData {
                ok: true,
                skipped: false,
                badge: if m.format_label.starts_with("Mach-O") {
                    "MACH-O".into()
                } else {
                    m.format_label.to_ascii_uppercase()
                },
                accent_hex: "#64748B".into(),
                title,
                subtitle,
                lines,
                error: String::new(),
            }
        }
        PreviewCategory::Markdown
        | PreviewCategory::Json
        | PreviewCategory::Config
        | PreviewCategory::Code => {
            let file = match File::open(path) {
                Ok(f) => f,
                Err(e) => return ThumbnailData::err(format!("Failed to open file: {e}")),
            };
            let file_size = file.metadata().map(|m| m.len()).unwrap_or(0);
            let mut bytes = Vec::new();
            if let Err(e) = file.take(MAX_TEXT_SAMPLE_BYTES).read_to_end(&mut bytes) {
                return ThumbnailData::err(format!("Failed to read file: {e}"));
            }
            if classified.category == PreviewCategory::Config && bytes.starts_with(b"bplist") {
                if let Some(xml_text) = decode_binary_plist(path, config.max_bytes()) {
                    let lines: Vec<String> = xml_text
                        .lines()
                        .take(MAX_LINES)
                        .map(|line| truncate_chars(line, MAX_LINE_CHARS))
                        .collect();
                    return ThumbnailData {
                        ok: true,
                        skipped: false,
                        badge: "PLIST".into(),
                        accent_hex: "#9333EA".into(),
                        title,
                        subtitle: format_bytes(file_size),
                        lines,
                        error: String::new(),
                    };
                }
            }
            if is_likely_binary(&bytes) {
                return ThumbnailData::skipped();
            }

            let raw = String::from_utf8_lossy(&bytes);
            let text = if classified.category == PreviewCategory::Json {
                serde_json::from_str::<serde_json::Value>(&raw)
                    .ok()
                    .and_then(|v| serde_json::to_string_pretty(&v).ok())
                    .unwrap_or_else(|| raw.into_owned())
            } else {
                raw.into_owned()
            };

            let lines: Vec<String> = text
                .lines()
                .take(MAX_LINES)
                .map(|line| truncate_chars(line, MAX_LINE_CHARS))
                .collect();

            ThumbnailData {
                ok: true,
                skipped: false,
                badge,
                accent_hex,
                title,
                subtitle: format_bytes(file_size),
                lines,
                error: String::new(),
            }
        }
        PreviewCategory::Folder | PreviewCategory::Unsupported => ThumbnailData::skipped(),
    }
}

fn badge_and_accent(path: &Path, category: PreviewCategory, lang_label: &str) -> (String, String) {
    let ext = path
        .extension()
        .and_then(|s| s.to_str())
        .unwrap_or_default()
        .to_ascii_uppercase();

    let accent = match ext.as_str() {
        "RS" => "#F97316",
        "SWIFT" => "#FF5E3A",
        "TS" | "TSX" | "JS" | "JSX" | "MJS" | "CJS" => "#3B82F6",
        "PY" | "PYI" => "#CA8A04",
        "MD" | "MARKDOWN" | "MDX" | "MKD" => "#6366F1",
        "JSON" | "JSONC" | "JSONL" => "#10B981",
        "TOML" | "YAML" | "YML" | "INI" | "CONF" | "CFG" | "PLIST" => "#9333EA",
        "GO" => "#06B6D4",
        "ZIP" | "TAR" | "GZ" | "TGZ" | "BZ2" | "XZ" | "ZST" | "RAR" => "#F59E0B",
        _ => match category {
            PreviewCategory::Markdown => "#6366F1",
            PreviewCategory::Json => "#10B981",
            PreviewCategory::Config => "#9333EA",
            PreviewCategory::Archive => "#F59E0B",
            PreviewCategory::Binary => "#64748B",
            _ => "#007AFF",
        },
    };

    let badge = if !ext.is_empty() && ext.len() <= 5 {
        ext
    } else {
        truncate_chars(&lang_label.to_ascii_uppercase(), 6)
    };
    (badge, accent.into())
}

fn truncate_chars(input: &str, max_chars: usize) -> String {
    let mut chars = input.chars();
    let collected: String = chars.by_ref().take(max_chars).collect();
    if chars.next().is_some() {
        format!("{collected}…")
    } else {
        collected
    }
}
