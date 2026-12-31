//! Homebrew Cask JSON v2 parser and `.app` matching engine.
//!
//! Parses `brew info --cask --json=v2 --installed` output safely, supporting Homebrew's
//! polymorphic string-or-array fields (`quit`, `pkgutil`, `launchctl`, `trash`, `rmdir`, `delete`).
//! For security, `zap.script` entries are **never** emitted as executable or deletion targets;
//! only `has_zap_script` is recorded as an informational flag.

use serde::{Deserialize, Serialize};
use serde_json::Value;

/// Normalized representation of an installed Homebrew Cask.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Default)]
pub struct BrewCaskRecord {
    pub token: String,
    pub tap: String,
    pub installed_version: String,
    #[serde(default)]
    pub names: Vec<String>,
    #[serde(default)]
    pub app_targets: Vec<String>,
    #[serde(default)]
    pub quit_ids: Vec<String>,
    #[serde(default)]
    pub pkgutil_ids: Vec<String>,
    #[serde(default)]
    pub launchctl_ids: Vec<String>,
    #[serde(default)]
    pub zap_trash: Vec<String>,
    #[serde(default)]
    pub zap_rmdir: Vec<String>,
    #[serde(default)]
    pub zap_delete: Vec<String>,
    #[serde(default)]
    pub has_zap_script: bool,
}

fn push_unique(vec: &mut Vec<String>, val: &str) {
    let trimmed = val.trim();
    if !trimmed.is_empty() && !vec.iter().any(|existing| existing == trimmed) {
        vec.push(trimmed.to_string());
    }
}

/// Extracts strings from a polymorphic JSON value (single string or array of strings).
fn extract_string_or_vec(value: &Value) -> Vec<String> {
    let mut out = Vec::new();
    match value {
        Value::String(s) => push_unique(&mut out, s),
        Value::Array(items) => {
            for item in items {
                if let Value::String(s) = item {
                    push_unique(&mut out, s);
                }
            }
        }
        _ => {}
    }
    out
}

fn parse_directive_map(map: &serde_json::Map<String, Value>, record: &mut BrewCaskRecord) {
    if let Some(quit) = map.get("quit") {
        for id in extract_string_or_vec(quit) {
            push_unique(&mut record.quit_ids, &id);
        }
    }
    if let Some(pkg) = map.get("pkgutil") {
        for id in extract_string_or_vec(pkg) {
            push_unique(&mut record.pkgutil_ids, &id);
        }
    }
    if let Some(launchctl) = map.get("launchctl") {
        for id in extract_string_or_vec(launchctl) {
            push_unique(&mut record.launchctl_ids, &id);
        }
    }
}

fn parse_zap_map(map: &serde_json::Map<String, Value>, record: &mut BrewCaskRecord) {
    if let Some(trash) = map.get("trash") {
        for p in extract_string_or_vec(trash) {
            push_unique(&mut record.zap_trash, &p);
        }
    }
    if let Some(rmdir) = map.get("rmdir") {
        for p in extract_string_or_vec(rmdir) {
            push_unique(&mut record.zap_rmdir, &p);
        }
    }
    if let Some(delete) = map.get("delete") {
        for p in extract_string_or_vec(delete) {
            push_unique(&mut record.zap_delete, &p);
        }
    }
    if let Some(launchctl) = map.get("launchctl") {
        for id in extract_string_or_vec(launchctl) {
            push_unique(&mut record.launchctl_ids, &id);
        }
    }
    if let Some(pkg) = map.get("pkgutil") {
        for id in extract_string_or_vec(pkg) {
            push_unique(&mut record.pkgutil_ids, &id);
        }
    }
    if map.contains_key("script") || map.contains_key("early_script") {
        record.has_zap_script = true;
    }
}

/// Parses raw JSON stdout from `brew info --cask --json=v2 --installed`.
pub fn parse_brew_casks_json(raw_json: &str) -> Result<Vec<BrewCaskRecord>, String> {
    let root: Value = serde_json::from_str(raw_json)
        .map_err(|e| format!("Invalid Homebrew cask JSON: {e}"))?;
    let casks = root
        .get("casks")
        .and_then(Value::as_array)
        .ok_or_else(|| "Homebrew JSON missing 'casks' array".to_string())?;

    let mut records = Vec::with_capacity(casks.len());
    for entry in casks {
        let Some(obj) = entry.as_object() else {
            continue;
        };
        let token = obj
            .get("token")
            .and_then(Value::as_str)
            .unwrap_or("")
            .trim()
            .to_string();
        if token.is_empty() {
            continue;
        }
        let tap = obj
            .get("tap")
            .and_then(Value::as_str)
            .unwrap_or("")
            .trim()
            .to_string();
        let installed_version = match obj.get("installed") {
            Some(Value::String(v)) => v.trim().to_string(),
            Some(Value::Array(arr)) => arr
                .first()
                .and_then(Value::as_str)
                .unwrap_or("")
                .trim()
                .to_string(),
            _ => obj
                .get("version")
                .and_then(Value::as_str)
                .unwrap_or("")
                .trim()
                .to_string(),
        };

        let mut record = BrewCaskRecord {
            token,
            tap,
            installed_version,
            ..Default::default()
        };

        if let Some(names) = obj.get("name") {
            for n in extract_string_or_vec(names) {
                push_unique(&mut record.names, &n);
            }
        }

        if let Some(artifacts) = obj.get("artifacts").and_then(Value::as_array) {
            for artifact in artifacts {
                let Some(art_map) = artifact.as_object() else {
                    continue;
                };
                if let Some(target) = art_map.get("target").and_then(Value::as_str) {
                    if target.ends_with(".app") {
                        push_unique(&mut record.app_targets, target);
                    }
                }
                if let Some(apps) = art_map.get("app") {
                    for app in extract_string_or_vec(apps) {
                        if app.ends_with(".app") {
                            push_unique(&mut record.app_targets, &app);
                        }
                    }
                }
                if let Some(uninstall_items) = art_map.get("uninstall").and_then(Value::as_array) {
                    for item in uninstall_items {
                        if let Some(map) = item.as_object() {
                            parse_directive_map(map, &mut record);
                        }
                    }
                }
                if let Some(zap_items) = art_map.get("zap").and_then(Value::as_array) {
                    for item in zap_items {
                        if let Some(map) = item.as_object() {
                            parse_zap_map(map, &mut record);
                        }
                    }
                }
            }
        }

        records.push(record);
    }

    Ok(records)
}

/// Normalizes an app or cask name for comparison (ASCII lowercase alphanumeric only).
pub fn normalize_name(raw: &str) -> String {
    raw.trim()
        .strip_suffix(".app")
        .unwrap_or(raw.trim())
        .chars()
        .filter(|c| c.is_ascii_alphanumeric())
        .map(|c| c.to_ascii_lowercase())
        .collect()
}

fn app_basename(path: &str) -> &str {
    path.trim_end_matches('/').rsplit('/').next().unwrap_or(path)
}

fn wildcard_prefix_match(pattern: &str, candidate: &str) -> bool {
    let p = pattern.to_ascii_lowercase();
    let c = candidate.to_ascii_lowercase();
    if let Some(prefix) = p.strip_suffix('*') {
        c.starts_with(prefix)
    } else {
        p == c
    }
}

/// Matches an installed `.app` against parsed Homebrew Casks using a 3-signal priority order:
/// 1. Exact `.app` target path or basename in `artifacts.app`
/// 2. Bundle ID match in `uninstall.quit` or `uninstall.pkgutil` (covers `.pkg` casks)
/// 3. Normalized app name match against cask names/token for `.pkg` casks without `.app` artifacts
pub fn match_cask_for_app<'a>(
    app_path: &str,
    app_name: &str,
    bundle_id: &str,
    casks: &'a [BrewCaskRecord],
) -> Option<&'a BrewCaskRecord> {
    let norm_app_path = app_path.trim_end_matches('/');
    let norm_base = app_basename(norm_app_path).to_ascii_lowercase();
    let norm_bundle = bundle_id.trim().to_ascii_lowercase();
    let norm_name = normalize_name(app_name);

    // Priority 1: Exact path or basename match in app_targets.
    if let Some(exact) = casks.iter().find(|cask| {
        cask.app_targets.iter().any(|t| {
            t.trim_end_matches('/').eq_ignore_ascii_case(norm_app_path)
        })
    }) {
        return Some(exact);
    }
    if !norm_base.is_empty() {
        if let Some(base_match) = casks.iter().find(|cask| {
            cask.app_targets
                .iter()
                .any(|t| app_basename(t).eq_ignore_ascii_case(&norm_base))
        }) {
            return Some(base_match);
        }
    }

    // Priority 2: Bundle ID match in quit_ids or pkgutil_ids.
    if !norm_bundle.is_empty() {
        if let Some(id_match) = casks.iter().find(|cask| {
            cask.quit_ids
                .iter()
                .any(|q| wildcard_prefix_match(q, &norm_bundle))
                || cask
                    .pkgutil_ids
                    .iter()
                    .any(|p| wildcard_prefix_match(p, &norm_bundle))
        }) {
            return Some(id_match);
        }
    }

    // Priority 3: Normalized name fallback strictly for casks with no explicit `.app` artifact.
    if !norm_name.is_empty() && norm_name.len() >= 3 {
        return casks.iter().find(|cask| {
            cask.app_targets.is_empty()
                && (normalize_name(&cask.token) == norm_name
                    || cask.names.iter().any(|n| normalize_name(n) == norm_name))
        });
    }

    None
}
