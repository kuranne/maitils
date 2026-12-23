//! Configuration, entry models, and DTOs for the `Clipboard` module.

use serde::{Deserialize, Serialize};

use crate::superkey::{MOD_ALT, MOD_SHIFT};

/// Header comments prepended when writing `modules/clipboard.toml`.
pub const CLIPBOARD_HEADER_COMMENTS: &str =
    "# Clipboard (Maccy + Always-on FIFO Sequential Paste) configuration.\n# Changes saved to this file take effect immediately.\n\n";

/// Default macOS virtual key code for `V`.
pub const KEY_CODE_V: u16 = 9;

/// Default macOS virtual key code for `R`.
pub const KEY_CODE_R: u16 = 15;

/// Default password manager bundle IDs ignored for security.
pub const DEFAULT_IGNORED_APPS: &[&str] = &[
    "com.1password.1password",
    "com.bitwarden.desktop",
    "com.apple.keychainaccess",
    "org.keepassxc.keepassxc",
];

/// Dequeue order for Always-on Sequential Paste.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SequentialMode {
    /// First-In, First-Out: oldest queued item pastes first (`#1`).
    #[default]
    Fifo,
    /// Last-In, First-Out: newest queued item pastes first (`#1`).
    Lifo,
}

impl SequentialMode {
    /// Returns the short uppercase label (`"FIFO"` or `"LIFO"`).
    pub fn label(self) -> &'static str {
        match self {
            Self::Fifo => "FIFO",
            Self::Lifo => "LIFO",
        }
    }
}

/// Configurable global hotkey binding using Maitils modifier bitmasks.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct HotkeyBinding {
    /// macOS virtual key code (for example, `9` for `V`).
    pub key_code: u16,
    /// Modifier bitmask (`MOD_CTRL=1, MOD_ALT=2, MOD_CMD=4, MOD_SHIFT=8`).
    pub modifiers: u8,
    /// Human-readable display label (for example, `"⌥V"`).
    pub display: String,
    /// Whether this hotkey is registered globally.
    pub enabled: bool,
}

impl Default for HotkeyBinding {
    fn default() -> Self {
        Self::popup_default()
    }
}

impl HotkeyBinding {
    /// Default hotkey (`⌥V`) for toggling the clipboard history popup.
    pub fn popup_default() -> Self {
        Self {
            key_code: KEY_CODE_V,
            modifiers: MOD_ALT,
            display: "⌥V".to_string(),
            enabled: true,
        }
    }

    /// Default hotkey (`⌥⇧V`) for pasting the next item in FIFO order.
    pub fn fifo_paste_default() -> Self {
        Self {
            key_code: KEY_CODE_V,
            modifiers: MOD_ALT | MOD_SHIFT,
            display: "⌥⇧V".to_string(),
            enabled: true,
        }
    }

    /// Default hotkey (`⌥⇧R`) for clearing the Always-on FIFO queue.
    pub fn fifo_clear_default() -> Self {
        Self {
            key_code: KEY_CODE_R,
            modifiers: MOD_ALT | MOD_SHIFT,
            display: "⌥⇧R".to_string(),
            enabled: true,
        }
    }
}

/// Configuration for the `Clipboard` module stored in `modules/clipboard.toml`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct ClipboardConfig {
    /// Whether clipboard monitoring and hotkeys are active.
    pub enabled: bool,
    /// Dequeue order (`fifo` or `lifo`) for Always-on Sequential Paste.
    pub sequential_mode: SequentialMode,
    /// Maximum number of unpinned history items retained (`10..=2000`).
    pub max_history: usize,
    /// Maximum UTF-8 byte length stored inline for text entries (`1024..=10_485_760`).
    pub max_text_bytes: usize,
    /// Maximum image byte size saved to disk (`0..=52_428_800`; `0` disables image blobs).
    pub max_image_bytes: usize,
    /// Whether bitmap/screenshot images are stored under `blobs/` when under `max_image_bytes`.
    pub store_images: bool,
    /// Whether history metadata is persisted to disk (`$XDG_DATA_HOME/maitils/clipboard/`).
    pub persist_history: bool,
    /// Lightweight `changeCount` polling interval in milliseconds (`150..=5000`).
    pub poll_interval_ms: u64,
    /// Bundle identifiers excluded from clipboard recording (e.g. password managers).
    pub ignored_apps: Vec<String>,
    /// Global shortcut that opens the Maccy-style history popup.
    pub popup_hotkey: HotkeyBinding,
    /// Global shortcut that pastes the oldest unpasted item (Always-on FIFO).
    pub fifo_paste_hotkey: HotkeyBinding,
    /// Global shortcut that clears the pending FIFO queue.
    pub fifo_clear_hotkey: HotkeyBinding,
}

impl Default for ClipboardConfig {
    fn default() -> Self {
        Self {
            enabled: true,
            sequential_mode: SequentialMode::Fifo,
            max_history: 200,
            max_text_bytes: 262_144,
            max_image_bytes: 5_242_880,
            store_images: true,
            persist_history: true,
            poll_interval_ms: 400,
            ignored_apps: DEFAULT_IGNORED_APPS
                .iter()
                .map(|s| (*s).to_string())
                .collect(),
            popup_hotkey: HotkeyBinding::popup_default(),
            fifo_paste_hotkey: HotkeyBinding::fifo_paste_default(),
            fifo_clear_hotkey: HotkeyBinding::fifo_clear_default(),
        }
    }
}

impl ClipboardConfig {
    /// Clamps numeric settings into safe operational bounds.
    pub fn sanitized(mut self) -> Self {
        self.max_history = self.max_history.clamp(10, 2000);
        self.max_text_bytes = self.max_text_bytes.clamp(1024, 10_485_760);
        self.max_image_bytes = self.max_image_bytes.min(52_428_800);
        self.poll_interval_ms = self.poll_interval_ms.clamp(150, 5000);
        self
    }

    /// Serializes `ClipboardConfig` as flat TOML for `modules/clipboard.toml`.
    pub fn to_toml_string(&self) -> Result<String, toml::ser::Error> {
        let body = toml::to_string_pretty(self)?;
        Ok(format!("{CLIPBOARD_HEADER_COMMENTS}{body}"))
    }

    /// Parses and sanitizes `ClipboardConfig` from `modules/clipboard.toml` text.
    pub fn from_toml_str(input: &str) -> Result<Self, toml::de::Error> {
        let parsed: Self = toml::from_str(input)?;
        Ok(parsed.sanitized())
    }
}

/// Stored payload for one clipboard history entry.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum ClipboardItemKind {
    /// UTF-8 plain text stored inline up to `max_text_bytes`.
    Text {
        /// Full copied text content.
        content: String,
        /// Length in UTF-8 bytes.
        byte_len: usize,
    },
    /// Zero-copy file path references (supports any file type or folder without duplicating bytes).
    Files {
        /// Absolute file paths copied from Finder or other apps.
        paths: Vec<String>,
    },
    /// Capped image blob saved under `$XDG_DATA_HOME/maitils/clipboard/blobs/`.
    Image {
        /// File name inside `blobs/` (e.g. `<hash>.png`).
        blob_file: String,
        /// MIME type string (e.g. `image/png`).
        mime: String,
        /// Raw blob size in bytes.
        byte_len: usize,
    },
}

/// Persisted clipboard entry record.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ClipboardEntry {
    /// Monotonically increasing entry identifier.
    pub id: u64,
    /// Creation/update timestamp as Unix epoch milliseconds.
    pub created_unix_ms: u64,
    /// Optional bundle identifier of the source app.
    pub source_app: Option<String>,
    /// Whether this entry is pinned (excluded from overflow eviction and clear-history).
    pub pinned: bool,
    /// Stable deduplication key derived from payload content.
    pub dedupe_key: String,
    /// Concise single-line display summary.
    pub preview: String,
    /// Payload content or reference metadata.
    pub payload: ClipboardItemKind,
}

/// Lightweight view model sent to the Maccy-style popup and settings UI.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ClipboardEntryView {
    /// Unique entry identifier.
    pub id: u64,
    /// Timestamp as Unix epoch milliseconds.
    pub created_unix_ms: u64,
    /// Optional source app bundle identifier.
    pub source_app: Option<String>,
    /// Whether the entry is pinned.
    pub pinned: bool,
    /// Concise single-line display text.
    pub preview: String,
    /// Kind label (`"text"`, `"files"`, or `"image"`).
    pub kind_label: String,
    /// Payload byte size (`0` for file references).
    pub byte_len: usize,
    /// 1-based FIFO queue position when queued for sequential paste (`#1`, `#2`, ...).
    pub fifo_position: Option<usize>,
    /// File paths when `kind_label == "files"`.
    pub file_paths: Vec<String>,
    /// Resolved absolute path to the cached image blob when `kind_label == "image"`.
    pub image_path: Option<String>,
}

/// Live summary status displayed in Feature Hub and settings UI.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ClipboardStatus {
    /// Whether the module is enabled.
    pub enabled: bool,
    /// Active sequential paste mode (`fifo` or `lifo`).
    pub sequential_mode: SequentialMode,
    /// Total entries stored in history.
    pub item_count: usize,
    /// Number of pinned entries.
    pub pinned_count: usize,
    /// Number of items remaining in the Always-on FIFO queue.
    pub fifo_count: usize,
    /// Human-readable description of the most recent clipboard event.
    pub last_event_note: String,
}

/// Result returned when requesting a paste (either from FIFO or popup selection).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum ClipboardAction {
    /// Paste the contained entry via the native OS pasteboard.
    Paste {
        /// Entry to restore onto the pasteboard.
        entry: ClipboardEntry,
        /// Resolved absolute path to the image blob, if `entry` is an image.
        resolved_image_path: Option<String>,
        /// Status message describing the paste action.
        note: String,
    },
    /// Nothing was available to paste.
    Empty {
        /// Human-readable explanation.
        note: String,
    },
}
