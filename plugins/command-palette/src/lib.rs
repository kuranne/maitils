//! Pure-Rust `Command Palette` plugin (`kuranne/command-palette`, `v0.1.0`, ABI v5).
//!
//! Host-agnostic fuzzy ranking, exponential-decay frecency, math expression evaluator,
//! unit converter, and Open Capability-ID RPC router driving the unified Command Palette.

pub mod calc;
pub mod frecency;
pub mod fuzzy;

use std::collections::BTreeMap;

use maitils_plugin_sdk::{
    export_maitils_plugin, platform_library_filename, resolve_locale, t,
    AutomationActionContribution, ContractEntry, HostEffect, HostEffectEnvelope, MaitilsPlugin,
    PluginActionResponse, PluginManifest, ServiceContribution, ServiceRole, UiActionButton,
    UiEvent, UiEventEnvelope, UiPage, UiPickerOption, UiRow, UiSection, UrlActionContribution,
    PLUGIN_API_VERSION,
};
use serde::Deserialize;
use serde_json::{json, Value};

/// Open Capability-ID event kinds handled by `CommandPalettePlugin`.
pub mod custom_events {
    pub const RANK: &str = "kuranne.palette.rank/1";
    pub const EVAL_CALC: &str = "kuranne.palette.eval_calc/1";
    pub const RECORD_USE: &str = "kuranne.palette.record_use/1";
}

/// Open Capability-ID effect kinds returned by `CommandPalettePlugin`.
pub mod custom_effects {
    pub const RANK_RESULT: &str = "kuranne.palette.rank_result/1";
    pub const CALC_RESULT: &str = "kuranne.palette.calc_result/1";
    pub const FRECENCY_RESULT: &str = "kuranne.palette.frecency_result/1";
}

/// Pure-Rust implementation of the `Command Palette` Maitils plugin.
pub struct CommandPalettePlugin;

fn ctx_bool(ctx: &Value, key: &str, default: bool) -> bool {
    ctx.get(key).and_then(Value::as_bool).unwrap_or(default)
}

fn ctx_i64(ctx: &Value, key: &str, default: i64) -> i64 {
    ctx.get(key).and_then(Value::as_i64).unwrap_or(default)
}

fn ctx_str<'a>(ctx: &'a Value, key: &str, default: &'a str) -> &'a str {
    ctx.get(key).and_then(Value::as_str).unwrap_or(default)
}

#[derive(Deserialize)]
struct EvalCalcPayload {
    query: String,
}

#[derive(Deserialize)]
struct RecordUsePayload {
    #[serde(default)]
    entries: Vec<frecency::FrecencyEntry>,
    item_id: String,
    now_epoch_secs: u64,
}

impl MaitilsPlugin for CommandPalettePlugin {
    fn create(_host: maitils_plugin_sdk::HostHandle) -> Self {
        Self
    }

    fn manifest() -> PluginManifest {
        PluginManifest {
            id: "kuranne/command-palette".into(),
            name: "Command Palette".into(),
            category: "Productivity".into(),
            categories: vec!["Productivity".into(), "Utilities".into(), "System".into()],
            version: env!("CARGO_PKG_VERSION").into(),
            plugin_api_version: PLUGIN_API_VERSION,
            summary: "Unified Liquid Glass command palette (⌥Space) with fuzzy search, frecency, PluginBus actions, app launcher, host controls, and inline calculator.".into(),
            system_image: "command.square.fill".into(),
            tint: "blue".into(),
            library: platform_library_filename("maitils_plugin_command_palette"),
            platforms: vec!["macos".into()],
            native_ui: Default::default(),
            permissions: vec![],
            app_extension: None,
            contracts: vec![
                ContractEntry::service(
                    "kuranne/command-palette",
                    ServiceContribution {
                        capability: "palette.command".into(),
                        role: ServiceRole::Provider,
                        actions: vec!["is_available".into(), "open".into(), "toggle".into()],
                    },
                ),
                ContractEntry::automation_action(AutomationActionContribution {
                    id: "kuranne/command-palette.open_palette".into(),
                    action: "open_palette".into(),
                    label: "Open Command Palette".into(),
                    labels: BTreeMap::from([("th".into(), "เปิด Command Palette".into())]),
                    system_image: "command.square.fill".into(),
                    params: Vec::new(),
                }),
                ContractEntry::url_action(
                    "kuranne/command-palette",
                    UrlActionContribution {
                        action: "open".into(),
                        label: "Open Command Palette".into(),
                        labels: BTreeMap::from([("th".into(), "เปิด Command Palette".into())]),
                        arg_placeholder: None,
                        example: "maitils://kuranne/command-palette/open".into(),
                    },
                ),
                ContractEntry::url_action(
                    "kuranne/command-palette",
                    UrlActionContribution {
                        action: "toggle".into(),
                        label: "Toggle Command Palette".into(),
                        labels: BTreeMap::from([("th".into(), "เปิด/ปิด Command Palette".into())]),
                        arg_placeholder: None,
                        example: "maitils://kuranne/command-palette/toggle".into(),
                    },
                ),
                ContractEntry::url_action(
                    "kuranne/command-palette",
                    UrlActionContribution {
                        action: "search".into(),
                        label: "Open Command Palette with a query".into(),
                        labels: BTreeMap::from([("th".into(), "เปิด Command Palette พร้อมคำค้นหา".into())]),
                        arg_placeholder: Some("workspace".into()),
                        example: "maitils://kuranne/command-palette/search/workspace".into(),
                    },
                ),
            ],
        }
    }

    fn render_ui(&self, ctx: &Value) -> UiPage {
        let loc = resolve_locale(ctx);
        let enabled = ctx_bool(ctx, "enabled", false);
        let show_apps = ctx_bool(ctx, "show_apps", true);
        let show_plugin_actions = ctx_bool(ctx, "show_plugin_actions", true);
        let show_host_commands = ctx_bool(ctx, "show_host_commands", true);
        let show_calculator = ctx_bool(ctx, "show_calculator", true);
        let max_results = ctx_i64(ctx, "max_results", 12).clamp(5, 30);
        let allow_url = ctx_bool(ctx, "allow_url_triggers", false);
        let presentation_mode = match ctx_str(ctx, "presentation_mode", "glass_stage") {
            "desktop_curtain" => "desktop_curtain",
            _ => "glass_stage",
        };
        let allow_curtain_external = ctx_bool(ctx, "allow_curtain_on_external_displays", false);
        let pin_widgets_visible = ctx_bool(ctx, "pin_widgets_visible", false);
        let has_screen_recording = ctx_bool(ctx, "has_screen_recording", false);
        let hidden_widget_count = ctx_i64(ctx, "hidden_widget_count", 0);
        let has_custom_widget_layout = ctx_bool(ctx, "has_custom_widget_layout", false);
        let indexed_count = ctx_i64(ctx, "indexed_count", 0);
        let frecency_count = ctx_i64(ctx, "frecency_count", 0);
        let config_path = ctx_str(ctx, "config_path", "");

        let mut appearance_rows = vec![
            UiRow::Picker {
                id: "presentation_mode".into(),
                label: t(loc, "Presentation Mode", &[("th", "รูปแบบการแสดงผล")]).into(),
                value: presentation_mode.into(),
                segmented: false,
                options: vec![
                    UiPickerOption {
                        value: "glass_stage".into(),
                        label: t(
                            loc,
                            "Glass Stage (Floating)",
                            &[("th", "Glass Stage (หน้าต่างลอย)")],
                        )
                        .into(),
                        system_image: Some("macwindow".into()),
                    },
                    UiPickerOption {
                        value: "desktop_curtain".into(),
                        label: t(
                            loc,
                            "Desktop Curtain (2× Notch Pull-Down)",
                            &[("th", "Desktop Curtain (ดึงหน้าจอลง 2× Notch)")],
                        )
                        .into(),
                        system_image: Some("rectangle.topthird.inset.filled".into()),
                    },
                ],
            }
            .into(),
            UiRow::Toggle {
                id: "pin_widgets_visible".into(),
                label: t(
                    loc,
                    "Keep Widget Strip Visible While Typing",
                    &[("th", "แสดงแถบ Widget ค้างไว้ขณะพิมพ์ค้นหา")],
                )
                .into(),
                value: pin_widgets_visible,
                info_text: None,
                path_preview: None,
            }
            .into(),
        ];

        if presentation_mode == "desktop_curtain" {
            if has_screen_recording {
                appearance_rows.push(
                    UiRow::Status {
                        label: t(loc, "Screen Recording", &[("th", "สิทธิ์บันทึกหน้าจอ")]).into(),
                        value: t(
                            loc,
                            "Granted — Full 2× Notch Pull-Down active",
                            &[("th", "อนุญาตแล้ว — โหมดดึงหน้าจอลงเต็มรูปแบบพร้อมใช้")],
                        )
                        .into(),
                        is_warning: false,
                        monospace: false,
                    }
                    .into(),
                );
            } else {
                appearance_rows.push(
                    UiRow::StatusWithActions {
                        label: t(loc, "Screen Recording", &[("th", "สิทธิ์บันทึกหน้าจอ")]).into(),
                        value: t(
                            loc,
                            "Using Top Bezel Curtain — grant Screen Recording for live Desktop pull-down",
                            &[(
                                "th",
                                "ใช้แถบ Top Bezel ชั่วคราว — อนุญาตบันทึกหน้าจอเพื่อดึงภาพ Desktop ลงจริง",
                            )],
                        )
                        .into(),
                        is_warning: true,
                        actions: vec![
                            UiActionButton {
                                id: "request_screen_recording".into(),
                                label: t(loc, "Grant Access", &[("th", "ขอสิทธิ์")]).into(),
                                disabled: false,
                            },
                            UiActionButton {
                                id: "open_screen_recording_settings".into(),
                                label: t(loc, "Open Settings…", &[("th", "เปิดการตั้งค่า…")]).into(),
                                disabled: false,
                            },
                        ],
                    }
                    .into(),
                );
            }
            appearance_rows.push(
                UiRow::Toggle {
                    id: "allow_curtain_on_external_displays".into(),
                    label: t(
                        loc,
                        "Allow Curtain on Non-Notch / External Displays",
                        &[("th", "อนุญาต Curtain บนจอนอก / จอที่ไม่มี Notch")],
                    )
                    .into(),
                    value: allow_curtain_external,
                    info_text: None,
                    path_preview: None,
                }
                .into(),
            );
        }

        appearance_rows.push(
            UiRow::ActionBar {
                leading: vec![],
                trailing: vec![UiActionButton {
                    id: "reset_widgets".into(),
                    label: t(loc, "Reset Widget Layout", &[("th", "รีเซ็ตตำแหน่ง Widget")]).into(),
                    disabled: hidden_widget_count == 0 && !has_custom_widget_layout,
                }],
            }
            .into(),
        );

        UiPage {
            title: "Command Palette".into(),
            subtitle: t(
                loc,
                "Unified Liquid Glass launcher for all Maitils plugins, installed apps, host controls, and quick math.",
                &[(
                    "th",
                    "ศูนย์กลางสั่งงานทุกปลั๊กอินใน Maitils แอปบนเครื่อง คำสั่ง Host และเครื่องคิดเลขด่วน",
                )],
            )
            .into(),
            system_image: "command.square.fill".into(),
            tint: "blue".into(),
            help_text: t(
                loc,
                "Press ⌥Space to open. Prefixes: '@' apps, ':' plugin actions, '>' app menus, 'cb ' clipboard, '=' calculator. Hold ⌘ to remove or add widgets and drag any widget to another grid slot. Press Tab for inline arguments and ⌘K for secondary actions.",
                &[(
                    "th",
                    "กด ⌥Space เพื่อเปิด ใช้ '@' แอป, ':' คำสั่งปลั๊กอิน, '>' เมนูแอป, 'cb ' คลิปบอร์ด, '=' คิดเลข กด ⌘ ค้างเพื่อลบ/เพิ่ม Widget และลากย้ายช่องได้ กด Tab กรอกพารามิเตอร์ และ ⌘K ดูคำสั่งเพิ่มเติม",
                )],
            )
            .into(),
            enabled,
            sections: vec![
                UiSection {
                    title: Some(t(loc, "Status & Actions", &[("th", "สถานะและการทำงาน")]).into()),
                    info_text: None,
                    rows: vec![
                        UiRow::Status {
                            label: t(loc, "Indexed Commands", &[("th", "คำสั่งในดัชนี")]).into(),
                            value: format!("{indexed_count} items · {frecency_count} learned"),
                            is_warning: false,
                            monospace: false,
                        }
                        .into(),
                        UiRow::ActionBar {
                            leading: vec![
                                UiActionButton {
                                    id: "open_palette".into(),
                                    label: t(loc, "Open Command Palette…", &[("th", "เปิด Command Palette…")]).into(),
                                    disabled: !enabled,
                                },
                                UiActionButton {
                                    id: "rebuild_index".into(),
                                    label: t(loc, "Rebuild Index", &[("th", "รีเฟรชดัชนี")]).into(),
                                    disabled: !enabled,
                                },
                            ],
                            trailing: vec![UiActionButton {
                                id: "clear_frecency".into(),
                                label: t(loc, "Clear History", &[("th", "ล้างประวัติ")]).into(),
                                disabled: frecency_count == 0,
                            }],
                        }
                        .into(),
                    ],
                },
                UiSection {
                    title: Some(t(loc, "Appearance & Widgets", &[("th", "รูปแบบและ Widget")]).into()),
                    info_text: Some(
                        t(
                            loc,
                            "Desktop Curtain pulls the active display down by 2× notch height on MacBooks and falls back to Glass Stage on non-notch external displays unless enabled above.",
                            &[(
                                "th",
                                "Desktop Curtain จะดึงหน้าจอลง 2× ความสูง Notch บน MacBook และสลับกลับเป็น Glass Stage บนจอนอกที่ไม่มี Notch โดยอัตโนมัติ",
                            )],
                        )
                        .into(),
                    ),
                    rows: appearance_rows,
                },
                UiSection {
                    title: Some(t(loc, "Search Sources", &[("th", "แหล่งข้อมูลค้นหา")]).into()),
                    info_text: Some(
                        t(
                            loc,
                            "All installed PluginBus automation actions and dynamic options are discovered automatically without hardcoding.",
                            &[(
                                "th",
                                "คำสั่งและตัวเลือกจาก PluginBus ของทุกปลั๊กอินที่ติดตั้งจะถูกดึงมาแสดงโดยอัตโนมัติ",
                            )],
                        )
                        .into(),
                    ),
                    rows: vec![
                        UiRow::Toggle {
                            id: "show_plugin_actions".into(),
                            label: t(
                                loc,
                                "PluginBus Actions & Dynamic Items",
                                &[("th", "คำสั่งปลั๊กอินและตัวเลือกแบบสด (PluginBus)")],
                            )
                            .into(),
                            value: show_plugin_actions,
                            info_text: None,
                            path_preview: None,
                        }
                        .into(),
                        UiRow::Toggle {
                            id: "show_host_commands".into(),
                            label: t(
                                loc,
                                "Maitils Host & Plugin Controls",
                                &[("th", "คำสั่งควบคุม Host และปลั๊กอิน")],
                            )
                            .into(),
                            value: show_host_commands,
                            info_text: None,
                            path_preview: None,
                        }
                        .into(),
                        UiRow::Toggle {
                            id: "show_apps".into(),
                            label: t(
                                loc,
                                "Installed macOS Applications",
                                &[("th", "แอป macOS ที่ติดตั้งไว้")],
                            )
                            .into(),
                            value: show_apps,
                            info_text: None,
                            path_preview: None,
                        }
                        .into(),
                        UiRow::Toggle {
                            id: "show_calculator".into(),
                            label: t(
                                loc,
                                "Quick Calculator & Unit Converter",
                                &[("th", "เครื่องคิดเลขและแปลงหน่วยด่วน")],
                            )
                            .into(),
                            value: show_calculator,
                            info_text: None,
                            path_preview: None,
                        }
                        .into(),
                        UiRow::IntField {
                            id: "max_results".into(),
                            label: t(loc, "Maximum Results", &[("th", "จำนวนผลลัพธ์สูงสุด")]).into(),
                            value: max_results,
                            default_value: 12,
                            min: 5,
                            max: 30,
                        }
                        .into(),
                    ],
                },
                UiSection {
                    title: Some(t(loc, "Integrations & Config", &[("th", "การเชื่อมต่อและไฟล์ตั้งค่า")]).into()),
                    info_text: None,
                    rows: vec![
                        UiRow::Toggle {
                            id: "allow_url_triggers".into(),
                            label: t(
                                loc,
                                "Allow External URL Triggers",
                                &[("th", "อนุญาตคำสั่งจาก URL ภายนอก")],
                            )
                            .into(),
                            value: allow_url,
                            info_text: None,
                            path_preview: None,
                        }
                        .into(),
                        UiRow::CompactDetail {
                            title: t(loc, "Configuration File", &[("th", "ไฟล์ตั้งค่า")]).into(),
                            value: config_path.to_string(),
                            caption: t(
                                loc,
                                "Settings sync live with TOML. Customize ⌥Space in the Shortcuts tab.",
                                &[("th", "การตั้งค่าซิงค์กับไฟล์ TOML ทันที และปรับคีย์ลัด ⌥Space ได้ที่แท็บ Shortcuts")],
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

    fn handle_event(&mut self, _ctx: &Value, envelope: UiEventEnvelope) -> PluginActionResponse {
        match envelope.kind.as_str() {
            custom_events::RANK => {
                let Ok(input) = serde_json::from_value::<fuzzy::RankInput>(envelope.payload) else {
                    return PluginActionResponse::single(HostEffectEnvelope::custom(
                        custom_effects::RANK_RESULT,
                        json!({ "ok": false, "prefix": "all", "items": [] }),
                    ));
                };
                let (prefix, items) = fuzzy::rank_items(&input);
                return PluginActionResponse::single(HostEffectEnvelope::custom(
                    custom_effects::RANK_RESULT,
                    json!({ "ok": true, "prefix": prefix, "items": items }),
                ));
            }
            custom_events::EVAL_CALC => {
                let Ok(payload) = serde_json::from_value::<EvalCalcPayload>(envelope.payload) else {
                    return PluginActionResponse::single(HostEffectEnvelope::custom(
                        custom_effects::CALC_RESULT,
                        json!({ "ok": false, "result": Value::Null }),
                    ));
                };
                let result = calc::evaluate_query(&payload.query);
                return PluginActionResponse::single(HostEffectEnvelope::custom(
                    custom_effects::CALC_RESULT,
                    json!({ "ok": true, "result": result }),
                ));
            }
            custom_events::RECORD_USE => {
                let Ok(payload) = serde_json::from_value::<RecordUsePayload>(envelope.payload) else {
                    return PluginActionResponse::single(HostEffectEnvelope::custom(
                        custom_effects::FRECENCY_RESULT,
                        json!({ "ok": false, "entries": [] }),
                    ));
                };
                let updated = frecency::record_use(
                    payload.entries,
                    &payload.item_id,
                    payload.now_epoch_secs,
                );
                return PluginActionResponse::single(HostEffectEnvelope::custom(
                    custom_effects::FRECENCY_RESULT,
                    json!({ "ok": true, "entries": updated }),
                ));
            }
            _ => {}
        }

        let Some(event) = envelope.as_standard_event() else {
            return PluginActionResponse::none();
        };
        match event {
            UiEvent::SetEnabled { value } => PluginActionResponse::single(HostEffect::SetField {
                key: "enabled".into(),
                value: json!(value),
            }),
            UiEvent::SetBool { id, value } => match id.as_str() {
                "show_apps"
                | "show_plugin_actions"
                | "show_host_commands"
                | "show_calculator"
                | "allow_url_triggers"
                | "allow_curtain_on_external_displays"
                | "pin_widgets_visible" => PluginActionResponse::single(HostEffect::SetField {
                    key: id,
                    value: json!(value),
                }),
                _ => PluginActionResponse::none(),
            },
            UiEvent::SetString { id, value } if id == "presentation_mode" => {
                let normalized = match value.as_str() {
                    "desktop_curtain" => "desktop_curtain",
                    _ => "glass_stage",
                };
                PluginActionResponse::single(HostEffect::SetField {
                    key: id,
                    value: json!(normalized),
                })
            }
            UiEvent::SetInt { id, value } if id == "max_results" => {
                PluginActionResponse::single(HostEffect::SetField {
                    key: id,
                    value: json!(value.clamp(5, 30)),
                })
            }
            UiEvent::TriggerAction { id } => match id.as_str() {
                "open_palette"
                | "rebuild_index"
                | "clear_frecency"
                | "reveal_config"
                | "open_config"
                | "request_screen_recording"
                | "open_screen_recording_settings"
                | "reset_widgets" => {
                    PluginActionResponse::single(HostEffect::CapabilityAction { action: id })
                }
                _ => PluginActionResponse::none(),
            },
            UiEvent::ResetDefaults => PluginActionResponse::single(HostEffect::ResetDefaults),
            _ => PluginActionResponse::none(),
        }
    }
}

export_maitils_plugin!(CommandPalettePlugin);

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn calc_evaluates_math_and_unit_conversions_safely() {
        let m = calc::evaluate_query("= 1920 * 1080").unwrap();
        assert_eq!(m.formatted, "2073600");

        let implicit = calc::evaluate_query("(10 + 5) * 2").unwrap();
        assert_eq!(implicit.formatted, "30");

        let data = calc::evaluate_query("256 MB to GB").unwrap();
        assert_eq!(data.formatted, "0.256 GB");

        let bin = calc::evaluate_query("1 GiB to MiB").unwrap();
        assert_eq!(bin.formatted, "1024 MiB");

        let temp = calc::evaluate_query("100 C to F").unwrap();
        assert_eq!(temp.formatted, "212 °F");

        assert!(calc::evaluate_query("1 / 0").is_none());
        assert!(calc::evaluate_query("workspace coding").is_none());
        assert!(calc::evaluate_query("2026-12-31").is_none());
    }

    #[test]
    fn fuzzy_ranks_acronyms_prefixes_and_frecency() {
        let candidates = vec![
            fuzzy::RankCandidate {
                id: "ws:coding".into(),
                title: "Switch Workspace: Coding".into(),
                subtitle: "Workspace Flow".into(),
                keywords: "dev ide".into(),
                category: "dynamic_plugin_action".into(),
            },
            fuzzy::RankCandidate {
                id: "app:safari".into(),
                title: "Safari".into(),
                subtitle: "/Applications/Safari.app".into(),
                keywords: "browser".into(),
                category: "app".into(),
            },
            fuzzy::RankCandidate {
                id: "app:spotify".into(),
                title: "Spotify".into(),
                subtitle: "/Applications/Spotify.app".into(),
                keywords: "music".into(),
                category: "app".into(),
            },
        ];

        let (prefix, ranked) = fuzzy::rank_items(&fuzzy::RankInput {
            query: "sw cod".into(),
            candidates: candidates.clone(),
            frecency: vec![],
            now_epoch_secs: 1000,
            max_results: 10,
        });
        assert_eq!(prefix, fuzzy::QueryPrefix::All);
        assert_eq!(ranked.first().map(|r| r.id.as_str()), Some("ws:coding"));

        let (app_prefix, app_only) = fuzzy::rank_items(&fuzzy::RankInput {
            query: "@s".into(),
            candidates: candidates.clone(),
            frecency: vec![],
            now_epoch_secs: 1000,
            max_results: 10,
        });
        assert_eq!(app_prefix, fuzzy::QueryPrefix::Apps);
        assert_eq!(app_only.len(), 2);

        let boosted = frecency::record_use(vec![], "app:spotify", 1000);
        let (_, ranked_boosted) = fuzzy::rank_items(&fuzzy::RankInput {
            query: "s".into(),
            candidates,
            frecency: boosted,
            now_epoch_secs: 1005,
            max_results: 10,
        });
        assert_eq!(ranked_boosted.first().map(|r| r.id.as_str()), Some("app:spotify"));
    }

    #[test]
    fn plugin_manifest_ui_and_custom_envelopes_work() {
        let manifest = CommandPalettePlugin::manifest();
        assert_eq!(manifest.id, "kuranne/command-palette");
        assert_eq!(manifest.plugin_api_version, PLUGIN_API_VERSION);

        let mut plugin = CommandPalettePlugin;
        let ui_en = plugin.render_ui(&json!({ "locale": "en", "enabled": true }));
        assert_eq!(ui_en.title, "Command Palette");
        assert_eq!(ui_en.sections.len(), 4);

        let ui_curtain = plugin.render_ui(&json!({
            "locale": "en",
            "enabled": true,
            "presentation_mode": "desktop_curtain",
            "has_screen_recording": false
        }));
        assert_eq!(ui_curtain.sections[1].rows.len(), 5);

        let mode_resp = plugin.handle_event(
            &json!({}),
            UiEventEnvelope::custom(
                maitils_plugin_sdk::event_kinds::SET_STRING,
                json!({
                    "id": "presentation_mode",
                    "value": "desktop_curtain",
                }),
            ),
        );
        assert_eq!(mode_resp.effects[0].payload["value"], "desktop_curtain");

        let ui_th = plugin.render_ui(&json!({ "locale": "th", "enabled": true }));
        assert!(ui_th.subtitle.contains("Maitils"));

        let calc_resp = plugin.handle_event(
            &json!({}),
            UiEventEnvelope::custom(custom_events::EVAL_CALC, json!({ "query": "2 + 3 * 4" })),
        );
        assert_eq!(calc_resp.effects[0].kind, custom_effects::CALC_RESULT);
        assert_eq!(calc_resp.effects[0].payload["result"]["formatted"], "14");
    }
}
