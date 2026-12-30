//! Pure-Rust `Screen OCR & QR` plugin (`kuranne/screen-ocr`, `v0.1.0`, ABI v5).
//!
//! Coordinates offline Thai/English text recognition and QR/barcode decoding powered
//! by Apple Vision and in-process `ScreenCaptureKit` (`SCScreenshotManager`) with a
//! native multi-display crosshair overlay (zero subprocesses, zero temp files).
//! Provides pure-Rust Thai-aware line normalization, strict `http`/`https` URL
//! validation, snippet formatting, declarative EN/TH UI, and Neutral `PluginBus`
//! contracts for `Automation` and URL actions.

use std::collections::BTreeMap;

use maitils_plugin_sdk::{
    export_maitils_plugin, platform_library_filename, resolve_locale, t,
    AutomationActionContribution, AutomationParamKind, AutomationParamSpec, ConditionContribution,
    ConditionValueKind, ContractEntry, HostEffect, LocalizedOption, MaitilsPlugin,
    PluginActionResponse, PluginManifest, PluginPermission, TriggerContribution, UiActionButton,
    UiEvent, UiEventEnvelope, UiPage, UiPickerOption, UiRow, UiSection, UrlActionContribution,
    PLUGIN_API_VERSION,
};
use serde_json::{json, Value};

/// Pure-Rust implementation of the `Screen OCR & QR` Maitils plugin.
pub struct ScreenOCRPlugin;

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
                .map(|s| s.to_string())
                .collect()
        })
        .unwrap_or_default()
}

fn is_no_space_script(ch: char) -> bool {
    let cp = ch as u32;
    (0x0E00..=0x0E7F).contains(&cp) // Thai
        || (0x0E80..=0x0EFF).contains(&cp) // Lao
        || (0x1780..=0x17FF).contains(&cp) // Khmer
        || (0x3040..=0x30FF).contains(&cp) // Hiragana / Katakana
        || (0x4E00..=0x9FFF).contains(&cp) // CJK Unified Ideographs
}

/// Normalizes recognized OCR lines with Thai/CJK-aware line joining.
///
/// - Trims leading/trailing whitespace on each line.
/// - When `keep_line_breaks` is `true`, collapses consecutive blank lines.
/// - When `keep_line_breaks` is `false`, joins adjacent Thai/CJK lines directly without
///   inserting a spurious ASCII space, and inserts `" "` between Latin/other lines.
pub fn normalize_ocr_lines(lines: &[String], keep_line_breaks: bool) -> String {
    let mut cleaned: Vec<&str> = Vec::with_capacity(lines.len());
    let mut prev_blank = true;

    for raw in lines {
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            if keep_line_breaks && !prev_blank {
                cleaned.push("");
                prev_blank = true;
            }
            continue;
        }
        cleaned.push(trimmed);
        prev_blank = false;
    }

    while cleaned.last() == Some(&"") {
        cleaned.pop();
    }

    if keep_line_breaks {
        return cleaned.join("\n");
    }

    let mut out = String::new();
    for line in cleaned {
        if out.is_empty() {
            out.push_str(line);
            continue;
        }
        let prev_char = out.chars().last();
        let next_char = line.chars().next();
        let omit_space = matches!(
            (prev_char, next_char),
            (Some(a), Some(b)) if is_no_space_script(a) && is_no_space_script(b)
        );
        if !omit_space {
            out.push(' ');
        }
        out.push_str(line);
    }
    out
}

/// Returns `Some(url)` only when `raw` is a clean `http://` or `https://` URL with a host.
/// Rejects whitespace/newlines and non-web schemes (`file://`, `javascript:`, `data:`, etc.).
pub fn extract_safe_web_url(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() || trimmed.chars().any(char::is_whitespace) {
        return None;
    }
    let lower = trimmed.to_ascii_lowercase();
    let after_scheme = if let Some(rest) = lower.strip_prefix("https://") {
        rest
    } else if let Some(rest) = lower.strip_prefix("http://") {
        rest
    } else {
        return None;
    };
    let authority = after_scheme
        .split(['/', '?', '#'])
        .next()
        .unwrap_or("");
    let host = authority
        .rsplit('@')
        .next()
        .unwrap_or("")
        .split(':')
        .next()
        .unwrap_or("");
    if host.is_empty() || host.contains("..") {
        return None;
    }
    Some(trimmed.to_string())
}

/// Collapses whitespace into single spaces and truncates cleanly with `"…"`.
pub fn preview_snippet(text: &str, max_chars: usize) -> String {
    let flat = text.split_whitespace().collect::<Vec<_>>().join(" ");
    if max_chars == 0 {
        return String::new();
    }
    let mut chars = flat.chars();
    let taken: String = chars.by_ref().take(max_chars).collect();
    if chars.next().is_some() {
        format!("{taken}…")
    } else {
        taken
    }
}

fn mode_param_spec() -> AutomationParamSpec {
    AutomationParamSpec {
        key: "mode".into(),
        label: "Mode".into(),
        labels: BTreeMap::from([("th".into(), "โหมด".into())]),
        kind: AutomationParamKind::Select,
        required: false,
        default_value: Some(json!("smart")),
        placeholder: None,
        min: None,
        max: None,
        options: vec![
            LocalizedOption::with_th("smart", "Smart (QR first, then OCR)", "อัจฉริยะ (QR ก่อน แล้ว OCR)"),
            LocalizedOption::with_th("text_only", "OCR Text Only", "อ่านข้อความ OCR อย่างเดียว"),
            LocalizedOption::with_th("qr_only", "QR / Barcode Only", "สแกน QR / บาร์โค้ดอย่างเดียว"),
        ],
        dynamic_source: None,
    }
}

impl MaitilsPlugin for ScreenOCRPlugin {
    fn create(_host: maitils_plugin_sdk::HostHandle) -> Self {
        Self
    }

    fn manifest() -> PluginManifest {
        PluginManifest {
            id: "kuranne/screen-ocr".into(),
            name: "Screen OCR & QR".into(),
            category: "Utilities".into(),
            categories: vec![
                "Utilities".into(),
                "Productivity".into(),
                "Automation".into(),
            ],
            version: env!("CARGO_PKG_VERSION").into(),
            plugin_api_version: PLUGIN_API_VERSION,
            summary: "Capture any screen region or clipboard image to extract Thai/English text and decode QR/barcodes offline with Apple Vision.".into(),
            system_image: "text.viewfinder".into(),
            tint: "purple".into(),
            library: platform_library_filename("maitils_plugin_screen_ocr"),
            platforms: vec!["macos".into()],
            native_ui: Default::default(),
            permissions: vec![PluginPermission {
                id: "screen-recording".into(),
                title: "Screen Recording".into(),
                reason: "Captures selected screen regions for offline OCR and QR decoding. Clipboard and file scanning require no extra permissions.".into(),
            }],
            app_extension: None,
            contracts: vec![
                // Triggers
                ContractEntry::automation_trigger(TriggerContribution {
                    id: "kuranne/screen-ocr.text.captured".into(),
                    label: "OCR Text Captured".into(),
                    labels: BTreeMap::from([("th".into(), "อ่านข้อความ OCR สำเร็จ".into())]),
                    group: "OCR & QR".into(),
                    group_labels: BTreeMap::from([("th".into(), "OCR & QR".into())]),
                    system_image: "text.viewfinder".into(),
                    supports_target: true,
                    target_placeholder: Some("Text substring (blank = any)".into()),
                    target_placeholders: BTreeMap::from([(
                        "th".into(),
                        "คำในข้อความ (เว้นว่าง = ทั้งหมด)".into(),
                    )]),
                }),
                ContractEntry::automation_trigger(TriggerContribution {
                    id: "kuranne/screen-ocr.qr.detected".into(),
                    label: "QR / Barcode Detected".into(),
                    labels: BTreeMap::from([("th".into(), "สแกนพบ QR / บาร์โค้ด".into())]),
                    group: "OCR & QR".into(),
                    group_labels: BTreeMap::from([("th".into(), "OCR & QR".into())]),
                    system_image: "qrcode.viewfinder".into(),
                    supports_target: true,
                    target_placeholder: Some("URL or payload substring (blank = any)".into()),
                    target_placeholders: BTreeMap::from([(
                        "th".into(),
                        "URL หรือข้อความใน QR (เว้นว่าง = ทั้งหมด)".into(),
                    )]),
                }),
                // Conditions
                ContractEntry::automation_condition(ConditionContribution {
                    id: "kuranne/screen-ocr.last.contains".into(),
                    label: "Last OCR / QR Contains".into(),
                    labels: BTreeMap::from([("th".into(), "ผล OCR/QR ล่าสุดมีคำว่า".into())]),
                    value_kind: ConditionValueKind::String,
                    value_placeholder: Some("https://  or  invoice".into()),
                }),
                ContractEntry::automation_condition(ConditionContribution {
                    id: "kuranne/screen-ocr.last.is_url".into(),
                    label: "Last OCR / QR Is Web URL".into(),
                    labels: BTreeMap::from([("th".into(), "ผล OCR/QR ล่าสุดเป็นลิงก์เว็บ".into())]),
                    value_kind: ConditionValueKind::Bool,
                    value_placeholder: None,
                }),
                // Automation Actions
                ContractEntry::automation_action(AutomationActionContribution {
                    id: "kuranne/screen-ocr.capture_screen".into(),
                    action: "capture_screen".into(),
                    label: "Capture Screen (OCR & QR)".into(),
                    labels: BTreeMap::from([("th".into(), "จับภาพหน้าจอ (OCR & QR)".into())]),
                    system_image: "text.viewfinder".into(),
                    params: vec![mode_param_spec()],
                }),
                ContractEntry::automation_action(AutomationActionContribution {
                    id: "kuranne/screen-ocr.scan_clipboard".into(),
                    action: "scan_clipboard".into(),
                    label: "Scan Clipboard Image".into(),
                    labels: BTreeMap::from([("th".into(), "สแกนรูปจาก Clipboard".into())]),
                    system_image: "doc.on.clipboard".into(),
                    params: vec![mode_param_spec()],
                }),
                ContractEntry::automation_action(AutomationActionContribution {
                    id: "kuranne/screen-ocr.scan_image_file".into(),
                    action: "scan_image_file".into(),
                    label: "Scan Image File".into(),
                    labels: BTreeMap::from([("th".into(), "สแกนไฟล์รูปภาพ".into())]),
                    system_image: "photo".into(),
                    params: vec![
                        AutomationParamSpec {
                            key: "path".into(),
                            label: "Image Path".into(),
                            labels: BTreeMap::from([("th".into(), "เส้นทางไฟล์รูปภาพ".into())]),
                            kind: AutomationParamKind::Text,
                            required: true,
                            default_value: None,
                            placeholder: Some("~/Desktop/receipt.png".into()),
                            min: None,
                            max: None,
                            options: Vec::new(),
                            dynamic_source: None,
                        },
                        mode_param_spec(),
                    ],
                }),
                // URL Actions
                ContractEntry::url_action(
                    "kuranne/screen-ocr",
                    UrlActionContribution {
                        action: "capture".into(),
                        label: "Capture Screen (OCR & QR)".into(),
                        labels: BTreeMap::from([("th".into(), "จับภาพหน้าจอ (OCR & QR)".into())]),
                        arg_placeholder: None,
                        example: "maitils://kuranne/screen-ocr/capture".into(),
                    },
                ),
                ContractEntry::url_action(
                    "kuranne/screen-ocr",
                    UrlActionContribution {
                        action: "capture-qr".into(),
                        label: "Capture QR / Barcode Only".into(),
                        labels: BTreeMap::from([("th".into(), "สแกน QR / บาร์โค้ดอย่างเดียว".into())]),
                        arg_placeholder: None,
                        example: "maitils://kuranne/screen-ocr/capture-qr".into(),
                    },
                ),
                ContractEntry::url_action(
                    "kuranne/screen-ocr",
                    UrlActionContribution {
                        action: "clipboard".into(),
                        label: "Scan Clipboard Image".into(),
                        labels: BTreeMap::from([("th".into(), "สแกนรูปจาก Clipboard".into())]),
                        arg_placeholder: None,
                        example: "maitils://kuranne/screen-ocr/clipboard".into(),
                    },
                ),
                ContractEntry::url_action(
                    "kuranne/screen-ocr",
                    UrlActionContribution {
                        action: "scan-file".into(),
                        label: "Scan Image File".into(),
                        labels: BTreeMap::from([("th".into(), "สแกนไฟล์รูปภาพ".into())]),
                        arg_placeholder: Some("~/Desktop/receipt.png".into()),
                        example: "maitils://kuranne/screen-ocr/scan-file/~/Desktop/receipt.png".into(),
                    },
                ),
            ],
        }
    }

    fn render_ui(&self, ctx: &Value) -> UiPage {
        let loc = resolve_locale(ctx);
        let enabled = ctx_bool(ctx, "enabled", false);
        let has_screen_recording = ctx_bool(ctx, "has_screen_recording", false);
        let last_result = ctx_str(ctx, "last_result", "");
        let last_kind = ctx_str(ctx, "last_kind", "");
        let last_safe_url = ctx_str(ctx, "last_safe_url", "");
        let recognition_level = ctx_str(ctx, "recognition_level", "accurate");
        let auto_detect = ctx_bool(ctx, "auto_detect_languages", true);
        let languages = {
            let list = ctx_string_list(ctx, "languages");
            if list.is_empty() {
                vec!["th-TH".to_string(), "en-US".to_string()]
            } else {
                list
            }
        };
        let keep_line_breaks = ctx_bool(ctx, "keep_line_breaks", true);
        let scan_qr_codes = ctx_bool(ctx, "scan_qr_codes", true);
        let auto_open_qr_urls = ctx_bool(ctx, "auto_open_qr_urls", false);
        let show_toast = ctx_bool(ctx, "show_toast", true);
        let toast_position = ctx_str(ctx, "toast_position", "notch");
        let play_sound = ctx_bool(ctx, "play_sound", false);
        let allow_url = ctx_bool(ctx, "allow_url_triggers", false);
        let config_path = ctx_str(ctx, "config_path", "");

        let result_label = if last_result.is_empty() {
            t(loc, "Idle", &[("th", "พร้อมใช้งาน")]).to_string()
        } else {
            preview_snippet(last_result, 80)
        };
        let kind_label = if last_kind.is_empty() {
            t(loc, "None", &[("th", "ยังไม่มี")]).to_string()
        } else {
            last_kind.to_string()
        };

        UiPage {
            title: t(loc, "Screen OCR & QR", &[("th", "Screen OCR & QR")]).into(),
            subtitle: t(
                loc,
                "Offline Thai/English OCR and QR/barcode scanning using Apple Vision.",
                &[("th", "อ่านข้อความไทย/อังกฤษและสแกน QR/บาร์โค้ดแบบออฟไลน์ด้วย Apple Vision")],
            )
            .into(),
            system_image: "text.viewfinder".into(),
            tint: "purple".into(),
            help_text: t(
                loc,
                "Press ⌥⇧O (customizable in Shortcuts) to drag and select any region across displays with the native ScreenCaptureKit crosshair overlay (zero temp files). Press Esc or right-click to cancel. Screen capture requires Screen Recording permission (restart Maitils once after granting); Scan Clipboard works without extra permissions.",
                &[("th", "กด ⌥⇧O (ปรับได้ในหน้า Shortcuts) เพื่อลากคลุมพื้นที่หน้าจอบนทุกจอด้วย overlay ของ ScreenCaptureKit (ไม่เขียนไฟล์ชั่วคราว) กด Esc หรือคลิกขวาเพื่อยกเลิก การจับภาพต้องอนุญาตสิทธิ์ Screen Recording (รีสตาร์ท Maitils หลังเปิดสิทธิ์) ส่วน Scan Clipboard ใช้งานได้ทันทีโดยไม่ต้องขอสิทธิ์")],
            )
            .into(),
            enabled,
            sections: vec![
                UiSection {
                    title: Some(t(loc, "Status", &[("th", "สถานะ")]).into()),
                    info_text: None,
                    rows: vec![
                        UiRow::StatusWithActions {
                            label: t(loc, "Screen Recording", &[("th", "บันทึกหน้าจอ")]).into(),
                            value: if has_screen_recording {
                                t(loc, "Granted", &[("th", "อนุญาตแล้ว")]).into()
                            } else {
                                t(loc, "Required for Capture", &[("th", "จำเป็นสำหรับจับภาพ")]).into()
                            },
                            is_warning: !has_screen_recording,
                            actions: if has_screen_recording {
                                vec![]
                            } else {
                                vec![
                                    UiActionButton {
                                        id: "request_screen_recording".into(),
                                        label: t(loc, "Grant…", &[("th", "ขอสิทธิ์…")]).into(),
                                        disabled: false,
                                    },
                                    UiActionButton {
                                        id: "open_screen_recording_settings".into(),
                                        label: t(loc, "Open Settings", &[("th", "เปิดการตั้งค่า")]).into(),
                                        disabled: false,
                                    },
                                ]
                            },
                        }
                        .into(),
                        UiRow::Status {
                            label: t(loc, "Last Result", &[("th", "ผลลัพธ์ล่าสุด")]).into(),
                            value: result_label,
                            is_warning: false,
                            monospace: false,
                        }
                        .into(),
                        UiRow::Status {
                            label: t(loc, "Last Kind", &[("th", "ประเภทล่าสุด")]).into(),
                            value: kind_label,
                            is_warning: false,
                            monospace: false,
                        }
                        .into(),
                        UiRow::ActionBar {
                            leading: vec![
                                UiActionButton {
                                    id: "capture_screen".into(),
                                    label: t(loc, "Capture Screen", &[("th", "จับภาพหน้าจอ")]).into(),
                                    disabled: !enabled,
                                },
                                UiActionButton {
                                    id: "scan_clipboard".into(),
                                    label: t(loc, "Scan Clipboard", &[("th", "สแกน Clipboard")]).into(),
                                    disabled: !enabled,
                                },
                                UiActionButton {
                                    id: "copy_last".into(),
                                    label: t(loc, "Copy Last", &[("th", "คัดลอกล่าสุด")]).into(),
                                    disabled: last_result.is_empty(),
                                },
                                UiActionButton {
                                    id: "open_last_url".into(),
                                    label: t(loc, "Open Last Link", &[("th", "เปิดลิงก์ล่าสุด")]).into(),
                                    disabled: last_safe_url.is_empty(),
                                },
                            ],
                            trailing: vec![],
                        }
                        .into(),
                    ],
                },
                UiSection {
                    title: Some(t(loc, "Recognition", &[("th", "การอ่านข้อความและ QR")]).into()),
                    info_text: Some(
                        t(
                            loc,
                            "Smart mode checks for QR/barcodes first, then runs OCR if none are found.",
                            &[("th", "โหมดอัจฉริยะจะตรวจ QR/บาร์โค้ดก่อน หากไม่พบจึงอ่านข้อความ OCR")],
                        )
                        .into(),
                    ),
                    rows: vec![
                        UiRow::Picker {
                            id: "recognition_level".into(),
                            label: t(loc, "Accuracy", &[("th", "ความแม่นยำ")]).into(),
                            value: recognition_level.to_string(),
                            segmented: true,
                            options: vec![
                                UiPickerOption::new(
                                    "accurate",
                                    t(loc, "Accurate", &[("th", "แม่นยำ")]),
                                ),
                                UiPickerOption::new("fast", t(loc, "Fast", &[("th", "เร็ว")])),
                            ],
                        }
                        .into(),
                        UiRow::Toggle {
                            id: "auto_detect_languages".into(),
                            label: t(
                                loc,
                                "Auto-Detect Languages",
                                &[("th", "ตรวจจับภาษาอัตโนมัติ")],
                            )
                            .into(),
                            value: auto_detect,
                            info_text: None,
                            path_preview: None,
                        }
                        .into(),
                        UiRow::EditableList {
                            id: "languages".into(),
                            empty_placeholder: t(
                                loc,
                                "Add BCP-47 language tags (e.g. th-TH, en-US).",
                                &[("th", "เพิ่มรหัสภาษา BCP-47 (เช่น th-TH, en-US)")],
                            )
                            .into(),
                            icon: "globe".into(),
                            add_prompt: t(
                                loc,
                                "Language tag (e.g. th-TH, en-US)",
                                &[("th", "รหัสภาษา (เช่น th-TH, en-US)")],
                            )
                            .into(),
                            extra_action_id: None,
                            extra_action_label: None,
                            ascii_only: true,
                            items: languages,
                        }
                        .into(),
                        UiRow::Toggle {
                            id: "keep_line_breaks".into(),
                            label: t(loc, "Keep Line Breaks", &[("th", "คงการขึ้นบรรทัดใหม่")]).into(),
                            value: keep_line_breaks,
                            info_text: None,
                            path_preview: None,
                        }
                        .into(),
                        UiRow::Toggle {
                            id: "scan_qr_codes".into(),
                            label: t(loc, "Scan QR & Barcodes", &[("th", "สแกน QR และบาร์โค้ด")]).into(),
                            value: scan_qr_codes,
                            info_text: None,
                            path_preview: None,
                        }
                        .into(),
                        UiRow::Toggle {
                            id: "auto_open_qr_urls".into(),
                            label: t(
                                loc,
                                "Auto-Open QR Web Links",
                                &[("th", "เปิดลิงก์เว็บจาก QR อัตโนมัติ")],
                            )
                            .into(),
                            value: auto_open_qr_urls,
                            info_text: Some(
                                t(
                                    loc,
                                    "Only opens safe http:// and https:// URLs. Other schemes are copied as plain text only.",
                                    &[("th", "เปิดเฉพาะลิงก์ http:// และ https:// ที่ปลอดภัยเท่านั้น ลิงก์รูปแบบอื่นจะถูกคัดลอกเป็นข้อความเฉยๆ")],
                                )
                                .into(),
                            ),
                            path_preview: None,
                        }
                        .into(),
                    ],
                },
                UiSection {
                    title: Some(
                        t(
                            loc,
                            "Feedback & Integrations",
                            &[("th", "การแจ้งเตือนและการเชื่อมต่อ")],
                        )
                        .into(),
                    ),
                    info_text: None,
                    rows: vec![
                        UiRow::Toggle {
                            id: "show_toast".into(),
                            label: t(loc, "Show HUD Toast", &[("th", "แสดง Toast แจ้งเตือน")]).into(),
                            value: show_toast,
                            info_text: None,
                            path_preview: None,
                        }
                        .into(),
                        UiRow::Picker {
                            id: "toast_position".into(),
                            label: t(loc, "Toast Position", &[("th", "ตำแหน่ง Toast")]).into(),
                            value: toast_position.to_string(),
                            segmented: true,
                            options: vec![
                                UiPickerOption::new(
                                    "notch",
                                    t(loc, "Notch", &[("th", "ใต้ Notch")]),
                                ),
                                UiPickerOption::new(
                                    "dock",
                                    t(loc, "Dock", &[("th", "เหนือ Dock")]),
                                ),
                            ],
                        }
                        .into(),
                        UiRow::Toggle {
                            id: "play_sound".into(),
                            label: t(
                                loc,
                                "Play Sound on Capture",
                                &[("th", "เล่นเสียงเมื่ออ่านสำเร็จ")],
                            )
                            .into(),
                            value: play_sound,
                            info_text: None,
                            path_preview: None,
                        }
                        .into(),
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
                                "Changes sync live with TOML on disk.",
                                &[("th", "การเปลี่ยนแปลงซิงค์กับไฟล์ TOML ทันที")],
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
        let Some(event) = envelope.as_standard_event() else {
            return PluginActionResponse::none();
        };
        match event {
            UiEvent::SetEnabled { value } => PluginActionResponse::single(HostEffect::SetField {
                key: "enabled".into(),
                value: json!(value),
            }),
            UiEvent::SetBool { id, value } => match id.as_str() {
                "auto_detect_languages" | "keep_line_breaks" | "scan_qr_codes"
                | "auto_open_qr_urls" | "show_toast" | "play_sound" | "allow_url_triggers" => {
                    PluginActionResponse::single(HostEffect::SetField {
                        key: id,
                        value: json!(value),
                    })
                }
                _ => PluginActionResponse::none(),
            },
            UiEvent::SetString { id, value } => match id.as_str() {
                "recognition_level" => {
                    let normalized = if value == "fast" { "fast" } else { "accurate" };
                    PluginActionResponse::single(HostEffect::SetField {
                        key: id,
                        value: json!(normalized),
                    })
                }
                "toast_position" => {
                    let normalized = if value == "dock" { "dock" } else { "notch" };
                    PluginActionResponse::single(HostEffect::SetField {
                        key: id,
                        value: json!(normalized),
                    })
                }
                _ => PluginActionResponse::none(),
            },
            UiEvent::AddListItem { id, value } if id == "languages" => {
                let trimmed = value.trim();
                if trimmed.is_empty() {
                    return PluginActionResponse::none();
                }
                PluginActionResponse::single(HostEffect::ListAdd {
                    key: id,
                    value: trimmed.to_string(),
                })
            }
            UiEvent::RemoveListItem { id, value } if id == "languages" => {
                PluginActionResponse::single(HostEffect::ListRemove { key: id, value })
            }
            UiEvent::EditListItem {
                id,
                old_value,
                new_value,
            } if id == "languages" => {
                let trimmed = new_value.trim();
                if trimmed.is_empty() {
                    return PluginActionResponse::none();
                }
                PluginActionResponse::single(HostEffect::ListReplace {
                    key: id,
                    old_value,
                    new_value: trimmed.to_string(),
                })
            }
            UiEvent::MoveListItem {
                id,
                from_index,
                to_index,
            } if id == "languages" => PluginActionResponse::single(HostEffect::ListMove {
                key: id,
                from_index,
                to_index,
            }),
            UiEvent::TriggerAction { id }
                if matches!(
                    id.as_str(),
                    "request_screen_recording"
                        | "open_screen_recording_settings"
                        | "capture_screen"
                        | "scan_clipboard"
                        | "copy_last"
                        | "open_last_url"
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

export_maitils_plugin!(ScreenOCRPlugin);

#[cfg(test)]
mod tests {
    use super::*;
    use maitils_plugin_sdk::{parse_scoped_plugin_id, validate_contribution_id};

    #[test]
    fn manifest_contracts_are_valid_and_scoped() {
        let m = ScreenOCRPlugin::manifest();
        assert_eq!(m.plugin_api_version, PLUGIN_API_VERSION);
        assert!(parse_scoped_plugin_id(&m.id).is_ok());
        assert_eq!(m.version, "0.1.0");
        assert_eq!(m.permissions.len(), 1);
        assert_eq!(m.permissions[0].id, "screen-recording");
        assert_eq!(m.contracts.len(), 11);
        for entry in &m.contracts {
            assert!(
                validate_contribution_id(&m.id, &entry.id).is_ok(),
                "invalid contract id: {}",
                entry.id
            );
        }
    }

    #[test]
    fn normalize_ocr_lines_handles_thai_and_english() {
        let lines = vec![
            "  Hello  ".to_string(),
            "".to_string(),
            "".to_string(),
            "World".to_string(),
        ];
        assert_eq!(normalize_ocr_lines(&lines, true), "Hello\n\nWorld");
        assert_eq!(normalize_ocr_lines(&lines, false), "Hello World");

        let thai = vec!["สวัสดี".to_string(), "ครับ".to_string()];
        assert_eq!(normalize_ocr_lines(&thai, false), "สวัสดีครับ");
        assert_eq!(normalize_ocr_lines(&thai, true), "สวัสดี\nครับ");

        let mixed = vec!["ราคา".to_string(), "100 THB".to_string()];
        assert_eq!(normalize_ocr_lines(&mixed, false), "ราคา 100 THB");
    }

    #[test]
    fn extract_safe_web_url_allows_only_http_and_https() {
        assert_eq!(
            extract_safe_web_url("  https://example.com/a?b=1  ").as_deref(),
            Some("https://example.com/a?b=1")
        );
        assert_eq!(
            extract_safe_web_url("HTTP://localhost:3000/test").as_deref(),
            Some("HTTP://localhost:3000/test")
        );
        assert_eq!(extract_safe_web_url("file:///etc/passwd"), None);
        assert_eq!(extract_safe_web_url("javascript:alert(1)"), None);
        assert_eq!(extract_safe_web_url("data:text/html,<script>"), None);
        assert_eq!(extract_safe_web_url("https://"), None);
        assert_eq!(extract_safe_web_url("https://exa mple.com"), None);
    }

    #[test]
    fn preview_snippet_flattens_and_truncates() {
        assert_eq!(preview_snippet("one\n  two\tthree", 20), "one two three");
        assert_eq!(preview_snippet("abcdef", 4), "abcd…");
        assert_eq!(preview_snippet("abc", 0), "");
    }

    #[test]
    fn render_ui_and_handle_event_work() {
        let mut plugin = ScreenOCRPlugin;
        let ctx_en = json!({
            "locale": "en",
            "enabled": true,
            "last_result": "https://example.com",
            "last_kind": "QR Code",
            "last_safe_url": "https://example.com",
        });
        let page_en = plugin.render_ui(&ctx_en);
        assert_eq!(page_en.title, "Screen OCR & QR");
        assert_eq!(page_en.sections.len(), 3);

        let ctx_th = json!({ "locale": "th", "enabled": true });
        let page_th = plugin.render_ui(&ctx_th);
        assert!(page_th.subtitle.contains("อ่านข้อความไทย/อังกฤษ"));

        let res_toggle = plugin.handle_event(
            &ctx_en,
            UiEvent::SetBool {
                id: "auto_open_qr_urls".into(),
                value: true,
            }
            .to_envelope(),
        );
        assert_eq!(res_toggle.effects[0].kind, "maitils.effect.set_field/1");

        let res_lang = plugin.handle_event(
            &ctx_en,
            UiEvent::AddListItem {
                id: "languages".into(),
                value: "ja-JP".into(),
            }
            .to_envelope(),
        );
        assert_eq!(res_lang.effects[0].kind, "maitils.effect.list_add/1");

        let res_cap = plugin.handle_event(
            &ctx_en,
            UiEvent::TriggerAction {
                id: "capture_screen".into(),
            }
            .to_envelope(),
        );
        assert_eq!(res_cap.effects[0].payload["action"], "capture_screen");

        let res_perm = plugin.handle_event(
            &ctx_en,
            UiEvent::TriggerAction {
                id: "request_screen_recording".into(),
            }
            .to_envelope(),
        );
        assert_eq!(res_perm.effects[0].payload["action"], "request_screen_recording");

        let res_reset = plugin.handle_event(&ctx_en, UiEvent::ResetDefaults.to_envelope());
        assert_eq!(res_reset.effects[0].kind, "maitils.effect.reset_defaults/1");
    }
}
