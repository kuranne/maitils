//! Pure-Rust `Window Layout` plugin (`kuranne/window-layout`, `v0.1.0`, ABI v5).
//!
//! Provides pure-Rust geometry math for snapping/tiling presets (halves, thirds,
//! two-thirds, quarters, center, maximize) with configurable gaps and screen padding,
//! repeated-press half cycling (`50% -> 66% -> 33%`), Display UUID fallback resolution,
//! quick-palette overlay construction, and Neutral `PluginBus` contracts for
//! `Automation`, `Workspace Flow`, and URL actions.

use std::collections::BTreeMap;

use maitils_plugin_sdk::{
    export_maitils_plugin, platform_library_filename, resolve_locale, t,
    AutomationActionContribution, AutomationParamKind, AutomationParamSpec, ConditionContribution,
    ConditionValueKind, ContractEntry, HostEffect, LocalizedOption, MaitilsPlugin,
    OverrideRestoreMode, PluginActionResponse, PluginManifest, PluginPermission,
    TriggerContribution, UiActionButton, UiEvent, UiEventEnvelope, UiOverlayItem, UiOverlayList,
    UiPage, UiRow, UiSection, UrlActionContribution, WorkspaceOverrideContribution,
    PLUGIN_API_VERSION,
};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

/// Pure-Rust implementation of the `Window Layout` Maitils plugin.
pub struct WindowLayoutPlugin;

/// Screen-relative normalized window frame (`0.0..=1.0`).
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct NormalizedRect {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

/// Top-left Accessibility coordinate pixel rectangle.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct PixelRect {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

/// Lightweight saved layout summary passed inside `ctx["layouts"]`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LayoutSummaryInfo {
    pub id: String,
    pub name: String,
    #[serde(default)]
    pub window_count: usize,
    #[serde(default)]
    pub auto_apply: bool,
    #[serde(default)]
    pub is_active: bool,
}

const SNAP_PRESET_OPTIONS: &[(&str, &str, &str)] = &[
    ("left_half", "Left Half", "ครึ่งซ้าย"),
    ("right_half", "Right Half", "ครึ่งขวา"),
    ("top_half", "Top Half", "ครึ่งบน"),
    ("bottom_half", "Bottom Half", "ครึ่งล่าง"),
    ("maximize", "Maximize", "เต็มหน้าจอ"),
    ("center", "Center", "กลางหน้าจอ"),
    ("first_third", "First Third", "หนึ่งในสาม (ซ้าย)"),
    ("center_third", "Center Third", "หนึ่งในสาม (กลาง)"),
    ("last_third", "Last Third", "หนึ่งในสาม (ขวา)"),
    ("left_two_thirds", "Left Two-Thirds", "สองในสาม (ซ้าย)"),
    ("right_two_thirds", "Right Two-Thirds", "สองในสาม (ขวา)"),
    ("top_left", "Top Left Quarter", "มุมซ้ายบน"),
    ("top_right", "Top Right Quarter", "มุมขวาบน"),
    ("bottom_left", "Bottom Left Quarter", "มุมซ้ายล่าง"),
    ("bottom_right", "Bottom Right Quarter", "มุมขวาล่าง"),
    ("next_display", "Next Display", "ย้ายไปจอถัดไป"),
    ("previous_display", "Previous Display", "ย้ายไปจอก่อนหน้า"),
    ("undo", "Undo Last Snap", "ย้อนกลับตำแหน่งเดิม"),
];

fn ctx_bool(ctx: &Value, key: &str, default: bool) -> bool {
    ctx.get(key).and_then(Value::as_bool).unwrap_or(default)
}

fn ctx_str<'a>(ctx: &'a Value, key: &str, default: &'a str) -> &'a str {
    ctx.get(key).and_then(Value::as_str).unwrap_or(default)
}

fn ctx_layouts(ctx: &Value) -> Vec<LayoutSummaryInfo> {
    ctx.get("layouts")
        .cloned()
        .and_then(|v| serde_json::from_value(v).ok())
        .unwrap_or_default()
}

/// Computes the target pixel frame for one of the 15 geometric snap presets.
///
/// `gap_px` (`0..=32`) controls spacing between adjacent tiled regions, and
/// `padding_px` (`0..=48`) controls outer inset from the display's visible frame.
pub fn compute_snap_rect(
    preset: &str,
    visible: PixelRect,
    gap_px: f64,
    padding_px: f64,
) -> Option<PixelRect> {
    if visible.width <= 0.0 || visible.height <= 0.0 {
        return None;
    }
    let gap = gap_px.clamp(0.0, 32.0);
    let pad = padding_px.clamp(0.0, 48.0);

    let area_x = visible.x + pad;
    let area_y = visible.y + pad;
    let area_w = (visible.width - 2.0 * pad).max(1.0);
    let area_h = (visible.height - 2.0 * pad).max(1.0);

    let half_w = ((area_w - gap) / 2.0).max(1.0);
    let half_h = ((area_h - gap) / 2.0).max(1.0);
    let third_w = ((area_w - 2.0 * gap) / 3.0).max(1.0);
    let two_thirds_w = (2.0 * third_w + gap).max(1.0);

    let rect = match preset {
        "left_half" => PixelRect {
            x: area_x,
            y: area_y,
            width: half_w,
            height: area_h,
        },
        "right_half" => PixelRect {
            x: area_x + half_w + gap,
            y: area_y,
            width: half_w,
            height: area_h,
        },
        "top_half" => PixelRect {
            x: area_x,
            y: area_y,
            width: area_w,
            height: half_h,
        },
        "bottom_half" => PixelRect {
            x: area_x,
            y: area_y + half_h + gap,
            width: area_w,
            height: half_h,
        },
        "maximize" => PixelRect {
            x: area_x,
            y: area_y,
            width: area_w,
            height: area_h,
        },
        "center" => {
            let cw = (area_w * 0.7).round().max(1.0);
            let ch = (area_h * 0.75).round().max(1.0);
            PixelRect {
                x: (area_x + (area_w - cw) / 2.0).round(),
                y: (area_y + (area_h - ch) / 2.0).round(),
                width: cw,
                height: ch,
            }
        }
        "first_third" => PixelRect {
            x: area_x,
            y: area_y,
            width: third_w,
            height: area_h,
        },
        "center_third" => PixelRect {
            x: area_x + third_w + gap,
            y: area_y,
            width: third_w,
            height: area_h,
        },
        "last_third" => PixelRect {
            x: area_x + 2.0 * (third_w + gap),
            y: area_y,
            width: third_w,
            height: area_h,
        },
        "left_two_thirds" => PixelRect {
            x: area_x,
            y: area_y,
            width: two_thirds_w,
            height: area_h,
        },
        "right_two_thirds" => PixelRect {
            x: area_x + third_w + gap,
            y: area_y,
            width: two_thirds_w,
            height: area_h,
        },
        "top_left" => PixelRect {
            x: area_x,
            y: area_y,
            width: half_w,
            height: half_h,
        },
        "top_right" => PixelRect {
            x: area_x + half_w + gap,
            y: area_y,
            width: half_w,
            height: half_h,
        },
        "bottom_left" => PixelRect {
            x: area_x,
            y: area_y + half_h + gap,
            width: half_w,
            height: half_h,
        },
        "bottom_right" => PixelRect {
            x: area_x + half_w + gap,
            y: area_y + half_h + gap,
            width: half_w,
            height: half_h,
        },
        _ => return None,
    };

    Some(PixelRect {
        x: rect.x.round(),
        y: rect.y.round(),
        width: rect.width.round(),
        height: rect.height.round(),
    })
}

fn rect_approx_eq(a: PixelRect, b: PixelRect, tol: f64) -> bool {
    (a.x - b.x).abs() <= tol
        && (a.y - b.y).abs() <= tol
        && (a.width - b.width).abs() <= tol
        && (a.height - b.height).abs() <= tol
}

/// Cycles `left_half` (`50% -> 66% -> 33%`) and `right_half` (`50% -> 66% -> 33%`)
/// when the user presses the same half-snap shortcut repeatedly.
pub fn next_cycled_preset(
    base_preset: &str,
    current: PixelRect,
    visible: PixelRect,
    gap_px: f64,
    padding_px: f64,
) -> &'static str {
    let cycle: &[&'static str] = match base_preset {
        "left_half" => &["left_half", "left_two_thirds", "first_third"],
        "right_half" => &["right_half", "right_two_thirds", "last_third"],
        other => {
            return match other {
                "top_half" => "top_half",
                "bottom_half" => "bottom_half",
                "maximize" => "maximize",
                "center" => "center",
                "first_third" => "first_third",
                "center_third" => "center_third",
                "last_third" => "last_third",
                "left_two_thirds" => "left_two_thirds",
                "right_two_thirds" => "right_two_thirds",
                "top_left" => "top_left",
                "top_right" => "top_right",
                "bottom_left" => "bottom_left",
                "bottom_right" => "bottom_right",
                "next_display" => "next_display",
                "previous_display" => "previous_display",
                "undo" => "undo",
                _ => "maximize",
            }
        }
    };

    for (idx, preset) in cycle.iter().enumerate() {
        if let Some(target) = compute_snap_rect(preset, visible, gap_px, padding_px) {
            if rect_approx_eq(current, target, 14.0) {
                return cycle[(idx + 1) % cycle.len()];
            }
        }
    }
    cycle[0]
}

/// Resolves the best matching display index: exact UUID first, then index fallback, then primary (`0`).
pub fn resolve_target_display(
    entry_uuid: &str,
    entry_index: usize,
    connected_uuids: &[String],
) -> Option<usize> {
    if connected_uuids.is_empty() {
        return None;
    }
    if !entry_uuid.is_empty() {
        if let Some(idx) = connected_uuids.iter().position(|u| u == entry_uuid) {
            return Some(idx);
        }
    }
    if entry_index < connected_uuids.len() {
        return Some(entry_index);
    }
    Some(0)
}

/// Evaluates a connected display count expression (`"2"`, `">=2"`, `"<=1"`, `">1"`, `"<3"`, `"==2"`).
pub fn matches_display_count_expr(count: usize, expr: &str) -> bool {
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

fn preset_icon(preset: &str) -> &'static str {
    match preset {
        "left_half" | "first_third" | "left_two_thirds" => "rectangle.lefthalf.filled",
        "right_half" | "last_third" | "right_two_thirds" => "rectangle.righthalf.filled",
        "top_half" => "rectangle.tophalf.filled",
        "bottom_half" => "rectangle.bottomhalf.filled",
        "maximize" => "arrow.up.left.and.arrow.down.right",
        "center" => "rectangle.center.inset.filled",
        "center_third" => "rectangle.split.3x1",
        "top_left" | "top_right" | "bottom_left" | "bottom_right" => "rectangle.split.2x2",
        "next_display" | "previous_display" => "display.2",
        "undo" => "arrow.uturn.backward",
        _ => "macwindow",
    }
}

fn build_palette_overlay(ctx: &Value) -> UiOverlayList {
    let loc = resolve_locale(ctx);
    let layouts = ctx_layouts(ctx);

    let mut items = Vec::with_capacity(layouts.len() + SNAP_PRESET_OPTIONS.len() + 2);

    for layout in &layouts {
        let badge = if layout.is_active && layout.auto_apply {
            Some(t(loc, "Active · Auto", &[("th", "ใช้อยู่ · อัตโนมัติ")]).into())
        } else if layout.is_active {
            Some(t(loc, "Active", &[("th", "ใช้อยู่")]).into())
        } else if layout.auto_apply {
            Some(t(loc, "Auto", &[("th", "อัตโนมัติ")]).into())
        } else {
            None
        };
        items.push(UiOverlayItem {
            id: format!("layout:{}", layout.id),
            title: layout.name.clone(),
            subtitle: Some(format!(
                "{} · {} {}",
                t(loc, "Saved Layout", &[("th", "เลย์เอาต์ที่บันทึก")]),
                layout.window_count,
                t(loc, "windows", &[("th", "หน้าต่าง")])
            )),
            badge,
            system_image: Some("macwindow.on.rectangle".into()),
        });
    }

    items.push(UiOverlayItem {
        id: "action:capture_current".into(),
        title: t(loc, "Capture Current Layout…", &[("th", "บันทึกเลย์เอาต์หน้าต่างปัจจุบัน…")]).into(),
        subtitle: Some(t(loc, "Quick Action", &[("th", "คำสั่งด่วน")]).into()),
        badge: None,
        system_image: Some("plus.rectangle.on.rectangle".into()),
    });

    for (key, en, th) in SNAP_PRESET_OPTIONS {
        items.push(UiOverlayItem {
            id: format!("snap:{key}"),
            title: t(loc, en, &[("th", th)]).into(),
            subtitle: Some(t(loc, "Snap Frontmost Window", &[("th", "จัดหน้าต่างปัจจุบัน")]).into()),
            badge: None,
            system_image: Some(preset_icon(key).into()),
        });
    }

    UiOverlayList {
        title: t(loc, "Window Layout", &[("th", "Window Layout")]).into(),
        placeholder: t(
            loc,
            "Search layouts, snap presets, or actions…",
            &[("th", "ค้นหาเลย์เอาต์ คำสั่งจัดหน้าต่าง…")],
        )
        .into(),
        items,
    }
}

impl MaitilsPlugin for WindowLayoutPlugin {
    fn create(_host: maitils_plugin_sdk::HostHandle) -> Self {
        Self
    }

    fn manifest() -> PluginManifest {
        let preset_options: Vec<LocalizedOption> = SNAP_PRESET_OPTIONS
            .iter()
            .map(|(k, en, th)| LocalizedOption::with_th(*k, *en, *th))
            .collect();

        PluginManifest {
            id: "kuranne/window-layout".into(),
            name: "Window Layout".into(),
            category: "Productivity".into(),
            categories: vec![
                "Productivity".into(),
                "Utilities".into(),
                "Automation".into(),
            ],
            version: env!("CARGO_PKG_VERSION").into(),
            plugin_api_version: PLUGIN_API_VERSION,
            summary: "Snap and tile windows with hotkeys or a quick palette, save multi-display window layouts keyed by Display UUID, and automate layouts with Workspace Flow and Automation.".into(),
            system_image: "macwindow.on.rectangle".into(),
            tint: "blue".into(),
            library: platform_library_filename("maitils_plugin_window_layout"),
            platforms: vec!["macos".into()],
            native_ui: Default::default(),
            permissions: vec![PluginPermission {
                id: "accessibility".into(),
                title: "Accessibility (Window Management)".into(),
                reason: "Reads and repositions application windows across displays using macOS Accessibility.".into(),
            }],
            app_extension: None,
            contracts: vec![
                // Triggers
                ContractEntry::automation_trigger(TriggerContribution {
                    id: "kuranne/window-layout.layout.applied".into(),
                    label: "Window Layout Applied".into(),
                    labels: BTreeMap::from([("th".into(), "ใช้เลย์เอาต์หน้าต่างแล้ว".into())]),
                    group: "Windows".into(),
                    group_labels: BTreeMap::from([("th".into(), "หน้าต่าง".into())]),
                    system_image: "macwindow.on.rectangle".into(),
                    supports_target: true,
                    target_placeholder: Some("Layout ID or name (blank = any)".into()),
                    target_placeholders: BTreeMap::from([(
                        "th".into(),
                        "ID หรือชื่อเลย์เอาต์ (เว้นว่าง = ทั้งหมด)".into(),
                    )]),
                }),
                ContractEntry::automation_trigger(TriggerContribution {
                    id: "kuranne/window-layout.display.changed".into(),
                    label: "Displays Changed".into(),
                    labels: BTreeMap::from([("th".into(), "จำนวน/การเชื่อมต่อจอเปลี่ยน".into())]),
                    group: "Windows".into(),
                    group_labels: BTreeMap::from([("th".into(), "หน้าต่าง".into())]),
                    system_image: "display.2".into(),
                    supports_target: true,
                    target_placeholder: Some("2, external, or builtin (blank = any)".into()),
                    target_placeholders: BTreeMap::from([(
                        "th".into(),
                        "2, external หรือ builtin (เว้นว่าง = ทั้งหมด)".into(),
                    )]),
                }),
                // Conditions
                ContractEntry::automation_condition(ConditionContribution {
                    id: "kuranne/window-layout.display.external_connected".into(),
                    label: "External Display Connected".into(),
                    labels: BTreeMap::from([("th".into(), "เชื่อมต่อจอนอกอยู่".into())]),
                    value_kind: ConditionValueKind::Bool,
                    value_placeholder: None,
                }),
                ContractEntry::automation_condition(ConditionContribution {
                    id: "kuranne/window-layout.display.count".into(),
                    label: "Connected Display Count".into(),
                    labels: BTreeMap::from([("th".into(), "จำนวนจอที่เชื่อมต่อ".into())]),
                    value_kind: ConditionValueKind::String,
                    value_placeholder: Some("2  or  >=2  or  <=1".into()),
                }),
                ContractEntry::automation_condition(ConditionContribution {
                    id: "kuranne/window-layout.layout.active".into(),
                    label: "Active Window Layout".into(),
                    labels: BTreeMap::from([("th".into(), "เลย์เอาต์หน้าต่างล่าสุด".into())]),
                    value_kind: ConditionValueKind::String,
                    value_placeholder: Some("Coding  or  coding".into()),
                }),
                // Automation Actions
                ContractEntry::automation_action(AutomationActionContribution {
                    id: "kuranne/window-layout.apply_layout".into(),
                    action: "apply_layout".into(),
                    label: "Apply Window Layout".into(),
                    labels: BTreeMap::from([("th".into(), "ใช้เลย์เอาต์หน้าต่าง".into())]),
                    system_image: "macwindow.on.rectangle".into(),
                    params: vec![AutomationParamSpec {
                        key: "layout".into(),
                        label: "Layout".into(),
                        labels: BTreeMap::from([("th".into(), "เลย์เอาต์".into())]),
                        kind: AutomationParamKind::DynamicSelect,
                        required: true,
                        default_value: None,
                        placeholder: None,
                        min: None,
                        max: None,
                        options: Vec::new(),
                        dynamic_source: Some("kuranne/window-layout.layouts".into()),
                    }],
                }),
                ContractEntry::automation_action(AutomationActionContribution {
                    id: "kuranne/window-layout.snap_frontmost".into(),
                    action: "snap_frontmost".into(),
                    label: "Snap Frontmost Window".into(),
                    labels: BTreeMap::from([("th".into(), "จัดตำแหน่งหน้าต่างปัจจุบัน".into())]),
                    system_image: "rectangle.lefthalf.filled".into(),
                    params: vec![AutomationParamSpec {
                        key: "preset".into(),
                        label: "Preset".into(),
                        labels: BTreeMap::from([("th".into(), "รูปแบบ".into())]),
                        kind: AutomationParamKind::Select,
                        required: true,
                        default_value: Some(json!("left_half")),
                        placeholder: None,
                        min: None,
                        max: None,
                        options: preset_options,
                        dynamic_source: None,
                    }],
                }),
                ContractEntry::automation_action(AutomationActionContribution {
                    id: "kuranne/window-layout.capture_layout".into(),
                    action: "capture_layout".into(),
                    label: "Capture Window Layout".into(),
                    labels: BTreeMap::from([("th".into(), "บันทึกเลย์เอาต์หน้าต่าง".into())]),
                    system_image: "plus.rectangle.on.rectangle".into(),
                    params: vec![AutomationParamSpec {
                        key: "name".into(),
                        label: "Layout Name".into(),
                        labels: BTreeMap::from([("th".into(), "ชื่อเลย์เอาต์".into())]),
                        kind: AutomationParamKind::Text,
                        required: true,
                        default_value: None,
                        placeholder: Some("Coding".into()),
                        min: None,
                        max: None,
                        options: Vec::new(),
                        dynamic_source: None,
                    }],
                }),
                ContractEntry::automation_action(AutomationActionContribution {
                    id: "kuranne/window-layout.open_palette".into(),
                    action: "open_palette".into(),
                    label: "Open Window Layout Palette".into(),
                    labels: BTreeMap::from([("th".into(), "เปิด Popup จัดหน้าต่าง".into())]),
                    system_image: "rectangle.stack".into(),
                    params: Vec::new(),
                }),
                // Workspace Flow Override
                ContractEntry::workspace_override(WorkspaceOverrideContribution {
                    id: "kuranne/window-layout.layout".into(),
                    label: "Window Layout".into(),
                    labels: BTreeMap::from([("th".into(), "เลย์เอาต์หน้าต่าง".into())]),
                    group: "Windows".into(),
                    group_labels: BTreeMap::from([("th".into(), "หน้าต่าง".into())]),
                    restore_mode: OverrideRestoreMode::SnapshotStack,
                    default_value: "keep".into(),
                    options: vec![LocalizedOption::with_th("keep", "Keep Current", "คงค่าเดิม")],
                    dynamic_source: Some("kuranne/window-layout.layouts".into()),
                }),
                // URL Actions
                ContractEntry::url_action(
                    "kuranne/window-layout",
                    UrlActionContribution {
                        action: "palette".into(),
                        label: "Open Window Layout Palette".into(),
                        labels: BTreeMap::from([("th".into(), "เปิด Popup จัดหน้าต่าง".into())]),
                        arg_placeholder: None,
                        example: "maitils://kuranne/window-layout/palette".into(),
                    },
                ),
                ContractEntry::url_action(
                    "kuranne/window-layout",
                    UrlActionContribution {
                        action: "snap".into(),
                        label: "Snap Frontmost Window".into(),
                        labels: BTreeMap::from([("th".into(), "จัดตำแหน่งหน้าต่างปัจจุบัน".into())]),
                        arg_placeholder: Some("left_half".into()),
                        example: "maitils://kuranne/window-layout/snap/left_half".into(),
                    },
                ),
                ContractEntry::url_action(
                    "kuranne/window-layout",
                    UrlActionContribution {
                        action: "apply".into(),
                        label: "Apply Saved Layout".into(),
                        labels: BTreeMap::from([("th".into(), "ใช้เลย์เอาต์ที่บันทึก".into())]),
                        arg_placeholder: Some("coding".into()),
                        example: "maitils://kuranne/window-layout/apply/coding".into(),
                    },
                ),
                ContractEntry::url_action(
                    "kuranne/window-layout",
                    UrlActionContribution {
                        action: "capture".into(),
                        label: "Capture Current Layout".into(),
                        labels: BTreeMap::from([("th".into(), "บันทึกเลย์เอาต์ปัจจุบัน".into())]),
                        arg_placeholder: Some("Coding".into()),
                        example: "maitils://kuranne/window-layout/capture/Coding".into(),
                    },
                ),
                ContractEntry::url_action(
                    "kuranne/window-layout",
                    UrlActionContribution {
                        action: "undo".into(),
                        label: "Undo Last Snap".into(),
                        labels: BTreeMap::from([("th".into(), "ย้อนกลับตำแหน่งเดิม".into())]),
                        arg_placeholder: None,
                        example: "maitils://kuranne/window-layout/undo".into(),
                    },
                ),
            ],
        }
    }

    fn render_ui(&self, ctx: &Value) -> UiPage {
        let loc = resolve_locale(ctx);
        let enabled = ctx_bool(ctx, "enabled", false);
        let has_ax = ctx_bool(ctx, "has_accessibility", false);
        let last_action = ctx_str(ctx, "last_action", "");
        let layouts = ctx_layouts(ctx);

        UiPage {
            title: t(loc, "Window Layout", &[("th", "Window Layout")]).into(),
            subtitle: t(
                loc,
                "Snap and tile windows with hotkeys, and restore saved multi-display layouts.",
                &[("th", "จัดตำแหน่งหน้าต่างด้วยคีย์ลัด และบันทึก/กู้เลย์เอาต์หลายหน้าจออัตโนมัติ")],
            )
            .into(),
            system_image: "macwindow.on.rectangle".into(),
            tint: "blue".into(),
            help_text: t(
                loc,
                "Press ⌥W to open the Window Layout Palette. Use ⌃⌥←/→/↑/↓ to snap halves (repeated Left/Right presses cycle 50% → 66% → 33%), ⌃⌥↩ to maximize, ⌃⌥C to center, ⌃⌥Z to undo, and ⌃⌥⌘←/→ to move between displays.",
                &[("th", "กด ⌥W เปิด Popup จัดหน้าต่าง ใช้ ⌃⌥←/→/↑/↓ จัดครึ่งจอ (กดซ้ำวน 50% → 66% → 33%) ⌃⌥↩ เต็มจอ ⌃⌥C กลางจอ ⌃⌥Z ย้อนกลับ และ ⌃⌥⌘←/→ ย้ายจอ")],
            )
            .into(),
            enabled,
            sections: vec![UiSection {
                title: Some(t(loc, "Status", &[("th", "สถานะ")]).into()),
                info_text: None,
                rows: vec![
                    UiRow::Status {
                        label: t(loc, "Accessibility", &[("th", "การช่วยการเข้าถึง")]).into(),
                        value: if has_ax {
                            t(loc, "Granted", &[("th", "อนุญาตแล้ว")]).into()
                        } else {
                            t(loc, "Required", &[("th", "จำเป็นต้องอนุญาต")]).into()
                        },
                        is_warning: !has_ax,
                        monospace: false,
                    }
                    .into(),
                    UiRow::Status {
                        label: t(loc, "Saved Layouts", &[("th", "เลย์เอาต์ที่บันทึก")]).into(),
                        value: layouts.len().to_string(),
                        is_warning: false,
                        monospace: false,
                    }
                    .into(),
                    UiRow::Status {
                        label: t(loc, "Last Action", &[("th", "การทำงานล่าสุด")]).into(),
                        value: if last_action.is_empty() {
                            t(loc, "Idle", &[("th", "พร้อมใช้งาน")]).into()
                        } else {
                            last_action.to_string()
                        },
                        is_warning: false,
                        monospace: false,
                    }
                    .into(),
                    UiRow::ActionBar {
                        leading: vec![UiActionButton {
                            id: "open_palette".into(),
                            label: t(loc, "Open Palette", &[("th", "เปิด Palette")]).into(),
                            disabled: !enabled,
                        }],
                        trailing: vec![],
                    }
                    .into(),
                ],
            }],
        }
    }

    fn handle_event(&mut self, ctx: &Value, envelope: UiEventEnvelope) -> PluginActionResponse {
        let Some(event) = envelope.as_standard_event() else {
            return PluginActionResponse::none();
        };
        match event {
            UiEvent::SetEnabled { value } => PluginActionResponse::single(HostEffect::SetField {
                key: "enabled".into(),
                value: json!(value),
            }),
            UiEvent::TriggerAction { id } => match id.as_str() {
                "open_palette" => PluginActionResponse::single(HostEffect::ShowOverlayList {
                    list: build_palette_overlay(ctx),
                }),
                "capture_current" | "undo_snap" | "reveal_config" | "open_config" => {
                    PluginActionResponse::single(HostEffect::CapabilityAction { action: id })
                }
                _ => PluginActionResponse::none(),
            },
            UiEvent::SelectOverlayItem { id } => {
                if id == "action:capture_current" {
                    PluginActionResponse::single(HostEffect::CapabilityAction {
                        action: "capture_current".into(),
                    })
                } else if let Some(layout_id) = id.strip_prefix("layout:") {
                    PluginActionResponse::single(HostEffect::CapabilityAction {
                        action: format!("apply_layout:{layout_id}"),
                    })
                } else if let Some(preset) = id.strip_prefix("snap:") {
                    PluginActionResponse::single(HostEffect::CapabilityAction {
                        action: format!("snap:{preset}"),
                    })
                } else {
                    PluginActionResponse::none()
                }
            }
            UiEvent::ResetDefaults => PluginActionResponse::single(HostEffect::ResetDefaults),
            _ => PluginActionResponse::none(),
        }
    }
}

export_maitils_plugin!(WindowLayoutPlugin);

#[cfg(test)]
mod tests {
    use super::*;
    use maitils_plugin_sdk::{parse_scoped_plugin_id, validate_contribution_id};

    const DISPLAY: PixelRect = PixelRect {
        x: 0.0,
        y: 25.0,
        width: 1440.0,
        height: 875.0,
    };

    #[test]
    fn manifest_contracts_are_valid_and_scoped() {
        let m = WindowLayoutPlugin::manifest();
        assert_eq!(m.plugin_api_version, PLUGIN_API_VERSION);
        assert!(parse_scoped_plugin_id(&m.id).is_ok());
        assert_eq!(m.version, "0.1.0");
        assert!(!m.contracts.is_empty());
        for entry in &m.contracts {
            assert!(
                validate_contribution_id(&m.id, &entry.id).is_ok(),
                "invalid contract id: {}",
                entry.id
            );
        }

        let ws: Vec<&ContractEntry> = m
            .contracts
            .iter()
            .filter(|c| c.contract_type == maitils_plugin_sdk::contracts::WORKSPACE_OVERRIDE_V1)
            .collect();
        assert_eq!(ws.len(), 1);
        assert_eq!(ws[0].descriptor["dynamic_source"], "kuranne/window-layout.layouts");
    }

    #[test]
    fn compute_snap_rect_handles_halves_thirds_quarters_and_gaps() {
        let left = compute_snap_rect("left_half", DISPLAY, 10.0, 20.0).unwrap();
        let right = compute_snap_rect("right_half", DISPLAY, 10.0, 20.0).unwrap();
        assert_eq!(left.x, 20.0);
        assert_eq!(left.y, 45.0);
        assert_eq!(left.width, 695.0);
        assert_eq!(left.height, 835.0);
        assert_eq!(right.x, 725.0);
        assert_eq!(right.width, 695.0);

        let third1 = compute_snap_rect("first_third", DISPLAY, 0.0, 0.0).unwrap();
        let third2 = compute_snap_rect("center_third", DISPLAY, 0.0, 0.0).unwrap();
        let third3 = compute_snap_rect("last_third", DISPLAY, 0.0, 0.0).unwrap();
        assert_eq!(third1.width, 480.0);
        assert_eq!(third2.x, 480.0);
        assert_eq!(third3.x, 960.0);

        let two_thirds = compute_snap_rect("left_two_thirds", DISPLAY, 0.0, 0.0).unwrap();
        assert_eq!(two_thirds.width, 960.0);

        let br = compute_snap_rect("bottom_right", DISPLAY, 0.0, 0.0).unwrap();
        assert_eq!(br.x, 720.0);
        assert_eq!(br.y, 463.0);

        let max = compute_snap_rect("maximize", DISPLAY, 0.0, 12.0).unwrap();
        assert_eq!(max.width, 1416.0);
        assert_eq!(max.height, 851.0);

        let center = compute_snap_rect("center", DISPLAY, 0.0, 0.0).unwrap();
        assert!(center.x > 0.0 && center.y > 25.0);
        assert!(compute_snap_rect("unknown", DISPLAY, 0.0, 0.0).is_none());
    }

    #[test]
    fn next_cycled_preset_cycles_50_66_33() {
        let r50 = compute_snap_rect("left_half", DISPLAY, 0.0, 0.0).unwrap();
        let r66 = compute_snap_rect("left_two_thirds", DISPLAY, 0.0, 0.0).unwrap();
        let r33 = compute_snap_rect("first_third", DISPLAY, 0.0, 0.0).unwrap();

        assert_eq!(next_cycled_preset("left_half", r50, DISPLAY, 0.0, 0.0), "left_two_thirds");
        assert_eq!(next_cycled_preset("left_half", r66, DISPLAY, 0.0, 0.0), "first_third");
        assert_eq!(next_cycled_preset("left_half", r33, DISPLAY, 0.0, 0.0), "left_half");
        assert_eq!(
            next_cycled_preset(
                "left_half",
                PixelRect { x: 100.0, y: 100.0, width: 500.0, height: 500.0 },
                DISPLAY,
                0.0,
                0.0
            ),
            "left_half"
        );
    }

    #[test]
    fn resolve_target_display_matches_uuid_then_index_then_primary() {
        let connected = vec!["uuid-a".into(), "uuid-b".into()];
        assert_eq!(resolve_target_display("uuid-b", 0, &connected), Some(1));
        assert_eq!(resolve_target_display("uuid-missing", 1, &connected), Some(1));
        assert_eq!(resolve_target_display("uuid-missing", 5, &connected), Some(0));
        assert_eq!(resolve_target_display("uuid-a", 0, &[]), None);
    }

    #[test]
    fn matches_display_count_expr_parses_operators() {
        assert!(matches_display_count_expr(2, "2"));
        assert!(matches_display_count_expr(2, ">=2"));
        assert!(matches_display_count_expr(3, ">=2"));
        assert!(!matches_display_count_expr(1, ">=2"));
        assert!(matches_display_count_expr(1, "<=1"));
        assert!(matches_display_count_expr(2, ">1"));
        assert!(matches_display_count_expr(1, "<3"));
        assert!(matches_display_count_expr(2, "==2"));
        assert!(!matches_display_count_expr(2, "abc"));
        assert!(!matches_display_count_expr(2, ""));
    }

    #[test]
    fn handle_event_builds_palette_and_routes_overlay_selection() {
        let mut plugin = WindowLayoutPlugin;
        let ctx = json!({
            "enabled": true,
            "layouts": [
                { "id": "coding", "name": "Coding", "window_count": 3, "auto_apply": true, "is_active": true }
            ]
        });

        let open = plugin.handle_event(
            &ctx,
            UiEvent::TriggerAction {
                id: "open_palette".into(),
            }
            .to_envelope(),
        );
        assert_eq!(open.effects.len(), 1);
        assert_eq!(open.effects[0].kind, "maitils.effect.show_overlay_list/1");
        let items = open.effects[0].payload["list"]["items"].as_array().unwrap();
        assert_eq!(items[0]["id"], "layout:coding");
        assert_eq!(items[0]["badge"], "Active · Auto");
        assert_eq!(items[1]["id"], "action:capture_current");

        let sel_layout = plugin.handle_event(
            &ctx,
            UiEvent::SelectOverlayItem {
                id: "layout:coding".into(),
            }
            .to_envelope(),
        );
        assert_eq!(sel_layout.effects[0].payload["action"], "apply_layout:coding");

        let sel_snap = plugin.handle_event(
            &ctx,
            UiEvent::SelectOverlayItem {
                id: "snap:left_half".into(),
            }
            .to_envelope(),
        );
        assert_eq!(sel_snap.effects[0].payload["action"], "snap:left_half");
    }
}
