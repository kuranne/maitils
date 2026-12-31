//! Reference ABI v5 pure-Rust plugin (`example/demo-plugin`).
//!
//! Demonstrates everything a third-party Maitils plugin can do without writing any Swift:
//! - Single C-ABI export (`export_maitils_plugin!`)
//! - Stateful lifecycle (`create`, `init`, `start`, `stop`, `on_topic_interest`)
//! - Declarative bilingual (`en` / `th`) System Settings UI via open `maitils.ui.*/1` envelopes
//! - Event handling returning built-in `HostEffect`s (`ShowToast`, `ShowOverlayList`, `CopyText`,
//!   `SetField`, `List*`, `CapabilityAction`, `ResetDefaults`)
//! - Scoped `PluginBus` trigger contract and event publishing (`example/demo-plugin.ping`)

use std::collections::BTreeMap;

use maitils_plugin_sdk::{
    export_maitils_plugin, platform_library_filename, resolve_locale, t, ContractEntry,
    HostEffect, HostHandle, MaitilsPlugin, PluginActionResponse, PluginManifest,
    TriggerContribution, UiActionButton, UiEvent, UiEventEnvelope, UiOverlayItem, UiOverlayList,
    UiPage, UiPickerOption, UiRow, UiSection, UiToast, PLUGIN_API_VERSION,
};
use serde_json::{json, Value};

const PLUGIN_ID: &str = "example/demo-plugin";
const TOPIC_PING: &str = "example/demo-plugin.ping";
const DEFAULT_GREETING: &str = "Hello from Demo Plugin!";
const DEFAULT_DURATION_SECS: i64 = 3;
const DEFAULT_POSITION: &str = "notch";

fn default_presets() -> Vec<String> {
    vec![
        "Ship it!".into(),
        "Coffee break".into(),
        "Focus mode".into(),
    ]
}

fn ctx_bool(ctx: &Value, key: &str, default: bool) -> bool {
    ctx.get(key).and_then(Value::as_bool).unwrap_or(default)
}

fn ctx_i64(ctx: &Value, key: &str, default: i64) -> i64 {
    ctx.get(key).and_then(Value::as_i64).unwrap_or(default)
}

fn ctx_str<'a>(ctx: &'a Value, key: &str, default: &'a str) -> &'a str {
    ctx.get(key).and_then(Value::as_str).unwrap_or(default)
}

fn ctx_str_vec(ctx: &Value, key: &str) -> Vec<String> {
    ctx.get(key)
        .and_then(Value::as_array)
        .map(|items| {
            items
                .iter()
                .filter_map(Value::as_str)
                .map(String::from)
                .collect()
        })
        .unwrap_or_default()
}

/// Stateful instance owned by the Maitils host runtime for `example/demo-plugin`.
pub struct DemoPlugin {
    host: HostHandle,
    ping_count: u64,
    bus_subscribers: u32,
}

impl DemoPlugin {
    fn publish_ping(&self, message: &str, source: &str) {
        if self.bus_subscribers == 0 {
            // Skip serialization when nobody is subscribed (zero idle overhead).
            return;
        }
        let payload = json!({
            "count": self.ping_count,
            "message": message,
            "source": source,
        });
        if let Ok(bytes) = serde_json::to_vec(&payload) {
            let _ = self.host.publish(TOPIC_PING, &bytes, "application/json");
        }
    }

    fn build_toast(ctx: &Value, title: String, subtitle: String) -> UiToast {
        let position = match ctx_str(ctx, "toast_position", DEFAULT_POSITION) {
            "dock" => "dock",
            _ => "notch",
        };
        let duration_secs = ctx_i64(ctx, "toast_duration_secs", DEFAULT_DURATION_SECS)
            .clamp(1, 10) as f64;
        let sound = if ctx_bool(ctx, "play_sound", true) {
            Some("Glass".to_string())
        } else {
            None
        };
        UiToast {
            title,
            subtitle: Some(subtitle),
            system_image: "sparkles".into(),
            tint: "indigo".into(),
            position: position.into(),
            duration_secs,
            sound,
            focus_app: None,
        }
    }
}

impl MaitilsPlugin for DemoPlugin {
    fn manifest() -> PluginManifest {
        PluginManifest {
            id: PLUGIN_ID.into(),
            name: "Demo Plugin".into(),
            category: "Developer".into(),
            categories: vec!["Developer".into(), "Utilities".into()],
            version: env!("CARGO_PKG_VERSION").into(),
            plugin_api_version: PLUGIN_API_VERSION,
            summary: "Reference ABI v5 pure-Rust plugin demonstrating declarative UI, built-in effects, localization, and PluginBus events.".into(),
            system_image: "sparkles".into(),
            tint: "indigo".into(),
            library: platform_library_filename("maitils_plugin_demo"),
            platforms: vec!["macos".into()],
            native_ui: BTreeMap::new(),
            permissions: Vec::new(),
            app_extension: None,
            contracts: vec![ContractEntry::automation_trigger(TriggerContribution {
                id: TOPIC_PING.into(),
                label: "Demo Ping Sent".into(),
                labels: BTreeMap::from([("th".into(), "ส่ง Demo Ping แล้ว".into())]),
                group: "Demo Plugin".into(),
                group_labels: BTreeMap::from([("th".into(), "Demo Plugin".into())]),
                system_image: "sparkles".into(),
                supports_target: false,
                target_placeholder: None,
                target_placeholders: BTreeMap::new(),
            })],
        }
    }

    fn create(host: HostHandle) -> Self {
        Self {
            host,
            ping_count: 0,
            bus_subscribers: 0,
        }
    }

    fn init(&mut self) -> bool {
        self.bus_subscribers = self.host.subscriber_count(TOPIC_PING);
        true
    }

    fn start(&mut self) -> bool {
        true
    }

    fn stop(&mut self) {
        self.bus_subscribers = 0;
    }

    fn on_topic_interest(&mut self, topic: &str, subscriber_count: u32) {
        if topic == TOPIC_PING {
            self.bus_subscribers = subscriber_count;
        }
    }

    fn render_ui(&self, ctx: &Value) -> UiPage {
        let loc = resolve_locale(ctx);
        let enabled = ctx_bool(ctx, "enabled", false);
        let play_sound = ctx_bool(ctx, "play_sound", true);
        let greeting = ctx_str(ctx, "greeting", DEFAULT_GREETING);
        let duration_secs = ctx_i64(ctx, "toast_duration_secs", DEFAULT_DURATION_SECS).clamp(1, 10);
        let position = match ctx_str(ctx, "toast_position", DEFAULT_POSITION) {
            "dock" => "dock",
            _ => "notch",
        };
        let presets = ctx_str_vec(ctx, "presets");
        let config_path = ctx_str(ctx, "config_path", "");

        UiPage {
            title: t(loc, "Demo Plugin", &[("th", "Demo Plugin")]).into(),
            subtitle: t(
                loc,
                "Reference ABI v5 pure-Rust plugin with zero host Swift code.",
                &[("th", "ปลั๊กอินตัวอย่าง ABI v5 แบบ Pure Rust ไม่ต้องแก้โค้ด Swift")],
            )
            .into(),
            system_image: "sparkles".into(),
            tint: "indigo".into(),
            help_text: t(
                loc,
                "Use Send Toast to emit a HUD notification and scoped PluginBus event. Open Quick Picker to select a preset and copy it to the clipboard.",
                &[("th", "กดส่งแจ้งเตือนเพื่อแสดง HUD และยิงอีเวนต์บน PluginBus หรือเปิดรายการด่วนเพื่อเลือกข้อความแล้วคัดลอกลงคลิปบอร์ด")],
            )
            .into(),
            enabled,
            sections: vec![
                UiSection {
                    title: Some(t(loc, "Status", &[("th", "สถานะ")]).into()),
                    info_text: None,
                    rows: vec![
                        UiRow::Status {
                            label: t(loc, "Pings This Session", &[("th", "จำนวนครั้งที่ส่งรอบนี้")]).into(),
                            value: self.ping_count.to_string(),
                            is_warning: false,
                            monospace: true,
                        }
                        .into(),
                        UiRow::Status {
                            label: t(loc, "Bus Subscribers", &[("th", "ผู้ติดตามบน Bus")]).into(),
                            value: self.bus_subscribers.to_string(),
                            is_warning: false,
                            monospace: true,
                        }
                        .into(),
                        UiRow::ActionBar {
                            leading: vec![
                                UiActionButton {
                                    id: "send_toast".into(),
                                    label: t(loc, "Send Toast", &[("th", "ส่งแจ้งเตือน")]).into(),
                                    disabled: !enabled,
                                },
                                UiActionButton {
                                    id: "open_picker".into(),
                                    label: t(loc, "Quick Picker", &[("th", "เลือกรายการ")]).into(),
                                    disabled: !enabled,
                                },
                                UiActionButton {
                                    id: "copy_greeting".into(),
                                    label: t(loc, "Copy Greeting", &[("th", "คัดลอกข้อความ")]).into(),
                                    disabled: !enabled,
                                },
                            ],
                            trailing: Vec::new(),
                        }
                        .into(),
                    ],
                },
                UiSection {
                    title: Some(t(loc, "Behavior", &[("th", "พฤติกรรม")]).into()),
                    info_text: Some(
                        t(
                            loc,
                            "Every setting writes atomically to XDG TOML and reloads live.",
                            &[("th", "ทุกการตั้งค่าบันทึกเป็นไฟล์ XDG TOML และโหลดใหม่ทันที")],
                        )
                        .into(),
                    ),
                    rows: vec![
                        UiRow::Toggle {
                            id: "play_sound".into(),
                            label: t(loc, "Play Sound on Toast", &[("th", "เล่นเสียงเมื่อแจ้งเตือน")]).into(),
                            value: play_sound,
                            info_text: None,
                            path_preview: None,
                        }
                        .into(),
                        UiRow::TextField {
                            id: "greeting".into(),
                            label: t(loc, "Greeting Message", &[("th", "ข้อความทักทาย")]).into(),
                            value: greeting.into(),
                            placeholder: DEFAULT_GREETING.into(),
                            action_id: None,
                            action_label: None,
                        }
                        .into(),
                        UiRow::IntField {
                            id: "toast_duration_secs".into(),
                            label: t(loc, "Toast Duration (s)", &[("th", "เวลาแสดงแจ้งเตือน (วินาที)")]).into(),
                            value: duration_secs,
                            default_value: DEFAULT_DURATION_SECS,
                            min: 1,
                            max: 10,
                        }
                        .into(),
                        UiRow::Picker {
                            id: "toast_position".into(),
                            label: t(loc, "Toast Position", &[("th", "ตำแหน่งแจ้งเตือน")]).into(),
                            value: position.into(),
                            segmented: true,
                            options: vec![
                                UiPickerOption::new("notch", t(loc, "Notch", &[("th", "บน (Notch)")])),
                                UiPickerOption::new("dock", t(loc, "Dock", &[("th", "ล่าง (Dock)")])),
                            ],
                        }
                        .into(),
                    ],
                },
                UiSection {
                    title: Some(t(loc, "Quick Presets", &[("th", "ข้อความด่วน")]).into()),
                    info_text: Some(
                        t(
                            loc,
                            "Double-click to edit, drag to reorder, or click + / − to manage presets shown in Quick Picker.",
                            &[("th", "ดับเบิลคลิกเพื่อแก้ไข ลากเพื่อสลับลำดับ หรือกด + / − เพื่อจัดการรายการใน Quick Picker")],
                        )
                        .into(),
                    ),
                    rows: vec![
                        UiRow::EditableList {
                            id: "presets".into(),
                            empty_placeholder: t(
                                loc,
                                "No presets yet — defaults will be used in Quick Picker.",
                                &[("th", "ยังไม่มีรายการ — จะใช้ค่าเริ่มต้นใน Quick Picker")],
                            )
                            .into(),
                            icon: "text.bubble".into(),
                            add_prompt: t(loc, "Add preset message…", &[("th", "เพิ่มข้อความด่วน…")]).into(),
                            extra_action_id: None,
                            extra_action_label: None,
                            ascii_only: false,
                            items: presets,
                        }
                        .into(),
                        UiRow::CompactDetail {
                            title: t(loc, "Configuration File", &[("th", "ไฟล์ตั้งค่า")]).into(),
                            value: config_path.into(),
                            caption: t(
                                loc,
                                "Stored under ~/.config/maitils/modules/example/demo-plugin.toml",
                                &[("th", "เก็บไว้ที่ ~/.config/maitils/modules/example/demo-plugin.toml")],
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

    fn handle_event(&mut self, ctx: &Value, envelope: UiEventEnvelope) -> PluginActionResponse {
        let Some(event) = envelope.as_standard_event() else {
            return PluginActionResponse::none();
        };
        let loc = resolve_locale(ctx);

        match event {
            UiEvent::SetEnabled { value } => PluginActionResponse::single(HostEffect::SetField {
                key: "enabled".into(),
                value: json!(value),
            }),
            UiEvent::SetBool { id, value } if id == "play_sound" => {
                PluginActionResponse::single(HostEffect::SetField {
                    key: id,
                    value: json!(value),
                })
            }
            UiEvent::SetString { id, value } => match id.as_str() {
                "greeting" => {
                    let trimmed = value.trim();
                    let next = if trimmed.is_empty() {
                        DEFAULT_GREETING
                    } else {
                        trimmed
                    };
                    PluginActionResponse::single(HostEffect::SetField {
                        key: id,
                        value: json!(next),
                    })
                }
                "toast_position" => {
                    let norm = if value == "dock" { "dock" } else { "notch" };
                    PluginActionResponse::single(HostEffect::SetField {
                        key: id,
                        value: json!(norm),
                    })
                }
                _ => PluginActionResponse::none(),
            },
            UiEvent::SetInt { id, value } if id == "toast_duration_secs" => {
                PluginActionResponse::single(HostEffect::SetField {
                    key: id,
                    value: json!(value.clamp(1, 10)),
                })
            }
            UiEvent::AddListItem { id, value } if id == "presets" => {
                let trimmed = value.trim();
                if trimmed.is_empty() {
                    PluginActionResponse::none()
                } else {
                    PluginActionResponse::single(HostEffect::ListAdd {
                        key: id,
                        value: trimmed.into(),
                    })
                }
            }
            UiEvent::RemoveListItem { id, value } if id == "presets" => {
                PluginActionResponse::single(HostEffect::ListRemove { key: id, value })
            }
            UiEvent::EditListItem {
                id,
                old_value,
                new_value,
            } if id == "presets" => {
                let trimmed = new_value.trim();
                if trimmed.is_empty() || trimmed == old_value {
                    PluginActionResponse::none()
                } else {
                    PluginActionResponse::single(HostEffect::ListReplace {
                        key: id,
                        old_value,
                        new_value: trimmed.into(),
                    })
                }
            }
            UiEvent::MoveListItem {
                id,
                from_index,
                to_index,
            } if id == "presets" => PluginActionResponse::single(HostEffect::ListMove {
                key: id,
                from_index,
                to_index,
            }),
            UiEvent::TriggerAction { id } => match id.as_str() {
                "send_toast" => {
                    self.ping_count += 1;
                    let greeting = ctx_str(ctx, "greeting", DEFAULT_GREETING).to_string();
                    self.publish_ping(&greeting, "action_bar");
                    let toast = Self::build_toast(
                        ctx,
                        t(loc, "Demo Plugin", &[("th", "Demo Plugin")]).into(),
                        greeting,
                    );
                    PluginActionResponse::single(HostEffect::ShowToast { toast })
                }
                "open_picker" => {
                    let configured = ctx_str_vec(ctx, "presets");
                    let source = if configured.is_empty() {
                        default_presets()
                    } else {
                        configured
                    };
                    let items = source
                        .into_iter()
                        .map(|preset| UiOverlayItem {
                            id: preset.clone(),
                            title: preset,
                            subtitle: Some(t(loc, "Copy to Clipboard", &[("th", "คัดลอกลงคลิปบอร์ด")]).into()),
                            badge: None,
                            system_image: Some("doc.on.clipboard".into()),
                        })
                        .collect();
                    PluginActionResponse::single(HostEffect::ShowOverlayList {
                        list: UiOverlayList {
                            title: t(loc, "Demo Quick Picker", &[("th", "เลือกรายการด่วน")]).into(),
                            placeholder: t(loc, "Filter presets…", &[("th", "ค้นหาข้อความ…")]).into(),
                            items,
                        },
                    })
                }
                "copy_greeting" => {
                    let greeting = ctx_str(ctx, "greeting", DEFAULT_GREETING).to_string();
                    let toast = Self::build_toast(
                        ctx,
                        t(loc, "Copied Greeting", &[("th", "คัดลอกแล้ว")]).into(),
                        greeting.clone(),
                    );
                    PluginActionResponse::from_effects([
                        HostEffect::CopyText { text: greeting },
                        HostEffect::ShowToast { toast },
                    ])
                }
                "reveal_config" | "open_config" => {
                    PluginActionResponse::single(HostEffect::CapabilityAction { action: id })
                }
                _ => PluginActionResponse::none(),
            },
            UiEvent::SelectOverlayItem { id } => {
                self.ping_count += 1;
                self.publish_ping(&id, "quick_picker");
                let toast = Self::build_toast(
                    ctx,
                    t(loc, "Copied Preset", &[("th", "คัดลอกรายการแล้ว")]).into(),
                    id.clone(),
                );
                PluginActionResponse::from_effects([
                    HostEffect::CopyText { text: id },
                    HostEffect::ShowToast { toast },
                ])
            }
            UiEvent::ResetDefaults => PluginActionResponse::single(HostEffect::ResetDefaults),
            _ => PluginActionResponse::none(),
        }
    }
}

export_maitils_plugin!(DemoPlugin);

#[cfg(test)]
mod tests {
    use super::*;
    use maitils_plugin_sdk::{effect_kinds, parse_scoped_plugin_id, validate_contribution_id};

    fn test_plugin() -> DemoPlugin {
        // SAFETY: Unit tests do not call host FFI methods with a null pointer.
        DemoPlugin::create(unsafe { HostHandle::from_raw(std::ptr::null()) })
    }

    #[test]
    fn manifest_is_valid_abi_v5_and_scoped() {
        let manifest = DemoPlugin::manifest();
        assert_eq!(manifest.plugin_api_version, PLUGIN_API_VERSION);
        assert_eq!(manifest.version, env!("CARGO_PKG_VERSION"));
        assert!(parse_scoped_plugin_id(&manifest.id).is_ok());
        assert_eq!(manifest.contracts.len(), 1);
        for contract in &manifest.contracts {
            assert!(validate_contribution_id(&manifest.id, &contract.id).is_ok());
        }
    }

    #[test]
    fn render_ui_supports_en_and_th_locales() {
        let plugin = test_plugin();
        let en = plugin.render_ui(&json!({ "locale": "en", "enabled": true }));
        assert_eq!(en.title, "Demo Plugin");
        assert_eq!(en.sections.len(), 3);
        assert!(en.sections[0].title.as_deref() == Some("Status"));

        let th = plugin.render_ui(&json!({ "locale": "th", "enabled": true }));
        assert_eq!(th.sections[0].title.as_deref(), Some("สถานะ"));
    }

    #[test]
    fn handle_event_updates_fields_and_lists() {
        let mut plugin = test_plugin();
        let ctx = json!({ "locale": "en", "enabled": true });

        let clamp_res = plugin.handle_event(
            &ctx,
            UiEvent::SetInt {
                id: "toast_duration_secs".into(),
                value: 99,
            }
            .to_envelope(),
        );
        assert_eq!(clamp_res.effects[0].kind, effect_kinds::SET_FIELD);
        assert_eq!(clamp_res.effects[0].payload["value"], 10);

        let add_res = plugin.handle_event(
            &ctx,
            UiEvent::AddListItem {
                id: "presets".into(),
                value: "  Deploy now  ".into(),
            }
            .to_envelope(),
        );
        assert_eq!(add_res.effects[0].kind, effect_kinds::LIST_ADD);
        assert_eq!(add_res.effects[0].payload["value"], "Deploy now");

        let edit_res = plugin.handle_event(
            &ctx,
            UiEvent::EditListItem {
                id: "presets".into(),
                old_value: "Deploy now".into(),
                new_value: "Ship v1".into(),
            }
            .to_envelope(),
        );
        assert_eq!(edit_res.effects[0].kind, effect_kinds::LIST_REPLACE);

        let move_res = plugin.handle_event(
            &ctx,
            UiEvent::MoveListItem {
                id: "presets".into(),
                from_index: 0,
                to_index: 1,
            }
            .to_envelope(),
        );
        assert_eq!(move_res.effects[0].kind, effect_kinds::LIST_MOVE);

        let reset_res = plugin.handle_event(&ctx, UiEvent::ResetDefaults.to_envelope());
        assert_eq!(reset_res.effects[0].kind, effect_kinds::RESET_DEFAULTS);
    }

    #[test]
    fn handle_event_triggers_toast_picker_and_copy() {
        let mut plugin = test_plugin();
        let ctx = json!({
            "locale": "en",
            "enabled": true,
            "greeting": "Hi Maitils!",
            "toast_position": "dock",
            "toast_duration_secs": 4,
            "play_sound": false,
            "presets": ["Alpha", "Beta"],
        });

        let toast_res = plugin.handle_event(
            &ctx,
            UiEvent::TriggerAction {
                id: "send_toast".into(),
            }
            .to_envelope(),
        );
        assert_eq!(plugin.ping_count, 1);
        assert_eq!(toast_res.effects[0].kind, effect_kinds::SHOW_TOAST);
        assert_eq!(toast_res.effects[0].payload["toast"]["position"], "dock");
        assert!(toast_res.effects[0].payload["toast"].get("sound").is_none());

        let picker_res = plugin.handle_event(
            &ctx,
            UiEvent::TriggerAction {
                id: "open_picker".into(),
            }
            .to_envelope(),
        );
        assert_eq!(picker_res.effects[0].kind, effect_kinds::SHOW_OVERLAY_LIST);
        assert_eq!(picker_res.effects[0].payload["list"]["items"].as_array().unwrap().len(), 2);

        let select_res = plugin.handle_event(
            &ctx,
            UiEvent::SelectOverlayItem {
                id: "Alpha".into(),
            }
            .to_envelope(),
        );
        assert_eq!(plugin.ping_count, 2);
        assert_eq!(select_res.effects[0].kind, effect_kinds::COPY_TEXT);
        assert_eq!(select_res.effects[1].kind, effect_kinds::SHOW_TOAST);

        let copy_res = plugin.handle_event(
            &ctx,
            UiEvent::TriggerAction {
                id: "copy_greeting".into(),
            }
            .to_envelope(),
        );
        assert_eq!(copy_res.effects[0].kind, effect_kinds::COPY_TEXT);
        assert_eq!(copy_res.effects[0].payload["text"], "Hi Maitils!");
    }
}
