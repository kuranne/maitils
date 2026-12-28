//! Pure-Rust rule-based automation engine (`WHEN` → `IF` → `THEN / ELSE`) for `URL Hook`.

use std::fs;
use std::path::Path;

use serde::{Deserialize, Serialize};

use crate::config::{
    legacy_muactln_module_path, legacy_music_action_module_path, modules_directory, HookLink,
    MuactlnConfig, DEFAULT_ADAPTER_FRAMEWORK, DEFAULT_ADAPTER_SCRIPT,
};
use crate::muactln::{normalize_trigger_url, normalize_website_entry, ScheduledHookLink};

/// Event-driven trigger types supported by `URL Hook` (zero polling).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum UrlHookTrigger {
    MediaPlay,
    MediaPause,
    AppLaunch,
    AppQuit,
    AppFocus,
    WorkspaceEnter,
    WorkspaceExit,
    DockSwitch,
    PowerAc,
    PowerBattery,
    SystemWake,
}

impl UrlHookTrigger {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::MediaPlay => "media_play",
            Self::MediaPause => "media_pause",
            Self::AppLaunch => "app_launch",
            Self::AppQuit => "app_quit",
            Self::AppFocus => "app_focus",
            Self::WorkspaceEnter => "workspace_enter",
            Self::WorkspaceExit => "workspace_exit",
            Self::DockSwitch => "dock_switch",
            Self::PowerAc => "power_ac",
            Self::PowerBattery => "power_battery",
            Self::SystemWake => "system_wake",
        }
    }

    pub fn uses_media(self) -> bool {
        matches!(self, Self::MediaPlay | Self::MediaPause)
    }

    pub fn uses_power(self) -> bool {
        matches!(self, Self::PowerAc | Self::PowerBattery)
    }
}

/// Condition kinds evaluated lazily when a rule's trigger fires.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum UrlHookConditionKind {
    AppRunning,
    FrontmostApp,
    MediaPlaying,
    BrowserDomain,
    ActiveWorkspace,
    OnAcPower,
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
    pub kind: UrlHookConditionKind,
    pub value: String,
    pub negate: bool,
}

impl Default for UrlHookCondition {
    fn default() -> Self {
        Self {
            kind: UrlHookConditionKind::AppRunning,
            value: String::new(),
            negate: false,
        }
    }
}

/// One `WHEN` → `IF` → `THEN / ELSE` automation rule stored in `modules/url-hook.toml`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct UrlHookRule {
    pub id: String,
    pub name: String,
    pub enabled: bool,
    pub trigger: UrlHookTrigger,
    /// Optional target filter (bundle ID/app name for app triggers, workspace/dock ID for workspace triggers).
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
            trigger: UrlHookTrigger::MediaPlay,
            trigger_target: String::new(),
            match_mode: UrlHookMatchMode::All,
            conditions: Vec::new(),
            delay: 0.0,
            then_links: Vec::new(),
            else_links: Vec::new(),
        }
    }
}

/// Top-level `URL Hook` configuration persisted under `~/.config/maitils/modules/url-hook.toml`.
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
                    && (r.trigger.uses_media()
                        || r.conditions
                            .iter()
                            .any(|c| c.kind == UrlHookConditionKind::MediaPlaying))
            })
    }

    pub fn needs_power_listener(&self) -> bool {
        self.enabled
            && self.rules.iter().any(|r| {
                r.enabled
                    && (r.trigger.uses_power()
                        || r.conditions
                            .iter()
                            .any(|c| c.kind == UrlHookConditionKind::OnAcPower))
            })
    }
}

/// Incoming OS or internal Maitils event fed into [`evaluate_event`].
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct UrlHookEvent {
    pub trigger: UrlHookTrigger,
    pub target: String,
    pub target_names: Vec<String>,
}

impl Default for UrlHookEvent {
    fn default() -> Self {
        Self {
            trigger: UrlHookTrigger::MediaPlay,
            target: String::new(),
            target_names: Vec::new(),
        }
    }
}

/// Live system state snapshot captured lazily when an event fires.
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(default)]
pub struct UrlHookContext {
    pub running_apps: Vec<String>,
    pub frontmost_app: String,
    pub frontmost_names: Vec<String>,
    pub media_playing: bool,
    pub browser_domain: String,
    pub active_workspace: String,
    pub on_ac_power: bool,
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
    let matched = match cond.kind {
        UrlHookConditionKind::AppRunning => {
            !raw.is_empty()
                && ctx
                    .running_apps
                    .iter()
                    .any(|app| app.eq_ignore_ascii_case(raw))
        }
        UrlHookConditionKind::FrontmostApp => {
            !raw.is_empty()
                && (ctx.frontmost_app.eq_ignore_ascii_case(raw)
                    || ctx
                        .frontmost_names
                        .iter()
                        .any(|n| n.eq_ignore_ascii_case(raw)))
        }
        UrlHookConditionKind::MediaPlaying => ctx.media_playing,
        UrlHookConditionKind::BrowserDomain => {
            let needle = normalize_website_entry(raw);
            let haystack = normalize_website_entry(&ctx.browser_domain);
            !needle.is_empty() && !haystack.is_empty() && haystack.contains(&needle)
        }
        UrlHookConditionKind::ActiveWorkspace => {
            !raw.is_empty() && ctx.active_workspace.eq_ignore_ascii_case(raw)
        }
        UrlHookConditionKind::OnAcPower => ctx.on_ac_power,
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
/// and converts the settings into an equivalent [`UrlHookConfig`] with Play/Pause rules.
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
                kind: UrlHookConditionKind::AppRunning,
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
            trigger: UrlHookTrigger::MediaPlay,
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
            trigger: UrlHookTrigger::MediaPause,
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

    fn sample_rule() -> UrlHookRule {
        UrlHookRule {
            id: "coding-music".into(),
            name: "Coding Music".into(),
            enabled: true,
            trigger: UrlHookTrigger::MediaPlay,
            trigger_target: String::new(),
            match_mode: UrlHookMatchMode::All,
            conditions: vec![UrlHookCondition {
                kind: UrlHookConditionKind::AppRunning,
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
                    url: "maitils://workspace/coding".into(),
                    delay: 1.0,
                },
            ],
            else_links: vec![HookLink {
                url: "https://example.com/4".into(),
                delay: 0.5,
            }],
        }
    }

    #[test]
    fn evaluates_then_and_else_branches_with_staggered_delays() {
        let cfg = UrlHookConfig {
            enabled: true,
            rules: vec![sample_rule()],
            ..Default::default()
        };
        let event = UrlHookEvent {
            trigger: UrlHookTrigger::MediaPlay,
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
        assert_eq!(then_actions[0].links.len(), 2);
        assert_eq!(then_actions[0].links[0].delay_ms, 500);
        assert_eq!(then_actions[0].links[1].delay_ms, 1500);
        assert_eq!(then_actions[0].links[1].url, "maitils://workspace/coding");

        let else_ctx = UrlHookContext {
            running_apps: vec!["com.apple.Safari".into()],
            media_playing: true,
            ..Default::default()
        };
        let else_actions = evaluate_event(&cfg, &event, &else_ctx);
        assert_eq!(else_actions.len(), 1);
        assert_eq!(else_actions[0].branch, "else");
        assert_eq!(else_actions[0].links[0].url, "https://example.com/4");
        assert_eq!(else_actions[0].links[0].delay_ms, 1000);
    }

    #[test]
    fn evaluates_negation_match_any_and_all_six_condition_kinds() {
        let rule = UrlHookRule {
            id: "power-browser".into(),
            name: "Power Browser".into(),
            enabled: true,
            trigger: UrlHookTrigger::WorkspaceEnter,
            trigger_target: "coding".into(),
            match_mode: UrlHookMatchMode::Any,
            conditions: vec![
                UrlHookCondition {
                    kind: UrlHookConditionKind::OnAcPower,
                    value: String::new(),
                    negate: false,
                },
                UrlHookCondition {
                    kind: UrlHookConditionKind::BrowserDomain,
                    value: "youtube.com".into(),
                    negate: false,
                },
                UrlHookCondition {
                    kind: UrlHookConditionKind::ActiveWorkspace,
                    value: "meeting".into(),
                    negate: true,
                },
                UrlHookCondition {
                    kind: UrlHookConditionKind::FrontmostApp,
                    value: "Xcode".into(),
                    negate: false,
                },
                UrlHookCondition {
                    kind: UrlHookConditionKind::MediaPlaying,
                    value: String::new(),
                    negate: true,
                },
            ],
            delay: 0.0,
            then_links: vec![HookLink {
                url: "shortcuts://run-shortcut?name=Focus".into(),
                delay: 0.0,
            }],
            else_links: Vec::new(),
        };
        let cfg = UrlHookConfig {
            enabled: true,
            rules: vec![rule],
            ..Default::default()
        };

        let non_matching_event = UrlHookEvent {
            trigger: UrlHookTrigger::WorkspaceEnter,
            target: "casual".into(),
            target_names: Vec::new(),
        };
        assert!(evaluate_event(&cfg, &non_matching_event, &UrlHookContext::default()).is_empty());

        let matching_event = UrlHookEvent {
            trigger: UrlHookTrigger::WorkspaceEnter,
            target: "coding".into(),
            target_names: Vec::new(),
        };
        let ctx = UrlHookContext {
            browser_domain: "https://www.youtube.com/watch?v=123".into(),
            media_playing: true,
            active_workspace: "meeting".into(),
            on_ac_power: false,
            ..Default::default()
        };
        let res = evaluate_event(&cfg, &matching_event, &ctx);
        assert_eq!(res.len(), 1);
        assert_eq!(res[0].branch, "then");
    }

    #[test]
    fn reports_lazy_media_and_power_listener_requirements() {
        let app_only = UrlHookConfig {
            enabled: true,
            rules: vec![UrlHookRule {
                trigger: UrlHookTrigger::AppLaunch,
                conditions: vec![UrlHookCondition {
                    kind: UrlHookConditionKind::AppRunning,
                    value: "com.apple.Terminal".into(),
                    negate: false,
                }],
                ..Default::default()
            }],
            ..Default::default()
        };
        assert!(!app_only.needs_media_listener());
        assert!(!app_only.needs_power_listener());

        let media_cond = UrlHookConfig {
            enabled: true,
            rules: vec![UrlHookRule {
                trigger: UrlHookTrigger::AppFocus,
                conditions: vec![UrlHookCondition {
                    kind: UrlHookConditionKind::MediaPlaying,
                    value: String::new(),
                    negate: false,
                }],
                ..Default::default()
            }],
            ..Default::default()
        };
        assert!(media_cond.needs_media_listener());
        assert!(!media_cond.needs_power_listener());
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
        assert_eq!(migrated.rules[0].trigger, UrlHookTrigger::MediaPlay);
        assert_eq!(migrated.rules[0].delay, 1.5);
        assert_eq!(migrated.rules[0].conditions.len(), 1);
        assert_eq!(migrated.rules[1].trigger, UrlHookTrigger::MediaPause);

        let _ = fs::remove_dir_all(dir);
    }
}
