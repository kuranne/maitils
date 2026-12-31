//! Pure-Rust `Keep Awake` plugin running entirely on generic host capabilities
//! (`GenericPureRustCapability`, `UiOverlayList`, `KeepAwake`, and generic TOML storage).

use std::collections::BTreeMap;

use maitils_plugin_sdk::{
    export_maitils_plugin, platform_library_filename, resolve_locale, t,
    AutomationActionContribution, AutomationParamKind, AutomationParamSpec, HostEffect,
    LocalizedOption, MaitilsPlugin, OverrideRestoreMode, PluginActionResponse, PluginManifest,
    PluginPermission, ServiceContribution, ServiceRole, UiActionButton, UiEvent, UiOverlayItem,
    UiOverlayList, UiPage, UiPickerOption, UiRow, UiSection, UrlActionContribution,
    WorkspaceOverrideContribution, PLUGIN_API_VERSION,
};
use serde_json::{json, Value};

const DEFAULT_LOW_BATTERY_CUTOFF: i64 = 20;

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

fn keep_awake_effect(
    active: bool,
    minutes: i64,
    allow_display_sleep: bool,
    prevent_lid_sleep: bool,
    only_on_ac_power: bool,
    low_battery_cutoff: i64,
) -> maitils_plugin_sdk::HostEffectEnvelope {
    let opt_minutes = if minutes > 0 {
        Some(minutes as u64)
    } else {
        None
    };
    HostEffect::KeepAwake {
        active,
        minutes: opt_minutes,
        allow_display_sleep,
        prevent_lid_sleep,
        only_on_ac_power,
        low_battery_cutoff: low_battery_cutoff.clamp(0, 95) as u8,
    }
    .into()
}

fn build_quick_picker(loc: &str) -> UiOverlayList {
    UiOverlayList {
        title: t(loc, "Keep Awake Duration", &[("th", "ระยะเวลาเปิดกันหลับ")]).into(),
        placeholder: t(loc, "Choose a duration…", &[("th", "เลือกระยะเวลา…")]).into(),
        items: vec![
            UiOverlayItem {
                id: "indefinite".into(),
                title: t(loc, "Indefinitely", &[("th", "ไม่จำกัดเวลา")]).into(),
                subtitle: Some(
                    t(
                        loc,
                        "Stay awake until turned off manually",
                        &[("th", "เปิดค้างไว้จนกว่าจะปิดเอง")],
                    )
                    .into(),
                ),
                badge: Some("∞".into()),
                system_image: Some("infinity".into()),
            },
            UiOverlayItem {
                id: "15".into(),
                title: t(loc, "15 Minutes", &[("th", "15 นาที")]).into(),
                subtitle: Some(
                    t(
                        loc,
                        "Quick focus or short download",
                        &[("th", "โฟกัสสั้นๆ หรือดาวน์โหลดไฟล์")],
                    )
                    .into(),
                ),
                badge: Some("15m".into()),
                system_image: Some("timer".into()),
            },
            UiOverlayItem {
                id: "30".into(),
                title: t(loc, "30 Minutes", &[("th", "30 นาที")]).into(),
                subtitle: Some(
                    t(
                        loc,
                        "Presentation or meeting",
                        &[("th", "พรีเซนต์หรือประชุม")],
                    )
                    .into(),
                ),
                badge: Some("30m".into()),
                system_image: Some("timer".into()),
            },
            UiOverlayItem {
                id: "60".into(),
                title: t(loc, "1 Hour", &[("th", "1 ชั่วโมง")]).into(),
                subtitle: Some(
                    t(
                        loc,
                        "Build, upload, or render task",
                        &[("th", "งาน build, อัปโหลด หรือ render")],
                    )
                    .into(),
                ),
                badge: Some("1h".into()),
                system_image: Some("clock".into()),
            },
            UiOverlayItem {
                id: "120".into(),
                title: t(loc, "2 Hours", &[("th", "2 ชั่วโมง")]).into(),
                subtitle: Some(t(loc, "Extended session", &[("th", "ใช้งานต่อเนื่อง")]).into()),
                badge: Some("2h".into()),
                system_image: Some("clock".into()),
            },
            UiOverlayItem {
                id: "240".into(),
                title: t(loc, "4 Hours", &[("th", "4 ชั่วโมง")]).into(),
                subtitle: Some(
                    t(loc, "Long background job", &[("th", "งานพื้นหลังระยะยาว")]).into(),
                ),
                badge: Some("4h".into()),
                system_image: Some("clock".into()),
            },
            UiOverlayItem {
                id: "off".into(),
                title: t(loc, "Turn Off", &[("th", "ปิด")]).into(),
                subtitle: Some(
                    t(
                        loc,
                        "Allow your Mac to sleep normally",
                        &[("th", "ปล่อยให้ Mac หลับตามปกติ")],
                    )
                    .into(),
                ),
                badge: Some(t(loc, "Off", &[("th", "ปิด")]).into()),
                system_image: Some("moon.zzz".into()),
            },
        ],
    }
}

impl MaitilsPlugin for KeepAwakePlugin {
    fn create(_host: maitils_plugin_sdk::HostHandle) -> Self {
        Self
    }

    fn manifest() -> PluginManifest {
        PluginManifest {
            id: "kuranne/keep-awake".into(),
            name: "Keep Awake".into(),
            category: "System".into(),
            categories: vec!["System".into(), "Power".into()],
            version: env!("CARGO_PKG_VERSION").into(),
            plugin_api_version: PLUGIN_API_VERSION,
            summary: "Prevents your Mac from sleeping (including optional closed-lid mode with battery/AC guards) using native power assertions and pmset.".into(),
            system_image: "cup.and.saucer".into(),
            tint: "green".into(),
            library: platform_library_filename("maitils_plugin_keep_awake"),
            platforms: vec!["macos".into()],
            native_ui: Default::default(),
            permissions: vec![PluginPermission {
                id: "power_assertion".into(),
                title: "Prevent System Sleep".into(),
                reason: "Creates a macOS IOPMAssertion to keep your Mac awake, and optionally requests admin privileges for closed-lid pmset disablesleep.".into(),
            }],
            app_extension: None,
            contracts: vec![
                maitils_plugin_sdk::ContractEntry::url_action("kuranne/keep-awake", UrlActionContribution {
                    action: "on".into(),
                    label: "Keep Awake On".into(),
                    labels: BTreeMap::from([("th".into(), "เปิด Keep Awake".into())]),
                    arg_placeholder: None,
                    example: "maitils://kuranne/keep-awake/on".into(),
                }),
                maitils_plugin_sdk::ContractEntry::url_action("kuranne/keep-awake", UrlActionContribution {
                    action: "off".into(),
                    label: "Keep Awake Off".into(),
                    labels: BTreeMap::from([("th".into(), "ปิด Keep Awake".into())]),
                    arg_placeholder: None,
                    example: "maitils://kuranne/keep-awake/off".into(),
                }),
                maitils_plugin_sdk::ContractEntry::url_action("kuranne/keep-awake", UrlActionContribution {
                    action: "toggle".into(),
                    label: "Toggle Keep Awake".into(),
                    labels: BTreeMap::from([("th".into(), "สลับ Keep Awake".into())]),
                    arg_placeholder: None,
                    example: "maitils://kuranne/keep-awake/toggle".into(),
                }),
                maitils_plugin_sdk::ContractEntry::url_action("kuranne/keep-awake", UrlActionContribution {
                    action: "closed-lid".into(),
                    label: "Keep Awake + Closed-Lid".into(),
                    labels: BTreeMap::from([("th".into(), "เปิด Keep Awake + โหมดปิดฝา".into())]),
                    arg_placeholder: None,
                    example: "maitils://kuranne/keep-awake/closed-lid".into(),
                }),
                maitils_plugin_sdk::ContractEntry::automation_action(AutomationActionContribution {
                    id: "kuranne/keep-awake.set_mode".into(),
                    action: "set_mode".into(),
                    label: "Set Keep Awake Mode".into(),
                    labels: BTreeMap::from([("th".into(), "ตั้งค่าโหมด Keep Awake".into())]),
                    system_image: "cup.and.saucer.fill".into(),
                    params: vec![AutomationParamSpec {
                        key: "mode".into(),
                        label: "Mode".into(),
                        labels: BTreeMap::from([("th".into(), "โหมด".into())]),
                        kind: AutomationParamKind::Select,
                        required: true,
                        default_value: Some(json!("indefinite")),
                        placeholder: None,
                        min: None,
                        max: None,
                        options: vec![
                            LocalizedOption::with_th("indefinite", "Indefinite", "ไม่จำกัดเวลา"),
                            LocalizedOption::with_th("closed_lid", "Closed-Lid", "โหมดปิดฝา"),
                            LocalizedOption::with_th("15m", "15 Minutes", "15 นาที"),
                            LocalizedOption::with_th("30m", "30 Minutes", "30 นาที"),
                            LocalizedOption::with_th("1h", "1 Hour", "1 ชั่วโมง"),
                            LocalizedOption::with_th("2h", "2 Hours", "2 ชั่วโมง"),
                        ],
                        dynamic_source: None,
                    }],
                }),
                maitils_plugin_sdk::ContractEntry::automation_action(AutomationActionContribution {
                    id: "kuranne/keep-awake.off".into(),
                    action: "off".into(),
                    label: "Turn Keep Awake Off".into(),
                    labels: BTreeMap::from([("th".into(), "ปิด Keep Awake".into())]),
                    system_image: "cup.and.saucer".into(),
                    params: Vec::new(),
                }),
                maitils_plugin_sdk::ContractEntry::workspace_override(WorkspaceOverrideContribution {
                id: "kuranne/keep-awake.mode".into(),
                label: "Keep Awake".into(),
                labels: BTreeMap::from([("th".into(), "กันเครื่องหลับ (Keep Awake)".into())]),
                group: "Power".into(),
                group_labels: BTreeMap::from([("th".into(), "พลังงาน".into())]),
                restore_mode: OverrideRestoreMode::SnapshotStack,
                default_value: "keep".into(),
                options: vec![
                    LocalizedOption::with_th("keep", "Keep", "คงเดิม"),
                    LocalizedOption::with_th("off", "Off", "ปิด"),
                    LocalizedOption::with_th("on", "On", "เปิด"),
                    LocalizedOption::with_th("on_closed_lid", "On + Closed-Lid", "เปิด + โหมดปิดฝา"),
                ],
                dynamic_source: None,
            }),
                maitils_plugin_sdk::ContractEntry::service("kuranne/keep-awake", ServiceContribution {
                capability: "power.keep_awake".into(),
                role: ServiceRole::Provider,
                actions: vec!["acquire".into(), "release".into(), "current".into()],
            }),
                maitils_plugin_sdk::ContractEntry::service("kuranne/keep-awake", ServiceContribution {
                capability: "palette.widget".into(),
                role: ServiceRole::Provider,
                actions: vec![
                    "get_widgets".into(),
                    "query_widget".into(),
                    "invoke_widget_action".into(),
                ],
            }),
            ],
        }
    }

    fn render_ui(&self, ctx: &Value) -> UiPage {
        let loc = resolve_locale(ctx);
        let active = ctx_bool(ctx, "keep_awake_active", ctx_bool(ctx, "enabled", false));
        let status_summary = ctx_str(
            ctx,
            "keep_awake_status",
            if active {
                t(loc, "Active · Indefinite", &[("th", "ทำงานอยู่ · ไม่จำกัดเวลา")])
            } else {
                t(loc, "Inactive", &[("th", "ไม่ได้ทำงาน")])
            },
        );
        let allow_display_sleep = ctx_bool(ctx, "allow_display_sleep", true);
        let allow_url_triggers = ctx_bool(ctx, "allow_url_triggers", false);
        let prevent_lid_sleep = ctx_bool(ctx, "prevent_lid_sleep", false);
        let only_on_ac_power = ctx_bool(ctx, "only_on_ac_power", false);
        let low_battery_cutoff =
            ctx_i64(ctx, "low_battery_cutoff", DEFAULT_LOW_BATTERY_CUTOFF).clamp(0, 95);
        let duration_minutes = ctx_i64(ctx, "duration_minutes", 0).clamp(0, 1440);
        let duration_preset = ctx_str(
            ctx,
            "duration_preset",
            duration_minutes_to_preset(duration_minutes),
        );
        let closed_lid_status = ctx_str(
            ctx,
            "closed_lid_status",
            if prevent_lid_sleep {
                t(
                    loc,
                    "Ready (Starts with Keep Awake)",
                    &[("th", "พร้อม (เริ่มพร้อม Keep Awake)")],
                )
            } else {
                t(loc, "Off", &[("th", "ปิด")])
            },
        );
        let closed_lid_is_warning = ctx_bool(ctx, "closed_lid_is_warning", false);
        let needs_sleep_restore = ctx_bool(ctx, "needs_sleep_restore", false);
        let has_passwordless_pmset = ctx_bool(ctx, "has_passwordless_pmset", false);
        let sudoers_rule_installed = ctx_bool(ctx, "sudoers_rule_installed", false);
        let config_path = ctx_str(ctx, "config_path", "");

        let lid_actions = if needs_sleep_restore {
            vec![UiActionButton {
                id: "restore_sleep_disabled".into(),
                label: t(loc, "Restore Sleep", &[("th", "คืนค่า Sleep")]).into(),
                disabled: false,
            }]
        } else {
            vec![]
        };

        let (auth_value, auth_actions) = if has_passwordless_pmset && sudoers_rule_installed {
            (
                t(loc, "Passwordless Ready", &[("th", "พร้อมใช้แบบไม่ต้องใส่รหัส")]).into(),
                vec![UiActionButton {
                    id: "remove_pmset_sudoers".into(),
                    label: t(loc, "Remove Rule", &[("th", "ถอดสิทธิ์")]).into(),
                    disabled: false,
                }],
            )
        } else if has_passwordless_pmset {
            (
                t(
                    loc,
                    "Passwordless Ready (System)",
                    &[("th", "พร้อมใช้แบบไม่ต้องใส่รหัส (ระบบ)")],
                )
                .into(),
                vec![],
            )
        } else {
            (
                t(loc, "Admin Prompt", &[("th", "ถามรหัสผู้ดูแลทุกครั้ง")]).into(),
                vec![UiActionButton {
                    id: "install_pmset_sudoers".into(),
                    label: t(
                        loc,
                        "Enable Passwordless…",
                        &[("th", "เปิดใช้ไม่ต้องใส่รหัส…")],
                    )
                    .into(),
                    disabled: false,
                }],
            )
        };

        UiPage {
            title: t(loc, "Keep Awake", &[("th", "Keep Awake (กันเครื่องหลับ)")]).into(),
            subtitle: t(
                loc,
                "Prevents idle sleep (and optional closed-lid sleep) using native macOS power controls.",
                &[("th", "ป้องกัน Mac หลับระหว่างใช้งาน (รองรับโหมดปิดฝาพร้อมตัวป้องกันแบตเตอรี่)")],
            )
            .into(),
            system_image: "cup.and.saucer".into(),
            tint: "green".into(),
            help_text: t(
                loc,
                "Toggle on to keep your Mac awake immediately, or click Quick Duration… to choose a preset. Closed-Lid Mode uses `pmset -a disablesleep` so your Mac stays awake when the lid is closed, and automatically restores sleep on disable, expiry, quit, or low battery.",
                &[("th", "เปิดใช้งานเพื่อกันเครื่องหลับทันที หรือกดเลือกเวลาด่วน โหมดปิดฝาใช้ `pmset -a disablesleep` เพื่อให้เครื่องยังทำงานเมื่อปิดฝา และจะคืนค่า sleep อัตโนมัติเมื่อปิด หมดเวลา ออกแอป หรือแบตต่ำกว่าเกณฑ์")],
            )
            .into(),
            enabled: active,
            sections: vec![
                UiSection {
                    title: Some(t(loc, "Status", &[("th", "สถานะ")]).into()),
                    info_text: None,
                    rows: vec![
(UiRow::Status {
                            label: t(loc, "Power Assertion", &[("th", "การกันหลับ")]).into(),
                            value: status_summary,
                            is_warning: false,
                            monospace: false,
                        }).into(),
(UiRow::StatusWithActions {
                            label: t(loc, "Closed-Lid Sleep", &[("th", "โหมดปิดฝา")]).into(),
                            value: closed_lid_status,
                            is_warning: closed_lid_is_warning,
                            actions: lid_actions,
                        }).into(),
(UiRow::ActionBar {
                            leading: vec![UiActionButton {
                                id: "open_quick_picker".into(),
                                label: t(loc, "Quick Duration…", &[("th", "เลือกเวลาด่วน…")]).into(),
                                disabled: false,
                            }],
                            trailing: vec![UiActionButton {
                                id: "turn_off".into(),
                                label: t(loc, "Turn Off", &[("th", "ปิด")]).into(),
                                disabled: !active,
                            }],
                        }).into(),
],
                },
                UiSection {
                    title: Some(t(loc, "Behavior", &[("th", "การทำงาน")]).into()),
                    info_text: Some(
                        t(
                            loc,
                            "Allow Display Sleep prevents system sleep while letting the screen dim and turn off to save battery.",
                            &[("th", "อนุญาตให้ปิดหน้าจอจะกันเฉพาะเครื่องหลับ แต่ปล่อยให้จอหรี่และดับเองเพื่อประหยัดแบตเตอรี่")],
                        )
                        .into(),
                    ),
                    rows: vec![
(UiRow::Toggle {
                            id: "allow_display_sleep".into(),
                            label: t(loc, "Allow Display Sleep", &[("th", "อนุญาตให้จอหลับ")]).into(),
                            value: allow_display_sleep,
                            info_text: None,
                            path_preview: None,
                        }).into(),
(UiRow::Toggle {
                            id: "allow_url_triggers".into(),
                            label: t(
                                loc,
                                "Allow URL Scheme Triggers",
                                &[("th", "อนุญาตการสั่งงานผ่านลิงก์ URL")],
                            )
                            .into(),
                            value: allow_url_triggers,
                            info_text: Some(
                                t(
                                    loc,
                                    "Allows external apps and links to trigger maitils://kuranne/keep-awake/on|off|toggle|closed-lid (maitils-dev:// on Dev). Disabled by default.",
                                    &[(
                                        "th",
                                        "อนุญาตให้แอพหรือลิงก์ภายนอกเรียกใช้ maitils://kuranne/keep-awake/on|off|toggle|closed-lid (maitils-dev:// ใน Dev) ปิดไว้เป็นค่าเริ่มต้น",
                                    )],
                                )
                                .into(),
                            ),
                            path_preview: None,
                        }).into(),
(UiRow::Picker {
                            id: "duration_preset".into(),
                            label: t(loc, "Duration Preset", &[("th", "ระยะเวลาสำเร็จรูป")]).into(),
                            value: duration_preset,
                            segmented: false,
                            options: vec![
                                UiPickerOption {
                                    value: "indefinite".into(),
                                    label: t(loc, "Indefinitely", &[("th", "ไม่จำกัดเวลา")]).into(),
                                    system_image: None,
                                },
                                UiPickerOption {
                                    value: "15".into(),
                                    label: t(loc, "15 Minutes", &[("th", "15 นาที")]).into(),
                                    system_image: None,
                                },
                                UiPickerOption {
                                    value: "30".into(),
                                    label: t(loc, "30 Minutes", &[("th", "30 นาที")]).into(),
                                    system_image: None,
                                },
                                UiPickerOption {
                                    value: "60".into(),
                                    label: t(loc, "1 Hour", &[("th", "1 ชั่วโมง")]).into(),
                                    system_image: None,
                                },
                                UiPickerOption {
                                    value: "120".into(),
                                    label: t(loc, "2 Hours", &[("th", "2 ชั่วโมง")]).into(),
                                    system_image: None,
                                },
                                UiPickerOption {
                                    value: "240".into(),
                                    label: t(loc, "4 Hours", &[("th", "4 ชั่วโมง")]).into(),
                                    system_image: None,
                                },
                            ],
                        }).into(),
(UiRow::IntField {
                            id: "duration_minutes".into(),
                            label: t(
                                loc,
                                "Custom Minutes (0 = ∞)",
                                &[("th", "กำหนดนาทีเอง (0 = ∞)")],
                            )
                            .into(),
                            value: duration_minutes,
                            default_value: 0,
                            min: 0,
                            max: 1440,
                        }).into(),
],
                },
                UiSection {
                    title: Some(t(loc, "Closed-Lid Mode", &[("th", "โหมดปิดฝา (Closed-Lid)")]).into()),
                    info_text: Some(
                        t(
                            loc,
                            "Uses `pmset -a disablesleep 1/0` so macOS stays awake with the lid closed. Avoid keeping a running laptop sealed in a bag. Enabling the passwordless rule installs a visudo-checked rule scoped solely to `pmset -a disablesleep 0/1`, letting timers, battery cutoff, and quit restore sleep silently.",
                            &[("th", "ใช้ `pmset -a disablesleep 1/0` เพื่อให้ Mac ยังทำงานขณะปิดฝา (หลีกเลี่ยงการเก็บเครื่องไว้ในกระเป๋าตอนเปิดโหมดนี้) การเปิดใช้แบบไม่ต้องใส่รหัสจะติดตั้งกฎ sudoers ที่ตรวจด้วย visudo แล้วและอนุญาตเฉพาะคำสั่ง `pmset -a disablesleep 0/1` เพื่อให้หมดเวลา แบตต่ำ และปิดแอปคืนค่าได้อัตโนมัติ")],
                        )
                        .into(),
                    ),
                    rows: vec![
(UiRow::Toggle {
                            id: "prevent_lid_sleep".into(),
                            label: t(
                                loc,
                                "Prevent Lid-Close Sleep",
                                &[("th", "กันเครื่องหลับเมื่อปิดฝา")],
                            )
                            .into(),
                            value: prevent_lid_sleep,
                            info_text: None,
                            path_preview: None,
                        }).into(),
(UiRow::Toggle {
                            id: "only_on_ac_power".into(),
                            label: t(
                                loc,
                                "Only While Plugged In (AC Power)",
                                &[("th", "ทำงานเฉพาะตอนเสียบชาร์จ (AC)")],
                            )
                            .into(),
                            value: only_on_ac_power,
                            info_text: None,
                            path_preview: None,
                        }).into(),
(UiRow::IntField {
                            id: "low_battery_cutoff".into(),
                            label: t(
                                loc,
                                "Auto-Stop Below Battery (%)",
                                &[("th", "ปิดอัตโนมัติเมื่อแบตต่ำกว่า (%)")],
                            )
                            .into(),
                            value: low_battery_cutoff,
                            default_value: DEFAULT_LOW_BATTERY_CUTOFF,
                            min: 0,
                            max: 95,
                        }).into(),
(UiRow::StatusWithActions {
                            label: t(loc, "Authorization", &[("th", "สิทธิ์รัน pmset")]).into(),
                            value: auth_value,
                            is_warning: !has_passwordless_pmset && prevent_lid_sleep,
                            actions: auth_actions,
                        }).into(),
],
                },
                UiSection {
                    title: Some(t(loc, "Configuration", &[("th", "ไฟล์ตั้งค่า")]).into()),
                    info_text: None,
                    rows: vec![
(UiRow::CompactDetail {
                        title: "keep-awake.toml".into(),
                        value: config_path,
                        caption: t(
                            loc,
                            "Stored automatically via Maitils generic plugin storage.",
                            &[("th", "จัดเก็บอัตโนมัติผ่านระบบไฟล์ตั้งค่าของ Maitils")],
                        )
                        .into(),
                        secondary_action_id: Some("reveal_config".into()),
                        secondary_label: Some(t(loc, "Reveal", &[("th", "แสดงใน Finder")]).into()),
                        primary_action_id: Some("open_config".into()),
                        primary_label: Some(t(loc, "Open…", &[("th", "เปิด…")]).into()),
                    }).into(),
],
                },
            ],
        }
    }

    fn handle_event(&mut self, ctx: &Value, __envelope: maitils_plugin_sdk::UiEventEnvelope) -> PluginActionResponse {
        let Some(event) = __envelope.as_standard_event() else {
            return PluginActionResponse::none();
        };
        let loc = resolve_locale(ctx);
        let active = ctx_bool(ctx, "keep_awake_active", ctx_bool(ctx, "enabled", false));
        let minutes = ctx_i64(ctx, "duration_minutes", 0).clamp(0, 1440);
        let allow_display_sleep = ctx_bool(ctx, "allow_display_sleep", true);
        let prevent_lid_sleep = ctx_bool(ctx, "prevent_lid_sleep", false);
        let only_on_ac_power = ctx_bool(ctx, "only_on_ac_power", false);
        let low_battery_cutoff =
            ctx_i64(ctx, "low_battery_cutoff", DEFAULT_LOW_BATTERY_CUTOFF).clamp(0, 95);
        let config_path = ctx_str(ctx, "config_path", "");

        match event {
            UiEvent::SetEnabled { value } => PluginActionResponse {
                effects: vec![
(HostEffect::SetField {
                        key: "enabled".into(),
                        value: json!(value),
                    }).into(),
keep_awake_effect(
                        value,
                        minutes,
                        allow_display_sleep,
                        prevent_lid_sleep,
                        only_on_ac_power,
                        low_battery_cutoff,
                    ),
],
            },
            UiEvent::SetBool { id, value } => match id.as_str() {
                "allow_url_triggers" => PluginActionResponse::single(HostEffect::SetField {
                    key: id,
                    value: json!(value),
                }),
                "allow_display_sleep" => PluginActionResponse {
                    effects: vec![
(HostEffect::SetField {
                            key: id,
                            value: json!(value),
                        }).into(),
keep_awake_effect(
                            active,
                            minutes,
                            value,
                            prevent_lid_sleep,
                            only_on_ac_power,
                            low_battery_cutoff,
                        ),
],
                },
                "prevent_lid_sleep" => PluginActionResponse {
                    effects: vec![
(HostEffect::SetField {
                            key: id,
                            value: json!(value),
                        }).into(),
keep_awake_effect(
                            active,
                            minutes,
                            allow_display_sleep,
                            value,
                            only_on_ac_power,
                            low_battery_cutoff,
                        ),
],
                },
                "only_on_ac_power" => PluginActionResponse {
                    effects: vec![
(HostEffect::SetField {
                            key: id,
                            value: json!(value),
                        }).into(),
keep_awake_effect(
                            active,
                            minutes,
                            allow_display_sleep,
                            prevent_lid_sleep,
                            value,
                            low_battery_cutoff,
                        ),
],
                },
                _ => PluginActionResponse::none(),
            },
            UiEvent::SetString { id, value } if id == "duration_preset" => {
                let next_minutes = value.parse::<i64>().unwrap_or(0).clamp(0, 1440);
                PluginActionResponse {
                    effects: vec![
(HostEffect::SetField {
                            key: "duration_preset".into(),
                            value: json!(value),
                        }).into(),
(HostEffect::SetField {
                            key: "duration_minutes".into(),
                            value: json!(next_minutes),
                        }).into(),
keep_awake_effect(
                            active,
                            next_minutes,
                            allow_display_sleep,
                            prevent_lid_sleep,
                            only_on_ac_power,
                            low_battery_cutoff,
                        ),
],
                }
            }
            UiEvent::SetInt { id, value } => match id.as_str() {
                "duration_minutes" => {
                    let clamped = value.clamp(0, 1440);
                    let preset = duration_minutes_to_preset(clamped);
                    PluginActionResponse {
                        effects: vec![
(HostEffect::SetField {
                                key: "duration_minutes".into(),
                                value: json!(clamped),
                            }).into(),
(HostEffect::SetField {
                                key: "duration_preset".into(),
                                value: json!(preset),
                            }).into(),
keep_awake_effect(
                                active,
                                clamped,
                                allow_display_sleep,
                                prevent_lid_sleep,
                                only_on_ac_power,
                                low_battery_cutoff,
                            ),
],
                    }
                }
                "low_battery_cutoff" => {
                    let clamped = value.clamp(0, 95);
                    PluginActionResponse {
                        effects: vec![
(HostEffect::SetField {
                                key: "low_battery_cutoff".into(),
                                value: json!(clamped),
                            }).into(),
keep_awake_effect(
                                active,
                                minutes,
                                allow_display_sleep,
                                prevent_lid_sleep,
                                only_on_ac_power,
                                clamped,
                            ),
],
                    }
                }
                _ => PluginActionResponse::none(),
            },
            UiEvent::TriggerAction { id } => match id.as_str() {
                "open_quick_picker" => PluginActionResponse::single(HostEffect::ShowOverlayList {
                    list: build_quick_picker(loc),
                }),
                "turn_off" => PluginActionResponse {
                    effects: vec![
(HostEffect::SetField {
                            key: "enabled".into(),
                            value: json!(false),
                        }).into(),
keep_awake_effect(
                            false,
                            minutes,
                            allow_display_sleep,
                            prevent_lid_sleep,
                            only_on_ac_power,
                            low_battery_cutoff,
                        ),
],
                },
                "install_pmset_sudoers" | "remove_pmset_sudoers" | "restore_sleep_disabled" => {
                    PluginActionResponse::single(HostEffect::CapabilityAction { action: id })
                }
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
(HostEffect::SetField {
                                key: "enabled".into(),
                                value: json!(false),
                            }).into(),
keep_awake_effect(
                                false,
                                minutes,
                                allow_display_sleep,
                                prevent_lid_sleep,
                                only_on_ac_power,
                                low_battery_cutoff,
                            ),
],
                    }
                } else {
                    let next_minutes = id.parse::<i64>().unwrap_or(0).clamp(0, 1440);
                    let preset = duration_minutes_to_preset(next_minutes);
                    PluginActionResponse {
                        effects: vec![
(HostEffect::SetField {
                                key: "enabled".into(),
                                value: json!(true),
                            }).into(),
(HostEffect::SetField {
                                key: "duration_minutes".into(),
                                value: json!(next_minutes),
                            }).into(),
(HostEffect::SetField {
                                key: "duration_preset".into(),
                                value: json!(preset),
                            }).into(),
keep_awake_effect(
                                true,
                                next_minutes,
                                allow_display_sleep,
                                prevent_lid_sleep,
                                only_on_ac_power,
                                low_battery_cutoff,
                            ),
],
                    }
                }
            }
            UiEvent::ResetDefaults => PluginActionResponse {
                effects: vec![
(HostEffect::ResetDefaults).into(),
keep_awake_effect(false, 0, true, false, false, DEFAULT_LOW_BATTERY_CUTOFF),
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
        assert_eq!(manifest.id, "kuranne/keep-awake");
        assert_eq!(manifest.category, "System");
        assert_eq!(manifest.resolved_categories(), vec!["System", "Power"]);
        assert_eq!(manifest.plugin_api_version, PLUGIN_API_VERSION);

        let page = (KeepAwakePlugin).render_ui(&json!({
            "locale": "en",
            "keep_awake_active": true,
            "keep_awake_status": "Active · 30 min left",
            "duration_minutes": 30,
            "prevent_lid_sleep": true,
            "has_passwordless_pmset": false
        }));
        assert!(page.enabled);
        assert_eq!(page.sections.len(), 4);

        let th_page = (KeepAwakePlugin).render_ui(&json!({ "locale": "th" }));
        assert_eq!(th_page.sections[2].title.as_deref(), Some("โหมดปิดฝา (Closed-Lid)"));

        let picker_resp = (KeepAwakePlugin).handle_event(&json!({}), (UiEvent::TriggerAction {
                id: "open_quick_picker".into(),
            }).to_envelope());
        assert!(matches!(
            picker_resp.effects.first().and_then(|e| e.as_standard_effect()),
            Some(HostEffect::ShowOverlayList { list }) if list.items.len() == 7
        ));

        let pick_resp = (KeepAwakePlugin).handle_event(&json!({
                "allow_display_sleep": false,
                "prevent_lid_sleep": true,
                "only_on_ac_power": true,
                "low_battery_cutoff": 25
            }), (UiEvent::SelectOverlayItem { id: "60".into() }).to_envelope());
        assert!(pick_resp.effects.contains(&HostEffect::KeepAwake {
            active: true,
            minutes: Some(60),
            allow_display_sleep: false,
            prevent_lid_sleep: true,
            only_on_ac_power: true,
            low_battery_cutoff: 25,
        }.into()));
    }

    #[test]
    fn clamps_low_battery_cutoff_and_routes_pmset_actions() {
        let clamped = (KeepAwakePlugin).handle_event(&json!({ "keep_awake_active": true, "prevent_lid_sleep": true }), (UiEvent::SetInt {
                id: "low_battery_cutoff".into(),
                value: 150,
            }).to_envelope());
        assert!(clamped.effects.contains(&HostEffect::SetField {
            key: "low_battery_cutoff".into(),
            value: json!(95),
        }.into()));
        assert!(clamped.effects.contains(&HostEffect::KeepAwake {
            active: true,
            minutes: None,
            allow_display_sleep: true,
            prevent_lid_sleep: true,
            only_on_ac_power: false,
            low_battery_cutoff: 95,
        }.into()));

        for action in [
            "install_pmset_sudoers",
            "remove_pmset_sudoers",
            "restore_sleep_disabled",
        ] {
            let resp = (KeepAwakePlugin).handle_event(&json!({}), (UiEvent::TriggerAction { id: action.into() }).to_envelope());
            assert_eq!(
                resp.effects,
                vec![HostEffect::CapabilityAction {
                    action: action.into()
                }.into()]
            );
        }

        let url_resp = (KeepAwakePlugin).handle_event(&json!({}), (UiEvent::SetBool {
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
    }
}
