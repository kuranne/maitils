//! Pure-Rust `Workspace Flow` plugin combining DockFlow-style Dock Profiles
//! and Bunch-style TOML Workspaces with reusable triggers.

use std::collections::BTreeMap;

use maitils_plugin_sdk::{
    export_maitils_plugin, platform_library_filename, resolve_locale, t,
    AutomationActionContribution, AutomationParamKind, AutomationParamSpec, ConditionContribution,
    ConditionValueKind, HostEffect, MaitilsPlugin, PluginActionResponse, PluginManifest,
    PluginPermission, ServiceContribution, ServiceRole, TriggerContribution, UiActionButton,
    UiEvent, UiPage, UiPickerOption, UiRow, UiSection, UrlActionContribution, PLUGIN_API_VERSION,
};
use serde_json::{json, Value};

/// Pure-Rust implementation of the `Workspace Flow` Maitils plugin.
pub struct WorkspaceFlowPlugin;

fn ctx_bool(ctx: &Value, key: &str, default: bool) -> bool {
    ctx.get(key).and_then(Value::as_bool).unwrap_or(default)
}

fn ctx_str(ctx: &Value, key: &str, default: &str) -> String {
    ctx.get(key)
        .and_then(Value::as_str)
        .map(str::to_string)
        .unwrap_or_else(|| default.to_string())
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

impl MaitilsPlugin for WorkspaceFlowPlugin {
    fn create(_host: maitils_plugin_sdk::HostHandle) -> Self {
        Self
    }

    fn manifest() -> PluginManifest {
        PluginManifest {
            id: "kuranne/workspace-flow".into(),
            name: "Workspace Flow".into(),
            category: "Productivity".into(),
            categories: vec!["Productivity".into(), "Automation".into(), "System".into()],
            version: env!("CARGO_PKG_VERSION").into(),
            plugin_api_version: PLUGIN_API_VERSION,
            summary: "Switch native macOS Dock profiles and Bunch-style TOML workspaces via hotkeys, floating switcher, Spotlight, or URL schemes.".into(),
            system_image: "rectangle.3.group".into(),
            tint: "blue".into(),
            library: platform_library_filename("maitils_plugin_workspace_flow"),
            platforms: vec!["macos".into()],
            native_ui: Default::default(),
            permissions: vec![PluginPermission {
                id: "automation".into(),
                title: "Dock & Workspace Automation".into(),
                reason: "Reads and updates native macOS Dock layout preferences, toggles appearance/desktop/menu bar settings, launches or gently quits apps, and runs your configured workspace hooks.".into(),
            }],
            app_extension: None,
            contracts: vec![
                maitils_plugin_sdk::ContractEntry::automation_trigger(TriggerContribution {
                    id: "kuranne/workspace-flow.enter".into(),
                    label: "Workspace Entered".into(),
                    labels: BTreeMap::from([("th".into(), "เข้า Workspace".into())]),
                    group: "Workspace Flow".into(),
                    group_labels: BTreeMap::new(),
                    system_image: "rectangle.3.group".into(),
                    supports_target: true,
                    target_placeholder: Some("Optional Workspace ID (blank = any)".into()),
                    target_placeholders: BTreeMap::from([("th".into(), "กรองตาม Workspace ID (ว่าง = ทุกอัน)".into())]),
                }),
                maitils_plugin_sdk::ContractEntry::automation_trigger(TriggerContribution {
                    id: "kuranne/workspace-flow.exit".into(),
                    label: "Workspace Exited".into(),
                    labels: BTreeMap::from([("th".into(), "ออก Workspace".into())]),
                    group: "Workspace Flow".into(),
                    group_labels: BTreeMap::new(),
                    system_image: "rectangle.3.group".into(),
                    supports_target: true,
                    target_placeholder: Some("Optional Workspace ID (blank = any)".into()),
                    target_placeholders: BTreeMap::from([("th".into(), "กรองตาม Workspace ID (ว่าง = ทุกอัน)".into())]),
                }),
                maitils_plugin_sdk::ContractEntry::automation_trigger(TriggerContribution {
                    id: "kuranne/workspace-flow.dock.switch".into(),
                    label: "Dock Profile Switched".into(),
                    labels: BTreeMap::from([("th".into(), "เปลี่ยน Dock Profile".into())]),
                    group: "Workspace Flow".into(),
                    group_labels: BTreeMap::new(),
                    system_image: "rectangle.3.group".into(),
                    supports_target: true,
                    target_placeholder: Some("Optional Dock profile ID (blank = any)".into()),
                    target_placeholders: BTreeMap::from([("th".into(), "กรองตาม Dock Profile ID (ว่าง = ทุกอัน)".into())]),
                }),
                maitils_plugin_sdk::ContractEntry::automation_condition(ConditionContribution {
                id: "kuranne/workspace-flow.active".into(),
                label: "Active Workspace".into(),
                labels: BTreeMap::from([("th".into(), "Workspace ที่ใช้งานอยู่".into())]),
                value_kind: ConditionValueKind::String,
                value_placeholder: Some("coding".into()),
            }),
                maitils_plugin_sdk::ContractEntry::url_action("kuranne/workspace-flow", UrlActionContribution {
                    action: "enter".into(),
                    label: "Enter Workspace".into(),
                    labels: BTreeMap::from([("th".into(), "เข้า Workspace".into())]),
                    arg_placeholder: Some("workspace-id".into()),
                    example: "maitils://kuranne/workspace-flow/enter/coding".into(),
                }),
                maitils_plugin_sdk::ContractEntry::url_action("kuranne/workspace-flow", UrlActionContribution {
                    action: "toggle".into(),
                    label: "Toggle Workspace".into(),
                    labels: BTreeMap::from([("th".into(), "สลับ Workspace".into())]),
                    arg_placeholder: Some("workspace-id".into()),
                    example: "maitils://kuranne/workspace-flow/toggle/coding".into(),
                }),
                maitils_plugin_sdk::ContractEntry::url_action("kuranne/workspace-flow", UrlActionContribution {
                    action: "dock".into(),
                    label: "Switch Dock Profile".into(),
                    labels: BTreeMap::from([("th".into(), "เปลี่ยน Dock Profile".into())]),
                    arg_placeholder: Some("profile-id".into()),
                    example: "maitils://kuranne/workspace-flow/dock/dev".into(),
                }),
                maitils_plugin_sdk::ContractEntry::url_action("kuranne/workspace-flow", UrlActionContribution {
                    action: "switcher".into(),
                    label: "Open Switcher".into(),
                    labels: BTreeMap::from([("th".into(), "เปิด Switcher".into())]),
                    arg_placeholder: None,
                    example: "maitils://kuranne/workspace-flow/switcher".into(),
                }),
                maitils_plugin_sdk::ContractEntry::automation_action(AutomationActionContribution {
                    id: "kuranne/workspace-flow.enter_workspace".into(),
                    action: "enter_workspace".into(),
                    label: "Enter Workspace".into(),
                    labels: BTreeMap::from([("th".into(), "เข้า Workspace".into())]),
                    system_image: "rectangle.3.group".into(),
                    params: vec![AutomationParamSpec {
                        key: "workspace_id".into(),
                        label: "Workspace".into(),
                        labels: BTreeMap::from([("th".into(), "Workspace".into())]),
                        kind: AutomationParamKind::DynamicSelect,
                        required: true,
                        default_value: None,
                        placeholder: Some("coding".into()),
                        min: None,
                        max: None,
                        options: Vec::new(),
                        dynamic_source: Some("kuranne/workspace-flow.workspaces".into()),
                    }],
                }),
                maitils_plugin_sdk::ContractEntry::automation_action(AutomationActionContribution {
                    id: "kuranne/workspace-flow.toggle_workspace".into(),
                    action: "toggle_workspace".into(),
                    label: "Toggle Workspace".into(),
                    labels: BTreeMap::from([("th".into(), "สลับ Workspace".into())]),
                    system_image: "arrow.triangle.2.circlepath".into(),
                    params: vec![AutomationParamSpec {
                        key: "workspace_id".into(),
                        label: "Workspace".into(),
                        labels: BTreeMap::from([("th".into(), "Workspace".into())]),
                        kind: AutomationParamKind::DynamicSelect,
                        required: true,
                        default_value: None,
                        placeholder: Some("coding".into()),
                        min: None,
                        max: None,
                        options: Vec::new(),
                        dynamic_source: Some("kuranne/workspace-flow.workspaces".into()),
                    }],
                }),
                maitils_plugin_sdk::ContractEntry::automation_action(AutomationActionContribution {
                    id: "kuranne/workspace-flow.apply_dock".into(),
                    action: "apply_dock".into(),
                    label: "Apply Dock Profile".into(),
                    labels: BTreeMap::from([("th".into(), "ใช้ Dock Profile".into())]),
                    system_image: "dock.rectangle".into(),
                    params: vec![AutomationParamSpec {
                        key: "dock_profile".into(),
                        label: "Dock Profile".into(),
                        labels: BTreeMap::from([("th".into(), "Dock Profile".into())]),
                        kind: AutomationParamKind::DynamicSelect,
                        required: true,
                        default_value: None,
                        placeholder: Some("dev".into()),
                        min: None,
                        max: None,
                        options: Vec::new(),
                        dynamic_source: Some("kuranne/workspace-flow.dock_profiles".into()),
                    }],
                }),
                maitils_plugin_sdk::ContractEntry::automation_action(AutomationActionContribution {
                    id: "kuranne/workspace-flow.restore_dock".into(),
                    action: "restore_dock".into(),
                    label: "Restore Original Dock".into(),
                    labels: BTreeMap::from([("th".into(), "คืนค่า Dock เดิม".into())]),
                    system_image: "arrow.uturn.backward".into(),
                    params: Vec::new(),
                }),
                maitils_plugin_sdk::ContractEntry::service("kuranne/workspace-flow", ServiceContribution {
                    capability: "palette.widget".into(),
                    role: ServiceRole::Provider,
                    actions: vec!["get_widgets".into(), "invoke_widget_action".into()],
                }),
            ],
        }
    }

    fn render_ui(&self, ctx: &Value) -> UiPage {
        let loc = resolve_locale(ctx);
        let enabled = ctx_bool(ctx, "enabled", true);
        let active_dock = ctx_str(ctx, "active_dock_profile", t(loc, "Original / Unmanaged", &[("th", "ค่าเดิมของระบบ")]));
        let active_workspace = ctx_str(ctx, "active_workspace", t(loc, "None", &[("th", "ไม่มี")]));
        let last_action = ctx_str(ctx, "last_action_note", t(loc, "Idle", &[("th", "พร้อมใช้งาน")]));
        let status_is_warning = ctx_bool(ctx, "status_is_warning", false);
        let has_original_backup = ctx_bool(ctx, "has_original_backup", false);
        let show_switch_hud = ctx_bool(ctx, "show_switch_hud", true);
        let allow_shell_hooks = ctx_bool(ctx, "allow_shell_hooks", false);
        let allow_url_triggers = ctx_bool(ctx, "allow_url_triggers", false);

        let dock_profiles = ctx_str_vec(ctx, "dock_profiles");
        let selected_dock = ctx_str(ctx, "selected_dock_profile", "");
        let new_dock_name = ctx_str(ctx, "new_dock_profile_name", "");

        let mut dock_options: Vec<UiPickerOption> = dock_profiles
            .iter()
            .map(|id| UiPickerOption {
                value: id.clone(),
                label: id.clone(),
                system_image: None,
            })
            .collect();
        if dock_options.is_empty() {
            dock_options.push(UiPickerOption {
                value: String::new(),
                label: t(loc, "No profiles captured yet", &[("th", "ยังไม่มี Dock Profile")]).into(),
                system_image: None,
            });
        }
        let has_selected_dock = !selected_dock.is_empty() && dock_profiles.iter().any(|p| p == &selected_dock);

        let active_workspace_id = ctx_str(ctx, "active_workspace_id", "");
        let workspaces = ctx_str_vec(ctx, "workspaces");
        let selected_ws = ctx_str(ctx, "selected_workspace", "");
        let new_ws_name = ctx_str(ctx, "new_workspace_name", "");
        let ws_dock_profile = ctx_str(ctx, "workspace_dock_profile", "");
        let ws_toggle_mode = ctx_bool(ctx, "workspace_toggle_mode", true);
        let ws_dark_mode = ctx_str(ctx, "workspace_dark_mode", "keep");
        let ws_hide_desktop = ctx_str(ctx, "workspace_hide_desktop", "keep");
        let ws_dock_autohide = ctx_str(ctx, "workspace_dock_autohide", "keep");
        let ws_menubar_autohide = ctx_str(ctx, "workspace_menubar_autohide", "keep");
        let ws_keep_awake = ctx_str(ctx, "workspace_keep_awake", "keep");
        let has_selected_ws = !selected_ws.is_empty() && workspaces.iter().any(|w| w == &selected_ws);
        let is_selected_active = has_selected_ws && selected_ws == active_workspace_id;

        let mut ws_options: Vec<UiPickerOption> = workspaces
            .iter()
            .map(|id| UiPickerOption {
                value: id.clone(),
                label: id.clone(),
                system_image: None,
            })
            .collect();
        if ws_options.is_empty() {
            ws_options.push(UiPickerOption {
                value: String::new(),
                label: t(loc, "No workspaces created yet", &[("th", "ยังไม่มี Workspace")]).into(),
                system_image: None,
            });
        }

        let mut ws_dock_options = vec![UiPickerOption {
            value: String::new(),
            label: t(loc, "Keep Current Dock", &[("th", "คง Dock ปัจจุบัน")]).into(),
            system_image: None,
        }];
        for id in &dock_profiles {
            ws_dock_options.push(UiPickerOption {
                value: id.clone(),
                label: id.clone(),
                system_image: None,
            });
        }

        let mut workspace_rows = vec![
            UiRow::TextField {
                id: "new_workspace_name".into(),
                label: t(loc, "New Workspace", &[("th", "สร้าง Workspace ใหม่")]).into(),
                value: new_ws_name,
                placeholder: "e.g. coding, writing".into(),
                action_id: Some("create_workspace".into()),
                action_label: Some(t(loc, "Create", &[("th", "สร้าง")]).into()),
            },
            UiRow::Picker {
                id: "selected_workspace".into(),
                label: t(loc, "Workspace", &[("th", "Workspace")]).into(),
                value: if has_selected_ws { selected_ws.clone() } else { ws_options[0].value.clone() },
                segmented: false,
                options: ws_options,
            },
        ];

        if has_selected_ws {
            workspace_rows.extend([
                UiRow::Picker {
                    id: "workspace_dock_profile".into(),
                    label: t(loc, "Dock Profile", &[("th", "Dock Profile")]).into(),
                    value: if ws_dock_options.iter().any(|o| o.value == ws_dock_profile) {
                        ws_dock_profile
                    } else {
                        String::new()
                    },
                    segmented: false,
                    options: ws_dock_options,
                },
                UiRow::Toggle {
                    id: "workspace_toggle_mode".into(),
                    label: t(loc, "Toggle Mode", &[("th", "โหมด Toggle (เรียกซ้ำเพื่อปิด)")]).into(),
                    value: ws_toggle_mode,
                    info_text: Some(
                        t(
                            loc,
                            "When enabled, triggering the active workspace again gently quits its open_apps, runs exit hooks, and restores the previous Dock.",
                            &[(
                                "th",
                                "เมื่อเปิดไว้ การเรียก Workspace ที่กำลังใช้งานซ้ำจะปิดแอพใน open_apps แบบนุ่มนวล รัน exit hooks และคืน Dock ก่อนหน้า",
                            )],
                        )
                        .into(),
                    ),
                    path_preview: None,
                },
                UiRow::Picker {
                    id: "workspace_dark_mode".into(),
                    label: t(loc, "Appearance", &[("th", "ธีมสีระบบ")]).into(),
                    value: ws_dark_mode,
                    segmented: true,
                    options: vec![
                        UiPickerOption { value: "keep".into(), label: t(loc, "Keep", &[("th", "คงเดิม")]).into(), system_image: None },
                        UiPickerOption { value: "light".into(), label: t(loc, "Light", &[("th", "สว่าง")]).into(), system_image: None },
                        UiPickerOption { value: "dark".into(), label: t(loc, "Dark", &[("th", "มืด")]).into(), system_image: None },
                    ],
                },
                UiRow::Picker {
                    id: "workspace_hide_desktop".into(),
                    label: t(loc, "Desktop Icons", &[("th", "ไอคอน Desktop")]).into(),
                    value: ws_hide_desktop,
                    segmented: true,
                    options: vec![
                        UiPickerOption { value: "keep".into(), label: t(loc, "Keep", &[("th", "คงเดิม")]).into(), system_image: None },
                        UiPickerOption { value: "show".into(), label: t(loc, "Show", &[("th", "แสดง")]).into(), system_image: None },
                        UiPickerOption { value: "hide".into(), label: t(loc, "Hide", &[("th", "ซ่อน")]).into(), system_image: None },
                    ],
                },
                UiRow::Picker {
                    id: "workspace_dock_autohide".into(),
                    label: t(loc, "Dock Autohide", &[("th", "ซ่อน Dock อัตโนมัติ")]).into(),
                    value: ws_dock_autohide,
                    segmented: true,
                    options: vec![
                        UiPickerOption { value: "keep".into(), label: t(loc, "Keep", &[("th", "คงเดิม")]).into(), system_image: None },
                        UiPickerOption { value: "on".into(), label: t(loc, "On", &[("th", "เปิด")]).into(), system_image: None },
                        UiPickerOption { value: "off".into(), label: t(loc, "Off", &[("th", "ปิด")]).into(), system_image: None },
                    ],
                },
                UiRow::Picker {
                    id: "workspace_menubar_autohide".into(),
                    label: t(loc, "Menu Bar", &[("th", "แถบเมนู (Menu Bar)")]).into(),
                    value: ws_menubar_autohide,
                    segmented: false,
                    options: vec![
                        UiPickerOption::new("keep", t(loc, "Keep", &[("th", "คงเดิม")])),
                        UiPickerOption::new("never", t(loc, "Never Hide", &[("th", "ไม่ซ่อน")])),
                        UiPickerOption::new("always", t(loc, "Always Hide", &[("th", "ซ่อนตลอด")])),
                        UiPickerOption::new("fullscreen_only", t(loc, "Hide in Full Screen", &[("th", "ซ่อนตอนเต็มจอ")])),
                        UiPickerOption::new("desktop_only", t(loc, "Hide on Desktop", &[("th", "ซ่อนบนเดสก์ท็อป")])),
                    ],
                },
                UiRow::Picker {
                    id: "workspace_keep_awake".into(),
                    label: t(loc, "Keep Awake", &[("th", "กันเครื่องหลับ (Keep Awake)")]).into(),
                    value: ws_keep_awake,
                    segmented: false,
                    options: vec![
                        UiPickerOption::new("keep", t(loc, "Keep", &[("th", "คงเดิม")])),
                        UiPickerOption::new("off", t(loc, "Off", &[("th", "ปิด")])),
                        UiPickerOption::new("on", t(loc, "On", &[("th", "เปิด")])),
                        UiPickerOption::new("on_closed_lid", t(loc, "On + Closed-Lid", &[("th", "เปิด + โหมดปิดฝา")])),
                    ],
                },
            ]);
        }

        workspace_rows.push((UiRow::ActionBar {
            leading: vec![
                UiActionButton {
                    id: "apply_workspace".into(),
                    label: t(loc, "Apply", &[("th", "ใช้งาน")]).into(),
                    disabled: !has_selected_ws,
                },
                UiActionButton {
                    id: "update_workspace_from_current".into(),
                    label: t(loc, "Update from Current", &[("th", "อัปเดตจากค่าปัจจุบัน")]).into(),
                    disabled: !has_selected_ws,
                },
                UiActionButton {
                    id: "open_workspace_toml".into(),
                    label: t(loc, "Edit TOML…", &[("th", "แก้ไฟล์ TOML…")]).into(),
                    disabled: !has_selected_ws,
                },
                UiActionButton {
                    id: "delete_workspace".into(),
                    label: t(loc, "Delete", &[("th", "ลบ")]).into(),
                    disabled: !has_selected_ws,
                },
            ],
            trailing: vec![
                UiActionButton {
                    id: "close_active_workspace".into(),
                    label: t(loc, "Close", &[("th", "ปิด")]).into(),
                    disabled: !is_selected_active,
                },
                UiActionButton {
                    id: "reveal_workspaces_dir".into(),
                    label: t(loc, "Reveal Folder", &[("th", "เปิดโฟลเดอร์")]).into(),
                    disabled: false,
                },
            ],
        }).into());

        UiPage {
            title: "Workspace Flow".into(),
            subtitle: t(
                loc,
                "Reusable macOS Dock profiles and Bunch-style TOML workspaces.",
                &[("th", "สลับ Dock Profile ของ macOS และจัดชุดแอพแบบ Bunch ด้วยไฟล์ TOML")],
            )
            .into(),
            system_image: "rectangle.3.group".into(),
            tint: "blue".into(),
            help_text: t(
                loc,
                "Dock Profiles and Workspaces are decoupled so multiple workspaces can reuse the same Dock layout. Edit each workspace TOML to configure open_apps, quit_apps, open_urls, open_paths, and enter/exit hooks.",
                &[(
                    "th",
                    "Dock Profile และ Workspace แยกออกจากกันเพื่อให้หลาย Workspace ใช้ Dock เดียวกันได้ เปิดแก้ไฟล์ TOML ของแต่ละ Workspace เพื่อตั้ง open_apps, quit_apps, open_urls, open_paths และ enter/exit hooks",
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
                            label: t(loc, "Active Dock Profile", &[("th", "Dock Profile ที่ใช้อยู่")]).into(),
                            value: active_dock,
                            is_warning: false,
                            monospace: false,
                        }).into(),
(UiRow::Status {
                            label: t(loc, "Active Workspace", &[("th", "Workspace ที่เปิดอยู่")]).into(),
                            value: active_workspace,
                            is_warning: false,
                            monospace: false,
                        }).into(),
(UiRow::Status {
                            label: t(loc, "Last Action", &[("th", "การทำงานล่าสุด")]).into(),
                            value: last_action,
                            is_warning: status_is_warning,
                            monospace: false,
                        }).into(),
],
                },
                UiSection {
                    title: Some(t(loc, "Dock Profiles", &[("th", "Dock Profiles")]).into()),
                    info_text: Some(
                        t(
                            loc,
                            "Arrange your macOS Dock the way you want, enter a profile name, and click Capture. Your original Dock is backed up automatically before switching.",
                            &[(
                                "th",
                                "จัดเรียง Dock จริงของ macOS ตามต้องการ ใส่ชื่อโปรไฟล์ แล้วกด Capture ระบบจะสำรอง Dock เดิมให้อัตโนมัติก่อนสลับ",
                            )],
                        )
                        .into(),
                    ),
                    rows: vec![
(UiRow::TextField {
                            id: "new_dock_profile_name".into(),
                            label: t(loc, "New Profile", &[("th", "สร้างโปรไฟล์ใหม่")]).into(),
                            value: new_dock_name,
                            placeholder: "e.g. coding, focus".into(),
                            action_id: Some("capture_dock_profile".into()),
                            action_label: Some(t(loc, "Capture", &[("th", "บันทึก Dock")]).into()),
                        }).into(),
(UiRow::Picker {
                            id: "selected_dock_profile".into(),
                            label: t(loc, "Saved Profile", &[("th", "โปรไฟล์ที่บันทึกไว้")]).into(),
                            value: if has_selected_dock { selected_dock } else { dock_options[0].value.clone() },
                            segmented: false,
                            options: dock_options,
                        }).into(),
(UiRow::ActionBar {
                            leading: vec![
                                UiActionButton {
                                    id: "apply_dock_profile".into(),
                                    label: t(loc, "Apply Dock", &[("th", "ใช้งาน Dock")]).into(),
                                    disabled: !has_selected_dock,
                                },
                                UiActionButton {
                                    id: "update_dock_profile".into(),
                                    label: t(loc, "Update from Current", &[("th", "อัปเดตจากปัจจุบัน")]).into(),
                                    disabled: !has_selected_dock,
                                },
                                UiActionButton {
                                    id: "delete_dock_profile".into(),
                                    label: t(loc, "Delete", &[("th", "ลบ")]).into(),
                                    disabled: !has_selected_dock,
                                },
                            ],
                            trailing: vec![
                                UiActionButton {
                                    id: "add_dock_spacer".into(),
                                    label: t(loc, "Add Spacer", &[("th", "เพิ่มช่องว่าง")]).into(),
                                    disabled: false,
                                },
                                UiActionButton {
                                    id: "restore_original_dock".into(),
                                    label: t(loc, "Restore Original", &[("th", "คืนค่าเดิม")]).into(),
                                    disabled: !has_original_backup,
                                },
                            ],
                        }).into(),
],
                },
                UiSection {
                    title: Some(t(loc, "Workspaces", &[("th", "Workspaces")]).into()),
                    info_text: Some(
                        t(
                            loc,
                            "Each workspace is stored as a readable TOML file under ~/.config/maitils/workspaces/. Link any Dock Profile or choose Keep Current.",
                            &[(
                                "th",
                                "แต่ละ Workspace เก็บเป็นไฟล์ TOML ใน ~/.config/maitils/workspaces/ เลือกผูก Dock Profile หรือคง Dock เดิมได้",
                            )],
                        )
                        .into(),
                    ),
                    rows: workspace_rows.into_iter().map(Into::into).collect(),
                },
                UiSection {
                    title: Some(t(loc, "Behavior & Notifications", &[("th", "พฤติกรรมและการแจ้งเตือน")]).into()),
                    info_text: None,
                    rows: vec![
(UiRow::Toggle {
                            id: "allow_url_triggers".into(),
                            label: t(loc, "Allow URL Scheme Triggers", &[("th", "อนุญาตการสั่งงานผ่านลิงก์ URL")]).into(),
                            value: allow_url_triggers,
                            info_text: Some(
                                t(
                                    loc,
                                    "Allows external apps and links to trigger maitils://kuranne/workspace-flow/enter|toggle|dock|switcher actions. Disabled by default; shell hooks never run from URL triggers.",
                                    &[(
                                        "th",
                                        "อนุญาตให้แอพหรือลิงก์ภายนอกเรียกใช้ maitils://kuranne/workspace-flow/enter|toggle|dock|switcher ได้ (ปิดไว้เป็นค่าเริ่มต้น และจะไม่รัน shell hooks จากลิงก์ URL)",
                                    )],
                                )
                                .into(),
                            ),
                            path_preview: None,
                        }).into(),
(UiRow::Toggle {
                            id: "allow_shell_hooks".into(),
                            label: t(loc, "Allow Shell Hooks", &[("th", "อนุญาตการรัน Shell Hooks")]).into(),
                            value: allow_shell_hooks,
                            info_text: Some(
                                t(
                                    loc,
                                    "When enabled, on_enter_shell and on_exit_shell commands in workspace TOML files run via /bin/zsh -lc. Disabled by default for safety.",
                                    &[(
                                        "th",
                                        "เมื่อเปิดไว้ คำสั่ง on_enter_shell และ on_exit_shell ในไฟล์ TOML ของ Workspace จะทำงานผ่าน /bin/zsh -lc (ปิดไว้เป็นค่าเริ่มต้นเพื่อความปลอดภัย)",
                                    )],
                                )
                                .into(),
                            ),
                            path_preview: None,
                        }).into(),
(UiRow::Toggle {
                            id: "show_switch_hud".into(),
                            label: t(loc, "Show HUD Above Dock", &[("th", "แสดงแถบแจ้งเตือนเหนือ Dock")]).into(),
                            value: show_switch_hud,
                            info_text: Some(
                                t(
                                    loc,
                                    "Displays a brief Liquid Glass pill above the Dock when switching a Workspace or Dock Profile.",
                                    &[("th", "แสดงแถบ Liquid Glass ขนาดเล็กเหนือ Dock ชั่วคราวเมื่อสลับ Workspace หรือ Dock Profile")],
                                )
                                .into(),
                            ),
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
            UiEvent::SetBool { id, value }
                if id == "workspace_toggle_mode"
                    || id == "show_switch_hud"
                    || id == "allow_shell_hooks"
                    || id == "allow_url_triggers" =>
            {
                PluginActionResponse::single(HostEffect::SetField {
                    key: id,
                    value: json!(value),
                })
            }
            UiEvent::SetString { id, value } => match id.as_str() {
                "new_dock_profile_name"
                | "selected_dock_profile"
                | "new_workspace_name"
                | "selected_workspace"
                | "workspace_dock_profile"
                | "workspace_dark_mode"
                | "workspace_hide_desktop"
                | "workspace_dock_autohide"
                | "workspace_menubar_autohide"
                | "workspace_keep_awake" => PluginActionResponse::single(HostEffect::SetField {
                    key: id,
                    value: json!(value),
                }),
                _ => PluginActionResponse::none(),
            },
            UiEvent::TriggerAction { id } => match id.as_str() {
                "capture_dock_profile"
                | "apply_dock_profile"
                | "update_dock_profile"
                | "delete_dock_profile"
                | "add_dock_spacer"
                | "restore_original_dock"
                | "create_workspace"
                | "apply_workspace"
                | "update_workspace_from_current"
                | "close_active_workspace"
                | "trigger_workspace"
                | "open_workspace_toml"
                | "reveal_workspaces_dir"
                | "delete_workspace" => {
                    PluginActionResponse::single(HostEffect::CapabilityAction { action: id })
                }
                _ => PluginActionResponse::none(),
            },
            UiEvent::ResetDefaults => PluginActionResponse::single(HostEffect::ResetDefaults),
            _ => PluginActionResponse::none(),
        }
    }
}

export_maitils_plugin!(WorkspaceFlowPlugin);

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn manifest_declares_categories_and_permission() {
        let manifest = WorkspaceFlowPlugin::manifest();
        assert_eq!(manifest.id, "kuranne/workspace-flow");
        assert_eq!(manifest.name, "Workspace Flow");
        assert_eq!(
            manifest.resolved_categories(),
            vec!["Productivity", "Automation", "System"]
        );
        assert_eq!(manifest.plugin_api_version, PLUGIN_API_VERSION);
        assert_eq!(manifest.permissions.len(), 1);
    }

    #[test]
    fn renders_dock_profiles_and_workspaces_and_routes_actions() {
        let page = (WorkspaceFlowPlugin).render_ui(&json!({
            "enabled": true,
            "dock_profiles": ["coding", "focus"],
            "selected_dock_profile": "coding",
            "has_original_backup": true,
            "workspaces": ["rust"],
            "selected_workspace": "rust",
            "workspace_dock_profile": "coding"
        }));
        assert_eq!(page.title, "Workspace Flow");
        assert_eq!(page.sections.len(), 4);

        let resp = (WorkspaceFlowPlugin).handle_event(&json!({}), (UiEvent::TriggerAction {
                id: "trigger_workspace".into(),
            }).to_envelope());
        assert_eq!(
            resp.effects,
            vec![HostEffect::CapabilityAction {
                action: "trigger_workspace".into(),
            }.into()]
        );

        let hud_resp = (WorkspaceFlowPlugin).handle_event(&json!({}), (UiEvent::SetBool {
                id: "show_switch_hud".into(),
                value: false,
            }).to_envelope());
        assert_eq!(
            hud_resp.effects,
            vec![HostEffect::SetField {
                key: "show_switch_hud".into(),
                value: json!(false),
            }.into()]
        );

        let hook_resp = (WorkspaceFlowPlugin).handle_event(&json!({}), (UiEvent::SetBool {
                id: "allow_shell_hooks".into(),
                value: true,
            }).to_envelope());
        assert_eq!(
            hook_resp.effects,
            vec![HostEffect::SetField {
                key: "allow_shell_hooks".into(),
                value: json!(true),
            }.into()]
        );

        let url_resp = (WorkspaceFlowPlugin).handle_event(&json!({}), (UiEvent::SetBool {
                id: "allow_url_triggers".into(),
                value: true,
            }).to_envelope());
        assert_eq!(
            url_resp.effects,
            vec![HostEffect::SetField {
                key: "allow_url_triggers".into(),
                value: json!(true),
            }.into()]
        );

        let has_menubar_picker = page.sections[2].rows.iter().any(|r| {
            r.kind == maitils_plugin_sdk::ui_kinds::PICKER
                && r.payload["id"] == "workspace_menubar_autohide"
                && r.payload["segmented"] == false
                && r.payload["options"].as_array().map(|a| a.len()) == Some(5)
        });
        assert!(has_menubar_picker);

        let mb_resp = (WorkspaceFlowPlugin).handle_event(&json!({}), (UiEvent::SetString {
                id: "workspace_menubar_autohide".into(),
                value: "fullscreen_only".into(),
            }).to_envelope());
        assert_eq!(
            mb_resp.effects,
            vec![HostEffect::SetField {
                key: "workspace_menubar_autohide".into(),
                value: json!("fullscreen_only"),
            }.into()]
        );

        let has_keep_awake_picker = page.sections[2].rows.iter().any(|r| {
            r.kind == maitils_plugin_sdk::ui_kinds::PICKER
                && r.payload["id"] == "workspace_keep_awake"
                && r.payload["segmented"] == false
                && r.payload["options"].as_array().map(|a| a.len()) == Some(4)
        });
        assert!(has_keep_awake_picker);

        let ka_resp = (WorkspaceFlowPlugin).handle_event(&json!({}), (UiEvent::SetString {
                id: "workspace_keep_awake".into(),
                value: "on_closed_lid".into(),
            }).to_envelope());
        assert_eq!(
            ka_resp.effects,
            vec![HostEffect::SetField {
                key: "workspace_keep_awake".into(),
                value: json!("on_closed_lid"),
            }.into()]
        );

        let action_ids: Vec<String> = page.sections[2]
            .rows
            .iter()
            .filter(|r| r.kind == maitils_plugin_sdk::ui_kinds::ACTION_BAR)
            .flat_map(|r| {
                let mut ids = Vec::new();
                for k in ["leading", "trailing"] {
                    if let Some(arr) = r.payload[k].as_array() {
                        for b in arr {
                            if let Some(id) = b["id"].as_str() {
                                ids.push(id.to_string());
                            }
                        }
                    }
                }
                ids
            })
            .collect();
        assert!(action_ids.contains(&"apply_workspace".to_string()));
        assert!(action_ids.contains(&"update_workspace_from_current".to_string()));
        assert!(action_ids.contains(&"close_active_workspace".to_string()));

        for act in ["apply_workspace", "update_workspace_from_current", "close_active_workspace"] {
            let r = (WorkspaceFlowPlugin).handle_event(&json!({}), (UiEvent::TriggerAction { id: act.into() }).to_envelope());
            assert_eq!(r.effects, vec![HostEffect::CapabilityAction { action: act.into() }.into()]);
        }
    }
}
