//! Cross-platform pure-Rust SDK and Declarative Native UI schema for Maitils plugins.
//!
//! Plugins implement [`MaitilsPlugin`] and call [`export_maitils_plugin!`] to produce a
//! native `cdylib` (`.dylib` / `.so` / `.dll`) with zero platform-specific UI code.
//! Each OS host renders [`UiPage`] using native controls (SwiftUI on macOS, WinUI on Windows,
//! GTK on Linux) and applies [`HostEffect`] values returned by [`MaitilsPlugin::handle_event`].

use std::collections::BTreeMap;

use serde::{Deserialize, Serialize};
use serde_json::Value;

/// Host plugin ABI version matched against `maitils_plugin_abi_version()` and `manifest.toml`.
pub const PLUGIN_API_VERSION: u32 = 4;

/// Checks that an author or plugin ID segment is 1..=64 chars of `[a-z0-9-]` bounded by alphanumerics.
fn is_valid_id_segment(seg: &str) -> bool {
    let bytes = seg.as_bytes();
    if bytes.is_empty() || bytes.len() > 64 {
        return false;
    }
    let first_ok = bytes[0].is_ascii_lowercase() || bytes[0].is_ascii_digit();
    let last_ok = bytes[bytes.len() - 1].is_ascii_lowercase() || bytes[bytes.len() - 1].is_ascii_digit();
    first_ok
        && last_ok
        && bytes
            .iter()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || *b == b'-')
}

/// Validates a scoped `<author>/<plugin>` identifier and returns `(author, plugin)`.
pub fn parse_scoped_plugin_id(raw: &str) -> Result<(&str, &str), String> {
    let mut parts = raw.split('/');
    let author = parts.next().unwrap_or("");
    let name = parts.next().unwrap_or("");
    if parts.next().is_some() || !is_valid_id_segment(author) || !is_valid_id_segment(name) {
        return Err(format!(
            "Invalid scoped plugin identifier {raw:?} (expected <author>/<plugin>)"
        ));
    }
    Ok((author, name))
}

/// Validates a dotted sub-identifier segment (`[a-z0-9][a-z0-9_-]*`).
fn is_valid_sub_segment(seg: &str) -> bool {
    let bytes = seg.as_bytes();
    if bytes.is_empty() || bytes.len() > 64 {
        return false;
    }
    (bytes[0].is_ascii_lowercase() || bytes[0].is_ascii_digit())
        && bytes
            .iter()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || *b == b'-' || *b == b'_')
}

/// Validates `<author>/<plugin>.<dotted.key>` and confirms it belongs to `plugin_id`.
pub fn validate_contribution_id(plugin_id: &str, full_id: &str) -> Result<(), String> {
    parse_scoped_plugin_id(plugin_id)?;
    let prefix = format!("{plugin_id}.");
    let Some(suffix) = full_id.strip_prefix(&prefix) else {
        return Err(format!(
            "Contribution ID {full_id:?} must be prefixed with {prefix:?}"
        ));
    };
    if suffix.is_empty() || !suffix.split('.').all(is_valid_sub_segment) {
        return Err(format!(
            "Invalid contribution suffix in {full_id:?} (expected dotted [a-z0-9_-] segments)"
        ));
    }
    Ok(())
}

/// Validates any `<author>/<plugin>.<dotted.key>` contribution ID without knowing the owner in advance.
pub fn validate_any_contribution_id(full_id: &str) -> Result<(), String> {
    let Some((plugin_id, suffix)) = full_id.split_once('.') else {
        return Err(format!("Invalid contribution ID {full_id:?} (missing '.' suffix)"));
    };
    parse_scoped_plugin_id(plugin_id)?;
    if suffix.is_empty() || !suffix.split('.').all(is_valid_sub_segment) {
        return Err(format!("Invalid contribution suffix in {full_id:?}"));
    }
    Ok(())
}

/// Returns the flat release archive stem `<author>--<plugin>` safe for filesystem/URL filenames.
pub fn plugin_archive_stem(plugin_id: &str) -> Option<String> {
    let (author, name) = parse_scoped_plugin_id(plugin_id).ok()?;
    Some(format!("{author}--{name}"))
}

/// Host operating system identifier matching Rust `std::env::consts::OS` (`"macos"`, `"windows"`, `"linux"`).
pub const CURRENT_OS: &str = std::env::consts::OS;

/// Host CPU architecture identifier matching Rust `std::env::consts::ARCH`.
pub const CURRENT_ARCH: &str = std::env::consts::ARCH;

/// Returns the canonical `<os>-<arch>` catalog target key (normalizing `aarch64` to `"arm64"`).
pub fn current_platform_target() -> String {
    let arch = match CURRENT_ARCH {
        "aarch64" => "arm64",
        other => other,
    };
    format!("{CURRENT_OS}-{arch}")
}

/// Normalizes a BCP-47 / POSIX locale string (e.g. `"th-TH"`, `"en_US"`, `"TH"`)
/// into its lowercase primary language subtag (`"th"`, `"en"`).
/// Returns `"en"` when empty or `"system"`.
pub fn normalize_locale(raw: &str) -> String {
    let trimmed = raw.trim().to_ascii_lowercase();
    if trimmed.is_empty() || trimmed == "system" {
        return "en".to_string();
    }
    let primary = trimmed
        .split(['-', '_', '.'])
        .next()
        .unwrap_or("en")
        .trim();
    if primary.is_empty() {
        "en".to_string()
    } else {
        primary.to_string()
    }
}

/// Extracts the active locale string from a plugin context JSON object, defaulting to `"en"`.
pub fn resolve_locale(context: &Value) -> &str {
    context
        .get("locale")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty() && !s.eq_ignore_ascii_case("system"))
        .unwrap_or("en")
}

/// Selects a localized string for `locale` (exact match or primary subtag), falling back to `en`.
pub fn t<'a>(locale: &str, en: &'a str, translations: &[(&str, &'a str)]) -> &'a str {
    let target = locale.trim().to_ascii_lowercase();
    if target.is_empty() || target == "en" || target == "system" {
        return en;
    }
    let primary = target.split(['-', '_', '.']).next().unwrap_or("");
    for (lang, text) in translations {
        let candidate = lang.trim().to_ascii_lowercase();
        if candidate == target || (!primary.is_empty() && candidate == primary) {
            return text;
        }
    }
    en
}

/// Permission declared by a plugin and presented to the user before installation.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PluginPermission {
    /// Stable permission identifier (e.g. `"accessibility"`, `"media_remote"`, `"automation"`, `"clipboard"`).
    pub id: String,
    /// Human-readable title displayed in the consent sheet.
    pub title: String,
    /// Concise explanation of why the plugin requires this permission.
    pub reason: String,
}

/// Additional `.appex` bundle packaged inside the same companion host `.app`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AdditionalAppExtension {
    /// Relative path inside `<id>.maitilsplugin` to the additional `.appex` bundle.
    pub appex_path: String,
    /// `CFBundleIdentifier` of the additional `.appex`.
    pub bundle_id: String,
}

/// Metadata describing a headless companion macOS `.app` wrapping one or more `.appex` extensions.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AppExtensionManifest {
    /// Relative path inside `<plugin>.maitilsplugin` to the companion `.app` bundle.
    pub companion_app: String,
    /// Relative path inside `<plugin>.maitilsplugin` to the primary `.appex` bundle.
    pub appex_path: String,
    /// `CFBundleIdentifier` of the primary `.appex` (used for `pluginkit` and sandbox config mirroring).
    pub bundle_id: String,
    /// Subdirectory name inside the extension container's `Library/Application Support/`.
    #[serde(default)]
    pub config_mirror_subdir: String,
    /// Optional additional `.appex` bundles grouped under the same companion host `.app`.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub extra_extensions: Vec<AdditionalAppExtension>,
}

/// Localized option descriptor used in manifest-declared workspace override pickers.
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct LocalizedOption {
    pub value: String,
    pub label: String,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub labels: BTreeMap<String, String>,
}

impl LocalizedOption {
    /// Creates an option with an English default label and no extra translations.
    pub fn new(value: impl Into<String>, label: impl Into<String>) -> Self {
        Self {
            value: value.into(),
            label: label.into(),
            labels: BTreeMap::new(),
        }
    }

    /// Creates an option with an English default label and a Thai (`"th"`) translation.
    pub fn with_th(
        value: impl Into<String>,
        en: impl Into<String>,
        th: impl Into<String>,
    ) -> Self {
        let mut labels = BTreeMap::new();
        labels.insert("th".to_string(), th.into());
        Self {
            value: value.into(),
            label: en.into(),
            labels,
        }
    }
}

/// Declarative event trigger exported by a plugin for generic subscribers (e.g. `URL Hook`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TriggerContribution {
    pub id: String,
    pub label: String,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub labels: BTreeMap<String, String>,
    pub group: String,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub group_labels: BTreeMap<String, String>,
    #[serde(default)]
    pub system_image: String,
    #[serde(default)]
    pub supports_target: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub target_placeholder: Option<String>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub target_placeholders: BTreeMap<String, String>,
}

/// Value type returned lazily by a plugin condition predicate.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ConditionValueKind {
    Bool,
    String,
}

/// Declarative condition predicate exported by a plugin for rule engines.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ConditionContribution {
    pub id: String,
    pub label: String,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub labels: BTreeMap<String, String>,
    pub value_kind: ConditionValueKind,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub value_placeholder: Option<String>,
}

/// Declarative `maitils://<author>/<plugin>/<action>[/<arg>]` URL action descriptor.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct UrlActionContribution {
    pub action: String,
    pub label: String,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub labels: BTreeMap<String, String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub arg_placeholder: Option<String>,
    pub example: String,
}

/// Restore semantics used by Workspace Flow when leaving or switching workspaces.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum OverrideRestoreMode {
    Temporary,
    SnapshotStack,
}

/// Declarative per-workspace plugin setting rendered automatically by `Workspace Flow`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct WorkspaceOverrideContribution {
    pub id: String,
    pub label: String,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub labels: BTreeMap<String, String>,
    pub group: String,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub group_labels: BTreeMap<String, String>,
    pub restore_mode: OverrideRestoreMode,
    pub default_value: String,
    pub options: Vec<LocalizedOption>,
}

/// Whether a plugin provides or consumes a generic Host `PluginBus` service capability.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ServiceRole {
    Provider,
    Consumer,
}

/// Declarative cross-plugin service binding routed generically by the Host.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ServiceContribution {
    pub capability: String,
    pub role: ServiceRole,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub actions: Vec<String>,
}

/// Input widget / value type for a manifest-declared automation action parameter.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AutomationParamKind {
    Text,
    Int,
    Double,
    Bool,
    Select,
    DynamicSelect,
}

/// Typed parameter descriptor rendered inline inside `AutomationSettingsView`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct AutomationParamSpec {
    pub key: String,
    pub label: String,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub labels: BTreeMap<String, String>,
    pub kind: AutomationParamKind,
    #[serde(default)]
    pub required: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub default_value: Option<Value>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub placeholder: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub min: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub max: Option<f64>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub options: Vec<LocalizedOption>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub dynamic_source: Option<String>,
}

/// Typed action exported by a plugin for `Automation` (`kuranne/automation`) rules.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct AutomationActionContribution {
    /// Fully qualified `<author>/<plugin>.<action>` identifier.
    pub id: String,
    /// Action slug (`[a-z0-9_-]`).
    pub action: String,
    pub label: String,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub labels: BTreeMap<String, String>,
    #[serde(default)]
    pub system_image: String,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub params: Vec<AutomationParamSpec>,
}

/// Metadata declared inside `<plugin>.maitilsplugin/Contents/Resources/manifest.toml` and exported via FFI.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct PluginManifest {
    /// Stable scoped lowercase plugin identifier (`<author>/<plugin>`).
    pub id: String,
    /// Human-readable display name.
    pub name: String,
    /// Primary Settings/Store grouping category label declared by the plugin itself.
    pub category: String,
    /// Optional list of categories this plugin belongs to (falls back to `[category]` when empty).
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub categories: Vec<String>,
    /// Semantic version string of this plugin bundle.
    pub version: String,
    /// Host ABI version required by this plugin.
    pub plugin_api_version: u32,
    /// Concise single-sentence description shown in the Store and detail views.
    pub summary: String,
    /// Symbol token mapped to the host platform icon set (SF Symbols on macOS).
    pub system_image: String,
    /// Named tint token (`"orange"`, `"indigo"`, `"cyan"`, `"blue"`, etc.).
    pub tint: String,
    /// Dynamic library filename packaged inside the plugin bundle (e.g. `libfoo.dylib`).
    #[serde(default)]
    pub library: String,
    /// Supported operating systems (e.g. `["macos", "windows", "linux"]`). Empty means all platforms.
    #[serde(default)]
    pub platforms: Vec<String>,
    /// Optional per-OS native UI dynamic library filenames (e.g. `macos = "libfoo_ui.dylib"`).
    #[serde(default)]
    pub native_ui: BTreeMap<String, String>,
    /// Permissions declared by the plugin and reviewed before installation.
    #[serde(default)]
    pub permissions: Vec<PluginPermission>,
    /// Optional companion macOS app extension metadata registered via `pluginkit`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub app_extension: Option<AppExtensionManifest>,
    /// Event triggers emitted by this plugin onto the Host `PluginBus`.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub triggers: Vec<TriggerContribution>,
    /// Lazy condition predicates exposed by this plugin to rule engines.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub conditions: Vec<ConditionContribution>,
    /// Canonical `maitils://<author>/<plugin>/<action>` URL actions exposed by this plugin.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub url_actions: Vec<UrlActionContribution>,
    /// Typed automation actions discovered dynamically by `kuranne/automation`.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub automation_actions: Vec<AutomationActionContribution>,
    /// Per-workspace overrides discovered and rendered automatically by `Workspace Flow`.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub workspace_overrides: Vec<WorkspaceOverrideContribution>,
    /// Generic capability service provider/consumer declarations.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub services: Vec<ServiceContribution>,
}

impl PluginManifest {
    /// Returns deduplicated non-empty categories for this plugin, falling back to `[self.category]`.
    pub fn resolved_categories(&self) -> Vec<String> {
        let mut out = Vec::new();
        for raw in &self.categories {
            let trimmed = raw.trim();
            if !trimmed.is_empty() && !out.iter().any(|existing: &String| existing == trimmed) {
                out.push(trimmed.to_string());
            }
        }
        if out.is_empty() {
            let primary = self.category.trim();
            if !primary.is_empty() {
                out.push(primary.to_string());
            }
        }
        out
    }

    /// Returns `true` when this plugin supports `os` (empty `platforms` means cross-platform).
    pub fn supports_os(&self, os: &str) -> bool {
        if self.platforms.is_empty() {
            return true;
        }
        let target = os.trim().to_ascii_lowercase();
        self.platforms
            .iter()
            .any(|p| p.trim().to_ascii_lowercase() == target)
    }

    /// Returns the optional native UI library filename configured for `os`, if any.
    pub fn native_ui_library_for_os(&self, os: &str) -> Option<&str> {
        let target = os.trim().to_ascii_lowercase();
        self.native_ui
            .iter()
            .find(|(k, _)| k.trim().to_ascii_lowercase() == target)
            .map(|(_, v)| v.trim())
            .filter(|v| !v.is_empty())
    }
}

/// Declarative native settings page returned by [`MaitilsPlugin::render_ui`].
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct UiPage {
    pub title: String,
    pub subtitle: String,
    pub system_image: String,
    pub tint: String,
    pub help_text: String,
    pub enabled: bool,
    pub sections: Vec<UiSection>,
}

/// Logical group of declarative rows rendered inside a native grouped form section.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct UiSection {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub info_text: Option<String>,
    pub rows: Vec<UiRow>,
}

/// Interactive button descriptor reused across status rows and action bars.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct UiActionButton {
    pub id: String,
    pub label: String,
    #[serde(default)]
    pub disabled: bool,
}

/// Single option inside a declarative [`UiRow::Picker`].
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct UiPickerOption {
    pub value: String,
    pub label: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub system_image: Option<String>,
}

impl UiPickerOption {
    /// Creates a text-only picker option.
    pub fn new(value: impl Into<String>, label: impl Into<String>) -> Self {
        Self {
            value: value.into(),
            label: label.into(),
            system_image: None,
        }
    }

    /// Creates a picker option displaying an SF Symbol (used in icon segmented pickers).
    pub fn with_icon(
        value: impl Into<String>,
        label: impl Into<String>,
        system_image: impl Into<String>,
    ) -> Self {
        Self {
            value: value.into(),
            label: label.into(),
            system_image: Some(system_image.into()),
        }
    }
}

/// Single searchable row displayed inside a native [`UiOverlayList`] floating panel.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct UiOverlayItem {
    pub id: String,
    pub title: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub subtitle: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub badge: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub system_image: Option<String>,
}

/// Raycast-style searchable floating list rendered natively by the host shell.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct UiOverlayList {
    pub title: String,
    pub placeholder: String,
    pub items: Vec<UiOverlayItem>,
}

fn default_hud_style() -> String {
    "ring".to_string()
}

fn default_toast_position() -> String {
    "notch".to_string()
}

fn default_toast_duration() -> f64 {
    4.0
}

/// Liquid Glass notification toast rendered natively by the host shell (Notch or Dock).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct UiToast {
    pub title: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub subtitle: Option<String>,
    pub system_image: String,
    pub tint: String,
    #[serde(default = "default_toast_position")]
    pub position: String,
    #[serde(default = "default_toast_duration")]
    pub duration_secs: f64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sound: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub focus_app: Option<String>,
}

/// Draggable circular floating progress ring or Notch Box HUD rendered natively by the host shell.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct UiFloatingRing {
    /// Progress ratio in `0.0..=1.0` (e.g. remaining quota percentage).
    pub progress: f64,
    /// Compact text centered inside the ring or shown as primary metric in Notch Box (e.g. `"72%"`, `"128k"`, `"+4.2k"`).
    pub center_text: String,
    /// Optional tooltip/detail string shown on hover.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub detail_text: Option<String>,
    /// Semantic tint token (`"green"`, `"orange"`, `"red"`, `"purple"`, etc.).
    pub tint: String,
    /// Idle seconds before auto-hiding and releasing the native floating panel.
    pub auto_hide_secs: f64,
    /// Optional persisted screen X origin (defaults to top-right for ring, top-center under notch for notch_box).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pos_x: Option<f64>,
    /// Optional persisted screen Y origin.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pos_y: Option<f64>,
    /// Presentation style: `"ring"` (default circular ring) or `"notch_box"` (hover-expandable rounded pill).
    #[serde(default = "default_hud_style")]
    pub style: String,
    /// Optional concise header label (e.g. `"Claude"`, `"Codex"`, `"Antigravity"`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    /// Optional subtitle shown in expanded Notch Box (e.g. `"Claude Pro · 5h"`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub subtitle: Option<String>,
    /// Optional delta label shown in expanded Notch Box (e.g. `"+4.2k"`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub delta_text: Option<String>,
    /// Optional usage ratio label shown in expanded Notch Box (e.g. `"56k / 5M"`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub usage_text: Option<String>,
}

/// Individual declarative row rendered by the native OS host shell.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum UiRow {
    Status {
        label: String,
        value: String,
        #[serde(default)]
        is_warning: bool,
        #[serde(default)]
        monospace: bool,
    },
    StatusWithActions {
        label: String,
        value: String,
        #[serde(default)]
        is_warning: bool,
        actions: Vec<UiActionButton>,
    },
    Toggle {
        id: String,
        label: String,
        value: bool,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        info_text: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        path_preview: Option<String>,
    },
    TextField {
        id: String,
        label: String,
        value: String,
        placeholder: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        action_id: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        action_label: Option<String>,
    },
    IntField {
        id: String,
        label: String,
        value: i64,
        default_value: i64,
        min: i64,
        max: i64,
    },
    DoubleField {
        id: String,
        label: String,
        value: f64,
        default_value: f64,
        min: f64,
    },
    Picker {
        id: String,
        label: String,
        value: String,
        #[serde(default)]
        segmented: bool,
        options: Vec<UiPickerOption>,
    },
    EditableList {
        id: String,
        empty_placeholder: String,
        icon: String,
        add_prompt: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        extra_action_id: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        extra_action_label: Option<String>,
        #[serde(default)]
        ascii_only: bool,
        items: Vec<String>,
    },
    ActionBar {
        leading: Vec<UiActionButton>,
        trailing: Vec<UiActionButton>,
    },
    CompactDetail {
        title: String,
        value: String,
        caption: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        secondary_action_id: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        secondary_label: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        primary_action_id: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        primary_label: Option<String>,
    },
    ErrorCaption {
        text: String,
    },
}

/// User interaction dispatched from the native host renderer into the pure-Rust plugin.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum UiEvent {
    SetEnabled { value: bool },
    SetBool { id: String, value: bool },
    SetString { id: String, value: String },
    SetInt { id: String, value: i64 },
    SetDouble { id: String, value: f64 },
    AddListItem { id: String, value: String },
    RemoveListItem { id: String, value: String },
    EditListItem {
        id: String,
        old_value: String,
        new_value: String,
    },
    MoveListItem {
        id: String,
        from_index: usize,
        to_index: usize,
    },
    TriggerAction { id: String },
    SelectOverlayItem { id: String },
    TransformText { id: String, text: String },
    MeterUpdate {
        source: String,
        used: u64,
        limit: u64,
        delta: u64,
    },
    AgentSignal {
        source: String,
        state: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        title: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        subtitle: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        target_app: Option<String>,
        #[serde(default)]
        is_foreground: bool,
    },
    SavePosition { x: f64, y: f64 },
    ResetDefaults,
}

/// Declarative effect returned by a plugin telling the host shell what state or capability action to apply.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum HostEffect {
    SetField { key: String, value: Value },
    ListAdd { key: String, value: String },
    ListRemove { key: String, value: String },
    ListReplace {
        key: String,
        old_value: String,
        new_value: String,
    },
    ListMove {
        key: String,
        from_index: usize,
        to_index: usize,
    },
    CapabilityAction { action: String },
    ShowOverlayList { list: UiOverlayList },
    OpenUrl { url: String },
    OpenPath { path: String },
    RevealPath { path: String },
    KeepAwake {
        active: bool,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        minutes: Option<u64>,
        #[serde(default)]
        allow_display_sleep: bool,
        #[serde(default)]
        prevent_lid_sleep: bool,
        #[serde(default)]
        only_on_ac_power: bool,
        #[serde(default)]
        low_battery_cutoff: u8,
    },
    ReplaceSelectedText {
        text: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        switch_input_source: Option<String>,
    },
    ShowFloatingRing {
        ring: UiFloatingRing,
    },
    HideFloatingRing,
    ShowToast {
        toast: UiToast,
    },
    PlaySound {
        name: String,
    },
    CopyText {
        text: String,
    },
    ResetDefaults,
}

/// Envelope returned by [`MaitilsPlugin::handle_event`].
#[derive(Debug, Clone, PartialEq, Default, Serialize, Deserialize)]
pub struct PluginActionResponse {
    pub effects: Vec<HostEffect>,
}

impl PluginActionResponse {
    /// Returns a response containing a single [`HostEffect`].
    pub fn single(effect: HostEffect) -> Self {
        Self {
            effects: vec![effect],
        }
    }

    /// Returns an empty response when an event produces no effect.
    pub fn none() -> Self {
        Self {
            effects: Vec::new(),
        }
    }
}

/// Core trait implemented by every pure-Rust Maitils plugin.
pub trait MaitilsPlugin {
    /// Returns static manifest metadata describing this plugin.
    fn manifest() -> PluginManifest;

    /// Computes the declarative native settings page from the host's live context JSON.
    fn render_ui(context: &Value) -> UiPage;

    /// Maps a user UI event into declarative host effects.
    fn handle_event(context: &Value, event: UiEvent) -> PluginActionResponse;
}

/// Helper to return a JSON-serialized UTF-8 C string across the plugin C ABI.
pub fn into_c_json<T: Serialize>(value: &T) -> *mut std::ffi::c_char {
    let raw = serde_json::to_string(value).unwrap_or_else(|_| "{}".to_string());
    let safe = if raw.contains('\0') {
        raw.replace('\0', "")
    } else {
        raw
    };
    std::ffi::CString::new(safe)
        .map(std::ffi::CString::into_raw)
        .unwrap_or(std::ptr::null_mut())
}

/// Helper to parse an optional C JSON string pointer into a `serde_json::Value`.
///
/// # Safety
/// `ptr` must be either null or a valid NUL-terminated UTF-8 C string.
pub unsafe fn read_c_json_value(ptr: *const std::ffi::c_char) -> Value {
    if ptr.is_null() {
        return Value::Object(serde_json::Map::new());
    }
    let text = std::ffi::CStr::from_ptr(ptr).to_string_lossy();
    serde_json::from_str(&text).unwrap_or_else(|_| Value::Object(serde_json::Map::new()))
}

/// Helper to parse an optional C JSON string pointer into a [`UiEvent`].
///
/// # Safety
/// `ptr` must be either null or a valid NUL-terminated UTF-8 C string.
pub unsafe fn read_c_event(ptr: *const std::ffi::c_char) -> Option<UiEvent> {
    if ptr.is_null() {
        return None;
    }
    let text = std::ffi::CStr::from_ptr(ptr).to_string_lossy();
    serde_json::from_str(&text).ok()
}

/// Exports the 5 C-ABI entry points required by Maitils's `libloading` host loader.
#[macro_export]
macro_rules! export_maitils_plugin {
    ($ty:ty) => {
        #[no_mangle]
        pub extern "C" fn maitils_plugin_abi_version() -> u32 {
            $crate::PLUGIN_API_VERSION
        }

        #[no_mangle]
        pub extern "C" fn maitils_plugin_manifest_json() -> *mut ::std::ffi::c_char {
            let manifest = <$ty as $crate::MaitilsPlugin>::manifest();
            $crate::into_c_json(&manifest)
        }

        #[no_mangle]
        pub extern "C" fn maitils_plugin_render_ui_json(
            context_json: *const ::std::ffi::c_char,
        ) -> *mut ::std::ffi::c_char {
            let context = unsafe { $crate::read_c_json_value(context_json) };
            let page = <$ty as $crate::MaitilsPlugin>::render_ui(&context);
            $crate::into_c_json(&page)
        }

        #[no_mangle]
        pub extern "C" fn maitils_plugin_handle_event_json(
            context_json: *const ::std::ffi::c_char,
            event_json: *const ::std::ffi::c_char,
        ) -> *mut ::std::ffi::c_char {
            let context = unsafe { $crate::read_c_json_value(context_json) };
            let Some(event) = (unsafe { $crate::read_c_event(event_json) }) else {
                return $crate::into_c_json(&$crate::PluginActionResponse::none());
            };
            let response = <$ty as $crate::MaitilsPlugin>::handle_event(&context, event);
            $crate::into_c_json(&response)
        }

        #[no_mangle]
        pub extern "C" fn maitils_plugin_free_string(ptr: *mut ::std::ffi::c_char) {
            if !ptr.is_null() {
                unsafe {
                    drop(::std::ffi::CString::from_raw(ptr));
                }
            }
        }
    };
}

/// Returns the platform-appropriate dynamic library filename for a crate library stem.
pub fn platform_library_filename(lib_stem: &str) -> String {
    #[cfg(target_os = "macos")]
    {
        format!("lib{lib_stem}.dylib")
    }
    #[cfg(target_os = "windows")]
    {
        format!("{lib_stem}.dll")
    }
    #[cfg(all(not(target_os = "macos"), not(target_os = "windows")))]
    {
        format!("lib{lib_stem}.so")
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ui_row_and_event_round_trip_serde() {
        let row = UiRow::IntField {
            id: "tap_timeout_ms".into(),
            label: "Tap Threshold (ms)".into(),
            value: 250,
            default_value: 250,
            min: 50,
            max: 1000,
        };
        let encoded = serde_json::to_string(&row).unwrap();
        assert!(encoded.contains("\"type\":\"int_field\""));
        let decoded: UiRow = serde_json::from_str(&encoded).unwrap();
        assert_eq!(decoded, row);

        let event = UiEvent::AddListItem {
            id: "app_whitelist".into(),
            value: "com.spotify.client".into(),
        };
        let ev_json = serde_json::to_string(&event).unwrap();
        let ev_back: UiEvent = serde_json::from_str(&ev_json).unwrap();
        assert_eq!(ev_back, event);

        let overlay = HostEffect::ShowOverlayList {
            list: UiOverlayList {
                title: "Quick Pick".into(),
                placeholder: "Filter…".into(),
                items: vec![UiOverlayItem {
                    id: "30".into(),
                    title: "30 Minutes".into(),
                    subtitle: Some("Auto-expires".into()),
                    badge: Some("30m".into()),
                    system_image: Some("timer".into()),
                }],
            },
        };
        let ov_json = serde_json::to_string(&overlay).unwrap();
        assert!(ov_json.contains("\"type\":\"show_overlay_list\""));
        let ov_back: HostEffect = serde_json::from_str(&ov_json).unwrap();
        assert_eq!(ov_back, overlay);

        let select = UiEvent::SelectOverlayItem { id: "30".into() };
        let sel_json = serde_json::to_string(&select).unwrap();
        assert!(sel_json.contains("\"type\":\"select_overlay_item\""));
        assert_eq!(serde_json::from_str::<UiEvent>(&sel_json).unwrap(), select);

        let transform = UiEvent::TransformText {
            id: "fix_layout".into(),
            text: "l;ylfu".into(),
        };
        let tr_json = serde_json::to_string(&transform).unwrap();
        assert!(tr_json.contains("\"type\":\"transform_text\""));
        assert_eq!(serde_json::from_str::<UiEvent>(&tr_json).unwrap(), transform);

        let replace = HostEffect::ReplaceSelectedText {
            text: "สวัสดี".into(),
            switch_input_source: Some("th".into()),
        };
        let rep_json = serde_json::to_string(&replace).unwrap();
        assert!(rep_json.contains("\"type\":\"replace_selected_text\""));
        assert_eq!(serde_json::from_str::<HostEffect>(&rep_json).unwrap(), replace);

        let ring_effect = HostEffect::ShowFloatingRing {
            ring: UiFloatingRing {
                progress: 0.72,
                center_text: "72%".into(),
                detail_text: Some("claude · 56k / 200k".into()),
                tint: "green".into(),
                auto_hide_secs: 8.0,
                pos_x: Some(1200.0),
                pos_y: Some(740.0),
                style: "notch_box".into(),
                title: Some("Claude".into()),
                subtitle: Some("Claude Pro · 5h".into()),
                delta_text: Some("+4.2k".into()),
                usage_text: Some("56k / 5M".into()),
            },
        };
        let ring_json = serde_json::to_string(&ring_effect).unwrap();
        assert!(ring_json.contains("\"type\":\"show_floating_ring\""));
        assert_eq!(serde_json::from_str::<HostEffect>(&ring_json).unwrap(), ring_effect);

        let signal = UiEvent::AgentSignal {
            source: "claude".into(),
            state: "done".into(),
            title: Some("Build passed".into()),
            subtitle: Some("6/6 checks".into()),
            target_app: Some("com.example.Terminal".into()),
            is_foreground: false,
        };
        let sig_json = serde_json::to_string(&signal).unwrap();
        assert!(sig_json.contains("\"type\":\"agent_signal\""));
        assert_eq!(serde_json::from_str::<UiEvent>(&sig_json).unwrap(), signal);

        let toast_effect = HostEffect::ShowToast {
            toast: UiToast {
                title: "Claude finished".into(),
                subtitle: Some("6/6 checks".into()),
                system_image: "checkmark.circle.fill".into(),
                tint: "green".into(),
                position: "notch".into(),
                duration_secs: 4.0,
                sound: Some("Glass".into()),
                focus_app: Some("com.example.Terminal".into()),
            },
        };
        let toast_json = serde_json::to_string(&toast_effect).unwrap();
        assert!(toast_json.contains("\"type\":\"show_toast\""));
        assert_eq!(serde_json::from_str::<HostEffect>(&toast_json).unwrap(), toast_effect);

        let sound_effect = HostEffect::PlaySound { name: "Glass".into() };
        assert_eq!(
            serde_json::from_str::<HostEffect>(&serde_json::to_string(&sound_effect).unwrap()).unwrap(),
            sound_effect
        );

        let copy_effect = HostEffect::CopyText { text: "echo hi".into() };
        assert_eq!(
            serde_json::from_str::<HostEffect>(&serde_json::to_string(&copy_effect).unwrap()).unwrap(),
            copy_effect
        );
    }

    #[test]
    fn manifest_platform_and_native_ui_helpers() {
        let mut native_ui = BTreeMap::new();
        native_ui.insert("macos".into(), "libdemo_ui.dylib".into());
        native_ui.insert("linux".into(), "   ".into());

        let manifest = PluginManifest {
            id: "demo/plugin".into(),
            name: "Demo".into(),
            category: "Utilities".into(),
            categories: Vec::new(),
            version: "0.2.0".into(),
            plugin_api_version: PLUGIN_API_VERSION,
            summary: "Demo".into(),
            system_image: "star".into(),
            tint: "blue".into(),
            library: "libdemo.dylib".into(),
            platforms: vec!["macOS".into()],
            native_ui,
            permissions: vec![],
            app_extension: None,
            triggers: vec![TriggerContribution {
                id: "demo/plugin.done".into(),
                label: "Done".into(),
                labels: BTreeMap::from([("th".into(), "เสร็จ".into())]),
                group: "Demo".into(),
                group_labels: BTreeMap::new(),
                system_image: "checkmark".into(),
                supports_target: true,
                target_placeholder: Some("target".into()),
                target_placeholders: BTreeMap::new(),
            }],
            conditions: vec![ConditionContribution {
                id: "demo/plugin.state.busy".into(),
                label: "Busy".into(),
                labels: BTreeMap::new(),
                value_kind: ConditionValueKind::Bool,
                value_placeholder: None,
            }],
            url_actions: vec![UrlActionContribution {
                action: "run".into(),
                label: "Run".into(),
                labels: BTreeMap::new(),
                arg_placeholder: None,
                example: "maitils://demo/plugin/run".into(),
            }],
            automation_actions: vec![AutomationActionContribution {
                id: "demo/plugin.run".into(),
                action: "run".into(),
                label: "Run".into(),
                labels: BTreeMap::new(),
                system_image: "play.circle".into(),
                params: vec![AutomationParamSpec {
                    key: "target".into(),
                    label: "Target".into(),
                    labels: BTreeMap::new(),
                    kind: AutomationParamKind::Text,
                    required: false,
                    default_value: None,
                    placeholder: Some("value".into()),
                    min: None,
                    max: None,
                    options: Vec::new(),
                    dynamic_source: None,
                }],
            }],
            workspace_overrides: vec![WorkspaceOverrideContribution {
                id: "demo/plugin.mode".into(),
                label: "Mode".into(),
                labels: BTreeMap::new(),
                group: "Demo".into(),
                group_labels: BTreeMap::new(),
                restore_mode: OverrideRestoreMode::SnapshotStack,
                default_value: "keep".into(),
                options: vec![LocalizedOption::with_th("keep", "Keep", "คงเดิม")],
            }],
            services: vec![ServiceContribution {
                capability: "demo.service".into(),
                role: ServiceRole::Provider,
                actions: vec!["ping".into()],
            }],
        };

        let back: PluginManifest =
            serde_json::from_str(&serde_json::to_string(&manifest).unwrap()).unwrap();
        assert_eq!(back, manifest);
        assert_eq!(parse_scoped_plugin_id("kuranne/agent-noti"), Ok(("kuranne", "agent-noti")));
        assert!(parse_scoped_plugin_id("agent-noti").is_err());
        assert!(parse_scoped_plugin_id("../evil/plugin").is_err());
        assert!(validate_contribution_id("kuranne/agent-noti", "kuranne/agent-noti.state.active").is_ok());
        assert!(validate_contribution_id("kuranne/agent-noti", "alice/other.active").is_err());
        assert_eq!(plugin_archive_stem("kuranne/agent-noti"), Some("kuranne--agent-noti".into()));

        assert!(manifest.supports_os("macos"));
        assert!(!manifest.supports_os("windows"));
        assert_eq!(
            manifest.native_ui_library_for_os("macos"),
            Some("libdemo_ui.dylib")
        );
        assert_eq!(manifest.native_ui_library_for_os("linux"), None);
        assert_eq!(manifest.native_ui_library_for_os("windows"), None);
    }

    #[test]
    fn locale_helpers_resolve_and_fallback() {
        assert_eq!(normalize_locale(""), "en");
        assert_eq!(normalize_locale("system"), "en");
        assert_eq!(normalize_locale("th-TH"), "th");
        assert_eq!(normalize_locale("en_US.UTF-8"), "en");

        let ctx = serde_json::json!({ "locale": "th-TH" });
        assert_eq!(resolve_locale(&ctx), "th-TH");
        assert_eq!(
            t(resolve_locale(&ctx), "Settings", &[("th", "การตั้งค่า")]),
            "การตั้งค่า"
        );
        assert_eq!(t("ja", "Settings", &[("th", "การตั้งค่า")]), "Settings");

        let empty_ctx = serde_json::json!({});
        assert_eq!(resolve_locale(&empty_ctx), "en");
    }

    #[test]
    fn editable_list_events_and_ascii_only_round_trip() {
        let legacy_json = serde_json::json!({
            "type": "editable_list",
            "id": "items",
            "empty_placeholder": "None",
            "icon": "list.bullet",
            "add_prompt": "Add...",
            "items": ["a", "b"]
        });
        let decoded: UiRow = serde_json::from_value(legacy_json).unwrap();
        match decoded {
            UiRow::EditableList { ascii_only, .. } => assert!(!ascii_only),
            _ => panic!("expected EditableList"),
        }

        let edit_ev = UiEvent::EditListItem {
            id: "ignored_apps".into(),
            old_value: "a".into(),
            new_value: "b".into(),
        };
        let back_edit: UiEvent =
            serde_json::from_str(&serde_json::to_string(&edit_ev).unwrap()).unwrap();
        assert_eq!(back_edit, edit_ev);

        let move_ev = UiEvent::MoveListItem {
            id: "ignored_apps".into(),
            from_index: 0,
            to_index: 1,
        };
        let back_move: UiEvent =
            serde_json::from_str(&serde_json::to_string(&move_ev).unwrap()).unwrap();
        assert_eq!(back_move, move_ev);

        let replace_fx = HostEffect::ListReplace {
            key: "ignored_apps".into(),
            old_value: "a".into(),
            new_value: "b".into(),
        };
        assert_eq!(
            serde_json::from_str::<HostEffect>(&serde_json::to_string(&replace_fx).unwrap()).unwrap(),
            replace_fx
        );

        let move_fx = HostEffect::ListMove {
            key: "ignored_apps".into(),
            from_index: 1,
            to_index: 0,
        };
        assert_eq!(
            serde_json::from_str::<HostEffect>(&serde_json::to_string(&move_fx).unwrap()).unwrap(),
            move_fx
        );
    }
}
