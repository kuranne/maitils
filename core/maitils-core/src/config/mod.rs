//! XDG Base Directory path resolution and per-module TOML configuration persistence.

mod model;
mod store;
mod xdg;

pub use model::{GeneralConfig, MuactlnConfig};
pub use store::ConfigStore;
pub use xdg::{
    config_directory, default_config_directory, general_config_path, legacy_config_path,
    module_config_path, modules_directory,
};
