//! Pure `Muactln` (*Music activate link*) parsing, matching, and transition state machine.

use serde_json::Value;

use crate::config::MuactlnConfig;

use super::model::{MediaEvent, MuactlnDecision, MuactlnStatus};

/// URL scheme used by WallpaperMachine deep links.
pub const WALLPAPER_MACHINE_SCHEME: &str = "wallpapermachine";

/// Bundle identifier checked before opening `wallpapermachine://` links.
pub const WALLPAPER_MACHINE_BUNDLE_ID: &str = "app.wallpapermachine";

/// Convenience prefix prepended when the user enters a bare numeric WallpaperMachine ID.
pub const WALLPAPER_MACHINE_PREFIX: &str = "wallpapermachine://apply?id=";

/// Supported browser bundle identifiers queried when `website_whitelist` is non-empty.
const SUPPORTED_BROWSERS: &[&str] = &[
    "com.google.Chrome",
    "com.google.Chrome.canary",
    "company.thebrowser.Browser",
    "com.brave.Browser",
    "com.microsoft.edgemac",
    "com.vivaldi.Vivaldi",
    "com.operasoftware.Opera",
    "com.apple.Safari",
    "com.apple.SafariTechnologyPreview",
];

/// Side-effect flags returned when updating `MuactlnEngine`'s active configuration.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ConfigChangeFlags {
    /// True when `enabled` flipped between on and off.
    pub enabled_changed: bool,
    /// True when `adapter_script` or `adapter_framework` changed.
    pub adapter_changed: bool,
}

/// Cached snapshot of the most recent media event so config edits apply immediately.
#[derive(Debug, Clone)]
struct LastObservedMedia {
    event: MediaEvent,
    localized_names: Vec<String>,
    browser_tab_url: Option<String>,
}

/// Returns true when `bundle_id` belongs to a browser supported for active-tab matching.
pub fn is_supported_browser(bundle_id: &str) -> bool {
    SUPPORTED_BROWSERS
        .iter()
        .any(|candidate| candidate.eq_ignore_ascii_case(bundle_id))
}

/// Parses one JSON media event record from MediaRemoteAdapter into a `MediaEvent`.
pub fn parse_media_event(json_line: &str) -> Option<MediaEvent> {
    let root: Value = serde_json::from_str(json_line).ok()?;
    let root_obj = root.as_object()?;
    let payload_obj = root_obj
        .get("payload")
        .and_then(Value::as_object)
        .unwrap_or(root_obj);

    if payload_obj.is_empty() {
        return Some(MediaEvent {
            is_empty: true,
            bundle_id: String::new(),
            parent_bundle_id: String::new(),
            is_playing: false,
        });
    }

    let parent_bundle_id = payload_obj
        .get("parentApplicationBundleIdentifier")
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_string();

    let bundle_id = payload_obj
        .get("bundleIdentifier")
        .and_then(Value::as_str)
        .map(String::from)
        .unwrap_or_else(|| parent_bundle_id.clone());

    let is_playing = payload_obj
        .get("playing")
        .and_then(Value::as_bool)
        .unwrap_or_else(|| {
            payload_obj
                .get("playbackRate")
                .and_then(Value::as_f64)
                .unwrap_or(0.0)
                > 0.0
        });

    Some(MediaEvent {
        is_empty: false,
        bundle_id,
        parent_bundle_id,
        is_playing,
    })
}

/// Normalizes a raw trigger link or bare numeric WallpaperMachine ID into `(url, scheme)`.
pub fn normalize_trigger_url(raw: &str) -> Option<(String, String)> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }

    if let Some((scheme, rest)) = trimmed.split_once("://") {
        if rest.is_empty() || !is_valid_scheme(scheme) {
            return None;
        }
        return Some((trimmed.to_string(), scheme.to_ascii_lowercase()));
    }

    // Preserve convenience shorthand where a bare numeric ID expands to a WallpaperMachine link.
    if trimmed.bytes().all(|b| b.is_ascii_digit()) {
        return Some((
            format!("{WALLPAPER_MACHINE_PREFIX}{trimmed}"),
            WALLPAPER_MACHINE_SCHEME.to_string(),
        ));
    }

    None
}

/// Normalizes a website whitelist entry into a lowercased host/domain substring.
pub fn normalize_website_entry(raw: &str) -> String {
    let lower = raw.trim().to_ascii_lowercase();
    let without_scheme = lower
        .strip_prefix("https://")
        .or_else(|| lower.strip_prefix("http://"))
        .unwrap_or(&lower);
    match without_scheme.split_once('/') {
        Some((host, _)) => host.to_string(),
        None => without_scheme.to_string(),
    }
}

/// Matches event bundle identifiers or localized app names against `whitelist` case-insensitively.
pub fn match_app_whitelist(
    bundle_id: &str,
    parent_bundle_id: &str,
    localized_names: &[String],
    whitelist: &[String],
) -> Option<String> {
    let candidates: Vec<&str> = [bundle_id, parent_bundle_id]
        .into_iter()
        .filter(|s| !s.is_empty())
        .collect();

    for allowed in whitelist {
        for candidate in &candidates {
            if candidate.eq_ignore_ascii_case(allowed) {
                return Some((*candidate).to_string());
            }
        }
        for name in localized_names {
            if name.to_lowercase() == allowed.to_lowercase() {
                return Some(name.clone());
            }
        }
    }
    None
}

/// Matches a browser active tab URL against `whitelist` entries case-insensitively.
pub fn match_website_whitelist(tab_url: &str, whitelist: &[String]) -> Option<String> {
    let lower_url = tab_url.to_lowercase();
    whitelist
        .iter()
        .find(|entry| !entry.is_empty() && lower_url.contains(&entry.to_lowercase()))
        .cloned()
}

/// Returns the required running application bundle ID for schemes that must not auto-launch their target.
pub fn required_running_bundle_id(scheme: &str) -> Option<String> {
    if scheme.eq_ignore_ascii_case(WALLPAPER_MACHINE_SCHEME) {
        Some(WALLPAPER_MACHINE_BUNDLE_ID.to_string())
    } else {
        None
    }
}

/// Stateful controller deciding when `Muactln` should schedule, cancel, or ignore trigger links.
#[derive(Debug, Clone)]
pub struct MuactlnEngine {
    config: MuactlnConfig,
    last_applied_url: Option<String>,
    last_event: Option<LastObservedMedia>,
    current_source_label: String,
    is_playing_now: bool,
    last_action_note: String,
}

impl MuactlnEngine {
    /// Creates a new engine initialized from `config`.
    pub fn new(config: MuactlnConfig) -> Self {
        let sanitized = config.sanitized();
        let initial_note = if sanitized.enabled {
            "Waiting for media event"
        } else {
            "Module disabled"
        };
        Self {
            config: sanitized,
            last_applied_url: None,
            last_event: None,
            current_source_label: "Idle".to_string(),
            is_playing_now: false,
            last_action_note: initial_note.to_string(),
        }
    }

    /// Returns the active sanitized module configuration.
    pub fn config(&self) -> &MuactlnConfig {
        &self.config
    }

    /// Returns the live status snapshot for UI display.
    pub fn status(&self) -> MuactlnStatus {
        MuactlnStatus {
            enabled: self.config.enabled,
            current_source_label: self.current_source_label.clone(),
            is_playing_now: self.is_playing_now,
            last_action_note: self.last_action_note.clone(),
        }
    }

    /// Replaces the active configuration and reports whether the shell must toggle or restart its stream.
    pub fn update_config(&mut self, config: MuactlnConfig) -> ConfigChangeFlags {
        let sanitized = config.sanitized();
        let was_enabled = self.config.enabled;
        let is_enabled = sanitized.enabled;
        let adapter_changed = self.config.adapter_script != sanitized.adapter_script
            || self.config.adapter_framework != sanitized.adapter_framework;

        self.config = sanitized;

        if was_enabled && !is_enabled {
            self.is_playing_now = false;
            self.current_source_label = "Idle".to_string();
            self.last_applied_url = None;
            self.last_event = None;
            self.last_action_note = "Module disabled".to_string();
        } else if !was_enabled && is_enabled {
            self.last_action_note = "Listening for media events".to_string();
        }

        ConfigChangeFlags {
            enabled_changed: was_enabled != is_enabled,
            adapter_changed,
        }
    }

    /// Returns the browser bundle ID to query when `event` may match `website_whitelist`.
    pub fn needs_browser_tab_lookup(
        &self,
        event: &MediaEvent,
        localized_names: &[String],
    ) -> Option<String> {
        if !self.config.enabled || event.is_empty || self.config.website_whitelist.is_empty() {
            return None;
        }
        if match_app_whitelist(
            &event.bundle_id,
            &event.parent_bundle_id,
            localized_names,
            &self.config.app_whitelist,
        )
        .is_some()
        {
            return None;
        }

        [event.bundle_id.as_str(), event.parent_bundle_id.as_str()]
            .into_iter()
            .find(|candidate| !candidate.is_empty() && is_supported_browser(candidate))
            .map(String::from)
    }

    /// Returns a browser bundle ID if the cached media event has no known tab URL yet and needs lookup.
    pub fn needs_browser_tab_lookup_for_last_event(&self) -> Option<String> {
        let cached = self.last_event.as_ref()?;
        if cached.browser_tab_url.is_some() {
            return None;
        }
        self.needs_browser_tab_lookup(&cached.event, &cached.localized_names)
    }

    /// Evaluates one media event using the configured transition delay.
    pub fn evaluate_event(
        &mut self,
        event: &MediaEvent,
        localized_names: &[String],
        browser_tab_url: Option<&str>,
    ) -> MuactlnDecision {
        if self.config.enabled {
            self.last_event = Some(LastObservedMedia {
                event: event.clone(),
                localized_names: localized_names.to_vec(),
                browser_tab_url: browser_tab_url.map(String::from),
            });
        }
        self.evaluate_internal(event, localized_names, browser_tab_url, false)
    }

    /// Re-evaluates the cached media event immediately (`delay_ms = 0`) so config edits apply right away.
    pub fn reevaluate_current_state(
        &mut self,
        updated_browser_tab_url: Option<&str>,
    ) -> MuactlnDecision {
        if !self.config.enabled {
            self.last_action_note = "Module disabled".to_string();
            return MuactlnDecision::Cancel {
                note: self.last_action_note.clone(),
            };
        }

        let Some(cached) = self.last_event.as_mut() else {
            return MuactlnDecision::NoOp;
        };

        if let Some(tab_url) = updated_browser_tab_url {
            cached.browser_tab_url = Some(tab_url.to_string());
        }

        let event = cached.event.clone();
        let names = cached.localized_names.clone();
        let tab_url = cached.browser_tab_url.clone();
        self.evaluate_internal(&event, &names, tab_url.as_deref(), true)
    }

    /// Builds an immediate (0ms delay) trigger decision for GUI test buttons.
    pub fn prepare_manual_trigger(&mut self, is_play: bool) -> MuactlnDecision {
        let raw = if is_play {
            &self.config.play_url
        } else {
            &self.config.pause_url
        };
        let Some((url, scheme)) = normalize_trigger_url(raw) else {
            let note = format!("Invalid {} URL", if is_play { "Play" } else { "Pause" });
            self.last_action_note = note.clone();
            return MuactlnDecision::Error { note };
        };

        MuactlnDecision::Schedule {
            url,
            delay_ms: 0,
            label: if is_play {
                "Manual Play".to_string()
            } else {
                "Manual Pause".to_string()
            },
            requires_running_bundle_id: required_running_bundle_id(&scheme),
        }
    }

    /// Records the result of executing a scheduled link trigger in the OS shell.
    pub fn record_trigger_outcome(
        &mut self,
        url: &str,
        label: &str,
        error: Option<&str>,
        skipped_not_running: bool,
    ) {
        if skipped_not_running {
            self.last_action_note = "Skipped: WallpaperMachine not running".to_string();
        } else if let Some(message) = error {
            self.last_action_note = format!("Open failed: {message}");
        } else {
            self.last_applied_url = Some(url.to_string());
            self.last_action_note = label.to_string();
        }
    }

    /// Adds a trimmed, deduplicated app entry to `app_whitelist`. Returns true when modified.
    pub fn add_app(&mut self, raw: &str) -> bool {
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            return false;
        }
        let exists = self
            .config
            .app_whitelist
            .iter()
            .any(|item| item.to_lowercase() == trimmed.to_lowercase());
        if exists {
            return false;
        }
        self.config.app_whitelist.push(trimmed.to_string());
        true
    }

    /// Removes an exact app entry from `app_whitelist`. Returns true when modified.
    pub fn remove_app(&mut self, entry: &str) -> bool {
        let before = self.config.app_whitelist.len();
        self.config.app_whitelist.retain(|item| item != entry);
        self.config.app_whitelist.len() != before
    }

    /// Normalizes and appends a website entry to `website_whitelist`. Returns true when modified.
    pub fn add_website(&mut self, raw: &str) -> bool {
        let normalized = normalize_website_entry(raw);
        if normalized.is_empty() {
            return false;
        }
        if self.config.website_whitelist.iter().any(|item| item == &normalized) {
            return false;
        }
        self.config.website_whitelist.push(normalized);
        true
    }

    /// Removes an exact website entry from `website_whitelist`. Returns true when modified.
    pub fn remove_website(&mut self, entry: &str) -> bool {
        let before = self.config.website_whitelist.len();
        self.config.website_whitelist.retain(|item| item != entry);
        self.config.website_whitelist.len() != before
    }

    /// Restores default URLs, delays, whitelists, and adapter paths while preserving `enabled`.
    pub fn reset_defaults(&mut self) -> ConfigChangeFlags {
        let mut defaults = MuactlnConfig::default();
        defaults.enabled = self.config.enabled;
        let flags = self.update_config(defaults);
        self.last_action_note = "Defaults restored".to_string();
        flags
    }

    /// Core evaluation shared by live media events and immediate post-config re-evaluation.
    fn evaluate_internal(
        &mut self,
        event: &MediaEvent,
        localized_names: &[String],
        browser_tab_url: Option<&str>,
        immediate: bool,
    ) -> MuactlnDecision {
        if !self.config.enabled {
            self.last_action_note = "Module disabled".to_string();
            return MuactlnDecision::Cancel {
                note: self.last_action_note.clone(),
            };
        }

        if event.is_empty {
            self.current_source_label = "None".to_string();
            self.is_playing_now = false;
            return self.schedule_transition(false, "No active media", immediate);
        }

        let matched = match_app_whitelist(
            &event.bundle_id,
            &event.parent_bundle_id,
            localized_names,
            &self.config.app_whitelist,
        )
        .or_else(|| {
            browser_tab_url.and_then(|url| {
                match_website_whitelist(url, &self.config.website_whitelist)
            })
        });

        self.current_source_label = matched.clone().unwrap_or_else(|| {
            if event.bundle_id.is_empty() {
                "Unknown".to_string()
            } else {
                event.bundle_id.clone()
            }
        });
        self.is_playing_now = event.is_playing;

        if let Some(source) = matched {
            return self.schedule_transition(event.is_playing, &source, immediate);
        }

        let pause_url = normalize_trigger_url(&self.config.pause_url).map(|(url, _)| url);
        if self.last_applied_url.is_some() && self.last_applied_url != pause_url {
            // Fall back to the pause link immediately when the active source ceases to match.
            return self.schedule_transition(false, "Non-whitelisted app", immediate);
        }

        let note = format!(
            "Ignored: {}",
            if event.bundle_id.is_empty() {
                "Unknown"
            } else {
                &event.bundle_id
            }
        );
        self.last_action_note = note.clone();
        MuactlnDecision::Cancel { note }
    }

    /// Computes a transition decision for play or pause state changes.
    fn schedule_transition(
        &mut self,
        should_play: bool,
        source: &str,
        immediate: bool,
    ) -> MuactlnDecision {
        let (raw_url, delay_secs) = if should_play {
            (&self.config.play_url, self.config.play_delay)
        } else {
            (&self.config.pause_url, self.config.pause_delay)
        };

        let Some((url, scheme)) = normalize_trigger_url(raw_url) else {
            let note = "Invalid URL".to_string();
            self.last_action_note = note.clone();
            return MuactlnDecision::Error { note };
        };

        if self.last_applied_url.as_deref() == Some(url.as_str()) {
            return MuactlnDecision::NoOp;
        }

        let delay_ms = if immediate {
            0
        } else {
            (delay_secs.max(0.0) * 1000.0).round() as u64
        };
        let label = format!("{} ({source})", if should_play { "Playing" } else { "Paused" });
        MuactlnDecision::Schedule {
            url,
            delay_ms,
            label,
            requires_running_bundle_id: required_running_bundle_id(&scheme),
        }
    }
}

/// Validates an RFC 3986 ASCII URL scheme prefix (`ALPHA *( ALPHA / DIGIT / "+" / "-" / "." )`).
fn is_valid_scheme(scheme: &str) -> bool {
    let mut bytes = scheme.bytes();
    let Some(first) = bytes.next() else {
        return false;
    };
    if !first.is_ascii_alphabetic() {
        return false;
    }
    bytes.all(|b| b.is_ascii_alphanumeric() || b == b'+' || b == b'-' || b == b'.')
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn normalizes_generic_and_wallpaper_urls() {
        assert_eq!(
            normalize_trigger_url("  3837239839  "),
            Some((
                "wallpapermachine://apply?id=3837239839".to_string(),
                "wallpapermachine".to_string()
            ))
        );
        assert_eq!(
            normalize_trigger_url("shortcuts://run-shortcut?name=Focus"),
            Some((
                "shortcuts://run-shortcut?name=Focus".to_string(),
                "shortcuts".to_string()
            ))
        );
        assert_eq!(
            normalize_trigger_url("https://example.com/hook"),
            Some(("https://example.com/hook".to_string(), "https".to_string()))
        );
        assert!(normalize_trigger_url("   ").is_none());
        assert!(normalize_trigger_url("not-a-url").is_none());
        assert!(normalize_trigger_url("bad scheme://x").is_none());
        assert!(normalize_trigger_url("https://").is_none());
    }

    #[test]
    fn checks_running_app_only_for_wallpaper_machine_scheme() {
        assert_eq!(
            required_running_bundle_id("wallpapermachine"),
            Some("app.wallpapermachine".to_string())
        );
        assert_eq!(required_running_bundle_id("shortcuts"), None);
        assert_eq!(required_running_bundle_id("https"), None);
    }

    #[test]
    fn parses_media_events_across_shapes() {
        let nested = r#"{"payload":{"bundleIdentifier":"com.spotify.client","playing":true}}"#;
        assert_eq!(
            parse_media_event(nested),
            Some(MediaEvent {
                is_empty: false,
                bundle_id: "com.spotify.client".to_string(),
                parent_bundle_id: String::new(),
                is_playing: true,
            })
        );

        let fallback =
            r#"{"parentApplicationBundleIdentifier":"com.google.Chrome","playbackRate":1.0}"#;
        assert_eq!(
            parse_media_event(fallback),
            Some(MediaEvent {
                is_empty: false,
                bundle_id: "com.google.Chrome".to_string(),
                parent_bundle_id: "com.google.Chrome".to_string(),
                is_playing: true,
            })
        );

        assert_eq!(
            parse_media_event(r#"{"payload":{}}"#),
            Some(MediaEvent {
                is_empty: true,
                bundle_id: String::new(),
                parent_bundle_id: String::new(),
                is_playing: false,
            })
        );
        assert!(parse_media_event("not json").is_none());
    }

    #[test]
    fn gates_browser_lookup_and_evaluates_transitions() {
        let mut config = MuactlnConfig::default();
        config.website_whitelist = vec!["youtube.com".to_string()];
        let mut engine = MuactlnEngine::new(config);

        let spotify = MediaEvent {
            is_empty: false,
            bundle_id: "com.spotify.client".to_string(),
            parent_bundle_id: String::new(),
            is_playing: true,
        };
        assert_eq!(engine.needs_browser_tab_lookup(&spotify, &[]), None);

        let chrome = MediaEvent {
            is_empty: false,
            bundle_id: "com.google.Chrome".to_string(),
            parent_bundle_id: String::new(),
            is_playing: true,
        };
        assert_eq!(
            engine.needs_browser_tab_lookup(&chrome, &[]),
            Some("com.google.Chrome".to_string())
        );

        let decision = engine.evaluate_event(&spotify, &[], None);
        assert_eq!(
            decision,
            MuactlnDecision::Schedule {
                url: "wallpapermachine://apply?id=3837239839".to_string(),
                delay_ms: 3000,
                label: "Playing (com.spotify.client)".to_string(),
                requires_running_bundle_id: Some("app.wallpapermachine".to_string()),
            }
        );

        engine.record_trigger_outcome(
            "wallpapermachine://apply?id=3837239839",
            "Playing (com.spotify.client)",
            None,
            false,
        );
        assert_eq!(engine.evaluate_event(&spotify, &[], None), MuactlnDecision::NoOp);

        // Non-whitelisted app after play wallpaper triggers fallback to pause link.
        let other = MediaEvent {
            is_empty: false,
            bundle_id: "com.example.other".to_string(),
            parent_bundle_id: String::new(),
            is_playing: true,
        };
        assert_eq!(
            engine.evaluate_event(&other, &[], None),
            MuactlnDecision::Schedule {
                url: "wallpapermachine://apply?id=2718086334".to_string(),
                delay_ms: 3000,
                label: "Paused (Non-whitelisted app)".to_string(),
                requires_running_bundle_id: Some("app.wallpapermachine".to_string()),
            }
        );
    }

    #[test]
    fn reevaluates_immediately_after_config_changes() {
        let mut engine = MuactlnEngine::new(MuactlnConfig::default());
        let spotify = MediaEvent {
            is_empty: false,
            bundle_id: "com.spotify.client".to_string(),
            parent_bundle_id: String::new(),
            is_playing: true,
        };

        // Record Spotify as actively playing.
        let _ = engine.evaluate_event(&spotify, &[], None);
        engine.record_trigger_outcome(
            "wallpapermachine://apply?id=3837239839",
            "Playing (com.spotify.client)",
            None,
            false,
        );

        // Changing play_url while playing fires immediately with delay_ms = 0.
        let mut updated = engine.config().clone();
        updated.play_url = "https://example.com/instant".to_string();
        let flags = engine.update_config(updated);
        assert!(!flags.enabled_changed);
        assert!(!flags.adapter_changed);
        assert_eq!(
            engine.reevaluate_current_state(None),
            MuactlnDecision::Schedule {
                url: "https://example.com/instant".to_string(),
                delay_ms: 0,
                label: "Playing (com.spotify.client)".to_string(),
                requires_running_bundle_id: None,
            }
        );
        engine.record_trigger_outcome(
            "https://example.com/instant",
            "Playing (com.spotify.client)",
            None,
            false,
        );

        // Removing the active app from whitelist immediately falls back to pause_url.
        assert!(engine.remove_app("com.spotify.client"));
        assert_eq!(
            engine.reevaluate_current_state(None),
            MuactlnDecision::Schedule {
                url: "wallpapermachine://apply?id=2718086334".to_string(),
                delay_ms: 0,
                label: "Paused (Non-whitelisted app)".to_string(),
                requires_running_bundle_id: Some("app.wallpapermachine".to_string()),
            }
        );
        engine.record_trigger_outcome(
            "wallpapermachine://apply?id=2718086334",
            "Paused (Non-whitelisted app)",
            None,
            false,
        );

        // Adding a playing app to whitelist immediately fires play_url.
        assert!(engine.add_app("com.spotify.client"));
        assert_eq!(
            engine.reevaluate_current_state(None),
            MuactlnDecision::Schedule {
                url: "https://example.com/instant".to_string(),
                delay_ms: 0,
                label: "Playing (com.spotify.client)".to_string(),
                requires_running_bundle_id: None,
            }
        );

        // Adding a website while Chrome is playing requests a browser lookup and applies immediately.
        let chrome = MediaEvent {
            is_empty: false,
            bundle_id: "com.google.Chrome".to_string(),
            parent_bundle_id: String::new(),
            is_playing: true,
        };
        let _ = engine.evaluate_event(&chrome, &[], None);
        assert!(engine.add_website("youtube.com"));
        assert_eq!(
            engine.needs_browser_tab_lookup_for_last_event(),
            Some("com.google.Chrome".to_string())
        );
        assert_eq!(
            engine.reevaluate_current_state(Some("https://www.youtube.com/watch?v=1")),
            MuactlnDecision::Schedule {
                url: "https://example.com/instant".to_string(),
                delay_ms: 0,
                label: "Playing (youtube.com)".to_string(),
                requires_running_bundle_id: None,
            }
        );

        // Changing adapter_script flags restart needed.
        let mut new_adapter = engine.config().clone();
        new_adapter.adapter_script = "/custom/adapter.pl".to_string();
        assert!(engine.update_config(new_adapter).adapter_changed);
    }

    #[test]
    fn normalizes_websites_and_handles_disable_transition() {
        assert_eq!(
            normalize_website_entry("  HTTPS://YouTube.com/watch?v=1  "),
            "youtube.com"
        );
        let mut engine = MuactlnEngine::new(MuactlnConfig::default());
        assert!(engine.add_website("https://Music.YouTube.com/"));
        assert!(!engine.add_website("music.youtube.com"));
        assert!(engine.remove_website("music.youtube.com"));
        assert!(!engine.remove_website("music.youtube.com"));

        let mut disabled = engine.config().clone();
        disabled.enabled = false;
        assert!(engine.update_config(disabled).enabled_changed);
        assert_eq!(engine.status().last_action_note, "Module disabled");

        let play_event = MediaEvent {
            is_empty: false,
            bundle_id: "com.spotify.client".to_string(),
            parent_bundle_id: String::new(),
            is_playing: true,
        };
        assert!(matches!(
            engine.evaluate_event(&play_event, &[], None),
            MuactlnDecision::Cancel { .. }
        ));
    }
}
