//! Configuration, status, and zero-allocation event/action types for `Super Key`.

use serde::{Deserialize, Serialize};

/// Header comments prepended when writing `modules/superkey.toml`.
pub const SUPERKEY_HEADER_COMMENTS: &str =
    "# Super Key module configuration.\n# Changes saved to this file take effect immediately.\n\n";

/// Bit flag for the Control modifier (`⌃`).
pub const MOD_CTRL: u8 = 1 << 0;

/// Bit flag for the Option/Alt modifier (`⌥`).
pub const MOD_ALT: u8 = 1 << 1;

/// Bit flag for the Command/Meta modifier (`⌘`).
pub const MOD_CMD: u8 = 1 << 2;

/// Bit flag for the Shift modifier (`⇧`).
pub const MOD_SHIFT: u8 = 1 << 3;

/// Minimum allowed quick-tap threshold in milliseconds.
pub const MIN_TAP_TIMEOUT_MS: u64 = 50;

/// Maximum allowed quick-tap threshold in milliseconds.
pub const MAX_TAP_TIMEOUT_MS: u64 = 1000;

/// Physical key repurposed as the Super Key modifier when held.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum TriggerKey {
    /// Right Option key (`⌥`), keeping Caps Lock free for EN/TH language switching.
    #[default]
    RightOption,
    /// Right Command key (`⌘`).
    RightCommand,
    /// Right Control key (`⌃`).
    RightControl,
    /// Left Control key (`⌃`).
    LeftControl,
    /// Caps Lock key (remapped to F18 via `hidutil` on macOS while enabled).
    CapsLock,
}

/// Platform-agnostic logical key identifier decoupled from OS-specific virtual key codes (`M-05`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum LogicalKey {
    Escape,
    CapsLock,
    RightOption,
    RightCommand,
    RightControl,
    LeftControl,
}

impl LogicalKey {
    /// Returns the macOS Carbon virtual key code (`CGKeyCode`).
    pub const fn macos_key_code(self) -> u16 {
        match self {
            LogicalKey::Escape => 53,
            LogicalKey::CapsLock => 57,
            LogicalKey::RightOption => 61,
            LogicalKey::RightCommand => 54,
            LogicalKey::RightControl => 62,
            LogicalKey::LeftControl => 59,
        }
    }

    /// Returns the Windows Win32 virtual key code (`VK_*`).
    pub const fn windows_vk_code(self) -> u16 {
        match self {
            LogicalKey::Escape => 0x1B,       // VK_ESCAPE
            LogicalKey::CapsLock => 0x14,     // VK_CAPITAL
            LogicalKey::RightOption => 0xA5,  // VK_RMENU
            LogicalKey::RightCommand => 0x5C, // VK_RWIN
            LogicalKey::RightControl => 0xA3, // VK_RCONTROL
            LogicalKey::LeftControl => 0xA2,  // VK_LCONTROL
        }
    }

    /// Returns the Linux `input-event-codes.h` evdev key code (`KEY_*`).
    pub const fn linux_evdev_code(self) -> u16 {
        match self {
            LogicalKey::Escape => 1,        // KEY_ESC
            LogicalKey::CapsLock => 58,     // KEY_CAPSLOCK
            LogicalKey::RightOption => 100, // KEY_RIGHTALT
            LogicalKey::RightCommand => 126,// KEY_RIGHTMETA
            LogicalKey::RightControl => 97, // KEY_RIGHTCTRL
            LogicalKey::LeftControl => 29,  // KEY_LEFTCTRL
        }
    }

    /// Returns the USB HID Keyboard/Keypad Usage ID (page `0x07`).
    pub const fn usb_hid_usage(self) -> u16 {
        match self {
            LogicalKey::Escape => 0x29,
            LogicalKey::CapsLock => 0x39,
            LogicalKey::RightOption => 0xE6,
            LogicalKey::RightCommand => 0xE7,
            LogicalKey::RightControl => 0xE4,
            LogicalKey::LeftControl => 0xE0,
        }
    }
}

impl TriggerKey {
    /// Returns the platform-agnostic logical key represented by this trigger.
    pub const fn logical_key(self) -> LogicalKey {
        match self {
            TriggerKey::RightOption => LogicalKey::RightOption,
            TriggerKey::RightCommand => LogicalKey::RightCommand,
            TriggerKey::RightControl => LogicalKey::RightControl,
            TriggerKey::LeftControl => LogicalKey::LeftControl,
            TriggerKey::CapsLock => LogicalKey::CapsLock,
        }
    }

    /// Returns the macOS virtual key code monitored by `CGEventTap`.
    pub fn macos_key_code(self) -> u16 {
        match self {
            // Caps Lock is remapped to F18 at HID level so the LED and input source do not toggle.
            TriggerKey::CapsLock => 79,
            other => other.logical_key().macos_key_code(),
        }
    }

    /// Returns the Windows Win32 virtual key code (`VK_*`) for this trigger.
    pub fn windows_vk_code(self) -> u16 {
        self.logical_key().windows_vk_code()
    }

    /// Returns the Linux evdev key code (`KEY_*`) for this trigger.
    pub fn linux_evdev_code(self) -> u16 {
        self.logical_key().linux_evdev_code()
    }

    /// Returns true when macOS should apply a temporary HID remap while this trigger is active.
    pub fn uses_hid_remap(self) -> bool {
        matches!(self, TriggerKey::CapsLock)
    }
}

/// Action emitted when the Super Key is tapped briefly without pressing another key.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum TapAction {
    /// Emit Escape (`kVK_Escape`).
    #[default]
    Escape,
    /// Emit Caps Lock (`kVK_CapsLock`).
    CapsLock,
    /// Emit nothing on tap.
    None,
}

impl TapAction {
    /// Returns the platform-agnostic logical key synthesized for a quick tap, if any.
    pub const fn logical_key(self) -> Option<LogicalKey> {
        match self {
            TapAction::Escape => Some(LogicalKey::Escape),
            TapAction::CapsLock => Some(LogicalKey::CapsLock),
            TapAction::None => None,
        }
    }

    /// Returns the macOS virtual key code synthesized for a quick tap, if any.
    pub fn macos_key_code(self) -> Option<u16> {
        self.logical_key().map(LogicalKey::macos_key_code)
    }

    /// Returns the Windows virtual key code synthesized for a quick tap, if any.
    pub fn windows_vk_code(self) -> Option<u16> {
        self.logical_key().map(LogicalKey::windows_vk_code)
    }

    /// Returns the Linux evdev key code synthesized for a quick tap, if any.
    pub fn linux_evdev_code(self) -> Option<u16> {
        self.logical_key().map(LogicalKey::linux_evdev_code)
    }

    /// Returns the key code for the current target OS.
    pub fn platform_key_code(self) -> Option<u16> {
        #[cfg(target_os = "windows")]
        {
            self.windows_vk_code()
        }
        #[cfg(target_os = "linux")]
        {
            self.linux_evdev_code()
        }
        #[cfg(not(any(target_os = "windows", target_os = "linux")))]
        {
            self.macos_key_code()
        }
    }
}

/// Configuration for the `Super Key` module stored in `modules/superkey.toml`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct SuperKeyConfig {
    /// Whether the Super Key module actively intercepts keyboard events.
    pub enabled: bool,
    /// Physical key acting as Super when held.
    pub trigger_key: TriggerKey,
    /// Include Shift (`⇧`) in the injected chord (`⌃⌥⇧⌘` Hyper instead of `⌃⌥⌘` Super).
    pub include_shift: bool,
    /// Key emitted when the trigger key is tapped quickly without chording.
    pub tap_action: TapAction,
    /// Maximum press duration in milliseconds treated as a tap (`50..=1000`).
    pub tap_timeout_ms: u64,
}

impl Default for SuperKeyConfig {
    fn default() -> Self {
        Self {
            enabled: true,
            trigger_key: TriggerKey::RightOption,
            // Leave Shift out by default so users can combine Super+Shift+<key> (e.g. FIFO paste).
            include_shift: false,
            tap_action: TapAction::Escape,
            tap_timeout_ms: 250,
        }
    }
}

impl SuperKeyConfig {
    /// Clamps numeric fields into safe operational bounds.
    pub fn sanitized(mut self) -> Self {
        self.tap_timeout_ms = self
            .tap_timeout_ms
            .clamp(MIN_TAP_TIMEOUT_MS, MAX_TAP_TIMEOUT_MS);
        self
    }

    /// Serializes `SuperKeyConfig` as flat top-level keys in `modules/superkey.toml`.
    pub fn to_toml_string(&self) -> Result<String, toml::ser::Error> {
        let body = toml::to_string_pretty(self)?;
        Ok(format!("{SUPERKEY_HEADER_COMMENTS}{body}"))
    }

    /// Parses and sanitizes `SuperKeyConfig` from `modules/superkey.toml` text.
    pub fn from_toml_str(input: &str) -> Result<Self, toml::de::Error> {
        let parsed: Self = toml::from_str(input)?;
        Ok(parsed.sanitized())
    }
}

/// Live status snapshot exposed to the native UI.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SuperKeyStatus {
    /// Whether the module is enabled.
    pub enabled: bool,
    /// True while the trigger key is currently held down.
    pub is_held: bool,
    /// True once another key has been pressed during the current hold.
    pub is_chord_active: bool,
    /// Human-readable description of the most recent state transition.
    pub last_event_note: String,
}

/// Low-level keyboard events forwarded from the OS event tap.
#[repr(u8)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SuperKeyEventKind {
    /// Configured trigger key pressed down.
    TriggerDown = 0,
    /// Configured trigger key released.
    TriggerUp = 1,
    /// Any non-trigger regular key pressed down.
    OtherKeyDown = 2,
    /// Any non-trigger regular key released.
    OtherKeyUp = 3,
    /// Any non-trigger modifier key changed state (e.g., physical Shift).
    OtherModifierChanged = 4,
}

impl SuperKeyEventKind {
    /// Converts a raw C-ABI byte into a `SuperKeyEventKind`.
    pub fn from_u8(value: u8) -> Option<Self> {
        match value {
            0 => Some(Self::TriggerDown),
            1 => Some(Self::TriggerUp),
            2 => Some(Self::OtherKeyDown),
            3 => Some(Self::OtherKeyUp),
            4 => Some(Self::OtherModifierChanged),
            _ => None,
        }
    }
}

/// Action kind returned synchronously on the keyboard event tap hot path.
#[repr(u8)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SuperKeyActionKind {
    /// Allow the event through unchanged.
    PassThrough = 0,
    /// Drop the event without emitting replacement keys.
    Suppress = 1,
    /// Add `modifier_mask` bits onto the forwarded event flags.
    InjectModifiers = 2,
    /// Suppress the event and synthesize a press/release of `tap_key_code`.
    EmitTapKey = 3,
}

/// Value-type decision returned by `SuperKeyEngine` with zero heap allocation.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SuperKeyAction {
    /// Action the native event tap should perform.
    pub kind: SuperKeyActionKind,
    /// Modifier bitmask (`MOD_CTRL | MOD_ALT | MOD_CMD [| MOD_SHIFT]`).
    pub modifier_mask: u8,
    /// Platform-native virtual key code to synthesize when `kind == EmitTapKey`.
    pub tap_key_code: u16,
    /// Platform-agnostic logical key to synthesize when `kind == EmitTapKey`.
    pub tap_key: Option<LogicalKey>,
}

impl SuperKeyAction {
    /// Passes the incoming OS event through unchanged.
    pub const PASS_THROUGH: Self = Self {
        kind: SuperKeyActionKind::PassThrough,
        modifier_mask: 0,
        tap_key_code: 0,
        tap_key: None,
    };

    /// Drops the incoming OS event.
    pub const SUPPRESS: Self = Self {
        kind: SuperKeyActionKind::Suppress,
        modifier_mask: 0,
        tap_key_code: 0,
        tap_key: None,
    };

    /// Constructs a modifier-injection action.
    pub const fn inject_modifiers(modifier_mask: u8) -> Self {
        Self {
            kind: SuperKeyActionKind::InjectModifiers,
            modifier_mask,
            tap_key_code: 0,
            tap_key: None,
        }
    }

    /// Constructs a synthetic quick-tap key emission action from a logical key.
    pub fn emit_tap_action(action: TapAction) -> Option<Self> {
        let logical = action.logical_key()?;
        let code = action.platform_key_code()?;
        Some(Self {
            kind: SuperKeyActionKind::EmitTapKey,
            modifier_mask: 0,
            tap_key_code: code,
            tap_key: Some(logical),
        })
    }

    /// Constructs a synthetic quick-tap key emission action.
    pub const fn emit_tap_key(tap_key_code: u16) -> Self {
        Self {
            kind: SuperKeyActionKind::EmitTapKey,
            modifier_mask: 0,
            tap_key_code,
            tap_key: match tap_key_code {
                53 => Some(LogicalKey::Escape),
                57 => Some(LogicalKey::CapsLock),
                _ => None,
            },
        }
    }
}
