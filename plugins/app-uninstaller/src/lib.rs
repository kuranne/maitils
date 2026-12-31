//! Pure-Rust `App Uninstaller` plugin (`kuranne/app-uninstaller`, `v0.1.0`, ABI v5).
//!
//! Revo-style uninstaller core for macOS apps with Homebrew Cask two-stage compatibility,
//! 3-level residual matching (`Safe` / `Moderate` / `Advanced`), orphan leftover scanning,
//! strict path safety guardrails, and deterministic Markdown/JSON report formatting.

pub mod guardrails;
pub mod homebrew;
pub mod report;
pub mod scanner;

use std::collections::BTreeMap;

use maitils_plugin_sdk::{
    export_maitils_plugin, platform_library_filename, resolve_locale, t,
    AutomationActionContribution, AutomationParamKind, AutomationParamSpec, ContractEntry,
    HostEffect, HostEffectEnvelope, MaitilsPlugin, PluginActionResponse, PluginManifest,
    ServiceContribution, ServiceRole, TriggerContribution, UiActionButton, UiEvent,
    UiEventEnvelope, UiPage, UiPickerOption, UiRow, UiSection, UrlActionContribution,
    PLUGIN_API_VERSION,
};
use serde::Deserialize;
use serde_json::{json, Value};

/// Open Capability-ID event kinds handled by `AppUninstallerPlugin`.
pub mod custom_events {
    pub const PARSE_BREW_CASKS: &str = "kuranne.uninstaller.parse_brew_casks/1";
    pub const MATCH_RESIDUALS: &str = "kuranne.uninstaller.match_residuals/1";
    pub const MATCH_ORPHANS: &str = "kuranne.uninstaller.match_orphans/1";
    pub const VALIDATE_TARGETS: &str = "kuranne.uninstaller.validate_targets/1";
    pub const FORMAT_REPORT: &str = "kuranne.uninstaller.format_report/1";
    pub const CLASSIFY_APP: &str = "kuranne.uninstaller.classify_app/1";
}

/// Open Capability-ID effect kinds returned by `AppUninstallerPlugin`.
pub mod custom_effects {
    pub const BREW_CASKS_RESULT: &str = "kuranne.uninstaller.brew_casks_result/1";
    pub const RESIDUALS_RESULT: &str = "kuranne.uninstaller.residuals_result/1";
    pub const ORPHANS_RESULT: &str = "kuranne.uninstaller.orphans_result/1";
    pub const VALIDATION_RESULT: &str = "kuranne.uninstaller.validation_result/1";
    pub const REPORT_RESULT: &str = "kuranne.uninstaller.report_result/1";
    pub const CLASSIFY_RESULT: &str = "kuranne.uninstaller.classify_result/1";
}

/// Pure-Rust implementation of the `App Uninstaller` Maitils plugin.
pub struct AppUninstallerPlugin;

fn ctx_bool(ctx: &Value, key: &str, default: bool) -> bool {
    ctx.get(key).and_then(Value::as_bool).unwrap_or(default)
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
                .map(str::to_string)
                .collect()
        })
        .unwrap_or_default()
}

#[derive(Deserialize)]
struct ParseBrewCasksPayload {
    raw_json: String,
}

#[derive(Deserialize)]
struct ValidateTargetsPayload {
    home_dir: String,
    #[serde(default)]
    protected_apps: Vec<String>,
    targets: Vec<guardrails::DeletionTargetInput>,
}

#[derive(Deserialize)]
struct ClassifyAppPayload {
    app_path: String,
    bundle_id: String,
    #[serde(default)]
    protected_apps: Vec<String>,
}

fn normalize_scan_depth(raw: &str) -> &'static str {
    match raw {
        "safe" => "safe",
        "advanced" => "advanced",
        _ => "moderate",
    }
}

fn normalize_delete_mode(raw: &str) -> &'static str {
    match raw {
        "permanent" => "permanent",
        _ => "trash",
    }
}

impl MaitilsPlugin for AppUninstallerPlugin {
    fn create(_host: maitils_plugin_sdk::HostHandle) -> Self {
        Self
    }

    fn manifest() -> PluginManifest {
        PluginManifest {
            id: "kuranne/app-uninstaller".into(),
            name: "App Uninstaller".into(),
            category: "System".into(),
            categories: vec!["System".into(), "Utilities".into(), "Maintenance".into()],
            version: env!("CARGO_PKG_VERSION").into(),
            plugin_api_version: PLUGIN_API_VERSION,
            summary: "Revo-style macOS app uninstaller with Homebrew Cask two-stage cleanup, 3-level residual scanning, orphan leftover detection, app reset, and exportable reports.".into(),
            system_image: "trash.slash.fill".into(),
            tint: "red".into(),
            library: platform_library_filename("maitils_plugin_app_uninstaller"),
            platforms: vec!["macos".into()],
            native_ui: Default::default(),
            permissions: vec![],
            app_extension: None,
            contracts: vec![
                ContractEntry::service(
                    "kuranne/app-uninstaller",
                    ServiceContribution {
                        capability: "uninstaller.app".into(),
                        role: ServiceRole::Provider,
                        actions: vec![
                            "is_available".into(),
                            "open".into(),
                            "open_orphans".into(),
                            "inspect_app".into(),
                        ],
                    },
                ),
                ContractEntry::automation_trigger(TriggerContribution {
                    id: "kuranne/app-uninstaller.app.uninstalled".into(),
                    label: "App Uninstalled".into(),
                    labels: BTreeMap::from([("th".into(), "ถอนการติดตั้งแอปแล้ว".into())]),
                    group: "App Uninstaller".into(),
                    group_labels: BTreeMap::from([("th".into(), "App Uninstaller".into())]),
                    system_image: "trash.slash.fill".into(),
                    supports_target: true,
                    target_placeholder: Some("Bundle ID or app name (blank = any)".into()),
                    target_placeholders: BTreeMap::from([(
                        "th".into(),
                        "Bundle ID หรือชื่อแอป (เว้นว่าง = ทั้งหมด)".into(),
                    )]),
                }),
                ContractEntry::automation_trigger(TriggerContribution {
                    id: "kuranne/app-uninstaller.app.reset".into(),
                    label: "App Data Reset".into(),
                    labels: BTreeMap::from([("th".into(), "รีเซ็ตข้อมูลแอปแล้ว".into())]),
                    group: "App Uninstaller".into(),
                    group_labels: BTreeMap::from([("th".into(), "App Uninstaller".into())]),
                    system_image: "arrow.counterclockwise".into(),
                    supports_target: true,
                    target_placeholder: Some("Bundle ID or app name (blank = any)".into()),
                    target_placeholders: BTreeMap::from([(
                        "th".into(),
                        "Bundle ID หรือชื่อแอป (เว้นว่าง = ทั้งหมด)".into(),
                    )]),
                }),
                ContractEntry::automation_trigger(TriggerContribution {
                    id: "kuranne/app-uninstaller.orphans.cleaned".into(),
                    label: "Orphan Leftovers Cleaned".into(),
                    labels: BTreeMap::from([("th".into(), "ล้างไฟล์ตกค้างแล้ว".into())]),
                    group: "App Uninstaller".into(),
                    group_labels: BTreeMap::from([("th".into(), "App Uninstaller".into())]),
                    system_image: "sparkles".into(),
                    supports_target: false,
                    target_placeholder: None,
                    target_placeholders: BTreeMap::new(),
                }),
                ContractEntry::automation_action(AutomationActionContribution {
                    id: "kuranne/app-uninstaller.open_uninstaller".into(),
                    action: "open_uninstaller".into(),
                    label: "Open App Uninstaller".into(),
                    labels: BTreeMap::from([("th".into(), "เปิด App Uninstaller".into())]),
                    system_image: "trash.slash.fill".into(),
                    params: Vec::new(),
                }),
                ContractEntry::automation_action(AutomationActionContribution {
                    id: "kuranne/app-uninstaller.open_orphans".into(),
                    action: "open_orphans".into(),
                    label: "Open Orphan Leftover Scanner".into(),
                    labels: BTreeMap::from([("th".into(), "เปิดสแกนไฟล์ตกค้าง".into())]),
                    system_image: "magnifyingglass".into(),
                    params: Vec::new(),
                }),
                ContractEntry::automation_action(AutomationActionContribution {
                    id: "kuranne/app-uninstaller.inspect_app".into(),
                    action: "inspect_app".into(),
                    label: "Inspect App in Uninstaller".into(),
                    labels: BTreeMap::from([("th".into(), "ตรวจสอบแอปใน Uninstaller".into())]),
                    system_image: "doc.text.magnifyingglass".into(),
                    params: vec![AutomationParamSpec {
                        key: "app_path".into(),
                        label: "Application Path".into(),
                        labels: BTreeMap::from([("th".into(), "เส้นทางไฟล์ .app".into())]),
                        kind: AutomationParamKind::Text,
                        required: true,
                        default_value: None,
                        placeholder: Some("/Applications/Example.app".into()),
                        min: None,
                        max: None,
                        options: Vec::new(),
                        dynamic_source: None,
                    }],
                }),
                ContractEntry::url_action(
                    "kuranne/app-uninstaller",
                    UrlActionContribution {
                        action: "open".into(),
                        label: "Open App Uninstaller window".into(),
                        labels: BTreeMap::from([("th".into(), "เปิดหน้าต่าง App Uninstaller".into())]),
                        arg_placeholder: None,
                        example: "maitils://kuranne/app-uninstaller/open".into(),
                    },
                ),
                ContractEntry::url_action(
                    "kuranne/app-uninstaller",
                    UrlActionContribution {
                        action: "orphans".into(),
                        label: "Open Orphan Leftover Scanner tab".into(),
                        labels: BTreeMap::from([("th".into(), "เปิดแท็บสแกนไฟล์ตกค้าง".into())]),
                        arg_placeholder: None,
                        example: "maitils://kuranne/app-uninstaller/orphans".into(),
                    },
                ),
                ContractEntry::url_action(
                    "kuranne/app-uninstaller",
                    UrlActionContribution {
                        action: "inspect".into(),
                        label: "Inspect an .app bundle in Step 2".into(),
                        labels: BTreeMap::from([("th".into(), "เปิดตรวจไฟล์ .app ในขั้นตอนที่ 2".into())]),
                        arg_placeholder: Some("/Applications/Example.app".into()),
                        example: "maitils://kuranne/app-uninstaller/inspect/%2FApplications%2FExample.app".into(),
                    },
                ),
            ],
        }
    }

    fn render_ui(&self, ctx: &Value) -> UiPage {
        let loc = resolve_locale(ctx);
        let enabled = ctx_bool(ctx, "enabled", false);
        let scan_depth = normalize_scan_depth(ctx_str(ctx, "default_scan_depth", "moderate"));
        let delete_mode = normalize_delete_mode(ctx_str(ctx, "default_delete_mode", "trash"));
        let quit_running = ctx_bool(ctx, "quit_running_app", true);
        let flush_cfprefsd = ctx_bool(ctx, "flush_cfprefsd", true);
        let watch_trash = ctx_bool(ctx, "watch_trash", false);
        let brew_path = ctx_str(ctx, "brew_path", "");
        let brew_status = ctx_str(ctx, "brew_status", "Not detected");
        let brew_detected = ctx_bool(ctx, "brew_detected", false);
        let needs_fda = ctx_bool(ctx, "watch_trash_needs_fda", false);
        let allow_url = ctx_bool(ctx, "allow_url_triggers", false);
        let config_path = ctx_str(ctx, "config_path", "");
        let protected_apps = ctx_string_list(ctx, "protected_apps");

        let watcher_value = if !watch_trash {
            t(loc, "Off (zero idle overhead)", &[("th", "ปิด (ไม่ใช้ทรัพยากรเบื้องหลัง)")])
        } else if needs_fda {
            t(
                loc,
                "Full Disk Access needed for ~/.Trash",
                &[("th", "ต้องเปิด Full Disk Access เพื่อเฝ้า ~/.Trash")],
            )
        } else {
            t(loc, "Watching ~/.Trash", &[("th", "กำลังเฝ้า ~/.Trash")])
        };

        UiPage {
            title: "App Uninstaller".into(),
            subtitle: t(
                loc,
                "Deep macOS app removal, Homebrew Cask two-stage cleanup, app reset, and orphan leftover scanner.",
                &[(
                    "th",
                    "ถอนการติดตั้งแอปแบบถอนรากถอนโคน รองรับ Homebrew Cask สองขั้นตอน รีเซ็ตข้อมูลแอป และสแกนไฟล์ตกค้าง",
                )],
            )
            .into(),
            system_image: "trash.slash.fill".into(),
            tint: "red".into(),
            help_text: t(
                loc,
                "Use ⌥⌘U or Open Uninstaller to launch the 3-step Wizard. Homebrew Casks run 'brew uninstall --cask' without '--zap' first so you review every residual file before deletion.",
                &[(
                    "th",
                    "กด ⌥⌘U หรือคลิก Open Uninstaller เพื่อเปิด Wizard 3 ขั้นตอน แอปจาก Homebrew Cask จะรัน 'brew uninstall --cask' โดยไม่ใส่ '--zap' ก่อน เพื่อให้คุณเลือกไฟล์ตกค้างเองได้",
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
                            label: "Homebrew".into(),
                            value: brew_status.to_string(),
                            is_warning: !brew_detected,
                            monospace: false,
                        }
                        .into(),
                        UiRow::StatusWithActions {
                            label: t(loc, "Trash Watcher", &[("th", "ตัวเฝ้าถังขยะ")]).into(),
                            value: watcher_value.into(),
                            is_warning: watch_trash && needs_fda,
                            actions: if watch_trash && needs_fda {
                                vec![UiActionButton {
                                    id: "open_fda".into(),
                                    label: t(loc, "Open Settings…", &[("th", "เปิดตั้งค่า…")]).into(),
                                    disabled: false,
                                }]
                            } else {
                                Vec::new()
                            },
                        }
                        .into(),
                        UiRow::ActionBar {
                            leading: vec![
                                UiActionButton {
                                    id: "open_uninstaller".into(),
                                    label: t(loc, "Open Uninstaller…", &[("th", "เปิด Uninstaller…")]).into(),
                                    disabled: false,
                                },
                                UiActionButton {
                                    id: "open_orphans".into(),
                                    label: t(loc, "Scan Orphans…", &[("th", "สแกนไฟล์ตกค้าง…")]).into(),
                                    disabled: false,
                                },
                            ],
                            trailing: Vec::new(),
                        }
                        .into(),
                    ],
                },
                UiSection {
                    title: Some(
                        t(loc, "Scanning & Deletion", &[("th", "การสแกนและการลบ")]).into(),
                    ),
                    info_text: Some(
                        t(
                            loc,
                            "Only High-confidence matches (exact Bundle ID, Homebrew zap, pkgutil BOM) are pre-checked. Medium and Fuzzy items always require manual review.",
                            &[(
                                "th",
                                "ระบบจะติ๊กเลือกให้อัตโนมัติเฉพาะรายการความมั่นใจสูง (Bundle ID ตรง, Homebrew zap, pkgutil BOM) ส่วนระดับกลางและ Fuzzy ต้องตรวจเลือกเอง",
                            )],
                        )
                        .into(),
                    ),
                    rows: vec![
                        UiRow::Picker {
                            id: "default_scan_depth".into(),
                            label: t(loc, "Default Scan Depth", &[("th", "ระดับสแกนเริ่มต้น")]).into(),
                            value: scan_depth.to_string(),
                            segmented: true,
                            options: vec![
                                UiPickerOption::new("safe", t(loc, "Safe", &[("th", "ปลอดภัย")])),
                                UiPickerOption::new("moderate", t(loc, "Moderate", &[("th", "ปานกลาง")])),
                                UiPickerOption::new("advanced", t(loc, "Advanced", &[("th", "ขั้นสูง")])),
                            ],
                        }
                        .into(),
                        UiRow::Picker {
                            id: "default_delete_mode".into(),
                            label: t(loc, "Default Removal Mode", &[("th", "วิธีลบเริ่มต้น")]).into(),
                            value: delete_mode.to_string(),
                            segmented: true,
                            options: vec![
                                UiPickerOption::new("trash", t(loc, "Move to Trash", &[("th", "ย้ายลงถังขยะ")])),
                                UiPickerOption::new("permanent", t(loc, "Permanent", &[("th", "ลบถาวร")])),
                            ],
                        }
                        .into(),
                        UiRow::Toggle {
                            id: "quit_running_app".into(),
                            label: t(
                                loc,
                                "Quit Running App & Unload LaunchAgents",
                                &[("th", "ปิดแอปที่รันอยู่และหยุด LaunchAgents อัตโนมัติ")],
                            )
                            .into(),
                            value: quit_running,
                            info_text: None,
                            path_preview: None,
                        }
                        .into(),
                        UiRow::Toggle {
                            id: "flush_cfprefsd".into(),
                            label: t(
                                loc,
                                "Flush cfprefsd Cache After Deleting Preferences",
                                &[("th", "ล้างแคช cfprefsd หลังลบไฟล์ .plist")],
                            )
                            .into(),
                            value: flush_cfprefsd,
                            info_text: None,
                            path_preview: None,
                        }
                        .into(),
                    ],
                },
                UiSection {
                    title: Some(t(loc, "Trash Watcher", &[("th", "ตัวเฝ้าถังขยะ")]).into()),
                    info_text: Some(
                        t(
                            loc,
                            "Off by default for zero idle overhead. When enabled, dragging an .app into Trash opens Step 2 automatically using an event-driven DispatchSource.",
                            &[(
                                "th",
                                "ปิดเป็นค่าเริ่มต้นเพื่อไม่ให้กินทรัพยากรเบื้องหลัง เมื่อเปิดไว้ การลาก .app ลงถังขยะจะเปิดขั้นตอนที่ 2 ให้อัตโนมัติ",
                            )],
                        )
                        .into(),
                    ),
                    rows: vec![UiRow::Toggle {
                        id: "watch_trash".into(),
                        label: t(
                            loc,
                            "Watch ~/.Trash for Deleted Apps",
                            &[("th", "เฝ้า ~/.Trash เมื่อมีการลบแอป")],
                        )
                        .into(),
                        value: watch_trash,
                        info_text: None,
                        path_preview: None,
                    }
                    .into()],
                },
                UiSection {
                    title: Some("Homebrew".into()),
                    info_text: Some(
                        t(
                            loc,
                            "Leave blank to auto-detect /opt/homebrew/bin/brew, /usr/local/bin/brew, or PATH.",
                            &[(
                                "th",
                                "เว้นว่างเพื่อให้ตรวจหา /opt/homebrew/bin/brew, /usr/local/bin/brew หรือ PATH อัตโนมัติ",
                            )],
                        )
                        .into(),
                    ),
                    rows: vec![UiRow::TextField {
                        id: "brew_path".into(),
                        label: t(loc, "Custom brew Path", &[("th", "เส้นทางคำสั่ง brew")]).into(),
                        value: brew_path.to_string(),
                        placeholder: "/opt/homebrew/bin/brew".into(),
                        action_id: None,
                        action_label: None,
                    }
                    .into()],
                },
                UiSection {
                    title: Some(t(loc, "Protected Apps", &[("th", "แอปที่ป้องกันการถอน")]).into()),
                    info_text: Some(
                        t(
                            loc,
                            "macOS system apps, Apple services, and Maitils itself are always protected. Add extra bundle IDs or .app paths to pin them against removal.",
                            &[(
                                "th",
                                "แอประบบ macOS, Apple และ Maitils ได้รับการป้องกันถาวร คุณสามารถเพิ่ม Bundle ID หรือเส้นทาง .app เพื่อป้องกันเพิ่มเติมได้ที่นี่",
                            )],
                        )
                        .into(),
                    ),
                    rows: vec![UiRow::EditableList {
                        id: "protected_apps".into(),
                        empty_placeholder: t(
                            loc,
                            "No additional protected apps",
                            &[("th", "ยังไม่มีแอปที่ปักหมุดป้องกันเพิ่มเติม")],
                        )
                        .into(),
                        icon: "lock.shield.fill".into(),
                        add_prompt: t(
                            loc,
                            "com.example.app or /Applications/Example.app",
                            &[("th", "com.example.app หรือ /Applications/Example.app")],
                        )
                        .into(),
                        extra_action_id: None,
                        extra_action_label: None,
                        ascii_only: false,
                        items: protected_apps,
                    }
                    .into()],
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
                                "Settings sync live with TOML. Shortcut can be customized in the Shortcuts tab.",
                                &[("th", "การตั้งค่าซิงค์กับไฟล์ TOML ทันที และปรับคีย์ลัดได้ที่แท็บ Shortcuts")],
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
        // Custom Open Capability-ID RPC routes for pure-Rust computation.
        match envelope.kind.as_str() {
            custom_events::PARSE_BREW_CASKS => {
                let Ok(payload) = serde_json::from_value::<ParseBrewCasksPayload>(envelope.payload) else {
                    return PluginActionResponse::single(HostEffectEnvelope::custom(
                        custom_effects::BREW_CASKS_RESULT,
                        json!({ "ok": false, "error": "Invalid parse_brew_casks payload", "casks": [] }),
                    ));
                };
                return match homebrew::parse_brew_casks_json(&payload.raw_json) {
                    Ok(casks) => PluginActionResponse::single(HostEffectEnvelope::custom(
                        custom_effects::BREW_CASKS_RESULT,
                        json!({ "ok": true, "casks": casks }),
                    )),
                    Err(err) => PluginActionResponse::single(HostEffectEnvelope::custom(
                        custom_effects::BREW_CASKS_RESULT,
                        json!({ "ok": false, "error": err, "casks": [] }),
                    )),
                };
            }
            custom_events::MATCH_RESIDUALS => {
                let Ok(payload) = serde_json::from_value::<scanner::MatchResidualsInput>(envelope.payload) else {
                    return PluginActionResponse::single(HostEffectEnvelope::custom(
                        custom_effects::RESIDUALS_RESULT,
                        json!({ "ok": false, "error": "Invalid match_residuals payload", "items": [] }),
                    ));
                };
                let items = scanner::match_residuals(&payload);
                return PluginActionResponse::single(HostEffectEnvelope::custom(
                    custom_effects::RESIDUALS_RESULT,
                    json!({ "ok": true, "items": items }),
                ));
            }
            custom_events::MATCH_ORPHANS => {
                let Ok(payload) = serde_json::from_value::<scanner::MatchOrphansInput>(envelope.payload) else {
                    return PluginActionResponse::single(HostEffectEnvelope::custom(
                        custom_effects::ORPHANS_RESULT,
                        json!({ "ok": false, "error": "Invalid match_orphans payload", "groups": [] }),
                    ));
                };
                let groups = scanner::match_orphans(&payload);
                return PluginActionResponse::single(HostEffectEnvelope::custom(
                    custom_effects::ORPHANS_RESULT,
                    json!({ "ok": true, "groups": groups }),
                ));
            }
            custom_events::VALIDATE_TARGETS => {
                let Ok(payload) = serde_json::from_value::<ValidateTargetsPayload>(envelope.payload) else {
                    return PluginActionResponse::single(HostEffectEnvelope::custom(
                        custom_effects::VALIDATION_RESULT,
                        json!({ "ok": false, "error": "Invalid validate_targets payload", "results": [] }),
                    ));
                };
                let results = guardrails::validate_deletion_targets(
                    &payload.targets,
                    &payload.home_dir,
                    &payload.protected_apps,
                );
                return PluginActionResponse::single(HostEffectEnvelope::custom(
                    custom_effects::VALIDATION_RESULT,
                    json!({ "ok": true, "results": results }),
                ));
            }
            custom_events::FORMAT_REPORT => {
                let Ok(payload) = serde_json::from_value::<report::ReportInput>(envelope.payload) else {
                    return PluginActionResponse::single(HostEffectEnvelope::custom(
                        custom_effects::REPORT_RESULT,
                        json!({ "ok": false, "error": "Invalid format_report payload" }),
                    ));
                };
                let out = report::format_report(&payload);
                return PluginActionResponse::single(HostEffectEnvelope::custom(
                    custom_effects::REPORT_RESULT,
                    json!({ "ok": true, "report": out }),
                ));
            }
            custom_events::CLASSIFY_APP => {
                let Ok(payload) = serde_json::from_value::<ClassifyAppPayload>(envelope.payload) else {
                    return PluginActionResponse::single(HostEffectEnvelope::custom(
                        custom_effects::CLASSIFY_RESULT,
                        json!({ "ok": false, "status": "allowed" }),
                    ));
                };
                let status = guardrails::classify_app_protection(
                    &payload.app_path,
                    &payload.bundle_id,
                    &payload.protected_apps,
                );
                return PluginActionResponse::single(HostEffectEnvelope::custom(
                    custom_effects::CLASSIFY_RESULT,
                    json!({ "ok": true, "status": status }),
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
                "quit_running_app" | "flush_cfprefsd" | "watch_trash" | "allow_url_triggers" => {
                    PluginActionResponse::single(HostEffect::SetField {
                        key: id,
                        value: json!(value),
                    })
                }
                _ => PluginActionResponse::none(),
            },
            UiEvent::SetString { id, value } => match id.as_str() {
                "default_scan_depth" => PluginActionResponse::single(HostEffect::SetField {
                    key: id,
                    value: json!(normalize_scan_depth(&value)),
                }),
                "default_delete_mode" => PluginActionResponse::single(HostEffect::SetField {
                    key: id,
                    value: json!(normalize_delete_mode(&value)),
                }),
                "brew_path" => PluginActionResponse::single(HostEffect::SetField {
                    key: id,
                    value: json!(value.trim()),
                }),
                _ => PluginActionResponse::none(),
            },
            UiEvent::AddListItem { id, value } if id == "protected_apps" => {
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
            UiEvent::RemoveListItem { id, value } if id == "protected_apps" => {
                PluginActionResponse::single(HostEffect::ListRemove { key: id, value })
            }
            UiEvent::EditListItem {
                id,
                old_value,
                new_value,
            } if id == "protected_apps" => {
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
            UiEvent::TriggerAction { id } => match id.as_str() {
                "open_uninstaller" | "open_orphans" | "open_fda" | "reveal_config"
                | "open_config" => {
                    PluginActionResponse::single(HostEffect::CapabilityAction { action: id })
                }
                _ => PluginActionResponse::none(),
            },
            UiEvent::ResetDefaults => PluginActionResponse::single(HostEffect::ResetDefaults),
            _ => PluginActionResponse::none(),
        }
    }
}

export_maitils_plugin!(AppUninstallerPlugin);

#[cfg(test)]
mod tests {
    use super::*;

    const SAMPLE_BREW_JSON: &str = r#"{
      "casks": [
        {
          "token": "discord",
          "tap": "homebrew/cask",
          "installed": "0.0.429",
          "name": ["Discord"],
          "artifacts": [
            { "uninstall": [{ "quit": ["com.hnc.Discord", "com.hnc.Discord.helper.Renderer"] }] },
            { "app": ["Discord.app"], "target": "/Applications/Discord.app" },
            { "zap": [{ "trash": ["~/Library/Application Support/discord", "~/Library/Caches/com.hnc.Discord"], "rmdir": ["~/.discord"] }] }
          ]
        },
        {
          "token": "cloudflare-warp",
          "tap": "homebrew/cask",
          "installed": "2026.9.3927.0",
          "name": ["Cloudflare WARP"],
          "artifacts": [
            { "uninstall": [{ "quit": "com.cloudflare.1dot1dot1dot1.macos", "pkgutil": "com.cloudflare.1dot1dot1dot1.macos", "launchctl": ["com.cloudflare.warp.updater"] }] },
            { "pkg": ["Cloudflare_WARP.pkg"] },
            { "zap": [{ "script": { "executable": "/Applications/Cloudflare WARP.app/Contents/Resources/uninstall.sh", "sudo": true }, "trash": ["/Library/LaunchDaemons/com.cloudflare.1dot1dot1dot1.macos.warp.daemon.plist"] }] }
          ]
        }
      ]
    }"#;

    #[test]
    fn parses_brew_json_and_ignores_zap_script() {
        let casks = homebrew::parse_brew_casks_json(SAMPLE_BREW_JSON).expect("parse brew JSON");
        assert_eq!(casks.len(), 2);

        let warp = &casks[1];
        assert!(warp.has_zap_script);
        assert_eq!(warp.quit_ids, vec!["com.cloudflare.1dot1dot1dot1.macos"]);
        assert_eq!(
            warp.zap_trash,
            vec!["/Library/LaunchDaemons/com.cloudflare.1dot1dot1dot1.macos.warp.daemon.plist"]
        );
        assert!(!warp.zap_trash.iter().any(|p| p.contains("uninstall.sh")));

        let matched_discord =
            homebrew::match_cask_for_app("/Applications/Discord.app", "Discord", "com.hnc.Discord", &casks);
        assert_eq!(matched_discord.map(|c| c.token.as_str()), Some("discord"));

        let matched_warp = homebrew::match_cask_for_app(
            "/Applications/Cloudflare WARP.app",
            "Cloudflare WARP",
            "com.cloudflare.1dot1dot1dot1.macos",
            &casks,
        );
        assert_eq!(matched_warp.map(|c| c.token.as_str()), Some("cloudflare-warp"));
    }

    #[test]
    fn guardrails_block_system_maitils_traversal_and_roots() {
        let home = "/Users/tester";
        let protected = vec!["com.pinned.app".to_string()];

        assert_eq!(
            guardrails::classify_app_protection("/Applications/Safari.app", "com.apple.Safari", &protected),
            guardrails::AppProtectionStatus::SystemApp
        );
        assert_eq!(
            guardrails::classify_app_protection("/Applications/Maitils.app", "local.kuranne.Maitils", &protected),
            guardrails::AppProtectionStatus::MaitilsSelf
        );
        assert_eq!(
            guardrails::classify_app_protection("/Applications/Pinned.app", "com.pinned.app", &protected),
            guardrails::AppProtectionStatus::UserProtected
        );
        assert_eq!(
            guardrails::classify_app_protection("/Applications/Discord.app", "com.hnc.Discord", &protected),
            guardrails::AppProtectionStatus::Allowed
        );

        let checks = [
            "/System/Library/CoreServices/Finder.app",
            "/Users/tester/Library",
            "/Users/tester/Library/Application Support",
            "/Users/tester/.config/maitils",
            "/Users/tester/Library/Preferences/../Keychains/login.keychain-db",
            "/Users/tester/Library/Preferences/com.apple.dock.plist",
            "/Users/tester/Library/Preferences/com.pinned.app.plist",
        ];
        for bad in checks {
            let res = guardrails::validate_single_target(bad, false, home, &protected);
            assert!(!res.allowed, "expected blocked path: {bad}");
        }

        let good_user = guardrails::validate_single_target(
            "/Users/tester/Library/Caches/com.hnc.Discord",
            false,
            home,
            &protected,
        );
        assert!(good_user.allowed);
        assert!(!good_user.requires_admin);

        let good_root = guardrails::validate_single_target(
            "/Library/LaunchDaemons/com.example.helper.plist",
            false,
            home,
            &protected,
        );
        assert!(good_root.allowed);
        assert!(good_root.requires_admin);
    }

    #[test]
    fn scanner_respects_three_depth_levels_and_preselection() {
        let base_entries = vec![
            scanner::FsEntry {
                path: "/Users/tester/Library/Preferences/com.acme.foopad.plist".into(),
                name: "com.acme.foopad.plist".into(),
                parent_group: "Preferences".into(),
                is_dir: false,
            },
            scanner::FsEntry {
                path: "/Library/LaunchDaemons/com.acme.foopad.daemon.plist".into(),
                name: "com.acme.foopad.daemon.plist".into(),
                parent_group: "LaunchDaemons".into(),
                is_dir: false,
            },
            scanner::FsEntry {
                path: "/Users/tester/Library/Application Support/FooPad".into(),
                name: "FooPad".into(),
                parent_group: "Application Support".into(),
                is_dir: true,
            },
            scanner::FsEntry {
                path: "/Users/tester/Library/Group Containers/ABCD123456.acme.shared".into(),
                name: "ABCD123456.acme.shared".into(),
                parent_group: "Group Containers".into(),
                is_dir: true,
            },
            scanner::FsEntry {
                path: "/Users/tester/Library/Application Support/FooPad/cache".into(),
                name: "cache".into(),
                parent_group: "Application Support".into(),
                is_dir: true,
            },
        ];

        let mut input = scanner::MatchResidualsInput {
            app_path: "/Applications/FooPad.app".into(),
            app_name: "FooPad".into(),
            bundle_id: "com.acme.foopad".into(),
            executable_name: "FooPad".into(),
            depth: scanner::ScanDepth::Safe,
            home_dir: "/Users/tester".into(),
            protected_apps: vec![],
            cask: None,
            zap_expanded_paths: vec![],
            pkgutil_files: vec![],
            library_entries: base_entries,
            dotfile_entries: vec![scanner::FsEntry {
                path: "/Users/tester/.config/foopad".into(),
                name: "foopad".into(),
                parent_group: "Dotfiles".into(),
                is_dir: true,
            }],
            include_app_bundle: false,
        };

        let safe = scanner::match_residuals(&input);
        assert_eq!(safe.len(), 1);
        assert!(safe[0].preselected);
        assert_eq!(safe[0].confidence, scanner::ResidualConfidence::High);

        input.depth = scanner::ScanDepth::Moderate;
        let moderate = scanner::match_residuals(&input);
        assert_eq!(moderate.len(), 4);
        assert!(!moderate
            .iter()
            .any(|i| i.path.ends_with("FooPad/cache")));
        let name_match = moderate
            .iter()
            .find(|i| i.path.ends_with("/FooPad"))
            .unwrap();
        assert!(!name_match.preselected);
        assert_eq!(name_match.confidence, scanner::ResidualConfidence::Medium);

        input.depth = scanner::ScanDepth::Advanced;
        let advanced = scanner::match_residuals(&input);
        assert_eq!(advanced.len(), 5);
        let fuzzy = advanced
            .iter()
            .find(|i| i.path.contains("ABCD123456.acme.shared"))
            .unwrap();
        assert!(!fuzzy.preselected);
        assert_eq!(fuzzy.confidence, scanner::ResidualConfidence::Fuzzy);
    }

    #[test]
    fn orphan_scanner_excludes_apple_maitils_and_installed_apps() {
        let input = scanner::MatchOrphansInput {
            home_dir: "/Users/tester".into(),
            installed_bundle_ids: vec!["com.hnc.Discord".into()],
            installed_app_names: vec!["Discord".into()],
            protected_apps: vec![],
            library_entries: vec![
                scanner::FsEntry {
                    path: "/Users/tester/Library/Preferences/com.apple.Finder.plist".into(),
                    name: "com.apple.Finder.plist".into(),
                    parent_group: "Preferences".into(),
                    is_dir: false,
                },
                scanner::FsEntry {
                    path: "/Users/tester/Library/Preferences/local.kuranne.Maitils.plist".into(),
                    name: "local.kuranne.Maitils.plist".into(),
                    parent_group: "Preferences".into(),
                    is_dir: false,
                },
                scanner::FsEntry {
                    path: "/Users/tester/Library/Caches/com.hnc.Discord".into(),
                    name: "com.hnc.Discord".into(),
                    parent_group: "Caches".into(),
                    is_dir: true,
                },
                scanner::FsEntry {
                    path: "/Users/tester/Library/Caches/com.ghost.oldapp".into(),
                    name: "com.ghost.oldapp".into(),
                    parent_group: "Caches".into(),
                    is_dir: true,
                },
            ],
        };

        let groups = scanner::match_orphans(&input);
        assert_eq!(groups.len(), 1);
        assert_eq!(groups[0].key, "com.ghost.oldapp");
        assert_eq!(groups[0].items.len(), 1);
    }

    #[test]
    fn report_formats_markdown_json_and_totals() {
        let out = report::format_report(&report::ReportInput {
            mode: "Uninstall".into(),
            timestamp: "2026-12-31T18:00:00Z".into(),
            app_name: "GhostApp".into(),
            bundle_id: "com.ghost.app".into(),
            cask_token: Some("ghost-app".into()),
            cask_result: Some("Uninstalled via brew".into()),
            items: vec![
                report::ExecutionItemOutcome {
                    path: "/Users/tester/Library/Caches/com.ghost.app".into(),
                    status: report::ExecutionStatus::Removed,
                    size_bytes: 2 * 1024 * 1024,
                    note: None,
                },
                report::ExecutionItemOutcome {
                    path: "/Library/LaunchDaemons/com.ghost.daemon.plist".into(),
                    status: report::ExecutionStatus::Skipped,
                    size_bytes: 4096,
                    note: Some("Admin prompt cancelled".into()),
                },
            ],
        });
        assert_eq!(out.removed_count, 1);
        assert_eq!(out.skipped_count, 1);
        assert_eq!(out.failed_count, 0);
        assert_eq!(out.total_reclaimed_bytes, 2 * 1024 * 1024);
        assert_eq!(out.formatted_reclaimed, "2.0 MB");
        assert!(out.markdown.contains("GhostApp"));
        assert!(out.markdown.contains("2.0 MB"));
        assert!(out.json.contains("\"ghost-app\""));
    }

    #[test]
    fn plugin_manifest_ui_and_custom_envelopes_work() {
        let manifest = AppUninstallerPlugin::manifest();
        assert_eq!(manifest.id, "kuranne/app-uninstaller");
        assert_eq!(manifest.plugin_api_version, PLUGIN_API_VERSION);
        assert_eq!(manifest.contracts.len(), 10);

        let mut plugin = AppUninstallerPlugin;
        let ui_en = plugin.render_ui(&json!({ "locale": "en", "enabled": true }));
        assert_eq!(ui_en.title, "App Uninstaller");
        assert_eq!(ui_en.sections.len(), 6);

        let ui_th = plugin.render_ui(&json!({ "locale": "th", "enabled": true }));
        assert!(ui_th.subtitle.contains("Homebrew"));

        let resp = plugin.handle_event(
            &json!({}),
            UiEventEnvelope::custom(
                custom_events::PARSE_BREW_CASKS,
                json!({ "raw_json": SAMPLE_BREW_JSON }),
            ),
        );
        assert_eq!(resp.effects.len(), 1);
        assert_eq!(resp.effects[0].kind, custom_effects::BREW_CASKS_RESULT);
        assert_eq!(resp.effects[0].payload["ok"], true);
        assert_eq!(resp.effects[0].payload["casks"].as_array().unwrap().len(), 2);
    }
}
