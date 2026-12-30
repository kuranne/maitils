//! Pure-Rust `Menu Bar` plugin (`kuranne/menu-bar`, `v0.1.0`, ABI v4).
//!
//! Uses macOS 27's native `MenuBarClientCore` allowlist assertion to hide selected apps cleanly
//! behind a single toggle icon (`<` / `>`) with hover reveal, swipe down/up scroll gestures,
//! smart auto re-hide, global hotkey support, and full `PluginBus` integration.

use std::collections::BTreeMap;

use maitils_plugin_sdk::{
    export_maitils_plugin, platform_library_filename, resolve_locale, t,
    AutomationActionContribution, ConditionContribution, ConditionValueKind, HostEffect,
    LocalizedOption, MaitilsPlugin, OverrideRestoreMode, PluginActionResponse, PluginManifest,
    UiActionButton, UiEvent, UiPage, UiPickerOption, UiRow, UiSection, UrlActionContribution,
    WorkspaceOverrideContribution, PLUGIN_API_VERSION,
};
use serde_json::{json, Value};

/// Pure-Rust implementation of the `Menu Bar` Maitils plugin.
pub struct MenuBarPlugin;

fn ctx_bool(ctx: &Value, key: &str, default: bool) -> bool {
    ctx.get(key).and_then(Value::as_bool).unwrap_or(default)
}

fn ctx_f64(ctx: &Value, key: &str, default: f64) -> f64 {
    ctx.get(key).and_then(Value::as_f64).unwrap_or(default)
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

fn normalize_icon_style(raw: &str) -> &'static str {
    match raw.trim().to_ascii_lowercase().as_str() {
        "dot" => "dot",
        "line" => "line",
        _ => "chevron",
    }
}

impl MaitilsPlugin for MenuBarPlugin {
    fn create(_host: maitils_plugin_sdk::HostHandle) -> Self {
        Self
    }

    fn manifest() -> PluginManifest {
        PluginManifest {
            id: "kuranne/menu-bar".into(),
            name: "Menu Bar".into(),
            category: "System".into(),
            categories: vec![
                "System".into(),
                "Productivity".into(),
                "Utilities".into(),
            ],
            version: env!("CARGO_PKG_VERSION").into(),
            plugin_api_version: PLUGIN_API_VERSION,
            summary: "Native macOS 27 menu bar hiding behind a single arrow with hover reveal, swipe down/up gestures, auto re-hide, and Automation/Workspace integration.".into(),
            system_image: "menubar.dock.rectangle".into(),
            tint: "teal".into(),
            library: platform_library_filename("maitils_plugin_menu_bar"),
            platforms: vec!["macos".into()],
            native_ui: Default::default(),
            permissions: Vec::new(),
            app_extension: None,
            contracts: vec![
                maitils_plugin_sdk::ContractEntry::automation_condition(ConditionContribution {
                id: "kuranne/menu-bar.state.hidden".into(),
                label: "Menu Bar Items Hidden".into(),
                labels: BTreeMap::from([("th".into(), "ไอคอน Menu Bar ถูกซ่อนอยู่".into())]),
                value_kind: ConditionValueKind::Bool,
                value_placeholder: None,
            }),
                maitils_plugin_sdk::ContractEntry::url_action("kuranne/menu-bar", UrlActionContribution {
                    action: "show".into(),
                    label: "Show Hidden Menu Bar Items".into(),
                    labels: BTreeMap::from([("th".into(), "แสดงไอคอน Menu Bar ที่ซ่อนอยู่".into())]),
                    arg_placeholder: None,
                    example: "maitils://kuranne/menu-bar/show".into(),
                }),
                maitils_plugin_sdk::ContractEntry::url_action("kuranne/menu-bar", UrlActionContribution {
                    action: "hide".into(),
                    label: "Hide Menu Bar Items".into(),
                    labels: BTreeMap::from([("th".into(), "ซ่อนไอคอน Menu Bar".into())]),
                    arg_placeholder: None,
                    example: "maitils://kuranne/menu-bar/hide".into(),
                }),
                maitils_plugin_sdk::ContractEntry::url_action("kuranne/menu-bar", UrlActionContribution {
                    action: "toggle".into(),
                    label: "Toggle Menu Bar Items".into(),
                    labels: BTreeMap::from([("th".into(), "สลับซ่อน/แสดงไอคอน Menu Bar".into())]),
                    arg_placeholder: None,
                    example: "maitils://kuranne/menu-bar/toggle".into(),
                }),
                maitils_plugin_sdk::ContractEntry::automation_action(AutomationActionContribution {
                    id: "kuranne/menu-bar.show".into(),
                    action: "show".into(),
                    label: "Show Hidden Items".into(),
                    labels: BTreeMap::from([("th".into(), "แสดงไอคอนที่ซ่อนอยู่".into())]),
                    system_image: "eye".into(),
                    params: Vec::new(),
                }),
                maitils_plugin_sdk::ContractEntry::automation_action(AutomationActionContribution {
                    id: "kuranne/menu-bar.hide".into(),
                    action: "hide".into(),
                    label: "Hide Items".into(),
                    labels: BTreeMap::from([("th".into(), "ซ่อนไอคอน Menu Bar".into())]),
                    system_image: "eye.slash".into(),
                    params: Vec::new(),
                }),
                maitils_plugin_sdk::ContractEntry::automation_action(AutomationActionContribution {
                    id: "kuranne/menu-bar.toggle".into(),
                    action: "toggle".into(),
                    label: "Toggle Hidden Items".into(),
                    labels: BTreeMap::from([("th".into(), "สลับซ่อน/แสดงไอคอน".into())]),
                    system_image: "menubar.dock.rectangle".into(),
                    params: Vec::new(),
                }),
                maitils_plugin_sdk::ContractEntry::workspace_override(WorkspaceOverrideContribution {
                id: "kuranne/menu-bar.visibility".into(),
                label: "Menu Bar Icons".into(),
                labels: BTreeMap::from([("th".into(), "ไอคอนบน Menu Bar".into())]),
                group: "Focus & Screen-Share".into(),
                group_labels: BTreeMap::from([("th".into(), "โฟกัสและแชร์หน้าจอ".into())]),
                restore_mode: OverrideRestoreMode::Temporary,
                default_value: "keep".into(),
                options: vec![
                    LocalizedOption::with_th("keep", "Keep", "คงเดิม"),
                    LocalizedOption::with_th("hide", "Hide Icons", "ซ่อนไอคอน"),
                    LocalizedOption::with_th("show", "Show All Icons", "แสดงทั้งหมด"),
                ],
                dynamic_source: None,
            }),
            ],
        }
    }

    fn render_ui(&self, ctx: &Value) -> UiPage {
        let loc = resolve_locale(ctx);
        let enabled = ctx_bool(ctx, "enabled", false);
        let native_available = ctx_bool(ctx, "native_hiding_available", true);
        let is_hidden = ctx_bool(ctx, "is_hidden", false);
        let hidden_apps = ctx_string_list(ctx, "hidden_apps");
        let hidden_count = hidden_apps.len();
        let show_on_hover = ctx_bool(ctx, "show_on_hover", true);
        let hover_delay_secs = ctx_f64(ctx, "hover_delay_secs", 0.2).clamp(0.0, 2.0);
        let show_on_scroll = ctx_bool(ctx, "show_on_scroll", true);
        let invert_scroll_direction = ctx_bool(ctx, "invert_scroll_direction", false);
        let icon_style = normalize_icon_style(ctx_str(ctx, "icon_style", "chevron"));
        let auto_rehide = ctx_bool(ctx, "auto_rehide", true);
        let auto_rehide_delay_secs = ctx_f64(ctx, "auto_rehide_delay_secs", 3.0).clamp(0.5, 30.0);
        let rehide_on_click_outside = ctx_bool(ctx, "rehide_on_click_outside", true);
        let allow_url_triggers = ctx_bool(ctx, "allow_url_triggers", false);
        let last_action = ctx_str(ctx, "last_action", "");
        let config_path = ctx_str(ctx, "config_path", "");

        let (status_text, status_warning) = if !enabled {
            (t(loc, "Disabled", &[("th", "ปิดใช้งาน")]).to_string(), false)
        } else if !native_available {
            (
                t(
                    loc,
                    "Unavailable on this macOS version",
                    &[("th", "ไม่รองรับบน macOS เวอร์ชันนี้")],
                )
                .to_string(),
                true,
            )
        } else if is_hidden {
            let text = if loc == "th" {
                format!("ซ่อนอยู่ ({} แอพ)", hidden_count)
            } else {
                format!("Hidden ({} {})", hidden_count, if hidden_count == 1 { "app" } else { "apps" })
            };
            (text, false)
        } else {
            (t(loc, "Visible", &[("th", "แสดงอยู่")]).to_string(), false)
        };

        let last_label = if last_action.is_empty() {
            t(loc, "Idle", &[("th", "พร้อมใช้งาน")]).to_string()
        } else {
            last_action.to_string()
        };

        let toggle_label = if is_hidden {
            t(loc, "Show Hidden Icons", &[("th", "แสดงไอคอนที่ซ่อน")])
        } else {
            t(loc, "Hide Icons", &[("th", "ซ่อนไอคอน")])
        };

        UiPage {
            title: t(loc, "Menu Bar", &[("th", "Menu Bar")]).into(),
            subtitle: t(
                loc,
                "Cleanly hide selected app icons behind a single toggle arrow using macOS 27's native menu bar engine.",
                &[("th", "ซ่อนไอคอนแอพที่เลือกไว้หลังปุ่มลูกศรเดียวอย่างแนบเนียนด้วยระบบ Menu Bar ของ macOS 27")],
            )
            .into(),
            system_image: "menubar.dock.rectangle".into(),
            tint: "teal".into(),
            help_text: t(
                loc,
                "No permissions required. Add apps under Hidden Apps, then click the arrow, hover, or swipe down/up over the menu bar. Disabling Maitils restores every icon immediately.",
                &[("th", "ไม่ต้องขอสิทธิ์เพิ่มเติม เพิ่มแอพที่ต้องการซ่อนในรายการ Hidden Apps แล้วคลิกลูกศร ชี้เมาส์ หรือปัดลง/ขึ้นบน Menu Bar เมื่อปิดปลั๊กอินจะคืนไอคอนทั้งหมดทันที")],
            )
            .into(),
            enabled,
            sections: vec![
                UiSection {
                    title: Some(t(loc, "Status", &[("th", "สถานะ")]).into()),
                    info_text: None,
                    rows: vec![
(UiRow::Status {
                            label: t(loc, "State", &[("th", "สถานะปัจจุบัน")]).into(),
                            value: status_text,
                            is_warning: status_warning,
                            monospace: false,
                        }).into(),
(UiRow::Status {
                            label: t(loc, "Last Action", &[("th", "การทำงานล่าสุด")]).into(),
                            value: last_label,
                            is_warning: false,
                            monospace: false,
                        }).into(),
(UiRow::ActionBar {
                            leading: vec![UiActionButton {
                                id: "toggle_visibility".into(),
                                label: toggle_label.into(),
                                disabled: !enabled || !native_available || hidden_apps.is_empty(),
                            }],
                            trailing: vec![],
                        }).into(),
],
                },
                UiSection {
                    title: Some(t(loc, "Hidden Apps", &[("th", "แอพที่ซ่อน")]).into()),
                    info_text: Some(
                        t(
                            loc,
                            "Selected apps are hidden cleanly when collapsed and reappear immediately when you click, hover, or swipe down. Closing or disabling Maitils always restores every icon.",
                            &[("th", "แอพในรายการจะถูกซ่อนสนิทเมื่อพับเก็บ และแสดงกลับทันทีเมื่อคลิก ชี้เมาส์ หรือปัดลง หากปิดหรือออกจากการทำงานไอคอนทั้งหมดจะกลับมาเสมอ")],
                        )
                        .into(),
                    ),
                    rows: vec![
(UiRow::EditableList {
                            id: "hidden_apps".into(),
                            empty_placeholder: t(
                                loc,
                                "No hidden apps — click Add Running App… or Pick App…",
                                &[("th", "ยังไม่มีแอพที่ซ่อน — กดเพิ่มแอพที่กำลังเปิดหรือ Pick App…")],
                            )
                            .into(),
                            icon: "eye.slash".into(),
                            add_prompt: t(
                                loc,
                                "Bundle ID (e.g. com.cloudflare.1dot1dot1dot1.macos)",
                                &[("th", "Bundle ID (เช่น com.cloudflare.1dot1dot1dot1.macos)")],
                            )
                            .into(),
                            extra_action_id: Some("pick_hidden_app".into()),
                            extra_action_label: Some(t(loc, "Pick App…", &[("th", "เลือกแอพ…")]).into()),
                            ascii_only: true,
                            items: hidden_apps,
                        }).into(),
(UiRow::ActionBar {
                            leading: vec![UiActionButton {
                                id: "pick_running_app".into(),
                                label: t(loc, "Add Running App…", &[("th", "เพิ่มแอพที่กำลังเปิด…")]).into(),
                                disabled: false,
                            }],
                            trailing: vec![],
                        }).into(),
],
                },
                UiSection {
                    title: Some(t(loc, "Triggers & Appearance", &[("th", "การเรียกแสดงและรูปแบบ")]).into()),
                    info_text: None,
                    rows: vec![
(UiRow::Toggle {
                            id: "show_on_hover".into(),
                            label: t(loc, "Show on Hover", &[("th", "ชี้เมาส์เพื่อแสดง")]).into(),
                            value: show_on_hover,
                            info_text: None,
                            path_preview: None,
                        }).into(),
(UiRow::DoubleField {
                            id: "hover_delay_secs".into(),
                            label: t(loc, "Hover Delay (seconds)", &[("th", "หน่วงเวลา Hover (วินาที)")]).into(),
                            value: hover_delay_secs,
                            default_value: 0.2,
                            min: 0.0,
                        }).into(),
(UiRow::Toggle {
                            id: "show_on_scroll".into(),
                            label: t(
                                loc,
                                "Swipe Down to Show / Up to Hide",
                                &[("th", "ปัดลงเพื่อแสดง / ปัดขึ้นเพื่อซ่อน")],
                            )
                            .into(),
                            value: show_on_scroll,
                            info_text: None,
                            path_preview: None,
                        }).into(),
(UiRow::Toggle {
                            id: "invert_scroll_direction".into(),
                            label: t(
                                loc,
                                "Invert Scroll Gesture Direction",
                                &[("th", "กลับทิศทางการปัด")],
                            )
                            .into(),
                            value: invert_scroll_direction,
                            info_text: None,
                            path_preview: None,
                        }).into(),
(UiRow::Picker {
                            id: "icon_style".into(),
                            label: t(loc, "Toggle Icon Style", &[("th", "รูปแบบไอคอนปุ่มหลัก")]).into(),
                            value: icon_style.into(),
                            segmented: true,
                            options: vec![
                                UiPickerOption::new("chevron", t(loc, "Chevron", &[("th", "ลูกศร")])),
                                UiPickerOption::new("dot", t(loc, "Dot", &[("th", "จุด")])),
                                UiPickerOption::new("line", t(loc, "Line", &[("th", "ขีด")])),
                            ],
                        }).into(),
],
                },
                UiSection {
                    title: Some(t(loc, "Auto Re-Hide", &[("th", "ซ่อนกลับอัตโนมัติ")]).into()),
                    info_text: Some(
                        t(
                            loc,
                            "Pauses automatically while you interact with a revealed menu bar dropdown.",
                            &[("th", "จะพักการซ่อนชั่วคราวขณะเปิดเมนูของไอคอนที่แสดงอยู่")],
                        )
                        .into(),
                    ),
                    rows: vec![
(UiRow::Toggle {
                            id: "auto_rehide".into(),
                            label: t(loc, "Auto Re-Hide After Leaving", &[("th", "ซ่อนกลับเมื่อเลื่อนเมาส์ออก")]).into(),
                            value: auto_rehide,
                            info_text: None,
                            path_preview: None,
                        }).into(),
(UiRow::DoubleField {
                            id: "auto_rehide_delay_secs".into(),
                            label: t(loc, "Re-Hide Delay (seconds)", &[("th", "หน่วงเวลาซ่อนกลับ (วินาที)")]).into(),
                            value: auto_rehide_delay_secs,
                            default_value: 3.0,
                            min: 0.5,
                        }).into(),
(UiRow::Toggle {
                            id: "rehide_on_click_outside".into(),
                            label: t(loc, "Re-Hide When Clicking Outside", &[("th", "ซ่อนกลับเมื่อคลิกนอก Menu Bar")]).into(),
                            value: rehide_on_click_outside,
                            info_text: None,
                            path_preview: None,
                        }).into(),
],
                },
                UiSection {
                    title: Some(t(loc, "Security & Opt-In", &[("th", "ความปลอดภัย")]).into()),
                    info_text: Some(
                        t(
                            loc,
                            "Allows external apps to call maitils://kuranne/menu-bar/show|hide|toggle. In-process Automation and Workspace Flow always work.",
                            &[("th", "อนุญาตให้แอพภายนอกเรียกใช้ maitils://kuranne/menu-bar/show|hide|toggle โดยการเรียกจาก Automation และ Workspace Flow ทำงานได้เสมอ")],
                        )
                        .into(),
                    ),
                    rows: vec![
(UiRow::Toggle {
                        id: "allow_url_triggers".into(),
                        label: t(loc, "Allow URL Scheme Triggers", &[("th", "อนุญาตการสั่งงานผ่าน URL Scheme")]).into(),
                        value: allow_url_triggers,
                        info_text: None,
                        path_preview: None,
                    }).into(),
],
                },
                UiSection {
                    title: Some(t(loc, "Configuration", &[("th", "ไฟล์ตั้งค่า")]).into()),
                    info_text: None,
                    rows: vec![
(UiRow::StatusWithActions {
                        label: "menu-bar.toml".into(),
                        value: if config_path.is_empty() {
                            "—".into()
                        } else {
                            config_path.to_string()
                        },
                        is_warning: false,
                        actions: vec![
                            UiActionButton {
                                id: "reveal_config".into(),
                                label: t(loc, "Reveal", &[("th", "แสดงใน Finder")]).into(),
                                disabled: config_path.is_empty(),
                            },
                            UiActionButton {
                                id: "open_config".into(),
                                label: t(loc, "Open…", &[("th", "เปิด…")]).into(),
                                disabled: config_path.is_empty(),
                            },
                        ],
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
            UiEvent::SetBool { id, value }
                if matches!(
                    id.as_str(),
                    "show_on_hover"
                        | "show_on_scroll"
                        | "invert_scroll_direction"
                        | "auto_rehide"
                        | "rehide_on_click_outside"
                        | "allow_url_triggers"
                ) =>
            {
                PluginActionResponse::single(HostEffect::SetField {
                    key: id,
                    value: json!(value),
                })
            }
            UiEvent::SetDouble { id, value } if id == "hover_delay_secs" => {
                let clamped = if value.is_finite() {
                    value.clamp(0.0, 2.0)
                } else {
                    0.2
                };
                PluginActionResponse::single(HostEffect::SetField {
                    key: id,
                    value: json!(clamped),
                })
            }
            UiEvent::SetDouble { id, value } if id == "auto_rehide_delay_secs" => {
                let clamped = if value.is_finite() {
                    value.clamp(0.5, 30.0)
                } else {
                    3.0
                };
                PluginActionResponse::single(HostEffect::SetField {
                    key: id,
                    value: json!(clamped),
                })
            }
            UiEvent::SetString { id, value } if id == "icon_style" => {
                PluginActionResponse::single(HostEffect::SetField {
                    key: id,
                    value: json!(normalize_icon_style(&value)),
                })
            }
            UiEvent::AddListItem { id, value } if id == "hidden_apps" => {
                let trimmed = value.trim().to_string();
                if trimmed.is_empty() {
                    PluginActionResponse::none()
                } else {
                    PluginActionResponse::single(HostEffect::ListAdd {
                        key: id,
                        value: trimmed,
                    })
                }
            }
            UiEvent::RemoveListItem { id, value } if id == "hidden_apps" => {
                PluginActionResponse::single(HostEffect::ListRemove { key: id, value })
            }
            UiEvent::EditListItem {
                id,
                old_value,
                new_value,
            } if id == "hidden_apps" => {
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
            } if id == "hidden_apps" => PluginActionResponse::single(HostEffect::ListMove {
                key: id,
                from_index,
                to_index,
            }),
            UiEvent::TriggerAction { id }
                if matches!(
                    id.as_str(),
                    "toggle_visibility"
                        | "pick_hidden_app"
                        | "pick_running_app"
                        | "reveal_config"
                        | "open_config"
                ) =>
            {
                PluginActionResponse::single(HostEffect::CapabilityAction { action: id })
            }
            UiEvent::ResetDefaults => PluginActionResponse::single(HostEffect::ResetDefaults),
            _ => PluginActionResponse::none(),
        }
    }
}

export_maitils_plugin!(MenuBarPlugin);

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn manifest_localization_and_list_events_are_valid() {
        let m = MenuBarPlugin::manifest();
        assert_eq!(m.id, "kuranne/menu-bar");
        assert_eq!(m.plugin_api_version, PLUGIN_API_VERSION);
        assert!(m.permissions.is_empty());
        assert_eq!(
            m.contracts.iter().filter(|c| c.contract_type == maitils_plugin_sdk::contracts::AUTOMATION_CONDITION_V1).count(),
            1
        );
        assert_eq!(
            m.contracts.iter().filter(|c| c.contract_type == maitils_plugin_sdk::contracts::URL_ACTION_V1).count(),
            3
        );
        assert_eq!(
            m.contracts.iter().filter(|c| c.contract_type == maitils_plugin_sdk::contracts::AUTOMATION_ACTION_V1).count(),
            3
        );
        assert_eq!(
            m.contracts.iter().filter(|c| c.contract_type == maitils_plugin_sdk::contracts::WORKSPACE_OVERRIDE_V1).count(),
            1
        );

        let en = (MenuBarPlugin).render_ui(&json!({
            "enabled": true,
            "is_hidden": true,
            "hidden_apps": ["com.cloudflare.1dot1dot1dot1.macos"],
            "native_hiding_available": true,
            "locale": "en"
        }));
        assert!(en.enabled);
        let th = (MenuBarPlugin).render_ui(&json!({ "enabled": false, "locale": "th" }));
        assert!(!th.enabled);

        assert_eq!(
            (MenuBarPlugin).handle_event(&json!({}), (UiEvent::AddListItem {
                    id: "hidden_apps".into(),
                    value: "  com.spotify.client  ".into(),
                }).to_envelope())
            .effects,
            vec![HostEffect::ListAdd {
                key: "hidden_apps".into(),
                value: "com.spotify.client".into(),
            }.into()]
        );
        assert_eq!(
            (MenuBarPlugin).handle_event(&json!({}), (UiEvent::RemoveListItem {
                    id: "hidden_apps".into(),
                    value: "com.spotify.client".into(),
                }).to_envelope())
            .effects,
            vec![HostEffect::ListRemove {
                key: "hidden_apps".into(),
                value: "com.spotify.client".into(),
            }.into()]
        );
        assert_eq!(
            (MenuBarPlugin).handle_event(&json!({}), (UiEvent::EditListItem {
                    id: "hidden_apps".into(),
                    old_value: "com.old.app".into(),
                    new_value: "  com.new.app  ".into(),
                }).to_envelope())
            .effects,
            vec![HostEffect::ListReplace {
                key: "hidden_apps".into(),
                old_value: "com.old.app".into(),
                new_value: "com.new.app".into(),
            }.into()]
        );
        assert_eq!(
            (MenuBarPlugin).handle_event(&json!({}), (UiEvent::MoveListItem {
                    id: "hidden_apps".into(),
                    from_index: 1,
                    to_index: 0,
                }).to_envelope())
            .effects,
            vec![HostEffect::ListMove {
                key: "hidden_apps".into(),
                from_index: 1,
                to_index: 0,
            }.into()]
        );
        assert_eq!(
            (MenuBarPlugin).handle_event(&json!({}), (UiEvent::TriggerAction {
                    id: "pick_running_app".into(),
                }).to_envelope())
            .effects,
            vec![HostEffect::CapabilityAction {
                action: "pick_running_app".into(),
            }.into()]
        );
        assert_eq!(
            (MenuBarPlugin).handle_event(&json!({}), (UiEvent::SetDouble {
                    id: "hover_delay_secs".into(),
                    value: 9.0,
                }).to_envelope())
            .effects,
            vec![HostEffect::SetField {
                key: "hover_delay_secs".into(),
                value: json!(2.0),
            }.into()]
        );
    }
}
