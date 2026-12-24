//! Removable, SHA-256 verified `.maitilsplugin` bundle management.

mod manager;
mod model;

pub use manager::PluginManager;
pub use model::{InstalledPluginInfo, PluginManifest, PluginPermission, PLUGIN_API_VERSION};
