//! Pure-Rust `Music Spotlight` plugin indexing active media playback and recent tracks
//! in macOS CoreSpotlight and exposing interactive AppIntents snippets (no OAuth required).

use std::collections::BTreeMap;

use maitils_plugin_sdk::{
    export_maitils_plugin, platform_library_filename, resolve_locale, t,
    AutomationActionContribution, AutomationParamKind, AutomationParamSpec, HostEffect,
    MaitilsPlugin, PluginActionResponse, PluginManifest, PluginPermission, UiActionButton,
    UiEvent, UiPage, UiPickerOption, UiRow, UiSection, UrlActionContribution, PLUGIN_API_VERSION,
};
use serde_json::{json, Value};

/// Default target media player bundle ID (configurable via TOML).
pub const DEFAULT_TARGET_APP_BUNDLE_ID: &str = "com.spotify.client";

/// Default target media player display name (configurable via TOML).
pub const DEFAULT_TARGET_APP_NAME: &str = "Spotify";

/// Default CoreSpotlight keywords for matching the live Now Playing item.
pub const DEFAULT_SPOTLIGHT_KEYWORDS: &[&str] = &["now playing", "spotify", "music", "เพลง"];

/// Pure-Rust implementation of the `Music Spotlight` Maitils plugin.
pub struct MusicSpotlightPlugin;

fn ctx_bool(ctx: &Value, key: &str, default: bool) -> bool {
    ctx.get(key).and_then(Value::as_bool).unwrap_or(default)
}

fn ctx_i64(ctx: &Value, key: &str, default: i64) -> i64 {
    ctx.get(key).and_then(Value::as_i64).unwrap_or(default)
}

fn ctx_str(ctx: &Value, key: &str, default: &str) -> String {
    ctx.get(key)
        .and_then(Value::as_str)
        .map(str::to_string)
        .unwrap_or_else(|| default.to_string())
}

fn ctx_str_vec(ctx: &Value, key: &str, defaults: &[&str]) -> Vec<String> {
    if let Some(arr) = ctx.get(key).and_then(Value::as_array) {
        return arr
            .iter()
            .filter_map(Value::as_str)
            .map(String::from)
            .collect();
    }
    defaults.iter().map(|s| (*s).to_string()).collect()
}

impl MaitilsPlugin for MusicSpotlightPlugin {
    fn create(_host: maitils_plugin_sdk::HostHandle) -> Self {
        Self
    }

    fn manifest() -> PluginManifest {
        PluginManifest {
            id: "kuranne/music-spotlight".into(),
            name: "Music Spotlight".into(),
            category: "Media".into(),
            categories: vec!["Media".into(), "Spotlight".into()],
            version: env!("CARGO_PKG_VERSION").into(),
            plugin_api_version: PLUGIN_API_VERSION,
            summary: "Shows live Spotify Now Playing, recent tracks, interactive Spotlight controls, and maitils://kuranne/music-spotlight/... URL controls (no OAuth).".into(),
            system_image: "magnifyingglass.circle".into(),
            tint: "green".into(),
            library: platform_library_filename("maitils_plugin_music_spotlight"),
            platforms: vec!["macos".into()],
            native_ui: Default::default(),
            permissions: vec![PluginPermission {
                id: "automation".into(),
                title: "Music Player Automation".into(),
                reason: "Reads current track metadata and runs playback commands via Apple Events when the target player is running (no OAuth or API keys).".into(),
            }],
            app_extension: None,
            contracts: vec![
                maitils_plugin_sdk::ContractEntry::url_action("kuranne/music-spotlight", UrlActionContribution {
                    action: "play".into(),
                    label: "Play Music".into(),
                    labels: BTreeMap::from([("th".into(), "เล่นเพลง".into())]),
                    arg_placeholder: None,
                    example: "maitils://kuranne/music-spotlight/play".into(),
                }),
                maitils_plugin_sdk::ContractEntry::url_action("kuranne/music-spotlight", UrlActionContribution {
                    action: "pause".into(),
                    label: "Pause Music".into(),
                    labels: BTreeMap::from([("th".into(), "หยุดเพลง".into())]),
                    arg_placeholder: None,
                    example: "maitils://kuranne/music-spotlight/pause".into(),
                }),
                maitils_plugin_sdk::ContractEntry::url_action("kuranne/music-spotlight", UrlActionContribution {
                    action: "toggle".into(),
                    label: "Toggle Play / Pause".into(),
                    labels: BTreeMap::from([("th".into(), "สลับเล่น / หยุด".into())]),
                    arg_placeholder: None,
                    example: "maitils://kuranne/music-spotlight/toggle".into(),
                }),
                maitils_plugin_sdk::ContractEntry::url_action("kuranne/music-spotlight", UrlActionContribution {
                    action: "next".into(),
                    label: "Next Track".into(),
                    labels: BTreeMap::from([("th".into(), "เพลงถัดไป".into())]),
                    arg_placeholder: None,
                    example: "maitils://kuranne/music-spotlight/next".into(),
                }),
                maitils_plugin_sdk::ContractEntry::url_action("kuranne/music-spotlight", UrlActionContribution {
                    action: "previous".into(),
                    label: "Previous Track".into(),
                    labels: BTreeMap::from([("th".into(), "เพลงก่อนหน้า".into())]),
                    arg_placeholder: None,
                    example: "maitils://kuranne/music-spotlight/previous".into(),
                }),
                maitils_plugin_sdk::ContractEntry::url_action("kuranne/music-spotlight", UrlActionContribution {
                    action: "volume".into(),
                    label: "Set Volume".into(),
                    labels: BTreeMap::from([("th".into(), "ปรับระดับเสียง".into())]),
                    arg_placeholder: Some("0-100".into()),
                    example: "maitils://kuranne/music-spotlight/volume/40".into(),
                }),
                maitils_plugin_sdk::ContractEntry::automation_action(AutomationActionContribution {
                    id: "kuranne/music-spotlight.play".into(),
                    action: "play".into(),
                    label: "Play Music".into(),
                    labels: BTreeMap::from([("th".into(), "เล่นเพลง".into())]),
                    system_image: "play.fill".into(),
                    params: Vec::new(),
                }),
                maitils_plugin_sdk::ContractEntry::automation_action(AutomationActionContribution {
                    id: "kuranne/music-spotlight.pause".into(),
                    action: "pause".into(),
                    label: "Pause Music".into(),
                    labels: BTreeMap::from([("th".into(), "หยุดเพลง".into())]),
                    system_image: "pause.fill".into(),
                    params: Vec::new(),
                }),
                maitils_plugin_sdk::ContractEntry::automation_action(AutomationActionContribution {
                    id: "kuranne/music-spotlight.toggle".into(),
                    action: "toggle".into(),
                    label: "Toggle Play / Pause".into(),
                    labels: BTreeMap::from([("th".into(), "สลับเล่น / หยุด".into())]),
                    system_image: "playpause.fill".into(),
                    params: Vec::new(),
                }),
                maitils_plugin_sdk::ContractEntry::automation_action(AutomationActionContribution {
                    id: "kuranne/music-spotlight.next".into(),
                    action: "next".into(),
                    label: "Next Track".into(),
                    labels: BTreeMap::from([("th".into(), "เพลงถัดไป".into())]),
                    system_image: "forward.fill".into(),
                    params: Vec::new(),
                }),
                maitils_plugin_sdk::ContractEntry::automation_action(AutomationActionContribution {
                    id: "kuranne/music-spotlight.previous".into(),
                    action: "previous".into(),
                    label: "Previous Track".into(),
                    labels: BTreeMap::from([("th".into(), "เพลงก่อนหน้า".into())]),
                    system_image: "backward.fill".into(),
                    params: Vec::new(),
                }),
                maitils_plugin_sdk::ContractEntry::automation_action(AutomationActionContribution {
                    id: "kuranne/music-spotlight.set_volume".into(),
                    action: "set_volume".into(),
                    label: "Set Player Volume".into(),
                    labels: BTreeMap::from([("th".into(), "ปรับระดับเสียงเพลง".into())]),
                    system_image: "speaker.wave.2.fill".into(),
                    params: vec![AutomationParamSpec {
                        key: "volume".into(),
                        label: "Volume (0-100)".into(),
                        labels: BTreeMap::from([("th".into(), "ระดับเสียง (0-100)".into())]),
                        kind: AutomationParamKind::Int,
                        required: true,
                        default_value: Some(json!(50)),
                        placeholder: Some("50".into()),
                        min: Some(0.0),
                        max: Some(100.0),
                        options: Vec::new(),
                        dynamic_source: None,
                    }],
                }),
            ],
        }
    }

    fn render_ui(&self, ctx: &Value) -> UiPage {
        let loc = resolve_locale(ctx);
        let enabled = ctx_bool(ctx, "enabled", true);
        let now_playing = ctx_str(ctx, "now_playing_label", t(loc, "Nothing playing", &[("th", "ไม่มีเพลงที่เล่นอยู่")]));
        let playback_state = ctx_str(ctx, "playback_state_label", t(loc, "Idle", &[("th", "ไม่ได้เล่น")]));
        let recent_count = ctx_str(ctx, "recent_count_label", "0");
        let is_warning = ctx_bool(ctx, "status_is_warning", false);

        let index_now_playing = ctx_bool(ctx, "index_now_playing", true);
        let index_recent_tracks = ctx_bool(ctx, "index_recent_tracks", true);
        let fetch_artwork = ctx_bool(ctx, "fetch_artwork", true);
        let max_recent_tracks = ctx_i64(ctx, "max_recent_tracks", 20);
        let now_playing_action = ctx_str(ctx, "now_playing_action", "open_app");

        let target_app_bundle_id =
            ctx_str(ctx, "target_app_bundle_id", DEFAULT_TARGET_APP_BUNDLE_ID);
        let target_app_name = ctx_str(ctx, "target_app_name", DEFAULT_TARGET_APP_NAME);
        let spotlight_keywords = ctx_str_vec(ctx, "spotlight_keywords", DEFAULT_SPOTLIGHT_KEYWORDS);
        let allow_url_triggers = ctx_bool(ctx, "allow_url_triggers", false);

        UiPage {
            title: "Music Spotlight".into(),
            subtitle: t(
                loc,
                "Preview now playing tracks and control Spotify directly from macOS Spotlight.",
                &[(
                    "th",
                    "ดูเพลงที่กำลังเล่นและควบคุม Spotify ได้โดยตรงจาก macOS Spotlight",
                )],
            )
            .into(),
            system_image: "magnifyingglass.circle".into(),
            tint: "green".into(),
            help_text: t(
                loc,
                "Event-driven via distributed playback notifications with zero OAuth and zero idle polling. Combines CoreSpotlight indexing with interactive AppIntents Spotlight snippets.",
                &[(
                    "th",
                    "ทำงานแบบ event-driven ผ่านการแจ้งเตือนการเล่นเพลงโดยไม่ต้องใช้ OAuth และไม่ poll ตอนว่าง ผสาน CoreSpotlight กับ AppIntents snippet ใน Spotlight",
                )],
            )
            .into(),
            enabled,
            sections: vec![
                UiSection {
                    title: Some(t(loc, "Status", &[("th", "สถานะ")]).into()),
                    info_text: None,
                    rows: vec![
(UiRow::Status {
                            label: t(loc, "Now Playing", &[("th", "กำลังเล่น")]).into(),
                            value: now_playing,
                            is_warning: false,
                            monospace: false,
                        }).into(),
(UiRow::Status {
                            label: t(loc, "Playback State", &[("th", "สถานะการเล่น")]).into(),
                            value: playback_state,
                            is_warning,
                            monospace: false,
                        }).into(),
(UiRow::Status {
                            label: t(loc, "Indexed Recent Tracks", &[("th", "เพลงล่าสุดใน Spotlight")]).into(),
                            value: recent_count,
                            is_warning: false,
                            monospace: false,
                        }).into(),
(UiRow::ActionBar {
                            leading: vec![UiActionButton {
                                id: "refresh_spotlight".into(),
                                label: t(loc, "Refresh Spotlight", &[("th", "รีเฟรช Spotlight")]).into(),
                                disabled: !enabled,
                            }],
                            trailing: vec![UiActionButton {
                                id: "clear_recent_tracks".into(),
                                label: t(loc, "Clear Recent History", &[("th", "ล้างประวัติเพลงล่าสุด")]).into(),
                                disabled: false,
                            }],
                        }).into(),
],
                },
                UiSection {
                    title: Some(t(loc, "Spotlight Indexing", &[("th", "การทำดัชนีใน Spotlight")]).into()),
                    info_text: Some(
                        t(
                            loc,
                            "Controls what Maitils indexes into CoreSpotlight and what happens when you press Return on the Now Playing item.",
                            &[(
                                "th",
                                "กำหนดข้อมูลที่จะแสดงใน CoreSpotlight และสิ่งที่จะเกิดขึ้นเมื่อกด Enter บนรายการ Now Playing",
                            )],
                        )
                        .into(),
                    ),
                    rows: vec![
(UiRow::Toggle {
                            id: "index_now_playing".into(),
                            label: t(loc, "Index Now Playing", &[("th", "แสดงเพลงที่กำลังเล่น")]).into(),
                            value: index_now_playing,
                            info_text: Some(
                                t(
                                    loc,
                                    "Keeps a live Now Playing entry searchable in Spotlight using your configured keywords.",
                                    &[(
                                        "th",
                                        "อัปเดตรายการ Now Playing ให้ค้นหาเจอใน Spotlight ตามคำค้นที่กำหนด",
                                    )],
                                )
                                .into(),
                            ),
                            path_preview: None,
                        }).into(),
(UiRow::Toggle {
                            id: "index_recent_tracks".into(),
                            label: t(loc, "Index Recent Tracks", &[("th", "บันทึกเพลงที่เพิ่งฟัง")]).into(),
                            value: index_recent_tracks,
                            info_text: Some(
                                t(
                                    loc,
                                    "Indexes recently played songs so you can search their title or artist in Spotlight and press Return to replay.",
                                    &[(
                                        "th",
                                        "เก็บเพลงที่เพิ่งฟังไว้ใน Spotlight เพื่อค้นหาชื่อเพลงหรือศิลปินแล้วกด Enter เล่นซ้ำได้ทันที",
                                    )],
                                )
                                .into(),
                            ),
                            path_preview: None,
                        }).into(),
(UiRow::Toggle {
                            id: "fetch_artwork".into(),
                            label: t(loc, "Fetch Album Artwork", &[("th", "โหลดปกอัลบั้ม")]).into(),
                            value: fetch_artwork,
                            info_text: Some(
                                t(
                                    loc,
                                    "Downloads album cover images into a bounded in-memory cache for Spotlight previews and snippets.",
                                    &[(
                                        "th",
                                        "ดาวน์โหลดภาพปกอัลบั้มเก็บแคชใน RAM แบบจำกัดขนาดสำหรับแสดงใน Spotlight",
                                    )],
                                )
                                .into(),
                            ),
                            path_preview: None,
                        }).into(),
(UiRow::IntField {
                            id: "max_recent_tracks".into(),
                            label: t(loc, "Max Recent Tracks", &[("th", "จำนวนเพลงล่าสุดสูงสุด")]).into(),
                            value: max_recent_tracks,
                            default_value: 20,
                            min: 5,
                            max: 100,
                        }).into(),
(UiRow::Picker {
                            id: "now_playing_action".into(),
                            label: t(loc, "On Now Playing Click", &[("th", "เมื่อกด Now Playing")]).into(),
                            value: now_playing_action,
                            segmented: false,
                            options: vec![
                                UiPickerOption {
                                    value: "open_app".into(),
                                    label: t(loc, "Open Player", &[("th", "เปิดแอพเล่นเพลง")]).into(),
                                    system_image: None,
                                },
                                UiPickerOption {
                                    value: "play_pause".into(),
                                    label: t(loc, "Play / Pause", &[("th", "เล่น / หยุด")]).into(),
                                    system_image: None,
                                },
                                UiPickerOption {
                                    value: "copy_link".into(),
                                    label: t(loc, "Copy Track Link", &[("th", "คัดลอกลิงก์เพลง")]).into(),
                                    system_image: None,
                                },
                            ],
                        }).into(),
],
                },
                UiSection {
                    title: Some(t(loc, "Player & Keywords", &[("th", "แอพเล่นเพลงและคำค้น")]).into()),
                    info_text: Some(
                        t(
                            loc,
                            "All target app identifiers and Spotlight search keywords are configurable here without hardcoding.",
                            &[(
                                "th",
                                "ตั้งค่า bundle ID ของแอพเล่นเพลงและคำค้น Spotlight ได้เองทั้งหมดโดยไม่ hardcode",
                            )],
                        )
                        .into(),
                    ),
                    rows: vec![
(UiRow::TextField {
                            id: "target_app_bundle_id".into(),
                            label: t(loc, "Target App Bundle ID", &[("th", "Bundle ID แอพเป้าหมาย")]).into(),
                            value: target_app_bundle_id,
                            placeholder: DEFAULT_TARGET_APP_BUNDLE_ID.into(),
                            action_id: None,
                            action_label: None,
                        }).into(),
(UiRow::TextField {
                            id: "target_app_name".into(),
                            label: t(loc, "Target App Name", &[("th", "ชื่อแอพเป้าหมาย")]).into(),
                            value: target_app_name,
                            placeholder: DEFAULT_TARGET_APP_NAME.into(),
                            action_id: None,
                            action_label: None,
                        }).into(),
(UiRow::EditableList {
                            id: "spotlight_keywords".into(),
                            empty_placeholder: t(
                                loc,
                                "Add keywords to find Now Playing in Spotlight",
                                &[("th", "เพิ่มคำค้นสำหรับหา Now Playing ใน Spotlight")],
                            )
                            .into(),
                            icon: "magnifyingglass".into(),
                            add_prompt: "e.g. now playing".into(),
                            extra_action_id: None,
                            extra_action_label: None,
                            ascii_only: false,
                            items: spotlight_keywords,
                        }).into(),
],
                },
                UiSection {
                    title: Some(t(loc, "URL Scheme", &[("th", "URL Scheme")]).into()),
                    info_text: Some(
                        t(
                            loc,
                            "Workspace Flow and URL Hook always control playback in-process. Enable this only if external apps should call maitils://kuranne/music-spotlight/play, pause, toggle, next, previous, or volume/<0-100> (maitils-dev:// on Dev).",
                            &[(
                                "th",
                                "Workspace Flow และ URL Hook สั่งคุมเพลงในแอปได้เสมอ เปิดตัวเลือกนี้เฉพาะเมื่อต้องการให้แอปภายนอกเรียก maitils://kuranne/music-spotlight/play, pause, toggle, next, previous หรือ volume/<0-100> (maitils-dev:// สำหรับ Dev)",
                            )],
                        )
                        .into(),
                    ),
                    rows: vec![
(UiRow::Toggle {
                        id: "allow_url_triggers".into(),
                        label: t(
                            loc,
                            "Allow External URL Scheme Triggers",
                            &[("th", "อนุญาตการสั่งผ่าน URL Scheme ภายนอก")],
                        )
                        .into(),
                        value: allow_url_triggers,
                        info_text: None,
                        path_preview: None,
                    }).into(),
],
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
            UiEvent::SetBool { id, value } => match id.as_str() {
                "index_now_playing"
                | "index_recent_tracks"
                | "fetch_artwork"
                | "allow_url_triggers" => PluginActionResponse::single(HostEffect::SetField {
                    key: id,
                    value: json!(value),
                }),
                _ => PluginActionResponse::none(),
            },
            UiEvent::SetInt { id, value } if id == "max_recent_tracks" => {
                PluginActionResponse::single(HostEffect::SetField {
                    key: id,
                    value: json!(value.clamp(5, 100)),
                })
            }
            UiEvent::SetString { id, value } => match id.as_str() {
                "now_playing_action" => {
                    let normalized = match value.as_str() {
                        "play_pause" => "play_pause",
                        "copy_link" => "copy_link",
                        _ => "open_app",
                    };
                    PluginActionResponse::single(HostEffect::SetField {
                        key: id,
                        value: json!(normalized),
                    })
                }
                "target_app_bundle_id" | "target_app_name" => {
                    PluginActionResponse::single(HostEffect::SetField {
                        key: id,
                        value: json!(value.trim()),
                    })
                }
                _ => PluginActionResponse::none(),
            },
            UiEvent::AddListItem { id, value } if id == "spotlight_keywords" => {
                let trimmed = value.trim();
                if trimmed.is_empty() {
                    PluginActionResponse::none()
                } else {
                    PluginActionResponse::single(HostEffect::ListAdd {
                        key: id,
                        value: trimmed.to_string(),
                    })
                }
            }
            UiEvent::RemoveListItem { id, value } if id == "spotlight_keywords" => {
                PluginActionResponse::single(HostEffect::ListRemove { key: id, value })
            }
            UiEvent::EditListItem {
                id,
                old_value,
                new_value,
            } if id == "spotlight_keywords" => {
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
            } if id == "spotlight_keywords" => PluginActionResponse::single(HostEffect::ListMove {
                key: id,
                from_index,
                to_index,
            }),
            UiEvent::TriggerAction { id } => match id.as_str() {
                "refresh_spotlight" | "clear_recent_tracks" => {
                    PluginActionResponse::single(HostEffect::CapabilityAction { action: id })
                }
                _ => PluginActionResponse::none(),
            },
            UiEvent::ResetDefaults => PluginActionResponse::single(HostEffect::ResetDefaults),
            _ => PluginActionResponse::none(),
        }
    }
}

export_maitils_plugin!(MusicSpotlightPlugin);

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn manifest_declares_multi_categories_and_automation_permission() {
        let manifest = MusicSpotlightPlugin::manifest();
        assert_eq!(manifest.id, "kuranne/music-spotlight");
        assert_eq!(manifest.name, "Music Spotlight");
        assert_eq!(manifest.resolved_categories(), vec!["Media", "Spotlight"]);
        assert_eq!(manifest.plugin_api_version, PLUGIN_API_VERSION);
        assert_eq!(manifest.permissions.len(), 1);
        assert_eq!(manifest.permissions[0].id, "automation");
    }

    #[test]
    fn renders_ui_and_clamps_events() {
        let page = (MusicSpotlightPlugin).render_ui(&json!({
            "enabled": true,
            "now_playing_label": "Song — Artist",
            "playback_state_label": "Playing",
            "recent_count_label": "4"
        }));
        assert_eq!(page.title, "Music Spotlight");
        assert_eq!(page.sections.len(), 4);

        let url_toggle = (MusicSpotlightPlugin).handle_event(&json!({}), (UiEvent::SetBool {
                id: "allow_url_triggers".into(),
                value: true,
            }).to_envelope());
        assert_eq!(
            url_toggle.effects,
            vec![HostEffect::SetField {
                key: "allow_url_triggers".into(),
                value: json!(true),
            }.into()]
        );

        let clamped = (MusicSpotlightPlugin).handle_event(&json!({}), (UiEvent::SetInt {
                id: "max_recent_tracks".into(),
                value: 999,
            }).to_envelope());
        assert_eq!(
            clamped.effects,
            vec![HostEffect::SetField {
                key: "max_recent_tracks".into(),
                value: json!(100),
            }.into()]
        );

        let action = (MusicSpotlightPlugin).handle_event(&json!({}), (UiEvent::TriggerAction {
                id: "refresh_spotlight".into(),
            }).to_envelope());
        assert_eq!(
            action.effects,
            vec![HostEffect::CapabilityAction {
                action: "refresh_spotlight".into(),
            }.into()]
        );
    }
}
