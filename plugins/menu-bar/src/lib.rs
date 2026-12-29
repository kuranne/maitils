//! Pure-Rust `Menu Bar` plugin (`kuranne/menu-bar`, `v0.1.0`, ABI v4).
//!
//! Provides an Ice-style two-section (`Visible | Hidden`) menu bar manager with hover reveal,
//! swipe down/up scroll gestures, smart auto re-hide, arrange mode, global hotkey support,
//! and full `PluginBus` integration (`state.hidden`, `show`/`hide`/`toggle`, and workspace override).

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

fn normalize_icon_style(raw: &str) -> &'static str {
    match raw.trim().to_ascii_lowercase().as_str() {
        "dot" => "dot",
        "line" => "line",
        _ => "chevron",
    }
}

impl MaitilsPlugin for MenuBarPlugin {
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
            summary: "Ice-style menu bar hiding with hover reveal, swipe down/up scroll gestures, smart auto re-hide, and Automation/Workspace integration.".into(),
            system_image: "menubar.dock.rectangle".into(),
            tint: "teal".into(),
            library: platform_library_filename("maitils_plugin_menu_bar"),
            platforms: vec!["macos".into()],
            native_ui: Default::default(),
            permissions: Vec::new(),
            app_extension: None,
            triggers: Vec::new(),
            conditions: vec![ConditionContribution {
                id: "kuranne/menu-bar.state.hidden".into(),
                label: "Menu Bar Items Hidden".into(),
                labels: BTreeMap::from([("th".into(), "ไอคอน Menu Bar ถูกซ่อนอยู่".into())]),
                value_kind: ConditionValueKind::Bool,
                value_placeholder: None,
            }],
            url_actions: vec![
                UrlActionContribution {
                    action: "show".into(),
                    label: "Show Hidden Menu Bar Items".into(),
                    labels: BTreeMap::from([("th".into(), "แสดงไอคอน Menu Bar ที่ซ่อนอยู่".into())]),
                    arg_placeholder: None,
                    example: "maitils://kuranne/menu-bar/show".into(),
                },
                UrlActionContribution {
                    action: "hide".into(),
                    label: "Hide Menu Bar Items".into(),
                    labels: BTreeMap::from([("th".into(), "ซ่อนไอคอน Menu Bar".into())]),
                    arg_placeholder: None,
                    example: "maitils://kuranne/menu-bar/hide".into(),
                },
                UrlActionContribution {
                    action: "toggle".into(),
                    label: "Toggle Menu Bar Items".into(),
                    labels: BTreeMap::from([("th".into(), "สลับซ่อน/แสดงไอคอน Menu Bar".into())]),
                    arg_placeholder: None,
                    example: "maitils://kuranne/menu-bar/toggle".into(),
                },
            ],
            automation_actions: vec![
                AutomationActionContribution {
                    id: "kuranne/menu-bar.show".into(),
                    action: "show".into(),
                    label: "Show Hidden Items".into(),
                    labels: BTreeMap::from([("th".into(), "แสดงไอคอนที่ซ่อนอยู่".into())]),
                    system_image: "eye".into(),
                    params: Vec::new(),
                },
                AutomationActionContribution {
                    id: "kuranne/menu-bar.hide".into(),
                    action: "hide".into(),
                    label: "Hide Items".into(),
                    labels: BTreeMap::from([("th".into(), "ซ่อนไอคอน Menu Bar".into())]),
                    system_image: "eye.slash".into(),
                    params: Vec::new(),
                },
                AutomationActionContribution {
                    id: "kuranne/menu-bar.toggle".into(),
                    action: "toggle".into(),
                    label: "Toggle Hidden Items".into(),
                    labels: BTreeMap::from([("th".into(), "สลับซ่อน/แสดงไอคอน".into())]),
                    system_image: "menubar.dock.rectangle".into(),
                    params: Vec::new(),
                },
            ],
            workspace_overrides: vec![WorkspaceOverrideContribution {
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
            }],
            services: Vec::new(),
        }
    }

    fn render_ui(ctx: &Value) -> UiPage {
        let loc = resolve_locale(ctx);
        let enabled = ctx_bool(ctx, "enabled", false);
        let is_hidden = ctx_bool(ctx, "is_hidden", false);
        let is_arrange = ctx_bool(ctx, "is_arrange_mode", false);
        let divider_out_of_order = ctx_bool(ctx, "divider_out_of_order", false);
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
            (t(loc, "Disabled", &[("th", "ปิดใช้งาน")]), false)
        } else if divider_out_of_order {
            (
                t(
                    loc,
                    "Divider is right of toggle — ⌘-drag '|' left",
                    &[("th", "เส้นคั่นอยู่ขวาปุ่มหลัก — กด ⌘ ลาก '|' ไปซ้าย")],
                ),
                true,
            )
        } else if is_arrange {
            (
                t(
                    loc,
                    "Arrange Mode (Auto-Hide Paused)",
                    &[("th", "โหมดจัดเรียง (พักการซ่อนอัตโนมัติ)")],
                ),
                false,
            )
        } else if is_hidden {
            (t(loc, "Hidden", &[("th", "ซ่อนอยู่")]), false)
        } else {
            (t(loc, "Visible", &[("th", "แสดงอยู่")]), false)
        };

        let last_label = if last_action.is_empty() {
            t(loc, "Idle", &[("th", "พร้อมใช้งาน")]).to_string()
        } else {
            last_action.to_string()
        };

        let toggle_label = if is_hidden {
            t(loc, "Show Hidden Items", &[("th", "แสดงไอคอนที่ซ่อน")])
        } else {
            t(loc, "Hide Items", &[("th", "ซ่อนไอคอน")])
        };
        let arrange_label = if is_arrange {
            t(loc, "Resume Auto-Hide", &[("th", "กลับมาซ่อนอัตโนมัติ")])
        } else {
            t(loc, "Pause Auto-Hide", &[("th", "พักการซ่อนอัตโนมัติ")])
        };

        UiPage {
            title: t(loc, "Menu Bar", &[("th", "Menu Bar")]).into(),
            subtitle: t(
                loc,
                "Hide extra menu bar icons behind a collapsible divider with hover, swipe scroll, and auto re-hide.",
                &[("th", "ซ่อนไอคอนส่วนเกินบน Menu Bar ด้วยเส้นคั่นแบบพับเก็บ รองรับการชี้เมาส์ ปัดขึ้นลง และซ่อนกลับอัตโนมัติ")],
            )
            .into(),
            system_image: "menubar.dock.rectangle".into(),
            tint: "teal".into(),
            help_text: t(
                loc,
                "No permissions required. Hold ⌘ and drag the thin '|' divider left of any icons you want hidden. Disabling this plugin removes both menu bar items immediately.",
                &[("th", "ไม่ต้องขอสิทธิ์เพิ่มเติม กด ⌘ ค้างแล้วลากเส้น '|' ไปทางซ้ายของไอคอนที่ต้องการซ่อน เมื่อปิดปลั๊กอินจะลบไอคอนทั้งสองออกจาก Menu Bar ทันที")],
            )
            .into(),
            enabled,
            sections: vec![
                UiSection {
                    title: Some(t(loc, "Status", &[("th", "สถานะ")]).into()),
                    info_text: None,
                    rows: vec![
                        UiRow::Status {
                            label: t(loc, "State", &[("th", "สถานะปัจจุบัน")]).into(),
                            value: status_text.into(),
                            is_warning: status_warning,
                            monospace: false,
                        },
                        UiRow::Status {
                            label: t(loc, "Last Action", &[("th", "การทำงานล่าสุด")]).into(),
                            value: last_label,
                            is_warning: false,
                            monospace: false,
                        },
                        UiRow::ActionBar {
                            leading: vec![
                                UiActionButton {
                                    id: "toggle_visibility".into(),
                                    label: toggle_label.into(),
                                    disabled: !enabled,
                                },
                                UiActionButton {
                                    id: "toggle_arrange_mode".into(),
                                    label: arrange_label.into(),
                                    disabled: !enabled,
                                },
                            ],
                            trailing: vec![],
                        },
                    ],
                },
                UiSection {
                    title: Some(t(loc, "Triggers & Appearance", &[("th", "การเรียกแสดงและรูปแบบ")]).into()),
                    info_text: Some(
                        t(
                            loc,
                            "Hold ⌘ and drag the '|' divider to choose which icons are hidden. Icons to the left of '|' collapse when hidden.",
                            &[("th", "กด ⌘ ค้างแล้วลากเส้น '|' เพื่อเลือกว่าจะซ่อนไอคอนใด ไอคอนที่อยู่ซ้ายของเส้น '|' จะถูกซ่อนเมื่อพับเก็บ")],
                        )
                        .into(),
                    ),
                    rows: vec![
                        UiRow::Toggle {
                            id: "show_on_hover".into(),
                            label: t(loc, "Show on Hover", &[("th", "ชี้เมาส์เพื่อแสดง")]).into(),
                            value: show_on_hover,
                            info_text: None,
                            path_preview: None,
                        },
                        UiRow::DoubleField {
                            id: "hover_delay_secs".into(),
                            label: t(loc, "Hover Delay (seconds)", &[("th", "หน่วงเวลา Hover (วินาที)")]).into(),
                            value: hover_delay_secs,
                            default_value: 0.2,
                            min: 0.0,
                        },
                        UiRow::Toggle {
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
                        },
                        UiRow::Toggle {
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
                        },
                        UiRow::Picker {
                            id: "icon_style".into(),
                            label: t(loc, "Toggle Icon Style", &[("th", "รูปแบบไอคอนปุ่มหลัก")]).into(),
                            value: icon_style.into(),
                            segmented: true,
                            options: vec![
                                UiPickerOption::new("chevron", t(loc, "Chevron", &[("th", "ลูกศร")])),
                                UiPickerOption::new("dot", t(loc, "Dot", &[("th", "จุด")])),
                                UiPickerOption::new("line", t(loc, "Line", &[("th", "ขีด")])),
                            ],
                        },
                    ],
                },
                UiSection {
                    title: Some(t(loc, "Auto Re-Hide", &[("th", "ซ่อนกลับอัตโนมัติ")]).into()),
                    info_text: Some(
                        t(
                            loc,
                            "Pauses automatically while you interact with a revealed menu bar dropdown or when Arrange Mode is active.",
                            &[("th", "จะพักการซ่อนชั่วคราวขณะเปิดเมนูของไอคอนที่แสดงอยู่ หรือเมื่อเปิดโหมดจัดเรียง")],
                        )
                        .into(),
                    ),
                    rows: vec![
                        UiRow::Toggle {
                            id: "auto_rehide".into(),
                            label: t(loc, "Auto Re-Hide After Leaving", &[("th", "ซ่อนกลับเมื่อเลื่อนเมาส์ออก")]).into(),
                            value: auto_rehide,
                            info_text: None,
                            path_preview: None,
                        },
                        UiRow::DoubleField {
                            id: "auto_rehide_delay_secs".into(),
                            label: t(loc, "Re-Hide Delay (seconds)", &[("th", "หน่วงเวลาซ่อนกลับ (วินาที)")]).into(),
                            value: auto_rehide_delay_secs,
                            default_value: 3.0,
                            min: 0.5,
                        },
                        UiRow::Toggle {
                            id: "rehide_on_click_outside".into(),
                            label: t(loc, "Re-Hide When Clicking Outside", &[("th", "ซ่อนกลับเมื่อคลิกนอก Menu Bar")]).into(),
                            value: rehide_on_click_outside,
                            info_text: None,
                            path_preview: None,
                        },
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
                    rows: vec![UiRow::Toggle {
                        id: "allow_url_triggers".into(),
                        label: t(loc, "Allow URL Scheme Triggers", &[("th", "อนุญาตการสั่งงานผ่าน URL Scheme")]).into(),
                        value: allow_url_triggers,
                        info_text: None,
                        path_preview: None,
                    }],
                },
                UiSection {
                    title: Some(t(loc, "Configuration", &[("th", "ไฟล์ตั้งค่า")]).into()),
                    info_text: None,
                    rows: vec![UiRow::StatusWithActions {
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
                    }],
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
            UiEvent::TriggerAction { id }
                if matches!(
                    id.as_str(),
                    "toggle_visibility" | "toggle_arrange_mode" | "reveal_config" | "open_config"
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
    fn manifest_localization_and_event_clamping_are_valid() {
        let m = MenuBarPlugin::manifest();
        assert_eq!(m.id, "kuranne/menu-bar");
        assert_eq!(m.plugin_api_version, PLUGIN_API_VERSION);
        assert!(m.permissions.is_empty());
        assert_eq!(m.conditions.len(), 1);
        assert_eq!(m.url_actions.len(), 3);
        assert_eq!(m.automation_actions.len(), 3);
        assert_eq!(m.workspace_overrides.len(), 1);

        let en = MenuBarPlugin::render_ui(&json!({ "enabled": true, "is_hidden": true, "locale": "en" }));
        assert!(en.enabled);
        let th = MenuBarPlugin::render_ui(&json!({ "enabled": false, "locale": "th" }));
        assert!(!th.enabled);

        assert_eq!(
            MenuBarPlugin::handle_event(
                &json!({}),
                UiEvent::SetDouble {
                    id: "hover_delay_secs".into(),
                    value: 9.0,
                },
            )
            .effects,
            vec![HostEffect::SetField {
                key: "hover_delay_secs".into(),
                value: json!(2.0),
            }]
        );
        assert_eq!(
            MenuBarPlugin::handle_event(
                &json!({}),
                UiEvent::SetDouble {
                    id: "auto_rehide_delay_secs".into(),
                    value: 0.1,
                },
            )
            .effects,
            vec![HostEffect::SetField {
                key: "auto_rehide_delay_secs".into(),
                value: json!(0.5),
            }]
        );
        assert_eq!(
            MenuBarPlugin::handle_event(
                &json!({}),
                UiEvent::SetString {
                    id: "icon_style".into(),
                    value: "unknown".into(),
                },
            )
            .effects,
            vec![HostEffect::SetField {
                key: "icon_style".into(),
                value: json!("chevron"),
            }]
        );
    }
}
