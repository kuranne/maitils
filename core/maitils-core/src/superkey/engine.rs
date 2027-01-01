//! Tap-vs-hold state machine for the `Super Key` module.

use super::model::{
    SuperKeyAction, SuperKeyConfig, SuperKeyEventKind, SuperKeyStatus, MOD_ALT, MOD_CMD, MOD_CTRL,
    MOD_SHIFT,
};

/// Side-effect flags returned when updating `SuperKeyEngine`'s configuration.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SuperKeyChangeFlags {
    /// True when `enabled` toggled between on and off.
    pub enabled_changed: bool,
    /// True when `trigger_key` changed and the OS tap / HID remap must reconfigure.
    pub trigger_key_changed: bool,
}

/// Internal hold lifecycle state.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum HoldState {
    Idle,
    Pressed { pressed_at_ms: u64 },
    ChordActive,
}

/// Stateful, allocation-free tap-vs-hold engine for `Super Key`.
#[derive(Debug, Clone)]
pub struct SuperKeyEngine {
    config: SuperKeyConfig,
    state: HoldState,
    last_event_note: String,
}

impl SuperKeyEngine {
    /// Creates a new engine initialized from `config`.
    pub fn new(config: SuperKeyConfig) -> Self {
        let sanitized = config.sanitized();
        let initial_note = if sanitized.enabled {
            "Ready"
        } else {
            "Module disabled"
        };
        Self {
            config: sanitized,
            state: HoldState::Idle,
            last_event_note: initial_note.to_string(),
        }
    }

    /// Returns the active sanitized module configuration.
    pub fn config(&self) -> &SuperKeyConfig {
        &self.config
    }

    /// Returns the current status snapshot for UI display.
    pub fn status(&self) -> SuperKeyStatus {
        SuperKeyStatus {
            enabled: self.config.enabled,
            is_held: !matches!(self.state, HoldState::Idle),
            is_chord_active: matches!(self.state, HoldState::ChordActive),
            last_event_note: self.last_event_note.clone(),
        }
    }

    /// Returns the modifier bitmask injected during active Super chords.
    pub fn modifier_mask(&self) -> u8 {
        let base = MOD_CTRL | MOD_ALT | MOD_CMD;
        if self.config.include_shift {
            base | MOD_SHIFT
        } else {
            base
        }
    }

    /// Processes a single keyboard event without heap allocations on normal hot paths.
    pub fn handle_event(
        &mut self,
        event: SuperKeyEventKind,
        timestamp_ms: u64,
    ) -> SuperKeyAction {
        if !self.config.enabled {
            return SuperKeyAction::PASS_THROUGH;
        }

        match event {
            SuperKeyEventKind::TriggerDown => {
                if matches!(self.state, HoldState::Idle) {
                    self.state = HoldState::Pressed {
                        pressed_at_ms: timestamp_ms,
                    };
                }
                SuperKeyAction::SUPPRESS
            }
            SuperKeyEventKind::OtherKeyDown => match self.state {
                HoldState::Idle => SuperKeyAction::PASS_THROUGH,
                HoldState::Pressed { .. } | HoldState::ChordActive => {
                    self.state = HoldState::ChordActive;
                    SuperKeyAction::inject_modifiers(self.modifier_mask())
                }
            },
            SuperKeyEventKind::OtherKeyUp => match self.state {
                HoldState::ChordActive => SuperKeyAction::inject_modifiers(self.modifier_mask()),
                HoldState::Idle | HoldState::Pressed { .. } => SuperKeyAction::PASS_THROUGH,
            },
            SuperKeyEventKind::OtherModifierChanged => {
                // Allow physical Shift/etc. to pass through so Super+Shift+<key> works seamlessly.
                SuperKeyAction::PASS_THROUGH
            }
            SuperKeyEventKind::TriggerUp => match self.state {
                HoldState::Idle => SuperKeyAction::PASS_THROUGH,
                HoldState::Pressed { pressed_at_ms } => {
                    self.state = HoldState::Idle;
                    let elapsed = timestamp_ms.saturating_sub(pressed_at_ms);
                    if elapsed <= self.config.tap_timeout_ms {
                        if let Some(action) = SuperKeyAction::emit_tap_action(self.config.tap_action)
                        {
                            return action;
                        }
                    }
                    SuperKeyAction::SUPPRESS
                }
                HoldState::ChordActive => {
                    self.state = HoldState::Idle;
                    SuperKeyAction::SUPPRESS
                }
            },
        }
    }

    /// Clears any stuck press/chord state back to `Idle`.
    pub fn reset_state(&mut self) {
        self.state = HoldState::Idle;
        self.last_event_note = if self.config.enabled {
            "Ready".to_string()
        } else {
            "Module disabled".to_string()
        };
    }

    /// Replaces the active configuration and reports whether OS hooks must reconfigure.
    pub fn update_config(&mut self, config: SuperKeyConfig) -> SuperKeyChangeFlags {
        let sanitized = config.sanitized();
        let enabled_changed = self.config.enabled != sanitized.enabled;
        let trigger_key_changed = self.config.trigger_key != sanitized.trigger_key;
        self.config = sanitized;

        if enabled_changed || trigger_key_changed {
            self.state = HoldState::Idle;
        }
        self.last_event_note = if self.config.enabled {
            "Ready".to_string()
        } else {
            "Module disabled".to_string()
        };

        SuperKeyChangeFlags {
            enabled_changed,
            trigger_key_changed,
        }
    }

    /// Restores default settings while keeping the current `enabled` state.
    pub fn reset_defaults(&mut self) -> SuperKeyChangeFlags {
        let mut defaults = SuperKeyConfig::default();
        defaults.enabled = self.config.enabled;
        let flags = self.update_config(defaults);
        self.last_event_note = "Defaults restored".to_string();
        flags
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::superkey::model::{TapAction, TriggerKey};

    #[test]
    fn quick_tap_emits_escape_and_long_hold_suppresses() {
        let mut engine = SuperKeyEngine::new(SuperKeyConfig::default());

        assert_eq!(
            engine.handle_event(SuperKeyEventKind::TriggerDown, 1000),
            SuperKeyAction::SUPPRESS
        );
        assert!(engine.status().is_held);
        assert_eq!(
            engine.handle_event(SuperKeyEventKind::TriggerUp, 1150),
            SuperKeyAction::emit_tap_action(TapAction::Escape).unwrap()
        );
        assert!(!engine.status().is_held);

        // Holding longer than tap_timeout_ms without pressing another key must not emit Escape.
        assert_eq!(
            engine.handle_event(SuperKeyEventKind::TriggerDown, 2000),
            SuperKeyAction::SUPPRESS
        );
        assert_eq!(
            engine.handle_event(SuperKeyEventKind::TriggerUp, 2400),
            SuperKeyAction::SUPPRESS
        );
    }

    #[test]
    fn chord_injects_super_modifiers_and_suppresses_tap_on_release() {
        let mut engine = SuperKeyEngine::new(SuperKeyConfig::default());

        assert_eq!(
            engine.handle_event(SuperKeyEventKind::TriggerDown, 1000),
            SuperKeyAction::SUPPRESS
        );
        // Physical Shift pressed before V must pass through without dropping Super hold state.
        assert_eq!(
            engine.handle_event(SuperKeyEventKind::OtherModifierChanged, 1020),
            SuperKeyAction::PASS_THROUGH
        );
        assert_eq!(
            engine.handle_event(SuperKeyEventKind::OtherKeyDown, 1040),
            SuperKeyAction::inject_modifiers(MOD_CTRL | MOD_ALT | MOD_CMD)
        );
        assert!(engine.status().is_chord_active);
        assert_eq!(
            engine.handle_event(SuperKeyEventKind::OtherKeyUp, 1080),
            SuperKeyAction::inject_modifiers(MOD_CTRL | MOD_ALT | MOD_CMD)
        );
        assert_eq!(
            engine.handle_event(SuperKeyEventKind::TriggerUp, 1100),
            SuperKeyAction::SUPPRESS
        );
        assert!(!engine.status().is_held);
        assert!(!engine.status().is_chord_active);
    }

    #[test]
    fn supports_hyper_shift_tap_variants_disable_and_reset() {
        let cfg = SuperKeyConfig {
            enabled: true,
            trigger_key: TriggerKey::CapsLock,
            include_shift: true,
            tap_action: TapAction::CapsLock,
            tap_timeout_ms: 9999,
        };
        let mut engine = SuperKeyEngine::new(cfg);
        assert_eq!(engine.config().tap_timeout_ms, 1000);
        assert_eq!(engine.config().trigger_key.macos_key_code(), 79);
        assert!(engine.config().trigger_key.uses_hid_remap());

        engine.handle_event(SuperKeyEventKind::TriggerDown, 0);
        assert_eq!(
            engine.handle_event(SuperKeyEventKind::TriggerUp, 200),
            SuperKeyAction::emit_tap_action(TapAction::CapsLock).unwrap()
        );

        engine.handle_event(SuperKeyEventKind::TriggerDown, 300);
        assert_eq!(
            engine.handle_event(SuperKeyEventKind::OtherKeyDown, 320),
            SuperKeyAction::inject_modifiers(MOD_CTRL | MOD_ALT | MOD_CMD | MOD_SHIFT)
        );
        engine.reset_state();
        assert!(!engine.status().is_held);

        let mut none_tap = engine.config().clone();
        none_tap.tap_action = TapAction::None;
        engine.update_config(none_tap);
        engine.handle_event(SuperKeyEventKind::TriggerDown, 500);
        assert_eq!(
            engine.handle_event(SuperKeyEventKind::TriggerUp, 550),
            SuperKeyAction::SUPPRESS
        );

        let mut disabled = engine.config().clone();
        disabled.enabled = false;
        assert!(engine.update_config(disabled).enabled_changed);
        assert_eq!(
            engine.handle_event(SuperKeyEventKind::TriggerDown, 700),
            SuperKeyAction::PASS_THROUGH
        );
    }

    #[test]
    fn round_trips_superkey_toml() {
        let original = SuperKeyConfig {
            enabled: true,
            trigger_key: TriggerKey::RightCommand,
            include_shift: true,
            tap_action: TapAction::None,
            tap_timeout_ms: 180,
        };
        let encoded = original.to_toml_string().expect("serialize");
        let decoded = SuperKeyConfig::from_toml_str(&encoded).expect("parse");
        assert_eq!(decoded, original);
    }

    #[test]
    fn maps_logical_keys_across_platforms() {
        use crate::superkey::LogicalKey;
        assert_eq!(LogicalKey::Escape.macos_key_code(), 53);
        assert_eq!(LogicalKey::Escape.windows_vk_code(), 0x1B);
        assert_eq!(LogicalKey::Escape.linux_evdev_code(), 1);
        assert_eq!(LogicalKey::Escape.usb_hid_usage(), 0x29);
        assert_eq!(TapAction::CapsLock.logical_key(), Some(LogicalKey::CapsLock));
        assert_eq!(TriggerKey::RightOption.windows_vk_code(), 0xA5);
        assert_eq!(TriggerKey::LeftControl.linux_evdev_code(), 29);
    }
}
