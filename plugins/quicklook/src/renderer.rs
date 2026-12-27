//! Data-based HTML/CSS renderer for Markdown, Code, JSON, Config, Archive, Folder, and Binary previews.

use std::fs::File;
use std::io::Read;
use std::path::Path;
use std::sync::OnceLock;

use pulldown_cmark::{html, CodeBlockKind, Event, Options, Parser, Tag, TagEnd};
use syntect::highlighting::ThemeSet;
use syntect::html::{css_for_theme_with_class_style, ClassStyle, ClassedHTMLGenerator};
use syntect::parsing::{SyntaxReference, SyntaxSet};
use syntect::util::LinesWithEndings;

use crate::archive::{detect_archive_magic_label, inspect_archive, render_archive_html};
use crate::binary::{has_binary_magic, inspect_binary, render_binary_html};
use crate::classifier::{classify_path_with_dir, is_likely_binary, PreviewCategory};
use crate::config::QuickLookConfig;
use crate::folder::{inspect_folder, render_folder_html};

/// Result of attempting to render a file for Quick Look.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum RenderOutcome {
    Rendered { html: String },
    /// Category is disabled, unsupported, or binary — caller should fall back to system Quick Look.
    Skipped,
    Error(String),
}

fn syntax_set() -> &'static SyntaxSet {
    static SS: OnceLock<SyntaxSet> = OnceLock::new();
    SS.get_or_init(SyntaxSet::load_defaults_newlines)
}

fn theme_set() -> &'static ThemeSet {
    static TS: OnceLock<ThemeSet> = OnceLock::new();
    TS.get_or_init(ThemeSet::load_defaults)
}

/// Renders `path` into a standalone HTML document honoring `config`.
pub fn render_file(path: &Path, config: &QuickLookConfig) -> RenderOutcome {
    if !config.enabled {
        return RenderOutcome::Skipped;
    }

    let is_dir = path.is_dir();
    let mut classified = classify_path_with_dir(path, is_dir);

    // Detect archive containers, binary plists, and extensionless executables via magic bytes.
    if !is_dir && classified.category == PreviewCategory::Unsupported {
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
                        classified.syntax_token = "xml";
                    } else if config.enable_binary && has_binary_magic(&probe[..n]) {
                        classified.category = PreviewCategory::Binary;
                        classified.language_label = "Binary";
                    }
                }
            }
        }
    }

    let enabled_for_category = match classified.category {
        PreviewCategory::Markdown => config.enable_markdown,
        PreviewCategory::Json => config.enable_json,
        PreviewCategory::Config => config.enable_config,
        PreviewCategory::Code => config.enable_code,
        PreviewCategory::Archive => config.enable_archive,
        PreviewCategory::Folder => config.enable_folder,
        PreviewCategory::Binary => config.enable_binary,
        PreviewCategory::Unsupported => false,
    };
    if !enabled_for_category {
        return RenderOutcome::Skipped;
    }

    let file_name = path
        .file_name()
        .and_then(|s| s.to_str())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| path.to_str().unwrap_or("Preview"));

    if classified.category == PreviewCategory::Folder {
        let summary = match inspect_folder(
            path,
            config.folder_show_hidden,
            config.max_folder_items.max(1) as usize,
            config.folder_preview_readme,
        ) {
            Ok(s) => s,
            Err(err) => return RenderOutcome::Error(err),
        };
        let body_html = render_folder_html(&summary, render_markdown);
        return RenderOutcome::Rendered {
            html: wrap_document(file_name, None, "", "", "kind-structured", &body_html, config),
        };
    }

    if classified.category == PreviewCategory::Archive {
        let file_size = std::fs::metadata(path).map(|m| m.len()).unwrap_or(0);
        let body_html = match inspect_archive(
            path,
            config.max_archive_entries.max(1) as usize,
            config.archive_hide_macos_metadata,
        ) {
            Ok(summary) => render_archive_html(&summary, file_size),
            Err(err) => format!(
                r#"<div class="ql-stats-strip"><span class="badge">{}</span><span><strong>{}</strong></span></div><div class="ql-note-banner">{}</div>"#,
                escape_html(classified.language_label),
                escape_html(&format_bytes(file_size)),
                escape_html(&err),
            ),
        };
        return RenderOutcome::Rendered {
            html: wrap_document(file_name, None, "", "", "kind-structured", &body_html, config),
        };
    }

    if classified.category == PreviewCategory::Binary {
        let inspection = match inspect_binary(path, config.max_hex_bytes.max(512) as usize) {
            Ok(i) => i,
            Err(err) => return RenderOutcome::Error(err),
        };
        let body_html = render_binary_html(&inspection);
        return RenderOutcome::Rendered {
            html: wrap_document(file_name, None, "", "", "kind-structured", &body_html, config),
        };
    }

    let mut file = match File::open(path) {
        Ok(f) => f,
        Err(err) => return RenderOutcome::Error(format!("Failed to open file: {err}")),
    };
    let file_size = file.metadata().map(|m| m.len()).unwrap_or(0);
    let max_bytes = config.max_bytes();
    let read_cap = max_bytes.saturating_add(1);
    let mut bytes = Vec::with_capacity(file_size.min(read_cap as u64) as usize);
    if let Err(err) = file.by_ref().take(read_cap as u64).read_to_end(&mut bytes) {
        return RenderOutcome::Error(format!("Failed to read file: {err}"));
    }

    if classified.category == PreviewCategory::Config && bytes.starts_with(b"bplist") {
        if let Some(xml_text) = decode_binary_plist(path, max_bytes) {
            let (content, total_lines, truncated_by_lines) =
                truncate_lines(&xml_text, config.max_lines.max(1) as usize);
            let body_html =
                render_code_block(&content, "xml", config.show_line_numbers, config.wrap_lines);
            let truncation_banner = if truncated_by_lines {
                format!(
                    r#"<div class="truncation-banner">Preview truncated · {}</div>"#,
                    escape_html(&format!("Showing first {} lines", config.max_lines))
                )
            } else {
                String::new()
            };
            let stat_text = format!("{total_lines} lines · {}", format_bytes(file_size));
            return RenderOutcome::Rendered {
                html: wrap_document_mode(
                    file_name,
                    Some((classified.language_label, stat_text.as_str())),
                    r#"<span class="badge badge-ok">Binary Plist</span>"#,
                    &truncation_banner,
                    "kind-code",
                    &body_html,
                    false,
                    config,
                ),
            };
        }
    }

    if is_likely_binary(&bytes) {
        if config.enable_binary {
            if let Ok(inspection) = inspect_binary(path, config.max_hex_bytes.max(512) as usize) {
                let body_html = render_binary_html(&inspection);
                return RenderOutcome::Rendered {
                    html: wrap_document(
                        file_name,
                        None,
                        "",
                        "",
                        "kind-structured",
                        &body_html,
                        config,
                    ),
                };
            }
        }
        return RenderOutcome::Skipped;
    }

    let truncated_by_bytes = bytes.len() > max_bytes;
    if truncated_by_bytes {
        bytes.truncate(max_bytes);
    }

    let raw_text = String::from_utf8_lossy(&bytes);
    let (content, total_lines, truncated_by_lines) =
        truncate_lines(&raw_text, config.max_lines.max(1) as usize);

    let is_markdown = classified.category == PreviewCategory::Markdown;
    let (body_html, badge_extra) = match classified.category {
        PreviewCategory::Markdown => {
            let preview_html = render_markdown(&content);
            let code_html =
                render_code_block(&content, "md", config.show_line_numbers, config.wrap_lines);
            (
                format!(
                    r#"<div class="md-view-preview">{preview_html}</div><div class="md-view-code">{code_html}</div>"#
                ),
                None,
            )
        }
        PreviewCategory::Json => render_json(&content, config),
        PreviewCategory::Config | PreviewCategory::Code => (
            render_code_block(
                &content,
                classified.syntax_token,
                config.show_line_numbers,
                config.wrap_lines,
            ),
            None,
        ),
        PreviewCategory::Archive
        | PreviewCategory::Folder
        | PreviewCategory::Binary
        | PreviewCategory::Unsupported => return RenderOutcome::Skipped,
    };

    let truncation_banner = if truncated_by_bytes || truncated_by_lines {
        let reason = if truncated_by_bytes {
            format!("Showing first {} KB", config.max_file_size_kb)
        } else {
            format!("Showing first {} lines", config.max_lines)
        };
        format!(
            r#"<div class="truncation-banner">Preview truncated · {}</div>"#,
            escape_html(&reason)
        )
    } else {
        String::new()
    };

    let extra_badge_html = badge_extra
        .map(|(text, ok)| {
            let cls = if ok { "badge badge-ok" } else { "badge badge-warn" };
            format!(r#"<span class="{cls}">{}</span>"#, escape_html(text))
        })
        .unwrap_or_default();

    let stat_text = format!("{total_lines} lines · {}", format_bytes(file_size));
    let body_class = if is_markdown {
        "kind-markdown"
    } else {
        "kind-code"
    };

    RenderOutcome::Rendered {
        html: wrap_document_mode(
            file_name,
            Some((classified.language_label, stat_text.as_str())),
            &extra_badge_html,
            &truncation_banner,
            body_class,
            &body_html,
            is_markdown,
            config,
        ),
    }
}

fn wrap_document(
    file_name: &str,
    header_info: Option<(&str, &str)>,
    extra_badge_html: &str,
    banner_html: &str,
    body_class: &str,
    body_html: &str,
    config: &QuickLookConfig,
) -> String {
    wrap_document_mode(
        file_name,
        header_info,
        extra_badge_html,
        banner_html,
        body_class,
        body_html,
        false,
        config,
    )
}

#[allow(clippy::too_many_arguments)]
fn wrap_document_mode(
    file_name: &str,
    header_info: Option<(&str, &str)>,
    extra_badge_html: &str,
    banner_html: &str,
    body_class: &str,
    body_html: &str,
    include_md_toggle: bool,
    config: &QuickLookConfig,
) -> String {
    let md_radios = if include_md_toggle {
        r#"<input class="md-radio" type="radio" name="md-mode" id="md-mode-preview" checked>
<input class="md-radio" type="radio" name="md-mode" id="md-mode-code">"#
    } else {
        ""
    };

    let md_segmented = if include_md_toggle {
        r#"<div class="md-segmented" role="tablist" aria-label="Markdown view mode">
      <label class="md-seg-btn md-seg-preview" for="md-mode-preview">Preview</label>
      <label class="md-seg-btn md-seg-code" for="md-mode-code">Code</label>
    </div>"#
    } else {
        ""
    };

    let header_html = match header_info {
        Some((lang_label, stat_text)) => format!(
            r#"<header class="ql-header">
  <span class="ql-filename">{title}</span>
  <div class="ql-meta">
    <span class="badge">{lang}</span>
    {extra_badge_html}
    <span class="ql-stat">{stat}</span>
    {md_segmented}
  </div>
</header>"#,
            title = escape_html(file_name),
            lang = escape_html(lang_label),
            stat = escape_html(stat_text),
        ),
        None => String::new(),
    };

    format!(
        r#"<!DOCTYPE html>
<html lang="en" data-theme="{theme}">
<head>
<meta charset="utf-8">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; img-src data:;">
<meta name="color-scheme" content="light dark">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>{title}</title>
<style>
{css}
</style>
</head>
<body class="{body_class}">
{md_radios}
{header_html}
{banner_html}
<main class="ql-main">
{body_html}
</main>
</body>
</html>"#,
        theme = escape_html(&config.theme),
        title = escape_html(file_name),
        css = build_stylesheet(config),
    )
}

fn truncate_lines(input: &str, max_lines: usize) -> (String, usize, bool) {
    let mut lines = input.split('\n');
    let mut kept = Vec::new();
    let mut total = 0usize;
    let mut truncated = false;

    for line in &mut lines {
        total += 1;
        if kept.len() < max_lines {
            kept.push(line);
        } else {
            truncated = true;
            break;
        }
    }
    if truncated {
        total += lines.count();
    }
    (kept.join("\n"), total, truncated)
}

fn render_json(content: &str, config: &QuickLookConfig) -> (String, Option<(&'static str, bool)>) {
    match serde_json::from_str::<serde_json::Value>(content) {
        Ok(value) => {
            let pretty = serde_json::to_string_pretty(&value).unwrap_or_else(|_| content.to_string());
            let (pretty_capped, _, _) = truncate_lines(&pretty, config.max_lines.max(1) as usize);
            (
                render_code_block(&pretty_capped, "json", config.show_line_numbers, config.wrap_lines),
                Some(("Valid JSON", true)),
            )
        }
        Err(_) => (
            render_code_block(content, "json", config.show_line_numbers, config.wrap_lines),
            Some(("Raw JSON", false)),
        ),
    }
}

/// Allowlists safe URL schemes for Markdown links and embedded images.
fn sanitize_markdown_url(raw: &str, is_image: bool) -> String {
    let trimmed = raw
        .trim()
        .chars()
        .filter(|c| !c.is_control())
        .collect::<String>();
    if trimmed.is_empty() {
        return if is_image { String::new() } else { "#".into() };
    }
    let lower = trimmed.to_ascii_lowercase();
    if is_image {
        if lower.starts_with("data:image/png;")
            || lower.starts_with("data:image/jpeg;")
            || lower.starts_with("data:image/gif;")
            || lower.starts_with("data:image/webp;")
        {
            return trimmed;
        }
        return String::new();
    }
    if lower.starts_with("https://")
        || lower.starts_with("http://")
        || lower.starts_with("mailto:")
        || lower.starts_with('#')
    {
        return trimmed;
    }
    // Reject any unknown scheme (javascript:, vbscript:, data:, file:, etc.).
    if lower.contains(':') {
        return "#".into();
    }
    trimmed
}

fn render_markdown(markdown: &str) -> String {
    let mut options = Options::empty();
    options.insert(Options::ENABLE_TABLES);
    options.insert(Options::ENABLE_STRIKETHROUGH);
    options.insert(Options::ENABLE_TASKLISTS);

    let parser = Parser::new_ext(markdown, options);
    let mut events = Vec::new();
    let mut in_code_block = false;
    let mut code_lang = String::new();
    let mut code_buf = String::new();

    for event in parser {
        match event {
            Event::Start(Tag::CodeBlock(kind)) => {
                in_code_block = true;
                code_buf.clear();
                code_lang = match kind {
                    CodeBlockKind::Fenced(lang) => lang
                        .split_whitespace()
                        .next()
                        .unwrap_or_default()
                        .to_ascii_lowercase(),
                    CodeBlockKind::Indented => String::new(),
                };
            }
            Event::End(TagEnd::CodeBlock) => {
                if in_code_block {
                    let token = if code_lang.is_empty() {
                        "txt"
                    } else {
                        code_lang.as_str()
                    };
                    let highlighted = highlight_inner_html(&code_buf, token);
                    let lang_attr = if code_lang.is_empty() {
                        String::new()
                    } else {
                        format!(r#" data-lang="{}""#, escape_html(&code_lang))
                    };
                    let block = format!(
                        r#"<pre class="md-code"{lang_attr}><code>{highlighted}</code></pre>"#
                    );
                    events.push(Event::Html(block.into()));
                    in_code_block = false;
                    code_lang.clear();
                    code_buf.clear();
                }
            }
            Event::Text(text) if in_code_block => {
                code_buf.push_str(&text);
            }
            Event::Html(raw) | Event::InlineHtml(raw) => {
                if !in_code_block {
                    // Escape untrusted raw HTML inside Markdown instead of injecting it verbatim.
                    events.push(Event::Text(raw));
                }
            }
            Event::Start(Tag::Link {
                link_type,
                dest_url,
                title,
                id,
            }) => {
                if !in_code_block {
                    events.push(Event::Start(Tag::Link {
                        link_type,
                        dest_url: sanitize_markdown_url(&dest_url, false).into(),
                        title,
                        id,
                    }));
                }
            }
            Event::Start(Tag::Image {
                link_type,
                dest_url,
                title,
                id,
            }) => {
                if !in_code_block {
                    events.push(Event::Start(Tag::Image {
                        link_type,
                        dest_url: sanitize_markdown_url(&dest_url, true).into(),
                        title,
                        id,
                    }));
                }
            }
            other => {
                if !in_code_block {
                    events.push(other);
                }
            }
        }
    }

    let mut out = String::new();
    html::push_html(&mut out, events.into_iter());
    format!(r#"<article class="markdown-body">{out}</article>"#)
}

fn render_code_block(
    content: &str,
    syntax_token: &str,
    show_line_numbers: bool,
    wrap_lines: bool,
) -> String {
    let inner = highlight_inner_html(content, syntax_token);
    let wrap_class = if wrap_lines { " wrap" } else { "" };

    if !show_line_numbers {
        return format!(r#"<pre class="code-plain{wrap_class}"><code>{inner}</code></pre>"#);
    }

    let balanced_lines = balance_html_lines(&inner);
    let mut rows = String::with_capacity(inner.len() + balanced_lines.len() * 64);
    for (idx, line) in balanced_lines.into_iter().enumerate() {
        let line_no = idx + 1;
        rows.push_str(&format!(
            r#"<div class="code-line"><span class="ln">{line_no}</span><span class="lc">{line}</span></div>"#
        ));
    }
    format!(r#"<div class="code-table{wrap_class}">{rows}</div>"#)
}

/// Closes open `<span>` tags before each newline and reopens them on the next line
/// so flexbox `.code-line` rows never suffer unclosed cross-line spans.
pub(crate) fn balance_html_lines(highlighted: &str) -> Vec<String> {
    let mut result = Vec::new();
    let mut open_stack: Vec<String> = Vec::new();

    for raw_line in highlighted.split('\n') {
        let mut line = String::with_capacity(raw_line.len() + open_stack.len() * 24);
        for tag in &open_stack {
            line.push_str(tag);
        }
        line.push_str(raw_line);

        let mut cursor = raw_line;
        while let Some(lt) = cursor.find('<') {
            let rest = &cursor[lt..];
            let Some(gt) = rest.find('>') else {
                break;
            };
            let tag = &rest[..=gt];
            if tag.starts_with("<span") {
                open_stack.push(tag.to_string());
            } else if tag == "</span>" {
                let _ = open_stack.pop();
            }
            cursor = &rest[gt + 1..];
        }

        for _ in 0..open_stack.len() {
            line.push_str("</span>");
        }
        result.push(line);
    }
    result
}

fn highlight_inner_html(content: &str, syntax_token: &str) -> String {
    if syntax_token.eq_ignore_ascii_case("toml") {
        return highlight_toml(content);
    }
    if syntax_token.eq_ignore_ascii_case("txt") {
        return escape_html(content);
    }

    let ss = syntax_set();
    let syntax = resolve_syntax(ss, syntax_token);
    let mut generator =
        ClassedHTMLGenerator::new_with_class_style(syntax, ss, ClassStyle::Spaced);
    for line in LinesWithEndings::from(content) {
        let _ = generator.parse_html_for_line_which_includes_newline(line);
    }
    generator.finalize()
}

fn resolve_syntax<'a>(ss: &'a SyntaxSet, token: &str) -> &'a SyntaxReference {
    ss.find_syntax_by_token(token)
        .or_else(|| match token.to_ascii_lowercase().as_str() {
            "ts" | "tsx" | "mts" | "cts" | "jsx" | "mjs" | "cjs" => {
                ss.find_syntax_by_extension("js")
            }
            "swift" => ss
                .find_syntax_by_token("rust")
                .or_else(|| ss.find_syntax_by_extension("c")),
            "yaml" | "yml" => ss.find_syntax_by_extension("yaml"),
            "ini" | "conf" | "cfg" | "properties" => ss.find_syntax_by_extension("ini"),
            "sh" | "bash" | "zsh" | "fish" => ss.find_syntax_by_extension("sh"),
            _ => None,
        })
        .unwrap_or_else(|| ss.find_syntax_plain_text())
}

/// Lightweight built-in TOML highlighter reusing standard syntect CSS class names.
fn highlight_toml(content: &str) -> String {
    let mut out = String::with_capacity(content.len() * 2);
    for (idx, line) in content.split('\n').enumerate() {
        if idx > 0 {
            out.push('\n');
        }
        let trimmed = line.trim_start();
        let leading_ws = &line[..line.len() - trimmed.len()];
        out.push_str(&escape_html(leading_ws));

        if trimmed.starts_with('#') {
            out.push_str(&format!(
                r#"<span class="comment">{}</span>"#,
                escape_html(trimmed)
            ));
            continue;
        }
        if trimmed.starts_with('[') && trimmed.contains(']') {
            out.push_str(&format!(
                r#"<span class="entity name section">{}</span>"#,
                escape_html(trimmed)
            ));
            continue;
        }
        if let Some(eq_pos) = trimmed.find('=') {
            let (key, rest) = trimmed.split_at(eq_pos);
            let value = &rest[1..];
            out.push_str(&format!(
                r#"<span class="variable other member">{}</span>="#,
                escape_html(key)
            ));
            out.push_str(&highlight_toml_value(value));
            continue;
        }
        out.push_str(&escape_html(trimmed));
    }
    out
}

fn highlight_toml_value(raw: &str) -> String {
    let trimmed = raw.trim_start();
    let leading_ws = &raw[..raw.len() - trimmed.len()];
    let mut out = escape_html(leading_ws);

    let (val_part, comment_part) = split_toml_comment(trimmed);
    let val_trimmed = val_part.trim_end();
    let trailing_ws = &val_part[val_trimmed.len()..];

    if (val_trimmed.starts_with('"') && val_trimmed.ends_with('"'))
        || (val_trimmed.starts_with('\'') && val_trimmed.ends_with('\''))
    {
        out.push_str(&format!(
            r#"<span class="string quoted">{}</span>"#,
            escape_html(val_trimmed)
        ));
    } else if val_trimmed == "true" || val_trimmed == "false" {
        out.push_str(&format!(
            r#"<span class="constant language boolean">{}</span>"#,
            escape_html(val_trimmed)
        ));
    } else if !val_trimmed.is_empty()
        && val_trimmed
            .chars()
            .all(|c| c.is_ascii_digit() || c == '.' || c == '_' || c == '-' || c == '+')
    {
        out.push_str(&format!(
            r#"<span class="constant numeric">{}</span>"#,
            escape_html(val_trimmed)
        ));
    } else if val_trimmed.starts_with('[') {
        out.push_str(&highlight_toml_inline_array(val_trimmed));
    } else {
        out.push_str(&escape_html(val_trimmed));
    }

    out.push_str(&escape_html(trailing_ws));
    if let Some(comment) = comment_part {
        out.push_str(&format!(
            r#"<span class="comment">{}</span>"#,
            escape_html(comment)
        ));
    }
    out
}

fn highlight_toml_inline_array(array: &str) -> String {
    let mut out = String::with_capacity(array.len() * 2);
    let mut chars = array.char_indices().peekable();
    while let Some((i, ch)) = chars.next() {
        if ch == '"' || ch == '\'' {
            let quote = ch;
            let start = i;
            let mut end = array.len();
            while let Some((j, c2)) = chars.next() {
                if c2 == '\\' && quote == '"' {
                    let _ = chars.next();
                    continue;
                }
                if c2 == quote {
                    end = j + c2.len_utf8();
                    break;
                }
            }
            out.push_str(&format!(
                r#"<span class="string quoted">{}</span>"#,
                escape_html(&array[start..end])
            ));
        } else {
            out.push_str(&escape_html(&ch.to_string()));
        }
    }
    out
}

fn split_toml_comment(input: &str) -> (&str, Option<&str>) {
    let mut in_double = false;
    let mut in_single = false;
    let mut escaped = false;

    for (idx, ch) in input.char_indices() {
        if escaped {
            escaped = false;
            continue;
        }
        if in_double && ch == '\\' {
            escaped = true;
            continue;
        }
        if !in_single && ch == '"' {
            in_double = !in_double;
        } else if !in_double && ch == '\'' {
            in_single = !in_single;
        } else if !in_double && !in_single && ch == '#' {
            return (&input[..idx], Some(&input[idx..]));
        }
    }
    (input, None)
}

fn build_stylesheet(config: &QuickLookConfig) -> String {
    let ts = theme_set();
    let light_theme = ts
        .themes
        .get("InspiredGitHub")
        .or_else(|| ts.themes.values().next());
    let dark_theme = ts
        .themes
        .get("base16-ocean.dark")
        .or_else(|| ts.themes.values().next());

    let light_syntax_css = light_theme
        .and_then(|t| css_for_theme_with_class_style(t, ClassStyle::Spaced).ok())
        .unwrap_or_default();
    let dark_syntax_css = dark_theme
        .and_then(|t| css_for_theme_with_class_style(t, ClassStyle::Spaced).ok())
        .unwrap_or_default();

    // Isolate light and dark syntax rules inside media queries so light colors never bleed into dark mode.
    let theme_vars = match config.theme.as_str() {
        "light" => format!("{LIGHT_VARS}\n{light_syntax_css}\n{LIGHT_SYNTAX_OVERRIDES}"),
        "dark" => format!("{DARK_VARS}\n{dark_syntax_css}\n{DARK_SYNTAX_OVERRIDES}"),
        _ => format!(
            "@media (prefers-color-scheme: light) {{\n{LIGHT_VARS}\n{light_syntax_css}\n{LIGHT_SYNTAX_OVERRIDES}\n}}\n@media (prefers-color-scheme: dark) {{\n{DARK_VARS}\n{dark_syntax_css}\n{DARK_SYNTAX_OVERRIDES}\n}}"
        ),
    };

    format!(
        r#"
:root {{
  --ql-font-size: {font_size}px;
}}
{theme_vars}
* {{ box-sizing: border-box; }}
html, body {{
  margin: 0;
  padding: 0;
  background: var(--bg);
  color: var(--fg);
  font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", sans-serif;
  -webkit-font-smoothing: antialiased;
}}
.ql-header {{
  position: sticky;
  top: 0;
  z-index: 10;
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 12px;
  padding: 8px 16px;
  background: var(--header-bg);
  border-bottom: 1px solid var(--border);
  backdrop-filter: blur(18px);
  -webkit-backdrop-filter: blur(18px);
}}
.ql-filename {{
  font-size: 12.5px;
  font-weight: 600;
  overflow: hidden;
  text-overflow: ellipsis;
  white-space: nowrap;
}}
.ql-meta {{
  display: flex;
  align-items: center;
  gap: 8px;
  flex-shrink: 0;
  font-size: 11px;
  color: var(--muted);
}}
.badge {{
  padding: 2px 7px;
  border-radius: 5px;
  background: var(--badge-bg);
  color: var(--badge-fg);
  font-weight: 600;
  font-size: 10.5px;
}}
.badge-ok {{
  background: var(--ok-bg);
  color: var(--ok-fg);
}}
.badge-warn {{
  background: var(--warn-bg);
  color: var(--warn-fg);
}}
.truncation-banner {{
  padding: 6px 14px;
  font-size: 11px;
  color: var(--warn-fg);
  background: var(--warn-bg);
  border-bottom: 1px solid var(--border);
}}
.kind-code .ql-main {{
  padding: 8px 0 24px;
}}
.kind-markdown .ql-main {{
  padding: 18px 28px 36px;
  max-width: 820px;
  margin: 0 auto;
}}
/* Pure-CSS Markdown Preview | Code segmented control (zero JS inside Quick Look) */
.md-radio {{
  position: absolute;
  opacity: 0;
  pointer-events: none;
  width: 0;
  height: 0;
}}
.md-segmented {{
  display: inline-flex;
  align-items: center;
  padding: 2px;
  border-radius: 7px;
  background: var(--seg-track);
  border: 1px solid var(--border);
  gap: 1px;
}}
.md-seg-btn {{
  padding: 2px 10px;
  border-radius: 5px;
  font-size: 11px;
  font-weight: 560;
  color: var(--muted);
  cursor: pointer;
  user-select: none;
  -webkit-user-select: none;
  transition: background 120ms ease, color 120ms ease;
}}
.md-seg-btn:hover {{
  color: var(--fg);
}}
.md-view-code {{ display: none; }}
#md-mode-preview:checked ~ .ql-header .md-seg-preview,
#md-mode-code:checked ~ .ql-header .md-seg-code {{
  background: var(--seg-active);
  color: var(--fg);
  box-shadow: 0 1px 2px rgba(0, 0, 0, 0.14);
}}
#md-mode-code:checked ~ .ql-main {{
  max-width: none;
  padding: 8px 0 24px;
}}
#md-mode-code:checked ~ .ql-main .md-view-preview {{ display: none; }}
#md-mode-code:checked ~ .ql-main .md-view-code {{ display: block; }}
.code-plain, .code-table {{
  margin: 0;
  font-family: "SF Mono", ui-monospace, Menlo, monospace;
  font-size: var(--ql-font-size);
  line-height: 1.55;
  overflow-x: auto;
  tab-size: 4;
}}
.code-plain {{
  padding: 0 16px;
  white-space: pre;
}}
.code-plain.wrap {{
  white-space: pre-wrap;
  word-break: break-word;
}}
.code-line {{
  display: flex;
  align-items: baseline;
  padding: 0 16px 0 0;
  min-height: 1.55em;
}}
.code-line:hover {{
  background: var(--line-hover);
}}
.ln {{
  flex: 0 0 46px;
  padding-right: 12px;
  text-align: right;
  user-select: none;
  -webkit-user-select: none;
  color: var(--ln-fg);
  font-size: calc(var(--ql-font-size) - 1px);
}}
.lc {{
  flex: 1 1 auto;
  min-width: 0;
  text-align: left;
  white-space: pre;
}}
.code-table.wrap .lc {{
  white-space: pre-wrap;
  word-break: break-word;
}}
.markdown-body {{
  font-size: calc(var(--ql-font-size) + 1px);
  line-height: 1.65;
}}
.markdown-body h1, .markdown-body h2, .markdown-body h3, .markdown-body h4 {{
  margin-top: 1.25em;
  margin-bottom: 0.45em;
  font-weight: 650;
  line-height: 1.25;
}}
.markdown-body h1 {{ font-size: 1.65em; padding-bottom: 0.22em; border-bottom: 1px solid var(--border); }}
.markdown-body h2 {{ font-size: 1.3em; padding-bottom: 0.18em; border-bottom: 1px solid var(--border); }}
.markdown-body p, .markdown-body ul, .markdown-body ol, .markdown-body blockquote {{
  margin: 0.65em 0;
}}
.markdown-body a {{ color: var(--accent); text-decoration: none; }}
.markdown-body a:hover {{ text-decoration: underline; }}
.markdown-body code {{
  font-family: "SF Mono", ui-monospace, Menlo, monospace;
  font-size: 0.9em;
  padding: 1px 5px;
  border-radius: 4px;
  background: var(--inline-code-bg);
}}
.markdown-body pre.md-code {{
  margin: 0.85em 0;
  padding: 12px 14px;
  border-radius: 8px;
  border: 1px solid var(--border);
  background: var(--code-bg);
  overflow-x: auto;
  font-family: "SF Mono", ui-monospace, Menlo, monospace;
  font-size: var(--ql-font-size);
  line-height: 1.5;
}}
.markdown-body pre.md-code code {{ padding: 0; background: transparent; }}
.markdown-body blockquote {{
  margin-left: 0;
  padding: 2px 14px;
  border-left: 3px solid var(--border-strong);
  color: var(--muted);
}}
.markdown-body table {{
  width: 100%;
  border-collapse: collapse;
  margin: 1em 0;
  font-size: 0.94em;
}}
.markdown-body th, .markdown-body td {{
  padding: 7px 10px;
  border: 1px solid var(--border);
  text-align: left;
}}
.markdown-body th {{ background: var(--header-bg); font-weight: 600; }}
.markdown-body hr {{ border: none; border-top: 1px solid var(--border); margin: 1.4em 0; }}
.markdown-body img {{ max-width: 100%; border-radius: 6px; }}

/* Structured Finder / BetterZip / Binary Inspector styles */
.kind-structured .ql-main {{ padding: 0 0 28px; }}
.ql-stats-strip {{
  position: sticky;
  top: 0;
  z-index: 10;
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  gap: 10px 14px;
  padding: 9px 14px;
  font-size: 11.5px;
  color: var(--muted);
  border-bottom: 1px solid var(--border);
  background: var(--header-bg);
  backdrop-filter: blur(18px);
  -webkit-backdrop-filter: blur(18px);
}}
.ql-stats-strip strong {{ color: var(--fg); font-weight: 600; }}
.ql-stats-sep {{ opacity: 0.45; }}
.ql-note-banner {{
  padding: 8px 14px;
  font-size: 12px;
  color: var(--muted);
  background: var(--code-bg);
  border-bottom: 1px solid var(--border);
}}
.ql-empty {{
  padding: 36px 16px;
  text-align: center;
  font-size: 13px;
  color: var(--muted);
}}
.ql-table {{
  width: 100%;
  border-collapse: collapse;
  font-size: 12.5px;
}}
.ql-table thead th {{
  position: sticky;
  top: 36px;
  z-index: 5;
  background: var(--header-bg);
  color: var(--muted);
  font-weight: 600;
  font-size: 10.5px;
  text-transform: uppercase;
  letter-spacing: 0.04em;
  padding: 6px 12px;
  border-bottom: 1px solid var(--border);
  text-align: left;
  backdrop-filter: blur(12px);
  -webkit-backdrop-filter: blur(12px);
}}
.ql-table tbody tr:nth-child(even) {{ background: var(--zebra-bg); }}
.ql-table tbody tr:hover {{ background: var(--line-hover); }}
.ql-table tbody td {{
  padding: 5px 12px;
  border-bottom: 1px solid var(--border-subtle);
  vertical-align: middle;
}}
.ql-name-cell {{
  display: flex;
  align-items: center;
  gap: 7px;
  min-width: 0;
}}
.ql-name-text {{
  overflow: hidden;
  text-overflow: ellipsis;
  white-space: nowrap;
}}
.ql-row-dir .ql-name-text {{ font-weight: 560; }}
.ql-tree-guide {{
  display: inline-block;
  flex-shrink: 0;
  border-left: 1px solid var(--border);
  height: 20px;
  margin-left: 7px;
  margin-right: 7px;
}}
.ql-svg-icon {{
  width: 15px;
  height: 15px;
  flex-shrink: 0;
  display: block;
}}
.col-kind {{
  color: var(--muted);
  font-size: 11.5px;
  white-space: nowrap;
  width: 110px;
}}
.col-size, .col-date, .col-ratio {{
  text-align: right;
  white-space: nowrap;
  color: var(--muted);
  font-size: 11.5px;
  font-variant-numeric: tabular-nums;
}}
.ql-table thead .col-size,
.ql-table thead .col-date,
.ql-table thead .col-ratio {{ text-align: right; }}
.ql-readme-card {{
  margin: 18px 16px 0;
  border: 1px solid var(--border);
  border-radius: 10px;
  background: var(--code-bg);
  overflow: hidden;
}}
.ql-readme-header {{
  display: flex;
  align-items: center;
  gap: 6px;
  padding: 8px 14px;
  font-size: 11px;
  font-weight: 600;
  color: var(--muted);
  background: var(--header-bg);
  border-bottom: 1px solid var(--border);
}}
.ql-readme-body {{
  padding: 12px 18px 16px;
}}

/* Binary & Hex Inspector */
.bin-card {{
  padding: 14px 16px;
  background: var(--code-bg);
  border-bottom: 1px solid var(--border);
}}
.bin-grid {{
  display: grid;
  grid-template-columns: repeat(auto-fit, minmax(150px, 1fr));
  gap: 10px 16px;
}}
.bin-kv {{
  display: flex;
  flex-direction: column;
  gap: 2px;
  font-size: 12.5px;
}}
.bin-label {{
  font-size: 10px;
  text-transform: uppercase;
  letter-spacing: 0.04em;
  color: var(--muted);
  font-weight: 600;
}}
.bin-row {{
  margin-top: 10px;
  display: flex;
  flex-direction: column;
  gap: 5px;
}}
.bin-pills {{
  display: flex;
  flex-wrap: wrap;
  gap: 5px;
}}
.bin-pill {{
  font-family: "SF Mono", ui-monospace, Menlo, monospace;
  font-size: 10.5px;
  padding: 2px 7px;
  border-radius: 5px;
  background: var(--badge-bg);
  color: var(--badge-fg);
}}
.bin-note {{
  margin-top: 8px;
  font-size: 11.5px;
  color: var(--muted);
  font-family: "SF Mono", ui-monospace, Menlo, monospace;
  word-break: break-all;
}}
.bin-details {{
  margin-top: 10px;
  font-size: 12px;
}}
.bin-details summary {{
  cursor: pointer;
  color: var(--accent);
  font-weight: 550;
}}
.bin-dylib-list {{
  margin: 6px 0 0;
  padding-left: 18px;
  font-family: "SF Mono", ui-monospace, Menlo, monospace;
  font-size: 11px;
  color: var(--muted);
  line-height: 1.6;
}}
.hex-wrap {{
  padding: 8px 14px 20px;
  font-family: "SF Mono", ui-monospace, Menlo, monospace;
  font-size: 11.5px;
  line-height: 1.6;
  overflow-x: auto;
}}
.hex-header, .hex-row {{
  display: flex;
  align-items: center;
  gap: 16px;
  white-space: pre;
}}
.hex-header {{
  padding-bottom: 5px;
  margin-bottom: 4px;
  border-bottom: 1px solid var(--border);
  color: var(--muted);
  font-size: 10.5px;
  font-weight: 600;
}}
.hex-row:hover {{ background: var(--line-hover); }}
.hex-off {{ color: var(--ln-fg); width: 62px; flex-shrink: 0; }}
.hex-bytes {{ flex: 0 0 auto; }}
.hex-ascii {{ color: var(--fg); opacity: 0.9; padding-left: 8px; border-left: 1px solid var(--border); }}
.hx-nul {{ color: var(--ln-fg); opacity: 0.55; }}
.hx-asc {{ color: var(--accent); }}
.hx-hi {{ color: var(--fg); }}
.hx-dot {{ color: var(--ln-fg); opacity: 0.55; }}
"#,
        font_size = config.font_size_px,
    )
}

const LIGHT_VARS: &str = r#"
:root {
  --bg: #ffffff;
  --fg: #1d1d1f;
  --muted: #6e6e73;
  --header-bg: rgba(246, 246, 248, 0.9);
  --border: #e5e5ea;
  --border-subtle: rgba(0, 0, 0, 0.055);
  --border-strong: #c7c7cc;
  --code-bg: #f6f8fa;
  --inline-code-bg: rgba(120, 120, 128, 0.12);
  --zebra-bg: rgba(0, 0, 0, 0.018);
  --line-hover: rgba(0, 122, 255, 0.06);
  --ln-fg: #aeaeb2;
  --badge-bg: rgba(0, 0, 0, 0.06);
  --badge-fg: #3a3a3c;
  --seg-track: rgba(0, 0, 0, 0.06);
  --seg-active: #ffffff;
  --ok-bg: rgba(52, 199, 89, 0.14);
  --ok-fg: #1f7a38;
  --warn-bg: rgba(255, 149, 0, 0.14);
  --warn-fg: #a15c00;
  --accent: #007aff;
}
"#;

const DARK_VARS: &str = r#"
:root {
  --bg: #1c1c1e;
  --fg: #e6edf3;
  --muted: #98989d;
  --header-bg: rgba(38, 38, 41, 0.92);
  --border: #38383a;
  --border-subtle: rgba(255, 255, 255, 0.06);
  --border-strong: #545458;
  --code-bg: #232427;
  --inline-code-bg: rgba(142, 142, 147, 0.22);
  --zebra-bg: rgba(255, 255, 255, 0.022);
  --line-hover: rgba(64, 156, 255, 0.1);
  --ln-fg: #6e6e73;
  --badge-bg: rgba(255, 255, 255, 0.1);
  --badge-fg: #e5e5ea;
  --seg-track: rgba(255, 255, 255, 0.08);
  --seg-active: rgba(255, 255, 255, 0.22);
  --ok-bg: rgba(48, 209, 88, 0.18);
  --ok-fg: #63e084;
  --warn-bg: rgba(255, 159, 10, 0.18);
  --warn-fg: #ffc062;
  --accent: #409cff;
}
"#;

const LIGHT_SYNTAX_OVERRIDES: &str = r#"
.code { color: #1d1d1f; background-color: transparent !important; }
.meta.structure.dictionary.key.json,
.meta.structure.dictionary.key.json .string.quoted,
.entity.name.section { color: #6f42c1; font-weight: 600; }
.variable.other.member { color: #0550ae; }
.string.quoted { color: #0a6c3a; }
.constant.language.boolean, .constant.numeric { color: #c43d0e; }
.keyword { color: #cf222e; }
.comment { color: #6e7781; font-style: italic; }
"#;

const DARK_SYNTAX_OVERRIDES: &str = r#"
.code { color: #e6edf3; background-color: transparent !important; }
.source.json .string.quoted,
.meta.structure.dictionary.value.json .string.quoted { color: #a5d6a7; }
.meta.structure.dictionary.key.json,
.meta.structure.dictionary.key.json .string.quoted,
.support.type.property-name { color: #79c0ff !important; }
.entity.name.section { color: #d2a8ff !important; font-weight: 600; }
.variable.other.member { color: #79c0ff !important; }
.string.quoted { color: #a5d6a7; }
.constant.language.boolean,
.constant.language.json,
.constant.numeric { color: #ffa657 !important; }
.keyword, .storage.type, .storage.modifier { color: #ff7b72 !important; }
.entity.name.function, .support.function { color: #d2a8ff !important; }
.entity.name.type, .support.type { color: #79c0ff !important; }
.comment { color: #8b949e !important; font-style: italic; }
.punctuation.definition.string,
.punctuation.separator,
.punctuation.section { color: #c9d1d9; }
"#;

/// Decodes a binary property list (`bplist*`) into pretty-printed XML text when within `max_bytes`.
pub(crate) fn decode_binary_plist(path: &Path, max_bytes: usize) -> Option<String> {
    if std::fs::metadata(path).ok()?.len() > max_bytes as u64 {
        return None;
    }
    let value = plist::Value::from_file(path).ok()?;
    let mut buf = Vec::new();
    value.to_writer_xml(&mut buf).ok()?;
    String::from_utf8(buf).ok()
}

pub(crate) fn escape_html(input: &str) -> String {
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

pub(crate) fn format_bytes(bytes: u64) -> String {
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

/// Crisp macOS-style blue folder inline SVG icon.
pub(crate) fn folder_icon_svg() -> &'static str {
    r##"<svg class="ql-svg-icon" viewBox="0 0 16 16" fill="none" aria-hidden="true"><path d="M1.5 3.75A1.25 1.25 0 0 1 2.75 2.5h3.1l1.4 1.5h6a1.25 1.25 0 0 1 1.25 1.25v7a1.25 1.25 0 0 1-1.25 1.25H2.75A1.25 1.25 0 0 1 1.5 12.25v-8.5Z" fill="#5AC8FA"/><path d="M1.5 5.25h13v7a1.25 1.25 0 0 1-1.25 1.25H2.75A1.25 1.25 0 0 1 1.5 12.25v-7Z" fill="#0A84FF"/></svg>"##
}

/// Crisp color-coded inline SVG file icon based on extension.
pub(crate) fn file_icon_svg(name: &str, is_symlink: bool) -> &'static str {
    if is_symlink {
        return r##"<svg class="ql-svg-icon" viewBox="0 0 16 16" fill="none" aria-hidden="true"><rect x="2.5" y="1.5" width="11" height="13" rx="1.8" fill="#8E8E93" fill-opacity="0.22" stroke="#8E8E93"/><path d="M5.5 10.5 10.5 5.5M10.5 5.5H6.8M10.5 5.5V9.2" stroke="#8E8E93" stroke-width="1.3" stroke-linecap="round" stroke-linejoin="round"/></svg>"##;
    }
    let ext = Path::new(name)
        .extension()
        .and_then(|s| s.to_str())
        .unwrap_or_default()
        .to_ascii_lowercase();
    let accent = match ext.as_str() {
        "rs" => "#F97316",
        "swift" => "#FF5E3A",
        "ts" | "tsx" | "js" | "jsx" => "#3B82F6",
        "py" => "#EAB308",
        "md" | "markdown" => "#6366F1",
        "json" | "jsonc" => "#10B981",
        "toml" | "yaml" | "yml" | "ini" | "conf" => "#A855F7",
        "zip" | "tar" | "gz" | "tgz" | "bz2" | "xz" | "zst" | "rar" => "#F59E0B",
        "png" | "jpg" | "jpeg" | "gif" | "webp" | "svg" => "#EC4899",
        "dylib" | "so" | "a" | "o" | "wasm" | "exe" | "dll" | "bin" => "#64748B",
        _ => "#8E8E93",
    };
    match accent {
        "#F97316" => r##"<svg class="ql-svg-icon" viewBox="0 0 16 16" fill="none" aria-hidden="true"><path d="M3 2.5A1.5 1.5 0 0 1 4.5 1h5L13 4.5v9A1.5 1.5 0 0 1 11.5 15h-7A1.5 1.5 0 0 1 3 13.5v-11Z" fill="#F97316" fill-opacity="0.2" stroke="#F97316" stroke-width="1.1"/></svg>"##,
        "#FF5E3A" => r##"<svg class="ql-svg-icon" viewBox="0 0 16 16" fill="none" aria-hidden="true"><path d="M3 2.5A1.5 1.5 0 0 1 4.5 1h5L13 4.5v9A1.5 1.5 0 0 1 11.5 15h-7A1.5 1.5 0 0 1 3 13.5v-11Z" fill="#FF5E3A" fill-opacity="0.2" stroke="#FF5E3A" stroke-width="1.1"/></svg>"##,
        "#3B82F6" => r##"<svg class="ql-svg-icon" viewBox="0 0 16 16" fill="none" aria-hidden="true"><path d="M3 2.5A1.5 1.5 0 0 1 4.5 1h5L13 4.5v9A1.5 1.5 0 0 1 11.5 15h-7A1.5 1.5 0 0 1 3 13.5v-11Z" fill="#3B82F6" fill-opacity="0.2" stroke="#3B82F6" stroke-width="1.1"/></svg>"##,
        "#EAB308" => r##"<svg class="ql-svg-icon" viewBox="0 0 16 16" fill="none" aria-hidden="true"><path d="M3 2.5A1.5 1.5 0 0 1 4.5 1h5L13 4.5v9A1.5 1.5 0 0 1 11.5 15h-7A1.5 1.5 0 0 1 3 13.5v-11Z" fill="#EAB308" fill-opacity="0.2" stroke="#EAB308" stroke-width="1.1"/></svg>"##,
        "#6366F1" => r##"<svg class="ql-svg-icon" viewBox="0 0 16 16" fill="none" aria-hidden="true"><path d="M3 2.5A1.5 1.5 0 0 1 4.5 1h5L13 4.5v9A1.5 1.5 0 0 1 11.5 15h-7A1.5 1.5 0 0 1 3 13.5v-11Z" fill="#6366F1" fill-opacity="0.2" stroke="#6366F1" stroke-width="1.1"/></svg>"##,
        "#10B981" => r##"<svg class="ql-svg-icon" viewBox="0 0 16 16" fill="none" aria-hidden="true"><path d="M3 2.5A1.5 1.5 0 0 1 4.5 1h5L13 4.5v9A1.5 1.5 0 0 1 11.5 15h-7A1.5 1.5 0 0 1 3 13.5v-11Z" fill="#10B981" fill-opacity="0.2" stroke="#10B981" stroke-width="1.1"/></svg>"##,
        "#A855F7" => r##"<svg class="ql-svg-icon" viewBox="0 0 16 16" fill="none" aria-hidden="true"><path d="M3 2.5A1.5 1.5 0 0 1 4.5 1h5L13 4.5v9A1.5 1.5 0 0 1 11.5 15h-7A1.5 1.5 0 0 1 3 13.5v-11Z" fill="#A855F7" fill-opacity="0.2" stroke="#A855F7" stroke-width="1.1"/></svg>"##,
        "#F59E0B" => r##"<svg class="ql-svg-icon" viewBox="0 0 16 16" fill="none" aria-hidden="true"><rect x="2" y="2.5" width="12" height="11" rx="2" fill="#F59E0B" fill-opacity="0.2" stroke="#F59E0B" stroke-width="1.1"/><path d="M8 2.5v11M6.5 5h3M6.5 7.5h3M6.5 10h3" stroke="#F59E0B" stroke-width="1"/></svg>"##,
        "#EC4899" => r##"<svg class="ql-svg-icon" viewBox="0 0 16 16" fill="none" aria-hidden="true"><path d="M3 2.5A1.5 1.5 0 0 1 4.5 1h5L13 4.5v9A1.5 1.5 0 0 1 11.5 15h-7A1.5 1.5 0 0 1 3 13.5v-11Z" fill="#EC4899" fill-opacity="0.2" stroke="#EC4899" stroke-width="1.1"/></svg>"##,
        "#64748B" => r##"<svg class="ql-svg-icon" viewBox="0 0 16 16" fill="none" aria-hidden="true"><rect x="2" y="2" width="12" height="12" rx="2" fill="#64748B" fill-opacity="0.2" stroke="#64748B" stroke-width="1.1"/><path d="M5 6h2M9 6h2M5 9h6" stroke="#64748B" stroke-width="1.2" stroke-linecap="round"/></svg>"##,
        _ => r##"<svg class="ql-svg-icon" viewBox="0 0 16 16" fill="none" aria-hidden="true"><path d="M3 2.5A1.5 1.5 0 0 1 4.5 1h5L13 4.5v9A1.5 1.5 0 0 1 11.5 15h-7A1.5 1.5 0 0 1 3 13.5v-11Z" fill="#8E8E93" fill-opacity="0.16" stroke="#8E8E93" stroke-width="1.1"/></svg>"##,
    }
}

/// Human-readable short kind label for table `Kind` columns.
pub(crate) fn file_kind_label(name: &str, is_dir: bool) -> String {
    if is_dir {
        return "Folder".into();
    }
    let ext = Path::new(name)
        .extension()
        .and_then(|s| s.to_str())
        .unwrap_or_default()
        .to_ascii_lowercase();
    match ext.as_str() {
        "rs" => "Rust".into(),
        "swift" => "Swift".into(),
        "ts" | "tsx" => "TypeScript".into(),
        "js" | "jsx" => "JavaScript".into(),
        "py" => "Python".into(),
        "md" | "markdown" => "Markdown".into(),
        "json" | "jsonc" => "JSON".into(),
        "toml" => "TOML".into(),
        "yaml" | "yml" => "YAML".into(),
        "zip" | "tar" | "gz" | "tgz" | "bz2" | "xz" | "zst" | "rar" => "Archive".into(),
        "dylib" | "so" | "a" | "o" | "wasm" | "exe" | "dll" | "bin" => "Binary".into(),
        "png" | "jpg" | "jpeg" | "gif" | "webp" | "svg" => "Image".into(),
        "txt" => "Text".into(),
        "" => "File".into(),
        other => other.to_ascii_uppercase(),
    }
}
