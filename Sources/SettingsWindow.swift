import Cocoa
import ApplicationServices
import ServiceManagement

final class SettingsWindowController: NSWindowController {
    static let shared = SettingsWindowController()

    var onSettingsChanged: (() -> Void)?

    private let statusDot = NSView()
    private let statusLabel = NSTextField(labelWithString: "")
    private let grantButton = NSButton(title: "Open Accessibility Settings…", target: nil, action: nil)

    private let cmdTabCheckbox = NSButton(checkboxWithTitle: "Single-Window Cmd+Tab", target: nil, action: nil)
    private let allWindowsCheckbox = NSButton(checkboxWithTitle: "Show All Windows in Cmd+Tab", target: nil, action: nil)
    private let layoutControl = NSSegmentedControl(labels: ["Horizontal", "Vertical"], trackingMode: .selectOne, target: nil, action: nil)
    private let dockCheckbox = NSButton(checkboxWithTitle: "Single-Window Dock Clicks", target: nil, action: nil)
    private let focusGuardCheckbox = NSButton(checkboxWithTitle: "Prevent Focus Stealing (Launches & Startup)", target: nil, action: nil)
    private let hideAutomatedCheckbox = NSButton(checkboxWithTitle: "Hide Automated Browsers on Focus Steal", target: nil, action: nil)
    private let menuBarCheckbox = NSButton(checkboxWithTitle: "Show Menu Bar Icon", target: nil, action: nil)
    private let loginCheckbox = NSButton(checkboxWithTitle: "Launch at Login", target: nil, action: nil)

    private init() {
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 380, height: 332),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        win.title = "OneWindow"
        win.isReleasedWhenClosed = false
        win.center()
        super.init(window: win)
        buildUI()
        refresh()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func show() {
        refresh()
        window?.center()
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func refresh() {
        let trusted = AXIsProcessTrusted()
        let running = EventInterceptor.shared.isRunning

        if trusted && running {
            statusDot.layer?.backgroundColor = NSColor.systemGreen.cgColor
            statusLabel.stringValue = "Active — Single-Window Mode"
            grantButton.isHidden = true
        } else if trusted && !running {
            statusDot.layer?.backgroundColor = NSColor.systemOrange.cgColor
            statusLabel.stringValue = "Event Tap Inactive (Restart App)"
            grantButton.isHidden = false
        } else {
            statusDot.layer?.backgroundColor = NSColor.systemOrange.cgColor
            statusLabel.stringValue = "Accessibility Permission Required"
            grantButton.isHidden = false
        }

        let cmdTabOn = Settings.shared.interceptCmdTab
        cmdTabCheckbox.state = cmdTabOn ? .on : .off
        allWindowsCheckbox.state = Settings.shared.showAllWindowsInSwitcher ? .on : .off
        allWindowsCheckbox.isEnabled = cmdTabOn
        layoutControl.selectedSegment = (Settings.shared.switcherLayout == .horizontal) ? 0 : 1
        layoutControl.isEnabled = cmdTabOn
        dockCheckbox.state = Settings.shared.interceptDockClicks ? .on : .off
        let guardOn = Settings.shared.preventFocusStealing
        focusGuardCheckbox.state = guardOn ? .on : .off
        hideAutomatedCheckbox.state = Settings.shared.hideAutomatedBrowsers ? .on : .off
        hideAutomatedCheckbox.isEnabled = guardOn
        menuBarCheckbox.state = Settings.shared.showMenuBarIcon ? .on : .off

        if #available(macOS 13.0, *) {
            loginCheckbox.state = (SMAppService.mainApp.status == .enabled) ? .on : .off
            loginCheckbox.isHidden = false
        } else {
            loginCheckbox.isHidden = true
        }
    }

    private func buildUI() {
        guard let content = window?.contentView else { return }

        // Status row
        statusDot.wantsLayer = true
        statusDot.layer?.cornerRadius = 4.5
        statusDot.translatesAutoresizingMaskIntoConstraints = false
        statusDot.widthAnchor.constraint(equalToConstant: 9).isActive = true
        statusDot.heightAnchor.constraint(equalToConstant: 9).isActive = true

        statusLabel.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        statusLabel.textColor = .labelColor

        let statusRow = NSStackView(views: [statusDot, statusLabel])
        statusRow.orientation = .horizontal
        statusRow.alignment = .centerY
        statusRow.spacing = 8

        grantButton.bezelStyle = .rounded
        grantButton.target = self
        grantButton.action = #selector(openAccessibility)

        // Controls
        cmdTabCheckbox.target = self
        cmdTabCheckbox.action = #selector(toggleCmdTab)

        allWindowsCheckbox.target = self
        allWindowsCheckbox.action = #selector(toggleAllWindows)

        let allWindowsRow = NSStackView(views: [allWindowsCheckbox])
        allWindowsRow.orientation = .horizontal
        allWindowsRow.edgeInsets = NSEdgeInsets(top: 0, left: 20, bottom: 0, right: 0)

        let layoutLabel = NSTextField(labelWithString: "Layout:")
        layoutLabel.font = NSFont.systemFont(ofSize: 13)
        layoutLabel.textColor = .secondaryLabelColor

        layoutControl.segmentStyle = .rounded
        layoutControl.target = self
        layoutControl.action = #selector(changeLayout)

        let layoutRow = NSStackView(views: [layoutLabel, layoutControl])
        layoutRow.orientation = .horizontal
        layoutRow.alignment = .centerY
        layoutRow.spacing = 10
        layoutRow.edgeInsets = NSEdgeInsets(top: 2, left: 20, bottom: 4, right: 0)

        dockCheckbox.target = self
        dockCheckbox.action = #selector(toggleDockClicks)

        focusGuardCheckbox.target = self
        focusGuardCheckbox.action = #selector(togglePreventFocusStealing)

        hideAutomatedCheckbox.target = self
        hideAutomatedCheckbox.action = #selector(toggleHideAutomatedBrowsers)

        let hideAutomatedRow = NSStackView(views: [hideAutomatedCheckbox])
        hideAutomatedRow.orientation = .horizontal
        hideAutomatedRow.edgeInsets = NSEdgeInsets(top: 0, left: 20, bottom: 0, right: 0)

        let divider1 = NSBox()
        divider1.boxType = .separator

        menuBarCheckbox.target = self
        menuBarCheckbox.action = #selector(toggleMenuBarIcon)

        loginCheckbox.target = self
        loginCheckbox.action = #selector(toggleLaunchAtLogin)

        let divider2 = NSBox()
        divider2.boxType = .separator

        let hintLabel = NSTextField(labelWithString: "Open OneWindow again anytime to return here.")
        hintLabel.font = NSFont.systemFont(ofSize: 11)
        hintLabel.textColor = .secondaryLabelColor

        let quitButton = NSButton(title: "Quit OneWindow", target: self, action: #selector(quitApp))
        quitButton.bezelStyle = .rounded

        let footerRow = NSStackView(views: [hintLabel, quitButton])
        footerRow.orientation = .horizontal
        footerRow.alignment = .centerY
        footerRow.distribution = .fill
        footerRow.spacing = 10
        hintLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        quitButton.setContentHuggingPriority(.required, for: .horizontal)

        let stack = NSStackView(views: [
            statusRow,
            grantButton,
            cmdTabCheckbox,
            allWindowsRow,
            layoutRow,
            dockCheckbox,
            focusGuardCheckbox,
            hideAutomatedRow,
            divider1,
            menuBarCheckbox,
            loginCheckbox,
            divider2,
            footerRow
        ])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 18),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor, constant: -18),
            divider1.widthAnchor.constraint(equalTo: stack.widthAnchor),
            divider2.widthAnchor.constraint(equalTo: stack.widthAnchor),
            footerRow.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])

        // Fit window snugly to stack height
        content.layoutSubtreeIfNeeded()
        let fittingHeight = stack.fittingSize.height + 36
        window?.setContentSize(NSSize(width: 396, height: max(290, fittingHeight)))
    }

    // MARK: - Actions

    @objc private func openAccessibility() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func toggleCmdTab() {
        Settings.shared.interceptCmdTab = (cmdTabCheckbox.state == .on)
        refresh()
        onSettingsChanged?()
    }

    @objc private func toggleAllWindows() {
        Settings.shared.showAllWindowsInSwitcher = (allWindowsCheckbox.state == .on)
        refresh()
        onSettingsChanged?()
    }

    @objc private func changeLayout() {
        Settings.shared.switcherLayout = (layoutControl.selectedSegment == 0) ? .horizontal : .vertical
        refresh()
        onSettingsChanged?()
    }

    @objc private func toggleDockClicks() {
        Settings.shared.interceptDockClicks = (dockCheckbox.state == .on)
        refresh()
        onSettingsChanged?()
    }

    @objc private func togglePreventFocusStealing() {
        Settings.shared.preventFocusStealing = (focusGuardCheckbox.state == .on)
        refresh()
        onSettingsChanged?()
    }

    @objc private func toggleHideAutomatedBrowsers() {
        Settings.shared.hideAutomatedBrowsers = (hideAutomatedCheckbox.state == .on)
        refresh()
        onSettingsChanged?()
    }

    @objc private func toggleMenuBarIcon() {
        Settings.shared.showMenuBarIcon = (menuBarCheckbox.state == .on)
        refresh()
        onSettingsChanged?()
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
            alert.informativeText = "Make sure OneWindow.app is in /Applications, then try again.\n\n(\(error.localizedDescription))"
            alert.runModal()
        }
        refresh()
        onSettingsChanged?()
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}
