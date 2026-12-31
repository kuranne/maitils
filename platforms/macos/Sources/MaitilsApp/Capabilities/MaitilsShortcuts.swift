import AppIntents

/// Registers Maitils's cross-plugin Spotlight and Shortcuts phrases (Apple allows up to 10 total).
///
/// One slot is intentionally reserved for future host-level features.
struct MaitilsShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: RunAutomationRuleIntent(),
            phrases: [
                "Run automation in \(.applicationName)",
                "Trigger automation in \(.applicationName)"
            ],
            shortTitle: "Run Automation",
            systemImageName: "gearshape.2"
        )
        AppShortcut(
            intent: SwitchWorkspaceIntent(),
            phrases: [
                "Switch workspace in \(.applicationName)"
            ],
            shortTitle: "Switch Workspace",
            systemImageName: "rectangle.3.group"
        )
        AppShortcut(
            intent: SwitchDockProfileIntent(),
            phrases: [
                "Switch dock in \(.applicationName)"
            ],
            shortTitle: "Switch Dock",
            systemImageName: "dock.rectangle"
        )
        AppShortcut(
            intent: SwitchAudioOutputIntent(),
            phrases: [
                "Switch audio output in \(.applicationName)"
            ],
            shortTitle: "Switch Audio Output",
            systemImageName: "speaker.wave.2.fill"
        )
        AppShortcut(
            intent: ToggleMicMuteIntent(),
            phrases: [
                "Toggle microphone mute in \(.applicationName)"
            ],
            shortTitle: "Toggle Mic Mute",
            systemImageName: "mic.slash.fill"
        )
        AppShortcut(
            intent: ApplyWindowLayoutIntent(),
            phrases: [
                "Apply window layout in \(.applicationName)"
            ],
            shortTitle: "Apply Window Layout",
            systemImageName: "macwindow.on.rectangle"
        )
        AppShortcut(
            intent: SnapFrontmostWindowIntent(),
            phrases: [
                "Snap window in \(.applicationName)"
            ],
            shortTitle: "Snap Window",
            systemImageName: "rectangle.split.2x1"
        )
        AppShortcut(
            intent: OpenDropShelfIntent(),
            phrases: [
                "Open drop shelf in \(.applicationName)"
            ],
            shortTitle: "Open Drop Shelf",
            systemImageName: "tray.and.arrow.down.fill"
        )
        AppShortcut(
            intent: OpenCommandPaletteIntent(),
            phrases: [
                "Open command palette in \(.applicationName)"
            ],
            shortTitle: "Command Palette",
            systemImageName: "command.square.fill"
        )
    }
}
