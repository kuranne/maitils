//! Pure-Rust `Clipboard` plugin declaring its native settings UI and event handlers.

use std::collections::BTreeMap;

use maitils_plugin_sdk::{
    export_maitils_plugin, platform_library_filename, AutomationActionContribution,
    AutomationParamKind, AutomationParamSpec, HostEffect, LocalizedOption, MaitilsPlugin,
    OverrideRestoreMode, PluginActionResponse, PluginManifest, PluginPermission,
    ServiceContribution, ServiceRole, UiActionButton, UiEvent, UiPage, UiPickerOption, UiRow,
    UiSection, WorkspaceOverrideContribution, PLUGIN_API_VERSION,
};
use serde_json::{json, Value};

/// Pure-Rust implementation of the `Clipboard` Maitils plugin.
pub struct ClipboardPlugin;

fn ctx_bool(ctx: &Value, key: &str, default: bool) -> bool {
    ctx.get(key).and_then(Value::as_bool).unwrap_or(default)
}

fn ctx_str(ctx: &Value, key: &str, default: &str) -> String {
    ctx.get(key)
        .and_then(Value::as_str)
        .unwrap_or(default)
        .to_string()
}

fn ctx_i64(ctx: &Value, key: &str, default: i64) -> i64 {
    ctx.get(key).and_then(Value::as_i64).unwrap_or(default)
}

fn ctx_str_vec(ctx: &Value, key: &str) -> Vec<String> {
    ctx.get(key)
        .and_then(Value::as_array)
        .map(|arr| {
            arr.iter()
                .filter_map(Value::as_str)
                .map(String::from)
                .collect()
        })
        .unwrap_or_default()
}

impl MaitilsPlugin for ClipboardPlugin {
    fn create(_host: maitils_plugin_sdk::HostHandle) -> Self {
        Self
    }

    fn manifest() -> PluginManifest {
        PluginManifest {
            id: "kuranne/clipboard".into(),
            name: "Clipboard".into(),
            category: "Input".into(),
            categories: vec!["Input".into(), "Productivity".into()],
            version: env!("CARGO_PKG_VERSION").into(),
            plugin_api_version: PLUGIN_API_VERSION,
            summary: "Maccy-style searchable history with FIFO/LIFO sequential paste, Command-hold reordering, and direct real-file drag-out.".into(),
            system_image: "doc.on.clipboard".into(),
            tint: "cyan".into(),
            library: platform_library_filename("maitils_plugin_clipboard"),
            platforms: vec!["macos".into()],
            native_ui: Default::default(),
            permissions: vec![
                PluginPermission {
                    id: "accessibility".into(),
                    title: "Accessibility (Auto-Paste)".into(),
                    reason: "Synthesizes ⌘V into the previously active app when pasting from clipboard history or sequential queue.".into(),
                },
                PluginPermission {
                    id: "clipboard".into(),
                    title: "Clipboard History".into(),
                    reason: "Monitors system pasteboard changes to record text, images, and file references locally.".into(),
                },
            ],
            app_extension: None,
            contracts: vec![
                maitils_plugin_sdk::ContractEntry::automation_action(AutomationActionContribution {
                    id: "kuranne/clipboard.set_paused".into(),
                    action: "set_paused".into(),
                    label: "Pause / Resume Capture".into(),
                    labels: BTreeMap::from([("th".into(), "พัก/เปิดการบันทึก Clipboard".into())]),
                    system_image: "pause.circle".into(),
                    params: vec![AutomationParamSpec {
                        key: "paused".into(),
                        label: "Paused".into(),
                        labels: BTreeMap::from([("th".into(), "พักการบันทึก".into())]),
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
                maitils_plugin_sdk::ContractEntry::automation_action(AutomationActionContribution {
                    id: "kuranne/clipboard.clear_queue".into(),
                    action: "clear_queue".into(),
                    label: "Clear Paste Queue".into(),
                    labels: BTreeMap::from([("th".into(), "ล้างคิววางต่อเนื่อง".into())]),
                    system_image: "trash".into(),
                    params: Vec::new(),
                }),
                maitils_plugin_sdk::ContractEntry::automation_action(AutomationActionContribution {
                    id: "kuranne/clipboard.toggle_sequential_mode".into(),
                    action: "toggle_sequential_mode".into(),
                    label: "Toggle FIFO / LIFO".into(),
                    labels: BTreeMap::from([("th".into(), "สลับโหมด FIFO / LIFO".into())]),
                    system_image: "arrow.up.arrow.down".into(),
                    params: Vec::new(),
                }),
                maitils_plugin_sdk::ContractEntry::workspace_override(WorkspaceOverrideContribution {
                id: "kuranne/clipboard.capture".into(),
                label: "Clipboard History".into(),
                labels: BTreeMap::from([("th".into(), "ประวัติ Clipboard".into())]),
                group: "Focus & Screen-Share".into(),
                group_labels: BTreeMap::from([("th".into(), "โฟกัสและแชร์หน้าจอ".into())]),
                restore_mode: OverrideRestoreMode::Temporary,
                default_value: "keep".into(),
                options: vec![
                    LocalizedOption::with_th("keep", "Keep", "คงเดิม"),
                    LocalizedOption::with_th("pause", "Pause Recording", "พักการบันทึกชั่วคราว"),
                ],
                dynamic_source: None,
            }),
                maitils_plugin_sdk::ContractEntry::service("kuranne/clipboard", ServiceContribution {
                capability: "text.transform".into(),
                role: ServiceRole::Consumer,
                actions: vec!["is_available".into(), "hotkey".into(), "transform".into()],
            }),
                maitils_plugin_sdk::ContractEntry::service("kuranne/clipboard", ServiceContribution {
                capability: "clipboard.history".into(),
                role: ServiceRole::Provider,
                actions: vec![
                    "is_available".into(),
                    "list".into(),
                    "get_payload".into(),
                    "copy_item".into(),
                    "open_popup".into(),
                ],
            }),
                maitils_plugin_sdk::ContractEntry::service("kuranne/clipboard", ServiceContribution {
                capability: "shelf.drop".into(),
                role: ServiceRole::Consumer,
                actions: vec![
                    "is_available".into(),
                    "default_text_extension".into(),
                    "open".into(),
                    "add_item".into(),
                ],
            }),
                maitils_plugin_sdk::ContractEntry::service("kuranne/clipboard", ServiceContribution {
                capability: "palette.provider".into(),
                role: ServiceRole::Provider,
                actions: vec!["query".into(), "execute".into()],
            }),
            ],
        }
    }

    fn render_ui(&self, ctx: &Value) -> UiPage {
        let enabled = ctx_bool(ctx, "enabled", false);
        let has_ax = ctx_bool(ctx, "has_accessibility", false);
        let mode = ctx_str(ctx, "sequential_mode", "fifo");
        let mode_label = if mode == "lifo" { "LIFO" } else { "FIFO" };
        let fifo_count = ctx_i64(ctx, "fifo_count", 0);
        let item_count = ctx_i64(ctx, "item_count", 0);
        let persist_history = ctx_bool(ctx, "persist_history", true);
        let capture_paused = ctx_bool(ctx, "capture_paused", false);
        let store_images = ctx_bool(ctx, "store_images", true);
        let max_image_mb = ctx_i64(ctx, "max_image_mb", 5);
        let max_history = ctx_i64(ctx, "max_history", 200);
        let max_text_kb = ctx_i64(ctx, "max_text_kb", 256);
        let poll_interval_ms = ctx_i64(ctx, "poll_interval_ms", 400);
        let ignored_apps = ctx_str_vec(ctx, "ignored_apps");
        let config_path = ctx_str(ctx, "config_path", "");
        let last_config_error = ctx
            .get("last_config_error")
            .and_then(Value::as_str)
            .filter(|s| s.contains("clipboard.toml"))
            .map(String::from);

        let ax_row = if has_ax {
            UiRow::Status {
                label: "Accessibility".into(),
                value: "Granted".into(),
                is_warning: false,
                monospace: false,
            }
        } else {
            UiRow::StatusWithActions {
                label: "Accessibility".into(),
                value: "Required".into(),
                is_warning: true,
                actions: vec![
                    UiActionButton {
                        id: "request_accessibility".into(),
                        label: "Grant…".into(),
                        disabled: false,
                    },
                    UiActionButton {
                        id: "open_accessibility_settings".into(),
                        label: "Settings".into(),
                        disabled: false,
                    },
                ],
            }
        };

        let queue_text = if fifo_count > 0 {
            format!("{fifo_count} queued · {item_count} saved")
        } else {
            format!("Empty · {item_count} saved")
        };

        let mut config_rows = vec![UiRow::CompactDetail {
            title: "clipboard.toml".into(),
            value: config_path,
            caption: "Edits on disk reload automatically.".into(),
            secondary_action_id: Some("reveal_config".into()),
            secondary_label: Some("Reveal".into()),
            primary_action_id: Some("open_config".into()),
            primary_label: Some("Open…".into()),
        }];
        if let Some(error) = last_config_error {
            config_rows.push((UiRow::ErrorCaption { text: error }).into());
        }

        UiPage {
            title: "Clipboard".into(),
            subtitle: "Maccy-style searchable history with Always-on FIFO/LIFO sequential paste and Command-hold reordering.".into(),
            system_image: "doc.on.clipboard".into(),
            tint: "cyan".into(),
            help_text: "Shortcuts are configured in Shortcuts. Inside the history popup, hold ⌘ to drag, press ⌘↑↓, or click rows to pick #1, #2… order. Press ⌘M to toggle FIFO/LIFO.".into(),
            enabled,
            sections: vec![
                UiSection {
                    title: Some("Status & Queue".into()),
                    info_text: None,
                    rows: {
                        let mut status_rows: Vec<maitils_plugin_sdk::UiNode> = vec![ax_row.into()];
                        if capture_paused {
                            status_rows.push((UiRow::Status {
                                label: "Recording".into(),
                                value: "Paused by Workspace (Screen-Share Mode)".into(),
                                is_warning: true,
                                monospace: false,
                            }).into());
                        }
                        status_rows.extend(
                            [
                            UiRow::Picker {
                                id: "sequential_mode".into(),
                                label: "Sequential Order".into(),
                                value: mode,
                                segmented: true,
                                options: vec![
                                    UiPickerOption { value: "fifo".into(), label: "FIFO (Oldest First)".into(), system_image: None },
                                    UiPickerOption { value: "lifo".into(), label: "LIFO (Newest First)".into(), system_image: None },
                                ],
                            },
                            UiRow::Status {
                                label: format!("{mode_label} Queue"),
                                value: queue_text,
                                is_warning: false,
                                monospace: false,
                            },
                            UiRow::ActionBar {
                                leading: vec![
                                    UiActionButton {
                                        id: "open_popup".into(),
                                        label: "Open Popup".into(),
                                        disabled: false,
                                    },
                                    UiActionButton {
                                        id: "paste_next".into(),
                                        label: "Paste Next".into(),
                                        disabled: fifo_count == 0,
                                    },
                                    UiActionButton {
                                        id: "clear_fifo".into(),
                                        label: "Clear Queue".into(),
                                        disabled: fifo_count == 0,
                                    },
                                ],
                                trailing: vec![UiActionButton {
                                    id: "clear_history".into(),
                                    label: "Clear History".into(),
                                    disabled: item_count == 0,
                                }],
                            },
                        ]
                        .into_iter()
                        .map(Into::into),
                        );
                        status_rows
                    },
                },
                UiSection {
                    title: Some("Storage & Limits".into()),
                    info_text: Some("Copied files store path references only (zero file copying). Images above Max Image Size are skipped to protect disk space.".into()),
                    rows: vec![
(UiRow::Toggle {
                            id: "persist_history".into(),
                            label: "Persist History to Disk".into(),
                            value: persist_history,
                            info_text: None,
                            path_preview: None,
                        }).into(),
(UiRow::Toggle {
                            id: "store_images".into(),
                            label: "Store Images (under size limit)".into(),
                            value: store_images,
                            info_text: None,
                            path_preview: None,
                        }).into(),
(UiRow::IntField {
                            id: "max_image_mb".into(),
                            label: "Max Image Size (MB)".into(),
                            value: max_image_mb,
                            default_value: 5,
                            min: 0,
                            max: 50,
                        }).into(),
(UiRow::IntField {
                            id: "max_history".into(),
                            label: "Max History Items".into(),
                            value: max_history,
                            default_value: 200,
                            min: 10,
                            max: 2000,
                        }).into(),
(UiRow::IntField {
                            id: "max_text_kb".into(),
                            label: "Max Text Size (KB)".into(),
                            value: max_text_kb,
                            default_value: 256,
                            min: 1,
                            max: 10_240,
                        }).into(),
(UiRow::IntField {
                            id: "poll_interval_ms".into(),
                            label: "Check Interval (ms)".into(),
                            value: poll_interval_ms,
                            default_value: 400,
                            min: 150,
                            max: 5000,
                        }).into(),
],
                },
                UiSection {
                    title: Some("Ignored Apps".into()),
                    info_text: Some("Concealed and transient password-manager items are always skipped automatically.".into()),
                    rows: vec![
(UiRow::EditableList {
                        id: "ignored_apps".into(),
                        empty_placeholder: "No ignored apps".into(),
                        icon: "eye.slash".into(),
                        add_prompt: "e.g. com.1password.1password".into(),
                        extra_action_id: None,
                        extra_action_label: None,
                        ascii_only: true,
                        items: ignored_apps,
                    }).into(),
],
                },
                UiSection {
                    title: Some("Configuration".into()),
                    info_text: None,
                    rows: config_rows.into_iter().map(Into::into).collect(),
                },
            ],
        }
    }

    fn handle_event(&mut self, _ctx: &Value, __envelope: maitils_plugin_sdk::UiEventEnvelope) -> PluginActionResponse {
        let Some(event) = __envelope.as_standard_event() else {
            return PluginActionResponse::none();
        };
        match event {
            UiEvent::SetEnabled { value } => PluginActionResponse::single(HostEffect::SetField {
                key: "enabled".into(),
                value: json!(value),
            }),
            UiEvent::SetBool { id, value } => PluginActionResponse::single(HostEffect::SetField {
                key: id,
                value: json!(value),
            }),
            UiEvent::SetString { id, value } => PluginActionResponse::single(HostEffect::SetField {
                key: id,
                value: json!(value),
            }),
            UiEvent::SetInt { id, value } => {
                let clamped = match id.as_str() {
                    "max_image_mb" => value.clamp(0, 50),
                    "max_history" => value.clamp(10, 2000),
                    "max_text_kb" => value.clamp(1, 10_240),
                    "poll_interval_ms" => value.clamp(150, 5000),
                    _ => value,
                };
                PluginActionResponse::single(HostEffect::SetField {
                    key: id,
                    value: json!(clamped),
                })
            }
            UiEvent::AddListItem { id, value } => {
                PluginActionResponse::single(HostEffect::ListAdd { key: id, value })
            }
            UiEvent::RemoveListItem { id, value } => {
                PluginActionResponse::single(HostEffect::ListRemove { key: id, value })
            }
            UiEvent::EditListItem {
                id,
                old_value,
                new_value,
            } => {
                let trimmed = new_value.trim();
                if trimmed.is_empty() {
                    PluginActionResponse::none()
                } else {
                    PluginActionResponse::single(HostEffect::ListReplace {
                        key: id,
                        old_value,
                        new_value: trimmed.to_string(),
                    })
                }
            }
            UiEvent::MoveListItem {
                id,
                from_index,
                to_index,
            } => PluginActionResponse::single(HostEffect::ListMove {
                key: id,
                from_index,
                to_index,
            }),
            UiEvent::TriggerAction { id } => {
                PluginActionResponse::single(HostEffect::CapabilityAction { action: id })
            }
            UiEvent::ResetDefaults => PluginActionResponse::single(HostEffect::ResetDefaults),
            _ => PluginActionResponse::none(),
        }
    }
}

export_maitils_plugin!(ClipboardPlugin);

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn renders_clipboard_page_and_handles_fifo_clear() {
        let manifest = ClipboardPlugin::manifest();
        assert_eq!(manifest.id, "kuranne/clipboard");
        assert_eq!(manifest.plugin_api_version, PLUGIN_API_VERSION);
        assert_eq!(manifest.permissions.len(), 2);

        let page = (ClipboardPlugin).render_ui(&json!({
            "enabled": true,
            "sequential_mode": "lifo",
            "fifo_count": 3,
            "item_count": 10
        }));
        assert_eq!(page.sections.len(), 4);

        let resp = (ClipboardPlugin).handle_event(&json!({}), (UiEvent::TriggerAction {
                id: "clear_fifo".into(),
            }).to_envelope());
        assert_eq!(
            resp.effects,
            vec![HostEffect::CapabilityAction {
                action: "clear_fifo".into()
            }.into()]
        );
    }
}
