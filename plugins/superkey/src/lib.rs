//! Pure-Rust `Super Key` plugin declaring its native settings UI and event handlers.

use std::collections::BTreeMap;

use maitils_plugin_sdk::{
    export_maitils_plugin, platform_library_filename, AutomationActionContribution,
    AutomationParamKind, AutomationParamSpec, HostEffect, MaitilsPlugin, PluginActionResponse,
    PluginManifest, PluginPermission, UiActionButton, UiEvent, UiPage, UiPickerOption, UiRow,
    UiSection, PLUGIN_API_VERSION,
};
use serde_json::{json, Value};

/// Pure-Rust implementation of the `Super Key` Maitils plugin.
pub struct SuperKeyPlugin;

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

impl MaitilsPlugin for SuperKeyPlugin {
    fn create(_host: maitils_plugin_sdk::HostHandle) -> Self {
        Self
    }

    fn manifest() -> PluginManifest {
        PluginManifest {
            id: "kuranne/superkey".into(),
            name: "Super Key".into(),
            category: "Input".into(),
            categories: vec!["Input".into(), "Productivity".into()],
            version: env!("CARGO_PKG_VERSION").into(),
            plugin_api_version: PLUGIN_API_VERSION,
            summary: "Turns a single key (Right Option by default) into a Super modifier chord when held, or Escape when tapped.".into(),
            system_image: "command".into(),
            tint: "indigo".into(),
            library: platform_library_filename("maitils_plugin_superkey"),
            platforms: vec!["macos".into()],
            native_ui: Default::default(),
            permissions: vec![PluginPermission {
                id: "accessibility".into(),
                title: "Accessibility (Input Monitoring)".into(),
                reason: "Intercepts the configured trigger key via CGEventTap to emit Super modifier chords or tap actions.".into(),
            }],
            app_extension: None,
            contracts: vec![
                maitils_plugin_sdk::ContractEntry::automation_action(AutomationActionContribution {
                id: "kuranne/superkey.set_enabled".into(),
                action: "set_enabled".into(),
                label: "Enable / Disable Super Key".into(),
                labels: BTreeMap::from([("th".into(), "เปิด/ปิด Super Key".into())]),
                system_image: "command".into(),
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
            ],
        }
    }

    fn render_ui(&self, ctx: &Value) -> UiPage {
        let enabled = ctx_bool(ctx, "enabled", false);
        let status_badge = ctx_str(ctx, "status_badge_text", "Stopped");
        let has_ax = ctx_bool(ctx, "has_accessibility", false);
        let last_event = ctx_str(ctx, "last_event_note", "Idle");
        let trigger_key = ctx_str(ctx, "trigger_key", "right_option");
        let include_shift = ctx_bool(ctx, "include_shift", false);
        let tap_action = ctx_str(ctx, "tap_action", "escape");
        let tap_timeout_ms = ctx_i64(ctx, "tap_timeout_ms", 250);
        let config_path = ctx_str(ctx, "config_path", "");
        let last_config_error = ctx
            .get("last_config_error")
            .and_then(Value::as_str)
            .filter(|s| s.contains("superkey.toml"))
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

        let mut config_rows = vec![UiRow::CompactDetail {
            title: "superkey.toml".into(),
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
            title: "Super Key".into(),
            subtitle: "Turns one physical key into a modifier chord (⌃⌥⌘) when held and an optional quick-tap key.".into(),
            system_image: "command".into(),
            tint: "indigo".into(),
            help_text: "Right Option keeps Caps Lock free for EN/TH switching. Leaving Shift off lets you combine Super+Shift+<key> shortcuts such as sequential paste.".into(),
            enabled,
            sections: vec![
                UiSection {
                    title: Some("Status & Permissions".into()),
                    info_text: None,
                    rows: vec![
(UiRow::Status {
                            label: "Event Tap".into(),
                            value: status_badge.clone(),
                            is_warning: enabled && status_badge != "Running",
                            monospace: false,
                        }).into(),
ax_row.into(),
(UiRow::Status {
                            label: "Last Event".into(),
                            value: last_event,
                            is_warning: false,
                            monospace: false,
                        }).into(),
],
                },
                UiSection {
                    title: Some("Key Mapping".into()),
                    info_text: Some("Hold the trigger key with another key to send the active chord, or tap and release within Tap Threshold to send the quick-tap action.".into()),
                    rows: vec![
(UiRow::Picker {
                            id: "trigger_key".into(),
                            label: "Trigger Key".into(),
                            value: trigger_key,
                            segmented: false,
                            options: vec![
                                UiPickerOption { value: "right_option".into(), label: "Right Option (⌥)".into(), system_image: None },
                                UiPickerOption { value: "right_command".into(), label: "Right Command (⌘)".into(), system_image: None },
                                UiPickerOption { value: "right_control".into(), label: "Right Control (⌃)".into(), system_image: None },
                                UiPickerOption { value: "left_control".into(), label: "Left Control (⌃)".into(), system_image: None },
                                UiPickerOption { value: "caps_lock".into(), label: "Caps Lock (hidutil → F18)".into(), system_image: None },
                            ],
                        }).into(),
(UiRow::Toggle {
                            id: "include_shift".into(),
                            label: "Include Shift (Hyper ⌃⌥⇧⌘)".into(),
                            value: include_shift,
                            info_text: None,
                            path_preview: None,
                        }).into(),
(UiRow::Status {
                            label: "Active Chord".into(),
                            value: if include_shift { "⌃ ⌥ ⇧ ⌘".into() } else { "⌃ ⌥ ⌘".into() },
                            is_warning: false,
                            monospace: true,
                        }).into(),
(UiRow::Picker {
                            id: "tap_action".into(),
                            label: "Quick Tap Action".into(),
                            value: tap_action,
                            segmented: false,
                            options: vec![
                                UiPickerOption { value: "escape".into(), label: "Escape (Esc)".into(), system_image: None },
                                UiPickerOption { value: "caps_lock".into(), label: "Caps Lock".into(), system_image: None },
                                UiPickerOption { value: "none".into(), label: "None".into(), system_image: None },
                            ],
                        }).into(),
(UiRow::IntField {
                            id: "tap_timeout_ms".into(),
                            label: "Tap Threshold (ms)".into(),
                            value: tap_timeout_ms,
                            default_value: 250,
                            min: 50,
                            max: 1000,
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
                let clamped = if id == "tap_timeout_ms" {
                    value.clamp(50, 1000)
                } else {
                    value
                };
                PluginActionResponse::single(HostEffect::SetField {
                    key: id,
                    value: json!(clamped),
                })
            }
            UiEvent::TriggerAction { id } => {
                PluginActionResponse::single(HostEffect::CapabilityAction { action: id })
            }
            UiEvent::ResetDefaults => PluginActionResponse::single(HostEffect::ResetDefaults),
            _ => PluginActionResponse::none(),
        }
    }
}

export_maitils_plugin!(SuperKeyPlugin);

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn renders_superkey_page_and_clamps_timeout() {
        let manifest = SuperKeyPlugin::manifest();
        assert_eq!(manifest.id, "kuranne/superkey");
        assert_eq!(manifest.plugin_api_version, PLUGIN_API_VERSION);

        let page = (SuperKeyPlugin).render_ui(&json!({
            "enabled": true,
            "include_shift": true,
            "has_accessibility": false
        }));
        assert_eq!(page.sections.len(), 3);

        let resp = (SuperKeyPlugin).handle_event(&json!({}), (UiEvent::SetInt {
                id: "tap_timeout_ms".into(),
                value: 5000,
            }).to_envelope());
        assert_eq!(
            resp.effects,
            vec![HostEffect::SetField {
                key: "tap_timeout_ms".into(),
                value: json!(1000)
            }.into()]
        );
    }
}
