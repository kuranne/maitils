//! Pure-Rust `Audio Router` plugin (`kuranne/audio-router`, `v0.1.0`, ABI v5).
//!
//! Provides:
//! - Quick audio output/input switching via the host's non-activating `OverlayListController`.
//! - Priority-based Mic Guard that prevents Bluetooth/AirPods HFP hijacking while respecting
//!   explicit Bluetooth entries and temporary manual switches.
//! - Global microphone mute coordination (hardware mute with gain-zero fallback in the host).
//! - Dynamic Neutral `PluginBus` contracts for `Automation`, `Workspace Flow`, and URL actions.

use std::collections::BTreeMap;

use maitils_plugin_sdk::{
    export_maitils_plugin, platform_library_filename, resolve_locale, t,
    AutomationActionContribution, AutomationParamKind, AutomationParamSpec, ConditionContribution,
    ConditionValueKind, ContractEntry, HostEffect, LocalizedOption, MaitilsPlugin,
    OverrideRestoreMode, PluginActionResponse, PluginManifest, ServiceContribution, ServiceRole,
    TriggerContribution, UiActionButton, UiEvent, UiOverlayItem, UiOverlayList, UiPage,
    UiPickerOption, UiRow, UiSection, UrlActionContribution, WorkspaceOverrideContribution,
    PLUGIN_API_VERSION,
};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

/// Pure-Rust implementation of the `Audio Router` Maitils plugin.
pub struct AudioRouterPlugin;

/// Snapshot of a CoreAudio input or output device passed inside `ctx`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AudioDeviceInfo {
    pub uid: String,
    pub name: String,
    #[serde(default)]
    pub transport: String,
    #[serde(default)]
    pub is_bluetooth: bool,
    #[serde(default)]
    pub is_default: bool,
}

fn ctx_bool(ctx: &Value, key: &str, default: bool) -> bool {
    ctx.get(key).and_then(Value::as_bool).unwrap_or(default)
}

fn ctx_str<'a>(ctx: &'a Value, key: &str, default: &'a str) -> &'a str {
    ctx.get(key).and_then(Value::as_str).unwrap_or(default)
}

fn ctx_string_list(ctx: &Value, key: &str) -> Vec<String> {
    ctx.get(key)
        .and_then(Value::as_array)
        .map(|arr| {
            arr.iter()
                .filter_map(Value::as_str)
                .map(|s| s.to_string())
                .collect()
        })
        .unwrap_or_default()
}

fn ctx_devices(ctx: &Value, key: &str) -> Vec<AudioDeviceInfo> {
    ctx.get(key)
        .cloned()
        .and_then(|v| serde_json::from_value(v).ok())
        .unwrap_or_default()
}

/// Matches a user priority entry against a connected device by UID (exact),
/// name (case-insensitive exact), or name (case-insensitive substring).
pub fn device_matches_entry(device: &AudioDeviceInfo, entry: &str) -> bool {
    let trimmed = entry.trim();
    if trimmed.is_empty() {
        return false;
    }
    if device.uid == trimmed {
        return true;
    }
    let lower_entry = trimmed.to_lowercase();
    let lower_name = device.name.to_lowercase();
    lower_name == lower_entry || lower_name.contains(&lower_entry)
}

/// Resolves the target input device UID according to Mic Guard rules.
///
/// Returns `Some(uid)` when the default input should switch, or `None` when no switch is needed:
/// 1. If `manual_override_uid` is still connected, keep it until the user reapplies or it disconnects.
/// 2. Walk `priority` in order and return the first connected matching device (explicit Bluetooth
///    entries in `priority` are honored).
/// 3. If no priority device is connected, `skip_bluetooth` is enabled, and the current input is
///    Bluetooth, prefer the first connected non-Bluetooth device (`USB` -> `Built-in` -> other).
///    If only Bluetooth mics exist, return `None` so the user still has a working microphone.
/// 4. Return `None` if the resolved UID already matches `current_uid`.
pub fn resolve_preferred_mic(
    inputs: &[AudioDeviceInfo],
    current_uid: Option<&str>,
    priority: &[String],
    skip_bluetooth: bool,
    manual_override_uid: Option<&str>,
) -> Option<String> {
    if inputs.is_empty() {
        return None;
    }

    if let Some(override_uid) = manual_override_uid {
        if inputs.iter().any(|d| d.uid == override_uid) {
            return None;
        }
    }

    for entry in priority {
        let trimmed = entry.trim();
        if trimmed.is_empty() {
            continue;
        }
        // Prefer exact UID / exact case-insensitive name match before substring fallback.
        if let Some(exact) = inputs.iter().find(|d| {
            d.uid == trimmed || d.name.eq_ignore_ascii_case(trimmed)
        }) {
            return if Some(exact.uid.as_str()) == current_uid {
                None
            } else {
                Some(exact.uid.clone())
            };
        }
        let lower = trimmed.to_lowercase();
        if let Some(partial) = inputs
            .iter()
            .find(|d| d.name.to_lowercase().contains(&lower))
        {
            return if Some(partial.uid.as_str()) == current_uid {
                None
            } else {
                Some(partial.uid.clone())
            };
        }
    }

    if skip_bluetooth {
        let current_is_bt = current_uid
            .and_then(|uid| inputs.iter().find(|d| d.uid == uid))
            .map(|d| d.is_bluetooth)
            .unwrap_or(false);

        if current_is_bt {
            let best_non_bt = inputs
                .iter()
                .filter(|d| !d.is_bluetooth)
                .min_by_key(|d| match d.transport.as_str() {
                    "USB" => 0,
                    "Built-in" => 1,
                    _ => 2,
                });

            if let Some(fallback) = best_non_bt {
                return if Some(fallback.uid.as_str()) == current_uid {
                    None
                } else {
                    Some(fallback.uid.clone())
                };
            }
        }
    }

    None
}

fn device_icon(is_output: bool, transport: &str, is_bluetooth: bool) -> &'static str {
    if is_bluetooth {
        return if is_output { "airpodspro" } else { "mic.fill" };
    }
    match (is_output, transport) {
        (true, "Built-in") => "speaker.wave.2.fill",
        (true, "USB") => "headphones",
        (true, "HDMI") | (true, "DisplayPort") => "display",
        (true, "AirPlay") => "airplayaudio",
        (true, _) => "speaker.wave.2",
        (false, "Built-in") => "laptopcomputer",
        (false, "USB") => "mic.fill",
        (false, _) => "mic",
    }
}

fn build_switcher_overlay(ctx: &Value) -> UiOverlayList {
    let loc = resolve_locale(ctx);
    let mic_muted = ctx_bool(ctx, "mic_muted", false);
    let mic_guard_enabled = ctx_bool(ctx, "mic_guard_enabled", true);
    let outputs = ctx_devices(ctx, "outputs");
    let inputs = ctx_devices(ctx, "inputs");

    let mut items = Vec::with_capacity(2 + outputs.len() + inputs.len());

    items.push(UiOverlayItem {
        id: "action:toggle_mic_mute".into(),
        title: if mic_muted {
            t(loc, "Unmute Microphone", &[("th", "เปิดเสียงไมโครโฟน")]).into()
        } else {
            t(loc, "Mute Microphone", &[("th", "ปิดเสียงไมโครโฟน")]).into()
        },
        subtitle: Some(t(loc, "Quick Action", &[("th", "คำสั่งด่วน")]).into()),
        badge: Some(if mic_muted {
            t(loc, "Muted", &[("th", "ปิดเสียงอยู่")]).into()
        } else {
            t(loc, "Live", &[("th", "เปิดอยู่")]).into()
        }),
        system_image: Some(if mic_muted {
            "mic.fill".into()
        } else {
            "mic.slash.fill".into()
        }),
    });

    if mic_guard_enabled {
        items.push(UiOverlayItem {
            id: "action:reapply_mic_guard".into(),
            title: t(loc, "Reapply Mic Priority", &[("th", "ใช้ลำดับไมค์อีกครั้ง")]).into(),
            subtitle: Some(t(loc, "Mic Guard", &[("th", "Mic Guard")]).into()),
            badge: None,
            system_image: Some("shield.lefthalf.filled".into()),
        });
    }

    for dev in &outputs {
        let transport = if dev.transport.is_empty() {
            "Audio"
        } else {
            dev.transport.as_str()
        };
        items.push(UiOverlayItem {
            id: format!("output:{}", dev.uid),
            title: dev.name.clone(),
            subtitle: Some(format!(
                "{} · {}",
                t(loc, "Output", &[("th", "เสียงออก")]),
                transport
            )),
            badge: if dev.is_default {
                Some(t(loc, "Active", &[("th", "ใช้อยู่")]).into())
            } else {
                None
            },
            system_image: Some(device_icon(true, transport, dev.is_bluetooth).into()),
        });
    }

    for dev in &inputs {
        let transport = if dev.transport.is_empty() {
            "Audio"
        } else {
            dev.transport.as_str()
        };
        let badge = if dev.is_default && mic_muted {
            Some(t(loc, "Active · Muted", &[("th", "ใช้อยู่ · ปิดเสียง")]).into())
        } else if dev.is_default {
            Some(t(loc, "Active", &[("th", "ใช้อยู่")]).into())
        } else {
            None
        };
        items.push(UiOverlayItem {
            id: format!("input:{}", dev.uid),
            title: dev.name.clone(),
            subtitle: Some(format!(
                "{} · {}",
                t(loc, "Input", &[("th", "ไมค์")]),
                transport
            )),
            badge,
            system_image: Some(device_icon(false, transport, dev.is_bluetooth).into()),
        });
    }

    UiOverlayList {
        title: t(loc, "Audio Router", &[("th", "Audio Router")]).into(),
        placeholder: t(
            loc,
            "Search speakers, microphones, or actions…",
            &[("th", "ค้นหาลำโพง ไมโครโฟน หรือคำสั่ง…")],
        )
        .into(),
        items,
    }
}

fn build_add_mic_overlay(ctx: &Value) -> UiOverlayList {
    let loc = resolve_locale(ctx);
    let inputs = ctx_devices(ctx, "inputs");
    let existing = ctx_string_list(ctx, "mic_priority");

    let items: Vec<UiOverlayItem> = inputs
        .into_iter()
        .filter(|d| !existing.iter().any(|entry| device_matches_entry(d, entry)))
        .map(|d| {
            let transport = if d.transport.is_empty() {
                "Audio"
            } else {
                d.transport.as_str()
            };
            UiOverlayItem {
                id: format!("add_mic:{}", d.name),
                title: d.name,
                subtitle: Some(if d.is_bluetooth {
                    format!("{transport} · Bluetooth")
                } else {
                    transport.to_string()
                }),
                badge: if d.is_default {
                    Some(t(loc, "Active", &[("th", "ใช้อยู่")]).into())
                } else {
                    None
                },
                system_image: Some(device_icon(false, transport, d.is_bluetooth).into()),
            }
        })
        .collect();

    UiOverlayList {
        title: t(
            loc,
            "Add Connected Microphone",
            &[("th", "เพิ่มไมโครโฟนที่เชื่อมต่ออยู่")],
        )
        .into(),
        placeholder: t(
            loc,
            "Select a microphone to add to Mic Priority…",
            &[("th", "เลือกไมค์เพื่อเพิ่มในลำดับ Mic Guard…")],
        )
        .into(),
        items,
    }
}

fn default_toast_position_opt() -> &'static str {
    "notch"
}

impl MaitilsPlugin for AudioRouterPlugin {
    fn create(_host: maitils_plugin_sdk::HostHandle) -> Self {
        Self
    }

    fn manifest() -> PluginManifest {
        PluginManifest {
            id: "kuranne/audio-router".into(),
            name: "Audio Router".into(),
            category: "Audio".into(),
            categories: vec![
                "Audio".into(),
                "Productivity".into(),
                "Automation".into(),
            ],
            version: env!("CARGO_PKG_VERSION").into(),
            plugin_api_version: PLUGIN_API_VERSION,
            summary: "Switch audio output/input devices via a floating popup, guard your preferred microphone against Bluetooth HFP hijacking, and toggle global mic mute.".into(),
            system_image: "speaker.wave.2.fill".into(),
            tint: "teal".into(),
            library: platform_library_filename("maitils_plugin_audio_router"),
            platforms: vec!["macos".into()],
            native_ui: Default::default(),
            permissions: vec![],
            app_extension: None,
            contracts: vec![
                // Triggers
                ContractEntry::automation_trigger(TriggerContribution {
                    id: "kuranne/audio-router.output.changed".into(),
                    label: "Audio Output Changed".into(),
                    labels: BTreeMap::from([("th".into(), "อุปกรณ์เสียงออกเปลี่ยน".into())]),
                    group: "Audio".into(),
                    group_labels: BTreeMap::from([("th".into(), "เสียง".into())]),
                    system_image: "speaker.wave.2.fill".into(),
                    supports_target: true,
                    target_placeholder: Some("Device name or UID (blank = any)".into()),
                    target_placeholders: BTreeMap::from([(
                        "th".into(),
                        "ชื่ออุปกรณ์หรือ UID (เว้นว่าง = ทั้งหมด)".into(),
                    )]),
                }),
                ContractEntry::automation_trigger(TriggerContribution {
                    id: "kuranne/audio-router.input.changed".into(),
                    label: "Audio Input Changed".into(),
                    labels: BTreeMap::from([("th".into(), "ไมโครโฟนเปลี่ยน".into())]),
                    group: "Audio".into(),
                    group_labels: BTreeMap::from([("th".into(), "เสียง".into())]),
                    system_image: "mic.fill".into(),
                    supports_target: true,
                    target_placeholder: Some("Device name or UID (blank = any)".into()),
                    target_placeholders: BTreeMap::from([(
                        "th".into(),
                        "ชื่ออุปกรณ์หรือ UID (เว้นว่าง = ทั้งหมด)".into(),
                    )]),
                }),
                ContractEntry::automation_trigger(TriggerContribution {
                    id: "kuranne/audio-router.device.connected".into(),
                    label: "Audio Device Connected".into(),
                    labels: BTreeMap::from([("th".into(), "เชื่อมต่ออุปกรณ์เสียง".into())]),
                    group: "Audio".into(),
                    group_labels: BTreeMap::from([("th".into(), "เสียง".into())]),
                    system_image: "cable.connector".into(),
                    supports_target: true,
                    target_placeholder: Some("Device name or UID (blank = any)".into()),
                    target_placeholders: BTreeMap::from([(
                        "th".into(),
                        "ชื่ออุปกรณ์หรือ UID (เว้นว่าง = ทั้งหมด)".into(),
                    )]),
                }),
                ContractEntry::automation_trigger(TriggerContribution {
                    id: "kuranne/audio-router.mic.muted".into(),
                    label: "Microphone Muted".into(),
                    labels: BTreeMap::from([("th".into(), "ปิดเสียงไมโครโฟน".into())]),
                    group: "Audio".into(),
                    group_labels: BTreeMap::from([("th".into(), "เสียง".into())]),
                    system_image: "mic.slash.fill".into(),
                    supports_target: false,
                    target_placeholder: None,
                    target_placeholders: BTreeMap::new(),
                }),
                ContractEntry::automation_trigger(TriggerContribution {
                    id: "kuranne/audio-router.mic.unmuted".into(),
                    label: "Microphone Unmuted".into(),
                    labels: BTreeMap::from([("th".into(), "เปิดเสียงไมโครโฟน".into())]),
                    group: "Audio".into(),
                    group_labels: BTreeMap::from([("th".into(), "เสียง".into())]),
                    system_image: "mic.fill".into(),
                    supports_target: false,
                    target_placeholder: None,
                    target_placeholders: BTreeMap::new(),
                }),
                // Conditions
                ContractEntry::automation_condition(ConditionContribution {
                    id: "kuranne/audio-router.output.is".into(),
                    label: "Audio Output Is".into(),
                    labels: BTreeMap::from([("th".into(), "อุปกรณ์เสียงออกคือ".into())]),
                    value_kind: ConditionValueKind::String,
                    value_placeholder: Some("AirPods Pro  or  Built-in Output".into()),
                }),
                ContractEntry::automation_condition(ConditionContribution {
                    id: "kuranne/audio-router.input.is".into(),
                    label: "Audio Input Is".into(),
                    labels: BTreeMap::from([("th".into(), "ไมโครโฟนคือ".into())]),
                    value_kind: ConditionValueKind::String,
                    value_placeholder: Some("MacBook Pro Microphone".into()),
                }),
                ContractEntry::automation_condition(ConditionContribution {
                    id: "kuranne/audio-router.mic.muted".into(),
                    label: "Microphone Muted".into(),
                    labels: BTreeMap::from([("th".into(), "ไมโครโฟนปิดเสียงอยู่".into())]),
                    value_kind: ConditionValueKind::Bool,
                    value_placeholder: None,
                }),
                // Automation Actions
                ContractEntry::automation_action(AutomationActionContribution {
                    id: "kuranne/audio-router.set_output".into(),
                    action: "set_output".into(),
                    label: "Set Audio Output".into(),
                    labels: BTreeMap::from([("th".into(), "สลับอุปกรณ์เสียงออก".into())]),
                    system_image: "speaker.wave.2.fill".into(),
                    params: vec![AutomationParamSpec {
                        key: "device".into(),
                        label: "Output Device".into(),
                        labels: BTreeMap::from([("th".into(), "อุปกรณ์เสียงออก".into())]),
                        kind: AutomationParamKind::DynamicSelect,
                        required: true,
                        default_value: None,
                        placeholder: None,
                        min: None,
                        max: None,
                        options: Vec::new(),
                        dynamic_source: Some("kuranne/audio-router.outputs".into()),
                    }],
                }),
                ContractEntry::automation_action(AutomationActionContribution {
                    id: "kuranne/audio-router.set_input".into(),
                    action: "set_input".into(),
                    label: "Set Audio Input".into(),
                    labels: BTreeMap::from([("th".into(), "สลับไมโครโฟน".into())]),
                    system_image: "mic.fill".into(),
                    params: vec![AutomationParamSpec {
                        key: "device".into(),
                        label: "Input Device".into(),
                        labels: BTreeMap::from([("th".into(), "ไมโครโฟน".into())]),
                        kind: AutomationParamKind::DynamicSelect,
                        required: true,
                        default_value: None,
                        placeholder: None,
                        min: None,
                        max: None,
                        options: Vec::new(),
                        dynamic_source: Some("kuranne/audio-router.inputs".into()),
                    }],
                }),
                ContractEntry::automation_action(AutomationActionContribution {
                    id: "kuranne/audio-router.set_mic_mute".into(),
                    action: "set_mic_mute".into(),
                    label: "Set Mic Mute".into(),
                    labels: BTreeMap::from([("th".into(), "ตั้งค่าปิดเสียงไมค์".into())]),
                    system_image: "mic.slash.fill".into(),
                    params: vec![AutomationParamSpec {
                        key: "muted".into(),
                        label: "Muted".into(),
                        labels: BTreeMap::from([("th".into(), "ปิดเสียง".into())]),
                        kind: AutomationParamKind::Bool,
                        required: true,
                        default_value: Some(json!(true)),
                        placeholder: None,
                        min: None,
                        max: None,
                        options: Vec::new(),
                        dynamic_source: None,
                    }],
                }),
                ContractEntry::automation_action(AutomationActionContribution {
                    id: "kuranne/audio-router.toggle_mic_mute".into(),
                    action: "toggle_mic_mute".into(),
                    label: "Toggle Mic Mute".into(),
                    labels: BTreeMap::from([("th".into(), "สลับปิด/เปิดเสียงไมค์".into())]),
                    system_image: "mic.slash".into(),
                    params: Vec::new(),
                }),
                ContractEntry::automation_action(AutomationActionContribution {
                    id: "kuranne/audio-router.set_mic_guard".into(),
                    action: "set_mic_guard".into(),
                    label: "Set Mic Guard".into(),
                    labels: BTreeMap::from([("th".into(), "ตั้งค่า Mic Guard".into())]),
                    system_image: "shield.lefthalf.filled".into(),
                    params: vec![AutomationParamSpec {
                        key: "enabled".into(),
                        label: "Enabled".into(),
                        labels: BTreeMap::from([("th".into(), "เปิดใช้งาน".into())]),
                        kind: AutomationParamKind::Bool,
                        required: true,
                        default_value: Some(json!(true)),
                        placeholder: None,
                        min: None,
                        max: None,
                        options: Vec::new(),
                        dynamic_source: None,
                    }],
                }),
                ContractEntry::automation_action(AutomationActionContribution {
                    id: "kuranne/audio-router.reapply_mic_guard".into(),
                    action: "reapply_mic_guard".into(),
                    label: "Reapply Mic Guard".into(),
                    labels: BTreeMap::from([("th".into(), "ใช้ลำดับไมค์อีกครั้ง".into())]),
                    system_image: "arrow.triangle.2.circlepath".into(),
                    params: Vec::new(),
                }),
                ContractEntry::automation_action(AutomationActionContribution {
                    id: "kuranne/audio-router.open_switcher".into(),
                    action: "open_switcher".into(),
                    label: "Open Audio Switcher".into(),
                    labels: BTreeMap::from([("th".into(), "เปิด Popup สลับเสียง".into())]),
                    system_image: "rectangle.stack.badge.person.crop".into(),
                    params: Vec::new(),
                }),
                // Workspace Flow Overrides
                ContractEntry::workspace_override(WorkspaceOverrideContribution {
                    id: "kuranne/audio-router.output".into(),
                    label: "Audio Output".into(),
                    labels: BTreeMap::from([("th".into(), "อุปกรณ์เสียงออก".into())]),
                    group: "Audio".into(),
                    group_labels: BTreeMap::from([("th".into(), "เสียง".into())]),
                    restore_mode: OverrideRestoreMode::SnapshotStack,
                    default_value: "keep".into(),
                    options: vec![LocalizedOption::with_th("keep", "Keep Current", "คงค่าเดิม")],
                    dynamic_source: Some("kuranne/audio-router.outputs".into()),
                }),
                ContractEntry::workspace_override(WorkspaceOverrideContribution {
                    id: "kuranne/audio-router.input".into(),
                    label: "Audio Input".into(),
                    labels: BTreeMap::from([("th".into(), "ไมโครโฟน".into())]),
                    group: "Audio".into(),
                    group_labels: BTreeMap::from([("th".into(), "เสียง".into())]),
                    restore_mode: OverrideRestoreMode::SnapshotStack,
                    default_value: "keep".into(),
                    options: vec![LocalizedOption::with_th("keep", "Keep Current", "คงค่าเดิม")],
                    dynamic_source: Some("kuranne/audio-router.inputs".into()),
                }),
                ContractEntry::workspace_override(WorkspaceOverrideContribution {
                    id: "kuranne/audio-router.mic_mute".into(),
                    label: "Microphone Mute".into(),
                    labels: BTreeMap::from([("th".into(), "ปิดเสียงไมค์".into())]),
                    group: "Audio".into(),
                    group_labels: BTreeMap::from([("th".into(), "เสียง".into())]),
                    restore_mode: OverrideRestoreMode::Temporary,
                    default_value: "keep".into(),
                    options: vec![
                        LocalizedOption::with_th("keep", "Keep", "คงเดิม"),
                        LocalizedOption::with_th("mute", "Mute", "ปิดเสียง"),
                        LocalizedOption::with_th("unmute", "Unmute", "เปิดเสียง"),
                    ],
                    dynamic_source: None,
                }),
                ContractEntry::workspace_override(WorkspaceOverrideContribution {
                    id: "kuranne/audio-router.mic_guard".into(),
                    label: "Mic Guard".into(),
                    labels: BTreeMap::from([("th".into(), "Mic Guard".into())]),
                    group: "Audio".into(),
                    group_labels: BTreeMap::from([("th".into(), "เสียง".into())]),
                    restore_mode: OverrideRestoreMode::Temporary,
                    default_value: "keep".into(),
                    options: vec![
                        LocalizedOption::with_th("keep", "Keep", "คงเดิม"),
                        LocalizedOption::with_th("on", "On", "เปิด"),
                        LocalizedOption::with_th("off", "Off", "ปิด"),
                    ],
                    dynamic_source: None,
                }),
                // URL Actions
                ContractEntry::url_action(
                    "kuranne/audio-router",
                    UrlActionContribution {
                        action: "switcher".into(),
                        label: "Open Audio Switcher".into(),
                        labels: BTreeMap::from([("th".into(), "เปิด Popup สลับเสียง".into())]),
                        arg_placeholder: None,
                        example: "maitils://kuranne/audio-router/switcher".into(),
                    },
                ),
                ContractEntry::url_action(
                    "kuranne/audio-router",
                    UrlActionContribution {
                        action: "output".into(),
                        label: "Set Audio Output".into(),
                        labels: BTreeMap::from([("th".into(), "สลับอุปกรณ์เสียงออก".into())]),
                        arg_placeholder: Some("AirPods Pro".into()),
                        example: "maitils://kuranne/audio-router/output/AirPods%20Pro".into(),
                    },
                ),
                ContractEntry::url_action(
                    "kuranne/audio-router",
                    UrlActionContribution {
                        action: "input".into(),
                        label: "Set Audio Input".into(),
                        labels: BTreeMap::from([("th".into(), "สลับไมโครโฟน".into())]),
                        arg_placeholder: Some("MacBook Pro Microphone".into()),
                        example: "maitils://kuranne/audio-router/input/MacBook%20Pro%20Microphone".into(),
                    },
                ),
                ContractEntry::url_action(
                    "kuranne/audio-router",
                    UrlActionContribution {
                        action: "mute".into(),
                        label: "Mute Microphone".into(),
                        labels: BTreeMap::from([("th".into(), "ปิดเสียงไมค์".into())]),
                        arg_placeholder: None,
                        example: "maitils://kuranne/audio-router/mute".into(),
                    },
                ),
                ContractEntry::url_action(
                    "kuranne/audio-router",
                    UrlActionContribution {
                        action: "unmute".into(),
                        label: "Unmute Microphone".into(),
                        labels: BTreeMap::from([("th".into(), "เปิดเสียงไมค์".into())]),
                        arg_placeholder: None,
                        example: "maitils://kuranne/audio-router/unmute".into(),
                    },
                ),
                ContractEntry::url_action(
                    "kuranne/audio-router",
                    UrlActionContribution {
                        action: "toggle-mute".into(),
                        label: "Toggle Mic Mute".into(),
                        labels: BTreeMap::from([("th".into(), "สลับปิด/เปิดเสียงไมค์".into())]),
                        arg_placeholder: None,
                        example: "maitils://kuranne/audio-router/toggle-mute".into(),
                    },
                ),
                ContractEntry::url_action(
                    "kuranne/audio-router",
                    UrlActionContribution {
                        action: "reapply-guard".into(),
                        label: "Reapply Mic Guard".into(),
                        labels: BTreeMap::from([("th".into(), "ใช้ลำดับไมค์อีกครั้ง".into())]),
                        arg_placeholder: None,
                        example: "maitils://kuranne/audio-router/reapply-guard".into(),
                    },
                ),
                ContractEntry::service(
                    "kuranne/audio-router",
                    ServiceContribution {
                        capability: "palette.widget".into(),
                        role: ServiceRole::Provider,
                        actions: vec!["get_widgets".into(), "invoke_widget_action".into()],
                    },
                ),
            ],
        }
    }

    fn render_ui(&self, ctx: &Value) -> UiPage {
        let loc = resolve_locale(ctx);
        let enabled = ctx_bool(ctx, "enabled", false);
        let current_output = ctx_str(ctx, "current_output_name", "");
        let current_input = ctx_str(ctx, "current_input_name", "");
        let mic_muted = ctx_bool(ctx, "mic_muted", false);
        let mute_method = ctx_str(ctx, "mute_method", "");
        let last_action = ctx_str(ctx, "last_action", "");
        let mic_guard_enabled = ctx_bool(ctx, "mic_guard_enabled", true);
        let skip_bluetooth_mic = ctx_bool(ctx, "skip_bluetooth_mic", true);
        let mic_priority = ctx_string_list(ctx, "mic_priority");
        let show_toast = ctx_bool(ctx, "show_toast", true);
        let toast_position = ctx_str(ctx, "toast_position", default_toast_position_opt());
        let allow_url = ctx_bool(ctx, "allow_url_triggers", false);
        let config_path = ctx_str(ctx, "config_path", "");

        let mic_state_text = if mic_muted {
            if mute_method == "inputGainFallback" {
                t(
                    loc,
                    "Muted (Gain = 0%)",
                    &[("th", "ปิดเสียงอยู่ (Gain = 0%)")],
                )
            } else {
                t(loc, "Muted", &[("th", "ปิดเสียงอยู่")])
            }
        } else {
            t(loc, "Live", &[("th", "เปิดอยู่")])
        };

        let none_label = t(loc, "None", &[("th", "ไม่มี")]);
        let output_label = if current_output.is_empty() {
            none_label.to_string()
        } else {
            current_output.to_string()
        };
        let input_label = if current_input.is_empty() {
            none_label.to_string()
        } else {
            current_input.to_string()
        };
        let last_label = if last_action.is_empty() {
            t(loc, "Idle", &[("th", "พร้อมใช้งาน")]).to_string()
        } else {
            last_action.to_string()
        };

        UiPage {
            title: t(loc, "Audio Router", &[("th", "Audio Router")]).into(),
            subtitle: t(
                loc,
                "Quick audio device switching, Bluetooth HFP mic protection, and global microphone mute.",
                &[("th", "สลับอุปกรณ์เสียงด่วน ป้องกันไมค์ Bluetooth HFP และสลับปิดเสียงไมค์ทั้งระบบ")],
            )
            .into(),
            system_image: "speaker.wave.2.fill".into(),
            tint: "teal".into(),
            help_text: t(
                loc,
                "Default shortcuts: ⌥A opens the searchable Audio Switcher popup, and ⌥⇧M toggles global microphone mute (customizable in Shortcuts). Audio Router restores any muted microphone automatically when disabled or quit.",
                &[("th", "คีย์ลัดเริ่มต้น: ⌥A เปิด Popup สลับอุปกรณ์เสียง และ ⌥⇧M สลับปิด/เปิดเสียงไมค์ (ปรับได้ในหน้า Shortcuts) ระบบจะคืนค่าเสียงไมค์อัตโนมัติเมื่อปิด plugin หรือปิดแอพ")],
            )
            .into(),
            enabled,
            sections: vec![
                UiSection {
                    title: Some(t(loc, "Status", &[("th", "สถานะ")]).into()),
                    info_text: None,
                    rows: vec![
                        UiRow::Status {
                            label: t(loc, "Output Device", &[("th", "อุปกรณ์เสียงออก")]).into(),
                            value: output_label,
                            is_warning: false,
                            monospace: false,
                        }
                        .into(),
                        UiRow::Status {
                            label: t(loc, "Input Device", &[("th", "ไมโครโฟน")]).into(),
                            value: input_label,
                            is_warning: false,
                            monospace: false,
                        }
                        .into(),
                        UiRow::Status {
                            label: t(loc, "Microphone", &[("th", "สถานะไมค์")]).into(),
                            value: mic_state_text.into(),
                            is_warning: mic_muted,
                            monospace: false,
                        }
                        .into(),
                        UiRow::Status {
                            label: t(loc, "Last Action", &[("th", "การทำงานล่าสุด")]).into(),
                            value: last_label,
                            is_warning: false,
                            monospace: false,
                        }
                        .into(),
                        UiRow::ActionBar {
                            leading: vec![
                                UiActionButton {
                                    id: "open_switcher".into(),
                                    label: t(
                                        loc,
                                        "Open Audio Switcher",
                                        &[("th", "เปิดสลับอุปกรณ์เสียง")],
                                    )
                                    .into(),
                                    disabled: !enabled,
                                },
                                UiActionButton {
                                    id: "toggle_mic_mute".into(),
                                    label: if mic_muted {
                                        t(loc, "Unmute Mic", &[("th", "เปิดเสียงไมค์")]).into()
                                    } else {
                                        t(loc, "Mute Mic", &[("th", "ปิดเสียงไมค์")]).into()
                                    },
                                    disabled: !enabled,
                                },
                                UiActionButton {
                                    id: "reapply_mic_guard".into(),
                                    label: t(
                                        loc,
                                        "Apply Mic Priority",
                                        &[("th", "ใช้ลำดับไมค์")],
                                    )
                                    .into(),
                                    disabled: !enabled,
                                },
                            ],
                            trailing: vec![],
                        }
                        .into(),
                    ],
                },
                UiSection {
                    title: Some(t(loc, "Mic Guard", &[("th", "Mic Guard")]).into()),
                    info_text: Some(
                        t(
                            loc,
                            "Drag entries to reorder priority. Top connected device wins; manual switches via Quick Switcher stay active until the device disconnects or a higher-priority mic connects.",
                            &[("th", "ลากเพื่อจัดลำดับความสำคัญ ไมค์ที่ต่ออยู่บนสุดจะถูกเลือกอัตโนมัติ การสลับเองผ่าน Popup จะคงอยู่จนกว่าอุปกรณ์นั้นจะถูกถอด หรือมีไมค์ลำดับสูงกว่าเชื่อมต่อเข้ามา")],
                        )
                        .into(),
                    ),
                    rows: vec![
                        UiRow::Toggle {
                            id: "mic_guard_enabled".into(),
                            label: t(loc, "Enable Mic Guard", &[("th", "เปิดใช้ Mic Guard")]).into(),
                            value: mic_guard_enabled,
                            info_text: None,
                            path_preview: None,
                        }
                        .into(),
                        UiRow::Toggle {
                            id: "skip_bluetooth_mic".into(),
                            label: t(
                                loc,
                                "Skip Bluetooth / AirPods Mics",
                                &[("th", "ข้ามไมค์ Bluetooth / AirPods")],
                            )
                            .into(),
                            value: skip_bluetooth_mic,
                            info_text: Some(
                                t(
                                    loc,
                                    "Prevents macOS from degrading headphone audio quality by switching to Bluetooth HFP unless no other microphone is connected or you list it in Mic Priority.",
                                    &[("th", "ป้องกัน macOS ลดคุณภาพเสียงหูฟังไปโหมด HFP เว้นแต่ไม่มีไมค์อื่นเหลือ หรือคุณใส่ชื่อไมค์นั้นในลำดับ Mic Priority เอง")],
                                )
                                .into(),
                            ),
                            path_preview: None,
                        }
                        .into(),
                        UiRow::EditableList {
                            id: "mic_priority".into(),
                            empty_placeholder: t(
                                loc,
                                "No preferred microphones configured. Add one or enable Skip Bluetooth Mics.",
                                &[("th", "ยังไม่ได้กำหนดลำดับไมค์ กดเพิ่มไมค์หรือเปิดข้ามไมค์ Bluetooth")],
                            )
                            .into(),
                            icon: "mic.fill".into(),
                            add_prompt: t(
                                loc,
                                "Microphone name or UID",
                                &[("th", "ชื่อไมโครโฟนหรือ UID")],
                            )
                            .into(),
                            extra_action_id: Some("add_connected_mic".into()),
                            extra_action_label: Some(
                                t(loc, "Add Connected Mic…", &[("th", "เพิ่มไมค์ที่ต่ออยู่…")])
                                    .into(),
                            ),
                            ascii_only: false,
                            items: mic_priority,
                        }
                        .into(),
                    ],
                },
                UiSection {
                    title: Some(
                        t(
                            loc,
                            "Feedback & Integrations",
                            &[("th", "การแจ้งเตือนและการเชื่อมต่อ")],
                        )
                        .into(),
                    ),
                    info_text: None,
                    rows: vec![
                        UiRow::Toggle {
                            id: "show_toast".into(),
                            label: t(loc, "Show HUD Toast", &[("th", "แสดง Toast แจ้งเตือน")]).into(),
                            value: show_toast,
                            info_text: None,
                            path_preview: None,
                        }
                        .into(),
                        UiRow::Picker {
                            id: "toast_position".into(),
                            label: t(loc, "Toast Position", &[("th", "ตำแหน่ง Toast")]).into(),
                            value: toast_position.to_string(),
                            segmented: true,
                            options: vec![
                                UiPickerOption::new(
                                    "notch",
                                    t(loc, "Notch", &[("th", "ใต้ Notch")]),
                                ),
                                UiPickerOption::new(
                                    "dock",
                                    t(loc, "Dock", &[("th", "เหนือ Dock")]),
                                ),
                            ],
                        }
                        .into(),
                        UiRow::Toggle {
                            id: "allow_url_triggers".into(),
                            label: t(
                                loc,
                                "Allow External URL Triggers",
                                &[("th", "อนุญาตคำสั่งจาก URL ภายนอก")],
                            )
                            .into(),
                            value: allow_url,
                            info_text: Some(
                                t(
                                    loc,
                                    "Allows external maitils://kuranne/audio-router/... links. In-process calls from Automation and Workspace Flow always work.",
                                    &[("th", "อนุญาตให้เปิดลิงก์ maitils://kuranne/audio-router/... จากภายนอก (การเรียกจาก Automation และ Workspace Flow ทำงานได้เสมอ)")],
                                )
                                .into(),
                            ),
                            path_preview: None,
                        }
                        .into(),
                        UiRow::CompactDetail {
                            title: t(loc, "Configuration File", &[("th", "ไฟล์ตั้งค่า")]).into(),
                            value: config_path.to_string(),
                            caption: t(
                                loc,
                                "Changes sync live with TOML on disk.",
                                &[("th", "การเปลี่ยนแปลงซิงค์กับไฟล์ TOML ทันที")],
                            )
                            .into(),
                            secondary_action_id: Some("reveal_config".into()),
                            secondary_label: Some(
                                t(loc, "Reveal in Finder", &[("th", "แสดงใน Finder")]).into(),
                            ),
                            primary_action_id: Some("open_config".into()),
                            primary_label: Some(t(loc, "Open File", &[("th", "เปิดไฟล์")]).into()),
                        }
                        .into(),
                    ],
                },
            ],
        }
    }

    fn handle_event(
        &mut self,
        ctx: &Value,
        envelope: maitils_plugin_sdk::UiEventEnvelope,
    ) -> PluginActionResponse {
        let Some(event) = envelope.as_standard_event() else {
            return PluginActionResponse::none();
        };
        match event {
            UiEvent::SetEnabled { value } => PluginActionResponse::single(HostEffect::SetField {
                key: "enabled".into(),
                value: json!(value),
            }),
            UiEvent::SetBool { id, value } => match id.as_str() {
                "mic_guard_enabled" | "skip_bluetooth_mic" | "show_toast"
                | "allow_url_triggers" => PluginActionResponse::single(HostEffect::SetField {
                    key: id,
                    value: json!(value),
                }),
                _ => PluginActionResponse::none(),
            },
            UiEvent::SetString { id, value } => match id.as_str() {
                "toast_position" => {
                    let normalized = if value == "dock" { "dock" } else { "notch" };
                    PluginActionResponse::single(HostEffect::SetField {
                        key: id,
                        value: json!(normalized),
                    })
                }
                _ => PluginActionResponse::none(),
            },
            UiEvent::AddListItem { id, value } if id == "mic_priority" => {
                let trimmed = value.trim();
                if trimmed.is_empty() {
                    return PluginActionResponse::none();
                }
                PluginActionResponse::from_effects([
                    HostEffect::ListAdd {
                        key: id,
                        value: trimmed.to_string(),
                    },
                    HostEffect::CapabilityAction {
                        action: "reapply_mic_guard".into(),
                    },
                ])
            }
            UiEvent::RemoveListItem { id, value } if id == "mic_priority" => {
                PluginActionResponse::single(HostEffect::ListRemove { key: id, value })
            }
            UiEvent::EditListItem {
                id,
                old_value,
                new_value,
            } if id == "mic_priority" => {
                let trimmed = new_value.trim();
                if trimmed.is_empty() {
                    return PluginActionResponse::none();
                }
                PluginActionResponse::from_effects([
                    HostEffect::ListReplace {
                        key: id,
                        old_value,
                        new_value: trimmed.to_string(),
                    },
                    HostEffect::CapabilityAction {
                        action: "reapply_mic_guard".into(),
                    },
                ])
            }
            UiEvent::MoveListItem {
                id,
                from_index,
                to_index,
            } if id == "mic_priority" => PluginActionResponse::from_effects([
                HostEffect::ListMove {
                    key: id,
                    from_index,
                    to_index,
                },
                HostEffect::CapabilityAction {
                    action: "reapply_mic_guard".into(),
                },
            ]),
            UiEvent::TriggerAction { id } => match id.as_str() {
                "open_switcher" => PluginActionResponse::single(HostEffect::ShowOverlayList {
                    list: build_switcher_overlay(ctx),
                }),
                "add_connected_mic" => PluginActionResponse::single(HostEffect::ShowOverlayList {
                    list: build_add_mic_overlay(ctx),
                }),
                "toggle_mic_mute" | "reapply_mic_guard" | "reveal_config" | "open_config" => {
                    PluginActionResponse::single(HostEffect::CapabilityAction { action: id })
                }
                _ => PluginActionResponse::none(),
            },
            UiEvent::SelectOverlayItem { id: item_id } => {
                if item_id == "action:toggle_mic_mute" {
                    PluginActionResponse::single(HostEffect::CapabilityAction {
                        action: "toggle_mic_mute".into(),
                    })
                } else if item_id == "action:reapply_mic_guard" {
                    PluginActionResponse::single(HostEffect::CapabilityAction {
                        action: "reapply_mic_guard".into(),
                    })
                } else if let Some(uid) = item_id.strip_prefix("output:") {
                    PluginActionResponse::single(HostEffect::CapabilityAction {
                        action: format!("select_output:{uid}"),
                    })
                } else if let Some(uid) = item_id.strip_prefix("input:") {
                    PluginActionResponse::single(HostEffect::CapabilityAction {
                        action: format!("select_input:{uid}"),
                    })
                } else if let Some(name) = item_id.strip_prefix("add_mic:") {
                    PluginActionResponse::from_effects([
                        HostEffect::ListAdd {
                            key: "mic_priority".into(),
                            value: name.to_string(),
                        },
                        HostEffect::CapabilityAction {
                            action: "reapply_mic_guard".into(),
                        },
                    ])
                } else {
                    PluginActionResponse::none()
                }
            }
            UiEvent::ResetDefaults => PluginActionResponse::single(HostEffect::ResetDefaults),
            _ => PluginActionResponse::none(),
        }
    }
}

export_maitils_plugin!(AudioRouterPlugin);

#[cfg(test)]
mod tests {
    use super::*;
    use maitils_plugin_sdk::{parse_scoped_plugin_id, validate_contribution_id};

    fn sample_inputs() -> Vec<AudioDeviceInfo> {
        vec![
            AudioDeviceInfo {
                uid: "bt-airpods".into(),
                name: "AirPods Pro".into(),
                transport: "Bluetooth".into(),
                is_bluetooth: true,
                is_default: true,
            },
            AudioDeviceInfo {
                uid: "builtin-mic".into(),
                name: "MacBook Pro Microphone".into(),
                transport: "Built-in".into(),
                is_bluetooth: false,
                is_default: false,
            },
            AudioDeviceInfo {
                uid: "usb-shure".into(),
                name: "Shure MV7".into(),
                transport: "USB".into(),
                is_bluetooth: false,
                is_default: false,
            },
        ]
    }

    #[test]
    fn manifest_contracts_are_valid_and_scoped() {
        let m = AudioRouterPlugin::manifest();
        assert_eq!(m.plugin_api_version, PLUGIN_API_VERSION);
        assert!(parse_scoped_plugin_id(&m.id).is_ok());
        assert_eq!(m.version, "0.1.0");
        assert!(!m.contracts.is_empty());
        for entry in &m.contracts {
            assert!(
                validate_contribution_id(&m.id, &entry.id).is_ok(),
                "invalid contract id: {}",
                entry.id
            );
        }

        let ws_overrides: Vec<&ContractEntry> = m
            .contracts
            .iter()
            .filter(|c| c.contract_type == maitils_plugin_sdk::contracts::WORKSPACE_OVERRIDE_V1)
            .collect();
        assert_eq!(ws_overrides.len(), 4);
        assert_eq!(
            ws_overrides[0].descriptor["dynamic_source"],
            "kuranne/audio-router.outputs"
        );
        assert_eq!(
            ws_overrides[1].descriptor["dynamic_source"],
            "kuranne/audio-router.inputs"
        );
    }

    #[test]
    fn resolve_preferred_mic_respects_priority_order() {
        let inputs = sample_inputs();
        let priority = vec!["Shure MV7".to_string(), "MacBook Pro Microphone".to_string()];
        let chosen = resolve_preferred_mic(&inputs, Some("bt-airpods"), &priority, true, None);
        assert_eq!(chosen.as_deref(), Some("usb-shure"));

        let already = resolve_preferred_mic(&inputs, Some("usb-shure"), &priority, true, None);
        assert_eq!(already, None);
    }

    #[test]
    fn resolve_preferred_mic_skips_bluetooth_when_no_priority_matches() {
        let inputs = sample_inputs();
        let chosen = resolve_preferred_mic(&inputs, Some("bt-airpods"), &[], true, None);
        // Prefers USB over Built-in when falling back from Bluetooth HFP.
        assert_eq!(chosen.as_deref(), Some("usb-shure"));

        let no_skip = resolve_preferred_mic(&inputs, Some("bt-airpods"), &[], false, None);
        assert_eq!(no_skip, None);
    }

    #[test]
    fn resolve_preferred_mic_honors_explicit_bluetooth_in_priority() {
        let inputs = sample_inputs();
        let priority = vec!["AirPods Pro".to_string()];
        let chosen = resolve_preferred_mic(&inputs, Some("builtin-mic"), &priority, true, None);
        assert_eq!(chosen.as_deref(), Some("bt-airpods"));
    }

    #[test]
    fn resolve_preferred_mic_allows_bluetooth_when_only_device() {
        let only_bt = vec![AudioDeviceInfo {
            uid: "bt-airpods".into(),
            name: "AirPods Pro".into(),
            transport: "Bluetooth".into(),
            is_bluetooth: true,
            is_default: true,
        }];
        let chosen = resolve_preferred_mic(&only_bt, Some("bt-airpods"), &[], true, None);
        assert_eq!(chosen, None);
    }

    #[test]
    fn resolve_preferred_mic_respects_connected_manual_override() {
        let inputs = sample_inputs();
        let priority = vec!["Shure MV7".to_string()];
        let kept =
            resolve_preferred_mic(&inputs, Some("bt-airpods"), &priority, true, Some("bt-airpods"));
        assert_eq!(kept, None);

        // Once disconnected, manual override no longer blocks priority resolution.
        let reverted = resolve_preferred_mic(
            &inputs,
            Some("builtin-mic"),
            &priority,
            true,
            Some("unplugged-usb"),
        );
        assert_eq!(reverted.as_deref(), Some("usb-shure"));
    }

    #[test]
    fn render_ui_supports_en_and_th() {
        let plugin = AudioRouterPlugin;
        let ctx_en = json!({
            "locale": "en",
            "enabled": true,
            "current_output_name": "AirPods Pro",
            "current_input_name": "Shure MV7",
            "mic_muted": true,
            "mute_method": "inputGainFallback",
            "mic_priority": ["Shure MV7"],
        });
        let page_en = plugin.render_ui(&ctx_en);
        assert_eq!(page_en.title, "Audio Router");
        assert_eq!(page_en.sections.len(), 3);

        let ctx_th = json!({ "locale": "th", "enabled": true });
        let page_th = plugin.render_ui(&ctx_th);
        assert!(page_th.subtitle.contains("สลับอุปกรณ์เสียง"));
    }

    #[test]
    fn handle_event_builds_overlays_and_emits_effects() {
        let mut plugin = AudioRouterPlugin;
        let ctx = json!({
            "enabled": true,
            "mic_muted": false,
            "mic_guard_enabled": true,
            "mic_priority": ["Shure MV7"],
            "outputs": [
                { "uid": "out-1", "name": "Studio Speakers", "transport": "USB", "is_bluetooth": false, "is_default": true }
            ],
            "inputs": [
                { "uid": "usb-shure", "name": "Shure MV7", "transport": "USB", "is_bluetooth": false, "is_default": true },
                { "uid": "builtin-mic", "name": "MacBook Pro Microphone", "transport": "Built-in", "is_bluetooth": false, "is_default": false }
            ],
        });

        let open_res = plugin.handle_event(
            &ctx,
            UiEvent::TriggerAction {
                id: "open_switcher".into(),
            }
            .to_envelope(),
        );
        assert_eq!(open_res.effects.len(), 1);
        assert_eq!(open_res.effects[0].kind, "maitils.effect.show_overlay_list/1");

        let add_res = plugin.handle_event(
            &ctx,
            UiEvent::TriggerAction {
                id: "add_connected_mic".into(),
            }
            .to_envelope(),
        );
        assert_eq!(add_res.effects.len(), 1);
        let items = add_res.effects[0].payload["list"]["items"]
            .as_array()
            .unwrap();
        // Shure MV7 is already in mic_priority so only MacBook Pro Microphone should appear.
        assert_eq!(items.len(), 1);
        assert_eq!(items[0]["id"], "add_mic:MacBook Pro Microphone");

        let sel_res = plugin.handle_event(
            &ctx,
            UiEvent::SelectOverlayItem {
                id: "input:builtin-mic".into(),
            }
            .to_envelope(),
        );
        assert_eq!(sel_res.effects[0].kind, "maitils.effect.capability_action/1");
        assert_eq!(sel_res.effects[0].payload["action"], "select_input:builtin-mic");

        let reset_res = plugin.handle_event(&ctx, UiEvent::ResetDefaults.to_envelope());
        assert_eq!(reset_res.effects[0].kind, "maitils.effect.reset_defaults/1");
    }
}
