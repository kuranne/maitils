//! Pure-Rust `Agent Token Ring` plugin with EN/TH localization.
//!
//! Displays a draggable Liquid Glass circular ring or hover-expandable Notch Box HUD only while
//! an AI agent is actively consuming tokens (reading local Antigravity / Claude Code / Codex logs
//! or a generic JSON feed), then auto-hides and releases the floating panel once idle.

use maitils_plugin_sdk::{
    export_maitils_plugin, platform_library_filename, resolve_locale, t, HostEffect,
    MaitilsPlugin, PluginActionResponse, PluginManifest, PluginPermission, UiActionButton,
    UiEvent, UiFloatingRing, UiPage, UiPickerOption, UiRow, UiSection, PLUGIN_API_VERSION,
};
use serde_json::{json, Value};

/// Pure-Rust implementation of the `Agent Token Ring` Maitils plugin.
pub struct AgentMeterPlugin;

/// Subscription quota presets across the 3 major providers (base 5-hour rolling token estimates).
const SUBSCRIPTION_PRESETS: &[(&str, &str, u64)] = &[
    ("claude_pro", "Claude Pro", 5_000_000),
    ("claude_max_5x", "Claude Max 5x", 25_000_000),
    ("claude_max_20x", "Claude Max 20x", 100_000_000),
    ("chatgpt_plus", "ChatGPT / Codex Plus", 5_000_000),
    ("chatgpt_pro", "ChatGPT / Codex Pro", 30_000_000),
    ("google_ai_pro", "Google AI Pro (Antigravity)", 10_000_000),
    ("google_ai_ultra", "Google AI Ultra (Antigravity)", 50_000_000),
];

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

/// Maps remaining quota ratio (`0.0..=1.0`) to a semantic tint color.
fn ring_tint_for_remaining(ratio: f64) -> &'static str {
    if ratio >= 0.40 {
        "green"
    } else if ratio >= 0.15 {
        "orange"
    } else {
        "red"
    }
}

/// Normalizes a raw watcher source label into a compact title for the Notch Box header.
fn compact_source_title(source: &str) -> String {
    let lower = source.trim().to_ascii_lowercase();
    if lower.starts_with("antigravity") {
        "Antigravity".into()
    } else if lower.starts_with("claude") {
        "Claude".into()
    } else if lower.starts_with("codex") {
        "Codex".into()
    } else if lower.is_empty() {
        "Agent".into()
    } else {
        let first = source.split_whitespace().next().unwrap_or("Agent");
        let mut chars = first.chars();
        match chars.next() {
            Some(c) => c.to_uppercase().collect::<String>() + chars.as_str(),
            None => "Agent".into(),
        }
    }
}

/// Resolves the effective quota limit and subtitle from subscription presets, custom limit, or context window.
fn resolve_limit_and_subtitle(ctx: &Value, passed_limit: u64) -> (u64, String) {
    let basis = ctx_str(ctx, "usage_basis", "subscription");
    if basis == "context" {
        let default_limit = ctx_i64(ctx, "default_token_limit", 200_000).max(1_000) as u64;
        let effective = if passed_limit > 0 {
            passed_limit
        } else {
            default_limit
        };
        return (effective, "Context Window".into());
    }

    let window = ctx_str(ctx, "quota_window", "5h");
    let window_scale: u64 = if window == "7d" { 7 } else { 1 };
    let window_label = if window == "7d" { "7d" } else { "5h" };
    let preset_id = ctx_str(ctx, "subscription_preset", "claude_pro");

    // Allow explicit override limits from agent-meter.json (e.g. percentage payloads).
    if passed_limit > 0 {
        let preset_name = SUBSCRIPTION_PRESETS
            .iter()
            .find(|(id, _, _)| *id == preset_id)
            .map(|(_, label, _)| *label)
            .unwrap_or("Custom");
        return (passed_limit, format!("{preset_name} · {window_label}"));
    }

    if preset_id == "custom" {
        let custom = ctx_i64(ctx, "custom_quota_limit", 5_000_000).clamp(10_000, 500_000_000) as u64;
        return (custom, format!("Custom · {window_label}"));
    }

    let (label, base_limit) = SUBSCRIPTION_PRESETS
        .iter()
        .find(|(id, _, _)| *id == preset_id)
        .map(|(_, label, base)| (*label, *base))
        .unwrap_or(("Claude Pro", 5_000_000));
    (base_limit.saturating_mul(window_scale), format!("{label} · {window_label}"))
}

fn build_ring(
    ctx: &Value,
    source: &str,
    used: u64,
    limit: u64,
    delta: u64,
) -> UiFloatingRing {
    let (effective_limit, subtitle) = resolve_limit_and_subtitle(ctx, limit);
    let remaining = effective_limit.saturating_sub(used);
    let ratio = (remaining as f64 / effective_limit as f64).clamp(0.0, 1.0);
    let mode = ctx_str(ctx, "display_mode", "remaining_percent");
    let center_text = match mode {
        "remaining_tokens" => format_tokens(remaining),
        "active_burn" => format!("+{}", format_tokens(delta)),
        _ => format!("{}%", (ratio * 100.0).round() as u64),
    };
    let auto_hide_secs = ctx_f64(ctx, "auto_hide_secs", 8.0).clamp(2.0, 60.0);
    let style = match ctx_str(ctx, "hud_style", "ring") {
        "notch_box" => "notch_box",
        _ => "ring",
    };
    let (pos_x, pos_y) = if style == "notch_box" {
        (ctx_opt_f64(ctx, "notch_pos_x"), ctx_opt_f64(ctx, "notch_pos_y"))
    } else {
        (ctx_opt_f64(ctx, "pos_x"), ctx_opt_f64(ctx, "pos_y"))
    };
    let usage_text = format!("{} / {}", format_tokens(used), format_tokens(effective_limit));
    let delta_text = format!("+{}", format_tokens(delta));

    UiFloatingRing {
        progress: ratio,
        center_text,
        detail_text: Some(format!("{source} · {usage_text}")),
        tint: ring_tint_for_remaining(ratio).to_string(),
        auto_hide_secs,
        pos_x,
        pos_y,
        style: style.to_string(),
        title: Some(compact_source_title(source)),
        subtitle: Some(subtitle),
        delta_text: Some(delta_text),
        usage_text: Some(usage_text),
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
            summary: "Shows a draggable circular ring or Notch Box HUD only while AI agents are actively consuming tokens.".into(),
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
        let hud_style = ctx_str(ctx, "hud_style", "ring");
        let display_mode = ctx_str(ctx, "display_mode", "remaining_percent");
        let usage_basis = ctx_str(ctx, "usage_basis", "subscription");
        let subscription_preset = ctx_str(ctx, "subscription_preset", "claude_pro");
        let quota_window = ctx_str(ctx, "quota_window", "5h");
        let custom_quota_limit =
            ctx_i64(ctx, "custom_quota_limit", 5_000_000).clamp(10_000, 500_000_000);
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

        let mut display_rows = vec![
            UiRow::Picker {
                id: "hud_style".into(),
                label: t(loc, "HUD Shape", &[("th", "รูปแบบ HUD")]).into(),
                value: hud_style.into(),
                segmented: true,
                options: vec![
                    UiPickerOption::with_icon(
                        "ring",
                        t(loc, "Ring", &[("th", "ทรงกลม")]),
                        "circle.circle",
                    ),
                    UiPickerOption::with_icon(
                        "notch_box",
                        t(loc, "Notch Box", &[("th", "กล่องมน")]),
                        "rectangle.inset.filled",
                    ),
                ],
            },
            UiRow::Picker {
                id: "display_mode".into(),
                label: t(loc, "Primary Value", &[("th", "ค่าที่แสดงหลัก")]).into(),
                value: display_mode.into(),
                segmented: true,
                options: vec![
                    UiPickerOption::new("remaining_percent", t(loc, "% Left", &[("th", "% คงเหลือ")])),
                    UiPickerOption::new("remaining_tokens", t(loc, "Tokens Left", &[("th", "โทเคนคงเหลือ")])),
                    UiPickerOption::new("active_burn", t(loc, "Active Burn", &[("th", "ที่ใช้รอบนี้")])),
                ],
            },
            UiRow::Picker {
                id: "usage_basis".into(),
                label: t(loc, "Quota Basis", &[("th", "ฐานการคำนวณ")]).into(),
                value: usage_basis.into(),
                segmented: true,
                options: vec![
                    UiPickerOption::new("subscription", t(loc, "Left Usage", &[("th", "โควต้าคงเหลือ")])),
                    UiPickerOption::new("context", t(loc, "Context Window", &[("th", "คอนเท็กซ์ต่อรอบ")])),
                ],
            },
        ];

        if usage_basis == "subscription" {
            let mut preset_options: Vec<UiPickerOption> = SUBSCRIPTION_PRESETS
                .iter()
                .map(|(id, label, _)| UiPickerOption::new(*id, *label))
                .collect();
            preset_options.push(UiPickerOption::new(
                "custom",
                t(loc, "Custom Limit", &[("th", "กำหนดเอง")]),
            ));

            display_rows.push(UiRow::Picker {
                id: "subscription_preset".into(),
                label: t(loc, "Subscription Plan", &[("th", "แพ็กเกจ")]).into(),
                value: subscription_preset.into(),
                segmented: false,
                options: preset_options,
            });
            display_rows.push(UiRow::Picker {
                id: "quota_window".into(),
                label: t(loc, "Usage Window", &[("th", "กรอบเวลา")].as_slice()).into(),
                value: quota_window.into(),
                segmented: true,
                options: vec![
                    UiPickerOption::new("5h", t(loc, "5 Hours", &[("th", "5 ชม.")])),
                    UiPickerOption::new("7d", t(loc, "7 Days", &[("th", "7 วัน")])),
                ],
            });
            if subscription_preset == "custom" {
                display_rows.push(UiRow::IntField {
                    id: "custom_quota_limit".into(),
                    label: t(loc, "Custom Quota (tokens)", &[("th", "โควต้ากำหนดเอง (โทเคน)")]).into(),
                    value: custom_quota_limit,
                    default_value: 5_000_000,
                    min: 10_000,
                    max: 500_000_000,
                });
            }
        } else {
            display_rows.push(UiRow::IntField {
                id: "default_token_limit".into(),
                label: t(loc, "Default Limit (tokens)", &[("th", "ขีดจำกัดเริ่มต้น (โทเคน)")]).into(),
                value: default_limit,
                default_value: 200_000,
                min: 1_000,
                max: 10_000_000,
            });
        }

        display_rows.push(UiRow::DoubleField {
            id: "auto_hide_secs".into(),
            label: t(loc, "Auto-hide after (sec)", &[("th", "ซ่อนอัตโนมัติ (วินาที)")]).into(),
            value: auto_hide_secs,
            default_value: 8.0,
            min: 2.0,
        });
        display_rows.push(UiRow::ActionBar {
            leading: vec![UiActionButton {
                id: "test_pulse".into(),
                label: t(loc, "Test HUD", &[("th", "ทดสอบ HUD")]).into(),
                disabled: false,
            }],
            trailing: vec![UiActionButton {
                id: "reset_position".into(),
                label: t(loc, "Reset Position", &[("th", "รีเซ็ตตำแหน่ง")]).into(),
                disabled: false,
            }],
        });

        UiPage {
            title: t(loc, "Agent Token Ring", &[("th", "วงแหวนโทเคน Agent")]).into(),
            subtitle: t(
                loc,
                "Pops up a draggable Ring or Notch Box only while an AI agent is actively burning tokens, then auto-hides to free memory.",
                &[("th", "เด้งวงแหวนหรือกล่องมนใต้ Notch เฉพาะตอน Agent กำลังใช้โทเคน ลากวางได้ และซ่อนตัวเองเพื่อคืนแรมเมื่อหยุดนิ่ง")],
            )
            .into(),
            system_image: "gauge.with.dots.needle.67percent".into(),
            tint: "purple".into(),
            help_text: t(
                loc,
                "Choose Ring (top-right) or Notch Box (floats below the Notch and expands on hover). Drag either style anywhere to remember its position. External scripts can also write {\"source\":\"agent\",\"used\":48000,\"limit\":200000} or {\"source\":\"agent\",\"remaining_percent\":72} to ~/.cache/maitils/agent-meter.json.",
                &[("th", "เลือกได้ทั้งทรงกลม (มุมขวาบน) และกล่องมนใต้ Notch (ชี้เมาส์เพื่อกางรายละเอียด) ลากย้ายตำแหน่งได้ทั้งคู่ สคริปต์ภายนอกสามารถเขียน {\"source\":\"agent\",\"remaining_percent\":72} ลง ~/.cache/maitils/agent-meter.json เพื่ออัปเดตสดได้")],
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
                    rows: display_rows,
                },
                UiSection {
                    title: Some(t(loc, "Sources", &[("th", "แหล่งข้อมูล")]).into()),
                    info_text: Some(
                        t(
                            loc,
                            "Hover the magnifying glass icon to inspect a path, or click it to open in Finder. Disabled sources stop watching immediately.",
                            &[("th", "ชี้ที่ไอคอนแว่นขยายเพื่อดู path หรือกดเพื่อเปิดใน Finder แหล่งที่ปิดจะหยุดอ่านทันที")],
                        )
                        .into(),
                    ),
                    rows: vec![
                        UiRow::Toggle {
                            id: "watch_generic_feed".into(),
                            label: t(loc, "Generic JSON Feed", &[("th", "ไฟล์ JSON กลาง")]).into(),
                            value: watch_feed,
                            info_text: None,
                            path_preview: Some(feed_path.into()),
                        },
                        UiRow::Toggle {
                            id: "watch_antigravity_logs".into(),
                            label: t(loc, "Antigravity local logs", &[("th", "ล็อก Antigravity")]).into(),
                            value: watch_antigravity,
                            info_text: None,
                            path_preview: Some("~/.gemini/antigravity/brain".into()),
                        },
                        UiRow::Toggle {
                            id: "watch_claude_logs".into(),
                            label: t(loc, "Claude Code local logs", &[("th", "ล็อก Claude Code")]).into(),
                            value: watch_claude,
                            info_text: None,
                            path_preview: Some("~/.claude/projects".into()),
                        },
                        UiRow::Toggle {
                            id: "watch_codex_logs".into(),
                            label: t(loc, "Codex local logs", &[("th", "ล็อก Codex")]).into(),
                            value: watch_codex,
                            info_text: None,
                            path_preview: Some("~/.codex/sessions".into()),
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
            UiEvent::SetString { id, value }
                if matches!(
                    id.as_str(),
                    "display_mode"
                        | "hud_style"
                        | "usage_basis"
                        | "subscription_preset"
                        | "quota_window"
                ) =>
            {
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
            UiEvent::SetInt { id, value } if id == "custom_quota_limit" => {
                PluginActionResponse::single(HostEffect::SetField {
                    key: id,
                    value: json!(value.clamp(10_000, 500_000_000)),
                })
            }
            UiEvent::SetDouble { id, value } if id == "auto_hide_secs" => {
                PluginActionResponse::single(HostEffect::SetField {
                    key: id,
                    value: json!(value.clamp(2.0, 60.0)),
                })
            }
            UiEvent::SavePosition { x, y } => {
                let is_notch = ctx_str(ctx, "hud_style", "ring") == "notch_box";
                let (kx, ky) = if is_notch {
                    ("notch_pos_x", "notch_pos_y")
                } else {
                    ("pos_x", "pos_y")
                };
                PluginActionResponse {
                    effects: vec![
                        HostEffect::SetField {
                            key: kx.into(),
                            value: json!(x),
                        },
                        HostEffect::SetField {
                            key: ky.into(),
                            value: json!(y),
                        },
                    ],
                }
            }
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
                    let (effective_limit, _) = resolve_limit_and_subtitle(ctx, 0);
                    let used = (effective_limit as f64 * 0.32).round() as u64;
                    let delta = (effective_limit as f64 * 0.021).round() as u64;
                    let ring = build_ring(ctx, "claude", used, 0, delta);
                    PluginActionResponse {
                        effects: vec![
                            HostEffect::SetField {
                                key: "last_activity".into(),
                                value: json!(format!("claude (+{} · {})", format_tokens(delta), ring.center_text)),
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
                        HostEffect::SetField {
                            key: "notch_pos_x".into(),
                            value: Value::Null,
                        },
                        HostEffect::SetField {
                            key: "notch_pos_y".into(),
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
            &json!({ "display_mode": "remaining_percent", "usage_basis": "context" }),
            "claude",
            60_000,
            200_000,
            4_200,
        );
        assert_eq!(pct_ring.center_text, "70%");
        assert_eq!(pct_ring.tint, "green");
        assert_eq!(pct_ring.style, "ring");
        assert_eq!(pct_ring.title.as_deref(), Some("Claude"));

        let tok_ring = build_ring(
            &json!({ "display_mode": "remaining_tokens", "usage_basis": "context" }),
            "codex",
            175_000,
            200_000,
            1_000,
        );
        assert_eq!(tok_ring.center_text, "25k");
        assert_eq!(tok_ring.tint, "red");

        let burn_ring = build_ring(
            &json!({ "display_mode": "active_burn", "usage_basis": "context" }),
            "agent",
            140_000,
            200_000,
            4_200,
        );
        assert_eq!(burn_ring.center_text, "+4.2k");
        assert_eq!(burn_ring.tint, "orange");
    }

    #[test]
    fn supports_subscription_presets_window_scaling_and_custom_limits() {
        let pro_5h = build_ring(
            &json!({
                "hud_style": "notch_box",
                "usage_basis": "subscription",
                "subscription_preset": "claude_pro",
                "quota_window": "5h"
            }),
            "claude",
            1_000_000,
            0,
            12_000,
        );
        assert_eq!(pro_5h.style, "notch_box");
        assert_eq!(pro_5h.center_text, "80%");
        assert_eq!(pro_5h.subtitle.as_deref(), Some("Claude Pro · 5h"));
        assert_eq!(pro_5h.usage_text.as_deref(), Some("1.0M / 5.0M"));
        assert_eq!(pro_5h.delta_text.as_deref(), Some("+12k"));

        let ultra_7d = build_ring(
            &json!({
                "usage_basis": "subscription",
                "subscription_preset": "google_ai_ultra",
                "quota_window": "7d"
            }),
            "antigravity (gemini)",
            35_000_000,
            0,
            50_000,
        );
        assert_eq!(ultra_7d.title.as_deref(), Some("Antigravity"));
        assert_eq!(ultra_7d.center_text, "90%");
        assert_eq!(ultra_7d.subtitle.as_deref(), Some("Google AI Ultra (Antigravity) · 7d"));

        let custom = build_ring(
            &json!({
                "usage_basis": "subscription",
                "subscription_preset": "custom",
                "custom_quota_limit": 2_000_000,
                "quota_window": "5h"
            }),
            "codex",
            500_000,
            0,
            1_000,
        );
        assert_eq!(custom.center_text, "75%");
        assert_eq!(custom.subtitle.as_deref(), Some("Custom · 5h"));
    }

    #[test]
    fn renders_icon_picker_path_previews_and_separate_positions() {
        let page = AgentMeterPlugin::render_ui(&json!({ "locale": "th" }));
        assert_eq!(page.title, "วงแหวนโทเคน Agent");

        // Icon picker for hud_style
        let has_icon_picker = page.sections[1].rows.iter().any(|r| match r {
            UiRow::Picker { id, options, .. } if id == "hud_style" => {
                options.len() == 2
                    && options[0].system_image.as_deref() == Some("circle.circle")
                    && options[1].system_image.as_deref() == Some("rectangle.inset.filled")
            }
            _ => false,
        });
        assert!(has_icon_picker);

        // All 4 Sources expose path_preview for magnifying-glass hover/click
        let preview_count = page.sections[2]
            .rows
            .iter()
            .filter(|r| matches!(r, UiRow::Toggle { path_preview: Some(_), .. }))
            .count();
        assert_eq!(preview_count, 4);

        let saved_notch = AgentMeterPlugin::handle_event(
            &json!({ "hud_style": "notch_box" }),
            UiEvent::SavePosition { x: 600.0, y: 800.0 },
        );
        assert!(saved_notch.effects.iter().any(|e| matches!(
            e,
            HostEffect::SetField { key, value } if key == "notch_pos_x" && value == &json!(600.0)
        )));

        let reset = AgentMeterPlugin::handle_event(
            &json!({ "pos_x": 1100.0, "notch_pos_x": 600.0 }),
            UiEvent::TriggerAction {
                id: "reset_position".into(),
            },
        );
        assert_eq!(reset.effects.len(), 4);

        let pulse = AgentMeterPlugin::handle_event(
            &json!({ "display_mode": "remaining_percent", "hud_style": "notch_box" }),
            UiEvent::TriggerAction {
                id: "test_pulse".into(),
            },
        );
        assert!(pulse.effects.iter().any(|e| matches!(
            e,
            HostEffect::ShowFloatingRing { ring } if ring.center_text == "68%" && ring.style == "notch_box"
        )));
    }
}
