//! Pure-Rust `Menu Action` plugin (`kuranne/menu-action`, `v0.1.0`, ABI v4).
//!
//! Provides a non-activating floating menu bar search popup (`⌥M` by default) and exports
//! `click_menu_item`, `open_search`, and `menu.checked` / `menu.enabled` conditions onto
//! the Host `PluginBus` for `kuranne/automation`.

use std::collections::BTreeMap;

use maitils_plugin_sdk::{
    export_maitils_plugin, platform_library_filename, resolve_locale, t,
    AutomationActionContribution, AutomationParamKind, AutomationParamSpec, ConditionContribution,
    ConditionValueKind, HostEffect, MaitilsPlugin, PluginActionResponse, PluginManifest,
    PluginPermission, ServiceContribution, ServiceRole, UiActionButton, UiEvent, UiPage, UiRow,
    UiSection, UrlActionContribution, PLUGIN_API_VERSION,
};
use serde_json::{json, Value};

/// Pure-Rust implementation of the `Menu Action` Maitils plugin.
pub struct MenuActionPlugin;

fn ctx_bool(ctx: &Value, key: &str, default: bool) -> bool {
    ctx.get(key).and_then(Value::as_bool).unwrap_or(default)
}

fn ctx_i64(ctx: &Value, key: &str, default: i64) -> i64 {
    ctx.get(key).and_then(Value::as_i64).unwrap_or(default)
}

fn ctx_str<'a>(ctx: &'a Value, key: &str, default: &'a str) -> &'a str {
    ctx.get(key).and_then(Value::as_str).unwrap_or(default)
}

impl MaitilsPlugin for MenuActionPlugin {
    fn create(_host: maitils_plugin_sdk::HostHandle) -> Self {
        Self
    }

    fn manifest() -> PluginManifest {
        PluginManifest {
            id: "kuranne/menu-action".into(),
            name: "Menu Action".into(),
            category: "Productivity".into(),
            categories: vec![
                "Productivity".into(),
                "Navigation".into(),
                "Automation".into(),
            ],
            version: env!("CARGO_PKG_VERSION").into(),
            plugin_api_version: PLUGIN_API_VERSION,
            summary: "Search and trigger any app's menu bar actions via a floating popup, and expose menu clicks and state checks to Automation.".into(),
            system_image: "menubar.rectangle".into(),
            tint: "indigo".into(),
            library: platform_library_filename("maitils_plugin_menu_action"),
            platforms: vec!["macos".into()],
            native_ui: Default::default(),
            permissions: vec![PluginPermission {
                id: "accessibility".into(),
                title: "Accessibility (Menu Bar)".into(),
                reason: "Reads and triggers menu bar items in the frontmost or target app using macOS Accessibility.".into(),
            }],
            app_extension: None,
            contracts: vec![
                maitils_plugin_sdk::ContractEntry::automation_condition(ConditionContribution {
                    id: "kuranne/menu-action.menu.checked".into(),
                    label: "Menu Item Checked (✓)".into(),
                    labels: BTreeMap::from([("th".into(), "เมนูมีเครื่องหมายถูก (✓)".into())]),
                    value_kind: ConditionValueKind::String,
                    value_placeholder: Some("File > Auto Save  or  com.app.id | File > Auto Save".into()),
                }),
                maitils_plugin_sdk::ContractEntry::automation_condition(ConditionContribution {
                    id: "kuranne/menu-action.menu.enabled".into(),
                    label: "Menu Item Enabled".into(),
                    labels: BTreeMap::from([("th".into(), "เมนูเปิดใช้งานได้".into())]),
                    value_kind: ConditionValueKind::String,
                    value_placeholder: Some("File > Export…  or  com.app.id | File > Export…".into()),
                }),
                maitils_plugin_sdk::ContractEntry::url_action("kuranne/menu-action", UrlActionContribution {
                    action: "search".into(),
                    label: "Open Menu Action Search".into(),
                    labels: BTreeMap::from([("th".into(), "เปิดหน้าต่างค้นหาเมนู".into())]),
                    arg_placeholder: None,
                    example: "maitils://kuranne/menu-action/search".into(),
                }),
                maitils_plugin_sdk::ContractEntry::url_action("kuranne/menu-action", UrlActionContribution {
                    action: "click".into(),
                    label: "Click Menu Bar Item".into(),
                    labels: BTreeMap::from([("th".into(), "กดเมนูบนแถบเมนู".into())]),
                    arg_placeholder: Some("File > New Window".into()),
                    example: "maitils://kuranne/menu-action/click/File%20%3E%20New%20Window".into(),
                }),
                maitils_plugin_sdk::ContractEntry::automation_action(AutomationActionContribution {
                    id: "kuranne/menu-action.click_menu_item".into(),
                    action: "click_menu_item".into(),
                    label: "Click Menu Item".into(),
                    labels: BTreeMap::from([("th".into(), "กดคำสั่งใน Menu Bar".into())]),
                    system_image: "menubar.rectangle".into(),
                    params: vec![
                        AutomationParamSpec {
                            key: "target_app".into(),
                            label: "Target App".into(),
                            labels: BTreeMap::from([("th".into(), "แอพเป้าหมาย".into())]),
                            kind: AutomationParamKind::Text,
                            required: false,
                            default_value: None,
                            placeholder: Some("Blank = frontmost app (or bundle ID)".into()),
                            min: None,
                            max: None,
                            options: Vec::new(),
                            dynamic_source: None,
                        },
                        AutomationParamSpec {
                            key: "menu_path".into(),
                            label: "Menu Path".into(),
                            labels: BTreeMap::from([("th".into(), "เส้นทางเมนู".into())]),
                            kind: AutomationParamKind::Text,
                            required: true,
                            default_value: None,
                            placeholder: Some("File > New Window".into()),
                            min: None,
                            max: None,
                            options: Vec::new(),
                            dynamic_source: None,
                        },
                    ],
                }),
                maitils_plugin_sdk::ContractEntry::automation_action(AutomationActionContribution {
                    id: "kuranne/menu-action.open_search".into(),
                    action: "open_search".into(),
                    label: "Open Menu Search Popup".into(),
                    labels: BTreeMap::from([("th".into(), "เปิด Popup ค้นหาเมนู".into())]),
                    system_image: "magnifyingglass".into(),
                    params: Vec::new(),
                }),
                maitils_plugin_sdk::ContractEntry::service("kuranne/menu-action", ServiceContribution {
                    capability: "palette.provider".into(),
                    role: ServiceRole::Provider,
                    actions: vec!["query".into(), "execute".into()],
                }),
            ],
        }
    }

    fn render_ui(&self, ctx: &Value) -> UiPage {
        let loc = resolve_locale(ctx);
        let enabled = ctx_bool(ctx, "enabled", false);
        let has_ax = ctx_bool(ctx, "has_accessibility", false);
        let show_disabled = ctx_bool(ctx, "show_disabled_items", false);
        let show_recent = ctx_bool(ctx, "show_recent_items", true);
        let max_recent = ctx_i64(ctx, "max_recent_items", 5).clamp(1, 20);
        let allow_url = ctx_bool(ctx, "allow_url_triggers", false);
        let last_action = ctx_str(ctx, "last_action", "");
        let config_path = ctx_str(ctx, "config_path", "");

        let ax_value = if has_ax {
            t(loc, "Granted", &[("th", "อนุญาตแล้ว")])
        } else {
            t(loc, "Required", &[("th", "จำเป็นต้องอนุญาต")])
        };
        let ax_actions = if has_ax {
            vec![]
        } else {
            vec![
                UiActionButton {
                    id: "request_accessibility".into(),
                    label: t(loc, "Grant…", &[("th", "ขอสิทธิ์…")]).into(),
                    disabled: false,
                },
                UiActionButton {
                    id: "open_accessibility_settings".into(),
                    label: t(loc, "Open Settings", &[("th", "เปิดการตั้งค่า")]).into(),
                    disabled: false,
                },
            ]
        };

        let last_label = if last_action.is_empty() {
            t(loc, "Idle", &[("th", "พร้อมใช้งาน")]).to_string()
        } else {
            last_action.to_string()
        };

        UiPage {
            title: t(loc, "Menu Action", &[("th", "Menu Action")]).into(),
            subtitle: t(
                loc,
                "Search and trigger any app's menu bar commands via a floating popup or Automation rules.",
                &[("th", "ค้นหาและกดคำสั่งบน Menu Bar ของแอพใดก็ได้ผ่าน Popup ลอย หรือเชื่อมต่อกับ Automation")],
            )
            .into(),
            system_image: "menubar.rectangle".into(),
            tint: "indigo".into(),
            help_text: t(
                loc,
                "Press ⌥M (customizable in Shortcuts) while using any app to search its menu bar. Press ↩ to run or ⌘C to copy its canonical Menu Path for Automation rules.",
                &[("th", "กด ⌥M (ปรับได้ในหน้า Shortcuts) ขณะใช้งานแอพใดก็ได้เพื่อค้นหาคำสั่งใน Menu Bar กด ↩ เพื่อทำงาน หรือ ⌘C เพื่อคัดลอก Menu Path ไปใช้ใน Automation")],
            )
            .into(),
            enabled,
            sections: vec![
                UiSection {
                    title: Some(t(loc, "Status", &[("th", "สถานะ")]).into()),
                    info_text: None,
                    rows: vec![
(UiRow::StatusWithActions {
                            label: t(loc, "Accessibility", &[("th", "การช่วยการเข้าถึง")]).into(),
                            value: ax_value.into(),
                            is_warning: !has_ax,
                            actions: ax_actions,
                        }).into(),
(UiRow::Status {
                            label: t(loc, "Last Action", &[("th", "การทำงานล่าสุด")]).into(),
                            value: last_label,
                            is_warning: false,
                            monospace: false,
                        }).into(),
(UiRow::ActionBar {
                            leading: vec![UiActionButton {
                                id: "open_search".into(),
                                label: t(loc, "Open Menu Search", &[("th", "เปิดค้นหาเมนู")]).into(),
                                disabled: !enabled || !has_ax,
                            }],
                            trailing: vec![],
                        }).into(),
],
                },
                UiSection {
                    title: Some(t(loc, "Popup Behavior", &[("th", "พฤติกรรมของ Popup")]).into()),
                    info_text: Some(
                        t(
                            loc,
                            "Press ⌘C inside the popup to copy a menu item's path (e.g. File > Export > PDF…) for Automation.",
                            &[("th", "กด ⌘C ใน Popup เพื่อคัดลอก Menu Path (เช่น File > Export > PDF…) ไปวางในกฎ Automation")],
                        )
                        .into(),
                    ),
                    rows: vec![
(UiRow::Toggle {
                            id: "show_disabled_items".into(),
                            label: t(loc, "Show Disabled Menu Items", &[("th", "แสดงเมนูที่ปิดใช้งาน")]).into(),
                            value: show_disabled,
                            info_text: None,
                            path_preview: None,
                        }).into(),
(UiRow::Toggle {
                            id: "show_recent_items".into(),
                            label: t(loc, "Show Recent Items per App", &[("th", "แสดงเมนูที่เพิ่งใช้แยกตามแอพ")]).into(),
                            value: show_recent,
                            info_text: None,
                            path_preview: None,
                        }).into(),
(UiRow::IntField {
                            id: "max_recent_items".into(),
                            label: t(loc, "Max Recent Items", &[("th", "จำนวนเมนูล่าสุดสูงสุด")]).into(),
                            value: max_recent,
                            default_value: 5,
                            min: 1,
                            max: 20,
                        }).into(),
(UiRow::ActionBar {
                            leading: vec![UiActionButton {
                                id: "clear_recent".into(),
                                label: t(loc, "Clear Recent History", &[("th", "ล้างประวัติล่าสุด")]).into(),
                                disabled: false,
                            }],
                            trailing: vec![],
                        }).into(),
],
                },
                UiSection {
                    title: Some(t(loc, "Security & Opt-In", &[("th", "ความปลอดภัย")]).into()),
                    info_text: Some(
                        t(
                            loc,
                            "Allows external apps to trigger maitils://kuranne/menu-action/search or click/<path>. In-process Automation calls always work.",
                            &[("th", "อนุญาตให้แอพภายนอกเรียกใช้ maitils://kuranne/menu-action/search หรือ click/<path> โดยการเรียกจาก Automation ภายในทำงานได้เสมอ")],
                        )
                        .into(),
                    ),
                    rows: vec![
(UiRow::Toggle {
                        id: "allow_url_triggers".into(),
                        label: t(loc, "Allow URL Scheme Triggers", &[("th", "อนุญาตการสั่งงานผ่าน URL Scheme")]).into(),
                        value: allow_url,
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
                        label: "menu-action.toml".into(),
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
                    "show_disabled_items" | "show_recent_items" | "allow_url_triggers"
                ) =>
            {
                PluginActionResponse::single(HostEffect::SetField {
                    key: id,
                    value: json!(value),
                })
            }
            UiEvent::SetInt { id, value } if id == "max_recent_items" => {
                PluginActionResponse::single(HostEffect::SetField {
                    key: id,
                    value: json!(value.clamp(1, 20)),
                })
            }
            UiEvent::TriggerAction { id }
                if matches!(
                    id.as_str(),
                    "request_accessibility"
                        | "open_accessibility_settings"
                        | "open_search"
                        | "clear_recent"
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

export_maitils_plugin!(MenuActionPlugin);

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn manifest_and_localization_are_valid() {
        let m = MenuActionPlugin::manifest();
        assert_eq!(m.id, "kuranne/menu-action");
        assert_eq!(m.plugin_api_version, PLUGIN_API_VERSION);
        assert_eq!(
            m.contracts.iter().filter(|c| c.contract_type == maitils_plugin_sdk::contracts::AUTOMATION_ACTION_V1).count(),
            2
        );
        assert_eq!(
            m.contracts.iter().filter(|c| c.contract_type == maitils_plugin_sdk::contracts::AUTOMATION_CONDITION_V1).count(),
            2
        );
        assert_eq!(
            m.contracts.iter().filter(|c| c.contract_type == maitils_plugin_sdk::contracts::URL_ACTION_V1).count(),
            2
        );

        let en = (MenuActionPlugin).render_ui(&json!({ "enabled": true, "locale": "en" }));
        assert!(en.enabled);
        let th = (MenuActionPlugin).render_ui(&json!({ "enabled": false, "locale": "th" }));
        assert!(!th.enabled);

        let resp = (MenuActionPlugin).handle_event(&json!({}), (UiEvent::SetInt {
                id: "max_recent_items".into(),
                value: 99,
            }).to_envelope());
        assert_eq!(
            resp.effects,
            vec![HostEffect::SetField {
                key: "max_recent_items".into(),
                value: json!(20),
            }.into()]
        );
    }
}
