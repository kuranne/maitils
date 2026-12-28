//! Pure-Rust `Music Hook` plugin declaring its native settings UI and event handlers.

use maitils_plugin_sdk::{
    export_maitils_plugin, platform_library_filename, resolve_locale, t, HostEffect, MaitilsPlugin,
    PluginActionResponse, PluginManifest, PluginPermission, UiEvent, UiPage, UiRow, UiSection,
    PLUGIN_API_VERSION,
};
use serde_json::{json, Value};

/// Pure-Rust implementation of the `Music Hook` Maitils plugin.
pub struct MusicHookPlugin;

fn ctx_bool(ctx: &Value, key: &str, default: bool) -> bool {
    ctx.get(key).and_then(Value::as_bool).unwrap_or(default)
}

fn ctx_str(ctx: &Value, key: &str, default: &str) -> String {
    ctx.get(key)
        .and_then(Value::as_str)
        .unwrap_or(default)
        .to_string()
}

fn ctx_f64(ctx: &Value, key: &str, default: f64) -> f64 {
    ctx.get(key).and_then(Value::as_f64).unwrap_or(default)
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

impl MaitilsPlugin for MusicHookPlugin {
    fn manifest() -> PluginManifest {
        PluginManifest {
            id: "music-hook".into(),
            name: "Music Hook".into(),
            category: "Media".into(),
            categories: vec!["Media".into(), "Automation".into()],
            version: env!("CARGO_PKG_VERSION").into(),
            plugin_api_version: PLUGIN_API_VERSION,
            summary: "Runs configurable links when whitelisted media apps or browser tabs play or pause.".into(),
            system_image: "music.note".into(),
            tint: "orange".into(),
            library: platform_library_filename("maitils_plugin_music_hook"),
            platforms: vec!["macos".into()],
            native_ui: Default::default(),
            permissions: vec![
                PluginPermission {
                    id: "media_remote".into(),
                    title: "Media Playback Events".into(),
                    reason: "Reads currently playing app and playback state via MediaRemoteAdapter to trigger configured links.".into(),
                },
                PluginPermission {
                    id: "automation".into(),
                    title: "Browser Tab URLs (Optional)".into(),
                    reason: "Reads the active browser tab domain only when a browser is added to your website whitelist.".into(),
                },
            ],
            app_extension: None,
        }
    }

    fn render_ui(ctx: &Value) -> UiPage {
        let loc = resolve_locale(ctx);
        let enabled = ctx_bool(ctx, "enabled", false);
        let is_playing = ctx_bool(ctx, "is_playing_now", false);
        let source = ctx_str(ctx, "current_source_label", "Idle");
        let stream_running = ctx_bool(ctx, "is_stream_running", false);
        let required_apps = ctx_str_vec(ctx, "required_running_apps");
        let active_watched = ctx_str_vec(ctx, "active_watched_apps");
        let last_note = ctx_str(ctx, "last_action_note", "Idle");
        let play_url = ctx_str(ctx, "play_url", "");
        let pause_url = ctx_str(ctx, "pause_url", "");
        let mut play_links = ctx_str_vec(ctx, "play_links");
        if play_links.is_empty() && !play_url.trim().is_empty() {
            play_links.push(play_url);
        }
        let mut pause_links = ctx_str_vec(ctx, "pause_links");
        if pause_links.is_empty() && !pause_url.trim().is_empty() {
            pause_links.push(pause_url);
        }
        let play_delay = ctx_f64(ctx, "play_delay", 3.0);
        let pause_delay = ctx_f64(ctx, "pause_delay", 3.0);
        let app_whitelist = ctx_str_vec(ctx, "app_whitelist");
        let website_whitelist = ctx_str_vec(ctx, "website_whitelist");
        let config_path = ctx_str(ctx, "config_path", "");
        let last_config_error = ctx
            .get("last_config_error")
            .and_then(Value::as_str)
            .filter(|s| s.contains("music-hook.toml"))
            .map(String::from);

        let (watched_value, watched_warning) = if required_apps.is_empty() {
            ("Any (Always)".to_string(), false)
        } else if !active_watched.is_empty() {
            (
                format!("Active ({}/{})", active_watched.len(), required_apps.len()),
                false,
            )
        } else {
            (format!("Waiting (0/{})", required_apps.len()), true)
        };

        let mut config_rows = vec![UiRow::CompactDetail {
            title: "music-hook.toml".into(),
            value: config_path,
            caption: "Edits on disk reload automatically.".into(),
            secondary_action_id: Some("reveal_config".into()),
            secondary_label: Some("Reveal".into()),
            primary_action_id: Some("open_config".into()),
            primary_label: Some("Open…".into()),
        }];
        if let Some(error) = last_config_error {
            config_rows.push(UiRow::ErrorCaption { text: error });
        }

        UiPage {
            title: "Music Hook".into(),
            subtitle: "Runs custom links when whitelisted music apps or browser tabs play or pause.".into(),
            system_image: "music.note".into(),
            tint: "orange".into(),
            help_text: "Listens to system media playback via MediaRemoteAdapter and opens any URL scheme (shortcuts://, https://, custom://). Add apps to Run Only When Running to prevent firing unless at least one watched app is open.".into(),
            enabled,
            sections: vec![
                UiSection {
                    title: Some("Status".into()),
                    info_text: None,
                    rows: vec![
                        UiRow::Status {
                            label: "Media State".into(),
                            value: format!("{} • {source}", if is_playing { "Playing" } else { "Paused" }),
                            is_warning: false,
                            monospace: false,
                        },
                        UiRow::Status {
                            label: "Adapter Stream".into(),
                            value: if stream_running { "Active".into() } else { "Stopped".into() },
                            is_warning: enabled && !stream_running,
                            monospace: false,
                        },
                        UiRow::Status {
                            label: "Watched Apps".into(),
                            value: watched_value,
                            is_warning: watched_warning,
                            monospace: false,
                        },
                        UiRow::Status {
                            label: "Last Event".into(),
                            value: last_note,
                            is_warning: false,
                            monospace: false,
                        },
                    ],
                },
                UiSection {
                    title: Some(t(loc, "Trigger Links", &[("th", "ลิงก์ที่จะเรียกใช้")]).into()),
                    info_text: Some(
                        t(
                            loc,
                            "Add one or more URLs per state to fire simultaneously. Append `| <sec>s` (e.g. `https://example.com | 2.5s`) to delay an individual link after the base Play/Pause delay.",
                            &[(
                                "th",
                                "เพิ่มได้หลายลิงก์ต่อสถานะเพื่อทำงานพร้อมกัน หรือต่อท้ายด้วย `| <วินาที>s` (เช่น `https://example.com | 2.5s`) เพื่อหน่วงเวลาเฉพาะลิงก์นั้นเพิ่มจาก delay หลัก",
                            )],
                        )
                        .into(),
                    ),
                    rows: vec![
                        UiRow::EditableList {
                            id: "play_links".into(),
                            empty_placeholder: t(
                                loc,
                                "No Play links configured",
                                &[("th", "ยังไม่มีลิงก์ตอน Play")],
                            )
                            .into(),
                            icon: "play.circle".into(),
                            add_prompt: "shortcuts://... or url | 2.5s".into(),
                            extra_action_id: Some("test_play".into()),
                            extra_action_label: Some(
                                t(loc, "Test Play", &[("th", "ทดสอบ Play")]).into(),
                            ),
                            items: play_links,
                        },
                        UiRow::EditableList {
                            id: "pause_links".into(),
                            empty_placeholder: t(
                                loc,
                                "No Pause links configured",
                                &[("th", "ยังไม่มีลิงก์ตอน Pause")],
                            )
                            .into(),
                            icon: "pause.circle".into(),
                            add_prompt: "shortcuts://... or url | 2.5s".into(),
                            extra_action_id: Some("test_pause".into()),
                            extra_action_label: Some(
                                t(loc, "Test Pause", &[("th", "ทดสอบ Pause")]).into(),
                            ),
                            items: pause_links,
                        },
                        UiRow::DoubleField {
                            id: "play_delay".into(),
                            label: t(loc, "Play Delay (sec)", &[("th", "หน่วงเวลา Play (วินาที)")]).into(),
                            value: play_delay,
                            default_value: 3.0,
                            min: 0.0,
                        },
                        UiRow::DoubleField {
                            id: "pause_delay".into(),
                            label: t(loc, "Pause Delay (sec)", &[("th", "หน่วงเวลา Pause (วินาที)")]).into(),
                            value: pause_delay,
                            default_value: 3.0,
                            min: 0.0,
                        },
                    ],
                },
                UiSection {
                    title: Some("Run Only When Running".into()),
                    info_text: Some("Trigger links only fire when at least one app in this watch list is currently running (bundle ID or app name). Leave empty to always run.".into()),
                    rows: vec![UiRow::EditableList {
                        id: "required_running_apps".into(),
                        empty_placeholder: "Always run (no watched apps)".into(),
                        icon: "eye".into(),
                        add_prompt: "e.g. app.example.target".into(),
                        extra_action_id: Some("pick_watch_app".into()),
                        extra_action_label: Some("Pick App…".into()),
                        items: required_apps,
                    }],
                },
                UiSection {
                    title: Some("Whitelisted Apps".into()),
                    info_text: Some("Matches either bundle identifiers or localized application names.".into()),
                    rows: vec![UiRow::EditableList {
                        id: "app_whitelist".into(),
                        empty_placeholder: "No apps whitelisted".into(),
                        icon: "app".into(),
                        add_prompt: "e.g. com.spotify.client".into(),
                        extra_action_id: Some("pick_whitelist_app".into()),
                        extra_action_label: Some("Pick App…".into()),
                        items: app_whitelist,
                    }],
                },
                UiSection {
                    title: Some("Whitelisted Websites".into()),
                    info_text: Some("Supported browsers: Safari, Safari TP, Chrome, Chrome Canary, Arc, Brave, Edge, Vivaldi, and Opera.".into()),
                    rows: vec![UiRow::EditableList {
                        id: "website_whitelist".into(),
                        empty_placeholder: "No websites whitelisted".into(),
                        icon: "globe".into(),
                        add_prompt: "e.g. youtube.com".into(),
                        extra_action_id: None,
                        extra_action_label: None,
                        items: website_whitelist,
                    }],
                },
                UiSection {
                    title: Some("Configuration".into()),
                    info_text: None,
                    rows: config_rows,
                },
            ],
        }
    }

    fn handle_event(_ctx: &Value, event: UiEvent) -> PluginActionResponse {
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
            UiEvent::SetInt { id, value } => PluginActionResponse::single(HostEffect::SetField {
                key: id,
                value: json!(value),
            }),
            UiEvent::SetDouble { id, value } => PluginActionResponse::single(HostEffect::SetField {
                key: id,
                value: json!(value.max(0.0)),
            }),
            UiEvent::AddListItem { id, value } => {
                PluginActionResponse::single(HostEffect::ListAdd { key: id, value })
            }
            UiEvent::RemoveListItem { id, value } => {
                PluginActionResponse::single(HostEffect::ListRemove { key: id, value })
            }
            UiEvent::TriggerAction { id } => {
                PluginActionResponse::single(HostEffect::CapabilityAction { action: id })
            }
            UiEvent::ResetDefaults => PluginActionResponse::single(HostEffect::ResetDefaults),
            UiEvent::SelectOverlayItem { .. }
            | UiEvent::TransformText { .. }
            | UiEvent::MeterUpdate { .. }
            | UiEvent::AgentSignal { .. }
            | UiEvent::SavePosition { .. } => PluginActionResponse::none(),
        }
    }
}

export_maitils_plugin!(MusicHookPlugin);

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn renders_music_hook_page_and_handles_events() {
        let manifest = MusicHookPlugin::manifest();
        assert_eq!(manifest.id, "music-hook");
        assert_eq!(manifest.name, "Music Hook");
        assert_eq!(manifest.resolved_categories(), vec!["Media", "Automation"]);
        assert_eq!(manifest.plugin_api_version, PLUGIN_API_VERSION);
        assert_eq!(manifest.permissions.len(), 2);

        let page = MusicHookPlugin::render_ui(&json!({
            "enabled": true,
            "is_playing_now": true,
            "current_source_label": "com.spotify.client",
            "play_links": ["https://example.com/a", "https://example.com/b | 2s"],
            "pause_url": "https://example.com/pause",
            "required_running_apps": ["app.example.target"],
            "active_watched_apps": []
        }));
        assert_eq!(page.title, "Music Hook");
        assert_eq!(page.sections.len(), 6);

        let has_play_list = page.sections[1].rows.iter().any(|r| match r {
            UiRow::EditableList { id, items, .. } if id == "play_links" => items.len() == 2,
            _ => false,
        });
        assert!(has_play_list);

        let has_pause_fallback = page.sections[1].rows.iter().any(|r| match r {
            UiRow::EditableList { id, items, .. } if id == "pause_links" => {
                items == &vec!["https://example.com/pause".to_string()]
            }
            _ => false,
        });
        assert!(has_pause_fallback);

        let add_resp = MusicHookPlugin::handle_event(
            &json!({}),
            UiEvent::AddListItem {
                id: "play_links".into(),
                value: "https://example.com/c | 1.5s".into(),
            },
        );
        assert_eq!(
            add_resp.effects,
            vec![HostEffect::ListAdd {
                key: "play_links".into(),
                value: "https://example.com/c | 1.5s".into(),
            }]
        );

        let resp = MusicHookPlugin::handle_event(
            &json!({}),
            UiEvent::TriggerAction {
                id: "test_play".into(),
            },
        );
        assert_eq!(
            resp.effects,
            vec![HostEffect::CapabilityAction {
                action: "test_play".into()
            }]
        );
    }
}
