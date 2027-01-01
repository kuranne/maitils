//! Path safety guardrails, SIP/system protection, and Maitils self-protection.
//!
//! Every deletion candidate passes through [`validate_deletion_targets`] before execution so
//! neither a malformed Homebrew `zap` stanza nor a fuzzy scan result can touch OS roots,
//! Apple system components, Maitils itself, or user-pinned protected applications.

use std::path::{Component, Path, PathBuf};

use serde::{Deserialize, Serialize};

/// Protection verdict for an installed `.app` bundle.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AppProtectionStatus {
    Allowed,
    SystemApp,
    MaitilsSelf,
    UserProtected,
}

/// Request entry passed to [`validate_deletion_targets`].
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DeletionTargetInput {
    pub path: String,
    #[serde(default)]
    pub rmdir_only: bool,
}

/// Validation result returned per requested deletion target.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ValidatedTarget {
    pub path: String,
    pub allowed: bool,
    pub requires_admin: bool,
    pub rmdir_only: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
}

fn trim_trailing_slash(raw: &str) -> &str {
    if raw == "/" {
        "/"
    } else {
        raw.trim_end_matches('/')
    }
}

fn has_traversal_or_null(raw: &str) -> bool {
    if raw.is_empty()
        || raw.contains('\0')
        || raw.contains('\n')
        || raw.contains('\r')
        || raw.contains('\t')
    {
        return true;
    }
    let path = Path::new(raw);
    if !path.is_absolute() {
        return true;
    }
    path.components().any(|c| matches!(c, Component::ParentDir))
}

fn is_maitils_bundle_id(bundle_id: &str) -> bool {
    let lower = bundle_id.trim().to_ascii_lowercase();
    lower == "local.kuranne.maitils" || lower.starts_with("local.kuranne.maitils.")
}

fn is_maitils_path(path: &str) -> bool {
    let lower = trim_trailing_slash(path).to_ascii_lowercase();
    let file_name = lower.rsplit('/').next().unwrap_or("");
    file_name == "maitils.app"
        || file_name == "maitils dev.app"
        || lower.contains("/.config/maitils")
        || lower.contains("/.local/share/maitils")
        || lower.contains("local.kuranne.maitils")
}

/// Classifies whether an `.app` bundle is allowed to be uninstalled or reset.
pub fn classify_app_protection(
    app_path: &str,
    bundle_id: &str,
    protected_apps: &[String],
) -> AppProtectionStatus {
    let norm_path = trim_trailing_slash(app_path);
    let lower_path = norm_path.to_ascii_lowercase();
    let lower_id = bundle_id.trim().to_ascii_lowercase();

    if is_maitils_bundle_id(&lower_id) || is_maitils_path(&lower_path) {
        return AppProtectionStatus::MaitilsSelf;
    }

    if lower_path.starts_with("/system/")
        || lower_path == "/applications/safari.app"
        || lower_path.starts_with("/applications/utilities/")
        || lower_id.starts_with("com.apple.")
    {
        return AppProtectionStatus::SystemApp;
    }

    for entry in protected_apps {
        let e = trim_trailing_slash(entry.trim());
        if e.is_empty() {
            continue;
        }
        if e.starts_with('/') {
            if norm_path.eq_ignore_ascii_case(e) {
                return AppProtectionStatus::UserProtected;
            }
        } else if !lower_id.is_empty() && lower_id == e.to_ascii_lowercase() {
            return AppProtectionStatus::UserProtected;
        } else if lower_path.rsplit('/').next() == Some(&e.to_ascii_lowercase()) {
            return AppProtectionStatus::UserProtected;
        }
    }

    AppProtectionStatus::Allowed
}

/// Returns allowed parent root prefixes where Maitils may delete children (never the root itself).
fn allowed_cleanup_roots(home: &str) -> Vec<String> {
    let h = trim_trailing_slash(home);
    vec![
        format!("{h}/Library/Application Support"),
        format!("{h}/Library/Preferences"),
        format!("{h}/Library/Caches"),
        format!("{h}/Library/Logs"),
        format!("{h}/Library/Containers"),
        format!("{h}/Library/Group Containers"),
        format!("{h}/Library/Application Scripts"),
        format!("{h}/Library/Saved Application State"),
        format!("{h}/Library/WebKit"),
        format!("{h}/Library/HTTPStorages"),
        format!("{h}/Library/Cookies"),
        format!("{h}/Library/LaunchAgents"),
        format!("{h}/Library/Internet Plug-Ins"),
        format!("{h}/Library/PreferencePanes"),
        format!("{h}/Library/Services"),
        format!("{h}/Library/Spotlight"),
        format!("{h}/Library/QuickLook"),
        format!("{h}/Library/Screen Savers"),
        format!("{h}/Applications"),
        format!("{h}/.config"),
        format!("{h}/.local/share"),
        format!("{h}/.cache"),
        format!("{h}/.local/state"),
        "/Applications".to_string(),
        "/Library/Application Support".to_string(),
        "/Library/Preferences".to_string(),
        "/Library/Caches".to_string(),
        "/Library/Logs".to_string(),
        "/Library/LaunchAgents".to_string(),
        "/Library/LaunchDaemons".to_string(),
        "/Library/PrivilegedHelperTools".to_string(),
        "/Library/PreferencePanes".to_string(),
        "/Library/Internet Plug-Ins".to_string(),
        "/Library/QuickLook".to_string(),
        "/Library/Spotlight".to_string(),
        "/Library/Screen Savers".to_string(),
        "/Library/Services".to_string(),
        "/Library/Receipts".to_string(),
        "/private/var/db/receipts".to_string(),
    ]
}

fn is_home_dotfile_child(path: &str, home: &str) -> bool {
    let h = trim_trailing_slash(home);
    let prefix = format!("{h}/.");
    if let Some(rest) = path.strip_prefix(&prefix) {
        // Must be directly under ~/.<name>, not empty, not a core system/shell dotdir.
        if rest.is_empty() || rest.contains('/') {
            return false;
        }
        let lower = rest.to_ascii_lowercase();
        const PROTECTED_DOTS: &[&str] = &[
            "ssh",
            "gnupg",
            "config",
            "local",
            "cache",
            "trash",
            "zshrc",
            "zshenv",
            "zprofile",
            "bashrc",
            "bash_profile",
            "profile",
            "gitconfig",
            "dotfiles",
            "homebrew",
            "rustup",
            "cargo",
            "npm",
        ];
        return !PROTECTED_DOTS.contains(&lower.as_str());
    }
    false
}

fn is_protected_system_prefix(path: &str) -> bool {
    let lower = trim_trailing_slash(path).to_ascii_lowercase();
    lower == "/"
        || lower == "/system"
        || lower.starts_with("/system/")
        || lower == "/usr"
        || lower.starts_with("/usr/")
        || lower == "/bin"
        || lower.starts_with("/bin/")
        || lower == "/sbin"
        || lower.starts_with("/sbin/")
        || lower == "/etc"
        || lower.starts_with("/etc/")
        || lower == "/private/etc"
        || lower.starts_with("/private/etc/")
        || lower == "/private/var/vm"
        || lower.starts_with("/private/var/vm/")
        || lower == "/applications/safari.app"
        || lower.starts_with("/applications/utilities/")
}

fn is_apple_leaf_item(path: &str) -> bool {
    let base = trim_trailing_slash(path)
        .rsplit('/')
        .next()
        .unwrap_or("")
        .to_ascii_lowercase();
    // Allow removing only specific Apple sharedfilelist entries when explicitly matched,
    // never generic com.apple.* preference/container items.
    if path.to_ascii_lowercase().contains("com.apple.lssharedfilelist.applicationrecentdocuments/") {
        return false;
    }
    base.starts_with("com.apple.")
}

fn is_under_root_strict(path: &str, root: &str) -> bool {
    let norm_p = trim_trailing_slash(path);
    let norm_r = trim_trailing_slash(root);
    if norm_p == norm_r {
        return false;
    }
    norm_p
        .strip_prefix(norm_r)
        .is_some_and(|rest| rest.starts_with('/'))
}

fn path_requires_admin(path: &str) -> bool {
    let norm = trim_trailing_slash(path);
    norm.starts_with("/Library/") || norm.starts_with("/private/var/db/receipts/")
}

fn is_within_allowed_cleanup_area(path: &str, home: &str) -> bool {
    let norm = trim_trailing_slash(path);
    let norm_home = trim_trailing_slash(home);
    if norm == norm_home
        || norm == format!("{norm_home}/Library")
        || norm == "/Library"
        || norm == "/Applications"
        || norm == format!("{norm_home}/Applications")
    {
        return false;
    }

    if allowed_cleanup_roots(norm_home)
        .iter()
        .any(|root| is_under_root_strict(norm, root))
    {
        // Guard top-level app bundles only (never random directories directly under /Applications).
        if norm.starts_with("/Applications/") || norm.starts_with(&format!("{norm_home}/Applications/")) {
            let parent = Path::new(norm)
                .parent()
                .map(|p| trim_trailing_slash(&p.to_string_lossy()).to_string())
                .unwrap_or_default();
            if parent == "/Applications" || parent == format!("{norm_home}/Applications") {
                return norm.ends_with(".app");
            }
        }
        // Guard /private/var/db/receipts so only .bom/.plist receipt files match.
        if norm.starts_with("/private/var/db/receipts/") {
            return norm.ends_with(".bom") || norm.ends_with(".plist");
        }
        return true;
    }

    is_home_dotfile_child(norm, norm_home)
}

fn check_canonical_allowed(target: &Path, home: &str) -> Result<(), String> {
    let target_str = target.to_string_lossy();
    if is_protected_system_prefix(&target_str) || is_maitils_path(&target_str) {
        return Err(format!("Symlink target resolves to protected location: {target_str}"));
    }
    // Canonical macOS system aliases (`/var` -> `/private/var`, `/tmp` -> `/private/tmp`) are fine
    // as long as the resolved path itself still stays within allowed cleanup roots.
    if !is_within_allowed_cleanup_area(&target_str, home) {
        return Err(format!(
            "Symlink target resolves outside allowed cleanup roots: {target_str}"
        ));
    }
    Ok(())
}

fn check_symlink_escape(path: &str, home: &str) -> Result<(), String> {
    let p = Path::new(path);

    // 1. Walk upward to locate the deepest existing ancestor and collect trailing segments.
    //    Canonicalize it so intermediate directory symlinks cannot escape allowed cleanup roots.
    let mut existing = p;
    let mut tail: Vec<std::ffi::OsString> = Vec::new();
    while !existing.exists() && std::fs::symlink_metadata(existing).is_err() {
        if let Some(name) = existing.file_name() {
            tail.push(name.to_os_string());
        }
        match existing.parent() {
            Some(parent) if parent != existing => existing = parent,
            _ => break,
        }
    }

    if let Ok(mut resolved) = std::fs::canonicalize(existing) {
        for seg in tail.into_iter().rev() {
            resolved.push(seg);
        }
        // Only apply when the path actually traversed a symlink or alias (or verify parent chain).
        let canonical_home = std::fs::canonicalize(home).unwrap_or_else(|_| PathBuf::from(home));
        let home_str = canonical_home.to_string_lossy();
        // Check against both configured home and canonicalized home (handles /var or symlinked homes).
        if check_canonical_allowed(&resolved, home).is_err()
            && check_canonical_allowed(&resolved, &home_str).is_err()
        {
            return check_canonical_allowed(&resolved, home);
        }
    }

    // 2. If the leaf itself is a symlink (including dangling symlinks), inspect its target directly.
    if let Ok(meta) = std::fs::symlink_metadata(p) {
        if meta.file_type().is_symlink() {
            if let Ok(target) = std::fs::canonicalize(p) {
                let canonical_home = std::fs::canonicalize(home).unwrap_or_else(|_| PathBuf::from(home));
                let home_str = canonical_home.to_string_lossy();
                if check_canonical_allowed(&target, home).is_err()
                    && check_canonical_allowed(&target, &home_str).is_err()
                {
                    return check_canonical_allowed(&target, home);
                }
            } else if let Ok(raw_link) = std::fs::read_link(p) {
                let joined = if raw_link.is_absolute() {
                    raw_link
                } else {
                    p.parent().unwrap_or_else(|| Path::new("/")).join(raw_link)
                };
                if joined
                    .components()
                    .any(|c| matches!(c, Component::ParentDir))
                {
                    return Err(format!(
                        "Dangling symlink contains parent traversal: {}",
                        joined.display()
                    ));
                }
                let joined_str = joined.to_string_lossy();
                if is_protected_system_prefix(&joined_str) || is_maitils_path(&joined_str) {
                    return Err(format!(
                        "Dangling symlink points to protected location: {joined_str}"
                    ));
                }
            }
        }
    }

    // 3. Reject any intermediate symlink between `home` (or allowed root) and the leaf if it
    //    points outside allowed cleanup areas (already caught by canonicalize above for existing
    //    paths; also inspect explicit ancestor metadata for broken parent links).
    let mut cur = p.parent();
    while let Some(dir) = cur {
        if dir == Path::new("/") || dir == Path::new(home) {
            break;
        }
        if let Ok(meta) = std::fs::symlink_metadata(dir) {
            if meta.file_type().is_symlink() {
                let target = std::fs::canonicalize(dir).map_err(|_| {
                    format!("Unresolvable symlink ancestor: {}", dir.display())
                })?;
                let canonical_home =
                    std::fs::canonicalize(home).unwrap_or_else(|_| PathBuf::from(home));
                let home_str = canonical_home.to_string_lossy();
                if check_canonical_allowed(&target, home).is_err()
                    && check_canonical_allowed(&target, &home_str).is_err()
                {
                    return Err(format!(
                        "Intermediate symlink escapes allowed cleanup roots: {} -> {}",
                        dir.display(),
                        target.display()
                    ));
                }
            }
        }
        cur = dir.parent();
    }

    Ok(())
}

/// Validates a single candidate deletion path against all Maitils safety guardrails.
pub fn validate_single_target(
    raw_path: &str,
    rmdir_only: bool,
    home_dir: &str,
    protected_apps: &[String],
) -> ValidatedTarget {
    let trimmed = raw_path.trim();
    if has_traversal_or_null(trimmed) {
        return ValidatedTarget {
            path: raw_path.to_string(),
            allowed: false,
            requires_admin: false,
            rmdir_only,
            reason: Some("Path must be absolute without '..' or null bytes".into()),
        };
    }

    let normalized = PathBuf::from(trimmed)
        .to_string_lossy()
        .trim_end_matches('/')
        .to_string();
    let norm_path = if normalized.is_empty() { "/" } else { &normalized };

    if is_protected_system_prefix(norm_path) {
        return ValidatedTarget {
            path: norm_path.to_string(),
            allowed: false,
            requires_admin: false,
            rmdir_only,
            reason: Some("Protected macOS system path".into()),
        };
    }

    if is_maitils_path(norm_path) {
        return ValidatedTarget {
            path: norm_path.to_string(),
            allowed: false,
            requires_admin: false,
            rmdir_only,
            reason: Some("Protected Maitils application/data path".into()),
        };
    }

    if is_apple_leaf_item(norm_path) {
        return ValidatedTarget {
            path: norm_path.to_string(),
            allowed: false,
            requires_admin: false,
            rmdir_only,
            reason: Some("Protected Apple system preference or container".into()),
        };
    }

    if !is_within_allowed_cleanup_area(norm_path, home_dir) {
        return ValidatedTarget {
            path: norm_path.to_string(),
            allowed: false,
            requires_admin: false,
            rmdir_only,
            reason: Some("Path is outside allowed application cleanup directories".into()),
        };
    }

    // Check user-protected apps (by exact path or matching bundle ID leaf).
    let lower_path = norm_path.to_ascii_lowercase();
    let leaf = lower_path.rsplit('/').next().unwrap_or("");
    for entry in protected_apps {
        let e = trim_trailing_slash(entry.trim()).to_ascii_lowercase();
        if e.is_empty() {
            continue;
        }
        if e.starts_with('/') && lower_path == e {
            return ValidatedTarget {
                path: norm_path.to_string(),
                allowed: false,
                requires_admin: false,
                rmdir_only,
                reason: Some("Protected by user's Protected Apps list".into()),
            };
        }
        if !e.starts_with('/')
            && (leaf == e
                || leaf == format!("{e}.plist")
                || leaf == format!("{e}.savedstate"))
        {
            return ValidatedTarget {
                path: norm_path.to_string(),
                allowed: false,
                requires_admin: false,
                rmdir_only,
                reason: Some("Protected by user's Protected Apps list".into()),
            };
        }
    }

    if let Err(reason) = check_symlink_escape(norm_path, home_dir) {
        return ValidatedTarget {
            path: norm_path.to_string(),
            allowed: false,
            requires_admin: false,
            rmdir_only,
            reason: Some(reason),
        };
    }

    ValidatedTarget {
        path: norm_path.to_string(),
        allowed: true,
        requires_admin: path_requires_admin(norm_path),
        rmdir_only,
        reason: None,
    }
}

/// Validates a batch of candidate deletion targets.
pub fn validate_deletion_targets(
    targets: &[DeletionTargetInput],
    home_dir: &str,
    protected_apps: &[String],
) -> Vec<ValidatedTarget> {
    targets
        .iter()
        .map(|t| validate_single_target(&t.path, t.rmdir_only, home_dir, protected_apps))
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;
    use std::time::{SystemTime, UNIX_EPOCH};

    #[test]
    fn rejects_control_characters_in_paths() {
        for bad in [
            "/Users/test/Library/Caches/foo\nbar",
            "/Users/test/Library/Caches/foo\tbar",
            "/Users/test/Library/Caches/foo\rbar",
            "/Users/test/Library/Caches/foo\0bar",
        ] {
            let res = validate_single_target(bad, false, "/Users/test", &[]);
            assert!(!res.allowed, "should reject {bad:?}");
        }
    }

    #[cfg(unix)]
    #[test]
    fn rejects_intermediate_directory_symlink_escape() {
        use std::os::unix::fs::symlink;

        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let base = std::env::temp_dir().join(format!("maitils-guard-{}-{nanos}", std::process::id()));
        let home = base.join("home");
        let outside = base.join("outside");
        let app_support = home.join("Library/Application Support");
        fs::create_dir_all(&app_support).unwrap();
        fs::create_dir_all(&outside).unwrap();
        let secret = outside.join("keep.txt");
        fs::write(&secret, b"important").unwrap();

        let evil_dir = app_support.join("EvilLink");
        symlink(&outside, &evil_dir).unwrap();

        let candidate = evil_dir.join("keep.txt");
        let res = validate_single_target(
            candidate.to_str().unwrap(),
            false,
            home.to_str().unwrap(),
            &[],
        );
        assert!(!res.allowed, "intermediate symlink escape must be blocked: {res:?}");

        // Also test non-existent leaf under an escaping intermediate symlink.
        let future_candidate = evil_dir.join("missing.txt");
        let res2 = validate_single_target(
            future_candidate.to_str().unwrap(),
            false,
            home.to_str().unwrap(),
            &[],
        );
        assert!(!res2.allowed, "future leaf under escaping symlink must be blocked: {res2:?}");

        let _ = fs::remove_dir_all(base);
    }
}
