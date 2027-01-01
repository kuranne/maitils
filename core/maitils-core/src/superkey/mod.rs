//! Super Key module configuration, types, and tap-vs-hold state machine.

mod engine;
mod model;

pub use engine::{SuperKeyChangeFlags, SuperKeyEngine};
pub use model::{
    LogicalKey, SuperKeyAction, SuperKeyActionKind, SuperKeyConfig, SuperKeyEventKind,
    SuperKeyStatus, TapAction, TriggerKey, MOD_ALT, MOD_CMD, MOD_CTRL, MOD_SHIFT,
};
