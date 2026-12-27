//! Pure-Rust Quick Look plugin providing both declarative Maitils Settings UI (`cdylib`)
//! and C-ABI rendering entrypoints (`staticlib`) for the sandboxed `MaitilsQuickLook.appex`.

pub mod classifier;
pub mod config;
pub mod renderer;

use std::ffi::{CStr, CString};
use std::os::raw::c_char;
use std::path::Path;

use maitils_plugin_sdk::{
    export_maitils_plugin, platform_library_filename, resolve_locale, t, AppExtensionManifest,
    HostEffect, MaitilsPlugin, PluginActionResponse, PluginManifest, PluginPermission,
    UiActionButton, UiEvent, UiPage, UiPickerOption, UiRow, UiSection, PLUGIN_API_VERSION,
};
use serde::Serialize;
use serde_json::Value;

use crate::config::QuickLookConfig;
use crate::renderer::{render_file, RenderOutcome};

/// Companion `.appex` bundle identifier shared with `AppexInfo.plist` and `pluginkit`.
pub const APPEX_BUNDLE_ID: &str = "local.kuranne.maitils.quicklook.preview";

/// Pure-Rust plugin descriptor for Quick Look previews.
pub struct QuickLookPlugin;

impl MaitilsPlugin for QuickLookPlugin {
    fn manifest() -> PluginManifest {
        PluginManifest {
            id: "quicklook".into(),
            name: "Quick Look".into(),
            category: "Utilities".into(),
            version: env!("CARGO_PKG_VERSION").into(),
            plugin_api_version: PLUGIN_API_VERSION,
            summary: "Preview Markdown, source code (syntax highlighted), JSON, and config files in Finder.".into(),
            system_image: "eye".into(),
            tint: "blue".into(),
            library: platform_library_filename("maitils_plugin_quicklook"),
            platforms: vec!["macos".into()],
            native_ui: Default::default(),
            permissions: vec![PluginPermission {
                id: "quicklook_extension".into(),
                title: "macOS Quick Look Extension".into(),
                reason: "Registers a sandboxed read-only companion extension with macOS Finder via pluginkit. Enable once in System Settings → Login Items & Extensions → Quick Look.".into(),
            }],
            app_extension: Some(AppExtensionManifest {
                companion_app: "Contents/Resources/MaitilsQuickLookHost.app".into(),
                appex_path: "Contents/Resources/MaitilsQuickLookHost.app/Contents/PlugIns/MaitilsQuickLook.appex".into(),
                bundle_id: APPEX_BUNDLE_ID.into(),
                config_mirror_subdir: "MaitilsQuickLook".into(),
            }),
        }
    }

    fn render_ui(ctx: &Value) -> UiPage {
        let loc = resolve_locale(ctx);
        let enabled = ctx_bool(ctx, "enabled", true);
        let status_token = ctx_str(ctx, "appex_status", "not_registered");
        let (status_text, is_warning) = format_appex_status(loc, &status_token);

        let enable_markdown = ctx_bool(ctx, "enable_markdown", true);
        let enable_code = ctx_bool(ctx, "enable_code", true);
        let enable_json = ctx_bool(ctx, "enable_json", true);
        let enable_config = ctx_bool(ctx, "enable_config", true);

        let theme = ctx_str(ctx, "theme", "auto");
        let show_line_numbers = ctx_bool(ctx, "show_line_numbers", true);
        let wrap_lines = ctx_bool(ctx, "wrap_lines", false);
        let font_size_px = ctx_i64(ctx, "font_size_px", 13);
        let max_file_size_kb = ctx_i64(ctx, "max_file_size_kb", 512);
        let max_lines = ctx_i64(ctx, "max_lines", 2000);

        UiPage {
            title: "Quick Look".into(),
            subtitle: t(
                loc,
                "Preview Markdown, source code, JSON, and config files directly in Finder.",
                &[(
                    "th",
                    "พรีวิวไฟล์ Markdown, โค้ดพร้อมไฮไลต์สี, JSON และไฟล์ config ได้ทันทีใน Finder",
                )],
            )
            .into(),
            system_image: "eye".into(),
            tint: "blue".into(),
            help_text: t(
                loc,
                "Runs as a separate sandboxed macOS Quick Look extension with 0 MB idle RAM. When a category is turned off, Finder falls back to the built-in previewer.",
                &[(
                    "th",
                    "ทำงานเป็น macOS Quick Look Extension ที่แยก process และติด Sandbox ใช้ RAM 0 MB ตอนไม่ได้พรีวิว เมื่อปิดหมวดใดหมวดหนึ่ง Finder จะกลับไปใช้ตัวพรีวิวเดิมของระบบ",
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
                            "macOS requires enabling newly installed Quick Look extensions once under System Settings → Login Items & Extensions → Quick Look.",
                            &[(
                                "th",
                                "macOS กำหนดให้กดเปิดใช้งาน Quick Look Extension ครั้งแรกใน System Settings → Login Items & Extensions → Quick Look",
                            )],
                        )
                        .into(),
                    ),
                    rows: vec![UiRow::StatusWithActions {
                        label: t(loc, "Finder Quick Look", &[("th", "Quick Look ใน Finder")]).into(),
                        value: status_text.into(),
                        is_warning,
                        actions: vec![
                            UiActionButton {
                                id: "open_extensions_settings".into(),
                                label: t(loc, "Open System Settings", &[("th", "เปิดการตั้งค่าระบบ")]).into(),
                                disabled: false,
                            },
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
                    }],
                },
                UiSection {
                    title: Some(t(loc, "Preview Categories", &[("th", "ประเภทไฟล์ที่พรีวิว")]).into()),
                    info_text: Some(
                        t(
                            loc,
                            "Disabled categories fall back cleanly to macOS's built-in Quick Look previewer.",
                            &[(
                                "th",
                                "ประเภทไฟล์ที่ปิดไว้จะกลับไปใช้ตัวพรีวิวเดิมของ macOS",
                            )],
                        )
                        .into(),
                    ),
                    rows: vec![
                        UiRow::Toggle {
                            id: "enable_markdown".into(),
                            label: t(
                                loc,
                                "Markdown (.md, .markdown, .mdx)",
                                &[("th", "Markdown (.md, .markdown, .mdx)")],
                            )
                            .into(),
                            value: enable_markdown,
                        },
                        UiRow::Toggle {
                            id: "enable_code".into(),
                            label: t(
                                loc,
                                "Source Code (Syntax Highlighting)",
                                &[("th", "โค้ดโปรแกรม (Syntax Highlighting)")],
                            )
                            .into(),
                            value: enable_code,
                        },
                        UiRow::Toggle {
                            id: "enable_json".into(),
                            label: t(
                                loc,
                                "JSON / JSONC (Pretty-formatted)",
                                &[("th", "JSON / JSONC (จัดรูปแบบอัตโนมัติ)")],
                            )
                            .into(),
                            value: enable_json,
                        },
                        UiRow::Toggle {
                            id: "enable_config".into(),
                            label: t(
                                loc,
                                "Config Files (TOML, YAML, INI, Dockerfile)",
                                &[("th", "ไฟล์ตั้งค่า (TOML, YAML, INI, Dockerfile)")],
                            )
                            .into(),
                            value: enable_config,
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
                                },
                                UiPickerOption {
                                    value: "light".into(),
                                    label: t(loc, "Light", &[("th", "สว่าง")]).into(),
                                },
                                UiPickerOption {
                                    value: "dark".into(),
                                    label: t(loc, "Dark", &[("th", "มืด")]).into(),
                                },
                            ],
                        },
                        UiRow::Toggle {
                            id: "show_line_numbers".into(),
                            label: t(loc, "Show Line Numbers", &[("th", "แสดงเลขบรรทัด")]).into(),
                            value: show_line_numbers,
                        },
                        UiRow::Toggle {
                            id: "wrap_lines".into(),
                            label: t(loc, "Wrap Long Lines", &[("th", "ตัดบรรทัดยาว")]).into(),
                            value: wrap_lines,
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
                | "show_line_numbers" | "wrap_lines" => {
                    PluginActionResponse::single(HostEffect::SetField {
                        key: id,
                        value: Value::Bool(value),
                    })
                }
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
        "error" => (t(loc, "Status Error", &[("th", "ตรวจสอบสถานะไม่สำเร็จ")]), true),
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

/// Frees a JSON string previously returned by [`maitils_ql_render_file`].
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
        assert_eq!(classify_path(Path::new("App.swift")).category, PreviewCategory::Code);
        assert_eq!(classify_path(Path::new("index.ts")).category, PreviewCategory::Code);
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
        assert!(html.contains("fn"));
        let _ = fs::remove_dir_all(path.parent().unwrap());
    }

    #[test]
    fn renders_valid_and_invalid_json() {
        let valid_path = temp_file("good.json", br#"{"a":1,"b":true}"#);
        let RenderOutcome::Rendered { html } = render_file(&valid_path, &QuickLookConfig::default()) else {
            panic!("expected valid json render");
        };
        assert!(html.contains("Valid JSON"));
        let _ = fs::remove_dir_all(valid_path.parent().unwrap());

        let invalid_path = temp_file("raw.jsonc", br#"{ /* comment */ "a": 1 }"#);
        let RenderOutcome::Rendered { html } = render_file(&invalid_path, &QuickLookConfig::default()) else {
            panic!("expected raw json fallback");
        };
        assert!(html.contains("Raw JSON"));
        let _ = fs::remove_dir_all(invalid_path.parent().unwrap());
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
    fn skips_binary_files_and_supports_c_abi_roundtrip() {
        let bin_path = temp_file("fake.rs", b"fn\0main() {}");
        assert_eq!(
            render_file(&bin_path, &QuickLookConfig::default()),
            RenderOutcome::Skipped
        );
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
}
