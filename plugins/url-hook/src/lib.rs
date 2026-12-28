//! Pure-Rust `URL Hook` plugin manifest & fallback metadata (`url-hook`, `v0.2.0`).
//!
//! Its Apple Terminal Profiles-style master-detail UI is rendered natively by `UrlHookSettingsView`,
//! while rule evaluation and legacy `music-hook.toml` migration execute in `maitils-core::url_hook`.

use maitils_plugin_sdk::{
    export_maitils_plugin, platform_library_filename, resolve_locale, t, HostEffect, MaitilsPlugin,
    PluginActionResponse, PluginManifest, PluginPermission, UiEvent, UiPage, UiRow, UiSection,
    PLUGIN_API_VERSION,
};
use serde_json::{json, Value};

/// Pure-Rust implementation of the `URL Hook` Maitils plugin.
pub struct UrlHookPlugin;

impl MaitilsPlugin for UrlHookPlugin {
    fn manifest() -> PluginManifest {
        PluginManifest {
            id: "kuranne/url-hook".into(),
            name: "URL Hook".into(),
            category: "Automation".into(),
            categories: vec!["Automation".into(), "Media".into(), "Productivity".into()],
            version: env!("CARGO_PKG_VERSION").into(),
            plugin_api_version: PLUGIN_API_VERSION,
            summary: "Rule-based WHEN/IF/THEN-ELSE URL automation triggered by media, app lifecycle, Workspace Flow, power, and AI agent events.".into(),
            system_image: "link.badge.plus".into(),
            tint: "orange".into(),
            library: platform_library_filename("maitils_plugin_url_hook"),
            platforms: vec!["macos".into()],
            native_ui: Default::default(),
            permissions: vec![
                PluginPermission {
                    id: "media_remote".into(),
                    title: "Media Playback Events (Lazy)".into(),
                    reason: "Starts MediaRemoteAdapter only when an enabled rule uses Media triggers or conditions.".into(),
                },
                PluginPermission {
                    id: "automation".into(),
                    title: "Browser Tab URLs (Optional)".into(),
                    reason: "Reads the active browser tab domain lazily only when a triggered rule uses a Browser Domain condition.".into(),
                },
            ],
            app_extension: None,
            triggers: Vec::new(),
            conditions: Vec::new(),
            url_actions: Vec::new(),
            workspace_overrides: Vec::new(),
            services: Vec::new(),
        }
    }

    fn render_ui(ctx: &Value) -> UiPage {
        let loc = resolve_locale(ctx);
        let enabled = ctx.get("enabled").and_then(Value::as_bool).unwrap_or(false);
        let rule_count = ctx.get("rule_count").and_then(Value::as_u64).unwrap_or(0);
        UiPage {
            title: t(loc, "URL Hook", &[("th", "URL Hook")]).into(),
            subtitle: t(
                loc,
                "Event-driven WHEN/IF/THEN-ELSE URL automation across media, apps, workspaces, power, and AI agents.",
                &[("th", "ระบบ Automation ยิง URL แบบ WHEN/IF/THEN-ELSE จากสื่อ แอพ Workspace พลังงาน และ AI Agent")],
            )
            .into(),
            system_image: "link.badge.plus".into(),
            tint: "orange".into(),
            help_text: t(
                loc,
                "Create rules matching triggers and conditions, then fire staggered external or maitils:// links on THEN or ELSE branches.",
                &[("th", "สร้างกฎเลือก Trigger และเงื่อนไขเพื่อยิงลิงก์ภายนอกหรือ maitils:// แบบหน่วงเวลาได้ทั้งฝั่ง THEN และ ELSE")],
            )
            .into(),
            enabled,
            sections: vec![UiSection {
                title: Some(t(loc, "Status", &[("th", "สถานะ")]).into()),
                info_text: None,
                rows: vec![UiRow::Status {
                    label: t(loc, "Rules", &[("th", "จำนวนกฎ")]).into(),
                    value: rule_count.to_string(),
                    is_warning: false,
                    monospace: false,
                }],
            }],
        }
    }

    fn handle_event(_ctx: &Value, event: UiEvent) -> PluginActionResponse {
        match event {
            UiEvent::SetEnabled { value } => PluginActionResponse::single(HostEffect::SetField {
                key: "enabled".into(),
                value: json!(value),
            }),
            UiEvent::ResetDefaults => PluginActionResponse::single(HostEffect::ResetDefaults),
            _ => PluginActionResponse::none(),
        }
    }
}

export_maitils_plugin!(UrlHookPlugin);

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn manifest_declares_url_hook_identity_and_categories() {
        let m = UrlHookPlugin::manifest();
        assert_eq!(m.id, "kuranne/url-hook");
        assert_eq!(m.name, "URL Hook");
        assert_eq!(m.version, "0.3.0");
        assert_eq!(
            m.resolved_categories(),
            vec!["Automation", "Media", "Productivity"]
        );
        let page = UrlHookPlugin::render_ui(&json!({ "enabled": true, "rule_count": 3 }));
        assert!(page.enabled);
    }
}
