//! Single-level Finder Folder Peek inspector with optional `README.md` preview.

use std::cmp::Ordering;
use std::fs::{self, File};
use std::io::Read;
use std::path::Path;
use std::time::{SystemTime, UNIX_EPOCH};

use crate::classifier::is_likely_binary;

const MAX_README_BYTES: u64 = 128 * 1024;

/// Metadata for a single direct child entry inside a previewed folder.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FolderItem {
    pub name: String,
    pub is_dir: bool,
    pub is_symlink: bool,
    pub size: u64,
    pub modified_display: String,
}

/// Summary produced by a fast non-recursive folder scan.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FolderSummary {
    pub total_dirs: usize,
    pub total_files: usize,
    pub immediate_bytes: u64,
    pub items: Vec<FolderItem>,
    pub truncated: bool,
    pub readme_name: Option<String>,
    pub readme_content: Option<String>,
}

/// Scans a single folder level without recursing into subdirectories.
pub fn inspect_folder(
    path: &Path,
    show_hidden: bool,
    max_items: usize,
    preview_readme: bool,
) -> Result<FolderSummary, String> {
    let entries = fs::read_dir(path).map_err(|e| format!("Failed to read folder: {e}"))?;
    let max_items = max_items.max(1);

    let mut all_items = Vec::new();
    let mut total_dirs = 0usize;
    let mut total_files = 0usize;
    let mut immediate_bytes = 0u64;
    let mut readme_candidate: Option<(String, std::path::PathBuf)> = None;

    for entry in entries.flatten() {
        let name = entry.file_name().to_string_lossy().into_owned();
        if !show_hidden && name.starts_with('.') {
            continue;
        }
        let meta = match fs::symlink_metadata(entry.path()) {
            Ok(m) => m,
            Err(_) => continue,
        };
        let is_symlink = meta.file_type().is_symlink();
        let is_dir = if is_symlink {
            entry.metadata().map(|m| m.is_dir()).unwrap_or(false)
        } else {
            meta.is_dir()
        };
        let size = if is_dir { 0 } else { meta.len() };
        let modified_display = meta
            .modified()
            .ok()
            .map(format_system_time_utc)
            .unwrap_or_else(|| "—".into());

        if is_dir {
            total_dirs += 1;
        } else {
            total_files += 1;
            immediate_bytes = immediate_bytes.saturating_add(size);
            if preview_readme && readme_candidate.is_none() && is_readme_name(&name) {
                readme_candidate = Some((name.clone(), entry.path()));
            }
        }

        all_items.push(FolderItem {
            name,
            is_dir,
            is_symlink,
            size,
            modified_display,
        });
    }

    all_items.sort_by(|a, b| match (a.is_dir, b.is_dir) {
        (true, false) => Ordering::Less,
        (false, true) => Ordering::Greater,
        _ => a.name.to_ascii_lowercase().cmp(&b.name.to_ascii_lowercase()),
    });

    let truncated = all_items.len() > max_items;
    all_items.truncate(max_items);

    let (readme_name, readme_content) = match readme_candidate {
        Some((name, readme_path)) => (Some(name), read_readme_text(&readme_path)),
        None => (None, None),
    };

    Ok(FolderSummary {
        total_dirs,
        total_files,
        immediate_bytes,
        items: all_items,
        truncated,
        readme_name,
        readme_content,
    })
}

fn is_readme_name(name: &str) -> bool {
    matches!(
        name.to_ascii_lowercase().as_str(),
        "readme.md" | "readme.markdown" | "readme.mkd"
    )
}

fn read_readme_text(path: &Path) -> Option<String> {
    let file = File::open(path).ok()?;
    let mut bytes = Vec::new();
    file.take(MAX_README_BYTES).read_to_end(&mut bytes).ok()?;
    if is_likely_binary(&bytes) {
        return None;
    }
    Some(String::from_utf8_lossy(&bytes).into_owned())
}

/// Renders a folder summary into an Apple-native HTML table with optional rendered README below.
pub fn render_folder_html(summary: &FolderSummary, render_md: impl Fn(&str) -> String) -> String {
    let total_items = summary.total_dirs + summary.total_files;
    let trunc_html = if summary.truncated {
        format!(
            r#"<div class="truncation-banner">Showing {} of {} items</div>"#,
            summary.items.len(),
            total_items
        )
    } else {
        String::new()
    };

    let mut rows = String::with_capacity(summary.items.len() * 140);
    for item in &summary.items {
        let icon = if item.is_symlink {
            "↪"
        } else if item.is_dir {
            "📁"
        } else {
            "📄"
        };
        let cls = if item.is_dir { "ql-row-dir" } else { "ql-row-file" };
        let size_cell = if item.is_dir {
            "—".to_string()
        } else {
            format_bytes(item.size)
        };
        rows.push_str(&format!(
            r#"<tr class="{cls}"><td class="col-name"><span class="ql-icon">{icon}</span><span>{}</span></td><td class="col-size">{size_cell}</td><td class="col-date">{}</td></tr>"#,
            escape_html(&item.name),
            escape_html(&item.modified_display)
        ));
    }

    let listing_html = if summary.items.is_empty() {
        r#"<div class="ql-empty">Folder is empty.</div>"#.to_string()
    } else {
        format!(
            r#"<table class="ql-table"><thead><tr><th class="col-name">Name</th><th class="col-size">Size</th><th class="col-date">Modified (UTC)</th></tr></thead><tbody>{rows}</tbody></table>"#
        )
    };

    let readme_html = match (&summary.readme_name, &summary.readme_content) {
        (Some(name), Some(content)) => format!(
            r#"<section class="ql-readme-section"><div class="ql-readme-header">{}</div>{}</section>"#,
            escape_html(name),
            render_md(content)
        ),
        _ => String::new(),
    };

    format!(
        r#"<div class="ql-stats-strip">
  <span><strong>{}</strong> folders</span>
  <span><strong>{}</strong> files</span>
  <span>Immediate size: <strong>{}</strong></span>
</div>
{trunc_html}
{listing_html}
{readme_html}"#,
        summary.total_dirs,
        summary.total_files,
        escape_html(&format_bytes(summary.immediate_bytes)),
    )
}

/// Formats `SystemTime` as `YYYY-MM-DD HH:MM` in UTC without external date crates.
fn format_system_time_utc(time: SystemTime) -> String {
    let Ok(duration) = time.duration_since(UNIX_EPOCH) else {
        return "—".into();
    };
    let secs = duration.as_secs();
    let days = (secs / 86_400) as i64;
    let sod = secs % 86_400;
    let hour = sod / 3_600;
    let min = (sod % 3_600) / 60;
    let (year, month, day) = civil_from_days(days);
    format!("{year:04}-{month:02}-{day:02} {hour:02}:{min:02}")
}

/// Howard Hinnant's civil-from-days algorithm converting Unix epoch days to `(Y, M, D)`.
fn civil_from_days(z: i64) -> (i64, u32, u32) {
    let z = z + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = (z - era * 146_097) as u64;
    let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365;
    let y = yoe as i64 + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = if m <= 2 { y + 1 } else { y };
    (year, m as u32, d as u32)
}

fn escape_html(input: &str) -> String {
    let mut out = String::with_capacity(input.len());
    for ch in input.chars() {
        match ch {
            '&' => out.push_str("&amp;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            '"' => out.push_str("&quot;"),
            '\'' => out.push_str("&#39;"),
            _ => out.push(ch),
        }
    }
    out
}

fn format_bytes(bytes: u64) -> String {
    if bytes < 1024 {
        format!("{bytes} B")
    } else if bytes < 1024 * 1024 {
        format!("{:.1} KB", bytes as f64 / 1024.0)
    } else if bytes < 1024 * 1024 * 1024 {
        format!("{:.1} MB", bytes as f64 / (1024.0 * 1024.0))
    } else {
        format!("{:.2} GB", bytes as f64 / (1024.0 * 1024.0 * 1024.0))
    }
}
