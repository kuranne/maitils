//! Cross-platform pure-Rust SDK for Maitils ABI v5 plugins.
//!
//! Built on top of the zero-dependency [`maitils_abi`] C-ABI contract:
//! - Single exported symbol: `maitils_plugin_entry()`
//! - Bidirectional `QueryInterface` (`MaitilsHost` / `MaitilsPlugin`)
//! - Stateful plugin instances (`init` / `start` / `stop` / `destroy`)
//! - Generic `ContractEntry` registry (Core has zero domain knowledge)
//! - Open Capability-ID UI / Event / Effect envelopes (`{ kind, payload, ext }`)

use std::collections::BTreeMap;
use std::ffi::{c_char, c_void, CStr, CString};
use std::ptr;

pub use maitils_abi::{
    fnv1a_64, MaitilsByteSlice, MaitilsExtHeader, MaitilsHost, MaitilsHostBusV1,
    MaitilsHostConfigV1, MaitilsHostUiCapsV1, MaitilsOwnedBuffer,
    MaitilsPlugin as RawMaitilsPlugin, MaitilsPluginBusInterestV1, MaitilsPluginDeclarativeUiV1,
    MaitilsPluginEntry, MaitilsPluginFactoryV1, CAP_HOST_BUS_V1, CAP_HOST_CONFIG_V1,
    CAP_HOST_UI_CAPS_V1, CAP_PLUGIN_BUS_INTEREST_V1, CAP_PLUGIN_FACTORY_V1,
    CAP_PLUGIN_UI_DECLARATIVE_V1, MAITILS_ABI_MAJOR, MAITILS_ABI_MINOR,
    MAITILS_EXT_FLAG_MUST_UNDERSTAND,
};
use serde::{Deserialize, Serialize};
use serde_json::Value;

/// Host plugin ABI major version matched against `maitils_plugin_entry().abi_major` and `manifest.toml`.
pub const PLUGIN_API_VERSION: u32 = MAITILS_ABI_MAJOR;

/* -------------------------------------------------------------------------- */
/* Standard Contract & Open Envelope Kind Constants                           */
/* -------------------------------------------------------------------------- */

pub mod contracts {
    pub const AUTOMATION_TRIGGER_V1: &str = "kuranne/automation.trigger/1";
    pub const AUTOMATION_CONDITION_V1: &str = "kuranne/automation.condition/1";
    pub const AUTOMATION_ACTION_V1: &str = "kuranne/automation.action/1";
    pub const WORKSPACE_OVERRIDE_V1: &str = "kuranne/workspace-flow.override/1";
    pub const URL_ACTION_V1: &str = "maitils.url.action/1";
    pub const SERVICE_V1: &str = "maitils.service/1";
}

pub mod ui_kinds {
    pub const STATUS: &str = "maitils.ui.status/1";
    pub const STATUS_WITH_ACTIONS: &str = "maitils.ui.status_with_actions/1";
    pub const TOGGLE: &str = "maitils.ui.toggle/1";
    pub const TEXT_FIELD: &str = "maitils.ui.text_field/1";
    pub const INT_FIELD: &str = "maitils.ui.int_field/1";
    pub const DOUBLE_FIELD: &str = "maitils.ui.double_field/1";
    pub const PICKER: &str = "maitils.ui.picker/1";
    pub const EDITABLE_LIST: &str = "maitils.ui.editable_list/1";
    pub const ACTION_BAR: &str = "maitils.ui.action_bar/1";
    pub const COMPACT_DETAIL: &str = "maitils.ui.compact_detail/1";
    pub const ERROR_CAPTION: &str = "maitils.ui.error_caption/1";
}

pub mod event_kinds {
    pub const SET_ENABLED: &str = "maitils.event.set_enabled/1";
    pub const SET_BOOL: &str = "maitils.event.set_bool/1";
    pub const SET_STRING: &str = "maitils.event.set_string/1";
    pub const SET_INT: &str = "maitils.event.set_int/1";
    pub const SET_DOUBLE: &str = "maitils.event.set_double/1";
    pub const ADD_LIST_ITEM: &str = "maitils.event.add_list_item/1";
    pub const REMOVE_LIST_ITEM: &str = "maitils.event.remove_list_item/1";
    pub const EDIT_LIST_ITEM: &str = "maitils.event.edit_list_item/1";
    pub const MOVE_LIST_ITEM: &str = "maitils.event.move_list_item/1";
    pub const TRIGGER_ACTION: &str = "maitils.event.trigger_action/1";
    pub const SELECT_OVERLAY_ITEM: &str = "maitils.event.select_overlay_item/1";
    pub const TRANSFORM_TEXT: &str = "maitils.event.transform_text/1";
    pub const METER_UPDATE: &str = "maitils.event.meter_update/1";
    pub const AGENT_SIGNAL: &str = "maitils.event.agent_signal/1";
    pub const SAVE_POSITION: &str = "maitils.event.save_position/1";
    pub const RESET_DEFAULTS: &str = "maitils.event.reset_defaults/1";
}

pub mod effect_kinds {
    pub const SET_FIELD: &str = "maitils.effect.set_field/1";
    pub const LIST_ADD: &str = "maitils.effect.list_add/1";
    pub const LIST_REMOVE: &str = "maitils.effect.list_remove/1";
    pub const LIST_REPLACE: &str = "maitils.effect.list_replace/1";
    pub const LIST_MOVE: &str = "maitils.effect.list_move/1";
    pub const CAPABILITY_ACTION: &str = "maitils.effect.capability_action/1";
    pub const SHOW_OVERLAY_LIST: &str = "maitils.effect.show_overlay_list/1";
    pub const OPEN_URL: &str = "maitils.effect.open_url/1";
    pub const OPEN_PATH: &str = "maitils.effect.open_path/1";
    pub const REVEAL_PATH: &str = "maitils.effect.reveal_path/1";
    pub const KEEP_AWAKE: &str = "maitils.effect.keep_awake/1";
    pub const REPLACE_SELECTED_TEXT: &str = "maitils.effect.replace_selected_text/1";
    pub const SHOW_FLOATING_RING: &str = "maitils.effect.show_floating_ring/1";
    pub const HIDE_FLOATING_RING: &str = "maitils.effect.hide_floating_ring/1";
    pub const SHOW_TOAST: &str = "maitils.effect.show_toast/1";
    pub const PLAY_SOUND: &str = "maitils.effect.play_sound/1";
    pub const COPY_TEXT: &str = "maitils.effect.copy_text/1";
    pub const RESET_DEFAULTS: &str = "maitils.effect.reset_defaults/1";
}

/// Standard Command Palette widget template kinds (`maitils.widget.*/1`).
pub mod widget_kinds {
    pub const TILE: &str = "maitils.widget.tile/1";
    pub const METER: &str = "maitils.widget.meter/1";
    pub const ACTION_STRIP: &str = "maitils.widget.action_strip/1";
    pub const KEY_VALUE: &str = "maitils.widget.key_value/1";
    pub const RESULT_CARD: &str = "maitils.widget.result_card/1";
}

/// Compact interactive button rendered inside a [`PaletteWidgetNode`].
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PaletteWidgetButton {
    pub id: String,
    pub label: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub system_image: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub style: Option<String>,
}

/// Declarative widget node returned by `palette.widget` providers over `PluginBus`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct PaletteWidgetNode {
    pub kind: String,
    pub id: String,
    pub plugin_id: String,
    pub title: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub subtitle: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub system_image: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tint: Option<String>,
    #[serde(default)]
    pub payload: Value,
}

impl PaletteWidgetNode {
    /// Builds a compact status tile with optional action buttons (`maitils.widget.tile/1`).
    pub fn tile(
        id: impl Into<String>,
        plugin_id: impl Into<String>,
        title: impl Into<String>,
        subtitle: Option<String>,
        system_image: Option<String>,
        tint: Option<String>,
        buttons: Vec<PaletteWidgetButton>,
    ) -> Self {
        Self {
            kind: widget_kinds::TILE.into(),
            id: id.into(),
            plugin_id: plugin_id.into(),
            title: title.into(),
            subtitle,
            system_image,
            tint,
            payload: serde_json::json!({ "buttons": buttons }),
        }
    }

    /// Builds a normalized progress/meter widget (`maitils.widget.meter/1`, `value` clamped `0.0..=1.0`).
    #[allow(clippy::too_many_arguments)]
    pub fn meter(
        id: impl Into<String>,
        plugin_id: impl Into<String>,
        title: impl Into<String>,
        subtitle: Option<String>,
        system_image: Option<String>,
        tint: Option<String>,
        value: f64,
        label: impl Into<String>,
    ) -> Self {
        Self {
            kind: widget_kinds::METER.into(),
            id: id.into(),
            plugin_id: plugin_id.into(),
            title: title.into(),
            subtitle,
            system_image,
            tint,
            payload: serde_json::json!({
                "value": value.clamp(0.0, 1.0),
                "label": label.into(),
            }),
        }
    }

    /// Builds a horizontal strip of quick action buttons (`maitils.widget.action_strip/1`).
    pub fn action_strip(
        id: impl Into<String>,
        plugin_id: impl Into<String>,
        title: impl Into<String>,
        subtitle: Option<String>,
        system_image: Option<String>,
        tint: Option<String>,
        buttons: Vec<PaletteWidgetButton>,
    ) -> Self {
        Self {
            kind: widget_kinds::ACTION_STRIP.into(),
            id: id.into(),
            plugin_id: plugin_id.into(),
            title: title.into(),
            subtitle,
            system_image,
            tint,
            payload: serde_json::json!({ "buttons": buttons }),
        }
    }

    /// Builds a compact key/value summary widget (`maitils.widget.key_value/1`).
    pub fn key_value(
        id: impl Into<String>,
        plugin_id: impl Into<String>,
        title: impl Into<String>,
        subtitle: Option<String>,
        system_image: Option<String>,
        tint: Option<String>,
        rows: Vec<(String, String)>,
    ) -> Self {
        let encoded_rows: Vec<Value> = rows
            .into_iter()
            .map(|(k, v)| serde_json::json!({ "key": k, "value": v }))
            .collect();
        Self {
            kind: widget_kinds::KEY_VALUE.into(),
            id: id.into(),
            plugin_id: plugin_id.into(),
            title: title.into(),
            subtitle,
            system_image,
            tint,
            payload: serde_json::json!({ "rows": encoded_rows }),
        }
    }

    /// Builds a full-width (`8u`) live query result card (`maitils.widget.result_card/1`).
    #[allow(clippy::too_many_arguments)]
    pub fn result_card(
        id: impl Into<String>,
        plugin_id: impl Into<String>,
        title: impl Into<String>,
        subtitle: Option<String>,
        system_image: Option<String>,
        tint: Option<String>,
        input_text: impl Into<String>,
        output_text: impl Into<String>,
        copy_value: Option<String>,
        priority: i32,
        buttons: Vec<PaletteWidgetButton>,
    ) -> Self {
        Self {
            kind: widget_kinds::RESULT_CARD.into(),
            id: id.into(),
            plugin_id: plugin_id.into(),
            title: title.into(),
            subtitle,
            system_image,
            tint,
            payload: serde_json::json!({
                "input_text": input_text.into(),
                "output_text": output_text.into(),
                "copy_value": copy_value,
                "priority": priority.clamp(0, 100),
                "default_span": 8,
                "buttons": buttons,
            }),
        }
    }
}

/* -------------------------------------------------------------------------- */
/* Identifier & Locale Helpers                                                */
/* -------------------------------------------------------------------------- */

fn is_valid_id_segment(seg: &str) -> bool {
    let bytes = seg.as_bytes();
    if bytes.is_empty() || bytes.len() > 64 {
        return false;
    }
    let first_ok = bytes[0].is_ascii_lowercase() || bytes[0].is_ascii_digit();
    let last_ok =
        bytes[bytes.len() - 1].is_ascii_lowercase() || bytes[bytes.len() - 1].is_ascii_digit();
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
        return Err(format!(
            "Invalid contribution ID {full_id:?} (missing '.' suffix)"
        ));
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

/// Host operating system identifier matching Rust `std::env::consts::OS`.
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

/// Normalizes a BCP-47 / POSIX locale string into its lowercase primary language subtag.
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

/* -------------------------------------------------------------------------- */
/* Manifest & Generic Contract Registry                                       */
/* -------------------------------------------------------------------------- */

/// Permission declared by a plugin and presented to the user before installation.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PluginPermission {
    pub id: String,
    pub title: String,
    pub reason: String,
}

/// Additional `.appex` bundle packaged inside the same companion host `.app`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AdditionalAppExtension {
    pub appex_path: String,
    pub bundle_id: String,
}

/// Metadata describing a headless companion macOS `.app` wrapping one or more `.appex` extensions.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AppExtensionManifest {
    pub companion_app: String,
    pub appex_path: String,
    pub bundle_id: String,
    #[serde(default)]
    pub config_mirror_subdir: String,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub extra_extensions: Vec<AdditionalAppExtension>,
}

/// Generic domain-agnostic contract entry declared statically in `PluginManifest`
/// or advertised dynamically at runtime on the Neutral `PluginBus`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ContractEntry {
    /// Contract schema ID (e.g. `"kuranne/automation.action/1"`, `"maitils.url.action/1"`).
    pub contract_type: String,
    /// Fully qualified entry ID strictly prefixed with `<manifest.id>.`.
    pub id: String,
    /// Free-form JSON descriptor conforming to `contract_type`'s schema.
    #[serde(default)]
    pub descriptor: Value,
}

impl ContractEntry {
    /// Creates a custom contract entry for any plugin-defined `contract_type`.
    pub fn custom(
        contract_type: impl Into<String>,
        id: impl Into<String>,
        descriptor: Value,
    ) -> Self {
        Self {
            contract_type: contract_type.into(),
            id: id.into(),
            descriptor,
        }
    }

    /// Wraps a [`TriggerContribution`] as a generic contract entry.
    pub fn automation_trigger(spec: TriggerContribution) -> Self {
        let id = spec.id.clone();
        Self::custom(
            contracts::AUTOMATION_TRIGGER_V1,
            id,
            serde_json::to_value(spec).unwrap_or(Value::Null),
        )
    }

    /// Wraps a [`ConditionContribution`] as a generic contract entry.
    pub fn automation_condition(spec: ConditionContribution) -> Self {
        let id = spec.id.clone();
        Self::custom(
            contracts::AUTOMATION_CONDITION_V1,
            id,
            serde_json::to_value(spec).unwrap_or(Value::Null),
        )
    }

    /// Wraps an [`AutomationActionContribution`] as a generic contract entry.
    pub fn automation_action(spec: AutomationActionContribution) -> Self {
        let id = spec.id.clone();
        Self::custom(
            contracts::AUTOMATION_ACTION_V1,
            id,
            serde_json::to_value(spec).unwrap_or(Value::Null),
        )
    }

    /// Wraps a [`WorkspaceOverrideContribution`] as a generic contract entry.
    pub fn workspace_override(spec: WorkspaceOverrideContribution) -> Self {
        let id = spec.id.clone();
        Self::custom(
            contracts::WORKSPACE_OVERRIDE_V1,
            id,
            serde_json::to_value(spec).unwrap_or(Value::Null),
        )
    }

    /// Wraps a [`UrlActionContribution`] as a generic contract entry owned by `plugin_id`.
    pub fn url_action(plugin_id: &str, spec: UrlActionContribution) -> Self {
        let id = format!("{plugin_id}.url.{}", spec.action);
        Self::custom(
            contracts::URL_ACTION_V1,
            id,
            serde_json::to_value(spec).unwrap_or(Value::Null),
        )
    }

    /// Wraps a [`ServiceContribution`] as a generic contract entry owned by `plugin_id`.
    pub fn service(plugin_id: &str, spec: ServiceContribution) -> Self {
        let role = match spec.role {
            ServiceRole::Provider => "provider",
            ServiceRole::Consumer => "consumer",
        };
        let id = format!("{plugin_id}.service.{role}.{}", spec.capability);
        Self::custom(
            contracts::SERVICE_V1,
            id,
            serde_json::to_value(spec).unwrap_or(Value::Null),
        )
    }
}

/// Localized option descriptor used in manifest-declared override/param pickers.
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct LocalizedOption {
    pub value: String,
    pub label: String,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub labels: BTreeMap<String, String>,
}

impl LocalizedOption {
    pub fn new(value: impl Into<String>, label: impl Into<String>) -> Self {
        Self {
            value: value.into(),
            label: label.into(),
            labels: BTreeMap::new(),
        }
    }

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

/// Helper descriptor for `"kuranne/automation.trigger/1"` contracts.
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

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ConditionValueKind {
    Bool,
    String,
}

/// Helper descriptor for `"kuranne/automation.condition/1"` contracts.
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

/// Helper descriptor for `"maitils.url.action/1"` contracts.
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

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum OverrideRestoreMode {
    Temporary,
    SnapshotStack,
}

/// Helper descriptor for `"kuranne/workspace-flow.override/1"` contracts.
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
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub dynamic_source: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ServiceRole {
    Provider,
    Consumer,
}

/// Helper descriptor for `"maitils.service/1"` contracts.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ServiceContribution {
    pub capability: String,
    pub role: ServiceRole,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub actions: Vec<String>,
}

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

/// Helper descriptor for `"kuranne/automation.action/1"` contracts.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct AutomationActionContribution {
    pub id: String,
    pub action: String,
    pub label: String,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub labels: BTreeMap<String, String>,
    #[serde(default)]
    pub system_image: String,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub params: Vec<AutomationParamSpec>,
}

/// Metadata declared inside `<plugin>.maitilsplugin/Contents/Resources/manifest.toml` and exported via ABI v5.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct PluginManifest {
    pub id: String,
    pub name: String,
    pub category: String,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub categories: Vec<String>,
    pub version: String,
    pub plugin_api_version: u32,
    pub summary: String,
    pub system_image: String,
    pub tint: String,
    #[serde(default)]
    pub library: String,
    #[serde(default)]
    pub platforms: Vec<String>,
    #[serde(default)]
    pub native_ui: BTreeMap<String, String>,
    #[serde(default)]
    pub permissions: Vec<PluginPermission>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub app_extension: Option<AppExtensionManifest>,
    /// Generic domain-agnostic contracts auto-registered on the Neutral `PluginBus`.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub contracts: Vec<ContractEntry>,
}

impl PluginManifest {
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

    pub fn supports_os(&self, os: &str) -> bool {
        if self.platforms.is_empty() {
            return true;
        }
        let target = os.trim().to_ascii_lowercase();
        self.platforms
            .iter()
            .any(|p| p.trim().to_ascii_lowercase() == target)
    }

    pub fn native_ui_library_for_os(&self, os: &str) -> Option<&str> {
        let target = os.trim().to_ascii_lowercase();
        self.native_ui
            .iter()
            .find(|(k, _)| k.trim().to_ascii_lowercase() == target)
            .map(|(_, v)| v.trim())
            .filter(|v| !v.is_empty())
    }

    pub fn has_permission(&self, id: &str) -> bool {
        self.permissions.iter().any(|p| p.id == id)
    }
}

/* -------------------------------------------------------------------------- */
/* Open Capability-ID UI / Event / Effect Envelopes                           */
/* -------------------------------------------------------------------------- */

/// Open UI node envelope serialized as `{ "kind": "maitils.ui.*/1", "payload": {...}, "ext"?: {...} }`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct UiNode {
    pub kind: String,
    #[serde(default)]
    pub payload: Value,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ext: Option<Value>,
}

impl UiNode {
    /// Creates a custom open-schema UI node that older hosts can safely skip or fallback.
    pub fn custom(kind: impl Into<String>, payload: Value) -> Self {
        Self {
            kind: kind.into(),
            payload,
            ext: None,
        }
    }
}

/// Open event envelope dispatched from host into plugin.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct UiEventEnvelope {
    pub kind: String,
    #[serde(default)]
    pub payload: Value,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ext: Option<Value>,
}

impl UiEventEnvelope {
    pub fn custom(kind: impl Into<String>, payload: Value) -> Self {
        Self {
            kind: kind.into(),
            payload,
            ext: None,
        }
    }

    /// Decodes this envelope into a standard typed [`UiEvent`], returning `None` for custom/unknown kinds.
    pub fn as_standard_event(&self) -> Option<UiEvent> {
        UiEvent::from_envelope(self)
    }
}

/// Open effect envelope returned from plugin to host.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct HostEffectEnvelope {
    pub kind: String,
    #[serde(default)]
    pub payload: Value,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ext: Option<Value>,
}

impl HostEffectEnvelope {
    pub fn custom(kind: impl Into<String>, payload: Value) -> Self {
        Self {
            kind: kind.into(),
            payload,
            ext: None,
        }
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

/// Logical group of open UI nodes rendered inside a native grouped form section.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct UiSection {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub info_text: Option<String>,
    pub rows: Vec<UiNode>,
}

/// Envelope returned by [`MaitilsPlugin::handle_event`].
#[derive(Debug, Clone, PartialEq, Default, Serialize, Deserialize)]
pub struct PluginActionResponse {
    pub effects: Vec<HostEffectEnvelope>,
}

impl PluginActionResponse {
    pub fn single(effect: impl Into<HostEffectEnvelope>) -> Self {
        Self {
            effects: vec![effect.into()],
        }
    }

    pub fn from_effects(effects: impl IntoIterator<Item = impl Into<HostEffectEnvelope>>) -> Self {
        Self {
            effects: effects.into_iter().map(Into::into).collect(),
        }
    }

    pub fn none() -> Self {
        Self {
            effects: Vec::new(),
        }
    }
}

/* -------------------------------------------------------------------------- */
/* Typed Ergonomic Builders (encode/decode to open capability-ID envelopes)   */
/* -------------------------------------------------------------------------- */

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct UiActionButton {
    pub id: String,
    pub label: String,
    #[serde(default)]
    pub disabled: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct UiPickerOption {
    pub value: String,
    pub label: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub system_image: Option<String>,
}

impl UiPickerOption {
    pub fn new(value: impl Into<String>, label: impl Into<String>) -> Self {
        Self {
            value: value.into(),
            label: label.into(),
            system_image: None,
        }
    }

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

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct UiFloatingRing {
    pub progress: f64,
    pub center_text: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub detail_text: Option<String>,
    pub tint: String,
    pub auto_hide_secs: f64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pos_x: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pos_y: Option<f64>,
    #[serde(default = "default_hud_style")]
    pub style: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub subtitle: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub delta_text: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub usage_text: Option<String>,
}

/// Typed ergonomic builder converted into open [`UiNode`] envelopes via `From<UiRow> for UiNode`.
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

fn split_tag_and_payload(mut val: Value) -> Value {
    if let Some(obj) = val.as_object_mut() {
        obj.remove("type");
    }
    val
}

impl UiRow {
    pub fn kind(&self) -> &'static str {
        match self {
            UiRow::Status { .. } => ui_kinds::STATUS,
            UiRow::StatusWithActions { .. } => ui_kinds::STATUS_WITH_ACTIONS,
            UiRow::Toggle { .. } => ui_kinds::TOGGLE,
            UiRow::TextField { .. } => ui_kinds::TEXT_FIELD,
            UiRow::IntField { .. } => ui_kinds::INT_FIELD,
            UiRow::DoubleField { .. } => ui_kinds::DOUBLE_FIELD,
            UiRow::Picker { .. } => ui_kinds::PICKER,
            UiRow::EditableList { .. } => ui_kinds::EDITABLE_LIST,
            UiRow::ActionBar { .. } => ui_kinds::ACTION_BAR,
            UiRow::CompactDetail { .. } => ui_kinds::COMPACT_DETAIL,
            UiRow::ErrorCaption { .. } => ui_kinds::ERROR_CAPTION,
        }
    }

    pub fn to_node(self) -> UiNode {
        let kind = self.kind();
        let payload = split_tag_and_payload(serde_json::to_value(&self).unwrap_or(Value::Null));
        UiNode::custom(kind, payload)
    }
}

impl From<UiRow> for UiNode {
    fn from(value: UiRow) -> Self {
        value.to_node()
    }
}

/// Typed ergonomic event helper decoded from or encoded into [`UiEventEnvelope`].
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

impl UiEvent {
    pub fn kind(&self) -> &'static str {
        match self {
            UiEvent::SetEnabled { .. } => event_kinds::SET_ENABLED,
            UiEvent::SetBool { .. } => event_kinds::SET_BOOL,
            UiEvent::SetString { .. } => event_kinds::SET_STRING,
            UiEvent::SetInt { .. } => event_kinds::SET_INT,
            UiEvent::SetDouble { .. } => event_kinds::SET_DOUBLE,
            UiEvent::AddListItem { .. } => event_kinds::ADD_LIST_ITEM,
            UiEvent::RemoveListItem { .. } => event_kinds::REMOVE_LIST_ITEM,
            UiEvent::EditListItem { .. } => event_kinds::EDIT_LIST_ITEM,
            UiEvent::MoveListItem { .. } => event_kinds::MOVE_LIST_ITEM,
            UiEvent::TriggerAction { .. } => event_kinds::TRIGGER_ACTION,
            UiEvent::SelectOverlayItem { .. } => event_kinds::SELECT_OVERLAY_ITEM,
            UiEvent::TransformText { .. } => event_kinds::TRANSFORM_TEXT,
            UiEvent::MeterUpdate { .. } => event_kinds::METER_UPDATE,
            UiEvent::AgentSignal { .. } => event_kinds::AGENT_SIGNAL,
            UiEvent::SavePosition { .. } => event_kinds::SAVE_POSITION,
            UiEvent::ResetDefaults => event_kinds::RESET_DEFAULTS,
        }
    }

    pub fn to_envelope(&self) -> UiEventEnvelope {
        let kind = self.kind();
        let payload = split_tag_and_payload(serde_json::to_value(self).unwrap_or(Value::Null));
        UiEventEnvelope::custom(kind, payload)
    }

    pub fn from_envelope(env: &UiEventEnvelope) -> Option<Self> {
        let tag = match env.kind.as_str() {
            event_kinds::SET_ENABLED => "set_enabled",
            event_kinds::SET_BOOL => "set_bool",
            event_kinds::SET_STRING => "set_string",
            event_kinds::SET_INT => "set_int",
            event_kinds::SET_DOUBLE => "set_double",
            event_kinds::ADD_LIST_ITEM => "add_list_item",
            event_kinds::REMOVE_LIST_ITEM => "remove_list_item",
            event_kinds::EDIT_LIST_ITEM => "edit_list_item",
            event_kinds::MOVE_LIST_ITEM => "move_list_item",
            event_kinds::TRIGGER_ACTION => "trigger_action",
            event_kinds::SELECT_OVERLAY_ITEM => "select_overlay_item",
            event_kinds::TRANSFORM_TEXT => "transform_text",
            event_kinds::METER_UPDATE => "meter_update",
            event_kinds::AGENT_SIGNAL => "agent_signal",
            event_kinds::SAVE_POSITION => "save_position",
            event_kinds::RESET_DEFAULTS => "reset_defaults",
            _ => return None,
        };
        let mut obj = match &env.payload {
            Value::Object(map) => map.clone(),
            _ => serde_json::Map::new(),
        };
        obj.insert("type".to_string(), Value::String(tag.to_string()));
        serde_json::from_value(Value::Object(obj)).ok()
    }
}

/// Typed ergonomic builder converted into open [`HostEffectEnvelope`] via `From<HostEffect>`.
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

impl HostEffect {
    pub fn kind(&self) -> &'static str {
        match self {
            HostEffect::SetField { .. } => effect_kinds::SET_FIELD,
            HostEffect::ListAdd { .. } => effect_kinds::LIST_ADD,
            HostEffect::ListRemove { .. } => effect_kinds::LIST_REMOVE,
            HostEffect::ListReplace { .. } => effect_kinds::LIST_REPLACE,
            HostEffect::ListMove { .. } => effect_kinds::LIST_MOVE,
            HostEffect::CapabilityAction { .. } => effect_kinds::CAPABILITY_ACTION,
            HostEffect::ShowOverlayList { .. } => effect_kinds::SHOW_OVERLAY_LIST,
            HostEffect::OpenUrl { .. } => effect_kinds::OPEN_URL,
            HostEffect::OpenPath { .. } => effect_kinds::OPEN_PATH,
            HostEffect::RevealPath { .. } => effect_kinds::REVEAL_PATH,
            HostEffect::KeepAwake { .. } => effect_kinds::KEEP_AWAKE,
            HostEffect::ReplaceSelectedText { .. } => effect_kinds::REPLACE_SELECTED_TEXT,
            HostEffect::ShowFloatingRing { .. } => effect_kinds::SHOW_FLOATING_RING,
            HostEffect::HideFloatingRing => effect_kinds::HIDE_FLOATING_RING,
            HostEffect::ShowToast { .. } => effect_kinds::SHOW_TOAST,
            HostEffect::PlaySound { .. } => effect_kinds::PLAY_SOUND,
            HostEffect::CopyText { .. } => effect_kinds::COPY_TEXT,
            HostEffect::ResetDefaults => effect_kinds::RESET_DEFAULTS,
        }
    }

    pub fn to_envelope(self) -> HostEffectEnvelope {
        let kind = self.kind();
        let payload = split_tag_and_payload(serde_json::to_value(&self).unwrap_or(Value::Null));
        HostEffectEnvelope::custom(kind, payload)
    }

    /// Decodes a standard open [`HostEffectEnvelope`] back into a typed [`HostEffect`].
    pub fn from_envelope(env: &HostEffectEnvelope) -> Option<Self> {
        let tag = match env.kind.as_str() {
            effect_kinds::SET_FIELD => "set_field",
            effect_kinds::LIST_ADD => "list_add",
            effect_kinds::LIST_REMOVE => "list_remove",
            effect_kinds::LIST_REPLACE => "list_replace",
            effect_kinds::LIST_MOVE => "list_move",
            effect_kinds::CAPABILITY_ACTION => "capability_action",
            effect_kinds::SHOW_OVERLAY_LIST => "show_overlay_list",
            effect_kinds::OPEN_URL => "open_url",
            effect_kinds::OPEN_PATH => "open_path",
            effect_kinds::REVEAL_PATH => "reveal_path",
            effect_kinds::KEEP_AWAKE => "keep_awake",
            effect_kinds::REPLACE_SELECTED_TEXT => "replace_selected_text",
            effect_kinds::SHOW_FLOATING_RING => "show_floating_ring",
            effect_kinds::HIDE_FLOATING_RING => "hide_floating_ring",
            effect_kinds::SHOW_TOAST => "show_toast",
            effect_kinds::PLAY_SOUND => "play_sound",
            effect_kinds::COPY_TEXT => "copy_text",
            effect_kinds::RESET_DEFAULTS => "reset_defaults",
            _ => return None,
        };
        let mut obj = match &env.payload {
            Value::Object(map) => map.clone(),
            _ => serde_json::Map::new(),
        };
        obj.insert("type".to_string(), Value::String(tag.to_string()));
        serde_json::from_value(Value::Object(obj)).ok()
    }
}

impl HostEffectEnvelope {
    /// Decodes this envelope into a standard typed [`HostEffect`], returning `None` for custom/unknown kinds.
    pub fn as_standard_effect(&self) -> Option<HostEffect> {
        HostEffect::from_envelope(self)
    }
}

impl From<HostEffect> for HostEffectEnvelope {
    fn from(value: HostEffect) -> Self {
        value.to_envelope()
    }
}

/* -------------------------------------------------------------------------- */
/* Safe HostHandle & Stateful MaitilsPlugin Trait                             */
/* -------------------------------------------------------------------------- */

/// Safe ergonomic wrapper around the bound `MaitilsHost` pointer provided to each plugin instance.
#[derive(Clone, Copy)]
pub struct HostHandle {
    raw: *const MaitilsHost,
}

unsafe impl Send for HostHandle {}
unsafe impl Sync for HostHandle {}

impl HostHandle {
    /// Wraps a raw host pointer passed into `create_plugin`.
    ///
    /// # Safety
    /// The host must keep `raw` valid until `destroy` completes.
    pub const unsafe fn from_raw(raw: *const MaitilsHost) -> Self {
        Self { raw }
    }

    pub fn raw(&self) -> *const MaitilsHost {
        self.raw
    }

    unsafe fn query_extension<T>(&self, cap_id: &str) -> Option<&'static T> {
        if self.raw.is_null() {
            return None;
        }
        let get_ext = (*self.raw).get_extension?;
        let c_cap = CString::new(cap_id).ok()?;
        let ptr = get_ext(self.raw, c_cap.as_ptr());
        if ptr.is_null() {
            return None;
        }
        let struct_size = *(ptr as *const u32) as usize;
        if struct_size < ::std::mem::size_of::<T>() {
            return None;
        }
        Some(&*(ptr as *const T))
    }

    /// Publishes an event on the Neutral `PluginBus` under this plugin's scoped ownership.
    pub fn publish(&self, topic: &str, payload: &[u8], content_type: &str) -> bool {
        let Some(bus) = (unsafe { self.query_extension::<MaitilsHostBusV1>(CAP_HOST_BUS_V1) })
        else {
            return false;
        };
        let Some(publish_fn) = bus.publish else {
            return false;
        };
        let (Ok(c_topic), Ok(c_ct)) = (CString::new(topic), CString::new(content_type)) else {
            return false;
        };
        unsafe {
            publish_fn(
                self.raw,
                c_topic.as_ptr(),
                MaitilsByteSlice::from_bytes(payload),
                c_ct.as_ptr(),
                ptr::null(),
            )
        }
    }

    /// Returns the number of active subscribers matching `topic`.
    pub fn subscriber_count(&self, topic: &str) -> u32 {
        let Some(bus) = (unsafe { self.query_extension::<MaitilsHostBusV1>(CAP_HOST_BUS_V1) })
        else {
            return 0;
        };
        let Some(count_fn) = bus.subscriber_count else {
            return 0;
        };
        let Ok(c_topic) = CString::new(topic) else {
            return 0;
        };
        unsafe { count_fn(self.raw, c_topic.as_ptr()) }
    }

    /// Advertises a dynamic contract entry on the Neutral `PluginBus`.
    pub fn advertise_contract(
        &self,
        contract_type: &str,
        entry_id: &str,
        descriptor_json: &[u8],
    ) -> bool {
        let Some(bus) = (unsafe { self.query_extension::<MaitilsHostBusV1>(CAP_HOST_BUS_V1) })
        else {
            return false;
        };
        let Some(adv_fn) = bus.advertise_contract else {
            return false;
        };
        let (Ok(c_ct), Ok(c_id)) = (CString::new(contract_type), CString::new(entry_id)) else {
            return false;
        };
        unsafe {
            adv_fn(
                self.raw,
                c_ct.as_ptr(),
                c_id.as_ptr(),
                MaitilsByteSlice::from_bytes(descriptor_json),
            )
        }
    }

    /// Withdraws a previously advertised contract entry.
    pub fn withdraw_contract(&self, contract_type: &str, entry_id: &str) {
        let Some(bus) = (unsafe { self.query_extension::<MaitilsHostBusV1>(CAP_HOST_BUS_V1) })
        else {
            return;
        };
        let Some(wd_fn) = bus.withdraw_contract else {
            return;
        };
        let (Ok(c_ct), Ok(c_id)) = (CString::new(contract_type), CString::new(entry_id)) else {
            return;
        };
        unsafe { wd_fn(self.raw, c_ct.as_ptr(), c_id.as_ptr()) };
    }

    /// Performs a synchronous RPC call over the Neutral `PluginBus`.
    pub fn call_rpc(
        &self,
        endpoint: &str,
        req: &[u8],
        content_type: &str,
    ) -> Result<(Vec<u8>, String), String> {
        let Some(bus) = (unsafe { self.query_extension::<MaitilsHostBusV1>(CAP_HOST_BUS_V1) })
        else {
            return Err("Host bus extension unavailable".into());
        };
        let Some(call_fn) = bus.call_rpc else {
            return Err("Host bus call_rpc unavailable".into());
        };
        let (Ok(c_ep), Ok(c_ct)) = (CString::new(endpoint), CString::new(content_type)) else {
            return Err("Invalid RPC endpoint or content_type".into());
        };
        struct ReplyCapture {
            result: Option<Result<(Vec<u8>, String), String>>,
        }
        unsafe extern "C" fn capture(
            ok: bool,
            payload: MaitilsByteSlice,
            ct_ptr: *const c_char,
            err_ptr: *const c_char,
            ctx: *mut c_void,
        ) {
            if ctx.is_null() {
                return;
            }
            let cap = &mut *(ctx as *mut ReplyCapture);
            if ok {
                let ct = if ct_ptr.is_null() {
                    "application/json".to_string()
                } else {
                    CStr::from_ptr(ct_ptr).to_string_lossy().into_owned()
                };
                cap.result = Some(Ok((payload.as_bytes().to_vec(), ct)));
            } else {
                let err = if err_ptr.is_null() {
                    "RPC error".to_string()
                } else {
                    CStr::from_ptr(err_ptr).to_string_lossy().into_owned()
                };
                cap.result = Some(Err(err));
            }
        }
        let mut cap = ReplyCapture { result: None };
        unsafe {
            call_fn(
                self.raw,
                c_ep.as_ptr(),
                MaitilsByteSlice::from_bytes(req),
                c_ct.as_ptr(),
                Some(capture),
                &mut cap as *mut ReplyCapture as *mut c_void,
                ptr::null(),
            );
        }
        cap.result.unwrap_or_else(|| Err("No RPC reply received".into()))
    }

    /// Queries whether the host shell supports a given open UI/effect capability ID.
    pub fn supports_ui_kind(&self, kind_id: &str) -> bool {
        let Some(caps) =
            (unsafe { self.query_extension::<MaitilsHostUiCapsV1>(CAP_HOST_UI_CAPS_V1) })
        else {
            return true;
        };
        let Some(check) = caps.supports_kind else {
            return true;
        };
        let Ok(c_kind) = CString::new(kind_id) else {
            return false;
        };
        unsafe { check(self.raw, c_kind.as_ptr()) }
    }

    /// Reads this plugin's XDG TOML configuration as JSON via the host config extension.
    pub fn read_config_json(&self) -> Option<String> {
        let cfg =
            unsafe { self.query_extension::<MaitilsHostConfigV1>(CAP_HOST_CONFIG_V1)? };
        let read_fn = cfg.read_config_json?;
        let buf = unsafe { read_fn(self.raw) };
        if buf.ptr.is_null() || buf.len == 0 {
            return None;
        }
        Some(unsafe { buf.into_string_lossy() })
    }

    /// Writes this plugin's XDG TOML configuration as JSON via the host config extension.
    pub fn write_config_json(&self, json: &str) -> Option<String> {
        let cfg =
            unsafe { self.query_extension::<MaitilsHostConfigV1>(CAP_HOST_CONFIG_V1)? };
        let write_fn = cfg.write_config_json?;
        let buf = unsafe { write_fn(self.raw, MaitilsByteSlice::from_bytes(json.as_bytes())) };
        if buf.ptr.is_null() || buf.len == 0 {
            return None;
        }
        Some(unsafe { buf.into_string_lossy() })
    }
}

/// Thread-safe cell wrapping a [`MaitilsPlugin`] instance inside `export_maitils_plugin!`.
///
/// Guarantees exclusive mutable access across concurrent UI and bus-interest threads
/// (eliminating `&mut` aliasing UB on `!Sync` plugins). If `notify_interest` fires
/// re-entrantly on the same thread already holding the lock, the update is queued and
/// drained sequentially before the outer lock releases.
pub struct PluginCell<T: MaitilsPlugin> {
    inner: ::std::sync::Mutex<T>,
    owner_thread: ::std::sync::atomic::AtomicU64,
    pending_interests: ::std::sync::Mutex<Vec<(String, u32)>>,
}

fn current_sdk_thread_tag() -> u64 {
    static NEXT_THREAD_TAG: ::std::sync::atomic::AtomicU64 =
        ::std::sync::atomic::AtomicU64::new(1);
    thread_local! {
        static TAG: u64 = NEXT_THREAD_TAG.fetch_add(1, ::std::sync::atomic::Ordering::Relaxed);
    }
    TAG.with(|t| *t)
}

struct OwnerTagGuard<'a>(&'a ::std::sync::atomic::AtomicU64);

impl Drop for OwnerTagGuard<'_> {
    fn drop(&mut self) {
        self.0.store(0, ::std::sync::atomic::Ordering::Release);
    }
}

impl<T: MaitilsPlugin> PluginCell<T> {
    /// Creates a new synchronized plugin cell.
    pub fn new(value: T) -> Self {
        Self {
            inner: ::std::sync::Mutex::new(value),
            owner_thread: ::std::sync::atomic::AtomicU64::new(0),
            pending_interests: ::std::sync::Mutex::new(Vec::new()),
        }
    }

    fn drain_pending(&self, inst: &mut T) {
        loop {
            let batch = {
                let mut q = self
                    .pending_interests
                    .lock()
                    .unwrap_or_else(|e| e.into_inner());
                if q.is_empty() {
                    break;
                }
                ::std::mem::take(&mut *q)
            };
            for (topic, count) in batch {
                inst.on_topic_interest(&topic, count);
            }
        }
    }

    /// Acquires exclusive mutable access and drains any re-entrant interest notifications on exit.
    pub fn with_lock<R>(&self, f: impl FnOnce(&mut T) -> R) -> R {
        let mut guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        self.owner_thread
            .store(current_sdk_thread_tag(), ::std::sync::atomic::Ordering::Release);
        let _tag_guard = OwnerTagGuard(&self.owner_thread);
        let out = f(&mut guard);
        self.drain_pending(&mut guard);
        out
    }

    /// Acquires synchronized shared access (serialized against `&mut` calls) and drains pending interests.
    pub fn with_shared<R>(&self, f: impl FnOnce(&T) -> R) -> R {
        let mut guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        self.owner_thread
            .store(current_sdk_thread_tag(), ::std::sync::atomic::Ordering::Release);
        let _tag_guard = OwnerTagGuard(&self.owner_thread);
        let out = f(&*guard);
        self.drain_pending(&mut guard);
        out
    }

    /// Delivers `on_topic_interest`, queueing instead of deadlocking on same-thread re-entrancy.
    pub fn notify_interest(&self, topic: &str, count: u32) {
        let tag = current_sdk_thread_tag();
        if self.owner_thread.load(::std::sync::atomic::Ordering::Acquire) == tag {
            let mut q = self
                .pending_interests
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            q.push((topic.to_string(), count));
            return;
        }
        self.with_lock(|inst| inst.on_topic_interest(topic, count));
    }
}

/// Core stateful trait implemented by every pure-Rust Maitils ABI v5 plugin.
pub trait MaitilsPlugin: Sized + Send + 'static {
    /// Returns static manifest metadata describing this plugin and its initial contracts.
    fn manifest() -> PluginManifest;

    /// Instantiates a plugin instance bound to `host`.
    fn create(host: HostHandle) -> Self;

    /// Optional initialization hook called once after `create`.
    fn init(&mut self) -> bool {
        true
    }

    /// Optional activation hook called when the plugin starts running.
    fn start(&mut self) -> bool {
        true
    }

    /// Optional shutdown hook called before `bus.unregister_owner` and `destroy`.
    fn stop(&mut self) {}

    /// Computes the declarative settings page from the host's live context JSON.
    fn render_ui(&self, context: &Value) -> UiPage;

    /// Handles an open UI event envelope and returns open effect envelopes.
    fn handle_event(&mut self, context: &Value, event: UiEventEnvelope) -> PluginActionResponse;

    /// Optional lazy interest notification fired when subscriber count changes on a plugin topic.
    fn on_topic_interest(&mut self, _topic: &str, _subscriber_count: u32) {}
}

/* -------------------------------------------------------------------------- */
/* C-ABI Serialization Helpers for `export_maitils_plugin!`                   */
/* -------------------------------------------------------------------------- */

pub fn into_owned_json<T: Serialize>(value: &T) -> MaitilsOwnedBuffer {
    let raw = serde_json::to_string(value).unwrap_or_else(|_| "{}".to_string());
    MaitilsOwnedBuffer::from_string(raw)
}

/// # Safety
/// `slice` must point to valid readable bytes of length `slice.len`.
pub unsafe fn read_slice_json_value(slice: MaitilsByteSlice) -> Value {
    let bytes = slice.as_bytes();
    if bytes.is_empty() {
        return Value::Object(serde_json::Map::new());
    }
    serde_json::from_slice(bytes).unwrap_or_else(|_| Value::Object(serde_json::Map::new()))
}

/// # Safety
/// `slice` must point to valid readable bytes of length `slice.len`.
pub unsafe fn read_slice_event(slice: MaitilsByteSlice) -> Option<UiEventEnvelope> {
    let bytes = slice.as_bytes();
    if bytes.is_empty() {
        return None;
    }
    serde_json::from_slice(bytes).ok()
}

/// Exports the single ABI v5 C entry point `maitils_plugin_entry()`.
#[macro_export]
macro_rules! export_maitils_plugin {
    ($ty:ty) => {
        const _: () = {
            use ::std::ffi::{c_char, c_void, CStr};
            use ::std::mem::size_of;
            use ::std::panic::{catch_unwind, AssertUnwindSafe};
            use ::std::ptr;

            unsafe extern "C" fn plugin_init(self_: *mut $crate::RawMaitilsPlugin) -> bool {
                catch_unwind(AssertUnwindSafe(|| {
                    if self_.is_null() || (*self_).plugin_data.is_null() {
                        return false;
                    }
                    let cell = &*((*self_).plugin_data as *const $crate::PluginCell<$ty>);
                    cell.with_lock(|inst| <$ty as $crate::MaitilsPlugin>::init(inst))
                }))
                .unwrap_or(false)
            }

            unsafe extern "C" fn plugin_start(self_: *mut $crate::RawMaitilsPlugin) -> bool {
                catch_unwind(AssertUnwindSafe(|| {
                    if self_.is_null() || (*self_).plugin_data.is_null() {
                        return false;
                    }
                    let cell = &*((*self_).plugin_data as *const $crate::PluginCell<$ty>);
                    cell.with_lock(|inst| <$ty as $crate::MaitilsPlugin>::start(inst))
                }))
                .unwrap_or(false)
            }

            unsafe extern "C" fn plugin_stop(self_: *mut $crate::RawMaitilsPlugin) {
                let _ = catch_unwind(AssertUnwindSafe(|| {
                    if self_.is_null() || (*self_).plugin_data.is_null() {
                        return;
                    }
                    let cell = &*((*self_).plugin_data as *const $crate::PluginCell<$ty>);
                    cell.with_lock(|inst| <$ty as $crate::MaitilsPlugin>::stop(inst));
                }));
            }

            unsafe extern "C" fn plugin_destroy(self_: *mut $crate::RawMaitilsPlugin) {
                let _ = catch_unwind(AssertUnwindSafe(|| {
                    if self_.is_null() {
                        return;
                    }
                    let raw = Box::from_raw(self_);
                    if !raw.plugin_data.is_null() {
                        drop(Box::from_raw(raw.plugin_data as *mut $crate::PluginCell<$ty>));
                    }
                }));
            }

            unsafe extern "C" fn ui_render(
                self_: *mut $crate::RawMaitilsPlugin,
                context_json: $crate::MaitilsByteSlice,
                _ext: *const $crate::MaitilsExtHeader,
            ) -> $crate::MaitilsOwnedBuffer {
                catch_unwind(AssertUnwindSafe(|| {
                    if self_.is_null() || (*self_).plugin_data.is_null() {
                        return $crate::MaitilsOwnedBuffer::empty();
                    }
                    let cell = &*((*self_).plugin_data as *const $crate::PluginCell<$ty>);
                    let context = $crate::read_slice_json_value(context_json);
                    let page = cell.with_shared(|inst| {
                        <$ty as $crate::MaitilsPlugin>::render_ui(inst, &context)
                    });
                    $crate::into_owned_json(&page)
                }))
                .unwrap_or_else(|_| $crate::MaitilsOwnedBuffer::empty())
            }

            unsafe extern "C" fn ui_handle_event(
                self_: *mut $crate::RawMaitilsPlugin,
                context_json: $crate::MaitilsByteSlice,
                event_json: $crate::MaitilsByteSlice,
                _ext: *const $crate::MaitilsExtHeader,
            ) -> $crate::MaitilsOwnedBuffer {
                catch_unwind(AssertUnwindSafe(|| {
                    if self_.is_null() || (*self_).plugin_data.is_null() {
                        return $crate::into_owned_json(&$crate::PluginActionResponse::none());
                    }
                    let cell = &*((*self_).plugin_data as *const $crate::PluginCell<$ty>);
                    let context = $crate::read_slice_json_value(context_json);
                    let Some(event) = $crate::read_slice_event(event_json) else {
                        return $crate::into_owned_json(&$crate::PluginActionResponse::none());
                    };
                    let resp = cell.with_lock(|inst| {
                        <$ty as $crate::MaitilsPlugin>::handle_event(inst, &context, event)
                    });
                    $crate::into_owned_json(&resp)
                }))
                .unwrap_or_else(|_| $crate::into_owned_json(&$crate::PluginActionResponse::none()))
            }

            unsafe extern "C" fn interest_notify(
                self_: *mut $crate::RawMaitilsPlugin,
                topic: *const c_char,
                subscriber_count: u32,
            ) {
                let _ = catch_unwind(AssertUnwindSafe(|| {
                    if self_.is_null() || (*self_).plugin_data.is_null() || topic.is_null() {
                        return;
                    }
                    let cell = &*((*self_).plugin_data as *const $crate::PluginCell<$ty>);
                    if let Ok(topic_str) = CStr::from_ptr(topic).to_str() {
                        cell.notify_interest(topic_str, subscriber_count);
                    }
                }));
            }

            static UI_VTABLE: $crate::MaitilsPluginDeclarativeUiV1 =
                $crate::MaitilsPluginDeclarativeUiV1 {
                    struct_size: size_of::<$crate::MaitilsPluginDeclarativeUiV1>() as u32,
                    render_ui: Some(ui_render),
                    handle_event: Some(ui_handle_event),
                };

            static INTEREST_VTABLE: $crate::MaitilsPluginBusInterestV1 =
                $crate::MaitilsPluginBusInterestV1 {
                    struct_size: size_of::<$crate::MaitilsPluginBusInterestV1>() as u32,
                    on_topic_interest: Some(interest_notify),
                };

            unsafe extern "C" fn plugin_get_extension(
                _self: *const $crate::RawMaitilsPlugin,
                cap_id: *const c_char,
            ) -> *const c_void {
                if cap_id.is_null() {
                    return ptr::null();
                }
                let Ok(cap) = CStr::from_ptr(cap_id).to_str() else {
                    return ptr::null();
                };
                match cap {
                    $crate::CAP_PLUGIN_UI_DECLARATIVE_V1 => {
                        &UI_VTABLE as *const $crate::MaitilsPluginDeclarativeUiV1 as *const c_void
                    }
                    $crate::CAP_PLUGIN_BUS_INTEREST_V1 => {
                        &INTEREST_VTABLE as *const $crate::MaitilsPluginBusInterestV1
                            as *const c_void
                    }
                    _ => ptr::null(),
                }
            }

            unsafe extern "C" fn factory_get_manifest() -> $crate::MaitilsOwnedBuffer {
                catch_unwind(|| {
                    let manifest = <$ty as $crate::MaitilsPlugin>::manifest();
                    $crate::into_owned_json(&manifest)
                })
                .unwrap_or_else(|_| $crate::MaitilsOwnedBuffer::empty())
            }

            unsafe extern "C" fn factory_create_plugin(
                host: *const $crate::MaitilsHost,
                _ext: *const $crate::MaitilsExtHeader,
            ) -> *mut $crate::RawMaitilsPlugin {
                catch_unwind(AssertUnwindSafe(|| {
                    let handle = $crate::HostHandle::from_raw(host);
                    let instance = Box::new($crate::PluginCell::new(
                        <$ty as $crate::MaitilsPlugin>::create(handle),
                    ));
                    let raw = Box::new($crate::RawMaitilsPlugin {
                        struct_size: size_of::<$crate::RawMaitilsPlugin>() as u32,
                        plugin_data: Box::into_raw(instance) as *mut c_void,
                        init: Some(plugin_init),
                        start: Some(plugin_start),
                        stop: Some(plugin_stop),
                        destroy: Some(plugin_destroy),
                        get_extension: Some(plugin_get_extension),
                    });
                    Box::into_raw(raw)
                }))
                .unwrap_or(ptr::null_mut())
            }

            static FACTORY_VTABLE: $crate::MaitilsPluginFactoryV1 =
                $crate::MaitilsPluginFactoryV1 {
                    struct_size: size_of::<$crate::MaitilsPluginFactoryV1>() as u32,
                    get_manifest_json: Some(factory_get_manifest),
                    create_plugin: Some(factory_create_plugin),
                };

            unsafe extern "C" fn entry_get_factory(factory_id: *const c_char) -> *const c_void {
                if factory_id.is_null() {
                    return ptr::null();
                }
                let Ok(fid) = CStr::from_ptr(factory_id).to_str() else {
                    return ptr::null();
                };
                if fid == $crate::CAP_PLUGIN_FACTORY_V1 {
                    &FACTORY_VTABLE as *const $crate::MaitilsPluginFactoryV1 as *const c_void
                } else {
                    ptr::null()
                }
            }

            static ENTRY: $crate::MaitilsPluginEntry = $crate::MaitilsPluginEntry {
                struct_size: size_of::<$crate::MaitilsPluginEntry>() as u32,
                abi_major: $crate::MAITILS_ABI_MAJOR,
                abi_minor: $crate::MAITILS_ABI_MINOR,
                get_factory: Some(entry_get_factory),
            };

            #[no_mangle]
            pub extern "C" fn maitils_plugin_entry() -> *const $crate::MaitilsPluginEntry {
                &ENTRY
            }
        };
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
    fn open_ui_event_and_effect_envelopes_round_trip() {
        let node: UiNode = UiRow::IntField {
            id: "tap_timeout_ms".into(),
            label: "Tap Threshold (ms)".into(),
            value: 250,
            default_value: 250,
            min: 50,
            max: 1000,
        }
        .into();
        assert_eq!(node.kind, ui_kinds::INT_FIELD);
        assert_eq!(node.payload["value"], 250);
        assert!(node.payload.get("type").is_none());

        let custom_node = UiNode::custom("vendor/plugin.sparkline/1", serde_json::json!({ "values": [1, 2, 3] }));
        let decoded: UiNode = serde_json::from_str(&serde_json::to_string(&custom_node).unwrap()).unwrap();
        assert_eq!(decoded.kind, "vendor/plugin.sparkline/1");

        let ev = UiEvent::EditListItem {
            id: "ignored_apps".into(),
            old_value: "a".into(),
            new_value: "b".into(),
        };
        let env = ev.to_envelope();
        assert_eq!(env.kind, event_kinds::EDIT_LIST_ITEM);
        assert_eq!(env.as_standard_event(), Some(ev));

        let custom_ev = UiEventEnvelope::custom("vendor/plugin.custom/1", serde_json::json!({}));
        assert!(custom_ev.as_standard_event().is_none());

        let fx: HostEffectEnvelope = HostEffect::ShowToast {
            toast: UiToast {
                title: "Done".into(),
                subtitle: None,
                system_image: "checkmark".into(),
                tint: "green".into(),
                position: "notch".into(),
                duration_secs: 3.0,
                sound: None,
                focus_app: None,
            },
        }
        .into();
        assert_eq!(fx.kind, effect_kinds::SHOW_TOAST);
        assert_eq!(fx.payload["toast"]["title"], "Done");
    }

    #[test]
    fn manifest_contracts_and_permissions_work() {
        let manifest = PluginManifest {
            id: "demo/plugin".into(),
            name: "Demo".into(),
            category: "Utilities".into(),
            categories: Vec::new(),
            version: "0.5.0".into(),
            plugin_api_version: PLUGIN_API_VERSION,
            summary: "Demo".into(),
            system_image: "star".into(),
            tint: "blue".into(),
            library: "libdemo.dylib".into(),
            platforms: vec!["macos".into()],
            native_ui: BTreeMap::new(),
            permissions: vec![PluginPermission {
                id: "bus.publish_any".into(),
                title: "Cross-Plugin Publish".into(),
                reason: "Allows publishing events to other plugin namespaces.".into(),
            }],
            app_extension: None,
            contracts: vec![
                ContractEntry::url_action(
                    "demo/plugin",
                    UrlActionContribution {
                        action: "run".into(),
                        label: "Run".into(),
                        labels: BTreeMap::new(),
                        arg_placeholder: None,
                        example: "maitils://demo/plugin/run".into(),
                    },
                ),
                ContractEntry::service(
                    "demo/plugin",
                    ServiceContribution {
                        capability: "demo.service".into(),
                        role: ServiceRole::Provider,
                        actions: vec!["ping".into()],
                    },
                ),
            ],
        };
        assert!(manifest.has_permission("bus.publish_any"));
        assert_eq!(manifest.contracts.len(), 2);
        assert_eq!(manifest.contracts[0].id, "demo/plugin.url.run");
        assert_eq!(manifest.contracts[1].id, "demo/plugin.service.provider.demo.service");
    }

    #[test]
    fn workspace_override_dynamic_source_round_trip() {
        let static_only = WorkspaceOverrideContribution {
            id: "demo/plugin.mode".into(),
            label: "Mode".into(),
            labels: BTreeMap::new(),
            group: "Audio".into(),
            group_labels: BTreeMap::new(),
            restore_mode: OverrideRestoreMode::Temporary,
            default_value: "keep".into(),
            options: vec![LocalizedOption::with_th("keep", "Keep", "คงเดิม")],
            dynamic_source: None,
        };
        let static_json = serde_json::to_value(&static_only).unwrap();
        assert!(static_json.get("dynamic_source").is_none());
        let decoded_static: WorkspaceOverrideContribution =
            serde_json::from_value(static_json).unwrap();
        assert_eq!(decoded_static.dynamic_source, None);

        let dynamic = WorkspaceOverrideContribution {
            dynamic_source: Some("demo/plugin.outputs".into()),
            ..static_only
        };
        let dynamic_json = serde_json::to_value(&dynamic).unwrap();
        assert_eq!(dynamic_json["dynamic_source"], "demo/plugin.outputs");
        let decoded_dynamic: WorkspaceOverrideContribution =
            serde_json::from_value(dynamic_json).unwrap();
        assert_eq!(
            decoded_dynamic.dynamic_source.as_deref(),
            Some("demo/plugin.outputs")
        );
    }

    #[test]
    fn locale_helpers_resolve_and_fallback() {
        assert_eq!(normalize_locale(""), "en");
        assert_eq!(normalize_locale("th-TH"), "th");
        let ctx = serde_json::json!({ "locale": "th-TH" });
        assert_eq!(
            t(resolve_locale(&ctx), "Settings", &[("th", "การตั้งค่า")]),
            "การตั้งค่า"
        );
    }

    #[test]
    fn palette_widget_builders_serialize_expected_kinds() {
        let btn = PaletteWidgetButton {
            id: "toggle".into(),
            label: "Toggle".into(),
            system_image: Some("power".into()),
            style: None,
        };
        let tile = PaletteWidgetNode::tile(
            "demo/plugin.tile",
            "demo/plugin",
            "Audio",
            Some("Built-in".into()),
            Some("speaker.wave.2.fill".into()),
            Some("blue".into()),
            vec![btn.clone()],
        );
        let tile_json = serde_json::to_value(&tile).unwrap();
        assert_eq!(tile_json["kind"], widget_kinds::TILE);
        assert_eq!(tile_json["payload"]["buttons"][0]["id"], "toggle");

        let meter = PaletteWidgetNode::meter(
            "demo/plugin.meter",
            "demo/plugin",
            "Battery",
            None,
            None,
            None,
            1.5,
            "100%",
        );
        let meter_json = serde_json::to_value(&meter).unwrap();
        assert_eq!(meter_json["kind"], widget_kinds::METER);
        assert_eq!(meter_json["payload"]["value"], 1.0);
        assert_eq!(meter_json["payload"]["label"], "100%");

        let strip = PaletteWidgetNode::action_strip(
            "demo/plugin.strip",
            "demo/plugin",
            "Actions",
            None,
            None,
            Some("orange".into()),
            vec![btn],
        );
        assert_eq!(
            serde_json::to_value(&strip).unwrap()["kind"],
            widget_kinds::ACTION_STRIP
        );

        let kv = PaletteWidgetNode::key_value(
            "demo/plugin.kv",
            "demo/plugin",
            "Stats",
            None,
            None,
            None,
            vec![("CPU".into(), "12%".into())],
        );
        let kv_json = serde_json::to_value(&kv).unwrap();
        assert_eq!(kv_json["kind"], widget_kinds::KEY_VALUE);
        assert_eq!(kv_json["payload"]["rows"][0]["key"], "CPU");
        assert_eq!(kv_json["payload"]["rows"][0]["value"], "12%");

        let card = PaletteWidgetNode::result_card(
            "demo/plugin.live",
            "demo/plugin",
            "Layout Typo Fixer",
            None,
            Some("character.cursor.ibeam".into()),
            Some("teal".into()),
            "l;ylfu",
            "สวัสดี",
            Some("สวัสดี".into()),
            150,
            vec![PaletteWidgetButton {
                id: "copy".into(),
                label: "Copy".into(),
                system_image: Some("doc.on.doc".into()),
                style: None,
            }],
        );
        let card_json = serde_json::to_value(&card).unwrap();
        assert_eq!(card_json["kind"], widget_kinds::RESULT_CARD);
        assert_eq!(card_json["payload"]["default_span"], 8);
        assert_eq!(card_json["payload"]["priority"], 100);
        assert_eq!(card_json["payload"]["output_text"], "สวัสดี");
    }

    #[test]
    fn plugin_cell_serializes_concurrent_access_and_queues_reentrant_interest() {
        use std::sync::Arc;
        use std::thread;

        struct DummyPlugin {
            counter: u64,
            interests: Vec<(String, u32)>,
        }

        impl MaitilsPlugin for DummyPlugin {
            fn manifest() -> PluginManifest {
                PluginManifest {
                    id: "demo/cell".into(),
                    name: "Cell".into(),
                    category: "Utility".into(),
                    categories: vec![],
                    version: "0.1.0".into(),
                    plugin_api_version: PLUGIN_API_VERSION,
                    summary: "test".into(),
                    system_image: "gear".into(),
                    tint: "blue".into(),
                    library: String::new(),
                    platforms: vec![],
                    native_ui: BTreeMap::new(),
                    permissions: vec![],
                    app_extension: None,
                    contracts: vec![],
                }
            }
            fn create(_host: HostHandle) -> Self {
                Self {
                    counter: 0,
                    interests: Vec::new(),
                }
            }
            fn render_ui(&self, _context: &Value) -> UiPage {
                UiPage {
                    title: "Cell".into(),
                    subtitle: String::new(),
                    system_image: "gear".into(),
                    tint: "blue".into(),
                    help_text: String::new(),
                    enabled: true,
                    sections: vec![],
                }
            }
            fn handle_event(
                &mut self,
                _context: &Value,
                _event: UiEventEnvelope,
            ) -> PluginActionResponse {
                self.counter += 1;
                PluginActionResponse::none()
            }
            fn on_topic_interest(&mut self, topic: &str, subscriber_count: u32) {
                self.interests.push((topic.to_string(), subscriber_count));
            }
        }

        let cell = Arc::new(PluginCell::new(DummyPlugin {
            counter: 0,
            interests: Vec::new(),
        }));

        // Same-thread re-entrant notify_interest must queue instead of deadlocking.
        cell.with_lock(|inst| {
            inst.counter += 1;
            cell.notify_interest("demo/cell.a", 1);
            cell.notify_interest("demo/cell.b", 0);
            // Queued until outer lock finishes.
            assert!(inst.interests.is_empty());
        });
        cell.with_shared(|inst| {
            assert_eq!(inst.counter, 1);
            assert_eq!(
                inst.interests,
                vec![("demo/cell.a".into(), 1), ("demo/cell.b".into(), 0)]
            );
        });

        // Concurrent threads hammering with_lock, with_shared, and notify_interest.
        let mut handles = Vec::new();
        for i in 0..8u32 {
            let c = Arc::clone(&cell);
            handles.push(thread::spawn(move || {
                for j in 0..50u32 {
                    if (i + j) % 3 == 0 {
                        c.with_lock(|inst| inst.counter += 1);
                    } else if (i + j) % 3 == 1 {
                        let _ = c.with_shared(|inst| inst.counter);
                    } else {
                        c.notify_interest("demo/cell.tick", j);
                    }
                }
            }));
        }
        for h in handles {
            h.join().unwrap();
        }
        cell.with_shared(|inst| {
            assert!(inst.counter > 1);
            assert!(!inst.interests.is_empty());
        });
    }
}
