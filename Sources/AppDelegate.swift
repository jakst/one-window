import Cocoa
import ApplicationServices
import ServiceManagement

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem?
    private var accessibilityPollTimer: Timer?

    private var statusMenuItem: NSMenuItem?
    private var grantAccessMenuItem: NSMenuItem?
    private var cmdTabMenuItem: NSMenuItem?
    private var allWindowsMenuItem: NSMenuItem?
    private var layoutMenuItem: NSMenuItem?
    private var horizontalLayoutItem: NSMenuItem?
    private var verticalLayoutItem: NSMenuItem?
    private var dockMenuItem: NSMenuItem?
    private var focusGuardMenuItem: NSMenuItem?
    private var hideAutomatedMenuItem: NSMenuItem?
    private var loginItemMenuItem: NSMenuItem?

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupMainMenuShortcuts()
        SettingsWindowController.shared.onSettingsChanged = { [weak self] in
            self?.syncMenuBarVisibility()
            self?.updateMenuState()
        }
        syncMenuBarVisibility()
        WindowTracker.shared.start()

        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        let trusted = AXIsProcessTrustedWithOptions(opts)

        if trusted {
            startInterception()
        } else {
            updateMenuState()
            SettingsWindowController.shared.show()
            startAccessibilityPolling()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        SettingsWindowController.shared.show()
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        accessibilityPollTimer?.invalidate()
        EventInterceptor.shared.stop()
    }

    // MARK: - Minimal main menu so Cmd+W / Cmd+Q work when the Settings window is focused

    private func setupMainMenuShortcuts() {
        let mainMenu = NSMenu()
        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(NSMenuItem(title: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w"))
        appMenu.addItem(NSMenuItem(title: "Quit OneWindow", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)
        NSApp.mainMenu = mainMenu
    }

    // MARK: - Optional Menu Bar Icon

    private func syncMenuBarVisibility() {
        if Settings.shared.showMenuBarIcon {
            if statusItem == nil {
                setupStatusItem()
            }
        } else if let item = statusItem {
            NSStatusBar.system.removeStatusItem(item)
            statusItem = nil
        }
    }

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            let image = NSImage(systemSymbolName: "macwindow", accessibilityDescription: "OneWindow")
            image?.isTemplate = true
            button.image = image
            button.toolTip = "OneWindow — Single-window focus for Cmd+Tab and Dock"
        }

        let menu = NSMenu()

        let status = NSMenuItem(title: "Status: Checking...", action: nil, keyEquivalent: "")
        status.isEnabled = false
        menu.addItem(status)
        statusMenuItem = status

        let grant = NSMenuItem(
            title: "Open Accessibility Settings…",
            action: #selector(openAccessibilitySettings),
            keyEquivalent: ""
        )
        grant.target = self
        menu.addItem(grant)
        grantAccessMenuItem = grant

        menu.addItem(.separator())

        let cmdTab = NSMenuItem(title: "Single-Window Cmd+Tab", action: #selector(toggleCmdTab), keyEquivalent: "")
        cmdTab.target = self
        menu.addItem(cmdTab)
        cmdTabMenuItem = cmdTab

        let allWins = NSMenuItem(title: "Show All Windows in Cmd+Tab", action: #selector(toggleShowAllWindows), keyEquivalent: "")
        allWins.target = self
        menu.addItem(allWins)
        allWindowsMenuItem = allWins

        let layout = NSMenuItem(title: "Switcher Layout", action: nil, keyEquivalent: "")
        let layoutSubmenu = NSMenu()
        let horiz = NSMenuItem(title: "Horizontal", action: #selector(selectHorizontalLayout), keyEquivalent: "")
        horiz.target = self
        layoutSubmenu.addItem(horiz)
        horizontalLayoutItem = horiz

        let vert = NSMenuItem(title: "Vertical", action: #selector(selectVerticalLayout), keyEquivalent: "")
        vert.target = self
        layoutSubmenu.addItem(vert)
        verticalLayoutItem = vert

        layout.submenu = layoutSubmenu
        menu.addItem(layout)
        layoutMenuItem = layout

        let dock = NSMenuItem(title: "Single-Window Dock Clicks", action: #selector(toggleDockClicks), keyEquivalent: "")
        dock.target = self
        menu.addItem(dock)
        dockMenuItem = dock

        let focusGuard = NSMenuItem(title: "Prevent Focus Stealing", action: #selector(togglePreventFocusStealing), keyEquivalent: "")
        focusGuard.target = self
        menu.addItem(focusGuard)
        focusGuardMenuItem = focusGuard

        let hideAuto = NSMenuItem(title: "Hide Automated Browsers", action: #selector(toggleHideAutomatedBrowsers), keyEquivalent: "")
        hideAuto.target = self
        menu.addItem(hideAuto)
        hideAutomatedMenuItem = hideAuto

        menu.addItem(.separator())

        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        let hideIconItem = NSMenuItem(title: "Hide Menu Bar Icon", action: #selector(hideMenuBarIcon), keyEquivalent: "")
        hideIconItem.target = self
        menu.addItem(hideIconItem)

        let login = NSMenuItem(title: "Launch at Login", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
        login.target = self
        menu.addItem(login)
        loginItemMenuItem = login

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Quit OneWindow", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        menu.delegate = self
        item.menu = menu
        statusItem = item
        updateMenuState()
    }

    func menuWillOpen(_ menu: NSMenu) {
        updateMenuState()
    }

    private func startInterception() {
        WindowTracker.shared.onAccessibilityGranted()
        _ = EventInterceptor.shared.start()
        updateMenuState()
        SettingsWindowController.shared.refresh()
    }

    private func startAccessibilityPolling() {
        accessibilityPollTimer?.invalidate()
        accessibilityPollTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] timer in
            guard let self = self else {
                timer.invalidate()
                return
            }
            if AXIsProcessTrusted() {
                timer.invalidate()
                self.accessibilityPollTimer = nil
                self.startInterception()
            } else {
                self.updateMenuState()
                SettingsWindowController.shared.refresh()
            }
        }
    }

    private func updateMenuState() {
        let trusted = AXIsProcessTrusted()
        let running = EventInterceptor.shared.isRunning

        if trusted && running {
            statusMenuItem?.title = "Active — Single-Window Mode"
            grantAccessMenuItem?.isHidden = true
        } else if trusted && !running {
            statusMenuItem?.title = "Event Tap Inactive (Restart App)"
            grantAccessMenuItem?.isHidden = false
        } else {
            statusMenuItem?.title = "Needs Accessibility Permission"
            grantAccessMenuItem?.isHidden = false
        }

        cmdTabMenuItem?.state = Settings.shared.interceptCmdTab ? .on : .off
        allWindowsMenuItem?.state = Settings.shared.showAllWindowsInSwitcher ? .on : .off
        allWindowsMenuItem?.isEnabled = Settings.shared.interceptCmdTab
        layoutMenuItem?.isEnabled = Settings.shared.interceptCmdTab
        horizontalLayoutItem?.state = (Settings.shared.switcherLayout == .horizontal) ? .on : .off
        verticalLayoutItem?.state = (Settings.shared.switcherLayout == .vertical) ? .on : .off
        dockMenuItem?.state = Settings.shared.interceptDockClicks ? .on : .off
        focusGuardMenuItem?.state = Settings.shared.preventFocusStealing ? .on : .off
        hideAutomatedMenuItem?.state = Settings.shared.hideAutomatedBrowsers ? .on : .off
        hideAutomatedMenuItem?.isEnabled = Settings.shared.preventFocusStealing

        if #available(macOS 13.0, *) {
            loginItemMenuItem?.state = (SMAppService.mainApp.status == .enabled) ? .on : .off
            loginItemMenuItem?.isEnabled = true
        } else {
            loginItemMenuItem?.isHidden = true
        }
    }

    // MARK: - Actions

    @objc private func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func openSettings() {
        SettingsWindowController.shared.show()
    }

    @objc private func hideMenuBarIcon() {
        Settings.shared.showMenuBarIcon = false
        syncMenuBarVisibility()
        SettingsWindowController.shared.refresh()
    }

    @objc private func toggleCmdTab() {
        Settings.shared.interceptCmdTab.toggle()
        updateMenuState()
        SettingsWindowController.shared.refresh()
    }

    @objc private func toggleShowAllWindows() {
        Settings.shared.showAllWindowsInSwitcher.toggle()
        updateMenuState()
        SettingsWindowController.shared.refresh()
    }

    @objc private func selectHorizontalLayout() {
        Settings.shared.switcherLayout = .horizontal
        updateMenuState()
        SettingsWindowController.shared.refresh()
    }

    @objc private func selectVerticalLayout() {
        Settings.shared.switcherLayout = .vertical
        updateMenuState()
        SettingsWindowController.shared.refresh()
    }

    @objc private func toggleDockClicks() {
        Settings.shared.interceptDockClicks.toggle()
        updateMenuState()
        SettingsWindowController.shared.refresh()
    }

    @objc private func togglePreventFocusStealing() {
        Settings.shared.preventFocusStealing.toggle()
        updateMenuState()
        SettingsWindowController.shared.refresh()
    }

    @objc private func toggleHideAutomatedBrowsers() {
        Settings.shared.hideAutomatedBrowsers.toggle()
        updateMenuState()
        SettingsWindowController.shared.refresh()
    }

    @objc private func toggleLaunchAtLogin() {
        guard #available(macOS 13.0, *) else { return }
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            let alert = NSAlert()
            alert.messageText = "Could not update Launch at Login"
            alert.informativeText = "Move OneWindow.app into /Applications first, then try again.\n\n(\(error.localizedDescription))"
            alert.runModal()
        }
        updateMenuState()
        SettingsWindowController.shared.refresh()
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}
