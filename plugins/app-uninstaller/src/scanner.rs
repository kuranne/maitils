//! Revo-style 3-level residual matcher and Orphan leftover scanner.
//!
//! Pure, deterministic heuristics running entirely in Rust so Swift handles only async
//! filesystem enumeration, subprocess I/O, and disk-size measurement.

use std::collections::{BTreeMap, HashSet};

use serde::{Deserialize, Serialize};

use crate::guardrails::validate_single_target;
use crate::homebrew::{normalize_name, BrewCaskRecord};

/// Scan depth level modeled after Revo Uninstaller.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "snake_case")]
pub enum ScanDepth {
    Safe,
    #[default]
    Moderate,
    Advanced,
}

/// Confidence score controlling automatic pre-selection in Step 2.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ResidualConfidence {
    High,
    Medium,
    Fuzzy,
}

/// Display category for grouping residuals in Step 2.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ResidualCategory {
    AppBundle,
    BrewZap,
    Preferences,
    AppSupport,
    Caches,
    Containers,
    LaunchServices,
    PkgReceipts,
    Dotfiles,
    Other,
}

/// Single filesystem entry collected by Swift during shallow directory enumeration.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FsEntry {
    pub path: String,
    pub name: String,
    pub parent_group: String,
    #[serde(default)]
    pub is_dir: bool,
}

/// Expanded Homebrew Cask `zap` directive path.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ExpandedZapPath {
    pub path: String,
    #[serde(default)]
    pub rmdir_only: bool,
}

/// Input payload for [`match_residuals`].
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MatchResidualsInput {
    pub app_path: String,
    pub app_name: String,
    pub bundle_id: String,
    #[serde(default)]
    pub executable_name: String,
    #[serde(default)]
    pub depth: ScanDepth,
    pub home_dir: String,
    #[serde(default)]
    pub protected_apps: Vec<String>,
    #[serde(default)]
    pub cask: Option<BrewCaskRecord>,
    #[serde(default)]
    pub zap_expanded_paths: Vec<ExpandedZapPath>,
    #[serde(default)]
    pub pkgutil_files: Vec<String>,
    #[serde(default)]
    pub library_entries: Vec<FsEntry>,
    #[serde(default)]
    pub dotfile_entries: Vec<FsEntry>,
    #[serde(default)]
    pub include_app_bundle: bool,
}

/// Matched residual item returned to Swift for size calculation and review UI.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MatchedResidual {
    pub path: String,
    pub category: ResidualCategory,
    pub confidence: ResidualConfidence,
    pub preselected: bool,
    pub requires_admin: bool,
    pub rmdir_only: bool,
    pub source: String,
}

/// Input payload for [`match_orphans`].
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MatchOrphansInput {
    pub home_dir: String,
    #[serde(default)]
    pub installed_bundle_ids: Vec<String>,
    #[serde(default)]
    pub installed_app_names: Vec<String>,
    #[serde(default)]
    pub protected_apps: Vec<String>,
    #[serde(default)]
    pub library_entries: Vec<FsEntry>,
}

/// Grouped orphan leftovers belonging to one likely-removed application.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct OrphanGroup {
    pub key: String,
    pub display_name: String,
    pub confidence: ResidualConfidence,
    pub items: Vec<MatchedResidual>,
}

fn category_for_parent(parent_group: &str, path: &str) -> ResidualCategory {
    let lower = parent_group.to_ascii_lowercase();
    let lower_path = path.to_ascii_lowercase();
    if lower.contains("preferences") || lower.contains("preferencepanes") {
        ResidualCategory::Preferences
    } else if lower.contains("application support") {
        ResidualCategory::AppSupport
    } else if lower.contains("caches") || lower.contains("httpstorages") || lower.contains("webkit") || lower.contains("saved application state") || lower.contains("cookies") {
        ResidualCategory::Caches
    } else if lower.contains("containers") || lower.contains("application scripts") {
        ResidualCategory::Containers
    } else if lower.contains("launchagents") || lower.contains("launchdaemons") || lower.contains("privilegedhelpertools") {
        ResidualCategory::LaunchServices
    } else if lower.contains("receipts") || lower_path.ends_with(".bom") {
        ResidualCategory::PkgReceipts
    } else if lower.contains("dotfile") || lower.contains(".config") || lower.contains(".local") || lower.contains(".cache") {
        ResidualCategory::Dotfiles
    } else {
        ResidualCategory::Other
    }
}

fn is_system_library_path(path: &str) -> bool {
    path.starts_with("/Library/") || path.starts_with("/private/var/db/receipts/")
}

fn strip_common_suffix(name: &str) -> &str {
    let base = name.trim_end_matches('/');
    for suffix in [".plist", ".savedState", ".savedstate", ".binarycookies", ".bom", ".app", ".sfl2", ".sfl3", ".sfl4"] {
        if let Some(stripped) = base.strip_suffix(suffix) {
            return stripped;
        }
    }
    base
}

fn extract_vendor_segment(bundle_id: &str) -> Option<String> {
    let parts: Vec<&str> = bundle_id.trim().split('.').collect();
    if parts.len() >= 3 {
        let vendor = normalize_name(parts[1]);
        const GENERIC_VENDORS: &[&str] = &[
            "app", "apps", "dev", "org", "com", "net", "io", "mac", "macos", "software", "studio",
            "team", "google", "apple", "microsoft", "adobe", "meta", "github", "electron",
        ];
        if vendor.len() >= 4 && !GENERIC_VENDORS.contains(&vendor.as_str()) {
            return Some(vendor);
        }
    }
    None
}

fn extract_reverse_dns_prefix(name: &str) -> Option<String> {
    let cleaned = strip_common_suffix(name);
    // Strip optional TeamID prefix like "ABCDE12345.com.example.app"
    let candidate = if let Some((first, rest)) = cleaned.split_once('.') {
        if first.len() == 10 && first.chars().all(|c| c.is_ascii_alphanumeric() && !c.is_ascii_lowercase()) && rest.contains('.') {
            rest
        } else {
            cleaned
        }
    } else {
        cleaned
    };
    let parts: Vec<&str> = candidate.split('.').collect();
    if parts.len() >= 3
        && parts.iter().all(|p| !p.is_empty() && p.chars().all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_'))
    {
        let tld = parts[0].to_ascii_lowercase();
        if matches!(tld.as_str(), "com" | "org" | "net" | "io" | "dev" | "app" | "me" | "co" | "ai" | "local" | "de" | "uk" | "fr" | "jp" | "ch" | "nl" | "eu" | "xyz") {
            return Some(candidate.to_ascii_lowercase());
        }
    }
    None
}

fn confidence_rank(c: ResidualConfidence) -> u8 {
    match c {
        ResidualConfidence::High => 3,
        ResidualConfidence::Medium => 2,
        ResidualConfidence::Fuzzy => 1,
    }
}

fn collapse_redundant_children(items: Vec<MatchedResidual>) -> Vec<MatchedResidual> {
    let dir_roots: Vec<String> = items
        .iter()
        .filter(|item| !item.rmdir_only)
        .map(|item| item.path.trim_end_matches('/').to_string())
        .collect();

    items
        .into_iter()
        .filter(|item| {
            if item.rmdir_only {
                return true;
            }
            let p = item.path.trim_end_matches('/');
            !dir_roots.iter().any(|root| {
                root.len() < p.len()
                    && p.strip_prefix(root.as_str())
                        .is_some_and(|rest| rest.starts_with('/'))
            })
        })
        .collect()
}

/// Evaluates candidate filesystem entries against the target app at the requested scan depth.
pub fn match_residuals(input: &MatchResidualsInput) -> Vec<MatchedResidual> {
    let bundle_lower = input.bundle_id.trim().to_ascii_lowercase();
    let app_norm = normalize_name(&input.app_name);
    let exec_norm = normalize_name(&input.executable_name);
    let vendor_norm = extract_vendor_segment(&input.bundle_id);
    let bundle_tail = bundle_lower
        .rsplit('.')
        .next()
        .map(normalize_name)
        .filter(|s| s.len() >= 4);

    let mut by_path: BTreeMap<String, MatchedResidual> = BTreeMap::new();

    let mut consider = |path: &str,
                        category: ResidualCategory,
                        confidence: ResidualConfidence,
                        rmdir_only: bool,
                        source: &str| {
        let validation = validate_single_target(path, rmdir_only, &input.home_dir, &input.protected_apps);
        if !validation.allowed {
            return;
        }
        let preselected = confidence == ResidualConfidence::High;
        let candidate = MatchedResidual {
            path: validation.path.clone(),
            category,
            confidence,
            preselected,
            requires_admin: validation.requires_admin,
            rmdir_only,
            source: source.to_string(),
        };
        match by_path.get(&validation.path) {
            Some(existing) if confidence_rank(existing.confidence) >= confidence_rank(candidate.confidence) => {}
            _ => {
                by_path.insert(validation.path, candidate);
            }
        }
    };

    if input.include_app_bundle && !input.app_path.trim().is_empty() {
        consider(
            &input.app_path,
            ResidualCategory::AppBundle,
            ResidualConfidence::High,
            false,
            "app_bundle",
        );
    }

    // Safe level: Homebrew Cask zap directives (always High confidence).
    for zap in &input.zap_expanded_paths {
        consider(
            &zap.path,
            ResidualCategory::BrewZap,
            ResidualConfidence::High,
            zap.rmdir_only,
            "homebrew_zap",
        );
    }

    // Safe level: pkgutil BOM files (always High confidence).
    for file in &input.pkgutil_files {
        consider(
            file,
            ResidualCategory::PkgReceipts,
            ResidualConfidence::High,
            false,
            "pkgutil_bom",
        );
    }

    // Library entries across Safe / Moderate / Advanced.
    for entry in &input.library_entries {
        let is_system = is_system_library_path(&entry.path);
        if is_system && input.depth == ScanDepth::Safe {
            continue;
        }

        let name_lower = entry.name.to_ascii_lowercase();
        let stripped = strip_common_suffix(&entry.name);
        let stripped_lower = stripped.to_ascii_lowercase();
        let entry_norm = normalize_name(stripped);
        let category = category_for_parent(&entry.parent_group, &entry.path);

        // Exact bundle ID match (or TeamID.<bundleID>, or <bundleID>.<helper>).
        let is_exact_bundle = !bundle_lower.is_empty()
            && (stripped_lower == bundle_lower
                || name_lower.starts_with(&format!("{bundle_lower}."))
                || stripped_lower.ends_with(&format!(".{bundle_lower}")));

        if is_exact_bundle {
            consider(
                &entry.path,
                category,
                ResidualConfidence::High,
                false,
                "bundle_id",
            );
            continue;
        }

        if input.depth == ScanDepth::Safe {
            continue;
        }

        // Moderate level: exact normalized app name or executable name match.
        let is_exact_name = (!app_norm.is_empty() && app_norm.len() >= 3 && entry_norm == app_norm)
            || (!exec_norm.is_empty() && exec_norm.len() >= 4 && entry_norm == exec_norm);

        if is_exact_name {
            consider(
                &entry.path,
                category,
                ResidualConfidence::Medium,
                false,
                "app_name",
            );
            continue;
        }

        if input.depth != ScanDepth::Advanced {
            continue;
        }

        // Advanced level: fuzzy vendor / bundle-tail / substring match (never preselected).
        let is_fuzzy_match = vendor_norm
            .as_deref()
            .is_some_and(|v| stripped_lower.contains(v) || entry_norm == v)
            || bundle_tail
                .as_deref()
                .is_some_and(|t| entry_norm == t && t.len() >= 5)
            || (app_norm.len() >= 5 && entry_norm.contains(&app_norm));

        if is_fuzzy_match {
            consider(
                &entry.path,
                category,
                ResidualConfidence::Fuzzy,
                false,
                "fuzzy",
            );
        }
    }

    // Dotfiles (~/.config/*, ~/.local/share/*, ~/.cache/*, ~/.*).
    if input.depth != ScanDepth::Safe {
        for entry in &input.dotfile_entries {
            let dot_name = entry.name.trim_start_matches('.');
            let dot_norm = normalize_name(dot_name);
            let is_xdg = entry.path.contains("/.config/")
                || entry.path.contains("/.local/share/")
                || entry.path.contains("/.cache/")
                || entry.path.contains("/.local/state/");

            if !is_xdg && input.depth != ScanDepth::Advanced {
                continue;
            }

            let is_exact = (!app_norm.is_empty() && app_norm.len() >= 3 && dot_norm == app_norm)
                || (!exec_norm.is_empty() && exec_norm.len() >= 4 && dot_norm == exec_norm)
                || (!bundle_lower.is_empty() && dot_name.eq_ignore_ascii_case(&bundle_lower));

            if is_exact {
                consider(
                    &entry.path,
                    ResidualCategory::Dotfiles,
                    ResidualConfidence::Medium,
                    false,
                    "dotfile",
                );
            } else if input.depth == ScanDepth::Advanced
                && app_norm.len() >= 5
                && dot_norm.contains(&app_norm)
            {
                consider(
                    &entry.path,
                    ResidualCategory::Dotfiles,
                    ResidualConfidence::Fuzzy,
                    false,
                    "fuzzy_dotfile",
                );
            }
        }
    }

    let mut out = collapse_redundant_children(by_path.into_values().collect());
    out.sort_by(|a, b| a.category.cmp(&b.category).then_with(|| a.path.cmp(&b.path)));
    out
}

const ORPHAN_EXCLUDED_SUBSTRINGS: &[&str] = &[
    "apple",
    "icloud",
    "clouddocs",
    "cloudkit",
    "mobilesync",
    "coresimulator",
    "xcode",
    "developer",
    "safari",
    "spotlight",
    "geoservices",
    "familycircle",
    "homekit",
    "siri",
    "accounts",
    "keychains",
    "launchservices",
    "syncedpreferences",
    "biome",
    "metadata",
    "homebrew",
    "maitils",
    "crashreporter",
    "diagnostics",
    "byhost",
    "sharedfilelist",
    "google.keystone",
    "org.sparkle-project",
    "com.plausiblelabs",
    "org.chromium",
    "electron",
    "swiftpm",
    "caches.noindex",
];

fn is_excluded_orphan_token(raw: &str) -> bool {
    let lower = raw.to_ascii_lowercase();
    ORPHAN_EXCLUDED_SUBSTRINGS.iter().any(|ex| lower.contains(ex))
}

/// Identifies leftover `~/Library` and `/Library` entries that do not match any installed app.
pub fn match_orphans(input: &MatchOrphansInput) -> Vec<OrphanGroup> {
    let installed_ids: HashSet<String> = input
        .installed_bundle_ids
        .iter()
        .map(|s| s.trim().to_ascii_lowercase())
        .filter(|s| !s.is_empty())
        .collect();
    let installed_names: HashSet<String> = input
        .installed_app_names
        .iter()
        .map(|s| normalize_name(s))
        .filter(|s| s.len() >= 3)
        .collect();
    let installed_tails: HashSet<String> = installed_ids
        .iter()
        .filter_map(|id| id.rsplit('.').next())
        .map(normalize_name)
        .filter(|s| s.len() >= 4)
        .collect();

    let mut groups: BTreeMap<String, Vec<MatchedResidual>> = BTreeMap::new();

    for entry in &input.library_entries {
        if is_excluded_orphan_token(&entry.name) || is_excluded_orphan_token(&entry.path) {
            continue;
        }
        let Some(bundle_guess) = extract_reverse_dns_prefix(&entry.name) else {
            // Focus orphan detection on reverse-DNS identifiers to avoid false positives on vendor folders.
            continue;
        };

        let guess_tail = bundle_guess
            .rsplit('.')
            .next()
            .map(normalize_name)
            .unwrap_or_default();

        // Skip if matching any installed app bundle ID, helper child, or name/tail.
        let matches_installed = installed_ids.iter().any(|id| {
            bundle_guess == *id
                || bundle_guess.starts_with(&format!("{id}."))
                || id.starts_with(&format!("{bundle_guess}."))
        }) || (!guess_tail.is_empty() && guess_tail.len() >= 4 && (installed_names.contains(&guess_tail) || installed_tails.contains(&guess_tail)));

        if matches_installed {
            continue;
        }

        let validation = validate_single_target(&entry.path, false, &input.home_dir, &input.protected_apps);
        if !validation.allowed {
            continue;
        }

        let item = MatchedResidual {
            path: validation.path,
            category: category_for_parent(&entry.parent_group, &entry.path),
            confidence: ResidualConfidence::Medium,
            preselected: false,
            requires_admin: validation.requires_admin,
            rmdir_only: false,
            source: "orphan_scan".into(),
        };
        groups.entry(bundle_guess).or_default().push(item);
    }

    groups
        .into_iter()
        .map(|(key, mut items)| {
            items.sort_by(|a, b| a.category.cmp(&b.category).then_with(|| a.path.cmp(&b.path)));
            let display_name = key
                .rsplit('.')
                .next()
                .filter(|s| !s.is_empty())
                .unwrap_or(&key)
                .to_string();
            OrphanGroup {
                key,
                display_name,
                confidence: ResidualConfidence::Medium,
                items,
            }
        })
        .collect()
}
