//! Pure-Rust `Automation` plugin manifest & fallback metadata (`kuranne/automation`, `v0.5.0`).
//!
//! Its native macOS master-detail UI is rendered by `AutomationSettingsView`,
//! while sequential rule evaluation and non-destructive legacy migration execute in
//! `maitils-core::automation`.

use std::collections::BTreeMap;

use maitils_plugin_sdk::{
    export_maitils_plugin, platform_library_filename, resolve_locale, t,
    AutomationActionContribution, AutomationParamKind, AutomationParamSpec, HostEffect,
    MaitilsPlugin, PluginActionResponse, PluginManifest, PluginPermission, ServiceContribution,
    ServiceRole, UiEvent, UiPage, UiRow, UiSection, UrlActionContribution, PLUGIN_API_VERSION,
};
use serde_json::{json, Value};

/// Pure-Rust implementation of the `Automation` Maitils plugin.
pub struct AutomationPlugin;

impl MaitilsPlugin for AutomationPlugin {
    fn create(_host: maitils_plugin_sdk::HostHandle) -> Self {
        Self
    }

    fn manifest() -> PluginManifest {
        PluginManifest {
            id: "kuranne/automation".into(),
            name: "Automation".into(),
            category: "Automation".into(),
            categories: vec!["Automation".into(), "Productivity".into(), "Media".into()],
            version: env!("CARGO_PKG_VERSION").into(),
            plugin_api_version: PLUGIN_API_VERSION,
            summary: "Sequential WHEN/IF/THEN-ELSE automation combining App Commands (sdef) & property conditions, OS actions, URLs, shortcuts, HUD alerts, shell commands, and typed plugin actions.".into(),
            system_image: "gearshape.2".into(),
            tint: "orange".into(),
            library: platform_library_filename("maitils_plugin_automation"),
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
            contracts: vec![
                maitils_plugin_sdk::ContractEntry::url_action("kuranne/automation", UrlActionContribution {
                action: "run".into(),
                label: "Run Automation Rule".into(),
                labels: BTreeMap::from([("th".into(), "รันกฎ Automation".into())]),
                arg_placeholder: Some("rule-id".into()),
                example: "maitils://kuranne/automation/run/my-rule".into(),
            }),
                maitils_plugin_sdk::ContractEntry::automation_action(AutomationActionContribution {
                id: "kuranne/automation.run_rule".into(),
                action: "run_rule".into(),
                label: "Run Automation Rule".into(),
                labels: BTreeMap::from([("th".into(), "รันกฎ Automation".into())]),
                system_image: "play.circle".into(),
                params: vec![AutomationParamSpec {
                    key: "rule_id".into(),
                    label: "Rule".into(),
                    labels: BTreeMap::from([("th".into(), "กฎ".into())]),
                    kind: AutomationParamKind::DynamicSelect,
                    required: true,
                    default_value: None,
                    placeholder: Some("rule-id".into()),
                    min: None,
                    max: None,
                    options: Vec::new(),
                    dynamic_source: Some("kuranne/automation.rules".into()),
                }],
            }),
                maitils_plugin_sdk::ContractEntry::service("kuranne/automation", ServiceContribution {
                    capability: "palette.widget".into(),
                    role: ServiceRole::Provider,
                    actions: vec!["get_widgets".into(), "invoke_widget_action".into()],
                }),
            ],
        }
    }

    fn render_ui(&self, ctx: &Value) -> UiPage {
        let loc = resolve_locale(ctx);
        let enabled = ctx.get("enabled").and_then(Value::as_bool).unwrap_or(false);
        let rule_count = ctx.get("rule_count").and_then(Value::as_u64).unwrap_or(0);
        UiPage {
            title: t(loc, "Automation", &[("th", "Automation")]).into(),
            subtitle: t(
                loc,
                "Event-driven WHEN/IF/THEN-ELSE sequential automation across apps, URLs, shortcuts, HUD alerts, shell commands, and plugins.",
                &[("th", "ระบบ Automation แบบ WHEN/IF/THEN-ELSE รันตามลำดับทั้งแอพ URL ทางลัด HUD คำสั่ง Shell และปลั๊กอิน")],
            )
            .into(),
            system_image: "gearshape.2".into(),
            tint: "orange".into(),
            help_text: t(
                loc,
                "Build sequential THEN and ELSE pipelines with built-in OS steps and typed plugin actions.",
                &[("th", "สร้างลำดับคำสั่งฝั่ง THEN และ ELSE ด้วยคำสั่งระบบและคำสั่งจากปลั๊กอินที่ติดตั้ง")],
            )
            .into(),
            enabled,
            sections: vec![UiSection {
                title: Some(t(loc, "Status", &[("th", "สถานะ")]).into()),
                info_text: None,
                rows: vec![
(UiRow::Status {
                    label: t(loc, "Rules", &[("th", "จำนวนกฎ")]).into(),
                    value: rule_count.to_string(),
                    is_warning: false,
                    monospace: false,
                }).into(),
],
            }],
        }
    }

    fn handle_event(&mut self, _ctx: &Value, __envelope: maitils_plugin_sdk::UiEventEnvelope) -> PluginActionResponse {
        let Some(event) = __envelope.as_standard_event() else {
            return PluginActionResponse::none();
        };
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

export_maitils_plugin!(AutomationPlugin);

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn manifest_declares_automation_identity_and_actions() {
        let m = AutomationPlugin::manifest();
        assert_eq!(m.id, "kuranne/automation");
        assert_eq!(m.name, "Automation");
        assert_eq!(m.plugin_api_version, PLUGIN_API_VERSION);
        let actions: Vec<_> = m
            .contracts
            .iter()
            .filter(|c| c.contract_type == maitils_plugin_sdk::contracts::AUTOMATION_ACTION_V1)
            .collect();
        assert_eq!(actions.len(), 1);
        assert_eq!(actions[0].id, "kuranne/automation.run_rule");
        let page = (AutomationPlugin).render_ui(&json!({ "enabled": true, "rule_count": 3 }));
        assert!(page.enabled);
    }
}
