//! Pure-Rust `Agent Noti` plugin with EN/TH localization.
//!
//! Combines the active token usage HUD (draggable Ring or hover-expandable Notch Box)
//! with Liquid Glass + optional sound completion/approval/error pings for local AI agents
//! (Antigravity, Claude Code, Codex, and generic JSON feed/hooks).

use std::collections::BTreeMap;

use maitils_plugin_sdk::{
    export_maitils_plugin, platform_library_filename, resolve_locale, t,
    AutomationActionContribution, AutomationParamKind, AutomationParamSpec, ConditionContribution,
    ConditionValueKind, HostEffect, LocalizedOption, MaitilsPlugin, OverrideRestoreMode,
    PluginActionResponse, PluginManifest, PluginPermission, ServiceContribution, ServiceRole,
    TriggerContribution, UiActionButton, UiEvent, UiFloatingRing, UiPage, UiPickerOption, UiRow,
    UiSection, UiToast, WorkspaceOverrideContribution, PLUGIN_API_VERSION,
};
use serde_json::{json, Value};

/// Pure-Rust implementation of the `Agent Noti` Maitils plugin.
pub struct AgentNotiPlugin;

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

/// Built-in macOS system sounds selectable via `NSSound(named:)`.
const SOUND_OPTIONS: &[&str] = &["Glass", "Ping", "Tink", "Pop", "Hero", "Basso"];

/// Shell one-liner hook snippet users can copy into Claude Code hooks or custom scripts.
const HOOK_SNIPPET: &str = r#"mkdir -p ~/.cache/maitils && printf '{"source":"claude","state":"done","title":"Claude Code finished"}\n' > ~/.cache/maitils/agent-noti.json"#;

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

/// Normalizes a raw watcher source label into a compact title for HUD headers and pings.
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

/// Normalizes signal state strings into `"done"`, `"approval"`, or `"error"`.
fn normalize_signal_state(raw: &str) -> Option<&'static str> {
    match raw.trim().to_ascii_lowercase().as_str() {
        "done" | "complete" | "completed" | "finished" | "stop" => Some("done"),
        "approval" | "waiting" | "input" | "question" | "permission" | "needs_input" => {
            Some("approval")
        }
        "error" | "failed" | "aborted" => Some("error"),
        _ => None,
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

    // Allow explicit override limits from agent-noti.json (e.g. percentage payloads).
    if passed_limit > 0 {
        let preset_name = SUBSCRIPTION_PRESETS
            .iter()
            .find(|(id, _, _)| *id == preset_id)
            .map(|(_, label, _)| *label)
            .unwrap_or("Custom");
        return (passed_limit, format!("{preset_name} · {window_label}"));
    }

    if preset_id == "custom" {
        let custom =
            ctx_i64(ctx, "custom_quota_limit", 5_000_000).clamp(10_000, 500_000_000) as u64;
        return (custom, format!("Custom · {window_label}"));
    }

    let (label, base_limit) = SUBSCRIPTION_PRESETS
        .iter()
        .find(|(id, _, _)| *id == preset_id)
        .map(|(_, label, base)| (*label, *base))
        .unwrap_or(("Claude Pro", 5_000_000));
    (
        base_limit.saturating_mul(window_scale),
        format!("{label} · {window_label}"),
    )
}

/// Builds a TOML-safe key storing the last seen remaining percentage per source, basis, and window.
fn meter_prev_pct_key(ctx: &Value, source: &str) -> String {
    let source_slug = compact_source_title(source)
        .chars()
        .map(|ch| {
            if ch.is_ascii_alphanumeric() {
                ch.to_ascii_lowercase()
            } else {
                '_'
            }
        })
        .collect::<String>();
    let basis = ctx_str(ctx, "usage_basis", "subscription");
    let window = if basis == "context" {
        "ctx"
    } else if ctx_str(ctx, "quota_window", "5h") == "7d" {
        "7d"
    } else {
        "5h"
    };
    format!("meter_prev_pct_{source_slug}_{basis}_{window}")
}

/// Decides whether a token usage update should pop up the floating Token Usage HUD.
///
/// - `active_burn` mode always shows on every update (unchanged).
/// - Left modes (`remaining_percent` / `remaining_tokens`) always alert below `10%`,
///   and alert when crossing an enabled milestone (`75%`, `50%`, `25%`).
fn should_show_meter_hud(ctx: &Value, prev_pct: Option<f64>, current_pct: f64) -> bool {
    if ctx_str(ctx, "display_mode", "remaining_percent") == "active_burn" {
        return true;
    }
    if current_pct < 10.0 {
        return true;
    }
    if let Some(prev) = prev_pct {
        let milestones = [
            (75.0, ctx_bool(ctx, "meter_alert_75", true)),
            (50.0, ctx_bool(ctx, "meter_alert_50", true)),
            (25.0, ctx_bool(ctx, "meter_alert_25", true)),
        ];
        if milestones
            .iter()
            .any(|(threshold, enabled)| *enabled && prev > *threshold && current_pct <= *threshold)
        {
            return true;
        }
    }
    false
}

fn build_ring(ctx: &Value, source: &str, used: u64, limit: u64, delta: u64) -> UiFloatingRing {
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
    let style = match ctx_str(ctx, "hud_style", "notch_box") {
        "ring" => "ring",
        _ => "notch_box",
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

fn build_ping_toast(
    ctx: &Value,
    source: &str,
    state: &str,
    custom_title: Option<&str>,
    subtitle: Option<&str>,
    target_app: Option<&str>,
) -> UiToast {
    let loc = resolve_locale(ctx);
    let label = compact_source_title(source);
    let (system_image, tint, default_title) = match state {
        "approval" => (
            "hand.raised.circle.fill",
            "orange",
            format!(
                "{label} {}",
                t(loc, "needs input", &[("th", "รอการยืนยัน")])
            ),
        ),
        "error" => (
            "exclamationmark.triangle.fill",
            "red",
            format!(
                "{label} {}",
                t(loc, "hit an error", &[("th", "เกิดข้อผิดพลาด")])
            ),
        ),
        _ => (
            "checkmark.circle.fill",
            "green",
            format!(
                "{label} {}",
                t(loc, "finished", &[("th", "ทำงานเสร็จแล้ว")])
            ),
        ),
    };
    let title = custom_title
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToOwned::to_owned)
        .unwrap_or(default_title);
    let clean_subtitle = subtitle
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToOwned::to_owned);
    let clean_focus_app = target_app
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToOwned::to_owned);
    let position = match ctx_str(ctx, "ping_hud_position", "notch") {
        "dock" => "dock",
        _ => "notch",
    };
    let duration_secs = ctx_f64(ctx, "ping_duration_secs", 4.0).clamp(1.5, 20.0);
    let sound_enabled = ctx_bool(ctx, "ping_sound_enabled", true);
    let sound_name = ctx_str(ctx, "ping_sound", "Glass");
    let sound = if sound_enabled && !sound_name.trim().is_empty() {
        Some(sound_name.to_string())
    } else {
        None
    };

    UiToast {
        title,
        subtitle: clean_subtitle,
        system_image: system_image.to_string(),
        tint: tint.to_string(),
        position: position.to_string(),
        duration_secs,
        sound,
        focus_app: clean_focus_app,
    }
}

fn dispatch_signal(
    ctx: &Value,
    source: &str,
    raw_state: &str,
    title: Option<&str>,
    subtitle: Option<&str>,
    target_app: Option<&str>,
    is_foreground: bool,
) -> PluginActionResponse {
    let Some(state) = normalize_signal_state(raw_state) else {
        return PluginActionResponse::none();
    };
    let event_enabled = match state {
        "done" => ctx_bool(ctx, "ping_on_done", true),
        "approval" => ctx_bool(ctx, "ping_on_approval", true),
        "error" => ctx_bool(ctx, "ping_on_error", true),
        _ => false,
    };
    if !event_enabled {
        return PluginActionResponse::none();
    }
    if ctx_bool(ctx, "ping_only_background", true) && is_foreground {
        return PluginActionResponse::none();
    }

    let hud_enabled = ctx_bool(ctx, "ping_hud_enabled", true);
    let sound_enabled = ctx_bool(ctx, "ping_sound_enabled", true);
    if !hud_enabled && !sound_enabled {
        return PluginActionResponse::none();
    }

    let toast = build_ping_toast(ctx, source, state, title, subtitle, target_app);
    let mut effects = vec![HostEffect::SetField {
        key: "last_ping".into(),
        value: json!(toast.title),
    }];

    if hud_enabled {
        effects.push((HostEffect::ShowToast { toast }).into());
    } else if sound_enabled {
        let sound_name = ctx_str(ctx, "ping_sound", "Glass").trim();
        if !sound_name.is_empty() {
            effects.push((HostEffect::PlaySound {
                name: sound_name.to_string(),
            }).into());
        }
    }

    PluginActionResponse::from_effects(effects)
}

impl MaitilsPlugin for AgentNotiPlugin {
    fn create(_host: maitils_plugin_sdk::HostHandle) -> Self {
        Self
    }

    fn manifest() -> PluginManifest {
        PluginManifest {
            id: "kuranne/agent-noti".into(),
            name: "Agent Noti".into(),
            category: "AI".into(),
            categories: vec!["AI".into(), "Developer".into()],
            version: env!("CARGO_PKG_VERSION").into(),
            plugin_api_version: PLUGIN_API_VERSION,
            summary: "Floating token usage HUD (Ring or Notch Box) and Liquid Glass + sound completion pings for local AI agents.".into(),
            system_image: "bell.badge.waveform".into(),
            tint: "purple".into(),
            library: platform_library_filename("maitils_plugin_agent_noti"),
            platforms: vec!["macos".into()],
            native_ui: Default::default(),
            permissions: vec![PluginPermission {
                id: "local_files".into(),
                title: "Local Session Logs & Feed".into(),
                reason: "Incrementally reads local Antigravity / Claude Code / Codex JSONL logs and ~/.cache/maitils/agent-noti.json (no API keys or network calls).".into(),
            }],
            app_extension: None,
            contracts: vec![
                maitils_plugin_sdk::ContractEntry::automation_trigger(TriggerContribution {
                    id: "kuranne/agent-noti.active".into(),
                    label: "Agent Active (Working)".into(),
                    labels: BTreeMap::from([("th".into(), "Agent เริ่มทำงาน".into())]),
                    group: "AI Agents (Agent Noti)".into(),
                    group_labels: BTreeMap::new(),
                    system_image: "bell.badge.waveform".into(),
                    supports_target: true,
                    target_placeholder: Some("Optional agent source (antigravity, claude, codex; blank = any)".into()),
                    target_placeholders: BTreeMap::from([("th".into(), "กรองตามชื่อ Agent (antigravity, claude, codex; ว่าง = ทุกตัว)".into())]),
                }),
                maitils_plugin_sdk::ContractEntry::automation_trigger(TriggerContribution {
                    id: "kuranne/agent-noti.completed".into(),
                    label: "Agent Completed".into(),
                    labels: BTreeMap::from([("th".into(), "Agent ทำงานเสร็จ".into())]),
                    group: "AI Agents (Agent Noti)".into(),
                    group_labels: BTreeMap::new(),
                    system_image: "bell.badge.waveform".into(),
                    supports_target: true,
                    target_placeholder: Some("Optional agent source (antigravity, claude, codex; blank = any)".into()),
                    target_placeholders: BTreeMap::from([("th".into(), "กรองตามชื่อ Agent (antigravity, claude, codex; ว่าง = ทุกตัว)".into())]),
                }),
                maitils_plugin_sdk::ContractEntry::automation_trigger(TriggerContribution {
                    id: "kuranne/agent-noti.needs_input".into(),
                    label: "Agent Needs Input / Approval".into(),
                    labels: BTreeMap::from([("th".into(), "Agent รอการยืนยัน / ถามคำถาม".into())]),
                    group: "AI Agents (Agent Noti)".into(),
                    group_labels: BTreeMap::new(),
                    system_image: "bell.badge.waveform".into(),
                    supports_target: true,
                    target_placeholder: Some("Optional agent source (antigravity, claude, codex; blank = any)".into()),
                    target_placeholders: BTreeMap::from([("th".into(), "กรองตามชื่อ Agent (antigravity, claude, codex; ว่าง = ทุกตัว)".into())]),
                }),
                maitils_plugin_sdk::ContractEntry::automation_trigger(TriggerContribution {
                    id: "kuranne/agent-noti.error".into(),
                    label: "Agent Error".into(),
                    labels: BTreeMap::from([("th".into(), "Agent เกิดข้อผิดพลาด".into())]),
                    group: "AI Agents (Agent Noti)".into(),
                    group_labels: BTreeMap::new(),
                    system_image: "bell.badge.waveform".into(),
                    supports_target: true,
                    target_placeholder: Some("Optional agent source (antigravity, claude, codex; blank = any)".into()),
                    target_placeholders: BTreeMap::from([("th".into(), "กรองตามชื่อ Agent (antigravity, claude, codex; ว่าง = ทุกตัว)".into())]),
                }),
                maitils_plugin_sdk::ContractEntry::automation_condition(ConditionContribution {
                id: "kuranne/agent-noti.state.active".into(),
                label: "Agent Active".into(),
                labels: BTreeMap::from([("th".into(), "Agent กำลังทำงาน".into())]),
                value_kind: ConditionValueKind::Bool,
                value_placeholder: None,
            }),
                maitils_plugin_sdk::ContractEntry::automation_action(AutomationActionContribution {
                    id: "kuranne/agent-noti.set_muted".into(),
                    action: "set_muted".into(),
                    label: "Set Sound Muted".into(),
                    labels: BTreeMap::from([("th".into(), "ปิด/เปิดเสียงแจ้งเตือน".into())]),
                    system_image: "speaker.slash".into(),
                    params: vec![AutomationParamSpec {
                        key: "muted".into(),
                        label: "Muted".into(),
                        labels: BTreeMap::from([("th".into(), "ปิดเสียง".into())]),
                        kind: AutomationParamKind::Bool,
                        required: true,
                        default_value: Some(json!(true)),
                        placeholder: None,
                        min: None,
                        max: None,
                        options: Vec::new(),
                        dynamic_source: None,
                    }],
                }),
                maitils_plugin_sdk::ContractEntry::automation_action(AutomationActionContribution {
                    id: "kuranne/agent-noti.set_hud_visible".into(),
                    action: "set_hud_visible".into(),
                    label: "Set HUD Visibility".into(),
                    labels: BTreeMap::from([("th".into(), "แสดง/ซ่อน HUD".into())]),
                    system_image: "eye.slash".into(),
                    params: vec![AutomationParamSpec {
                        key: "visible".into(),
                        label: "Visible".into(),
                        labels: BTreeMap::from([("th".into(), "แสดง HUD".into())]),
                        kind: AutomationParamKind::Bool,
                        required: true,
                        default_value: Some(json!(false)),
                        placeholder: None,
                        min: None,
                        max: None,
                        options: Vec::new(),
                        dynamic_source: None,
                    }],
                }),
                maitils_plugin_sdk::ContractEntry::automation_action(AutomationActionContribution {
                    id: "kuranne/agent-noti.send_ping".into(),
                    action: "send_ping".into(),
                    label: "Send Agent Ping".into(),
                    labels: BTreeMap::from([("th".into(), "ส่งการแจ้งเตือน Agent".into())]),
                    system_image: "bell.badge".into(),
                    params: vec![
                        AutomationParamSpec {
                            key: "title".into(),
                            label: "Title".into(),
                            labels: BTreeMap::from([("th".into(), "หัวข้อ".into())]),
                            kind: AutomationParamKind::Text,
                            required: true,
                            default_value: Some(json!("Agent")),
                            placeholder: Some("Agent".into()),
                            min: None,
                            max: None,
                            options: Vec::new(),
                            dynamic_source: None,
                        },
                        AutomationParamSpec {
                            key: "subtitle".into(),
                            label: "Subtitle".into(),
                            labels: BTreeMap::from([("th".into(), "ข้อความ".into())]),
                            kind: AutomationParamKind::Text,
                            required: false,
                            default_value: None,
                            placeholder: Some("Task finished".into()),
                            min: None,
                            max: None,
                            options: Vec::new(),
                            dynamic_source: None,
                        },
                        AutomationParamSpec {
                            key: "state".into(),
                            label: "State".into(),
                            labels: BTreeMap::from([("th".into(), "สถานะ".into())]),
                            kind: AutomationParamKind::Select,
                            required: true,
                            default_value: Some(json!("done")),
                            placeholder: None,
                            min: None,
                            max: None,
                            options: vec![
                                LocalizedOption::with_th("done", "Done", "เสร็จแล้ว"),
                                LocalizedOption::with_th("approval", "Approval", "รออนุมัติ"),
                                LocalizedOption::with_th("error", "Error", "ผิดพลาด"),
                            ],
                            dynamic_source: None,
                        },
                    ],
                }),
                maitils_plugin_sdk::ContractEntry::workspace_override(WorkspaceOverrideContribution {
                id: "kuranne/agent-noti.focus".into(),
                label: "Agent Noti".into(),
                labels: BTreeMap::new(),
                group: "Focus & Screen-Share".into(),
                group_labels: BTreeMap::from([("th".into(), "โฟกัสและแชร์หน้าจอ".into())]),
                restore_mode: OverrideRestoreMode::Temporary,
                default_value: "keep".into(),
                options: vec![
                    LocalizedOption::with_th("keep", "Keep", "คงเดิม"),
                    LocalizedOption::with_th("mute_sound", "Mute Sound", "ปิดเสียง"),
                    LocalizedOption::with_th("mute", "Mute & Hide HUD", "ปิดเสียง + ซ่อน HUD"),
                ],
                dynamic_source: None,
            }),
                maitils_plugin_sdk::ContractEntry::service("kuranne/agent-noti", ServiceContribution {
                capability: "power.keep_awake".into(),
                role: ServiceRole::Consumer,
                actions: vec!["acquire".into(), "release".into()],
            }),
            ],
        }
    }

    fn render_ui(&self, ctx: &Value) -> UiPage {
        let loc = resolve_locale(ctx);
        let enabled = ctx_bool(ctx, "enabled", false);

        // Meter HUD state
        let meter_hud_enabled = ctx_bool(ctx, "meter_hud_enabled", true);
        let hud_style = ctx_str(ctx, "hud_style", "notch_box");
        let display_mode = ctx_str(ctx, "display_mode", "remaining_percent");
        let usage_basis = ctx_str(ctx, "usage_basis", "subscription");
        let subscription_preset = ctx_str(ctx, "subscription_preset", "claude_pro");
        let quota_window = ctx_str(ctx, "quota_window", "5h");
        let custom_quota_limit =
            ctx_i64(ctx, "custom_quota_limit", 5_000_000).clamp(10_000, 500_000_000);
        let default_limit = ctx_i64(ctx, "default_token_limit", 200_000).clamp(1_000, 10_000_000);
        let auto_hide_secs = ctx_f64(ctx, "auto_hide_secs", 8.0).clamp(2.0, 60.0);

        // Ping notification state
        let ping_hud_enabled = ctx_bool(ctx, "ping_hud_enabled", true);
        let ping_hud_position = ctx_str(ctx, "ping_hud_position", "notch");
        let ping_duration_secs = ctx_f64(ctx, "ping_duration_secs", 4.0).clamp(1.5, 20.0);
        let ping_sound_enabled = ctx_bool(ctx, "ping_sound_enabled", true);
        let ping_sound = ctx_str(ctx, "ping_sound", "Glass");
        let ping_only_background = ctx_bool(ctx, "ping_only_background", true);
        let ping_on_done = ctx_bool(ctx, "ping_on_done", true);
        let ping_on_approval = ctx_bool(ctx, "ping_on_approval", true);
        let ping_on_error = ctx_bool(ctx, "ping_on_error", true);
        let ping_cooldown_secs = ctx_i64(ctx, "ping_cooldown_secs", 5).clamp(0, 120);

        // Power hold service integration (shown only when a power.keep_awake service provider is installed)
        let has_power_service = ctx_bool(ctx, "has_power_service", false);
        let keep_awake_while_active = ctx_bool(ctx, "keep_awake_while_active", false);
        let keep_awake_closed_lid = ctx_bool(ctx, "keep_awake_closed_lid", false);
        let keep_awake_idle_minutes = ctx_i64(ctx, "keep_awake_idle_minutes", 5).clamp(1, 60);
        let agent_keep_awake_status = ctx_str(ctx, "agent_keep_awake_status", "");
        let agent_keep_awake_warning = ctx_bool(ctx, "agent_keep_awake_warning", false);

        // Shared sources
        let watch_antigravity = ctx_bool(ctx, "watch_antigravity_logs", true);
        let watch_claude = ctx_bool(ctx, "watch_claude_logs", true);
        let watch_codex = ctx_bool(ctx, "watch_codex_logs", true);
        let watch_feed = ctx_bool(ctx, "watch_generic_feed", true);

        let last_activity = ctx_str(ctx, "last_activity", "");
        let last_ping = ctx_str(ctx, "last_ping", "");
        let workspace_mute_mode = ctx_str(ctx, "workspace_mute_mode", "none");
        let feed_path = ctx_str(ctx, "feed_path", "~/.cache/maitils/agent-noti.json");
        let config_path = ctx_str(ctx, "config_path", "");

        let activity_label = if last_activity.is_empty() {
            t(loc, "Idle", &[("th", "รอสัญญาณการใช้งาน")]).to_string()
        } else {
            last_activity.to_string()
        };
        let ping_label = if last_ping.is_empty() {
            t(loc, "None yet", &[("th", "ยังไม่มีการแจ้งเตือน")]).to_string()
        } else {
            last_ping.to_string()
        };

        let mut meter_rows = vec![UiRow::Toggle {
            id: "meter_hud_enabled".into(),
            label: t(loc, "Show Token HUD", &[("th", "แสดง HUD โทเคน")]).into(),
            value: meter_hud_enabled,
            info_text: None,
            path_preview: None,
        }];

        if meter_hud_enabled {
            meter_rows.push((UiRow::Picker {
                id: "hud_style".into(),
                label: t(loc, "HUD Shape", &[("th", "รูปแบบ HUD")]).into(),
                value: hud_style.into(),
                segmented: true,
                options: vec![
                    UiPickerOption::with_icon(
                        "notch_box",
                        t(loc, "Pill", &[("th", "วงรี")]),
                        "capsule.inset.filled",
                    ),
                    UiPickerOption::with_icon(
                        "ring",
                        t(loc, "Ring", &[("th", "ทรงกลม")]),
                        "circle.circle",
                    ),
                ],
            }).into());
            meter_rows.push((UiRow::Picker {
                id: "display_mode".into(),
                label: t(loc, "Primary Value", &[("th", "ค่าที่แสดงหลัก")]).into(),
                value: display_mode.into(),
                segmented: true,
                options: vec![
                    UiPickerOption::new("remaining_percent", t(loc, "% Left", &[("th", "% คงเหลือ")])),
                    UiPickerOption::new("remaining_tokens", t(loc, "Tokens Left", &[("th", "โทเคนคงเหลือ")])),
                    UiPickerOption::new("active_burn", t(loc, "Active Burn", &[("th", "ที่ใช้รอบนี้")])),
                ],
            }).into());
            meter_rows.push((UiRow::Picker {
                id: "usage_basis".into(),
                label: t(loc, "Quota Basis", &[("th", "ฐานการคำนวณ")]).into(),
                value: usage_basis.into(),
                segmented: true,
                options: vec![
                    UiPickerOption::new("subscription", t(loc, "Left Usage", &[("th", "โควต้าคงเหลือ")])),
                    UiPickerOption::new("context", t(loc, "Context Window", &[("th", "คอนเท็กซ์ต่อรอบ")])),
                ],
            }).into());

            if usage_basis == "subscription" {
                let mut preset_options: Vec<UiPickerOption> = SUBSCRIPTION_PRESETS
                    .iter()
                    .map(|(id, label, _)| UiPickerOption::new(*id, *label))
                    .collect();
                preset_options.push(UiPickerOption::new(
                    "custom",
                    t(loc, "Custom Limit", &[("th", "กำหนดเอง")]),
                ));

                meter_rows.push((UiRow::Picker {
                    id: "subscription_preset".into(),
                    label: t(loc, "Subscription Plan", &[("th", "แพ็กเกจ")]).into(),
                    value: subscription_preset.into(),
                    segmented: false,
                    options: preset_options,
                }).into());
                meter_rows.push((UiRow::Picker {
                    id: "quota_window".into(),
                    label: t(loc, "Usage Window", &[("th", "กรอบเวลา")]).into(),
                    value: quota_window.into(),
                    segmented: true,
                    options: vec![
                        UiPickerOption::new("5h", t(loc, "5 Hours", &[("th", "5 ชม.")])),
                        UiPickerOption::new("7d", t(loc, "7 Days", &[("th", "7 วัน")])),
                    ],
                }).into());
                if subscription_preset == "custom" {
                    meter_rows.push((UiRow::IntField {
                        id: "custom_quota_limit".into(),
                        label: t(loc, "Custom Quota (tokens)", &[("th", "โควต้ากำหนดเอง (โทเคน)")]).into(),
                        value: custom_quota_limit,
                        default_value: 5_000_000,
                        min: 10_000,
                        max: 500_000_000,
                    }).into());
                }
            } else {
                meter_rows.push((UiRow::IntField {
                    id: "default_token_limit".into(),
                    label: t(loc, "Default Limit (tokens)", &[("th", "ขีดจำกัดเริ่มต้น (โทเคน)")]).into(),
                    value: default_limit,
                    default_value: 200_000,
                    min: 1_000,
                    max: 10_000_000,
                }).into());
            }

            if display_mode != "active_burn" {
                let meter_alert_75 = ctx_bool(ctx, "meter_alert_75", true);
                let meter_alert_50 = ctx_bool(ctx, "meter_alert_50", true);
                let meter_alert_25 = ctx_bool(ctx, "meter_alert_25", true);
                meter_rows.push((UiRow::Toggle {
                    id: "meter_alert_75".into(),
                    label: t(loc, "Alert at 75% Left", &[("th", "แจ้งเตือนเมื่อเหลือ 75%")]).into(),
                    value: meter_alert_75,
                    info_text: Some(
                        t(
                            loc,
                            "Alerts below 10% remaining are always shown in all Left modes. Choose which milestone checkpoints (75%, 50%, 25%) also pop up the HUD.",
                            &[(
                                "th",
                                "เมื่อเหลือต่ำกว่า 10% จะแจ้งเตือนเสมอทุกโหมด สามารถเลือกเปิด/ปิดจุดแจ้งเตือนที่ 75%, 50% และ 25% ได้",
                            )],
                        )
                        .into(),
                    ),
                    path_preview: None,
                }).into());
                meter_rows.push((UiRow::Toggle {
                    id: "meter_alert_50".into(),
                    label: t(loc, "Alert at 50% Left", &[("th", "แจ้งเตือนเมื่อเหลือ 50%")]).into(),
                    value: meter_alert_50,
                    info_text: None,
                    path_preview: None,
                }).into());
                meter_rows.push((UiRow::Toggle {
                    id: "meter_alert_25".into(),
                    label: t(loc, "Alert at 25% Left", &[("th", "แจ้งเตือนเมื่อเหลือ 25%")]).into(),
                    value: meter_alert_25,
                    info_text: None,
                    path_preview: None,
                }).into());
            }

            meter_rows.push((UiRow::DoubleField {
                id: "auto_hide_secs".into(),
                label: t(loc, "Auto-hide after (sec)", &[("th", "ซ่อนอัตโนมัติ (วินาที)")]).into(),
                value: auto_hide_secs,
                default_value: 8.0,
                min: 2.0,
            }).into());
            meter_rows.push((UiRow::ActionBar {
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
            }).into());
        }

        let mut ping_rows = vec![UiRow::Toggle {
            id: "ping_hud_enabled".into(),
            label: t(loc, "Show Liquid Glass HUD", &[("th", "แสดงแจ้งเตือน Liquid Glass")]).into(),
            value: ping_hud_enabled,
            info_text: None,
            path_preview: None,
        }];

        if ping_hud_enabled {
            ping_rows.push((UiRow::Picker {
                id: "ping_hud_position".into(),
                label: t(loc, "HUD Position", &[("th", "ตำแหน่งแจ้งเตือน")]).into(),
                value: ping_hud_position.into(),
                segmented: true,
                options: vec![
                    UiPickerOption::with_icon(
                        "notch",
                        t(loc, "Notch", &[("th", "ใต้ Notch")]),
                        "rectangle.topthird.inset.filled",
                    ),
                    UiPickerOption::with_icon(
                        "dock",
                        t(loc, "Dock", &[("th", "เหนือ Dock")]),
                        "dock.rectangle",
                    ),
                ],
            }).into());
            ping_rows.push((UiRow::DoubleField {
                id: "ping_duration_secs".into(),
                label: t(loc, "Display Duration (sec)", &[("th", "ระยะเวลาแสดง (วินาที)")]).into(),
                value: ping_duration_secs,
                default_value: 4.0,
                min: 1.5,
            }).into());
        }

        ping_rows.push((UiRow::Toggle {
            id: "ping_sound_enabled".into(),
            label: t(loc, "Play Sound", &[("th", "เล่นเสียงแจ้งเตือน")]).into(),
            value: ping_sound_enabled,
            info_text: None,
            path_preview: None,
        }).into());

        if ping_sound_enabled {
            ping_rows.push((UiRow::Picker {
                id: "ping_sound".into(),
                label: t(loc, "Sound", &[("th", "เสียง")]).into(),
                value: ping_sound.into(),
                segmented: false,
                options: SOUND_OPTIONS
                    .iter()
                    .map(|name| UiPickerOption::new(*name, *name))
                    .collect(),
            }).into());
        }

        ping_rows.push((UiRow::Toggle {
            id: "ping_only_background".into(),
            label: t(loc, "Only when in background", &[("th", "แจ้งเฉพาะตอนอยู่แอปอื่น")]).into(),
            value: ping_only_background,
            info_text: Some(
                t(
                    loc,
                    "Learns the active app automatically when you send a prompt and suppresses alerts while that app is focused.",
                    &[("th", "จดจำแอปอัตโนมัติเมื่อคุณส่งข้อความ และข้ามการแจ้งเตือนขณะที่คุณยังใช้งานแอปนั้นอยู่")],
                )
                .into(),
            ),
            path_preview: None,
        }).into());
        ping_rows.push((UiRow::Toggle {
            id: "ping_on_done".into(),
            label: t(loc, "Task Completed", &[("th", "ทำงานเสร็จ")]).into(),
            value: ping_on_done,
            info_text: None,
            path_preview: None,
        }).into());
        ping_rows.push((UiRow::Toggle {
            id: "ping_on_approval".into(),
            label: t(loc, "Waiting for Input / Approval", &[("th", "รอการยืนยัน / ถามคำถาม")]).into(),
            value: ping_on_approval,
            info_text: None,
            path_preview: None,
        }).into());
        ping_rows.push((UiRow::Toggle {
            id: "ping_on_error".into(),
            label: t(loc, "Error", &[("th", "เกิดข้อผิดพลาด")]).into(),
            value: ping_on_error,
            info_text: None,
            path_preview: None,
        }).into());
        ping_rows.push((UiRow::IntField {
            id: "ping_cooldown_secs".into(),
            label: t(loc, "Cooldown (sec)", &[("th", "ระยะพักแจ้งซ้ำ (วินาที)")]).into(),
            value: ping_cooldown_secs,
            default_value: 5,
            min: 0,
            max: 120,
        }).into());
        ping_rows.push((UiRow::ActionBar {
            leading: vec![UiActionButton {
                id: "test_ping".into(),
                label: t(loc, "Test Ping", &[("th", "ทดสอบ Ping")]).into(),
                disabled: false,
            }],
            trailing: vec![UiActionButton {
                id: "copy_hook_snippet".into(),
                label: t(loc, "Copy Hook Snippet", &[("th", "คัดลอกคำสั่ง Hook")]).into(),
                disabled: false,
            }],
        }).into());

        UiPage {
            title: t(loc, "Agent Noti", &[("th", "Agent Noti")]).into(),
            subtitle: t(
                loc,
                "Shows a live Ring or Notch Box while agents consume tokens, and pings with a clickable Liquid Glass HUD or sound when they finish, wait, or error.",
                &[("th", "แสดงวงแหวนหรือกล่องมนใต้ Notch ขณะ Agent ใช้โทเคน และแจ้งเตือนด้วย Liquid Glass หรือเสียงเมื่อทำงานเสร็จ รอการยืนยัน หรือเกิดข้อผิดพลาด")],
            )
            .into(),
            system_image: "bell.badge.waveform".into(),
            tint: "purple".into(),
            help_text: t(
                loc,
                "Turn HUD or sound on/off independently. External scripts and hooks can write {\"source\":\"claude\",\"state\":\"done\",\"title\":\"Build passed\",\"app\":\"<bundle-id>\"} or token fields ({\"remaining_percent\":72}) to ~/.cache/maitils/agent-noti.json.",
                &[("th", "เปิด/ปิด Liquid Glass HUD และเสียงแยกกันได้ สคริปต์ภายนอกสามารถเขียน {\"source\":\"claude\",\"state\":\"done\",\"title\":\"Build passed\"} หรือ {\"remaining_percent\":72} ลง ~/.cache/maitils/agent-noti.json เพื่อแจ้งเตือนหรืออัปเดตโทเคนสดได้")],
            )
            .into(),
            enabled,
            sections: {
                let mut sections = vec![
                    UiSection {
                        title: Some(t(loc, "Status", &[("th", "สถานะ")]).into()),
                        info_text: None,
                        rows: {
                            let mut status_rows: Vec<maitils_plugin_sdk::UiNode> = vec![
                                UiRow::Status {
                                    label: t(loc, "Last Activity", &[("th", "การใช้งานล่าสุด")]).into(),
                                    value: activity_label,
                                    is_warning: false,
                                    monospace: false,
                                }.into(),
                                UiRow::Status {
                                    label: t(loc, "Last Ping", &[("th", "การแจ้งเตือนล่าสุด")]).into(),
                                    value: ping_label,
                                    is_warning: false,
                                    monospace: false,
                                }.into(),
                                UiRow::Status {
                                    label: t(loc, "JSON Feed", &[("th", "ไฟล์ JSON รับข้อมูล")]).into(),
                                    value: feed_path.into(),
                                    is_warning: false,
                                    monospace: true,
                                }.into(),
                            ];
                            if workspace_mute_mode == "mute" || workspace_mute_mode == "mute_sound" {
                                let label = if workspace_mute_mode == "mute" {
                                    t(
                                        loc,
                                        "HUD & Sound Muted by Workspace",
                                        &[("th", "ปิดเสียงและซ่อน HUD ชั่วคราวโดย Workspace")],
                                    )
                                } else {
                                    t(
                                        loc,
                                        "Sound Muted by Workspace",
                                        &[("th", "ปิดเสียงชั่วคราวโดย Workspace")],
                                    )
                                };
                                status_rows.push((UiRow::Status {
                                    label: t(loc, "Focus Override", &[("th", "โหมดโฟกัส (Workspace)")])
                                        .into(),
                                    value: label.into(),
                                    is_warning: true,
                                    monospace: false,
                                }).into());
                            }
                            status_rows
                        },
                    },
                    UiSection {
                        title: Some(t(loc, "Token Usage HUD", &[("th", "HUD โทเคน")]).into()),
                        info_text: None,
                        rows: meter_rows.into_iter().map(Into::into).collect(),
                    },
                    UiSection {
                        title: Some(t(loc, "Ping Notifications", &[("th", "การแจ้งเตือน Ping")]).into()),
                        info_text: None,
                        rows: ping_rows.into_iter().map(Into::into).collect(),
                    },
                ];
                if has_power_service {
                    let mut ka_rows = vec![UiRow::Toggle {
                        id: "keep_awake_while_active".into(),
                        label: t(
                            loc,
                            "Keep Mac Awake While Agent Active",
                            &[("th", "กันเครื่องหลับระหว่าง Agent ทำงาน")],
                        )
                        .into(),
                        value: keep_awake_while_active,
                        info_text: None,
                        path_preview: None,
                    }];
                    if keep_awake_while_active {
                        ka_rows.push((UiRow::Toggle {
                            id: "keep_awake_closed_lid".into(),
                            label: t(loc, "Allow Closed-Lid Mode", &[("th", "เปิดโหมดปิดฝาด้วย")])
                                .into(),
                            value: keep_awake_closed_lid,
                            info_text: Some(
                                t(
                                    loc,
                                    "Uses Keep Awake's Closed-Lid (pmset disablesleep) setting while an agent is active.",
                                    &[(
                                        "th",
                                        "ใช้โหมดปิดฝา (pmset disablesleep) ของ Keep Awake ระหว่างที่ Agent ทำงาน",
                                    )],
                                )
                                .into(),
                            ),
                            path_preview: None,
                        }).into());
                        ka_rows.push((UiRow::IntField {
                            id: "keep_awake_idle_minutes".into(),
                            label: t(
                                loc,
                                "Idle Release (min)",
                                &[("th", "ปล่อยหลังหยุดนิ่ง (นาที)")],
                            )
                            .into(),
                            value: keep_awake_idle_minutes,
                            default_value: 5,
                            min: 1,
                            max: 60,
                        }).into());
                        if !agent_keep_awake_status.is_empty() {
                            ka_rows.push((UiRow::Status {
                                label: t(loc, "Keep Awake Status", &[("th", "สถานะ Keep Awake")])
                                    .into(),
                                value: agent_keep_awake_status.into(),
                                is_warning: agent_keep_awake_warning,
                                monospace: false,
                            }).into());
                        }
                    }
                    sections.push(UiSection {
                        title: Some(
                            t(loc, "Keep Awake Integration", &[("th", "กันเครื่องหลับอัตโนมัติ")])
                                .into(),
                        ),
                        info_text: Some(
                            t(
                                loc,
                                "Automatically activates Keep Awake while an AI agent is consuming tokens, and releases it when the agent finishes, asks for input, errors, or goes idle. Never disables a manually enabled Keep Awake.",
                                &[(
                                    "th",
                                    "เปิด Keep Awake อัตโนมัติระหว่างที่ AI Agent กำลังทำงาน และปล่อยคืนเมื่อทำงานเสร็จ รอการยืนยัน เกิดข้อผิดพลาด หรือหยุดนิ่งครบเวลา โดยไม่ปิด Keep Awake ที่คุณเปิดเอง",
                                )],
                            )
                            .into(),
                        ),
                        rows: ka_rows.into_iter().map(Into::into).collect(),
                    });
                }
                sections.push(UiSection {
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
(UiRow::Toggle {
                            id: "watch_generic_feed".into(),
                            label: t(loc, "Generic JSON Feed", &[("th", "ไฟล์ JSON กลาง")]).into(),
                            value: watch_feed,
                            info_text: None,
                            path_preview: Some(feed_path.into()),
                        }).into(),
(UiRow::Toggle {
                            id: "watch_antigravity_logs".into(),
                            label: t(loc, "Antigravity local logs", &[("th", "ล็อก Antigravity")]).into(),
                            value: watch_antigravity,
                            info_text: None,
                            path_preview: Some("~/.gemini/antigravity/brain".into()),
                        }).into(),
(UiRow::Toggle {
                            id: "watch_claude_logs".into(),
                            label: t(loc, "Claude Code local logs", &[("th", "ล็อก Claude Code")]).into(),
                            value: watch_claude,
                            info_text: None,
                            path_preview: Some("~/.claude/projects".into()),
                        }).into(),
(UiRow::Toggle {
                            id: "watch_codex_logs".into(),
                            label: t(loc, "Codex local logs", &[("th", "ล็อก Codex")]).into(),
                            value: watch_codex,
                            info_text: None,
                            path_preview: Some("~/.codex/sessions".into()),
                        }).into(),
],
                });
                sections.push(UiSection {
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
                });
                sections
            },
        }
    }

    fn handle_event(&mut self, ctx: &Value, __envelope: maitils_plugin_sdk::UiEventEnvelope) -> PluginActionResponse {
        let Some(event) = __envelope.as_standard_event() else {
            return PluginActionResponse::none();
        };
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
(HostEffect::SetField {
                                key: "enabled".into(),
                                value: json!(false),
                            }).into(),
(HostEffect::HideFloatingRing).into(),
],
                    }
                }
            }
            UiEvent::SetBool { id, value } if id == "meter_hud_enabled" => {
                if value {
                    PluginActionResponse::single(HostEffect::SetField {
                        key: id,
                        value: json!(true),
                    })
                } else {
                    PluginActionResponse {
                        effects: vec![
(HostEffect::SetField {
                                key: id,
                                value: json!(false),
                            }).into(),
(HostEffect::HideFloatingRing).into(),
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
                        | "meter_alert_75"
                        | "meter_alert_50"
                        | "meter_alert_25"
                        | "ping_hud_enabled"
                        | "ping_sound_enabled"
                        | "ping_only_background"
                        | "ping_on_done"
                        | "ping_on_approval"
                        | "ping_on_error"
                        | "keep_awake_while_active"
                        | "keep_awake_closed_lid"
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
                        | "ping_hud_position"
                        | "ping_sound"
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
            UiEvent::SetInt { id, value } if id == "ping_cooldown_secs" => {
                PluginActionResponse::single(HostEffect::SetField {
                    key: id,
                    value: json!(value.clamp(0, 120)),
                })
            }
            UiEvent::SetInt { id, value } if id == "keep_awake_idle_minutes" => {
                PluginActionResponse::single(HostEffect::SetField {
                    key: id,
                    value: json!(value.clamp(1, 60)),
                })
            }
            UiEvent::SetDouble { id, value } if id == "auto_hide_secs" => {
                PluginActionResponse::single(HostEffect::SetField {
                    key: id,
                    value: json!(value.clamp(2.0, 60.0)),
                })
            }
            UiEvent::SetDouble { id, value } if id == "ping_duration_secs" => {
                PluginActionResponse::single(HostEffect::SetField {
                    key: id,
                    value: json!(value.clamp(1.5, 20.0)),
                })
            }
            UiEvent::SavePosition { x, y } => {
                let is_notch = ctx_str(ctx, "hud_style", "notch_box") == "notch_box";
                let (kx, ky) = if is_notch {
                    ("notch_pos_x", "notch_pos_y")
                } else {
                    ("pos_x", "pos_y")
                };
                PluginActionResponse {
                    effects: vec![
(HostEffect::SetField {
                            key: kx.into(),
                            value: json!(x),
                        }).into(),
(HostEffect::SetField {
                            key: ky.into(),
                            value: json!(y),
                        }).into(),
],
                }
            }
            UiEvent::MeterUpdate {
                source,
                used,
                limit,
                delta,
            } => {
                if !ctx_bool(ctx, "meter_hud_enabled", true) {
                    return PluginActionResponse::none();
                }
                let ring = build_ring(ctx, &source, used, limit, delta);
                let current_pct = (ring.progress * 100.0).clamp(0.0, 100.0);
                let prev_key = meter_prev_pct_key(ctx, &source);
                let prev_pct = ctx_opt_f64(ctx, &prev_key);
                let note = format!(
                    "{source} (+{} · {})",
                    format_tokens(delta),
                    ring.center_text
                );
                let mut effects = vec![
                    HostEffect::SetField {
                        key: "last_activity".into(),
                        value: json!(note),
                    },
                    HostEffect::SetField {
                        key: prev_key,
                        value: json!(current_pct),
                    },
                ];
                if should_show_meter_hud(ctx, prev_pct, current_pct) {
                    effects.push((HostEffect::ShowFloatingRing { ring }).into());
                }
                PluginActionResponse::from_effects(effects)
            }
            UiEvent::AgentSignal {
                source,
                state,
                title,
                subtitle,
                target_app,
                is_foreground,
            } => dispatch_signal(
                ctx,
                &source,
                &state,
                title.as_deref(),
                subtitle.as_deref(),
                target_app.as_deref(),
                is_foreground,
            ),
            UiEvent::TriggerAction { id } => match id.as_str() {
                "test_pulse" => {
                    let (effective_limit, _) = resolve_limit_and_subtitle(ctx, 0);
                    let used = (effective_limit as f64 * 0.32).round() as u64;
                    let delta = (effective_limit as f64 * 0.021).round() as u64;
                    let ring = build_ring(ctx, "claude", used, 0, delta);
                    PluginActionResponse {
                        effects: vec![
(HostEffect::SetField {
                                key: "last_activity".into(),
                                value: json!(format!(
                                    "claude (+{} · {})",
                                    format_tokens(delta),
                                    ring.center_text
                                )),
                            }).into(),
(HostEffect::ShowFloatingRing { ring }).into(),
],
                    }
                }
                "test_ping" => {
                    let loc = resolve_locale(ctx);
                    dispatch_signal(
                        ctx,
                        "claude",
                        "done",
                        None,
                        Some(t(
                            loc,
                            "Test notification from Agent Noti",
                            &[("th", "การแจ้งเตือนทดสอบจาก Agent Noti")],
                        )),
                        None,
                        false,
                    )
                }
                "copy_hook_snippet" => {
                    let loc = resolve_locale(ctx);
                    let position = match ctx_str(ctx, "ping_hud_position", "notch") {
                        "dock" => "dock",
                        _ => "notch",
                    };
                    PluginActionResponse {
                        effects: vec![
(HostEffect::CopyText {
                                text: HOOK_SNIPPET.to_string(),
                            }).into(),
(HostEffect::ShowToast {
                                toast: UiToast {
                                    title: t(
                                        loc,
                                        "Hook snippet copied",
                                        &[("th", "คัดลอกคำสั่ง Hook แล้ว")],
                                    )
                                    .to_string(),
                                    subtitle: Some("~/.cache/maitils/agent-noti.json".into()),
                                    system_image: "doc.on.clipboard".into(),
                                    tint: "purple".into(),
                                    position: position.to_string(),
                                    duration_secs: 2.2,
                                    sound: None,
                                    focus_app: None,
                                },
                            }).into(),
],
                    }
                }
                "reset_position" => PluginActionResponse {
                    effects: vec![
(HostEffect::SetField {
                            key: "pos_x".into(),
                            value: Value::Null,
                        }).into(),
(HostEffect::SetField {
                            key: "pos_y".into(),
                            value: Value::Null,
                        }).into(),
(HostEffect::SetField {
                            key: "notch_pos_x".into(),
                            value: Value::Null,
                        }).into(),
(HostEffect::SetField {
                            key: "notch_pos_y".into(),
                            value: Value::Null,
                        }).into(),
],
                },
                "reveal_config" | "open_config" => {
                    PluginActionResponse::single(HostEffect::CapabilityAction { action: id })
                }
                _ => PluginActionResponse::none(),
            },
            UiEvent::ResetDefaults => PluginActionResponse {
                effects: vec![
(HostEffect::HideFloatingRing).into(),
(HostEffect::ResetDefaults).into(),
],
            },
            _ => PluginActionResponse::none(),
        }
    }
}

export_maitils_plugin!(AgentNotiPlugin);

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
        assert_eq!(pct_ring.style, "notch_box");
        assert_eq!(pct_ring.title.as_deref(), Some("Claude"));

        let tok_ring = build_ring(
            &json!({ "hud_style": "ring", "display_mode": "remaining_tokens", "usage_basis": "context" }),
            "codex",
            175_000,
            200_000,
            1_000,
        );
        assert_eq!(tok_ring.center_text, "25k");
        assert_eq!(tok_ring.tint, "red");
        assert_eq!(tok_ring.style, "ring");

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
        assert_eq!(
            ultra_7d.subtitle.as_deref(),
            Some("Google AI Ultra (Antigravity) · 7d")
        );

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
    fn meter_hud_disabled_suppresses_ring_and_hides_on_toggle() {
        let suppressed = (AgentNotiPlugin).handle_event(&json!({ "meter_hud_enabled": false }), (UiEvent::MeterUpdate {
                source: "claude".into(),
                used: 100_000,
                limit: 500_000,
                delta: 1_000,
            }).to_envelope());
        assert!(suppressed.effects.is_empty());

        let hidden = (AgentNotiPlugin).handle_event(&json!({ "meter_hud_enabled": true }), (UiEvent::SetBool {
                id: "meter_hud_enabled".into(),
                value: false,
            }).to_envelope());
        assert!(hidden.effects.contains(&HostEffect::HideFloatingRing.into()));
    }

    #[test]
    fn dispatches_agent_signals_for_hud_sound_and_background_modes() {
        // Done with both HUD and sound enabled
        let both = (AgentNotiPlugin).handle_event(&json!({
                "ping_hud_enabled": true,
                "ping_hud_position": "dock",
                "ping_sound_enabled": true,
                "ping_sound": "Ping",
                "ping_only_background": true
            }), (UiEvent::AgentSignal {
                source: "claude".into(),
                state: "done".into(),
                title: None,
                subtitle: Some("6/6 checks".into()),
                target_app: Some("com.example.Terminal".into()),
                is_foreground: false,
            }).to_envelope());
        assert!(both.effects.iter().any(|e| matches!(
            e.as_standard_effect(),
            Some(HostEffect::ShowToast { toast })
                if toast.title == "Claude finished"
                && toast.tint == "green"
                && toast.position == "dock"
                && toast.sound.as_deref() == Some("Ping")
                && toast.focus_app.as_deref() == Some("com.example.Terminal")
        )));

        // Approval with HUD only (no sound)
        let hud_only = (AgentNotiPlugin).handle_event(&json!({
                "ping_hud_enabled": true,
                "ping_sound_enabled": false
            }), (UiEvent::AgentSignal {
                source: "antigravity".into(),
                state: "approval".into(),
                title: None,
                subtitle: None,
                target_app: None,
                is_foreground: false,
            }).to_envelope());
        assert!(hud_only.effects.iter().any(|e| matches!(
            e.as_standard_effect(),
            Some(HostEffect::ShowToast { toast })
                if toast.title == "Antigravity needs input"
                && toast.tint == "orange"
                && toast.sound.is_none()
        )));

        // Error with sound only (HUD disabled)
        let sound_only = (AgentNotiPlugin).handle_event(&json!({
                "ping_hud_enabled": false,
                "ping_sound_enabled": true,
                "ping_sound": "Basso"
            }), (UiEvent::AgentSignal {
                source: "codex".into(),
                state: "error".into(),
                title: None,
                subtitle: None,
                target_app: None,
                is_foreground: false,
            }).to_envelope());
        assert!(sound_only.effects.iter().any(|e| matches!(
            e.as_standard_effect(),
            Some(HostEffect::PlaySound { name }) if name == "Basso"
        )));
        assert!(!sound_only
            .effects
            .iter()
            .any(|e| e.kind == maitils_plugin_sdk::effect_kinds::SHOW_TOAST));

        // Both HUD and sound off -> suppressed
        let both_off = (AgentNotiPlugin).handle_event(&json!({
                "ping_hud_enabled": false,
                "ping_sound_enabled": false
            }), (UiEvent::AgentSignal {
                source: "claude".into(),
                state: "done".into(),
                title: None,
                subtitle: None,
                target_app: None,
                is_foreground: false,
            }).to_envelope());
        assert!(both_off.effects.is_empty());

        // Foreground app suppressed when ping_only_background is true
        let fg_suppressed = (AgentNotiPlugin).handle_event(&json!({ "ping_only_background": true }), (UiEvent::AgentSignal {
                source: "claude".into(),
                state: "done".into(),
                title: None,
                subtitle: None,
                target_app: Some("com.example.Terminal".into()),
                is_foreground: true,
            }).to_envelope());
        assert!(fg_suppressed.effects.is_empty());
    }

    #[test]
    fn renders_unified_sections_icon_pickers_and_hook_snippet() {
        let page = (AgentNotiPlugin).render_ui(&json!({ "locale": "th" }));
        assert_eq!(page.title, "Agent Noti");
        assert_eq!(page.sections.len(), 5);

        let has_hud_icon_picker = page.sections[1].rows.iter().any(|r| {
            r.kind == maitils_plugin_sdk::ui_kinds::PICKER
                && r.payload["id"] == "hud_style"
                && r.payload["options"].as_array().map(|opts| {
                    opts.len() == 2
                        && opts[0]["system_image"] == "capsule.inset.filled"
                        && opts[1]["system_image"] == "circle.circle"
                }) == Some(true)
        });
        assert!(has_hud_icon_picker);

        let has_ping_pos_picker = page.sections[2].rows.iter().any(|r| {
            r.kind == maitils_plugin_sdk::ui_kinds::PICKER
                && r.payload["id"] == "ping_hud_position"
                && r.payload["options"].as_array().map(|opts| {
                    opts.len() == 2
                        && opts[0]["system_image"] == "rectangle.topthird.inset.filled"
                        && opts[1]["system_image"] == "dock.rectangle"
                }) == Some(true)
        });
        assert!(has_ping_pos_picker);

        let preview_count = page.sections[3]
            .rows
            .iter()
            .filter(|r| {
                r.kind == maitils_plugin_sdk::ui_kinds::TOGGLE
                    && r.payload.get("path_preview").is_some_and(|v| !v.is_null())
            })
            .count();
        assert_eq!(preview_count, 4);

        let copied = (AgentNotiPlugin).handle_event(&json!({ "locale": "en", "ping_hud_position": "notch" }), (UiEvent::TriggerAction {
                id: "copy_hook_snippet".into(),
            }).to_envelope());
        assert!(copied.effects.iter().any(|e| matches!(
            e.as_standard_effect(),
            Some(HostEffect::CopyText { text }) if text.contains("agent-noti.json")
        )));
    }

    #[test]
    fn left_mode_alerts_on_milestones_and_always_below_ten_percent() {
        let base_ctx = json!({
            "meter_hud_enabled": true,
            "display_mode": "remaining_percent",
            "usage_basis": "context",
            "default_token_limit": 100_000,
            "meter_alert_75": true,
            "meter_alert_50": false,
            "meter_alert_25": true
        });
        let key = meter_prev_pct_key(&base_ctx, "claude");
        assert_eq!(key, "meter_prev_pct_claude_context_ctx");

        let shows_ring = |resp: &PluginActionResponse| {
            resp.effects
                .iter()
                .any(|e| e.kind == maitils_plugin_sdk::effect_kinds::SHOW_FLOATING_RING)
        };

        // Silent between milestones (82% -> 79%)
        let mut ctx = base_ctx.clone();
        ctx[&key] = json!(82.0);
        let r1 = (AgentNotiPlugin).handle_event(&ctx, (UiEvent::MeterUpdate {
                source: "claude".into(),
                used: 21_000,
                limit: 100_000,
                delta: 3_000,
            }).to_envelope());
        assert!(!shows_ring(&r1));

        // Crosses 75% -> shows HUD
        ctx[&key] = json!(79.0);
        let r2 = (AgentNotiPlugin).handle_event(&ctx, (UiEvent::MeterUpdate {
                source: "claude".into(),
                used: 25_000,
                limit: 100_000,
                delta: 4_000,
            }).to_envelope());
        assert!(shows_ring(&r2));

        // Silent right after crossing 75% (75% -> 72%)
        ctx[&key] = json!(75.0);
        let r3 = (AgentNotiPlugin).handle_event(&ctx, (UiEvent::MeterUpdate {
                source: "claude".into(),
                used: 28_000,
                limit: 100_000,
                delta: 3_000,
            }).to_envelope());
        assert!(!shows_ring(&r3));

        // Disabled 50% milestone -> silent
        ctx[&key] = json!(54.0);
        let r4 = (AgentNotiPlugin).handle_event(&ctx, (UiEvent::MeterUpdate {
                source: "claude".into(),
                used: 51_000,
                limit: 100_000,
                delta: 5_000,
            }).to_envelope());
        assert!(!shows_ring(&r4));

        // Crosses 25% -> shows HUD
        ctx[&key] = json!(28.0);
        let r5 = (AgentNotiPlugin).handle_event(&ctx, (UiEvent::MeterUpdate {
                source: "claude".into(),
                used: 76_000,
                limit: 100_000,
                delta: 4_000,
            }).to_envelope());
        assert!(shows_ring(&r5));

        // Re-armed after recovery above 75% -> crossing 75% shows again
        ctx[&key] = json!(80.0);
        let r_rearm = (AgentNotiPlugin).handle_event(&ctx, (UiEvent::MeterUpdate {
                source: "claude".into(),
                used: 26_000,
                limit: 100_000,
                delta: 1_000,
            }).to_envelope());
        assert!(shows_ring(&r_rearm));

        // Critical < 10% ALWAYS shows in remaining_tokens & subscription even when all milestones are off & no prev
        let crit_ctx = json!({
            "display_mode": "remaining_tokens",
            "usage_basis": "subscription",
            "subscription_preset": "claude_pro",
            "quota_window": "5h",
            "meter_alert_75": false,
            "meter_alert_50": false,
            "meter_alert_25": false
        });
        let r_crit = (AgentNotiPlugin).handle_event(&crit_ctx, (UiEvent::MeterUpdate {
                source: "claude".into(),
                used: 4_600_000,
                limit: 5_000_000,
                delta: 50_000,
            }).to_envelope());
        assert!(shows_ring(&r_crit));

        // Burn mode always shows and hides milestone toggles in render_ui
        let burn_ctx = json!({ "display_mode": "active_burn", "usage_basis": "context" });
        let r_burn = (AgentNotiPlugin).handle_event(&burn_ctx, (UiEvent::MeterUpdate {
                source: "claude".into(),
                used: 10_000,
                limit: 100_000,
                delta: 500,
            }).to_envelope());
        assert!(shows_ring(&r_burn));

        let burn_page = (AgentNotiPlugin).render_ui(&burn_ctx);
        let has_milestone_in_burn = burn_page.sections[1].rows.iter().any(|r| {
            r.kind == maitils_plugin_sdk::ui_kinds::TOGGLE
                && r.payload["id"].as_str().is_some_and(|s| s.starts_with("meter_alert_"))
        });
        assert!(!has_milestone_in_burn);

        let left_page = (AgentNotiPlugin).render_ui(&base_ctx);
        let left_milestone_count = left_page.sections[1]
            .rows
            .iter()
            .filter(|r| {
                r.kind == maitils_plugin_sdk::ui_kinds::TOGGLE
                    && r.payload["id"].as_str().is_some_and(|s| s.starts_with("meter_alert_"))
            })
            .count();
        assert_eq!(left_milestone_count, 3);
    }

    #[test]
    fn keep_awake_integration_controls_and_clamping() {
        let missing_page = (AgentNotiPlugin).render_ui(&json!({
            "has_power_service": false,
            "keep_awake_while_active": true
        }));
        assert!(missing_page
            .sections
            .iter()
            .all(|s| s.title.as_deref() != Some("Keep Awake Integration")));

        let off_page = (AgentNotiPlugin).render_ui(&json!({
            "has_power_service": true,
            "keep_awake_while_active": false
        }));
        let ka_section_off = off_page
            .sections
            .iter()
            .find(|s| s.title.as_deref() == Some("Keep Awake Integration"))
            .expect("Keep Awake Integration section");
        assert_eq!(ka_section_off.rows.len(), 1);

        let on_page = (AgentNotiPlugin).render_ui(&json!({
            "has_power_service": true,
            "keep_awake_while_active": true,
            "keep_awake_closed_lid": true,
            "keep_awake_idle_minutes": 10,
            "agent_keep_awake_status": "Holding Keep Awake (Closed-Lid)",
            "agent_keep_awake_warning": false
        }));
        let ka_section_on = on_page
            .sections
            .iter()
            .find(|s| s.title.as_deref() == Some("Keep Awake Integration"))
            .expect("Keep Awake Integration section");
        assert_eq!(ka_section_on.rows.len(), 4);

        let bool_resp = (AgentNotiPlugin).handle_event(&json!({}), (UiEvent::SetBool {
                id: "keep_awake_while_active".into(),
                value: true,
            }).to_envelope());
        assert_eq!(
            bool_resp.effects,
            vec![HostEffect::SetField {
                key: "keep_awake_while_active".into(),
                value: json!(true),
            }.into()]
        );

        let lid_resp = (AgentNotiPlugin).handle_event(&json!({}), (UiEvent::SetBool {
                id: "keep_awake_closed_lid".into(),
                value: true,
            }).to_envelope());
        assert_eq!(
            lid_resp.effects,
            vec![HostEffect::SetField {
                key: "keep_awake_closed_lid".into(),
                value: json!(true),
            }.into()]
        );

        let low = (AgentNotiPlugin).handle_event(&json!({}), (UiEvent::SetInt {
                id: "keep_awake_idle_minutes".into(),
                value: 0,
            }).to_envelope());
        assert_eq!(
            low.effects,
            vec![HostEffect::SetField {
                key: "keep_awake_idle_minutes".into(),
                value: json!(1),
            }.into()]
        );

        let high = (AgentNotiPlugin).handle_event(&json!({}), (UiEvent::SetInt {
                id: "keep_awake_idle_minutes".into(),
                value: 999,
            }).to_envelope());
        assert_eq!(
            high.effects,
            vec![HostEffect::SetField {
                key: "keep_awake_idle_minutes".into(),
                value: json!(60),
            }.into()]
        );
    }
}
