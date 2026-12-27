//! Removable, SHA-256 verified `.maitilsplugin` bundle management and `libloading` host loader.

mod crash_guard;
mod loader;
mod manager;
mod model;

pub use crash_guard::{InFlightPlugin, PluginCrashGuard, QuarantinedPlugin};
pub use loader::NativePluginLoader;
pub use manager::{resolve_manifest_path, PluginManager};
pub use model::{
    parse_manifest_toml, AdditionalAppExtension, AppExtensionManifest, InstalledPluginInfo,
    PluginManifest, PluginPermission, PLUGIN_API_VERSION,
};
