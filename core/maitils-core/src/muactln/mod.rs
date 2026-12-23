//! `Muactln` (*Music activate link*) domain types and state machine.

mod engine;
mod model;

pub use engine::{
    is_supported_browser, match_app_whitelist, match_website_whitelist, normalize_trigger_url,
    normalize_website_entry, parse_media_event, required_running_bundle_id, ConfigChangeFlags,
    MuactlnEngine, WALLPAPER_MACHINE_BUNDLE_ID, WALLPAPER_MACHINE_PREFIX, WALLPAPER_MACHINE_SCHEME,
};
pub use model::{MediaEvent, MuactlnDecision, MuactlnStatus};
