//! Generic pure-Rust rule-based automation engine (`WHEN` → `IF` → `THEN / ELSE`) for `kuranne/url-hook`.
//!
//! Built-in OS triggers/conditions live under the `system.*` namespace; all plugin-provided triggers
//! and conditions are arbitrary `<author>/<plugin>.<dotted.key>` IDs routed via the Host `PluginBus`.

use std::collections::BTreeMap;
use std::fs;
use std::path::Path;

use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::config::{
    legacy_muactln_module_path, legacy_music_action_module_path, modules_directory, HookLink,
    MuactlnConfig, DEFAULT_ADAPTER_FRAMEWORK, DEFAULT_ADAPTER_SCRIPT,
};
use crate::muactln::{normalize_trigger_url, normalize_website_entry, ScheduledHookLink};

pub const TRIGGER_MEDIA_PLAY: &str = "system.media.play";
pub const TRIGGER_MEDIA_PAUSE: &str = "system.media.pause";
pub const TRIGGER_APP_LAUNCH: &str = "system.app.launch";
pub const TRIGGER_APP_QUIT: &str = "system.app.quit";
pub const TRIGGER_APP_FOCUS: &str = "system.app.focus";
pub const TRIGGER_POWER_AC: &str = "system.power.ac";
pub const TRIGGER_POWER_BATTERY: &str = "system.power.battery";
pub const TRIGGER_SYSTEM_WAKE: &str = "system.power.wake";

pub const COND_APP_RUNNING: &str = "system.app.running";
pub const COND_FRONTMOST_APP: &str = "system.app.frontmost";
pub const COND_MEDIA_PLAYING: &str = "system.media.playing";
pub const COND_BROWSER_DOMAIN: &str = "system.browser.domain";
pub const COND_ON_AC_POWER: &str = "system.power.on_ac";

/// Returns `true` when `id` is a built-in OS trigger/condition rather than a plugin contribution.
pub fn is_system_id(id: &str) -> bool {
    id.starts_with("system.")
}

/// Boolean combinator across a rule's `conditions`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum UrlHookMatchMode {
    #[default]
    All,
    Any,
}

/// Single condition predicate supporting inversion (`negate = true` means `is not`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct UrlHookCondition {
    /// Built-in `system.*` predicate or plugin `<author>/<plugin>.<dotted.key>` condition ID.
    pub kind: String,
    pub value: String,
    pub negate: bool,
}

impl Default for UrlHookCondition {
    fn default() -> Self {
        Self {
            kind: COND_APP_RUNNING.into(),
            value: String::new(),
            negate: false,
        }
    }
}

/// One `WHEN` → `IF` → `THEN / ELSE` automation rule stored in `modules/kuranne/url-hook.toml`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct UrlHookRule {
    pub id: String,
    pub name: String,
    pub enabled: bool,
    /// Built-in `system.*` event or plugin `<author>/<plugin>.<dotted.key>` trigger ID.
    pub trigger: String,
    /// Optional target filter (bundle ID/app name for app triggers, plugin-defined target otherwise).
    pub trigger_target: String,
    pub match_mode: UrlHookMatchMode,
    pub conditions: Vec<UrlHookCondition>,
    /// Base delay in seconds stacked before every link's own delay offset.
    pub delay: f64,
    pub then_links: Vec<HookLink>,
    pub else_links: Vec<HookLink>,
}

impl Default for UrlHookRule {
    fn default() -> Self {
        Self {
            id: "new-rule".into(),
            name: "New Rule".into(),
            enabled: true,
            trigger: TRIGGER_MEDIA_PLAY.into(),
            trigger_target: String::new(),
            match_mode: UrlHookMatchMode::All,
            conditions: Vec::new(),
            delay: 0.0,
            then_links: Vec::new(),
            else_links: Vec::new(),
        }
    }
}

/// Top-level `URL Hook` configuration persisted under `~/.config/maitils/modules/kuranne/url-hook.toml`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct UrlHookConfig {
    pub enabled: bool,
    pub cooldown_ms: u64,
    pub max_loop_depth: u8,
    pub adapter_script: String,
    pub adapter_framework: String,
    pub rules: Vec<UrlHookRule>,
}

impl Default for UrlHookConfig {
    fn default() -> Self {
        Self {
            enabled: true,
            cooldown_ms: 400,
            max_loop_depth: 2,
            adapter_script: DEFAULT_ADAPTER_SCRIPT.into(),
            adapter_framework: DEFAULT_ADAPTER_FRAMEWORK.into(),
            rules: Vec::new(),
        }
    }
}

impl UrlHookConfig {
    pub fn sanitized(mut self) -> Self {
        self.cooldown_ms = self.cooldown_ms.clamp(0, 10_000);
        self.max_loop_depth = self.max_loop_depth.clamp(1, 5);
        for rule in &mut self.rules {
            if rule.delay.is_nan() || rule.delay.is_infinite() || rule.delay < 0.0 {
                rule.delay = 0.0;
            }
            for link in rule.then_links.iter_mut().chain(rule.else_links.iter_mut()) {
                if link.delay.is_nan() || link.delay.is_infinite() || link.delay < 0.0 {
                    link.delay = 0.0;
                }
            }
        }
        self
    }

    pub fn needs_media_listener(&self) -> bool {
        self.enabled
            && self.rules.iter().any(|r| {
                r.enabled
                    && (r.trigger == TRIGGER_MEDIA_PLAY
                        || r.trigger == TRIGGER_MEDIA_PAUSE
                        || r.conditions.iter().any(|c| c.kind == COND_MEDIA_PLAYING))
            })
    }

    pub fn needs_power_listener(&self) -> bool {
        self.enabled
            && self.rules.iter().any(|r| {
                r.enabled
                    && (r.trigger == TRIGGER_POWER_AC
                        || r.trigger == TRIGGER_POWER_BATTERY
                        || r.conditions.iter().any(|c| c.kind == COND_ON_AC_POWER))
            })
    }

    /// Returns deduplicated non-`system.*` trigger IDs referenced by enabled rules.
    pub fn referenced_plugin_triggers(&self) -> Vec<String> {
        if !self.enabled {
            return Vec::new();
        }
        let mut out = Vec::new();
        for rule in &self.rules {
            if rule.enabled
                && !rule.trigger.is_empty()
                && !is_system_id(&rule.trigger)
                && !out.contains(&rule.trigger)
            {
                out.push(rule.trigger.clone());
            }
        }
        out.sort();
        out
    }

    /// Returns deduplicated non-`system.*` condition IDs referenced by enabled rules.
    pub fn referenced_plugin_conditions(&self) -> Vec<String> {
        if !self.enabled {
            return Vec::new();
        }
        let mut out = Vec::new();
        for rule in &self.rules {
            if !rule.enabled {
                continue;
            }
            for cond in &rule.conditions {
                if !cond.kind.is_empty() && !is_system_id(&cond.kind) && !out.contains(&cond.kind) {
                    out.push(cond.kind.clone());
                }
            }
        }
        out.sort();
        out
    }
}

/// Incoming OS or `PluginBus` event fed into [`evaluate_event`].
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct UrlHookEvent {
    pub trigger: String,
    pub target: String,
    pub target_names: Vec<String>,
}

impl Default for UrlHookEvent {
    fn default() -> Self {
        Self {
            trigger: TRIGGER_MEDIA_PLAY.into(),
            target: String::new(),
            target_names: Vec::new(),
        }
    }
}

/// Live system + generic plugin condition snapshot captured lazily when an event fires.
#[derive(Debug, Clone, PartialEq, Default, Serialize, Deserialize)]
#[serde(default)]
pub struct UrlHookContext {
    pub running_apps: Vec<String>,
    pub frontmost_app: String,
    pub frontmost_names: Vec<String>,
    pub media_playing: bool,
    pub browser_domain: String,
    pub on_ac_power: bool,
    /// Values resolved lazily from `PluginBus` keyed by `<author>/<plugin>.<condition>`.
    pub plugin_conditions: BTreeMap<String, Value>,
}

/// Executed branch returned by [`evaluate_event`] for one matching rule.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct UrlHookAction {
    pub rule_id: String,
    pub rule_name: String,
    /// `"then"` when conditions matched (or rule had no conditions), `"else"` otherwise.
    pub branch: String,
    pub links: Vec<ScheduledHookLink>,
}

fn matches_target_filter(filter: &str, target: &str, names: &[String]) -> bool {
    let f = filter.trim();
    if f.is_empty() {
        return true;
    }
    if target.eq_ignore_ascii_case(f) {
        return true;
    }
    names.iter().any(|n| n.eq_ignore_ascii_case(f))
}

fn evaluate_condition(cond: &UrlHookCondition, ctx: &UrlHookContext) -> bool {
    let raw = cond.value.trim();
    let matched = match cond.kind.as_str() {
        COND_APP_RUNNING => {
            !raw.is_empty()
                && ctx
                    .running_apps
                    .iter()
                    .any(|app| app.eq_ignore_ascii_case(raw))
        }
        COND_FRONTMOST_APP => {
            !raw.is_empty()
                && (ctx.frontmost_app.eq_ignore_ascii_case(raw)
                    || ctx
                        .frontmost_names
                        .iter()
                        .any(|n| n.eq_ignore_ascii_case(raw)))
        }
        COND_MEDIA_PLAYING => ctx.media_playing,
        COND_BROWSER_DOMAIN => {
            let needle = normalize_website_entry(raw);
            let haystack = normalize_website_entry(&ctx.browser_domain);
            !needle.is_empty() && !haystack.is_empty() && haystack.contains(&needle)
        }
        COND_ON_AC_POWER => ctx.on_ac_power,
        plugin_cond_id => match ctx.plugin_conditions.get(plugin_cond_id) {
            Some(Value::Bool(b)) => *b,
            Some(Value::String(s)) => !raw.is_empty() && s.eq_ignore_ascii_case(raw),
            _ => false,
        },
    };
    if cond.negate {
        !matched
    } else {
        matched
    }
}

fn build_scheduled_links(base_delay: f64, links: &[HookLink]) -> Vec<ScheduledHookLink> {
    let base = if base_delay.is_finite() && base_delay > 0.0 {
        base_delay
    } else {
        0.0
    };
    links
        .iter()
        .filter_map(|link| {
            let (normalized, _) = normalize_trigger_url(&link.url)?;
            let extra = if link.delay.is_finite() && link.delay > 0.0 {
                link.delay
            } else {
                0.0
            };
            Some(ScheduledHookLink {
                url: normalized,
                delay_ms: ((base + extra) * 1000.0).round() as u64,
            })
        })
        .collect()
}

/// Evaluates all enabled rules against `event` and `context`, returning concrete link batches.
pub fn evaluate_event(
    config: &UrlHookConfig,
    event: &UrlHookEvent,
    ctx: &UrlHookContext,
) -> Vec<UrlHookAction> {
    if !config.enabled {
        return Vec::new();
    }

    let mut actions = Vec::new();
    for rule in &config.rules {
        if !rule.enabled || rule.trigger != event.trigger {
            continue;
        }
        if !matches_target_filter(&rule.trigger_target, &event.target, &event.target_names) {
            continue;
        }

        let matched = if rule.conditions.is_empty() {
            true
        } else {
            match rule.match_mode {
                UrlHookMatchMode::All => rule
                    .conditions
                    .iter()
                    .all(|cond| evaluate_condition(cond, ctx)),
                UrlHookMatchMode::Any => rule
                    .conditions
                    .iter()
                    .any(|cond| evaluate_condition(cond, ctx)),
            }
        };

        let (branch, raw_links) = if matched {
            ("then", &rule.then_links)
        } else {
            ("else", &rule.else_links)
        };
        let scheduled = build_scheduled_links(rule.delay, raw_links);
        if scheduled.is_empty() {
            continue;
        }

        actions.push(UrlHookAction {
            rule_id: rule.id.clone(),
            rule_name: rule.name.clone(),
            branch: branch.to_string(),
            links: scheduled,
        });
    }

    actions
}

/// Reads legacy `music-hook.toml` / `music-action.toml` / `muactln.toml` without deleting them
/// and converts them into built-in `system.media.*` rules.
pub fn migrate_legacy_music_hook_toml(config_dir: &Path) -> Option<UrlHookConfig> {
    let candidates = [
        modules_directory(config_dir).join("music-hook.toml"),
        legacy_music_action_module_path(config_dir),
        legacy_muactln_module_path(config_dir),
    ];

    let raw = candidates
        .iter()
        .find_map(|path| fs::read_to_string(path).ok())?;
    let legacy = MuactlnConfig::from_toml_str(&raw).ok()?;

    let mut rules = Vec::new();
    let mut base_conditions = Vec::new();
    for app in &legacy.required_running_apps {
        let trimmed = app.trim();
        if !trimmed.is_empty() {
            base_conditions.push(UrlHookCondition {
                kind: COND_APP_RUNNING.into(),
                value: trimmed.to_string(),
                negate: false,
            });
        }
    }

    let play_links = legacy.effective_play_links();
    if !play_links.is_empty() {
        rules.push(UrlHookRule {
            id: "music-play".into(),
            name: "Music Play".into(),
            enabled: true,
            trigger: TRIGGER_MEDIA_PLAY.into(),
            trigger_target: String::new(),
            match_mode: UrlHookMatchMode::All,
            conditions: base_conditions.clone(),
            delay: legacy.play_delay,
            then_links: play_links,
            else_links: Vec::new(),
        });
    }

    let pause_links = legacy.effective_pause_links();
    if !pause_links.is_empty() {
        rules.push(UrlHookRule {
            id: "music-pause".into(),
            name: "Music Pause".into(),
            enabled: true,
            trigger: TRIGGER_MEDIA_PAUSE.into(),
            trigger_target: String::new(),
            match_mode: UrlHookMatchMode::All,
            conditions: base_conditions,
            delay: legacy.pause_delay,
            then_links: pause_links,
            else_links: Vec::new(),
        });
    }

    Some(
        UrlHookConfig {
            enabled: legacy.enabled,
            cooldown_ms: 400,
            max_loop_depth: 2,
            adapter_script: legacy.adapter_script,
            adapter_framework: legacy.adapter_framework,
            rules,
        }
        .sanitized(),
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn evaluates_then_and_else_branches_with_staggered_delays() {
        let cfg = UrlHookConfig {
            enabled: true,
            rules: vec![UrlHookRule {
                id: "coding-music".into(),
                name: "Coding Music".into(),
                enabled: true,
                trigger: TRIGGER_MEDIA_PLAY.into(),
                trigger_target: String::new(),
                match_mode: UrlHookMatchMode::All,
                conditions: vec![UrlHookCondition {
                    kind: COND_APP_RUNNING.into(),
                    value: "com.microsoft.VSCode".into(),
                    negate: false,
                }],
                delay: 0.5,
                then_links: vec![
                    HookLink {
                        url: "https://example.com/1".into(),
                        delay: 0.0,
                    },
                    HookLink {
                        url: "maitils://kuranne/workspace-flow/enter/coding".into(),
                        delay: 1.0,
                    },
                ],
                else_links: vec![HookLink {
                    url: "https://example.com/4".into(),
                    delay: 0.5,
                }],
            }],
            ..Default::default()
        };
        let event = UrlHookEvent {
            trigger: TRIGGER_MEDIA_PLAY.into(),
            target: "com.spotify.client".into(),
            target_names: vec!["Spotify".into()],
        };

        let then_ctx = UrlHookContext {
            running_apps: vec!["com.microsoft.VSCode".into()],
            media_playing: true,
            ..Default::default()
        };
        let then_actions = evaluate_event(&cfg, &event, &then_ctx);
        assert_eq!(then_actions.len(), 1);
        assert_eq!(then_actions[0].branch, "then");
        assert_eq!(then_actions[0].links[0].delay_ms, 500);
        assert_eq!(then_actions[0].links[1].delay_ms, 1500);

        let else_ctx = UrlHookContext {
            running_apps: vec!["com.apple.Safari".into()],
            media_playing: true,
            ..Default::default()
        };
        let else_actions = evaluate_event(&cfg, &event, &else_ctx);
        assert_eq!(else_actions.len(), 1);
        assert_eq!(else_actions[0].branch, "else");
        assert_eq!(else_actions[0].links[0].delay_ms, 1000);
    }

    #[test]
    fn evaluates_arbitrary_third_party_triggers_and_plugin_conditions() {
        let cfg = UrlHookConfig {
            enabled: true,
            rules: vec![
                UrlHookRule {
                    id: "pomodoro-break".into(),
                    name: "Pomodoro Break".into(),
                    enabled: true,
                    trigger: "alice/pomodoro.finished".into(),
                    trigger_target: "deep-work".into(),
                    match_mode: UrlHookMatchMode::All,
                    conditions: vec![
                        UrlHookCondition {
                            kind: "alice/pomodoro.state.running".into(),
                            value: String::new(),
                            negate: true,
                        },
                        UrlHookCondition {
                            kind: "kuranne/workspace-flow.active".into(),
                            value: "coding".into(),
                            negate: false,
                        },
                    ],
                    delay: 0.0,
                    then_links: vec![HookLink {
                        url: "maitils://kuranne/music-spotlight/pause".into(),
                        delay: 0.0,
                    }],
                    else_links: vec![HookLink {
                        url: "https://example.com/keep-going".into(),
                        delay: 0.0,
                    }],
                },
                UrlHookRule {
                    id: "disabled".into(),
                    name: "Disabled".into(),
                    enabled: false,
                    trigger: "bob/other.event".into(),
                    ..Default::default()
                },
            ],
            ..Default::default()
        };

        assert_eq!(cfg.referenced_plugin_triggers(), vec!["alice/pomodoro.finished"]);
        assert_eq!(
            cfg.referenced_plugin_conditions(),
            vec!["alice/pomodoro.state.running", "kuranne/workspace-flow.active"]
        );
        assert!(!cfg.needs_media_listener());
        assert!(!cfg.needs_power_listener());

        let event = UrlHookEvent {
            trigger: "alice/pomodoro.finished".into(),
            target: "deep-work".into(),
            target_names: Vec::new(),
        };
        let then_ctx = UrlHookContext {
            plugin_conditions: BTreeMap::from([
                ("alice/pomodoro.state.running".into(), json!(false)),
                ("kuranne/workspace-flow.active".into(), json!("Coding")),
            ]),
            ..Default::default()
        };
        let res = evaluate_event(&cfg, &event, &then_ctx);
        assert_eq!(res.len(), 1);
        assert_eq!(res[0].branch, "then");

        let else_ctx = UrlHookContext {
            plugin_conditions: BTreeMap::from([
                ("alice/pomodoro.state.running".into(), json!(true)),
                ("kuranne/workspace-flow.active".into(), json!("coding")),
            ]),
            ..Default::default()
        };
        assert_eq!(evaluate_event(&cfg, &event, &else_ctx)[0].branch, "else");
    }

    #[test]
    fn migrates_legacy_music_hook_toml_without_deleting_it() {
        let dir = std::env::temp_dir().join(format!("maitils-url-hook-mig-{}", std::process::id()));
        let modules = dir.join("modules");
        fs::create_dir_all(&modules).unwrap();
        let legacy_path = modules.join("music-hook.toml");
        fs::write(
            &legacy_path,
            r#"
enabled = true
play_url = "https://example.com/play"
pause_url = "https://example.com/pause"
play_delay = 1.5
pause_delay = 0.5
required_running_apps = ["com.microsoft.VSCode"]
"#,
        )
        .unwrap();

        let migrated = migrate_legacy_music_hook_toml(&dir).expect("migrated config");
        assert!(legacy_path.exists());
        assert_eq!(migrated.rules.len(), 2);
        assert_eq!(migrated.rules[0].trigger, TRIGGER_MEDIA_PLAY);
        assert_eq!(migrated.rules[0].conditions[0].kind, COND_APP_RUNNING);
        assert_eq!(migrated.rules[1].trigger, TRIGGER_MEDIA_PAUSE);

        let _ = fs::remove_dir_all(dir);
    }
}
