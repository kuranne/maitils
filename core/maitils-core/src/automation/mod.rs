//! Generic pure-Rust sequential rule-based automation engine (`WHEN` → `IF` → `THEN / ELSE`) for `kuranne/automation`.
//!
//! Built-in OS triggers/conditions live under the `system.*` namespace; all plugin-provided triggers,
//! conditions, and typed automation actions are routed generically via the Host `PluginBus` (ABI v4).

use std::collections::BTreeMap;
use std::fs;
use std::path::Path;

use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::clipboard::HotkeyBinding;
use crate::config::{
    legacy_muactln_module_path, legacy_music_action_module_path, modules_directory, HookLink,
    MuactlnConfig, DEFAULT_ADAPTER_FRAMEWORK, DEFAULT_ADAPTER_SCRIPT,
};
use crate::muactln::domain_matches_host;

pub const TRIGGER_MEDIA_PLAY: &str = "system.media.play";
pub const TRIGGER_MEDIA_PAUSE: &str = "system.media.pause";
pub const TRIGGER_APP_LAUNCH: &str = "system.app.launch";
pub const TRIGGER_APP_QUIT: &str = "system.app.quit";
pub const TRIGGER_APP_FOCUS: &str = "system.app.focus";
pub const TRIGGER_POWER_AC: &str = "system.power.ac";
pub const TRIGGER_POWER_BATTERY: &str = "system.power.battery";
pub const TRIGGER_SYSTEM_WAKE: &str = "system.power.wake";
pub const TRIGGER_MANUAL: &str = "system.manual";

pub const COND_APP_RUNNING: &str = "system.app.running";
pub const COND_FRONTMOST_APP: &str = "system.app.frontmost";
pub const COND_MEDIA_PLAYING: &str = "system.media.playing";
pub const COND_BROWSER_DOMAIN: &str = "system.browser.domain";
pub const COND_ON_AC_POWER: &str = "system.power.on_ac";
pub const COND_APP_PROPERTY: &str = "system.app.property";

/// Returns `true` when `id` is a built-in OS trigger/condition rather than a plugin contribution.
pub fn is_system_id(id: &str) -> bool {
    id.starts_with("system.")
}

fn default_notify_position() -> String {
    "dock".into()
}

/// Boolean combinator across a rule's `conditions`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AutomationMatchMode {
    #[default]
    All,
    Any,
    #[serde(rename = "expr", alias = "custom")]
    Expr,
}

/// Single condition predicate supporting inversion (`negate = true` means `is not`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct AutomationCondition {
    /// Built-in `system.*` predicate or plugin `<author>/<plugin>.<dotted.key>` condition ID.
    pub kind: String,
    pub value: String,
    pub negate: bool,
}

impl Default for AutomationCondition {
    fn default() -> Self {
        Self {
            kind: COND_APP_RUNNING.into(),
            value: String::new(),
            negate: false,
        }
    }
}

/// One sequential step inside a rule's `then_actions` or `else_actions` pipeline.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum AutomationStep {
    OpenUrl {
        #[serde(default)]
        url: String,
    },
    PluginAction {
        #[serde(default)]
        plugin_id: String,
        #[serde(default)]
        action: String,
        #[serde(default)]
        params: BTreeMap<String, Value>,
    },
    OpenApp {
        #[serde(default)]
        target: String,
    },
    QuitApp {
        #[serde(default)]
        target: String,
    },
    OpenPath {
        #[serde(default)]
        path: String,
    },
    RunShortcut {
        #[serde(default)]
        name: String,
        #[serde(default)]
        input: String,
    },
    Notify {
        #[serde(default)]
        title: String,
        #[serde(default)]
        subtitle: String,
        #[serde(default = "default_notify_position")]
        position: String,
        #[serde(default)]
        sound: String,
    },
    Wait {
        #[serde(default)]
        seconds: f64,
    },
    Shell {
        #[serde(default)]
        command: String,
    },
    AppCommand {
        #[serde(default)]
        bundle_id: String,
        #[serde(default)]
        operation: String, // "command" | "set_property"
        #[serde(default)]
        name: String,
        #[serde(default)]
        direct_value: String,
        #[serde(default)]
        params: BTreeMap<String, Value>,
    },
}

impl AutomationStep {
    fn sanitized(mut self) -> Self {
        match &mut self {
            AutomationStep::Wait { seconds } => {
                if !seconds.is_finite() || *seconds < 0.0 {
                    *seconds = 0.0;
                }
                if *seconds > 3600.0 {
                    *seconds = 3600.0;
                }
            }
            AutomationStep::Notify { position, .. } => {
                let normalized = position.trim().to_ascii_lowercase();
                *position = if normalized == "notch" {
                    "notch".into()
                } else {
                    "dock".into()
                };
            }
            AutomationStep::AppCommand { operation, .. } => {
                let normalized = operation.trim().to_ascii_lowercase();
                *operation = if normalized == "set_property" {
                    "set_property".into()
                } else {
                    "command".into()
                };
            }
            _ => {}
        }
        self
    }
}

/// One `WHEN` → `IF` → `THEN / ELSE` automation rule stored in `modules/kuranne/automation.toml`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct AutomationRule {
    pub id: String,
    pub name: String,
    pub enabled: bool,
    /// Built-in `system.*` event (including `system.manual`) or plugin trigger ID.
    pub trigger: String,
    /// Optional target filter (bundle ID/app name for app triggers, plugin-defined target otherwise).
    pub trigger_target: String,
    pub match_mode: AutomationMatchMode,
    /// Boolean expression referencing 1-based condition indices (e.g. `"1 & (2 | 3)"`) when `match_mode == Expr`.
    #[serde(default)]
    pub condition_expr: String,
    pub conditions: Vec<AutomationCondition>,
    /// When `true`, abort remaining steps in this rule after the first failing step.
    #[serde(default)]
    pub stop_on_error: bool,
    #[serde(default)]
    pub then_actions: Vec<AutomationStep>,
    #[serde(default)]
    pub else_actions: Vec<AutomationStep>,
}

impl Default for AutomationRule {
    fn default() -> Self {
        Self {
            id: "new-rule".into(),
            name: "New Rule".into(),
            enabled: true,
            trigger: TRIGGER_MEDIA_PLAY.into(),
            trigger_target: String::new(),
            match_mode: AutomationMatchMode::All,
            condition_expr: String::new(),
            conditions: Vec::new(),
            stop_on_error: false,
            then_actions: Vec::new(),
            else_actions: Vec::new(),
        }
    }
}

/// Top-level `Automation` configuration persisted under `~/.config/maitils/modules/kuranne/automation.toml`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct AutomationConfig {
    pub enabled: bool,
    pub cooldown_ms: u64,
    pub max_loop_depth: u8,
    /// Opt-in gate required before executing `Shell` steps (always blocked for external URL triggers).
    #[serde(default)]
    pub allow_shell_commands: bool,
    /// Opt-in gate required before allowing `maitils://kuranne/automation/run/<id>` external URLs.
    #[serde(default)]
    pub allow_url_triggers: bool,
    pub adapter_script: String,
    pub adapter_framework: String,
    #[serde(default)]
    pub rule_hotkeys: BTreeMap<String, HotkeyBinding>,
    pub rules: Vec<AutomationRule>,
}

impl Default for AutomationConfig {
    fn default() -> Self {
        Self {
            enabled: true,
            cooldown_ms: 400,
            max_loop_depth: 2,
            allow_shell_commands: false,
            allow_url_triggers: false,
            adapter_script: DEFAULT_ADAPTER_SCRIPT.into(),
            adapter_framework: DEFAULT_ADAPTER_FRAMEWORK.into(),
            rule_hotkeys: BTreeMap::new(),
            rules: Vec::new(),
        }
    }
}

impl AutomationConfig {
    /// Clamps numeric bounds and sanitizes every step in every rule.
    pub fn sanitized(mut self) -> Self {
        self.cooldown_ms = self.cooldown_ms.clamp(0, 10_000);
        self.max_loop_depth = self.max_loop_depth.clamp(1, 5);
        for rule in &mut self.rules {
            rule.then_actions = rule
                .then_actions
                .drain(..)
                .map(AutomationStep::sanitized)
                .collect();
            rule.else_actions = rule
                .else_actions
                .drain(..)
                .map(AutomationStep::sanitized)
                .collect();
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

/// Incoming OS, manual, or `PluginBus` event fed into [`evaluate_event`].
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct AutomationEvent {
    pub trigger: String,
    pub target: String,
    pub target_names: Vec<String>,
}

impl Default for AutomationEvent {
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
pub struct AutomationContext {
    pub running_apps: Vec<String>,
    pub frontmost_app: String,
    pub frontmost_names: Vec<String>,
    pub media_playing: bool,
    pub browser_domain: String,
    pub on_ac_power: bool,
    /// Values resolved lazily from `PluginBus` keyed by `<author>/<plugin>.<condition>`
    /// (or `<author>/<plugin>.<condition>::<value>` for parameterized conditions).
    pub plugin_conditions: BTreeMap<String, Value>,
    /// Live scripting-dictionary application properties keyed by lowercased `<bundle_id>|<property>`.
    pub app_properties: BTreeMap<String, String>,
}

/// Evaluated sequential execution plan returned by [`evaluate_event`] for one matching rule.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct EvaluatedAutomationPlan {
    pub rule_id: String,
    pub rule_name: String,
    /// `"then"` when conditions matched (or rule had no conditions), `"else"` otherwise.
    pub branch: String,
    pub stop_on_error: bool,
    pub steps: Vec<AutomationStep>,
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

fn normalize_bool_alias(raw: &str) -> &str {
    match raw.trim().to_ascii_lowercase().as_str() {
        "true" | "yes" | "1" => "true",
        "false" | "no" | "0" => "false",
        _ => raw.trim(),
    }
}

fn evaluate_condition(cond: &AutomationCondition, ctx: &AutomationContext) -> bool {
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
        COND_BROWSER_DOMAIN => domain_matches_host(&ctx.browser_domain, raw),
        COND_ON_AC_POWER => ctx.on_ac_power,
        COND_APP_PROPERTY => {
            let mut parts = raw.splitn(3, '|');
            let bundle_id = parts.next().unwrap_or("").trim();
            let prop = parts.next().unwrap_or("").trim();
            let expected = parts.next().unwrap_or("").trim();
            if bundle_id.is_empty() || prop.is_empty() || expected.is_empty() {
                false
            } else {
                let key = format!(
                    "{}|{}",
                    bundle_id.to_ascii_lowercase(),
                    prop.to_ascii_lowercase()
                );
                match ctx.app_properties.get(&key) {
                    Some(actual) => {
                        let a_norm = normalize_bool_alias(actual);
                        let e_norm = normalize_bool_alias(expected);
                        a_norm.eq_ignore_ascii_case(e_norm)
                    }
                    None => false,
                }
            }
        }
        plugin_cond_id => {
            let param_key = if raw.is_empty() {
                None
            } else {
                Some(format!("{plugin_cond_id}::{raw}"))
            };
            let entry = param_key
                .as_ref()
                .and_then(|k| ctx.plugin_conditions.get(k))
                .or_else(|| ctx.plugin_conditions.get(plugin_cond_id));
            match entry {
                Some(Value::Bool(b)) => *b,
                Some(Value::String(s)) => !raw.is_empty() && s.eq_ignore_ascii_case(raw),
                _ => false,
            }
        }
    };
    if cond.negate {
        !matched
    } else {
        matched
    }
}

/// Converts staggered legacy `HookLink` delays (plus `base_delay`) into sequential `Wait` + `OpenUrl` steps.
pub fn links_to_steps(base_delay: f64, links: &[HookLink]) -> Vec<AutomationStep> {
    let base = if base_delay.is_finite() && base_delay > 0.0 {
        base_delay
    } else {
        0.0
    };
    let mut entries: Vec<(f64, usize, String)> = links
        .iter()
        .enumerate()
        .filter_map(|(idx, link)| {
            let url = link.url.trim();
            if url.is_empty() {
                return None;
            }
            let extra = if link.delay.is_finite() && link.delay > 0.0 {
                link.delay
            } else {
                0.0
            };
            Some((base + extra, idx, url.to_string()))
        })
        .collect();

    entries.sort_by(|a, b| {
        a.0.partial_cmp(&b.0)
            .unwrap_or(std::cmp::Ordering::Equal)
            .then_with(|| a.1.cmp(&b.1))
    });

    let mut steps = Vec::new();
    let mut elapsed = 0.0_f64;
    for (target_time, _, url) in entries {
        let delta = target_time - elapsed;
        if delta > 0.001 {
            // Round to milliseconds to keep migrated TOML clean.
            let rounded = (delta * 1000.0).round() / 1000.0;
            steps.push(AutomationStep::Wait { seconds: rounded });
            elapsed = target_time;
        }
        steps.push(AutomationStep::OpenUrl { url });
    }
    steps
}

const MAX_EXPR_TOKENS: usize = 1024;
const MAX_EXPR_DEPTH: usize = 64;

#[derive(Debug, Clone, PartialEq, Eq)]
enum ExprToken {
    Index(usize),
    LParen,
    RParen,
    And,
    Or,
    Not,
}

fn tokenize_condition_expr(expr: &str) -> Result<Vec<ExprToken>, String> {
    let bytes = expr.as_bytes();
    let mut tokens = Vec::new();
    let mut i = 0;
    while i < bytes.len() {
        let b = bytes[i];
        if b.is_ascii_whitespace() {
            i += 1;
            continue;
        }
        if tokens.len() >= MAX_EXPR_TOKENS {
            return Err(format!(
                "Expression exceeds maximum token count ({MAX_EXPR_TOKENS})"
            ));
        }
        match b {
            b'(' => {
                tokens.push(ExprToken::LParen);
                i += 1;
            }
            b')' => {
                tokens.push(ExprToken::RParen);
                i += 1;
            }
            b'&' => {
                i += if i + 1 < bytes.len() && bytes[i + 1] == b'&' { 2 } else { 1 };
                tokens.push(ExprToken::And);
            }
            b'|' => {
                i += if i + 1 < bytes.len() && bytes[i + 1] == b'|' { 2 } else { 1 };
                tokens.push(ExprToken::Or);
            }
            b'!' => {
                tokens.push(ExprToken::Not);
                i += 1;
            }
            b'0'..=b'9' => {
                let start = i;
                while i < bytes.len() && bytes[i].is_ascii_digit() {
                    i += 1;
                }
                let raw = &expr[start..i];
                let idx = raw
                    .parse::<usize>()
                    .map_err(|_| format!("Invalid condition index '{raw}'"))?;
                tokens.push(ExprToken::Index(idx));
            }
            b'a'..=b'z' | b'A'..=b'Z' => {
                let start = i;
                while i < bytes.len() && bytes[i].is_ascii_alphabetic() {
                    i += 1;
                }
                let word = expr[start..i].to_ascii_lowercase();
                match word.as_str() {
                    "and" => tokens.push(ExprToken::And),
                    "or" => tokens.push(ExprToken::Or),
                    "not" => tokens.push(ExprToken::Not),
                    _ => return Err(format!("Unexpected keyword '{word}' in expression")),
                }
            }
            _ => {
                let ch = expr[i..].chars().next().unwrap_or('?');
                return Err(format!("Unexpected character '{ch}' in expression"));
            }
        }
    }
    Ok(tokens)
}

struct ConditionExprParser<'a> {
    tokens: &'a [ExprToken],
    pos: usize,
    depth: usize,
    condition_count: usize,
    evaluator: Option<&'a dyn Fn(usize) -> bool>,
}

impl<'a> ConditionExprParser<'a> {
    fn peek(&self) -> Option<&ExprToken> {
        self.tokens.get(self.pos)
    }

    fn enter_nesting(&mut self) -> Result<(), String> {
        if self.depth >= MAX_EXPR_DEPTH {
            return Err(format!(
                "Expression exceeds maximum nesting depth ({MAX_EXPR_DEPTH})"
            ));
        }
        self.depth += 1;
        Ok(())
    }

    fn parse_or(&mut self) -> Result<bool, String> {
        let mut lhs = self.parse_and()?;
        while matches!(self.peek(), Some(ExprToken::Or)) {
            self.pos += 1;
            let rhs = self.parse_and()?;
            lhs = lhs || rhs;
        }
        Ok(lhs)
    }

    fn parse_and(&mut self) -> Result<bool, String> {
        let mut lhs = self.parse_not()?;
        while matches!(self.peek(), Some(ExprToken::And)) {
            self.pos += 1;
            let rhs = self.parse_not()?;
            lhs = lhs && rhs;
        }
        Ok(lhs)
    }

    fn parse_not(&mut self) -> Result<bool, String> {
        if matches!(self.peek(), Some(ExprToken::Not)) {
            self.pos += 1;
            self.enter_nesting()?;
            let res = self.parse_not();
            self.depth -= 1;
            return Ok(!res?);
        }
        self.parse_primary()
    }

    fn parse_primary(&mut self) -> Result<bool, String> {
        match self.peek() {
            Some(ExprToken::Index(idx)) => {
                let idx = *idx;
                self.pos += 1;
                if idx == 0 || idx > self.condition_count {
                    return Err(format!(
                        "Condition #{idx} is out of range (1..={})",
                        self.condition_count
                    ));
                }
                Ok(self.evaluator.is_some_and(|f| f(idx - 1)))
            }
            Some(ExprToken::LParen) => {
                self.pos += 1;
                self.enter_nesting()?;
                let value = self.parse_or();
                self.depth -= 1;
                let value = value?;
                if !matches!(self.peek(), Some(ExprToken::RParen)) {
                    return Err("Unclosed '(' in expression".into());
                }
                self.pos += 1;
                Ok(value)
            }
            Some(tok) => Err(format!("Unexpected token {tok:?} in expression")),
            None => Err("Unexpected end of expression".into()),
        }
    }
}

/// Validates a grouped boolean condition expression (e.g. `"1 & (2 | 3)"`) against `condition_count`.
pub fn validate_condition_expr(expr: &str, condition_count: usize) -> Result<(), String> {
    let trimmed = expr.trim();
    if trimmed.is_empty() {
        return Err("Expression cannot be empty".into());
    }
    if condition_count == 0 {
        return Err("Add at least one condition before using a group expression".into());
    }
    let tokens = tokenize_condition_expr(trimmed)?;
    let mut parser = ConditionExprParser {
        tokens: &tokens,
        pos: 0,
        depth: 0,
        condition_count,
        evaluator: None,
    };
    let _ = parser.parse_or()?;
    if parser.pos != tokens.len() {
        return Err("Unexpected trailing token in expression".into());
    }
    Ok(())
}

fn evaluate_condition_expr(
    expr: &str,
    conditions: &[AutomationCondition],
    ctx: &AutomationContext,
) -> Result<bool, String> {
    let tokens = tokenize_condition_expr(expr.trim())?;
    if tokens.is_empty() {
        return Err("Expression cannot be empty".into());
    }
    validate_condition_expr(expr, conditions.len())?;

    let mut cache: Vec<Option<bool>> = vec![None; conditions.len()];
    for i in 0..conditions.len() {
        if tokens
            .iter()
            .any(|t| matches!(t, ExprToken::Index(idx) if *idx == i + 1))
        {
            cache[i] = Some(evaluate_condition(&conditions[i], ctx));
        }
    }
    let eval_fn = |zero_idx: usize| cache[zero_idx].unwrap_or(false);
    let mut parser = ConditionExprParser {
        tokens: &tokens,
        pos: 0,
        depth: 0,
        condition_count: conditions.len(),
        evaluator: Some(&eval_fn),
    };
    parser.parse_or()
}

/// Evaluates all enabled rules against `event` and `context`, returning sequential execution plans.
pub fn evaluate_event(
    config: &AutomationConfig,
    event: &AutomationEvent,
    ctx: &AutomationContext,
) -> Vec<EvaluatedAutomationPlan> {
    if !config.enabled {
        return Vec::new();
    }

    let mut plans = Vec::new();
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
                AutomationMatchMode::All => rule
                    .conditions
                    .iter()
                    .all(|cond| evaluate_condition(cond, ctx)),
                AutomationMatchMode::Any => rule
                    .conditions
                    .iter()
                    .any(|cond| evaluate_condition(cond, ctx)),
                AutomationMatchMode::Expr => {
                    if rule.condition_expr.trim().is_empty() {
                        rule.conditions
                            .iter()
                            .all(|cond| evaluate_condition(cond, ctx))
                    } else {
                        match evaluate_condition_expr(&rule.condition_expr, &rule.conditions, ctx) {
                            Ok(val) => val,
                            Err(_) => continue,
                        }
                    }
                }
            }
        };

        let (branch, steps) = if matched {
            ("then", &rule.then_actions)
        } else {
            ("else", &rule.else_actions)
        };
        if steps.is_empty() {
            continue;
        }

        plans.push(EvaluatedAutomationPlan {
            rule_id: rule.id.clone(),
            rule_name: rule.name.clone(),
            branch: branch.to_string(),
            stop_on_error: rule.stop_on_error,
            steps: steps.clone(),
        });
    }

    plans
}

/// Legacy `url-hook.toml` rule schema deserialized strictly during non-destructive migration.
#[derive(Debug, Default, Deserialize)]
#[serde(default)]
struct LegacyUrlHookRule {
    id: String,
    name: String,
    enabled: bool,
    trigger: String,
    trigger_target: String,
    match_mode: AutomationMatchMode,
    condition_expr: String,
    conditions: Vec<AutomationCondition>,
    delay: f64,
    then_links: Vec<HookLink>,
    else_links: Vec<HookLink>,
}

#[derive(Debug, Default, Deserialize)]
#[serde(default)]
struct LegacyUrlHookConfig {
    enabled: bool,
    cooldown_ms: u64,
    max_loop_depth: u8,
    adapter_script: String,
    adapter_framework: String,
    rules: Vec<LegacyUrlHookRule>,
}

/// Reads legacy `modules/kuranne/url-hook.toml` first (falling back to `music-hook.toml`,
/// `music-action.toml`, or `muactln.toml`) without deleting any legacy files.
pub fn migrate_legacy_automation_toml(config_dir: &Path) -> Option<AutomationConfig> {
    let url_hook_path = modules_directory(config_dir).join("kuranne/url-hook.toml");
    if let Ok(raw) = fs::read_to_string(&url_hook_path) {
        if let Ok(legacy) = toml::from_str::<LegacyUrlHookConfig>(&raw) {
            let rules = legacy
                .rules
                .into_iter()
                .map(|r| AutomationRule {
                    id: r.id,
                    name: r.name,
                    enabled: r.enabled,
                    trigger: if r.trigger.is_empty() {
                        TRIGGER_MEDIA_PLAY.into()
                    } else {
                        r.trigger
                    },
                    trigger_target: r.trigger_target,
                    match_mode: r.match_mode,
                    condition_expr: r.condition_expr,
                    conditions: r.conditions,
                    stop_on_error: false,
                    then_actions: links_to_steps(r.delay, &r.then_links),
                    else_actions: links_to_steps(r.delay, &r.else_links),
                })
                .collect();

            return Some(
                AutomationConfig {
                    enabled: legacy.enabled,
                    cooldown_ms: if legacy.cooldown_ms == 0 {
                        400
                    } else {
                        legacy.cooldown_ms
                    },
                    max_loop_depth: if legacy.max_loop_depth == 0 {
                        2
                    } else {
                        legacy.max_loop_depth
                    },
                    allow_shell_commands: false,
                    allow_url_triggers: false,
                    adapter_script: if legacy.adapter_script.is_empty() {
                        DEFAULT_ADAPTER_SCRIPT.into()
                    } else {
                        legacy.adapter_script
                    },
                    adapter_framework: if legacy.adapter_framework.is_empty() {
                        DEFAULT_ADAPTER_FRAMEWORK.into()
                    } else {
                        legacy.adapter_framework
                    },
                    rule_hotkeys: BTreeMap::new(),
                    rules,
                }
                .sanitized(),
            );
        }
    }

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
            base_conditions.push(AutomationCondition {
                kind: COND_APP_RUNNING.into(),
                value: trimmed.to_string(),
                negate: false,
            });
        }
    }

    let play_links = legacy.effective_play_links();
    if !play_links.is_empty() {
        rules.push(AutomationRule {
            id: "music-play".into(),
            name: "Music Play".into(),
            enabled: true,
            trigger: TRIGGER_MEDIA_PLAY.into(),
            trigger_target: String::new(),
            match_mode: AutomationMatchMode::All,
            condition_expr: String::new(),
            conditions: base_conditions.clone(),
            stop_on_error: false,
            then_actions: links_to_steps(legacy.play_delay, &play_links),
            else_actions: Vec::new(),
        });
    }

    let pause_links = legacy.effective_pause_links();
    if !pause_links.is_empty() {
        rules.push(AutomationRule {
            id: "music-pause".into(),
            name: "Music Pause".into(),
            enabled: true,
            trigger: TRIGGER_MEDIA_PAUSE.into(),
            trigger_target: String::new(),
            match_mode: AutomationMatchMode::All,
            condition_expr: String::new(),
            conditions: base_conditions,
            stop_on_error: false,
            then_actions: links_to_steps(legacy.pause_delay, &pause_links),
            else_actions: Vec::new(),
        });
    }

    Some(
        AutomationConfig {
            enabled: legacy.enabled,
            cooldown_ms: 400,
            max_loop_depth: 2,
            allow_shell_commands: false,
            allow_url_triggers: false,
            adapter_script: legacy.adapter_script,
            adapter_framework: legacy.adapter_framework,
            rule_hotkeys: BTreeMap::new(),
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
    fn converts_staggered_links_to_sequential_wait_and_open_url_steps() {
        let links = vec![
            HookLink {
                url: "https://example.com/late".into(),
                delay: 2.0,
            },
            HookLink {
                url: "https://example.com/first".into(),
                delay: 0.0,
            },
            HookLink {
                url: "https://example.com/second".into(),
                delay: 0.5,
            },
        ];
        let steps = links_to_steps(0.5, &links);
        assert_eq!(
            steps,
            vec![
                AutomationStep::Wait { seconds: 0.5 },
                AutomationStep::OpenUrl {
                    url: "https://example.com/first".into()
                },
                AutomationStep::Wait { seconds: 0.5 },
                AutomationStep::OpenUrl {
                    url: "https://example.com/second".into()
                },
                AutomationStep::Wait { seconds: 1.5 },
                AutomationStep::OpenUrl {
                    url: "https://example.com/late".into()
                },
            ]
        );
    }

    #[test]
    fn evaluates_then_and_else_branches_and_manual_trigger() {
        let cfg = AutomationConfig {
            enabled: true,
            rules: vec![
                AutomationRule {
                    id: "coding-music".into(),
                    name: "Coding Music".into(),
                    enabled: true,
                    trigger: TRIGGER_MEDIA_PLAY.into(),
                    match_mode: AutomationMatchMode::All,
                    conditions: vec![AutomationCondition {
                        kind: COND_APP_RUNNING.into(),
                        value: "com.microsoft.VSCode".into(),
                        negate: false,
                    }],
                    stop_on_error: true,
                    then_actions: vec![
                        AutomationStep::Notify {
                            title: "Coding".into(),
                            subtitle: String::new(),
                            position: "notch".into(),
                            sound: String::new(),
                        },
                        AutomationStep::Wait { seconds: 1.0 },
                        AutomationStep::PluginAction {
                            plugin_id: "kuranne/keep-awake".into(),
                            action: "set_mode".into(),
                            params: BTreeMap::from([("mode".into(), json!("1h"))]),
                        },
                    ],
                    else_actions: vec![AutomationStep::OpenUrl {
                        url: "https://example.com/fallback".into(),
                    }],
                    ..Default::default()
                },
                AutomationRule {
                    id: "manual-flow".into(),
                    name: "Manual Flow".into(),
                    enabled: true,
                    trigger: TRIGGER_MANUAL.into(),
                    trigger_target: "manual-flow".into(),
                    then_actions: vec![AutomationStep::Shell {
                        command: "echo hi".into(),
                    }],
                    ..Default::default()
                },
            ],
            ..Default::default()
        };

        let event = AutomationEvent {
            trigger: TRIGGER_MEDIA_PLAY.into(),
            target: "com.spotify.client".into(),
            target_names: vec!["Spotify".into()],
        };
        let then_plans = evaluate_event(
            &cfg,
            &event,
            &AutomationContext {
                running_apps: vec!["com.microsoft.VSCode".into()],
                ..Default::default()
            },
        );
        assert_eq!(then_plans.len(), 1);
        assert_eq!(then_plans[0].branch, "then");
        assert!(then_plans[0].stop_on_error);
        assert_eq!(then_plans[0].steps.len(), 3);

        let else_plans = evaluate_event(
            &cfg,
            &event,
            &AutomationContext {
                running_apps: vec!["com.apple.Safari".into()],
                ..Default::default()
            },
        );
        assert_eq!(else_plans[0].branch, "else");

        let manual_plans = evaluate_event(
            &cfg,
            &AutomationEvent {
                trigger: TRIGGER_MANUAL.into(),
                target: "manual-flow".into(),
                target_names: Vec::new(),
            },
            &AutomationContext::default(),
        );
        assert_eq!(manual_plans.len(), 1);
        assert_eq!(manual_plans[0].rule_id, "manual-flow");
    }

    #[test]
    fn migrates_legacy_url_hook_and_music_hook_without_deleting_files() {
        let dir = std::env::temp_dir().join(format!("maitils-auto-mig-{}", std::process::id()));
        let kuranne_dir = dir.join("modules/kuranne");
        fs::create_dir_all(&kuranne_dir).unwrap();
        let url_hook_path = kuranne_dir.join("url-hook.toml");
        fs::write(
            &url_hook_path,
            r#"
enabled = true
cooldown_ms = 600
max_loop_depth = 3

[[rules]]
id = "r1"
name = "Coding"
enabled = true
trigger = "system.media.play"
match_mode = "expr"
condition_expr = "1 & !2"
delay = 0.5

[[rules.conditions]]
kind = "system.app.running"
value = "com.microsoft.VSCode"
negate = false

[[rules.conditions]]
kind = "system.power.on_ac"
value = ""
negate = false

[[rules.then_links]]
url = "maitils://kuranne/workspace-flow/enter/coding"
delay = 0.0

[[rules.then_links]]
url = "https://example.com"
delay = 1.0
"#,
        )
        .unwrap();

        let migrated = migrate_legacy_automation_toml(&dir).expect("url-hook migrated");
        assert!(url_hook_path.exists());
        assert!(!migrated.allow_shell_commands);
        assert!(!migrated.allow_url_triggers);
        assert_eq!(migrated.cooldown_ms, 600);
        assert_eq!(migrated.rules.len(), 1);
        assert_eq!(migrated.rules[0].match_mode, AutomationMatchMode::Expr);
        assert_eq!(migrated.rules[0].condition_expr, "1 & !2");
        assert_eq!(migrated.rules[0].then_actions.len(), 4);

        let _ = fs::remove_dir_all(dir);

        let dir2 = std::env::temp_dir().join(format!("maitils-mh-mig-{}", std::process::id()));
        let modules2 = dir2.join("modules");
        fs::create_dir_all(&modules2).unwrap();
        let mh_path = modules2.join("music-hook.toml");
        fs::write(
            &mh_path,
            r#"
enabled = true
play_url = "https://example.com/play"
pause_url = "https://example.com/pause"
play_delay = 1.5
required_running_apps = ["com.microsoft.VSCode"]
"#,
        )
        .unwrap();
        let mh_migrated = migrate_legacy_automation_toml(&dir2).expect("music-hook migrated");
        assert!(mh_path.exists());
        assert_eq!(mh_migrated.rules.len(), 2);
        let _ = fs::remove_dir_all(dir2);
    }

    #[test]
    fn sanitizes_wait_and_notify_and_validates_group_expressions() {
        let cfg = AutomationConfig {
            cooldown_ms: 99_999,
            max_loop_depth: 99,
            rules: vec![AutomationRule {
                id: "s".into(),
                name: "S".into(),
                enabled: true,
                then_actions: vec![
                    AutomationStep::Wait { seconds: f64::NAN },
                    AutomationStep::Wait { seconds: -2.0 },
                    AutomationStep::Wait { seconds: 9999.0 },
                    AutomationStep::Notify {
                        title: "Hi".into(),
                        subtitle: String::new(),
                        position: "invalid".into(),
                        sound: String::new(),
                    },
                ],
                ..Default::default()
            }],
            ..Default::default()
        }
        .sanitized();

        assert_eq!(cfg.cooldown_ms, 10_000);
        assert_eq!(cfg.max_loop_depth, 5);
        assert_eq!(cfg.rules[0].then_actions[0], AutomationStep::Wait { seconds: 0.0 });
        assert_eq!(cfg.rules[0].then_actions[1], AutomationStep::Wait { seconds: 0.0 });
        assert_eq!(cfg.rules[0].then_actions[2], AutomationStep::Wait { seconds: 3600.0 });
        assert_eq!(
            cfg.rules[0].then_actions[3],
            AutomationStep::Notify {
                title: "Hi".into(),
                subtitle: String::new(),
                position: "dock".into(),
                sound: String::new(),
            }
        );

        assert!(validate_condition_expr("1 & (2 | 3)", 3).is_ok());
        assert!(validate_condition_expr("(1 or 2) and not 3", 3).is_ok());
        for bad in ["0", "4", "1 & (2 | 3", "1 &", "1 2", "1 & foo"] {
            assert!(validate_condition_expr(bad, 3).is_err(), "expected error for {bad}");
        }
    }

    #[test]
    fn evaluates_app_property_and_parameterized_plugin_conditions_and_app_command() {
        let cfg = AutomationConfig {
            enabled: true,
            rules: vec![
                AutomationRule {
                    id: "spotify-state".into(),
                    name: "Spotify State".into(),
                    enabled: true,
                    trigger: TRIGGER_MANUAL.into(),
                    match_mode: AutomationMatchMode::All,
                    conditions: vec![
                        AutomationCondition {
                            kind: COND_APP_PROPERTY.into(),
                            value: "com.spotify.client|player state|playing".into(),
                            negate: false,
                        },
                        AutomationCondition {
                            kind: COND_APP_PROPERTY.into(),
                            value: "com.spotify.client|shuffling|yes".into(),
                            negate: false,
                        },
                        AutomationCondition {
                            kind: "kuranne/menu-action.menu.checked".into(),
                            value: "File > Auto Save".into(),
                            negate: false,
                        },
                    ],
                    then_actions: vec![AutomationStep::AppCommand {
                        bundle_id: "com.spotify.client".into(),
                        operation: "SET_PROPERTY".into(),
                        name: "sound volume".into(),
                        direct_value: "50".into(),
                        params: BTreeMap::new(),
                    }],
                    else_actions: vec![AutomationStep::AppCommand {
                        bundle_id: "com.spotify.client".into(),
                        operation: "invalid_op".into(),
                        name: "playpause".into(),
                        direct_value: String::new(),
                        params: BTreeMap::new(),
                    }],
                    ..Default::default()
                },
            ],
            ..Default::default()
        }
        .sanitized();

        assert_eq!(
            cfg.rules[0].then_actions[0],
            AutomationStep::AppCommand {
                bundle_id: "com.spotify.client".into(),
                operation: "set_property".into(),
                name: "sound volume".into(),
                direct_value: "50".into(),
                params: BTreeMap::new(),
            }
        );
        assert_eq!(
            cfg.rules[0].else_actions[0],
            AutomationStep::AppCommand {
                bundle_id: "com.spotify.client".into(),
                operation: "command".into(),
                name: "playpause".into(),
                direct_value: String::new(),
                params: BTreeMap::new(),
            }
        );

        let event = AutomationEvent {
            trigger: TRIGGER_MANUAL.into(),
            target: "spotify-state".into(),
            target_names: Vec::new(),
        };
        let then_plans = evaluate_event(
            &cfg,
            &event,
            &AutomationContext {
                app_properties: BTreeMap::from([
                    ("com.spotify.client|player state".into(), "Playing".into()),
                    ("com.spotify.client|shuffling".into(), "true".into()),
                ]),
                plugin_conditions: BTreeMap::from([(
                    "kuranne/menu-action.menu.checked::File > Auto Save".into(),
                    json!(true),
                )]),
                ..Default::default()
            },
        );
        assert_eq!(then_plans.len(), 1);
        assert_eq!(then_plans[0].branch, "then");

        let else_plans = evaluate_event(
            &cfg,
            &event,
            &AutomationContext {
                app_properties: BTreeMap::from([
                    ("com.spotify.client|player state".into(), "paused".into()),
                    ("com.spotify.client|shuffling".into(), "true".into()),
                ]),
                plugin_conditions: BTreeMap::from([(
                    "kuranne/menu-action.menu.checked::File > Auto Save".into(),
                    json!(true),
                )]),
                ..Default::default()
            },
        );
        assert_eq!(else_plans.len(), 1);
        assert_eq!(else_plans[0].branch, "else");
    }

    #[test]
    fn enforces_expression_depth_and_token_limits() {
        let deep_parens = format!("{}1{}", "(".repeat(200), ")".repeat(200));
        let err_parens = validate_condition_expr(&deep_parens, 1).expect_err("deep parens must fail");
        assert!(err_parens.contains("nesting depth"), "got: {err_parens}");

        let deep_not = format!("{}1", "!".repeat(200));
        let err_not = validate_condition_expr(&deep_not, 1).expect_err("deep not must fail");
        assert!(err_not.contains("nesting depth"), "got: {err_not}");

        let too_many_tokens = vec!["1"; 600].join(" & ");
        let err_tok = validate_condition_expr(&too_many_tokens, 1).expect_err("too many tokens must fail");
        assert!(err_tok.contains("token count"), "got: {err_tok}");
    }

    #[test]
    fn browser_domain_condition_enforces_host_boundaries() {
        let cond = AutomationCondition {
            kind: COND_BROWSER_DOMAIN.into(),
            value: "youtube.com".into(),
            negate: false,
        };
        assert!(evaluate_condition(
            &cond,
            &AutomationContext {
                browser_domain: "https://music.youtube.com/watch?v=1".into(),
                ..Default::default()
            }
        ));
        for evil in [
            "https://evil-youtube.com/watch",
            "https://youtube.com.attacker.tld/",
            "https://untrusted.example/?ref=youtube.com",
            "https://youtube.com@evil.example/",
        ] {
            assert!(
                !evaluate_condition(
                    &cond,
                    &AutomationContext {
                        browser_domain: evil.into(),
                        ..Default::default()
                    }
                ),
                "must reject {evil}"
            );
        }
    }
}
