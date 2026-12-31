//! Deterministic Markdown and JSON report formatting for uninstall, reset, and orphan runs.

use serde::{Deserialize, Serialize};

/// Status of an individual executed action.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ExecutionStatus {
    Removed,
    Skipped,
    Failed,
}

/// Outcome record for a single file, directory, or Homebrew cask action.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ExecutionItemOutcome {
    pub path: String,
    pub status: ExecutionStatus,
    #[serde(default)]
    pub size_bytes: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub note: Option<String>,
}

/// Input payload for [`format_report`].
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ReportInput {
    pub mode: String,
    pub timestamp: String,
    #[serde(default)]
    pub app_name: String,
    #[serde(default)]
    pub bundle_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cask_token: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cask_result: Option<String>,
    #[serde(default)]
    pub items: Vec<ExecutionItemOutcome>,
}

/// Generated Markdown and JSON report output with summary metrics.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ReportOutput {
    pub markdown: String,
    pub json: String,
    pub total_reclaimed_bytes: u64,
    pub formatted_reclaimed: String,
    pub removed_count: usize,
    pub skipped_count: usize,
    pub failed_count: usize,
}

/// Formats a byte count into a concise human-readable string (`B`, `KB`, `MB`, `GB`).
pub fn format_bytes(bytes: u64) -> String {
    const KB: f64 = 1024.0;
    const MB: f64 = KB * 1024.0;
    const GB: f64 = MB * 1024.0;
    let b = bytes as f64;
    if b >= GB {
        format!("{:.2} GB", b / GB)
    } else if b >= MB {
        format!("{:.1} MB", b / MB)
    } else if b >= KB {
        format!("{:.1} KB", b / KB)
    } else {
        format!("{bytes} B")
    }
}

/// Generates both Markdown and JSON reports with reclaimed byte totals.
pub fn format_report(input: &ReportInput) -> ReportOutput {
    let mut removed_count = 0usize;
    let mut skipped_count = 0usize;
    let mut failed_count = 0usize;
    let mut total_reclaimed_bytes = 0u64;

    for item in &input.items {
        match item.status {
            ExecutionStatus::Removed => {
                removed_count += 1;
                total_reclaimed_bytes = total_reclaimed_bytes.saturating_add(item.size_bytes);
            }
            ExecutionStatus::Skipped => skipped_count += 1,
            ExecutionStatus::Failed => failed_count += 1,
        }
    }

    let formatted_reclaimed = format_bytes(total_reclaimed_bytes);

    let mut md = String::new();
    md.push_str("# Maitils App Uninstaller Report\n\n");
    md.push_str(&format!("- **Mode**: {}\n", input.mode));
    md.push_str(&format!("- **Timestamp**: {}\n", input.timestamp));
    if !input.app_name.is_empty() {
        md.push_str(&format!("- **Application**: {}", input.app_name));
        if !input.bundle_id.is_empty() {
            md.push_str(&format!(" (`{}`)", input.bundle_id));
        }
        md.push('\n');
    }
    if let Some(token) = &input.cask_token {
        md.push_str(&format!("- **Homebrew Cask**: `{token}`"));
        if let Some(res) = &input.cask_result {
            md.push_str(&format!(" — {res}"));
        }
        md.push('\n');
    }
    md.push_str(&format!(
        "- **Summary**: {removed_count} removed, {skipped_count} skipped, {failed_count} failed\n"
    ));
    md.push_str(&format!("- **Space Reclaimed**: {formatted_reclaimed}\n\n"));

    if !input.items.is_empty() {
        md.push_str("| Status | Size | Path | Note |\n");
        md.push_str("| --- | ---: | --- | --- |\n");
        for item in &input.items {
            let status_str = match item.status {
                ExecutionStatus::Removed => "Removed",
                ExecutionStatus::Skipped => "Skipped",
                ExecutionStatus::Failed => "Failed",
            };
            let note = item.note.as_deref().unwrap_or("").replace('|', "\\|");
            let path = item.path.replace('|', "\\|");
            md.push_str(&format!(
                "| {status_str} | {} | `{path}` | {note} |\n",
                format_bytes(item.size_bytes)
            ));
        }
    }

    #[derive(Serialize)]
    struct JsonReport<'a> {
        mode: &'a str,
        timestamp: &'a str,
        app_name: &'a str,
        bundle_id: &'a str,
        cask_token: Option<&'a str>,
        cask_result: Option<&'a str>,
        removed_count: usize,
        skipped_count: usize,
        failed_count: usize,
        total_reclaimed_bytes: u64,
        formatted_reclaimed: &'a str,
        items: &'a [ExecutionItemOutcome],
    }

    let json = serde_json::to_string_pretty(&JsonReport {
        mode: &input.mode,
        timestamp: &input.timestamp,
        app_name: &input.app_name,
        bundle_id: &input.bundle_id,
        cask_token: input.cask_token.as_deref(),
        cask_result: input.cask_result.as_deref(),
        removed_count,
        skipped_count,
        failed_count,
        total_reclaimed_bytes,
        formatted_reclaimed: &formatted_reclaimed,
        items: &input.items,
    })
    .unwrap_or_else(|_| "{}".to_string());

    ReportOutput {
        markdown: md,
        json,
        total_reclaimed_bytes,
        formatted_reclaimed,
        removed_count,
        skipped_count,
        failed_count,
    }
}
