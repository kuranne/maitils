//! `Music Action` (formerly `Muactln`) domain types and state machine.

mod engine;
mod model;

pub use engine::{
    domain_matches_host, is_supported_browser, match_app_whitelist, match_website_whitelist,
    normalize_trigger_url, normalize_website_entry, parse_media_event, ConfigChangeFlags,
    MuactlnEngine,
};
pub use model::{MediaEvent, MuactlnDecision, MuactlnStatus, ScheduledHookLink};
