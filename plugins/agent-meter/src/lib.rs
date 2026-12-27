//! Pure-Rust `Agent Token Ring` plugin with EN/TH localization.
//!
//! Displays a draggable Liquid Glass circular ring HUD only while an AI agent is actively
//! consuming tokens (reading local Claude Code / Codex logs or a generic JSON feed), then
//! auto-hides and releases the floating panel once idle.

use maitils_plugin_sdk::{
    export_maitils_plugin, platform_library_filename, resolve_locale, t, HostEffect,
    MaitilsPlugin, PluginActionResponse, PluginManifest, PluginPermission, UiActionButton,
    UiEvent, UiFloatingRing, UiPage, UiPickerOption, UiRow, UiSection, PLUGIN_API_VERSION,
};
use serde_json::{json, Value};

/// Pure-Rust implementation of the `Agent Token Ring` Maitils plugin.
pub struct AgentMeterPlugin;

fn ctx_bool(ctx: &Value, key: &str, default: bool) -> bool {
    ctx.get(key).and_then(Value::as_bool).unwrap_or(default)
}

fn ctx_str<'a>(ctx: &'a Value, key: &str, default: &'a str) -> &'a str {
    ctx.get(key).and_then(Value::as_str).unwrap_or(default)
}

fn ctx_i64(ctx: &Value, key: &str, default: i64) -> i64 {
    ctx.get(key).and_then(Value::as_i64).unwrap_or(default)
}

fn ctx_f64(ctx: &Value, key: &str, default: f64) -> f64 {
    ctx.get(key).and_then(Value::as_f64).unwrap_or(default)
}

fn ctx_opt_f64(ctx: &Value, key: &str) -> Option<f64> {
    ctx.get(key).and_then(Value::as_f64)
}

/// Formats a token count compactly (e.g. `850`, `12k`, `1.2M`).
fn format_tokens(count: u64) -> String {
    if count >= 1_000_000 {
        format!("{:.1}M", count as f64 / 1_000_000.0)
    } else if count >= 10_000 {
        format!("{}k", count / 1_000)
    } else if count >= 1_000 {
        format!("{:.1}k", count as f64 / 1_000.0)
    } else {
        count.to_string()
    }
}

/// Maps remaining quota ratio (`0.0..=1.0`) to a semantic ring tint color.
fn ring_tint_for_remaining(ratio: f64) -> &'static str {
    if ratio >= 0.40 {
        "green"
    } else if ratio >= 0.15 {
        "orange"
    } else {
        "red"
    }
}

fn build_ring(
    ctx: &Value,
    source: &str,
    used: u64,
    limit: u64,
    delta: u64,
) -> UiFloatingRing {
    let default_limit = ctx_i64(ctx, "default_token_limit", 200_000).max(1_000) as u64;
    let effective_limit = if limit > 0 { limit } else { default_limit };
    let remaining = effective_limit.saturating_sub(used);
    let ratio = (remaining as f64 / effective_limit as f64).clamp(0.0, 1.0);
    let mode = ctx_str(ctx, "display_mode", "remaining_percent");
    let center_text = match mode {
        "remaining_tokens" => format_tokens(remaining),
        "active_burn" => format!("+{}", format_tokens(delta)),
        _ => format!("{}%", (ratio * 100.0).round() as u64),
    };
    let auto_hide_secs = ctx_f64(ctx, "auto_hide_secs", 8.0).clamp(2.0, 60.0);

    UiFloatingRing {
        progress: ratio,
        center_text,
        detail_text: Some(format!(
            "{source} · {} / {}",
            format_tokens(used),
            format_tokens(effective_limit)
        )),
        tint: ring_tint_for_remaining(ratio).to_string(),
        auto_hide_secs,
        pos_x: ctx_opt_f64(ctx, "pos_x"),
        pos_y: ctx_opt_f64(ctx, "pos_y"),
    }
}

impl MaitilsPlugin for AgentMeterPlugin {
    fn manifest() -> PluginManifest {
        PluginManifest {
            id: "agent-meter".into(),
            name: "Agent Token Ring".into(),
            category: "Developer".into(),
            categories: vec!["Developer".into(), "AI".into()],
            version: env!("CARGO_PKG_VERSION").into(),
            plugin_api_version: PLUGIN_API_VERSION,
            summary: "Shows a draggable circular Liquid Glass ring only while AI agents are actively consuming tokens.".into(),
            system_image: "gauge.with.dots.needle.67percent".into(),
            tint: "purple".into(),
            library: platform_library_filename("maitils_plugin_agent_meter"),
            platforms: vec!["macos".into()],
            native_ui: Default::default(),
            permissions: vec![PluginPermission {
                id: "local_files".into(),
                title: "Local Session Logs & Feed".into(),
                reason: "Incrementally reads local Antigravity / Claude Code / Codex JSONL logs and ~/.cache/maitils/agent-meter.json (no API keys or network calls).".into(),
            }],
            app_extension: None,
        }
    }

    fn render_ui(ctx: &Value) -> UiPage {
        let loc = resolve_locale(ctx);
        let enabled = ctx_bool(ctx, "enabled", false);
        let display_mode = ctx_str(ctx, "display_mode", "remaining_percent");
        let default_limit = ctx_i64(ctx, "default_token_limit", 200_000).clamp(1_000, 10_000_000);
        let auto_hide_secs = ctx_f64(ctx, "auto_hide_secs", 8.0).clamp(2.0, 60.0);
        let watch_antigravity = ctx_bool(ctx, "watch_antigravity_logs", true);
        let watch_claude = ctx_bool(ctx, "watch_claude_logs", true);
        let watch_codex = ctx_bool(ctx, "watch_codex_logs", true);
        let watch_feed = ctx_bool(ctx, "watch_generic_feed", true);
        let last_activity = ctx_str(ctx, "last_activity", "");
        let feed_path = ctx_str(ctx, "feed_path", "~/.cache/maitils/agent-meter.json");
        let config_path = ctx_str(ctx, "config_path", "");

        let status_label = if last_activity.is_empty() {
            t(loc, "Idle", &[("th", "รอสัญญาณการใช้งาน")]).to_string()
        } else {
            last_activity.to_string()
        };

        UiPage {
            title: t(loc, "Agent Token Ring", &[("th", "วงแหวนโทเคน Agent")]).into(),
            subtitle: t(
                loc,
                "Pops up a draggable circular ring only while an AI agent is actively burning tokens, then auto-hides to free memory.",
                &[("th", "เด้งวงแหวนโปร่งใสขึ้นเฉพาะตอน Agent กำลังใช้โทเคน ลากวางได้ และซ่อนตัวเองเพื่อคืนแรมเมื่อหยุดนิ่ง")],
            )
            .into(),
            system_image: "gauge.with.dots.needle.67percent".into(),
            tint: "purple".into(),
            help_text: t(
                loc,
                "Drag the floating ring anywhere and its position is saved automatically (defaults to top-right). Any script or agent can also write {\"source\":\"agent\",\"used\":48000,\"limit\":200000} to ~/.cache/maitils/agent-meter.json.",
                &[("th", "ลากวงแหวนไปวางตรงไหนก็ได้ ระบบจะจำตำแหน่งให้อัตโนมัติ (เริ่มต้นที่มุมขวาบน) สคริปต์หรือ Agent ใดๆ สามารถเขียน JSON {\"source\":\"agent\",\"used\":48000,\"limit\":200000} ลง ~/.cache/maitils/agent-meter.json เพื่ออัปเดตสดได้ทันที")],
            )
            .into(),
            enabled,
            sections: vec![
                UiSection {
                    title: Some(t(loc, "Status", &[("th", "สถานะ")]).into()),
                    info_text: None,
                    rows: vec![
                        UiRow::Status {
                            label: t(loc, "Last Activity", &[("th", "การใช้งานล่าสุด")]).into(),
                            value: status_label,
                            is_warning: false,
                            monospace: false,
                        },
                        UiRow::Status {
                            label: t(loc, "JSON Feed", &[("th", "ไฟล์ JSON รับข้อมูล")]).into(),
                            value: feed_path.into(),
                            is_warning: false,
                            monospace: true,
                        },
                    ],
                },
                UiSection {
                    title: Some(t(loc, "Display & Behavior", &[("th", "การแสดงผล")]).into()),
                    info_text: None,
                    rows: vec![
                        UiRow::Picker {
                            id: "display_mode".into(),
                            label: t(loc, "Center Value", &[("th", "ตัวเลขตรงกลาง")]).into(),
                            value: display_mode.into(),
                            segmented: true,
                            options: vec![
                                UiPickerOption {
                                    value: "remaining_percent".into(),
                                    label: t(loc, "% Left", &[("th", "% คงเหลือ")]).into(),
                                },
                                UiPickerOption {
                                    value: "remaining_tokens".into(),
                                    label: t(loc, "Tokens Left", &[("th", "โทเคนคงเหลือ")]).into(),
                                },
                                UiPickerOption {
                                    value: "active_burn".into(),
                                    label: t(loc, "Active Burn", &[("th", "ที่ใช้รอบนี้")]).into(),
                                },
                            ],
                        },
                        UiRow::IntField {
                            id: "default_token_limit".into(),
                            label: t(loc, "Default Limit (tokens)", &[("th", "ขีดจำกัดเริ่มต้น (โทเคน)")]).into(),
                            value: default_limit,
                            default_value: 200_000,
                            min: 1_000,
                            max: 10_000_000,
                        },
                        UiRow::DoubleField {
                            id: "auto_hide_secs".into(),
                            label: t(loc, "Auto-hide after (sec)", &[("th", "ซ่อนอัตโนมัติ (วินาที)")]).into(),
                            value: auto_hide_secs,
                            default_value: 8.0,
                            min: 2.0,
                        },
                        UiRow::ActionBar {
                            leading: vec![UiActionButton {
                                id: "test_pulse".into(),
                                label: t(loc, "Test Ring", &[("th", "ทดสอบวงแหวน")]).into(),
                                disabled: false,
                            }],
                            trailing: vec![UiActionButton {
                                id: "reset_position".into(),
                                label: t(loc, "Reset Position", &[("th", "รีเซ็ตตำแหน่ง")]).into(),
                                disabled: false,
                            }],
                        },
                    ],
                },
                UiSection {
                    title: Some(t(loc, "Sources", &[("th", "แหล่งข้อมูล")]).into()),
                    info_text: Some(
                        t(
                            loc,
                            "Reads only newly appended bytes from local logs. Disabled sources stop watching immediately.",
                            &[("th", "อ่านเฉพาะบรรทัดใหม่ที่เพิ่มเข้ามาในไฟล์ log บนเครื่องเท่านั้น ไม่มีการเชื่อมต่อเน็ต")],
                        )
                        .into(),
                    ),
                    rows: vec![
                        UiRow::Toggle {
                            id: "watch_generic_feed".into(),
                            label: t(loc, "Generic JSON Feed (agent-meter.json)", &[("th", "ไฟล์ JSON กลาง (agent-meter.json)")]).into(),
                            value: watch_feed,
                            info_text: None,
                        },
                        UiRow::Toggle {
                            id: "watch_antigravity_logs".into(),
                            label: t(loc, "Antigravity local logs (~/.gemini/antigravity/brain)", &[("th", "ล็อก Antigravity (~/.gemini/antigravity/brain)")]).into(),
                            value: watch_antigravity,
                            info_text: None,
                        },
                        UiRow::Toggle {
                            id: "watch_claude_logs".into(),
                            label: t(loc, "Claude Code local logs (~/.claude/projects)", &[("th", "ล็อก Claude Code (~/.claude/projects)")]).into(),
                            value: watch_claude,
                            info_text: None,
                        },
                        UiRow::Toggle {
                            id: "watch_codex_logs".into(),
                            label: t(loc, "Codex local logs (~/.codex/sessions)", &[("th", "ล็อก Codex (~/.codex/sessions)")]).into(),
                            value: watch_codex,
                            info_text: None,
                        },
                    ],
                },
                UiSection {
                    title: Some(t(loc, "Configuration", &[("th", "ไฟล์ตั้งค่า")]).into()),
                    info_text: None,
                    rows: vec![UiRow::CompactDetail {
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
                    }],
                },
            ],
        }
    }

    fn handle_event(ctx: &Value, event: UiEvent) -> PluginActionResponse {
        match event {
            UiEvent::SetEnabled { value } => {
                if value {
                    PluginActionResponse::single(HostEffect::SetField {
                        key: "enabled".into(),
                        value: json!(true),
                    })
                } else {
                    PluginActionResponse {
                        effects: vec![
                            HostEffect::SetField {
                                key: "enabled".into(),
                                value: json!(false),
                            },
                            HostEffect::HideFloatingRing,
                        ],
                    }
                }
            }
            UiEvent::SetBool { id, value }
                if matches!(
                    id.as_str(),
                    "watch_antigravity_logs"
                        | "watch_claude_logs"
                        | "watch_codex_logs"
                        | "watch_generic_feed"
                ) =>
            {
                PluginActionResponse::single(HostEffect::SetField {
                    key: id,
                    value: json!(value),
                })
            }
            UiEvent::SetString { id, value } if id == "display_mode" => {
                PluginActionResponse::single(HostEffect::SetField {
                    key: id,
                    value: json!(value),
                })
            }
            UiEvent::SetInt { id, value } if id == "default_token_limit" => {
                PluginActionResponse::single(HostEffect::SetField {
                    key: id,
                    value: json!(value.clamp(1_000, 10_000_000)),
                })
            }
            UiEvent::SetDouble { id, value } if id == "auto_hide_secs" => {
                PluginActionResponse::single(HostEffect::SetField {
                    key: id,
                    value: json!(value.clamp(2.0, 60.0)),
                })
            }
            UiEvent::SavePosition { x, y } => PluginActionResponse {
                effects: vec![
                    HostEffect::SetField {
                        key: "pos_x".into(),
                        value: json!(x),
                    },
                    HostEffect::SetField {
                        key: "pos_y".into(),
                        value: json!(y),
                    },
                ],
            },
            UiEvent::MeterUpdate {
                source,
                used,
                limit,
                delta,
            } => {
                let ring = build_ring(ctx, &source, used, limit, delta);
                let note = format!(
                    "{source} (+{} · {})",
                    format_tokens(delta),
                    ring.center_text
                );
                PluginActionResponse {
                    effects: vec![
                        HostEffect::SetField {
                            key: "last_activity".into(),
                            value: json!(note),
                        },
                        HostEffect::ShowFloatingRing { ring },
                    ],
                }
            }
            UiEvent::TriggerAction { id } => match id.as_str() {
                "test_pulse" => {
                    let limit = ctx_i64(ctx, "default_token_limit", 200_000).max(1_000) as u64;
                    let used = (limit as f64 * 0.32).round() as u64;
                    let delta = (limit as f64 * 0.021).round() as u64;
                    let ring = build_ring(ctx, "demo", used, limit, delta);
                    PluginActionResponse {
                        effects: vec![
                            HostEffect::SetField {
                                key: "last_activity".into(),
                                value: json!(format!("demo (+{} · {})", format_tokens(delta), ring.center_text)),
                            },
                            HostEffect::ShowFloatingRing { ring },
                        ],
                    }
                }
                "reset_position" => PluginActionResponse {
                    effects: vec![
                        HostEffect::SetField {
                            key: "pos_x".into(),
                            value: Value::Null,
                        },
                        HostEffect::SetField {
                            key: "pos_y".into(),
                            value: Value::Null,
                        },
                    ],
                },
                "reveal_config" | "open_config" => {
                    PluginActionResponse::single(HostEffect::CapabilityAction { action: id })
                }
                _ => PluginActionResponse::none(),
            },
            UiEvent::ResetDefaults => PluginActionResponse {
                effects: vec![HostEffect::HideFloatingRing, HostEffect::ResetDefaults],
            },
            _ => PluginActionResponse::none(),
        }
    }
}

export_maitils_plugin!(AgentMeterPlugin);

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn computes_all_three_display_modes_and_semantic_colors() {
        let pct_ring = build_ring(
            &json!({ "display_mode": "remaining_percent" }),
            "claude",
            60_000,
            200_000,
            4_200,
        );
        assert_eq!(pct_ring.center_text, "70%");
        assert_eq!(pct_ring.tint, "green");

        let tok_ring = build_ring(
            &json!({ "display_mode": "remaining_tokens" }),
            "codex",
            175_000,
            200_000,
            1_000,
        );
        assert_eq!(tok_ring.center_text, "25k");
        assert_eq!(tok_ring.tint, "red");

        let burn_ring = build_ring(
            &json!({ "display_mode": "active_burn" }),
            "agent",
            140_000,
            200_000,
            4_200,
        );
        assert_eq!(burn_ring.center_text, "+4.2k");
        assert_eq!(burn_ring.tint, "orange");
    }

    #[test]
    fn supports_en_th_ui_position_save_and_reset() {
        let th_page = AgentMeterPlugin::render_ui(&json!({ "locale": "th" }));
        assert_eq!(th_page.title, "วงแหวนโทเคน Agent");

        let saved = AgentMeterPlugin::handle_event(
            &json!({}),
            UiEvent::SavePosition { x: 1100.0, y: 760.0 },
        );
        assert_eq!(saved.effects.len(), 2);

        let reset = AgentMeterPlugin::handle_event(
            &json!({ "pos_x": 1100.0, "pos_y": 760.0 }),
            UiEvent::TriggerAction {
                id: "reset_position".into(),
            },
        );
        assert!(reset.effects.iter().any(|e| matches!(
            e,
            HostEffect::SetField { key, value } if key == "pos_x" && value.is_null()
        )));

        let pulse = AgentMeterPlugin::handle_event(
            &json!({ "display_mode": "remaining_percent" }),
            UiEvent::TriggerAction {
                id: "test_pulse".into(),
            },
        );
        assert!(pulse.effects.iter().any(|e| matches!(
            e,
            HostEffect::ShowFloatingRing { ring } if ring.center_text == "68%"
        )));
    }
}
