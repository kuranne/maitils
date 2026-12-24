//! Removable, SHA-256 verified `.maitilsplugin` bundle management and `libloading` host loader.

mod loader;
mod manager;
mod model;

pub use loader::NativePluginLoader;
pub use manager::PluginManager;
pub use model::{
    parse_manifest_toml, InstalledPluginInfo, PluginManifest, PluginPermission, PLUGIN_API_VERSION,
};
