//! Pure-Rust `Keep Awake` plugin running entirely on generic host capabilities
//! (`GenericPureRustCapability`, `UiOverlayList`, `KeepAwake`, and generic TOML storage).

use maitils_plugin_sdk::{
    export_maitils_plugin, platform_library_filename, HostEffect, MaitilsPlugin,
    PluginActionResponse, PluginManifest, PluginPermission, UiActionButton, UiEvent,
    UiOverlayItem, UiOverlayList, UiPage, UiPickerOption, UiRow, UiSection, PLUGIN_API_VERSION,
};
use serde_json::{json, Value};

/// Pure-Rust implementation of the `Keep Awake` Maitils plugin.
pub struct KeepAwakePlugin;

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

fn duration_minutes_to_preset(minutes: i64) -> &'static str {
    match minutes {
        15 => "15",
        30 => "30",
        60 => "60",
        120 => "120",
        240 => "240",
        _ => "indefinite",
    }
}

fn keep_awake_effect(active: bool, minutes: i64, allow_display_sleep: bool) -> HostEffect {
    let opt_minutes = if minutes > 0 {
        Some(minutes as u64)
    } else {
        None
    };
    HostEffect::KeepAwake {
        active,
        minutes: opt_minutes,
        allow_display_sleep,
    }
}

fn build_quick_picker() -> UiOverlayList {
    UiOverlayList {
        title: "Keep Awake Duration".into(),
        placeholder: "Choose a duration…".into(),
        items: vec![
            UiOverlayItem {
                id: "indefinite".into(),
                title: "Indefinitely".into(),
                subtitle: Some("Stay awake until turned off manually".into()),
                badge: Some("∞".into()),
                system_image: Some("infinity".into()),
            },
            UiOverlayItem {
                id: "15".into(),
                title: "15 Minutes".into(),
                subtitle: Some("Quick focus or short download".into()),
                badge: Some("15m".into()),
                system_image: Some("timer".into()),
            },
            UiOverlayItem {
                id: "30".into(),
                title: "30 Minutes".into(),
                subtitle: Some("Presentation or meeting".into()),
                badge: Some("30m".into()),
                system_image: Some("timer".into()),
            },
            UiOverlayItem {
                id: "60".into(),
                title: "1 Hour".into(),
                subtitle: Some("Build, upload, or render task".into()),
                badge: Some("1h".into()),
                system_image: Some("clock".into()),
            },
            UiOverlayItem {
                id: "120".into(),
                title: "2 Hours".into(),
                subtitle: Some("Extended session".into()),
                badge: Some("2h".into()),
                system_image: Some("clock".into()),
            },
            UiOverlayItem {
                id: "240".into(),
                title: "4 Hours".into(),
                subtitle: Some("Long background job".into()),
                badge: Some("4h".into()),
                system_image: Some("clock".into()),
            },
            UiOverlayItem {
                id: "off".into(),
                title: "Turn Off".into(),
                subtitle: Some("Allow your Mac to sleep normally".into()),
                badge: Some("Off".into()),
                system_image: Some("moon.zzz".into()),
            },
        ],
    }
}

impl MaitilsPlugin for KeepAwakePlugin {
    fn manifest() -> PluginManifest {
        PluginManifest {
            id: "keep-awake".into(),
            name: "Keep Awake".into(),
            category: "System".into(),
            categories: vec!["System".into(), "Power".into()],
            version: env!("CARGO_PKG_VERSION").into(),
            plugin_api_version: PLUGIN_API_VERSION,
            summary: "Prevents your Mac from sleeping indefinitely or for a timed duration using native power assertions.".into(),
            system_image: "cup.and.saucer".into(),
            tint: "green".into(),
            library: platform_library_filename("maitils_plugin_keep_awake"),
            platforms: vec!["macos".into()],
            native_ui: Default::default(),
            permissions: vec![PluginPermission {
                id: "power_assertion".into(),
                title: "Prevent System Sleep".into(),
                reason: "Creates a macOS IOPMAssertion to keep your Mac awake until turned off or the timer expires.".into(),
            }],
            app_extension: None,
        }
    }

    fn render_ui(ctx: &Value) -> UiPage {
        let active = ctx_bool(ctx, "keep_awake_active", ctx_bool(ctx, "enabled", false));
        let status_summary = ctx_str(
            ctx,
            "keep_awake_status",
            if active { "Active · Indefinite" } else { "Inactive" },
        );
        let allow_display_sleep = ctx_bool(ctx, "allow_display_sleep", true);
        let duration_minutes = ctx_i64(ctx, "duration_minutes", 0).clamp(0, 1440);
        let duration_preset = ctx_str(
            ctx,
            "duration_preset",
            duration_minutes_to_preset(duration_minutes),
        );
        let config_path = ctx_str(ctx, "config_path", "");

        UiPage {
            title: "Keep Awake".into(),
            subtitle: "Prevents idle sleep using a lightweight macOS power assertion (zero polling).".into(),
            system_image: "cup.and.saucer".into(),
            tint: "green".into(),
            help_text: "Toggle on to keep your Mac awake immediately, or click Quick Duration… to choose a preset from the floating overlay picker. Use 0 minutes for indefinite mode.".into(),
            enabled: active,
            sections: vec![
                UiSection {
                    title: Some("Status".into()),
                    info_text: None,
                    rows: vec![
                        UiRow::Status {
                            label: "Power Assertion".into(),
                            value: status_summary,
                            is_warning: false,
                            monospace: false,
                        },
                        UiRow::ActionBar {
                            leading: vec![UiActionButton {
                                id: "open_quick_picker".into(),
                                label: "Quick Duration…".into(),
                                disabled: false,
                            }],
                            trailing: vec![UiActionButton {
                                id: "turn_off".into(),
                                label: "Turn Off".into(),
                                disabled: !active,
                            }],
                        },
                    ],
                },
                UiSection {
                    title: Some("Behavior".into()),
                    info_text: Some("Allow Display Sleep prevents system sleep while letting the screen dim and turn off to save battery.".into()),
                    rows: vec![
                        UiRow::Toggle {
                            id: "allow_display_sleep".into(),
                            label: "Allow Display Sleep".into(),
                            value: allow_display_sleep,
                            info_text: None,
                            path_preview: None,
                        },
                        UiRow::Picker {
                            id: "duration_preset".into(),
                            label: "Duration Preset".into(),
                            value: duration_preset,
                            segmented: false,
                            options: vec![
                                UiPickerOption { value: "indefinite".into(), label: "Indefinitely".into(), system_image: None },
                                UiPickerOption { value: "15".into(), label: "15 Minutes".into(), system_image: None },
                                UiPickerOption { value: "30".into(), label: "30 Minutes".into(), system_image: None },
                                UiPickerOption { value: "60".into(), label: "1 Hour".into(), system_image: None },
                                UiPickerOption { value: "120".into(), label: "2 Hours".into(), system_image: None },
                                UiPickerOption { value: "240".into(), label: "4 Hours".into(), system_image: None },
                            ],
                        },
                        UiRow::IntField {
                            id: "duration_minutes".into(),
                            label: "Custom Minutes (0 = ∞)".into(),
                            value: duration_minutes,
                            default_value: 0,
                            min: 0,
                            max: 1440,
                        },
                    ],
                },
                UiSection {
                    title: Some("Configuration".into()),
                    info_text: None,
                    rows: vec![UiRow::CompactDetail {
                        title: "keep-awake.toml".into(),
                        value: config_path,
                        caption: "Stored automatically via Maitils generic plugin storage.".into(),
                        secondary_action_id: Some("reveal_config".into()),
                        secondary_label: Some("Reveal".into()),
                        primary_action_id: Some("open_config".into()),
                        primary_label: Some("Open…".into()),
                    }],
                },
            ],
        }
    }

    fn handle_event(ctx: &Value, event: UiEvent) -> PluginActionResponse {
        let active = ctx_bool(ctx, "keep_awake_active", ctx_bool(ctx, "enabled", false));
        let minutes = ctx_i64(ctx, "duration_minutes", 0).clamp(0, 1440);
        let allow_display_sleep = ctx_bool(ctx, "allow_display_sleep", true);
        let config_path = ctx_str(ctx, "config_path", "");

        match event {
            UiEvent::SetEnabled { value } => PluginActionResponse {
                effects: vec![
                    HostEffect::SetField {
                        key: "enabled".into(),
                        value: json!(value),
                    },
                    keep_awake_effect(value, minutes, allow_display_sleep),
                ],
            },
            UiEvent::SetBool { id, value } if id == "allow_display_sleep" => PluginActionResponse {
                effects: vec![
                    HostEffect::SetField {
                        key: id,
                        value: json!(value),
                    },
                    keep_awake_effect(active, minutes, value),
                ],
            },
            UiEvent::SetString { id, value } if id == "duration_preset" => {
                let next_minutes = value.parse::<i64>().unwrap_or(0).clamp(0, 1440);
                PluginActionResponse {
                    effects: vec![
                        HostEffect::SetField {
                            key: "duration_preset".into(),
                            value: json!(value),
                        },
                        HostEffect::SetField {
                            key: "duration_minutes".into(),
                            value: json!(next_minutes),
                        },
                        keep_awake_effect(active, next_minutes, allow_display_sleep),
                    ],
                }
            }
            UiEvent::SetInt { id, value } if id == "duration_minutes" => {
                let clamped = value.clamp(0, 1440);
                let preset = duration_minutes_to_preset(clamped);
                PluginActionResponse {
                    effects: vec![
                        HostEffect::SetField {
                            key: "duration_minutes".into(),
                            value: json!(clamped),
                        },
                        HostEffect::SetField {
                            key: "duration_preset".into(),
                            value: json!(preset),
                        },
                        keep_awake_effect(active, clamped, allow_display_sleep),
                    ],
                }
            }
            UiEvent::TriggerAction { id } => match id.as_str() {
                "open_quick_picker" => PluginActionResponse::single(HostEffect::ShowOverlayList {
                    list: build_quick_picker(),
                }),
                "turn_off" => PluginActionResponse {
                    effects: vec![
                        HostEffect::SetField {
                            key: "enabled".into(),
                            value: json!(false),
                        },
                        keep_awake_effect(false, minutes, allow_display_sleep),
                    ],
                },
                "reveal_config" if !config_path.is_empty() => {
                    PluginActionResponse::single(HostEffect::RevealPath { path: config_path })
                }
                "open_config" if !config_path.is_empty() => {
                    PluginActionResponse::single(HostEffect::OpenPath { path: config_path })
                }
                _ => PluginActionResponse::none(),
            },
            UiEvent::SelectOverlayItem { id } => {
                if id == "off" {
                    PluginActionResponse {
                        effects: vec![
                            HostEffect::SetField {
                                key: "enabled".into(),
                                value: json!(false),
                            },
                            keep_awake_effect(false, minutes, allow_display_sleep),
                        ],
                    }
                } else {
                    let next_minutes = id.parse::<i64>().unwrap_or(0).clamp(0, 1440);
                    let preset = duration_minutes_to_preset(next_minutes);
                    PluginActionResponse {
                        effects: vec![
                            HostEffect::SetField {
                                key: "enabled".into(),
                                value: json!(true),
                            },
                            HostEffect::SetField {
                                key: "duration_minutes".into(),
                                value: json!(next_minutes),
                            },
                            HostEffect::SetField {
                                key: "duration_preset".into(),
                                value: json!(preset),
                            },
                            keep_awake_effect(true, next_minutes, allow_display_sleep),
                        ],
                    }
                }
            }
            UiEvent::ResetDefaults => PluginActionResponse {
                effects: vec![
                    HostEffect::ResetDefaults,
                    keep_awake_effect(false, 0, true),
                ],
            },
            _ => PluginActionResponse::none(),
        }
    }
}

export_maitils_plugin!(KeepAwakePlugin);

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn renders_keep_awake_ui_and_emits_overlay_and_assertion_effects() {
        let manifest = KeepAwakePlugin::manifest();
        assert_eq!(manifest.id, "keep-awake");
        assert_eq!(manifest.category, "System");
        assert_eq!(manifest.resolved_categories(), vec!["System", "Power"]);
        assert_eq!(manifest.plugin_api_version, PLUGIN_API_VERSION);

        let page = KeepAwakePlugin::render_ui(&json!({
            "keep_awake_active": true,
            "keep_awake_status": "Active · 30 min left",
            "duration_minutes": 30
        }));
        assert!(page.enabled);
        assert_eq!(page.sections.len(), 3);

        let picker_resp = KeepAwakePlugin::handle_event(
            &json!({}),
            UiEvent::TriggerAction {
                id: "open_quick_picker".into(),
            },
        );
        assert!(matches!(
            picker_resp.effects.first(),
            Some(HostEffect::ShowOverlayList { list }) if list.items.len() == 7
        ));

        let pick_resp = KeepAwakePlugin::handle_event(
            &json!({ "allow_display_sleep": false }),
            UiEvent::SelectOverlayItem { id: "60".into() },
        );
        assert!(pick_resp.effects.contains(&HostEffect::KeepAwake {
            active: true,
            minutes: Some(60),
            allow_display_sleep: false,
        }));
    }
}
