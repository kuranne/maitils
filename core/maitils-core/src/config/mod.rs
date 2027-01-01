//! XDG Base Directory path resolution and per-module TOML configuration persistence.

mod model;
pub(crate) mod store;
mod xdg;

pub use model::{
    GeneralConfig, HookLink, MuactlnConfig, DEFAULT_ADAPTER_FRAMEWORK, DEFAULT_ADAPTER_SCRIPT,
};
pub use store::ConfigStore;
pub use xdg::{
    clipboard_blobs_directory, clipboard_data_directory, clipboard_history_path, config_directory,
    data_directory, default_config_directory, default_data_directory, general_config_path,
    legacy_config_path, legacy_muactln_module_path, legacy_music_action_module_path,
    module_config_path, modules_directory, resolve_windows_config_dir, resolve_windows_data_dir,
    plugins_directory,
};
