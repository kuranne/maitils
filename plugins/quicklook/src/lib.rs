//! Pure-Rust Quick Look plugin providing both declarative Maitils Settings UI (`cdylib`)
//! and C-ABI rendering entrypoints (`staticlib`) for the sandboxed `MaitilsQuickLook.appex`.

pub mod archive;
pub mod binary;
pub mod classifier;
pub mod config;
pub mod folder;
pub mod renderer;
pub mod thumbnail;

use std::collections::BTreeMap;
use std::ffi::{CStr, CString};
use std::os::raw::c_char;
use std::path::Path;

use maitils_plugin_sdk::{
    export_maitils_plugin, platform_library_filename, resolve_locale, t, AdditionalAppExtension,
    AppExtensionManifest, AutomationActionContribution, AutomationParamKind, AutomationParamSpec,
    HostEffect, MaitilsPlugin, PluginActionResponse, PluginManifest, PluginPermission,
    UiActionButton, UiEvent, UiPage, UiPickerOption, UiRow, UiSection, PLUGIN_API_VERSION,
};
use serde::Serialize;
use serde_json::Value;

use crate::config::QuickLookConfig;
use crate::renderer::{render_file, RenderOutcome};

/// Companion preview `.appex` bundle identifier shared with `AppexInfo.plist` and `pluginkit`.
pub const APPEX_BUNDLE_ID: &str = "local.kuranne.maitils.quicklook.preview";

/// Companion thumbnail `.appex` bundle identifier shared with `ThumbnailAppexInfo.plist` and `pluginkit`.
pub const THUMBNAIL_APPEX_BUNDLE_ID: &str = "local.kuranne.maitils.quicklook.thumbnail";

/// Pure-Rust plugin descriptor for Quick Look previews.
pub struct QuickLookPlugin;

impl MaitilsPlugin for QuickLookPlugin {
    fn manifest() -> PluginManifest {
        PluginManifest {
            id: "kuranne/quicklook".into(),
            name: "Quick Look".into(),
            category: "Utilities".into(),
            categories: vec!["Utilities".into()],
            version: env!("CARGO_PKG_VERSION").into(),
            plugin_api_version: PLUGIN_API_VERSION,
            summary: "Preview Markdown, source code, JSON, config files, archives (ZIP/RAR/TAR/ZST), folders, and executables/binaries in Finder.".into(),
            system_image: "eye".into(),
            tint: "blue".into(),
            library: platform_library_filename("maitils_plugin_quicklook"),
            platforms: vec!["macos".into()],
            native_ui: Default::default(),
            permissions: vec![PluginPermission {
                id: "quicklook_extension".into(),
                title: "macOS Quick Look Extension".into(),
                reason: "Registers the sandboxed read-only Maitils Extension with macOS Finder via pluginkit. Enable once in System Settings → Login Items & Extensions → Quick Look.".into(),
            }],
            app_extension: Some(AppExtensionManifest {
                companion_app: "Contents/Resources/Maitils Extension.app".into(),
                appex_path: "Contents/Resources/Maitils Extension.app/Contents/PlugIns/MaitilsQuickLook.appex".into(),
                bundle_id: APPEX_BUNDLE_ID.into(),
                config_mirror_subdir: "MaitilsQuickLook".into(),
                extra_extensions: vec![AdditionalAppExtension {
                    appex_path: "Contents/Resources/Maitils Extension.app/Contents/PlugIns/MaitilsQuickLookThumbnail.appex".into(),
                    bundle_id: THUMBNAIL_APPEX_BUNDLE_ID.into(),
                }],
            }),
            triggers: Vec::new(),
            conditions: Vec::new(),
            url_actions: Vec::new(),
            automation_actions: vec![AutomationActionContribution {
                id: "kuranne/quicklook.set_enabled".into(),
                action: "set_enabled".into(),
                label: "Enable / Disable Quick Look".into(),
                labels: BTreeMap::from([("th".into(), "เปิด/ปิด Quick Look".into())]),
                system_image: "eye".into(),
                params: vec![AutomationParamSpec {
                    key: "enabled".into(),
                    label: "Enabled".into(),
                    labels: BTreeMap::from([("th".into(), "เปิดใช้งาน".into())]),
                    kind: AutomationParamKind::Bool,
                    required: true,
                    default_value: Some(serde_json::json!(true)),
                    placeholder: None,
                    min: None,
                    max: None,
                    options: Vec::new(),
                    dynamic_source: None,
                }],
            }],
            workspace_overrides: Vec::new(),
            services: Vec::new(),
        }
    }

    fn render_ui(ctx: &Value) -> UiPage {
        let loc = resolve_locale(ctx);
        let defaults = QuickLookConfig::default();
        let enabled = ctx_bool(ctx, "enabled", defaults.enabled);
        let status_token = ctx_str(ctx, "appex_status", "not_registered");
        let (status_text, is_warning) = format_appex_status(loc, &status_token);
        let thumb_status_opt = ctx
            .get("thumbnail_appex_status")
            .and_then(Value::as_str)
            .map(|s| format_appex_status(loc, s));

        let enable_markdown = ctx_bool(ctx, "enable_markdown", defaults.enable_markdown);
        let enable_code = ctx_bool(ctx, "enable_code", defaults.enable_code);
        let enable_json = ctx_bool(ctx, "enable_json", defaults.enable_json);
        let enable_config = ctx_bool(ctx, "enable_config", defaults.enable_config);
        let enable_archive = ctx_bool(ctx, "enable_archive", defaults.enable_archive);
        let enable_folder = ctx_bool(ctx, "enable_folder", defaults.enable_folder);
        let enable_binary = ctx_bool(ctx, "enable_binary", defaults.enable_binary);
        let enable_thumbnails = ctx_bool(ctx, "enable_thumbnails", defaults.enable_thumbnails);
        let folder_show_hidden = ctx_bool(ctx, "folder_show_hidden", defaults.folder_show_hidden);
        let folder_preview_readme =
            ctx_bool(ctx, "folder_preview_readme", defaults.folder_preview_readme);
        let archive_hide_macos_metadata = ctx_bool(
            ctx,
            "archive_hide_macos_metadata",
            defaults.archive_hide_macos_metadata,
        );

        let theme = ctx_str(ctx, "theme", &defaults.theme);
        let show_line_numbers = ctx_bool(ctx, "show_line_numbers", defaults.show_line_numbers);
        let wrap_lines = ctx_bool(ctx, "wrap_lines", defaults.wrap_lines);
        let font_size_px = ctx_i64(ctx, "font_size_px", defaults.font_size_px);
        let max_file_size_kb = ctx_i64(ctx, "max_file_size_kb", defaults.max_file_size_kb);
        let max_lines = ctx_i64(ctx, "max_lines", defaults.max_lines);
        let max_archive_entries =
            ctx_i64(ctx, "max_archive_entries", defaults.max_archive_entries);
        let max_folder_items = ctx_i64(ctx, "max_folder_items", defaults.max_folder_items);
        let max_hex_bytes = ctx_i64(ctx, "max_hex_bytes", defaults.max_hex_bytes);

        UiPage {
            title: "Quick Look".into(),
            subtitle: t(
                loc,
                "Preview code, documents, archives, folders, and executables directly in Finder.",
                &[(
                    "th",
                    "พรีวิวโค้ด เอกสาร ไฟล์บีบอัด โฟลเดอร์ และไฟล์ executable ได้ทันทีใน Finder",
                )],
            )
            .into(),
            system_image: "eye".into(),
            tint: "blue".into(),
            help_text: t(
                loc,
                "Runs as a separate sandboxed macOS Quick Look extension with 0 MB idle RAM. Disabled categories fall back to the system previewer.",
                &[(
                    "th",
                    "ทำงานเป็น macOS Quick Look Extension ที่แยก process และติด Sandbox ใช้ RAM 0 MB ตอนไม่ได้พรีวิว ประเภทที่ปิดไว้จะกลับไปใช้ตัวพรีวิวเดิมของระบบ",
                )],
            )
            .into(),
            enabled,
            sections: vec![
                UiSection {
                    title: Some(t(loc, "Extension Status", &[("th", "สถานะส่วนขยาย")]).into()),
                    info_text: Some(
                        t(
                            loc,
                            "Enable Maitils Extension once under System Settings → Login Items & Extensions → Quick Look.",
                            &[(
                                "th",
                                "เปิดใช้งาน Maitils Extension ครั้งแรกใน System Settings → Login Items & Extensions → Quick Look",
                            )],
                        )
                        .into(),
                    ),
                    rows: {
                        let mut status_rows = vec![UiRow::Status {
                            label: t(loc, "Quick Look Preview", &[("th", "Quick Look Preview")]).into(),
                            value: status_text.into(),
                            is_warning,
                            monospace: false,
                        }];
                        if let Some((thumb_text, thumb_warn)) = thumb_status_opt {
                            status_rows.push(UiRow::Status {
                                label: t(loc, "Quick Look Thumbnail", &[("th", "Quick Look Thumbnail")]).into(),
                                value: thumb_text.into(),
                                is_warning: thumb_warn,
                                monospace: false,
                            });
                        }
                        status_rows.push(UiRow::ActionBar {
                            leading: vec![UiActionButton {
                                id: "open_extensions_settings".into(),
                                label: t(loc, "Open System Settings", &[("th", "เปิดการตั้งค่าระบบ")]).into(),
                                disabled: false,
                            }],
                            trailing: vec![
                                UiActionButton {
                                    id: "reregister_appex".into(),
                                    label: t(loc, "Re-register", &[("th", "ลงทะเบียนใหม่")]).into(),
                                    disabled: false,
                                },
                                UiActionButton {
                                    id: "refresh_appex_status".into(),
                                    label: t(loc, "Refresh", &[("th", "รีเฟรช")]).into(),
                                    disabled: false,
                                },
                            ],
                        });
                        status_rows
                    },
                },
                UiSection {
                    title: Some(t(loc, "Preview Categories", &[("th", "ประเภทไฟล์ที่พรีวิว")]).into()),
                    info_text: Some(
                        t(
                            loc,
                            "Hover ⓘ on any row to see supported formats. Disabled categories fall back to macOS Quick Look.",
                            &[(
                                "th",
                                "ชี้ที่ไอคอน ⓘ เพื่อดูนามสกุลไฟล์ที่รองรับ หมวดที่ปิดไว้จะกลับไปใช้ตัวพรีวิวเดิมของ macOS",
                            )],
                        )
                        .into(),
                    ),
                    rows: vec![
                        UiRow::Toggle {
                            id: "enable_markdown".into(),
                            label: "Markdown".into(),
                            value: enable_markdown,
                            info_text: Some(
                                t(
                                    loc,
                                    "Supported: .md, .markdown, .mdx, .mkd (GFM tables, task lists, fenced code highlighting).",
                                    &[(
                                        "th",
                                        "รองรับ: .md, .markdown, .mdx, .mkd (ตาราง GFM, task list, ไฮไลต์โค้ดในบล็อก)",
                                    )],
                                )
                                .into(),
                            ),
                            path_preview: None,
                        },
                        UiRow::Toggle {
                            id: "enable_code".into(),
                            label: t(loc, "Source Code", &[("th", "โค้ดโปรแกรม")]).into(),
                            value: enable_code,
                            info_text: Some(
                                t(
                                    loc,
                                    "Syntax highlighting for Rust, Swift, TypeScript, JavaScript, Python, Go, Zig, C/C++, Java, Kotlin, Shell, SQL, HTML, CSS, Lua, Nix, Typst, and more.",
                                    &[(
                                        "th",
                                        "ไฮไลต์สีสำหรับ Rust, Swift, TypeScript, JavaScript, Python, Go, Zig, C/C++, Java, Kotlin, Shell, SQL, HTML, CSS, Lua, Nix, Typst และอื่นๆ",
                                    )],
                                )
                                .into(),
                            ),
                            path_preview: None,
                        },
                        UiRow::Toggle {
                            id: "enable_json".into(),
                            label: "JSON".into(),
                            value: enable_json,
                            info_text: Some(
                                t(
                                    loc,
                                    "Supported: .json, .jsonc, .jsonl, .geojson. Pretty-prints valid JSON with syntax highlighting.",
                                    &[(
                                        "th",
                                        "รองรับ: .json, .jsonc, .jsonl, .geojson จัดรูปแบบ JSON อัตโนมัติพร้อมไฮไลต์สี",
                                    )],
                                )
                                .into(),
                            ),
                            path_preview: None,
                        },
                        UiRow::Toggle {
                            id: "enable_config".into(),
                            label: t(loc, "Config Files", &[("th", "ไฟล์ตั้งค่า")]).into(),
                            value: enable_config,
                            info_text: Some(
                                t(
                                    loc,
                                    "Supported: .toml, .yaml, .yml, .ini, .conf, .cfg, .xml, .plist, .xcconfig, Dockerfile, Makefile, Justfile, .zshrc, .gitconfig, Cargo.lock.",
                                    &[(
                                        "th",
                                        "รองรับ: .toml, .yaml, .yml, .ini, .conf, .cfg, .xml, .plist, .xcconfig, Dockerfile, Makefile, Justfile, .zshrc, .gitconfig, Cargo.lock",
                                    )],
                                )
                                .into(),
                            ),
                            path_preview: None,
                        },
                        UiRow::Toggle {
                            id: "enable_archive".into(),
                            label: t(loc, "Archives", &[("th", "ไฟล์บีบอัด")]).into(),
                            value: enable_archive,
                            info_text: Some(
                                t(
                                    loc,
                                    "Supported: .zip, .tar, .tar.gz/.tgz, .tar.bz2/.tbz2, .tar.xz/.txz, .tar.zst/.tzst, .zst, .rar (RAR4/RAR5). Pure-Rust header tree inspection (no external CLI).",
                                    &[(
                                        "th",
                                        "รองรับ: .zip, .tar, .tar.gz/.tgz, .tar.bz2/.tbz2, .tar.xz/.txz, .tar.zst/.tzst, .zst, .rar (RAR4/RAR5) แสดงโครงสร้างแบบ tree ด้วย pure-Rust ในตัว",
                                    )],
                                )
                                .into(),
                            ),
                            path_preview: None,
                        },
                        UiRow::Toggle {
                            id: "enable_folder".into(),
                            label: t(loc, "Folder Peek", &[("th", "พรีวิวโฟลเดอร์")]).into(),
                            value: enable_folder,
                            info_text: Some(
                                t(
                                    loc,
                                    "BetterZip/Finder-style single-level directory listing with file icons, kind, size, modified date, and optional README.md preview.",
                                    &[(
                                        "th",
                                        "แสดงรายการไฟล์ในโฟลเดอร์ 1 ระดับพร้อมไอคอน ชนิดไฟล์ ขนาด วันที่แก้ไข และพรีวิว README.md",
                                    )],
                                )
                                .into(),
                            ),
                            path_preview: None,
                        },
                        UiRow::Toggle {
                            id: "enable_binary".into(),
                            label: t(loc, "Executables & Binaries", &[("th", "ไฟล์ Executable และไบนารี")]).into(),
                            value: enable_binary,
                            info_text: Some(
                                t(
                                    loc,
                                    "Inspects Mach-O 64/Universal, ELF, PE/EXE/DLL, WebAssembly, .dylib, .so, .a, .o, and .bin headers (arch, segments, linked dylibs, signature) plus a Hex + ASCII dump.",
                                    &[(
                                        "th",
                                        "ตรวจสอบ header ของ Mach-O 64/Universal, ELF, PE/EXE/DLL, WebAssembly, .dylib, .so, .a, .o, .bin (arch, segments, dylibs, ลายเซ็น) พร้อมตาราง Hex + ASCII",
                                    )],
                                )
                                .into(),
                            ),
                            path_preview: None,
                        },
                        UiRow::Toggle {
                            id: "enable_thumbnails".into(),
                            label: t(loc, "Finder Thumbnails", &[("th", "ภาพพรีวิวไอคอน (Thumbnails)")]).into(),
                            value: enable_thumbnails,
                            info_text: Some(
                                t(
                                    loc,
                                    "Renders lightweight document card thumbnails in Finder Icon and Column View (folders keep native blue icons).",
                                    &[(
                                        "th",
                                        "แสดงภาพพรีวิวเนื้อหาบนไอคอนไฟล์ใน Finder โหมด Icon/Column View (โฟลเดอร์คงไอคอนสีฟ้าเดิม)",
                                    )],
                                )
                                .into(),
                            ),
                            path_preview: None,
                        },
                    ],
                },
                UiSection {
                    title: Some(t(loc, "Folder, Archive & Binary", &[("th", "โฟลเดอร์ ไฟล์บีบอัด และไบนารี")]).into()),
                    info_text: None,
                    rows: vec![
                        UiRow::Toggle {
                            id: "folder_show_hidden".into(),
                            label: t(loc, "Show Hidden Files", &[("th", "แสดงไฟล์ซ่อน")]).into(),
                            value: folder_show_hidden,
                            info_text: Some(
                                t(
                                    loc,
                                    "Include dotfiles (names starting with .) when peeking inside Finder folders.",
                                    &[("th", "รวมไฟล์ที่ขึ้นต้นด้วยจุด (.) เมื่อพรีวิวโฟลเดอร์")],
                                )
                                .into(),
                            ),
                            path_preview: None,
                        },
                        UiRow::Toggle {
                            id: "folder_preview_readme".into(),
                            label: t(loc, "Preview README.md", &[("th", "พรีวิว README.md")]).into(),
                            value: folder_preview_readme,
                            info_text: Some(
                                t(
                                    loc,
                                    "Render README.md inside a card beneath the folder file listing when present.",
                                    &[("th", "แสดง README.md ใต้รายการไฟล์เมื่อโฟลเดอร์นั้นมีไฟล์นี้อยู่")],
                                )
                                .into(),
                            ),
                            path_preview: None,
                        },
                        UiRow::Toggle {
                            id: "archive_hide_macos_metadata".into(),
                            label: t(loc, "Hide macOS Metadata in Archives", &[("th", "ซ่อนไฟล์ระบบ macOS ใน Archive")]).into(),
                            value: archive_hide_macos_metadata,
                            info_text: Some(
                                t(
                                    loc,
                                    "Hides AppleDouble (._*), __MACOSX/, and .DS_Store clutter when inspecting archives.",
                                    &[("th", "ซ่อนไฟล์ AppleDouble (._*), __MACOSX/ และ .DS_Store ตอนพรีวิวไฟล์บีบอัด")],
                                )
                                .into(),
                            ),
                            path_preview: None,
                        },
                        UiRow::IntField {
                            id: "max_folder_items".into(),
                            label: t(loc, "Max Folder Items", &[("th", "จำนวนรายการสูงสุดในโฟลเดอร์")]).into(),
                            value: max_folder_items,
                            default_value: 200,
                            min: 20,
                            max: 2000,
                        },
                        UiRow::IntField {
                            id: "max_archive_entries".into(),
                            label: t(loc, "Max Archive Entries", &[("th", "จำนวนรายการสูงสุดในไฟล์บีบอัด")]).into(),
                            value: max_archive_entries,
                            default_value: 500,
                            min: 50,
                            max: 5000,
                        },
                        UiRow::IntField {
                            id: "max_hex_bytes".into(),
                            label: t(loc, "Max Hex Dump (Bytes)", &[("th", "ขนาด Hex Dump สูงสุด (Bytes)")]).into(),
                            value: max_hex_bytes,
                            default_value: 4096,
                            min: 512,
                            max: 16384,
                        },
                    ],
                },
                UiSection {
                    title: Some(t(loc, "Appearance & Limits", &[("th", "หน้าตาและขีดจำกัด")]).into()),
                    info_text: None,
                    rows: vec![
                        UiRow::Picker {
                            id: "theme".into(),
                            label: t(loc, "Theme", &[("th", "ธีมสี")]).into(),
                            value: theme,
                            segmented: true,
                            options: vec![
                                UiPickerOption {
                                    value: "auto".into(),
                                    label: t(loc, "Auto", &[("th", "อัตโนมัติ")]).into(),
                                    system_image: None,
                                },
                                UiPickerOption {
                                    value: "light".into(),
                                    label: t(loc, "Light", &[("th", "สว่าง")]).into(),
                                    system_image: None,
                                },
                                UiPickerOption {
                                    value: "dark".into(),
                                    label: t(loc, "Dark", &[("th", "มืด")]).into(),
                                    system_image: None,
                                },
                            ],
                        },
                        UiRow::Toggle {
                            id: "show_line_numbers".into(),
                            label: t(loc, "Show Line Numbers", &[("th", "แสดงเลขบรรทัด")]).into(),
                            value: show_line_numbers,
                            info_text: None,
                            path_preview: None,
                        },
                        UiRow::Toggle {
                            id: "wrap_lines".into(),
                            label: t(loc, "Wrap Long Lines", &[("th", "ตัดบรรทัดยาว")]).into(),
                            value: wrap_lines,
                            info_text: None,
                            path_preview: None,
                        },
                        UiRow::IntField {
                            id: "font_size_px".into(),
                            label: t(loc, "Font Size (px)", &[("th", "ขนาดตัวอักษร (px)")]).into(),
                            value: font_size_px,
                            default_value: 13,
                            min: 10,
                            max: 24,
                        },
                        UiRow::IntField {
                            id: "max_file_size_kb".into(),
                            label: t(loc, "Max File Size (KB)", &[("th", "ขนาดไฟล์สูงสุด (KB)")]).into(),
                            value: max_file_size_kb,
                            default_value: 512,
                            min: 32,
                            max: 4096,
                        },
                        UiRow::IntField {
                            id: "max_lines".into(),
                            label: t(loc, "Max Lines", &[("th", "จำนวนบรรทัดสูงสุด")]).into(),
                            value: max_lines,
                            default_value: 2000,
                            min: 100,
                            max: 10000,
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
                value: Value::Bool(value),
            }),
            UiEvent::SetBool { id, value } => match id.as_str() {
                "enable_markdown" | "enable_code" | "enable_json" | "enable_config"
                | "enable_archive" | "enable_folder" | "enable_binary"
                | "enable_thumbnails" | "folder_show_hidden" | "folder_preview_readme"
                | "archive_hide_macos_metadata" | "show_line_numbers" | "wrap_lines" => PluginActionResponse::single(HostEffect::SetField {
                    key: id,
                    value: Value::Bool(value),
                }),
                _ => PluginActionResponse::none(),
            },
            UiEvent::SetString { id, value } if id == "theme" => {
                let normalized = match value.as_str() {
                    "light" => "light",
                    "dark" => "dark",
                    _ => "auto",
                };
                PluginActionResponse::single(HostEffect::SetField {
                    key: "theme".into(),
                    value: Value::String(normalized.into()),
                })
            }
            UiEvent::SetInt { id, value } => match id.as_str() {
                "font_size_px" => PluginActionResponse::single(HostEffect::SetField {
                    key: id,
                    value: Value::from(value.clamp(10, 24)),
                }),
                "max_file_size_kb" => PluginActionResponse::single(HostEffect::SetField {
                    key: id,
                    value: Value::from(value.clamp(32, 4096)),
                }),
                "max_lines" => PluginActionResponse::single(HostEffect::SetField {
                    key: id,
                    value: Value::from(value.clamp(100, 10_000)),
                }),
                "max_archive_entries" => PluginActionResponse::single(HostEffect::SetField {
                    key: id,
                    value: Value::from(value.clamp(50, 5_000)),
                }),
                "max_folder_items" => PluginActionResponse::single(HostEffect::SetField {
                    key: id,
                    value: Value::from(value.clamp(20, 2_000)),
                }),
                "max_hex_bytes" => PluginActionResponse::single(HostEffect::SetField {
                    key: id,
                    value: Value::from(value.clamp(512, 16_384)),
                }),
                _ => PluginActionResponse::none(),
            },
            UiEvent::TriggerAction { id } => match id.as_str() {
                "open_extensions_settings" | "reregister_appex" | "refresh_appex_status" => {
                    PluginActionResponse::single(HostEffect::CapabilityAction { action: id })
                }
                _ => PluginActionResponse::none(),
            },
            UiEvent::ResetDefaults => PluginActionResponse::single(HostEffect::ResetDefaults),
            _ => PluginActionResponse::none(),
        }
    }
}

export_maitils_plugin!(QuickLookPlugin);

fn format_appex_status<'a>(loc: &str, token: &str) -> (&'a str, bool) {
    match token {
        "active" => (t(loc, "Active", &[("th", "กำลังใช้งาน")]), false),
        "disabled_by_user" => (
            t(
                loc,
                "Disabled in System Settings",
                &[("th", "ถูกปิดไว้ในตั้งค่าระบบ")],
            ),
            true,
        ),
        "needs_approval" => (
            t(
                loc,
                "Enable in System Settings",
                &[("th", "กรุณาเปิดสิทธิ์ในตั้งค่าระบบ")],
            ),
            true,
        ),
        "error" => (
            t(loc, "Status Error", &[("th", "ตรวจสอบสถานะไม่สำเร็จ")]),
            true,
        ),
        _ => (
            t(loc, "Not Registered", &[("th", "ยังไม่ได้ลงทะเบียน")]),
            true,
        ),
    }
}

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

#[derive(Serialize)]
struct RenderEnvelope {
    ok: bool,
    skipped: bool,
    html: String,
    error: String,
}

/// Renders a file for the sandboxed macOS Quick Look extension and returns a heap-allocated JSON string.
///
/// # Safety
/// `file_path` must be a valid NUL-terminated UTF-8 C string; `config_path` may be null or valid UTF-8.
/// The returned pointer must be released with [`maitils_ql_free_string`].
#[no_mangle]
pub unsafe extern "C" fn maitils_ql_render_file(
    file_path: *const c_char,
    config_path: *const c_char,
) -> *mut c_char {
    let envelope = if file_path.is_null() {
        RenderEnvelope {
            ok: false,
            skipped: false,
            html: String::new(),
            error: "file_path is null".into(),
        }
    } else {
        let raw_file = CStr::from_ptr(file_path).to_string_lossy();
        let cfg_path_str = if config_path.is_null() {
            None
        } else {
            let s = CStr::from_ptr(config_path).to_string_lossy().into_owned();
            if s.is_empty() {
                None
            } else {
                Some(s)
            }
        };
        let cfg = QuickLookConfig::load_from_path(cfg_path_str.as_deref().map(Path::new));
        match render_file(Path::new(raw_file.as_ref()), &cfg) {
            RenderOutcome::Rendered { html } => RenderEnvelope {
                ok: true,
                skipped: false,
                html,
                error: String::new(),
            },
            RenderOutcome::Skipped => RenderEnvelope {
                ok: true,
                skipped: true,
                html: String::new(),
                error: String::new(),
            },
            RenderOutcome::Error(err) => RenderEnvelope {
                ok: false,
                skipped: false,
                html: String::new(),
                error: err,
            },
        }
    };

    let json = serde_json::to_string(&envelope).unwrap_or_else(|_| {
        r#"{"ok":false,"skipped":false,"html":"","error":"serialization failed"}"#.into()
    });
    let safe = if json.contains('\0') {
        json.replace('\0', "")
    } else {
        json
    };
    CString::new(safe)
        .map(CString::into_raw)
        .unwrap_or(std::ptr::null_mut())
}

/// Extracts compact thumbnail metadata and preview lines for `MaitilsQuickLookThumbnail.appex`.
///
/// # Safety
/// `file_path` must be a valid NUL-terminated UTF-8 C string; `config_path` may be null or valid UTF-8.
/// The returned pointer must be released with [`maitils_ql_free_string`].
#[no_mangle]
pub unsafe extern "C" fn maitils_ql_thumbnail_data(
    file_path: *const c_char,
    config_path: *const c_char,
) -> *mut c_char {
    let payload = if file_path.is_null() {
        crate::thumbnail::ThumbnailData {
            ok: false,
            skipped: false,
            badge: String::new(),
            accent_hex: String::new(),
            title: String::new(),
            subtitle: String::new(),
            lines: Vec::new(),
            error: "file_path is null".into(),
        }
    } else {
        let raw_file = CStr::from_ptr(file_path).to_string_lossy();
        let cfg_path_str = if config_path.is_null() {
            None
        } else {
            let s = CStr::from_ptr(config_path).to_string_lossy().into_owned();
            if s.is_empty() {
                None
            } else {
                Some(s)
            }
        };
        let cfg = QuickLookConfig::load_from_path(cfg_path_str.as_deref().map(Path::new));
        crate::thumbnail::build_thumbnail_data(Path::new(raw_file.as_ref()), &cfg)
    };

    let json = serde_json::to_string(&payload).unwrap_or_else(|_| {
        r#"{"ok":false,"skipped":false,"badge":"","accent_hex":"","title":"","subtitle":"","lines":[],"error":"serialization failed"}"#.into()
    });
    let safe = if json.contains('\0') {
        json.replace('\0', "")
    } else {
        json
    };
    CString::new(safe)
        .map(CString::into_raw)
        .unwrap_or(std::ptr::null_mut())
}

/// Frees a JSON string previously returned by [`maitils_ql_render_file`] or [`maitils_ql_thumbnail_data`].
///
/// # Safety
/// `ptr` must be null or a pointer returned by [`maitils_ql_render_file`] that has not been freed yet.
#[no_mangle]
pub unsafe extern "C" fn maitils_ql_free_string(ptr: *mut c_char) {
    if !ptr.is_null() {
        drop(CString::from_raw(ptr));
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::classifier::{classify_path, is_likely_binary, PreviewCategory};
    use std::fs;
    use std::time::{SystemTime, UNIX_EPOCH};

    fn temp_file(name: &str, contents: &[u8]) -> std::path::PathBuf {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!("maitils-ql-test-{nanos}"));
        fs::create_dir_all(&dir).unwrap();
        let path = dir.join(name);
        fs::write(&path, contents).unwrap();
        path
    }

    #[test]
    fn classifies_extensions_and_special_filenames() {
        assert_eq!(classify_path(Path::new("README.md")).category, PreviewCategory::Markdown);
        assert_eq!(classify_path(Path::new("data.json")).category, PreviewCategory::Json);
        assert_eq!(classify_path(Path::new("Cargo.toml")).category, PreviewCategory::Config);
        assert_eq!(classify_path(Path::new("config.yaml")).category, PreviewCategory::Config);
        assert_eq!(classify_path(Path::new("Dockerfile")).language_label, "Dockerfile");
        assert_eq!(classify_path(Path::new("main.rs")).category, PreviewCategory::Code);
        assert_eq!(classify_path(Path::new("libfoo.dylib")).category, PreviewCategory::Binary);
        assert_eq!(classify_path(Path::new("app.tar.zst")).category, PreviewCategory::Archive);
        assert_eq!(classify_path(Path::new("photo.png")).category, PreviewCategory::Unsupported);
    }

    #[test]
    fn detects_binary_nul_bytes() {
        assert!(is_likely_binary(b"hello\0world"));
        assert!(!is_likely_binary(b"fn main() {}\n"));
    }

    #[test]
    fn renders_markdown_gfm_and_code_block() {
        let path = temp_file(
            "README.md",
            b"# Title\n\n| A | B |\n|---|---|\n| 1 | 2 |\n\n```rust\nfn main() {}\n```\n",
        );
        let outcome = render_file(&path, &QuickLookConfig::default());
        let RenderOutcome::Rendered { html } = outcome else {
            panic!("expected rendered markdown");
        };
        assert!(html.contains("<table>"));
        assert!(html.contains("markdown-body"));
        assert!(html.contains("md-mode-preview"));
        assert!(html.contains("md-mode-code"));
        assert!(html.contains("md-segmented"));
        assert!(html.contains("md-view-preview"));
        assert!(html.contains("md-view-code"));
        assert!(html.contains("fn"));
        let _ = fs::remove_dir_all(path.parent().unwrap());
    }

    #[test]
    fn balances_spans_per_line_and_isolates_dark_theme_css() {
        let balanced = crate::renderer::balance_html_lines(
            "<span class=\"a\">line1\n<span class=\"b\">line2</span>\nline3</span>",
        );
        assert_eq!(balanced.len(), 3);
        for line in balanced {
            assert_eq!(line.matches("<span").count(), line.matches("</span>").count());
        }

        let json_path = temp_file("sample.json", br#"{"key":"value","ok":true}"#);
        let RenderOutcome::Rendered { html } = render_file(&json_path, &QuickLookConfig::default()) else {
            panic!("expected valid json render");
        };
        assert!(html.contains("@media (prefers-color-scheme: light)"));
        assert!(html.contains("@media (prefers-color-scheme: dark)"));
        assert!(html.contains("#79c0ff"));
        for chunk in html.split(r#"<div class="code-line">"#).skip(1) {
            let line_html = chunk.split("</div>").next().unwrap_or("");
            assert_eq!(
                line_html.matches("<span").count(),
                line_html.matches("</span>").count(),
                "unbalanced spans in line: {line_html}"
            );
        }
        let _ = fs::remove_dir_all(json_path.parent().unwrap());
    }

    #[test]
    fn renders_toml_highlighting_and_respects_toggles_and_truncation() {
        let path = temp_file(
            "sample.toml",
            b"# comment\n[section]\nname = \"maitils\"\nenabled = true\ncount = 42\n",
        );
        let RenderOutcome::Rendered { html } = render_file(&path, &QuickLookConfig::default()) else {
            panic!("expected toml render");
        };
        assert!(html.contains("entity name section"));
        assert!(html.contains("constant language boolean"));
        assert!(html.contains("constant numeric"));

        let mut disabled = QuickLookConfig::default();
        disabled.enable_config = false;
        assert_eq!(render_file(&path, &disabled), RenderOutcome::Skipped);
        let _ = fs::remove_dir_all(path.parent().unwrap());

        let long_content = (0..150).map(|i| format!("let x{i} = {i};\n")).collect::<String>();
        let long_path = temp_file("long.rs", long_content.as_bytes());
        let mut limited = QuickLookConfig::default();
        limited.max_lines = 100;
        let RenderOutcome::Rendered { html } = render_file(&long_path, &limited) else {
            panic!("expected truncated render");
        };
        assert!(html.contains("Preview truncated"));
        let _ = fs::remove_dir_all(long_path.parent().unwrap());
    }

    #[test]
    fn renders_binary_hex_when_enabled_and_skips_when_disabled() {
        let mut elf_bytes = vec![0u8; 32];
        elf_bytes[0..8].copy_from_slice(b"\x7FELF\x02\x01\x01\x00");
        elf_bytes[16..18].copy_from_slice(&2u16.to_le_bytes());
        elf_bytes[18..20].copy_from_slice(&0xB7u16.to_le_bytes());
        let bin_path = temp_file("fake.bin", &elf_bytes);
        let RenderOutcome::Rendered { html } = render_file(&bin_path, &QuickLookConfig::default()) else {
            panic!("expected binary hex render");
        };
        assert!(html.contains("ELF64"));
        assert!(html.contains("00000000"));

        let mut disabled = QuickLookConfig::default();
        disabled.enable_binary = false;
        assert_eq!(render_file(&bin_path, &disabled), RenderOutcome::Skipped);
        let _ = fs::remove_dir_all(bin_path.parent().unwrap());

        let md_path = temp_file("abi.md", b"# Hello ABI\n");
        let c_file = CString::new(md_path.to_str().unwrap()).unwrap();
        let ptr = unsafe { maitils_ql_render_file(c_file.as_ptr(), std::ptr::null()) };
        assert!(!ptr.is_null());
        let json = unsafe { CStr::from_ptr(ptr).to_string_lossy().into_owned() };
        unsafe { maitils_ql_free_string(ptr) };
        let parsed: Value = serde_json::from_str(&json).unwrap();
        assert_eq!(parsed["ok"], true);
        assert_eq!(parsed["skipped"], false);
        assert!(parsed["html"].as_str().unwrap().contains("Hello ABI"));
        let _ = fs::remove_dir_all(md_path.parent().unwrap());
    }

    #[test]
    fn inspects_and_renders_tar_and_tar_gz_archives_as_tree() {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!("maitils-ql-tar-{nanos}"));
        fs::create_dir_all(&dir).unwrap();
        let tgz_path = dir.join("sample.tar.gz");

        {
            let file = fs::File::create(&tgz_path).unwrap();
            let enc = flate2::write::GzEncoder::new(file, flate2::Compression::default());
            let mut builder = tar::Builder::new(enc);
            let data = b"hello archive";
            let mut header = tar::Header::new_gnu();
            header.set_size(data.len() as u64);
            header.set_mode(0o644);
            header.set_cksum();
            builder.append_data(&mut header, "docs/hello.txt", &data[..]).unwrap();
            let enc = builder.into_inner().unwrap();
            enc.finish().unwrap();
        }

        let summary = crate::archive::inspect_archive(&tgz_path, 50, true).unwrap();
        assert_eq!(summary.format_label, "TAR.GZ");
        assert_eq!(summary.total_entries, 1);

        let RenderOutcome::Rendered { html } = render_file(&tgz_path, &QuickLookConfig::default()) else {
            panic!("expected rendered tar.gz");
        };
        assert!(html.contains("TAR.GZ"));
        assert!(html.contains("docs"));
        assert!(html.contains("hello.txt"));
        assert!(html.contains("ql-tree-guide"));

        // Verify AppleDouble (._*), __MACOSX/, and .DS_Store filtering.
        let clutter_path = dir.join("clutter.tar");
        {
            let file = fs::File::create(&clutter_path).unwrap();
            let mut builder = tar::Builder::new(file);
            for name in [
                "proj/main.c",
                "proj/._main.c",
                "proj/.DS_Store",
                "__MACOSX/proj/._main.c",
                "._proj",
            ] {
                let data = b"x";
                let mut header = tar::Header::new_gnu();
                header.set_size(data.len() as u64);
                header.set_mode(0o644);
                header.set_cksum();
                builder.append_data(&mut header, name, &data[..]).unwrap();
            }
            builder.finish().unwrap();
        }
        let filtered = crate::archive::inspect_archive(&clutter_path, 50, true).unwrap();
        assert_eq!(filtered.total_entries, 1);
        assert_eq!(filtered.entries[0].path, "proj/main.c");
        let unfiltered = crate::archive::inspect_archive(&clutter_path, 50, false).unwrap();
        assert_eq!(unfiltered.total_entries, 5);

        // Verify plain uncompressed tar misnamed as .tar.gz still inspects via magic bytes.
        let misnamed_path = dir.join("misnamed.tar.gz");
        {
            let file = fs::File::create(&misnamed_path).unwrap();
            let mut builder = tar::Builder::new(file);
            let data = b"plain tar inside";
            let mut header = tar::Header::new_gnu();
            header.set_size(data.len() as u64);
            header.set_mode(0o644);
            header.set_cksum();
            builder.append_data(&mut header, "plain.txt", &data[..]).unwrap();
            builder.finish().unwrap();
        }
        let misnamed_sum = crate::archive::inspect_archive(&misnamed_path, 50, true).unwrap();
        assert_eq!(misnamed_sum.total_entries, 1);
        assert_eq!(misnamed_sum.entries[0].path, "plain.txt");

        // Verify real macOS bsdtar -czf archive when /usr/bin/tar is available.
        if Path::new("/usr/bin/tar").is_file() {
            let src_file = dir.join("bsdtar_input.txt");
            fs::write(&src_file, b"hello bsdtar").unwrap();
            let bsd_tgz = dir.join("bsd.tar.gz");
            let status = std::process::Command::new("/usr/bin/tar")
                .args(["-czf", bsd_tgz.to_str().unwrap(), "-C", dir.to_str().unwrap(), "bsdtar_input.txt"])
                .status();
            if matches!(status, Ok(s) if s.success()) {
                let bsd_sum = crate::archive::inspect_archive(&bsd_tgz, 50, true).unwrap();
                assert!(bsd_sum.total_entries >= 1);
                assert!(bsd_sum.entries.iter().any(|e| e.path.ends_with("bsdtar_input.txt")));
            }

            // Verify real .tar.zst archive when host tar supports --zstd.
            let bsd_tzst = dir.join("bsd.tar.zst");
            let zst_status = std::process::Command::new("/usr/bin/tar")
                .args(["--zstd", "-cf", bsd_tzst.to_str().unwrap(), "-C", dir.to_str().unwrap(), "bsdtar_input.txt"])
                .status();
            if matches!(zst_status, Ok(s) if s.success()) {
                let zst_sum = crate::archive::inspect_archive(&bsd_tzst, 50, true).unwrap();
                assert_eq!(zst_sum.format_label, "TAR.ZST");
                assert!(zst_sum.total_entries >= 1);
                assert!(zst_sum.entries.iter().any(|e| e.path.ends_with("bsdtar_input.txt")));
            }
        }

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn detects_rar5_and_rar4_encrypted_headers() {
        let rar5_enc = [
            0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x01, 0x00,
            0x00, 0x00, 0x00, 0x00,
            0x02,
            0x04,
            0x00,
        ];
        let path5 = temp_file("locked.rar", &rar5_enc);
        let sum5 = crate::archive::inspect_archive(&path5, 50, true).unwrap();
        assert_eq!(sum5.format_label, "RAR5");
        assert!(sum5.note.as_deref().unwrap_or("").contains("Encrypted RAR5"));
        let _ = fs::remove_dir_all(path5.parent().unwrap());

        let rar4_enc = [
            0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x00,
            0x00, 0x00,
            0x73,
            0x80, 0x00,
            0x07, 0x00,
        ];
        let path4 = temp_file("locked4.rar", &rar4_enc);
        let sum4 = crate::archive::inspect_archive(&path4, 50, true).unwrap();
        assert_eq!(sum4.format_label, "RAR4");
        assert!(sum4.note.as_deref().unwrap_or("").contains("Encrypted RAR4"));
        let _ = fs::remove_dir_all(path4.parent().unwrap());

        // Non-encrypted RAR4 file header verifying filename + unpacked size parsing.
        let mut rar4_file = vec![
            0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x00, // RAR4 sig
        ];
        let name = b"hello.txt";
        let head_size = (7 + 25 + name.len()) as u16;
        rar4_file.extend_from_slice(&[0x00, 0x00]); // CRC16
        rar4_file.push(0x74); // file header
        rar4_file.extend_from_slice(&0x0000u16.to_le_bytes()); // flags
        rar4_file.extend_from_slice(&head_size.to_le_bytes());
        rar4_file.extend_from_slice(&0u32.to_le_bytes()); // pack_size
        rar4_file.extend_from_slice(&123u32.to_le_bytes()); // unp_size
        rar4_file.extend_from_slice(&[0u8; 11]); // host_os, crc, ftime, ver, method
        rar4_file.extend_from_slice(&(name.len() as u16).to_le_bytes());
        rar4_file.extend_from_slice(&0u32.to_le_bytes()); // attr
        rar4_file.extend_from_slice(name);
        let path4_ok = temp_file("sample.rar", &rar4_file);
        let sum4_ok = crate::archive::inspect_archive(&path4_ok, 50, true).unwrap();
        assert_eq!(sum4_ok.total_entries, 1);
        assert_eq!(sum4_ok.entries[0].path, "hello.txt");
        assert_eq!(sum4_ok.entries[0].uncompressed_size, 123);
        let _ = fs::remove_dir_all(path4_ok.parent().unwrap());

        // Non-encrypted RAR5 file header verifying filename + unpacked size parsing.
        let mut rar5_file = vec![
            0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x01, 0x00, // RAR5 sig
            0x00, 0x00, 0x00, 0x00, // CRC32
        ];
        let body: Vec<u8> = vec![
            0x02, // head_type = file header
            0x00, // head_flags = 0 (no extra, no data)
            0x00, // file_flags = 0 (not dir, no mtime, no data_crc)
            0x2A, // unpacked_size = 42
            0x00, // attributes
            0x00, // comp_info
            0x00, // host_os
            0x05, // name_len = 5
            b'a', b'.', b't', b'x', b't',
        ];
        rar5_file.push(body.len() as u8);
        rar5_file.extend_from_slice(&body);
        let path5_ok = temp_file("sample5.rar", &rar5_file);
        let sum5_ok = crate::archive::inspect_archive(&path5_ok, 50, true).unwrap();
        assert_eq!(sum5_ok.total_entries, 1);
        assert_eq!(sum5_ok.entries[0].path, "a.txt");
        assert_eq!(sum5_ok.entries[0].uncompressed_size, 42);
        let _ = fs::remove_dir_all(path5_ok.parent().unwrap());
    }

    #[test]
    fn inspects_and_renders_folder_peek_with_hidden_filter_and_readme() {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!("maitils-ql-folder-{nanos}"));
        fs::create_dir_all(dir.join("src")).unwrap();
        fs::write(dir.join(".secret"), b"hidden").unwrap();
        fs::write(dir.join("README.md"), b"# Folder Title\n\nWelcome!\n").unwrap();
        fs::write(dir.join("a.txt"), b"hello").unwrap();

        let RenderOutcome::Rendered { html } = render_file(&dir, &QuickLookConfig::default()) else {
            panic!("expected folder peek render");
        };
        assert!(html.contains("src"));
        assert!(html.contains("Folder Title"));
        assert!(html.contains("ql-readme-card"));
        assert!(html.contains("ql-svg-icon"));
        assert!(!html.contains(".secret"));

        let mut show_hidden = QuickLookConfig::default();
        show_hidden.folder_show_hidden = true;
        show_hidden.folder_preview_readme = false;
        let RenderOutcome::Rendered { html: html_hidden } = render_file(&dir, &show_hidden) else {
            panic!("expected folder peek with hidden files");
        };
        assert!(html_hidden.contains(".secret"));
        assert!(!html_hidden.contains("Folder Title"));

        let mut disabled = QuickLookConfig::default();
        disabled.enable_folder = false;
        assert_eq!(render_file(&dir, &disabled), RenderOutcome::Skipped);

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn builds_thumbnail_data_for_text_json_archive_binary_and_skips_folders() {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!("maitils-ql-thumb-{nanos}"));
        fs::create_dir_all(&dir).unwrap();

        // Folder must be skipped so macOS keeps native blue folder icons.
        assert!(crate::thumbnail::build_thumbnail_data(&dir, &QuickLookConfig::default()).skipped);

        // Minified JSON gets pretty-printed into multiple preview lines.
        let json_path = dir.join("data.json");
        fs::write(&json_path, br#"{"name":"maitils","ok":true}"#).unwrap();
        let jd = crate::thumbnail::build_thumbnail_data(&json_path, &QuickLookConfig::default());
        assert!(jd.ok && !jd.skipped);
        assert_eq!(jd.badge, "JSON");
        assert!(jd.lines.len() >= 3);

        // Disabled thumbnails toggle skips cleanly.
        let mut disabled = QuickLookConfig::default();
        disabled.enable_thumbnails = false;
        assert!(crate::thumbnail::build_thumbnail_data(&json_path, &disabled).skipped);

        // C-ABI round-trip test.
        let c_file = CString::new(json_path.to_str().unwrap()).unwrap();
        let ptr = unsafe { maitils_ql_thumbnail_data(c_file.as_ptr(), std::ptr::null()) };
        assert!(!ptr.is_null());
        let raw = unsafe { CStr::from_ptr(ptr).to_string_lossy().into_owned() };
        unsafe { maitils_ql_free_string(ptr) };
        let parsed: Value = serde_json::from_str(&raw).unwrap();
        assert_eq!(parsed["ok"], true);
        assert_eq!(parsed["skipped"], false);
        assert_eq!(parsed["badge"], "JSON");

        // Binary ELF thumbnail shows format badge and hex lines.
        let mut elf = vec![0u8; 64];
        elf[0..8].copy_from_slice(b"\x7FELF\x02\x01\x01\x00");
        elf[16..18].copy_from_slice(&2u16.to_le_bytes());
        elf[18..20].copy_from_slice(&0xB7u16.to_le_bytes());
        let bin_path = dir.join("tool.bin");
        fs::write(&bin_path, &elf).unwrap();
        let bd = crate::thumbnail::build_thumbnail_data(&bin_path, &QuickLookConfig::default());
        assert!(bd.ok && !bd.skipped);
        assert_eq!(bd.badge, "ELF64");
        assert!(bd.lines.iter().any(|l| l.starts_with("0000:")));

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn decodes_binary_plist_and_auto_detects_zip_containers_by_magic() {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!("maitils-ql-plist-magic-{nanos}"));
        fs::create_dir_all(&dir).unwrap();

        // Binary plist (bplist00) preview and thumbnail.
        let plist_path = dir.join("Info.plist");
        let mut dict = plist::Dictionary::new();
        dict.insert(
            "CFBundleIdentifier".into(),
            plist::Value::String("local.kuranne.maitils.test".into()),
        );
        dict.insert("LSUIElement".into(), plist::Value::Boolean(true));
        plist::Value::Dictionary(dict)
            .to_file_binary(&plist_path)
            .unwrap();

        let RenderOutcome::Rendered { html } = render_file(&plist_path, &QuickLookConfig::default()) else {
            panic!("expected rendered binary plist");
        };
        assert!(html.contains("Binary Plist"));
        assert!(html.contains("CFBundleIdentifier"));
        assert!(html.contains("local.kuranne.maitils.test"));

        let thumb = crate::thumbnail::build_thumbnail_data(&plist_path, &QuickLookConfig::default());
        assert!(thumb.ok && !thumb.skipped);
        assert_eq!(thumb.badge, "PLIST");
        assert_eq!(thumb.accent_hex, "#9333EA");
        assert!(thumb.lines.iter().any(|l| l.contains("CFBundleIdentifier")));

        // ZIP-based container with non-hardcoded .apk extension detected via magic bytes.
        let apk_path = dir.join("sample.apk");
        {
            use std::io::Write;
            let file = fs::File::create(&apk_path).unwrap();
            let mut zw = zip::ZipWriter::new(file);
            let opts = zip::write::SimpleFileOptions::default()
                .compression_method(zip::CompressionMethod::Stored);
            zw.start_file("AndroidManifest.xml", opts).unwrap();
            zw.write_all(b"<manifest/>").unwrap();
            zw.finish().unwrap();
        }

        assert_eq!(classify_path(&apk_path).category, PreviewCategory::Unsupported);
        let RenderOutcome::Rendered { html: apk_html } =
            render_file(&apk_path, &QuickLookConfig::default())
        else {
            panic!("expected magic-detected archive render for .apk");
        };
        assert!(apk_html.contains("ZIP"));
        assert!(apk_html.contains("AndroidManifest.xml"));

        let apk_thumb =
            crate::thumbnail::build_thumbnail_data(&apk_path, &QuickLookConfig::default());
        assert!(apk_thumb.ok && !apk_thumb.skipped);
        assert_eq!(apk_thumb.badge, "ZIP");
        assert!(apk_thumb.lines.iter().any(|l| l.contains("AndroidManifest.xml")));

        // Binary plist exceeding max_bytes must be skipped by decode_binary_plist.
        let plist_len = fs::metadata(&plist_path).unwrap().len() as usize;
        assert!(crate::renderer::decode_binary_plist(&plist_path, plist_len).is_some());
        assert!(crate::renderer::decode_binary_plist(&plist_path, plist_len.saturating_sub(1)).is_none());

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn sanitizes_markdown_html_and_dangerous_urls_with_csp() {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!("maitils-ql-xss-{nanos}"));
        fs::create_dir_all(&dir).unwrap();

        let md_path = dir.join("README.md");
        let payload = concat!(
            "# Safe Title\n\n",
            "<script>alert(1)</script>\n\n",
            "<img src=x onerror=alert(1)>\n\n",
            "[xss](javascript:alert(1))\n",
            "[ok](https://example.com)\n\n",
            "![svg](data:image/svg+xml,<svg/>)\n\n",
            "```rust\nfn main() {}\n```\n"
        );
        fs::write(&md_path, payload).unwrap();

        let RenderOutcome::Rendered { html } = render_file(&md_path, &QuickLookConfig::default()) else {
            panic!("expected rendered markdown");
        };
        assert!(html.contains(r#"http-equiv="Content-Security-Policy""#));
        assert!(html.contains("default-src 'none'"));
        assert!(!html.contains("<script>alert(1)</script>"));
        assert!(html.contains("&lt;script&gt;alert(1)&lt;/script&gt;"));
        assert!(!html.contains("<img src=x onerror=alert(1)>"));
        assert!(!html.contains(r#"href="javascript:"#));
        assert!(html.contains(r#"href="https://example.com""#));
        assert!(!html.contains(r#"src="data:image/svg+xml"#));
        assert!(html.contains(r#"class="md-code""#));

        // Folder README preview uses the same sanitizer and CSP.
        let RenderOutcome::Rendered { html: folder_html } =
            render_file(&dir, &QuickLookConfig::default())
        else {
            panic!("expected rendered folder preview");
        };
        assert!(folder_html.contains(r#"http-equiv="Content-Security-Policy""#));
        assert!(!folder_html.contains("<script>alert(1)</script>"));
        assert!(!folder_html.contains(r#"href="javascript:"#));

        let _ = fs::remove_dir_all(&dir);
    }
}
