//! Data transfer types produced and consumed by `MuactlnEngine`.

use serde::{Deserialize, Serialize};

/// Normalized media state event extracted from a platform media listener payload.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MediaEvent {
    /// True when the platform reported no active media session.
    pub is_empty: bool,
    /// Primary application bundle identifier or executable name.
    pub bundle_id: String,
    /// Parent application bundle identifier when playback originates in a helper process.
    pub parent_bundle_id: String,
    /// Whether playback is currently active.
    pub is_playing: bool,
}

/// Live runtime status snapshot exposed to the native UI.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MuactlnStatus {
    /// Whether the module is enabled.
    pub enabled: bool,
    /// Display label of the most recent active or matched media source.
    pub current_source_label: String,
    /// Whether playback is currently active.
    pub is_playing_now: bool,
    /// Human-readable description of the most recent decision or event.
    pub last_action_note: String,
}

/// Single normalized trigger link scheduled at a specific delay offset in milliseconds.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ScheduledHookLink {
    /// Normalized target URL ready for the OS shell to open.
    pub url: String,
    /// Total delay in milliseconds (base Play/Pause delay + per-link delay).
    pub delay_ms: u64,
}

/// Action returned by `MuactlnEngine` for the native OS shell to execute.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum MuactlnDecision {
    /// No OS action is needed (for example, the target link is already active).
    NoOp,
    /// Cancel any pending delayed trigger and display `note`.
    Cancel {
        /// Status message explaining why pending work was cancelled.
        note: String,
    },
    /// Schedule opening one or more links at their respective millisecond delays.
    Schedule {
        /// Canonical signature (single URL or multi-link batch signature) used for deduplication.
        url: String,
        /// Delay in milliseconds for the first scheduled link.
        delay_ms: u64,
        /// All scheduled links with their individual millisecond delays.
        #[serde(default)]
        links: Vec<ScheduledHookLink>,
        /// Status label recorded when the trigger succeeds.
        label: String,
        /// Optional watch list: at least one app must be running before opening links (empty = always run).
        requires_any_running_apps: Vec<String>,
    },
    /// Report an invalid configuration or trigger error without opening any link.
    Error {
        /// Human-readable error message.
        note: String,
    },
}
