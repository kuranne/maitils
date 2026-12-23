//! Maccy-style clipboard history with Always-on FIFO Sequential Paste.

mod engine;
mod model;

pub use engine::{ClipboardChangeFlags, ClipboardEngine};
pub use model::{
    ClipboardAction, ClipboardConfig, ClipboardEntry, ClipboardEntryView, ClipboardItemKind,
    ClipboardStatus, HotkeyBinding, SequentialMode,
};
