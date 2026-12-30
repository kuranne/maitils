//! Pure-Rust `Drop Shelf` plugin (`kuranne/drop-shelf`, `v0.1.0`, ABI v5).
//!
//! Dropover-style floating Liquid Glass shelf for staging files, images, text snippets,
//! and web links. Exposes the `shelf.drop` service and consumes `clipboard.history`
//! over the Neutral `PluginBus` so users can switch cleanly between Shelf and Clipboard
//! and drag clipboard text/images/files out as real files (`.txt` default for text).

use std::collections::BTreeMap;

use maitils_plugin_sdk::{
    export_maitils_plugin, platform_library_filename, resolve_locale, t,
    AutomationActionContribution, AutomationParamKind, AutomationParamSpec, ConditionContribution,
    ConditionValueKind, ContractEntry, HostEffect, MaitilsPlugin, PluginActionResponse,
    PluginManifest, ServiceContribution, ServiceRole, TriggerContribution, UiActionButton,
    UiEvent, UiEventEnvelope, UiPage, UiPickerOption, UiRow, UiSection, UrlActionContribution,
    PLUGIN_API_VERSION,
};
use serde_json::{json, Value};

/// Pure-Rust implementation of the `Drop Shelf` Maitils plugin.
pub struct DropShelfPlugin;

fn ctx_bool(ctx: &Value, key: &str, default: bool) -> bool {
    ctx.get(key).and_then(Value::as_bool).unwrap_or(default)
}

fn ctx_i64(ctx: &Value, key: &str, default: i64) -> i64 {
    ctx.get(key).and_then(Value::as_i64).unwrap_or(default)
}

fn ctx_str<'a>(ctx: &'a Value, key: &str, default: &'a str) -> &'a str {
    ctx.get(key).and_then(Value::as_str).unwrap_or(default)
}

/// Normalizes a default text export extension (strips leading dots, keeps ASCII alphanumeric,
/// caps at 12 characters, falls back to `"txt"`).
pub fn normalize_text_extension(raw: &str) -> String {
    let trimmed = raw.trim().trim_start_matches('.');
    let cleaned: String = trimmed
        .chars()
        .filter(|c| c.is_ascii_alphanumeric())
        .take(12)
        .map(|c| c.to_ascii_lowercase())
        .collect();
    if cleaned.is_empty() {
        "txt".to_string()
    } else {
        cleaned
    }
}

/// Derives a traversal-safe export filename `<stem>.<ext>` capped at 48 stem chars.
pub fn derive_export_filename(title_hint: &str, ext: &str, fallback_stem: &str) -> String {
    let norm_ext = normalize_text_extension(ext);
    let collapsed = title_hint
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ");
    let sanitized: String = collapsed
        .chars()
        .map(|c| match c {
            '/' | '\\' | ':' | '\0' | '*' | '?' | '"' | '<' | '>' | '|' => '-',
            c if c.is_control() => ' ',
            other => other,
        })
        .collect::<String>()
        .replace("..", "-")
        .trim_matches([' ', '.', '-'])
        .chars()
        .take(48)
        .collect();

    let stem = if sanitized.is_empty() {
        let fb: String = fallback_stem
            .chars()
            .filter(|c| !matches!(c, '/' | '\\' | ':' | '\0') && !c.is_control())
            .take(48)
            .collect();
        if fb.is_empty() {
            "snippet".to_string()
        } else {
            fb
        }
    } else {
        sanitized.trim_end_matches([' ', '.', '-']).to_string()
    };

    let final_stem = if stem.is_empty() { "snippet" } else { &stem };
    format!("{final_stem}.{norm_ext}")
}

fn xml_escape(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len());
    for ch in raw.chars() {
        match ch {
            '&' => out.push_str("&amp;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            '"' => out.push_str("&quot;"),
            '\'' => out.push_str("&apos;"),
            other => out.push(other),
        }
    }
    out
}

/// Builds a macOS `.webloc` XML property list for a safe `http://` or `https://` URL.
pub fn build_webloc_plist(raw_url: &str) -> Option<String> {
    let trimmed = raw_url.trim();
    if trimmed.is_empty() || trimmed.chars().any(char::is_whitespace) {
        return None;
    }
    let lower = trimmed.to_ascii_lowercase();
    let rest = lower
        .strip_prefix("https://")
        .or_else(|| lower.strip_prefix("http://"))?;
    let host = rest
        .split(['/', '?', '#'])
        .next()
        .unwrap_or("")
        .rsplit('@')
        .next()
        .unwrap_or("")
        .split(':')
        .next()
        .unwrap_or("");
    if host.is_empty() || host.contains("..") {
        return None;
    }
    let escaped = xml_escape(trimmed);
    Some(format!(
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n\
<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n\
<plist version=\"1.0\">\n\
<dict>\n\
    <key>URL</key>\n\
    <string>{escaped}</string>\n\
</dict>\n\
</plist>\n"
    ))
}

/// Evaluates an item count expression (`"2"`, `">=1"`, `"<=5"`, `">0"`, `"<4"`, `"==2"`).
pub fn matches_count_expr(count: usize, expr: &str) -> bool {
    let trimmed = expr.trim();
    if trimmed.is_empty() {
        return false;
    }
    let (op, num_str) = if let Some(rest) = trimmed.strip_prefix(">=") {
        (">=", rest.trim())
    } else if let Some(rest) = trimmed.strip_prefix("<=") {
        ("<=", rest.trim())
    } else if let Some(rest) = trimmed.strip_prefix("==") {
        ("==", rest.trim())
    } else if let Some(rest) = trimmed.strip_prefix('>') {
        (">", rest.trim())
    } else if let Some(rest) = trimmed.strip_prefix('<') {
        ("<", rest.trim())
    } else {
        ("==", trimmed)
    };
    let Ok(target) = num_str.parse::<usize>() else {
        return false;
    };
    match op {
        ">=" => count >= target,
        "<=" => count <= target,
        ">" => count > target,
        "<" => count < target,
        _ => count == target,
    }
}

impl MaitilsPlugin for DropShelfPlugin {
    fn create(_host: maitils_plugin_sdk::HostHandle) -> Self {
        Self
    }

    fn manifest() -> PluginManifest {
        PluginManifest {
            id: "kuranne/drop-shelf".into(),
            name: "Drop Shelf".into(),
            category: "Productivity".into(),
            categories: vec![
                "Productivity".into(),
                "Utilities".into(),
                "Input".into(),
            ],
            version: env!("CARGO_PKG_VERSION").into(),
            plugin_api_version: PLUGIN_API_VERSION,
            summary: "Dropover-style floating Liquid Glass shelf for files, images, text, and links — shake while dragging or press ⌥S, with quick switching to Clipboard and real-file drag-out.".into(),
            system_image: "tray.and.arrow.down.fill".into(),
            tint: "indigo".into(),
            library: platform_library_filename("maitils_plugin_drop_shelf"),
            platforms: vec!["macos".into()],
            native_ui: Default::default(),
            permissions: vec![],
            app_extension: None,
            contracts: vec![
                // Services (bidirectional bridge with Clipboard)
                ContractEntry::service(
                    "kuranne/drop-shelf",
                    ServiceContribution {
                        capability: "shelf.drop".into(),
                        role: ServiceRole::Provider,
                        actions: vec![
                            "is_available".into(),
                            "default_text_extension".into(),
                            "open".into(),
                            "toggle".into(),
                            "add_item".into(),
                            "clear".into(),
                        ],
                    },
                ),
                ContractEntry::service(
                    "kuranne/drop-shelf",
                    ServiceContribution {
                        capability: "clipboard.history".into(),
                        role: ServiceRole::Consumer,
                        actions: vec![
                            "is_available".into(),
                            "open_popup".into(),
                        ],
                    },
                ),
                // Triggers
                ContractEntry::automation_trigger(TriggerContribution {
                    id: "kuranne/drop-shelf.item.added".into(),
                    label: "Item Added to Shelf".into(),
                    labels: BTreeMap::from([("th".into(), "เพิ่มรายการลง Shelf".into())]),
                    group: "Drop Shelf".into(),
                    group_labels: BTreeMap::from([("th".into(), "Drop Shelf".into())]),
                    system_image: "tray.and.arrow.down.fill".into(),
                    supports_target: true,
                    target_placeholder: Some("Filename or kind (blank = any)".into()),
                    target_placeholders: BTreeMap::from([(
                        "th".into(),
                        "ชื่อไฟล์หรือประเภท (เว้นว่าง = ทั้งหมด)".into(),
                    )]),
                }),
                ContractEntry::automation_trigger(TriggerContribution {
                    id: "kuranne/drop-shelf.cleared".into(),
                    label: "Shelf Cleared".into(),
                    labels: BTreeMap::from([("th".into(), "ล้างรายการบน Shelf".into())]),
                    group: "Drop Shelf".into(),
                    group_labels: BTreeMap::from([("th".into(), "Drop Shelf".into())]),
                    system_image: "trash".into(),
                    supports_target: false,
                    target_placeholder: None,
                    target_placeholders: BTreeMap::new(),
                }),
                // Conditions
                ContractEntry::automation_condition(ConditionContribution {
                    id: "kuranne/drop-shelf.has_items".into(),
                    label: "Shelf Has Items".into(),
                    labels: BTreeMap::from([("th".into(), "มีรายการบน Shelf".into())]),
                    value_kind: ConditionValueKind::Bool,
                    value_placeholder: None,
                }),
                ContractEntry::automation_condition(ConditionContribution {
                    id: "kuranne/drop-shelf.item.count".into(),
                    label: "Shelf Item Count".into(),
                    labels: BTreeMap::from([("th".into(), "จำนวนรายการบน Shelf".into())]),
                    value_kind: ConditionValueKind::String,
                    value_placeholder: Some("1  or  >=2  or  <=5".into()),
                }),
                // Automation Actions
                ContractEntry::automation_action(AutomationActionContribution {
                    id: "kuranne/drop-shelf.toggle_shelf".into(),
                    action: "toggle_shelf".into(),
                    label: "Toggle Drop Shelf".into(),
                    labels: BTreeMap::from([("th".into(), "เปิด/ปิด Drop Shelf".into())]),
                    system_image: "tray.and.arrow.down.fill".into(),
                    params: Vec::new(),
                }),
                ContractEntry::automation_action(AutomationActionContribution {
                    id: "kuranne/drop-shelf.show_shelf".into(),
                    action: "show_shelf".into(),
                    label: "Open Drop Shelf".into(),
                    labels: BTreeMap::from([("th".into(), "เปิด Drop Shelf".into())]),
                    system_image: "tray.full".into(),
                    params: Vec::new(),
                }),
                ContractEntry::automation_action(AutomationActionContribution {
                    id: "kuranne/drop-shelf.add_file".into(),
                    action: "add_file".into(),
                    label: "Add File to Shelf".into(),
                    labels: BTreeMap::from([("th".into(), "เพิ่มไฟล์ลง Shelf".into())]),
                    system_image: "doc.badge.plus".into(),
                    params: vec![AutomationParamSpec {
                        key: "path".into(),
                        label: "File Path".into(),
                        labels: BTreeMap::from([("th".into(), "เส้นทางไฟล์".into())]),
                        kind: AutomationParamKind::Text,
                        required: true,
                        default_value: None,
                        placeholder: Some("~/Desktop/file.pdf".into()),
                        min: None,
                        max: None,
                        options: Vec::new(),
                        dynamic_source: None,
                    }],
                }),
                ContractEntry::automation_action(AutomationActionContribution {
                    id: "kuranne/drop-shelf.add_text".into(),
                    action: "add_text".into(),
                    label: "Add Text to Shelf".into(),
                    labels: BTreeMap::from([("th".into(), "เพิ่มข้อความลง Shelf".into())]),
                    system_image: "doc.text".into(),
                    params: vec![AutomationParamSpec {
                        key: "text".into(),
                        label: "Text".into(),
                        labels: BTreeMap::from([("th".into(), "ข้อความ".into())]),
                        kind: AutomationParamKind::Text,
                        required: true,
                        default_value: None,
                        placeholder: Some("Snippet text".into()),
                        min: None,
                        max: None,
                        options: Vec::new(),
                        dynamic_source: None,
                    }],
                }),
                ContractEntry::automation_action(AutomationActionContribution {
                    id: "kuranne/drop-shelf.clear_shelf".into(),
                    action: "clear_shelf".into(),
                    label: "Clear Drop Shelf".into(),
                    labels: BTreeMap::from([("th".into(), "ล้าง Drop Shelf".into())]),
                    system_image: "trash".into(),
                    params: Vec::new(),
                }),
                // URL Actions
                ContractEntry::url_action(
                    "kuranne/drop-shelf",
                    UrlActionContribution {
                        action: "toggle".into(),
                        label: "Toggle Drop Shelf".into(),
                        labels: BTreeMap::from([("th".into(), "เปิด/ปิด Drop Shelf".into())]),
                        arg_placeholder: None,
                        example: "maitils://kuranne/drop-shelf/toggle".into(),
                    },
                ),
                ContractEntry::url_action(
                    "kuranne/drop-shelf",
                    UrlActionContribution {
                        action: "show".into(),
                        label: "Open Drop Shelf".into(),
                        labels: BTreeMap::from([("th".into(), "เปิด Drop Shelf".into())]),
                        arg_placeholder: None,
                        example: "maitils://kuranne/drop-shelf/show".into(),
                    },
                ),
                ContractEntry::url_action(
                    "kuranne/drop-shelf",
                    UrlActionContribution {
                        action: "add-file".into(),
                        label: "Add File to Shelf".into(),
                        labels: BTreeMap::from([("th".into(), "เพิ่มไฟล์ลง Shelf".into())]),
                        arg_placeholder: Some("~/Desktop/file.pdf".into()),
                        example: "maitils://kuranne/drop-shelf/add-file/~/Desktop/file.pdf".into(),
                    },
                ),
                ContractEntry::url_action(
                    "kuranne/drop-shelf",
                    UrlActionContribution {
                        action: "add-text".into(),
                        label: "Add Text to Shelf".into(),
                        labels: BTreeMap::from([("th".into(), "เพิ่มข้อความลง Shelf".into())]),
                        arg_placeholder: Some("Hello".into()),
                        example: "maitils://kuranne/drop-shelf/add-text/Hello".into(),
                    },
                ),
                ContractEntry::url_action(
                    "kuranne/drop-shelf",
                    UrlActionContribution {
                        action: "clear".into(),
                        label: "Clear Drop Shelf".into(),
                        labels: BTreeMap::from([("th".into(), "ล้าง Drop Shelf".into())]),
                        arg_placeholder: None,
                        example: "maitils://kuranne/drop-shelf/clear".into(),
                    },
                ),
            ],
        }
    }

    fn render_ui(&self, ctx: &Value) -> UiPage {
        let loc = resolve_locale(ctx);
        let enabled = ctx_bool(ctx, "enabled", false);
        let item_count = ctx_i64(ctx, "item_count", 0).max(0);
        let clipboard_connected = ctx_bool(ctx, "clipboard_connected", false);
        let shake_to_show = ctx_bool(ctx, "shake_to_show", true);
        let shake_sensitivity = ctx_str(ctx, "shake_sensitivity", "normal");
        let auto_remove = ctx_bool(ctx, "auto_remove_after_drag", true);
        let auto_hide = ctx_bool(ctx, "auto_hide_when_empty", true);
        let default_ext = ctx_str(ctx, "default_text_extension", "txt");
        let allow_url = ctx_bool(ctx, "allow_url_triggers", false);
        let config_path = ctx_str(ctx, "config_path", "");

        UiPage {
            title: t(loc, "Drop Shelf", &[("th", "Drop Shelf")]).into(),
            subtitle: t(
                loc,
                "Temporary floating Liquid Glass shelf for files, images, text, and links.",
                &[("th", "ที่พักไฟล์ รูป ข้อความ และลิงก์ชั่วคราวแบบ Liquid Glass ลอยได้ พร้อมสลับกับ Clipboard")],
            )
            .into(),
            system_image: "tray.and.arrow.down.fill".into(),
            tint: "indigo".into(),
            help_text: t(
                loc,
                "Shake the pointer horizontally while dragging any file, or press ⌥S (customizable in Shortcuts) to open the Shelf. Use the Clipboard button in the header to jump to Clipboard history, where rows can also be dragged out directly as real files (.txt default for text, .png for images). Press Space to Quick Look the selected item.",
                &[("th", "เขย่าเมาส์ซ้าย-ขวาขณะลากไฟล์ หรือกด ⌥S (ปรับได้ในหน้า Shortcuts) เพื่อเปิด Shelf กดปุ่ม Clipboard บนหัวหน้าต่างเพื่อสลับไปยังประวัติ Clipboard ซึ่งสามารถลากแต่ละรายการออกเป็นไฟล์จริงได้ทันที (.txt สำหรับข้อความ, .png สำหรับรูป) กด Space เพื่อดู Quick Look")],
            )
            .into(),
            enabled,
            sections: vec![
                UiSection {
                    title: Some(t(loc, "Status", &[("th", "สถานะ")]).into()),
                    info_text: None,
                    rows: vec![
                        UiRow::Status {
                            label: t(loc, "Items on Shelf", &[("th", "รายการบน Shelf")]).into(),
                            value: item_count.to_string(),
                            is_warning: false,
                            monospace: false,
                        }
                        .into(),
                        UiRow::Status {
                            label: t(loc, "Clipboard Bridge", &[("th", "การเชื่อมต่อ Clipboard")]).into(),
                            value: if clipboard_connected {
                                t(loc, "Connected", &[("th", "เชื่อมต่อแล้ว")]).into()
                            } else {
                                t(loc, "Clipboard Disabled", &[("th", "Clipboard ปิดอยู่")]).into()
                            },
                            is_warning: false,
                            monospace: false,
                        }
                        .into(),
                        UiRow::ActionBar {
                            leading: vec![
                                UiActionButton {
                                    id: "toggle_shelf".into(),
                                    label: t(loc, "Toggle Shelf", &[("th", "เปิด/ปิด Shelf")]).into(),
                                    disabled: !enabled,
                                },
                                UiActionButton {
                                    id: "clear_shelf".into(),
                                    label: t(loc, "Clear Shelf", &[("th", "ล้าง Shelf")]).into(),
                                    disabled: item_count == 0,
                                },
                            ],
                            trailing: vec![],
                        }
                        .into(),
                    ],
                },
                UiSection {
                    title: Some(t(loc, "Trigger & Behavior", &[("th", "การเรียกใช้และพฤติกรรม")]).into()),
                    info_text: Some(
                        t(
                            loc,
                            "Shake detection runs only while Drop Shelf is enabled and checks the active drag pasteboard to avoid false triggers when dragging windows.",
                            &[("th", "ระบบจับการเขย่าเมาส์ทำงานเฉพาะตอนเปิด Drop Shelf และตรวจ drag pasteboard เพื่อกันเด้งพลาดตอนลากหน้าต่าง")],
                        )
                        .into(),
                    ),
                    rows: vec![
                        UiRow::Toggle {
                            id: "shake_to_show".into(),
                            label: t(
                                loc,
                                "Shake Cursor While Dragging to Show",
                                &[("th", "เขย่าเมาส์ขณะลากไฟล์เพื่อเปิด Shelf")],
                            )
                            .into(),
                            value: shake_to_show,
                            info_text: None,
                            path_preview: None,
                        }
                        .into(),
                        UiRow::Picker {
                            id: "shake_sensitivity".into(),
                            label: t(loc, "Shake Sensitivity", &[("th", "ความไวการเขย่า")]).into(),
                            value: shake_sensitivity.to_string(),
                            segmented: true,
                            options: vec![
                                UiPickerOption::new("low", t(loc, "Low", &[("th", "ต่ำ")])),
                                UiPickerOption::new("normal", t(loc, "Normal", &[("th", "ปกติ")])),
                                UiPickerOption::new("high", t(loc, "High", &[("th", "สูง")])),
                            ],
                        }
                        .into(),
                        UiRow::Toggle {
                            id: "auto_remove_after_drag".into(),
                            label: t(
                                loc,
                                "Remove Items After Successful Drag-Out",
                                &[("th", "ลบรายการอัตโนมัติหลังลากออกสำเร็จ")],
                            )
                            .into(),
                            value: auto_remove,
                            info_text: None,
                            path_preview: None,
                        }
                        .into(),
                        UiRow::Toggle {
                            id: "auto_hide_when_empty".into(),
                            label: t(
                                loc,
                                "Hide Shelf Automatically When Empty",
                                &[("th", "ซ่อน Shelf อัตโนมัติเมื่อไม่มีรายการ")],
                            )
                            .into(),
                            value: auto_hide,
                            info_text: None,
                            path_preview: None,
                        }
                        .into(),
                    ],
                },
                UiSection {
                    title: Some(
                        t(
                            loc,
                            "Export & Integrations",
                            &[("th", "การส่งออกและการเชื่อมต่อ")],
                        )
                        .into(),
                    ),
                    info_text: None,
                    rows: vec![
                        UiRow::TextField {
                            id: "default_text_extension".into(),
                            label: t(
                                loc,
                                "Default Text Export Extension",
                                &[("th", "นามสกุลไฟล์เริ่มต้นสำหรับข้อความ")],
                            )
                            .into(),
                            value: default_ext.to_string(),
                            placeholder: "txt".into(),
                            action_id: None,
                            action_label: None,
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
                                "Shelf items stay in memory for the current session; settings sync live with TOML.",
                                &[("th", "รายการบน Shelf เก็บในหน่วยความจำชั่วคราว ส่วนการตั้งค่าซิงค์กับ TOML ทันที")],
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
                "shake_to_show"
                | "auto_remove_after_drag"
                | "auto_hide_when_empty"
                | "allow_url_triggers" => PluginActionResponse::single(HostEffect::SetField {
                    key: id,
                    value: json!(value),
                }),
                _ => PluginActionResponse::none(),
            },
            UiEvent::SetString { id, value } => match id.as_str() {
                "shake_sensitivity" => {
                    let norm = match value.as_str() {
                        "low" => "low",
                        "high" => "high",
                        _ => "normal",
                    };
                    PluginActionResponse::single(HostEffect::SetField {
                        key: id,
                        value: json!(norm),
                    })
                }
                "default_text_extension" => PluginActionResponse::single(HostEffect::SetField {
                    key: id,
                    value: json!(normalize_text_extension(&value)),
                }),
                _ => PluginActionResponse::none(),
            },
            UiEvent::TriggerAction { id }
                if matches!(
                    id.as_str(),
                    "toggle_shelf" | "clear_shelf" | "reveal_config" | "open_config"
                ) =>
            {
                PluginActionResponse::single(HostEffect::CapabilityAction { action: id })
            }
            UiEvent::ResetDefaults => PluginActionResponse::single(HostEffect::ResetDefaults),
            _ => PluginActionResponse::none(),
        }
    }
}

export_maitils_plugin!(DropShelfPlugin);

#[cfg(test)]
mod tests {
    use super::*;
    use maitils_plugin_sdk::{parse_scoped_plugin_id, validate_contribution_id};

    #[test]
    fn manifest_contracts_are_valid_and_scoped() {
        let m = DropShelfPlugin::manifest();
        assert_eq!(m.plugin_api_version, PLUGIN_API_VERSION);
        assert!(parse_scoped_plugin_id(&m.id).is_ok());
        assert_eq!(m.version, "0.1.0");
        assert_eq!(m.contracts.len(), 16);
        for entry in &m.contracts {
            assert!(
                validate_contribution_id(&m.id, &entry.id).is_ok(),
                "invalid contract id: {}",
                entry.id
            );
        }
    }

    #[test]
    fn normalize_text_extension_sanitizes_and_defaults() {
        assert_eq!(normalize_text_extension("txt"), "txt");
        assert_eq!(normalize_text_extension(".MD "), "md");
        assert_eq!(normalize_text_extension("../json!"), "json");
        assert_eq!(normalize_text_extension("   "), "txt");
        assert_eq!(normalize_text_extension("..."), "txt");
    }

    #[test]
    fn derive_export_filename_prevents_traversal() {
        assert_eq!(
            derive_export_filename("Hello World", "txt", "snippet"),
            "Hello World.txt"
        );
        assert_eq!(
            derive_export_filename("../../etc/passwd", ".md", "snippet"),
            "etc-passwd.md"
        );
        assert_eq!(
            derive_export_filename("///", "txt", "clipboard-item"),
            "clipboard-item.txt"
        );
        let long_name = derive_export_filename(&"a".repeat(80), "txt", "s");
        assert!(long_name.len() <= 52);
        assert!(long_name.ends_with(".txt"));
    }

    #[test]
    fn build_webloc_plist_validates_and_escapes() {
        let plist = build_webloc_plist("https://example.com/a?x=1&y=2").unwrap();
        assert!(plist.contains("<string>https://example.com/a?x=1&amp;y=2</string>"));
        assert!(build_webloc_plist("file:///etc/passwd").is_none());
        assert!(build_webloc_plist("javascript:alert(1)").is_none());
        assert!(build_webloc_plist("https://bad url.com").is_none());
    }

    #[test]
    fn matches_count_expr_works() {
        assert!(matches_count_expr(2, "2"));
        assert!(matches_count_expr(3, ">=2"));
        assert!(matches_count_expr(0, "<=1"));
        assert!(matches_count_expr(1, ">0"));
        assert!(!matches_count_expr(0, ">0"));
        assert!(!matches_count_expr(2, "nope"));
    }

    #[test]
    fn render_ui_and_handle_event_work() {
        let mut plugin = DropShelfPlugin;
        let ctx = json!({
            "locale": "en",
            "enabled": true,
            "item_count": 2,
            "clipboard_connected": true,
            "default_text_extension": "txt",
        });
        let page = plugin.render_ui(&ctx);
        assert_eq!(page.title, "Drop Shelf");
        assert_eq!(page.sections.len(), 3);

        let ext_res = plugin.handle_event(
            &ctx,
            UiEvent::SetString {
                id: "default_text_extension".into(),
                value: ".MD".into(),
            }
            .to_envelope(),
        );
        assert_eq!(ext_res.effects[0].payload["value"], "md");

        let toggle_res = plugin.handle_event(
            &ctx,
            UiEvent::TriggerAction {
                id: "toggle_shelf".into(),
            }
            .to_envelope(),
        );
        assert_eq!(toggle_res.effects[0].payload["action"], "toggle_shelf");
    }
}
