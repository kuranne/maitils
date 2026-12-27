//! Pure-Rust `Workspace Flow` plugin combining DockFlow-style Dock Profiles
//! and Bunch-style TOML Workspaces with reusable triggers.

pub mod schema;

use maitils_plugin_sdk::{
    export_maitils_plugin, platform_library_filename, resolve_locale, t, HostEffect,
    MaitilsPlugin, PluginActionResponse, PluginManifest, PluginPermission, UiActionButton,
    UiEvent, UiPage, UiPickerOption, UiRow, UiSection, PLUGIN_API_VERSION,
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
    fn manifest() -> PluginManifest {
        PluginManifest {
            id: "workspace-flow".into(),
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
                reason: "Reads and updates native macOS Dock layout preferences, toggles appearance/desktop settings, launches or gently quits apps, and runs your configured workspace hooks.".into(),
            }],
            app_extension: None,
        }
    }

    fn render_ui(ctx: &Value) -> UiPage {
        let loc = resolve_locale(ctx);
        let enabled = ctx_bool(ctx, "enabled", true);
        let active_dock = ctx_str(ctx, "active_dock_profile", t(loc, "Original / Unmanaged", &[("th", "ค่าเดิมของระบบ")]));
        let active_workspace = ctx_str(ctx, "active_workspace", t(loc, "None", &[("th", "ไม่มี")]));
        let last_action = ctx_str(ctx, "last_action_note", t(loc, "Idle", &[("th", "พร้อมใช้งาน")]));
        let status_is_warning = ctx_bool(ctx, "status_is_warning", false);
        let has_original_backup = ctx_bool(ctx, "has_original_backup", false);

        let dock_profiles = ctx_str_vec(ctx, "dock_profiles");
        let selected_dock = ctx_str(ctx, "selected_dock_profile", "");
        let new_dock_name = ctx_str(ctx, "new_dock_profile_name", "");

        let mut dock_options: Vec<UiPickerOption> = dock_profiles
            .iter()
            .map(|id| UiPickerOption {
                value: id.clone(),
                label: id.clone(),
            })
            .collect();
        if dock_options.is_empty() {
            dock_options.push(UiPickerOption {
                value: String::new(),
                label: t(loc, "No profiles captured yet", &[("th", "ยังไม่มี Dock Profile")]).into(),
            });
        }

        let has_selected_dock = !selected_dock.is_empty() && dock_profiles.iter().any(|p| p == &selected_dock);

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
                "Captures only Dock layout and appearance keys (persistent apps, others, autohide, icon size, orientation, magnification) without touching Hot Corners or Mission Control. An original backup is created automatically before the first switch.",
                &[(
                    "th",
                    "บันทึกเฉพาะโครงสร้างและลักษณะของ Dock (แอพ, โฟลเดอร์, autohide, ขนาดไอคอน, ตำแหน่ง, magnification) โดยไม่แตะ Hot Corners หรือ Mission Control และสำรอง Dock เดิมอัตโนมัติก่อนสลับครั้งแรก",
                )],
            )
            .into(),
            enabled,
            sections: vec![
                UiSection {
                    title: Some(t(loc, "Status", &[("th", "สถานะ")]).into()),
                    info_text: None,
                    rows: vec![
                        UiRow::Status {
                            label: t(loc, "Active Dock Profile", &[("th", "Dock Profile ที่ใช้อยู่")]).into(),
                            value: active_dock,
                            is_warning: false,
                            monospace: false,
                        },
                        UiRow::Status {
                            label: t(loc, "Active Workspace", &[("th", "Workspace ที่เปิดอยู่")]).into(),
                            value: active_workspace,
                            is_warning: false,
                            monospace: false,
                        },
                        UiRow::Status {
                            label: t(loc, "Last Action", &[("th", "การทำงานล่าสุด")]).into(),
                            value: last_action,
                            is_warning: status_is_warning,
                            monospace: false,
                        },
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
                        UiRow::TextField {
                            id: "new_dock_profile_name".into(),
                            label: t(loc, "New Profile", &[("th", "สร้างโปรไฟล์ใหม่")]).into(),
                            value: new_dock_name,
                            placeholder: "e.g. coding, focus".into(),
                            action_id: Some("capture_dock_profile".into()),
                            action_label: Some(t(loc, "Capture", &[("th", "บันทึก Dock")]).into()),
                        },
                        UiRow::Picker {
                            id: "selected_dock_profile".into(),
                            label: t(loc, "Saved Profile", &[("th", "โปรไฟล์ที่บันทึกไว้")]).into(),
                            value: if has_selected_dock { selected_dock } else { dock_options[0].value.clone() },
                            segmented: false,
                            options: dock_options,
                        },
                        UiRow::ActionBar {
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
                        },
                    ],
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
            UiEvent::SetString { id, value } => match id.as_str() {
                "new_dock_profile_name" | "selected_dock_profile" => {
                    PluginActionResponse::single(HostEffect::SetField {
                        key: id,
                        value: json!(value),
                    })
                }
                _ => PluginActionResponse::none(),
            },
            UiEvent::TriggerAction { id } => match id.as_str() {
                "capture_dock_profile"
                | "apply_dock_profile"
                | "update_dock_profile"
                | "delete_dock_profile"
                | "add_dock_spacer"
                | "restore_original_dock" => {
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
        assert_eq!(manifest.id, "workspace-flow");
        assert_eq!(manifest.name, "Workspace Flow");
        assert_eq!(
            manifest.resolved_categories(),
            vec!["Productivity", "Automation", "System"]
        );
        assert_eq!(manifest.plugin_api_version, PLUGIN_API_VERSION);
        assert_eq!(manifest.permissions.len(), 1);
    }

    #[test]
    fn renders_dock_profiles_and_routes_actions() {
        let page = WorkspaceFlowPlugin::render_ui(&json!({
            "enabled": true,
            "dock_profiles": ["coding", "focus"],
            "selected_dock_profile": "coding",
            "has_original_backup": true
        }));
        assert_eq!(page.title, "Workspace Flow");
        assert_eq!(page.sections.len(), 2);

        let resp = WorkspaceFlowPlugin::handle_event(
            &json!({}),
            UiEvent::TriggerAction {
                id: "capture_dock_profile".into(),
            },
        );
        assert_eq!(
            resp.effects,
            vec![HostEffect::CapabilityAction {
                action: "capture_dock_profile".into(),
            }]
        );
    }
}
