//! Pure-Rust `Layout Typo Fixer` plugin with full EN/TH localization via `maitils-plugin-sdk`.
//!
//! Converts accidentally mistyped text between keyboard layouts (e.g. `l;ylfu` ↔ `สวัสดี`),
//! optionally switching the macOS keyboard input source right after replacement.

mod layouts;

use std::collections::BTreeMap;

use layouts::{convert_text, Direction};
use maitils_plugin_sdk::{
    export_maitils_plugin, platform_library_filename, resolve_locale, t,
    AutomationActionContribution, HostEffect, MaitilsPlugin, PluginActionResponse, PluginManifest,
    PluginPermission, ServiceContribution, ServiceRole, UiActionButton, UiEvent, UiPage,
    UiPickerOption, UiRow, UiSection, PLUGIN_API_VERSION,
};
use serde_json::{json, Value};

/// Pure-Rust implementation of the `Layout Typo Fixer` Maitils plugin.
pub struct LayoutFixerPlugin;

fn ctx_bool(ctx: &Value, key: &str, default: bool) -> bool {
    ctx.get(key).and_then(Value::as_bool).unwrap_or(default)
}

fn ctx_str<'a>(ctx: &'a Value, key: &str, default: &'a str) -> &'a str {
    ctx.get(key).and_then(Value::as_str).unwrap_or(default)
}

fn preview_snippet(text: &str) -> String {
    let single = text.replace(['\n', '\r'], " ");
    let mut chars = single.chars();
    let head: String = chars.by_ref().take(24).collect();
    if chars.next().is_some() {
        format!("{head}…")
    } else {
        head
    }
}

impl MaitilsPlugin for LayoutFixerPlugin {
    fn create(_host: maitils_plugin_sdk::HostHandle) -> Self {
        Self
    }

    fn manifest() -> PluginManifest {
        PluginManifest {
            id: "kuranne/layout-fixer".into(),
            name: "Layout Typo Fixer".into(),
            category: "Input".into(),
            categories: vec!["Input".into(), "Productivity".into()],
            version: env!("CARGO_PKG_VERSION").into(),
            plugin_api_version: PLUGIN_API_VERSION,
            summary: "Converts text typed in the wrong keyboard layout (e.g. l;ylfu ↔ สวัสดี) and optionally switches the input source.".into(),
            system_image: "character.cursor.ibeam".into(),
            tint: "teal".into(),
            library: platform_library_filename("maitils_plugin_layout_fixer"),
            platforms: vec!["macos".into()],
            native_ui: Default::default(),
            permissions: vec![PluginPermission {
                id: "accessibility".into(),
                title: "Accessibility (Copy & Paste)".into(),
                reason: "Captures selected text with ⌘C and replaces it with converted text via ⌘V when you press the shortcut.".into(),
            }],
            app_extension: None,
            contracts: vec![
                maitils_plugin_sdk::ContractEntry::automation_action(AutomationActionContribution {
                id: "kuranne/layout-fixer.fix_selected_text".into(),
                action: "fix_selected_text".into(),
                label: "Fix Selected Text Layout".into(),
                labels: BTreeMap::from([("th".into(), "แก้คำผิดลืมสลับภาษาที่เลือก".into())]),
                system_image: "character.cursor.ibeam".into(),
                params: Vec::new(),
            }),
                maitils_plugin_sdk::ContractEntry::service("kuranne/layout-fixer", ServiceContribution {
                capability: "text.transform".into(),
                role: ServiceRole::Provider,
                actions: vec!["is_available".into(), "hotkey".into(), "transform".into()],
            }),
                maitils_plugin_sdk::ContractEntry::service("kuranne/layout-fixer", ServiceContribution {
                capability: "palette.widget".into(),
                role: ServiceRole::Provider,
                actions: vec!["query_widget".into(), "invoke_widget_action".into()],
            }),
            ],
        }
    }

    fn render_ui(&self, ctx: &Value) -> UiPage {
        let loc = resolve_locale(ctx);
        let enabled = ctx_bool(ctx, "enabled", false);
        let has_ax = ctx_bool(ctx, "has_accessibility", false);
        let layout_pair = ctx_str(ctx, "layout_pair", "en_th_kedmanee");
        let direction = ctx_str(ctx, "direction", "auto");
        let switch_input = ctx_bool(ctx, "switch_input_source", true);
        let last_conversion = ctx_str(ctx, "last_conversion", "");
        let test_input = ctx_str(ctx, "test_input", "");
        let test_output = ctx_str(ctx, "test_output", "");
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

        let last_label = if last_conversion.is_empty() {
            t(loc, "None yet", &[("th", "ยังไม่มีการแปลง")]).to_string()
        } else {
            last_conversion.to_string()
        };

        let output_label = if test_output.is_empty() {
            t(loc, "—", &[("th", "—")]).to_string()
        } else {
            test_output.to_string()
        };

        UiPage {
            title: t(loc, "Layout Typo Fixer", &[("th", "แก้คำผิดลืมสลับภาษา")]).into(),
            subtitle: t(
                loc,
                "Converts selected text typed in the wrong keyboard layout and switches your input source.",
                &[("th", "แปลงข้อความที่พิมพ์ผิดเพราะลืมสลับภาษา และสลับภาษาแป้นพิมพ์ให้โดยอัตโนมัติ")],
            )
            .into(),
            system_image: "character.cursor.ibeam".into(),
            tint: "teal".into(),
            help_text: t(
                loc,
                "Highlight mistyped text in any app and press your configured shortcut (default ⌥⇧T) to convert it in place. Your previous clipboard contents are preserved automatically.",
                &[("th", "ลากคลุมข้อความที่พิมพ์ผิดภาษาในแอปใดก็ได้ แล้วกดคีย์ลัด (ค่าเริ่มต้น ⌥⇧T) เพื่อแปลงแทนที่ทันที โดยไม่กระทบข้อมูลเดิมใน Clipboard")],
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
                            label: t(loc, "Last Conversion", &[("th", "การแปลงล่าสุด")]).into(),
                            value: last_label,
                            is_warning: false,
                            monospace: false,
                        }).into(),
],
                },
                UiSection {
                    title: Some(t(loc, "Layout & Behavior", &[("th", "แป้นพิมพ์และการทำงาน")]).into()),
                    info_text: Some(
                        t(
                            loc,
                            "Auto-detect converts each word or mixed-script segment independently, so English and Thai can be fixed together in one pass.",
                            &[("th", "โหมดอัตโนมัติจะตรวจและแปลงแยกตามคำหรือช่วงตัวอักษร จึงแก้ข้อความอังกฤษและไทยที่ปนกันพร้อมกันได้ในครั้งเดียว")],
                        )
                        .into(),
                    ),
                    rows: vec![
(UiRow::Picker {
                            id: "layout_pair".into(),
                            label: t(loc, "Layout Pair", &[("th", "คู่แป้นพิมพ์")]).into(),
                            value: layout_pair.into(),
                            segmented: false,
                            options: vec![
                                UiPickerOption {
                                    value: "en_th_kedmanee".into(),
                                    label: t(
                                        loc,
                                        "English ↔ Thai (Kedmanee)",
                                        &[("th", "อังกฤษ ↔ ไทย (เกษมณี)")],
                                    )
                                    .into(),
                                    system_image: None,
                                },
                                UiPickerOption {
                                    value: "en_th_pattachote".into(),
                                    label: t(
                                        loc,
                                        "English ↔ Thai (Pattachote)",
                                        &[("th", "อังกฤษ ↔ ไทย (ปัตตะโชติ)")],
                                    )
                                    .into(),
                                    system_image: None,
                                },
                            ],
                        }).into(),
(UiRow::Picker {
                            id: "direction".into(),
                            label: t(loc, "Direction", &[("th", "ทิศทาง")]).into(),
                            value: direction.into(),
                            segmented: true,
                            options: vec![
                                UiPickerOption {
                                    value: "auto".into(),
                                    label: t(loc, "Auto", &[("th", "อัตโนมัติ")]).into(),
                                    system_image: None,
                                },
                                UiPickerOption {
                                    value: "en_to_th".into(),
                                    label: "EN → TH".into(),
                                    system_image: None,
                                },
                                UiPickerOption {
                                    value: "th_to_en".into(),
                                    label: "TH → EN".into(),
                                    system_image: None,
                                },
                            ],
                        }).into(),
(UiRow::Toggle {
                            id: "switch_input_source".into(),
                            label: t(
                                loc,
                                "Switch keyboard input source after converting",
                                &[("th", "สลับภาษาแป้นพิมพ์หลังแปลงข้อความ")],
                            )
                            .into(),
                            value: switch_input,
                            info_text: None,
                            path_preview: None,
                        }).into(),
],
                },
                UiSection {
                    title: Some(t(loc, "Quick Test", &[("th", "ทดสอบแปลงข้อความ")]).into()),
                    info_text: None,
                    rows: vec![
(UiRow::TextField {
                            id: "test_input".into(),
                            label: t(loc, "Input", &[("th", "ข้อความต้นฉบับ")]).into(),
                            value: test_input.into(),
                            placeholder: "l;ylfu".into(),
                            action_id: Some("convert_test".into()),
                            action_label: Some(t(loc, "Convert", &[("th", "แปลง")]).into()),
                        }).into(),
(UiRow::Status {
                            label: t(loc, "Result", &[("th", "ผลลัพธ์")]).into(),
                            value: output_label,
                            is_warning: false,
                            monospace: false,
                        }).into(),
],
                },
                UiSection {
                    title: Some(t(loc, "Configuration", &[("th", "ไฟล์ตั้งค่า")]).into()),
                    info_text: None,
                    rows: vec![
(UiRow::CompactDetail {
                        title: t(loc, "Config file", &[("th", "ตำแหน่งไฟล์ตั้งค่า")]).into(),
                        value: config_path.into(),
                        caption: t(
                            loc,
                            "Saved as TOML and reloaded automatically when edited.",
                            &[("th", "บันทึกเป็นไฟล์ TOML และโหลดใหม่อัตโนมัติเมื่อมีการแก้ไข")],
                        )
                        .into(),
                        secondary_action_id: Some("reveal_config".into()),
                        secondary_label: Some(t(loc, "Reveal", &[("th", "แสดงใน Finder")]).into()),
                        primary_action_id: Some("open_config".into()),
                        primary_label: Some(t(loc, "Open", &[("th", "เปิด")]).into()),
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
        match event {
            UiEvent::SetEnabled { value } => PluginActionResponse::single(HostEffect::SetField {
                key: "enabled".into(),
                value: json!(value),
            }),
            UiEvent::SetBool { id, value } if id == "switch_input_source" => {
                PluginActionResponse::single(HostEffect::SetField {
                    key: id,
                    value: json!(value),
                })
            }
            UiEvent::SetString { id, value }
                if matches!(id.as_str(), "layout_pair" | "direction" | "test_input") =>
            {
                if id == "test_input" {
                    let pair = ctx_str(ctx, "layout_pair", "en_th_kedmanee");
                    let dir = Direction::from_id(ctx_str(ctx, "direction", "auto"));
                    let (converted, _) = convert_text(&value, pair, dir);
                    PluginActionResponse {
                        effects: vec![
(HostEffect::SetField {
                                key: "test_input".into(),
                                value: json!(value),
                            }).into(),
(HostEffect::SetField {
                                key: "test_output".into(),
                                value: json!(converted),
                            }).into(),
],
                    }
                } else {
                    PluginActionResponse::single(HostEffect::SetField {
                        key: id,
                        value: json!(value),
                    })
                }
            }
            UiEvent::TriggerAction { id } => match id.as_str() {
                "convert_test" => {
                    let raw_input = ctx_str(ctx, "test_input", "");
                    let input = if raw_input.trim().is_empty() {
                        "l;ylfu"
                    } else {
                        raw_input
                    };
                    let pair = ctx_str(ctx, "layout_pair", "en_th_kedmanee");
                    let dir = Direction::from_id(ctx_str(ctx, "direction", "auto"));
                    let (converted, target_lang) = convert_text(input, pair, dir);
                    let note = format!(
                        "{} → {} ({})",
                        preview_snippet(input),
                        preview_snippet(&converted),
                        target_lang.to_ascii_uppercase()
                    );
                    PluginActionResponse {
                        effects: vec![
(HostEffect::SetField {
                                key: "test_input".into(),
                                value: json!(input),
                            }).into(),
(HostEffect::SetField {
                                key: "test_output".into(),
                                value: json!(converted),
                            }).into(),
(HostEffect::SetField {
                                key: "last_conversion".into(),
                                value: json!(note),
                            }).into(),
],
                    }
                }
                "request_accessibility" | "open_accessibility_settings" | "reveal_config"
                | "open_config" => {
                    PluginActionResponse::single(HostEffect::CapabilityAction { action: id })
                }
                _ => PluginActionResponse::none(),
            },
            UiEvent::TransformText { id, text } if id == "fix_layout" => {
                if text.is_empty() {
                    return PluginActionResponse::none();
                }
                let pair = ctx_str(ctx, "layout_pair", "en_th_kedmanee");
                let dir = Direction::from_id(ctx_str(ctx, "direction", "auto"));
                let switch_input = ctx_bool(ctx, "switch_input_source", true);
                let (converted, target_lang) = convert_text(&text, pair, dir);
                let note = format!(
                    "{} → {} ({})",
                    preview_snippet(&text),
                    preview_snippet(&converted),
                    target_lang.to_ascii_uppercase()
                );
                PluginActionResponse {
                    effects: vec![
(HostEffect::SetField {
                            key: "last_conversion".into(),
                            value: json!(note),
                        }).into(),
(HostEffect::ReplaceSelectedText {
                            text: converted,
                            switch_input_source: if switch_input {
                                Some(target_lang.to_string())
                            } else {
                                None
                            },
                        }).into(),
],
                }
            }
            UiEvent::ResetDefaults => PluginActionResponse::single(HostEffect::ResetDefaults),
            _ => PluginActionResponse::none(),
        }
    }
}

export_maitils_plugin!(LayoutFixerPlugin);

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn renders_english_and_thai_ui_via_sdk_locale() {
        let en_page = (LayoutFixerPlugin).render_ui(&json!({ "locale": "en" }));
        assert_eq!(en_page.title, "Layout Typo Fixer");

        let th_page = (LayoutFixerPlugin).render_ui(&json!({ "locale": "th" }));
        assert_eq!(th_page.title, "แก้คำผิดลืมสลับภาษา");
        assert_eq!(th_page.sections[0].title.as_deref(), Some("สถานะ"));
    }

    #[test]
    fn transform_text_emits_replace_selected_text_and_input_switch() {
        let ctx = json!({
            "layout_pair": "en_th_kedmanee",
            "direction": "auto",
            "switch_input_source": true
        });
        let resp = (LayoutFixerPlugin).handle_event(&ctx, (UiEvent::TransformText {
                id: "fix_layout".into(),
                text: "l;ylfu".into(),
            }).to_envelope());
        assert!(resp.effects.iter().any(|e| matches!(
            e.as_standard_effect(),
            Some(HostEffect::ReplaceSelectedText {
                text,
                switch_input_source: Some(lang)
            }) if text == "สวัสดี" && lang == "th"
        )));
    }

    #[test]
    fn convert_test_uses_sample_placeholder_when_input_is_empty() {
        let resp = (LayoutFixerPlugin).handle_event(&json!({ "layout_pair": "en_th_kedmanee", "direction": "auto" }), (UiEvent::TriggerAction {
                id: "convert_test".into(),
            }).to_envelope());
        assert!(resp.effects.iter().any(|e| matches!(
            e.as_standard_effect(),
            Some(HostEffect::SetField { key, value }) if key == "test_output" && value == "สวัสดี"
        )));
    }
}
