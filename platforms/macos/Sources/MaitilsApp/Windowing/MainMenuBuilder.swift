import AppKit

/// Constructs the native macOS menu bar required when AppKit owns the application lifecycle.
@MainActor
enum MainMenuBuilder {
    /// Builds the App, Edit, View, and Window menus wired to `target` and standard responder selectors.
    static func build(target: AnyObject) -> NSMenu {
        let appName = (Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? (Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String)
            ?? "Maitils"

        let mainMenu = NSMenu()
        mainMenu.addItem(buildAppMenu(appName: appName, target: target))
        mainMenu.addItem(buildEditMenu(target: target))
        mainMenu.addItem(buildViewMenu(target: target))
        mainMenu.addItem(buildWindowMenu())
        return mainMenu
    }

    private static func buildAppMenu(appName: String, target: AnyObject) -> NSMenuItem {
        let rootItem = NSMenuItem()
        let menu = NSMenu(title: appName)

        let aboutItem = NSMenuItem(
            title: "\(L10n.tr("About")) \(appName)",
            action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
            keyEquivalent: ""
        )
        aboutItem.target = NSApp
        menu.addItem(aboutItem)

        let checkUpdatesItem = NSMenuItem(
            title: L10n.tr("Check for Updates…"),
            action: #selector(AppDelegate.checkForUpdates(_:)),
            keyEquivalent: ""
        )
        checkUpdatesItem.target = target
        menu.addItem(checkUpdatesItem)

        menu.addItem(.separator())

        let settingsItem = NSMenuItem(
            title: L10n.tr("Settings…"),
            action: #selector(AppDelegate.openSettingsPane(_:)),
            keyEquivalent: ","
        )
        settingsItem.target = target
        menu.addItem(settingsItem)

        menu.addItem(.separator())

        let servicesItem = NSMenuItem(title: L10n.tr("Services"), action: nil, keyEquivalent: "")
        let servicesMenu = NSMenu(title: L10n.tr("Services"))
        servicesItem.submenu = servicesMenu
        NSApp.servicesMenu = servicesMenu
        menu.addItem(servicesItem)

        menu.addItem(.separator())

        let hideItem = NSMenuItem(
            title: "\(L10n.tr("Hide")) \(appName)",
            action: #selector(NSApplication.hide(_:)),
            keyEquivalent: "h"
        )
        hideItem.target = NSApp
        menu.addItem(hideItem)

        let hideOthersItem = NSMenuItem(
            title: L10n.tr("Hide Others"),
            action: #selector(NSApplication.hideOtherApplications(_:)),
            keyEquivalent: "h"
        )
        hideOthersItem.keyEquivalentModifierMask = [.command, .option]
        hideOthersItem.target = NSApp
        menu.addItem(hideOthersItem)

        let showAllItem = NSMenuItem(
            title: L10n.tr("Show All"),
            action: #selector(NSApplication.unhideAllApplications(_:)),
            keyEquivalent: ""
        )
        showAllItem.target = NSApp
        menu.addItem(showAllItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(
            title: "\(L10n.tr("Quit")) \(appName)",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        quitItem.target = NSApp
        menu.addItem(quitItem)

        rootItem.submenu = menu
        return rootItem
    }

    private static func buildEditMenu(target: AnyObject) -> NSMenuItem {
        let rootItem = NSMenuItem()
        let menu = NSMenu(title: L10n.tr("Edit"))

        // Leave target as nil so actions route through the AppKit responder chain into SwiftUI text inputs.
        menu.addItem(withTitle: L10n.tr("Undo"), action: Selector(("undo:")), keyEquivalent: "z")

        let redoItem = NSMenuItem(
            title: L10n.tr("Redo"),
            action: Selector(("redo:")),
            keyEquivalent: "Z"
        )
        redoItem.keyEquivalentModifierMask = [.command, .shift]
        menu.addItem(redoItem)

        menu.addItem(.separator())
        menu.addItem(withTitle: L10n.tr("Cut"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        menu.addItem(withTitle: L10n.tr("Copy"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        menu.addItem(withTitle: L10n.tr("Paste"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        menu.addItem(withTitle: L10n.tr("Delete"), action: #selector(NSText.delete(_:)), keyEquivalent: "")
        menu.addItem(withTitle: L10n.tr("Select All"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")

        menu.addItem(.separator())

        let findItem = NSMenuItem(
            title: L10n.tr("Find…"),
            action: #selector(AppDelegate.focusSearch(_:)),
            keyEquivalent: "f"
        )
        findItem.target = target
        menu.addItem(findItem)

        rootItem.submenu = menu
        return rootItem
    }

    private static func buildViewMenu(target: AnyObject) -> NSMenuItem {
        let rootItem = NSMenuItem()
        let menu = NSMenu(title: L10n.tr("View"))

        let backItem = NSMenuItem(
            title: L10n.tr("Back"),
            action: #selector(AppDelegate.navigateBack(_:)),
            keyEquivalent: "["
        )
        backItem.target = target
        menu.addItem(backItem)

        let forwardItem = NSMenuItem(
            title: L10n.tr("Forward"),
            action: #selector(AppDelegate.navigateForward(_:)),
            keyEquivalent: "]"
        )
        forwardItem.target = target
        menu.addItem(forwardItem)

        let reloadItem = NSMenuItem(
            title: L10n.tr("Reload Config"),
            action: #selector(AppDelegate.reloadAllConfigs(_:)),
            keyEquivalent: "r"
        )
        reloadItem.target = target
        menu.addItem(reloadItem)

        menu.addItem(.separator())

        let fullScreenItem = NSMenuItem(
            title: L10n.tr("Enter Full Screen"),
            action: #selector(NSWindow.toggleFullScreen(_:)),
            keyEquivalent: "f"
        )
        fullScreenItem.keyEquivalentModifierMask = [.command, .control]
        menu.addItem(fullScreenItem)

        rootItem.submenu = menu
        return rootItem
    }

    private static func buildWindowMenu() -> NSMenuItem {
        let rootItem = NSMenuItem()
        let menu = NSMenu(title: L10n.tr("Window"))

        menu.addItem(withTitle: L10n.tr("Minimize"), action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        menu.addItem(withTitle: L10n.tr("Zoom"), action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        menu.addItem(withTitle: L10n.tr("Close"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        menu.addItem(.separator())
        menu.addItem(withTitle: L10n.tr("Bring All to Front"), action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: "")

        NSApp.windowsMenu = menu
        rootItem.submenu = menu
        return rootItem
    }
}
