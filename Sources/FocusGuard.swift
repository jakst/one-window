import Cocoa

final class FocusGuard {
    static let shared = FocusGuard()

    /// Duration after OneWindow startup during which unsolicited restoring apps are blocked from stealing focus.
    private let startupShieldDuration: TimeInterval = 60.0
    /// How long after launch a guarded app is watched for secondary activations (e.g. Electron/Chrome first window render).
    private let perPIDGuardDuration: TimeInterval = 5.0
    /// Outside the startup shield, how recently a click or Return/Cmd+O must have occurred to treat a launch as intentional.
    private let launchIntentWindow: TimeInterval = 2.5
    /// Explicit launcher window (Spotlight/Raycast/Alfred/Finder Return) grace period even during startup shield.
    private let explicitLauncherWindow: TimeInterval = 3.5

    private let startupTime: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
    private let launchedNearSystemBoot: Bool = ProcessInfo.processInfo.systemUptime < 120.0
    private let myPID = ProcessInfo.processInfo.processIdentifier

    private let lock = NSLock()
    private var lastMouseClickTime: CFAbsoluteTime = 0
    private var lastLaunchKeyTime: CFAbsoluteTime = 0
    private var lastLauncherSummonTime: CFAbsoluteTime = 0
    private var lastExplicitLauncherKeyTime: CFAbsoluteTime = 0
    private var lastExplicitHotkeyTime: CFAbsoluteTime = 0
    private var lastHideOrMinimizeTime: CFAbsoluteTime = 0
    private var recentlyHiddenOrMinimizedPID: pid_t?

    /// PIDs / bundle IDs explicitly targeted by user actions (Cmd+Tab, Dock click, direct window click).
    private var allowedPIDs: [pid_t: CFAbsoluteTime] = [:]
    private var allowedBundleIDs: [String: CFAbsoluteTime] = [:]

    /// Guarded newly launched PIDs -> expiry timestamp.
    private var guardedPIDs: [pid_t: CFAbsoluteTime] = [:]

    /// Cached automated-browser classification per PID.
    private var automatedBrowserCache: [pid_t: Bool] = [:]
    /// Automated browser PIDs the user explicitly switched to (remains allowed until user switches away).
    private var userAllowedAutomatedPIDs: Set<pid_t> = []

    /// PIDs seen active before (used during startup shield when an app finishes restoring before didLaunch).
    private var seenActivePIDs: Set<pid_t> = []

    /// Loop-breaker while bouncing focus back to the previous single window.
    private var bounceTargetPID: pid_t?
    private var bounceUntil: CFAbsoluteTime = 0

    private let exemptLauncherBundleIDs: Set<String> = [
        "com.apple.spotlight",
        "com.raycast.macos",
        "com.runningwithcrayons.alfred",
        "com.runningwithcrayons.alfred-3",
        "com.runningwithcrayons.alfred-4",
        "com.runningwithcrayons.alfred-5",
        "com.apple.launchpad.launcher"
    ]

    private let launcherBundleIDs: Set<String> = [
        "com.apple.spotlight",
        "com.raycast.macos",
        "com.runningwithcrayons.alfred",
        "com.runningwithcrayons.alfred-3",
        "com.runningwithcrayons.alfred-4",
        "com.runningwithcrayons.alfred-5",
        "com.apple.finder",
        "com.apple.dock"
    ]

    private init() {
        if launchedNearSystemBoot {
            // Near actual boot/login: only the initial frontmost app is considered already seen;
            // apps restoring windows during login will be shielded for startupShieldDuration.
            if let front = NSWorkspace.shared.frontmostApplication {
                seenActivePIDs.insert(front.processIdentifier)
            }
        } else {
            // OneWindow was started mid-session: mark all already-running apps as seen so
            // switching to/falling back to existing open apps is never treated as a startup steal.
            for app in NSWorkspace.shared.runningApplications {
                seenActivePIDs.insert(app.processIdentifier)
            }
        }
    }

    // MARK: - User Intent Recording (safe to call from CGEventTap background thread)

    func recordMouseClick() {
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        lastMouseClickTime = now
        lock.unlock()
    }

    func recordDirectWindowClick(pid: pid_t) {
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        lastMouseClickTime = now
        if pid > 0 && pid != myPID {
            allowedPIDs[pid] = now + 8.0
            guardedPIDs.removeValue(forKey: pid)
            if automatedBrowserCache[pid] == true {
                userAllowedAutomatedPIDs.insert(pid)
            }
        }
        lock.unlock()
    }

    func recordIntentionalSwitch(toPID pid: pid_t) {
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        if pid > 0 && pid != myPID {
            allowedPIDs[pid] = now + 10.0
            guardedPIDs.removeValue(forKey: pid)
            if automatedBrowserCache[pid] == true {
                userAllowedAutomatedPIDs.insert(pid)
            }
        }
        lock.unlock()
    }

    func recordIntentionalLaunch(bundleID: String?, pid: pid_t?) {
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        lastMouseClickTime = now
        if let bid = bundleID, !bid.isEmpty {
            allowedBundleIDs[bid.lowercased()] = now + 12.0
        }
        if let pid = pid, pid > 0 && pid != myPID {
            allowedPIDs[pid] = now + 12.0
            guardedPIDs.removeValue(forKey: pid)
            if automatedBrowserCache[pid] == true {
                userAllowedAutomatedPIDs.insert(pid)
            }
        }
        lock.unlock()
    }

    func recordLauncherShortcut() {
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        lastLauncherSummonTime = now
        lock.unlock()
    }

    /// Called for intentional app-switching/launching hotkeys (e.g. § key left of 1, Raycast hotkeys, F-keys).
    func recordExplicitHotkey() {
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        lastExplicitHotkeyTime = now
        lastLaunchKeyTime = now
        lock.unlock()
    }

    func recordLaunchKey(frontmostBundleID: String?) {
        let now = CFAbsoluteTimeGetCurrent()
        let lowerBID = (frontmostBundleID ?? "").lowercased()

        lock.lock()
        lastLaunchKeyTime = now
        let recentlySummonedLauncher = (now - lastLauncherSummonTime) <= 15.0
        let inLauncherApp = launcherBundleIDs.contains(lowerBID)
        if recentlySummonedLauncher || inLauncherApp {
            lastExplicitLauncherKeyTime = now
        }
        lock.unlock()
    }

    func recordNativeCmdTab() {
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        lastLaunchKeyTime = now
        lastExplicitLauncherKeyTime = now
        lastExplicitHotkeyTime = now
        lock.unlock()
    }

    /// Called when an app hides (e.g. Cmd+H or a terminal toggle hotkey like Rex) or minimizes a window,
    /// so macOS's automatic fallback to the underlying app is never bounced back to the hidden/minimized app.
    func recordAppHiddenOrMinimized(pid: pid_t) {
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        lastHideOrMinimizeTime = now
        recentlyHiddenOrMinimizedPID = pid
        lock.unlock()
    }

    // MARK: - App Lifecycle Hooks (called on main thread from WindowTracker)

    func handleAppLaunched(_ app: NSRunningApplication) {
        let pid = app.processIdentifier
        guard pid != myPID, app.activationPolicy == .regular || app.activationPolicy == .accessory else {
            return
        }

        let isAutomated = inspectAndCacheAutomatedBrowser(app)
        let now = CFAbsoluteTimeGetCurrent()
        let bundleID = (app.bundleIdentifier ?? "").lowercased()

        lock.lock()
        defer { lock.unlock() }

        if isAutomated {
            // Automated browsers are always guarded unless the user explicitly clicked/switched to them
            guardedPIDs[pid] = now + perPIDGuardDuration
            return
        }

        // Launchers themselves (Raycast, Spotlight, Alfred) are never guarded
        if exemptLauncherBundleIDs.contains(bundleID) {
            return
        }

        // Explicit Dock click / Cmd+Tab for this app -> allow
        if isExplicitlyAllowedLocked(pid: pid, bundleID: bundleID, now: now) {
            return
        }

        // Explicit app-switching/launching hotkey (e.g. § key, Raycast hotkey, F-key) -> allow
        let recentExplicitHotkey = (now - lastExplicitHotkeyTime) <= launchIntentWindow
        if recentExplicitHotkey {
            return
        }

        let inStartupShield = launchedNearSystemBoot && ((now - startupTime) < startupShieldDuration)
        if inStartupShield {
            // During startup shield, explicit launcher launches (Raycast/Spotlight/Alfred/Finder via Return or click) bypass
            let explicitLauncher = (now - lastExplicitLauncherKeyTime) <= explicitLauncherWindow ||
                                   ((now - lastLauncherSummonTime) <= 15.0 && (now - lastMouseClickTime) <= explicitLauncherWindow)
            if !explicitLauncher {
                guardedPIDs[pid] = now + perPIDGuardDuration
            }
            return
        }

        // Outside startup shield: allow if user recently clicked or pressed Return/Cmd+O/hotkey
        let hasRecentIntent = (now - lastMouseClickTime) <= launchIntentWindow ||
                              (now - lastLaunchKeyTime) <= launchIntentWindow
        if !hasRecentIntent {
            guardedPIDs[pid] = now + perPIDGuardDuration
        }
    }

    func handleAppTerminated(pid: pid_t) {
        lock.lock()
        guardedPIDs.removeValue(forKey: pid)
        allowedPIDs.removeValue(forKey: pid)
        automatedBrowserCache.removeValue(forKey: pid)
        userAllowedAutomatedPIDs.remove(pid)
        seenActivePIDs.remove(pid)
        if bounceTargetPID == pid {
            bounceTargetPID = nil
            bounceUntil = 0
        }
        lock.unlock()
    }

    /// Evaluates an incoming `didActivateApplicationNotification`.
    /// Returns `true` if the activation was blocked as a focus steal (and bounce-back was initiated),
    /// so `WindowTracker` knows NOT to promote the offending app to MRU index 0.
    func handleAppActivated(_ app: NSRunningApplication) -> Bool {
        guard Settings.shared.preventFocusStealing else { return false }

        let pid = app.processIdentifier
        guard pid != myPID, app.activationPolicy == .regular || app.activationPolicy == .accessory else {
            return false
        }

        let now = CFAbsoluteTimeGetCurrent()
        let bundleID = (app.bundleIdentifier ?? "").lowercased()

        // Never block launchers (Raycast, Spotlight, Alfred); also arm the launcher summon window
        if exemptLauncherBundleIDs.contains(bundleID) {
            lock.lock()
            lastLauncherSummonTime = now
            seenActivePIDs.insert(pid)
            lock.unlock()
            return false
        }

        // Allow our own bounce-back activation to settle without triggering anything
        lock.lock()
        if let target = bounceTargetPID, target == pid, now <= bounceUntil {
            lock.unlock()
            return false
        }
        lock.unlock()

        // Don't block if there is no previous trusted window to bounce back to
        guard let previousTarget = WindowTracker.shared.lastTrustedWindow(excluding: pid) else {
            lock.lock()
            seenActivePIDs.insert(pid)
            lock.unlock()
            return false
        }

        // Never bounce back to an app that was just hidden/minimized (e.g. toggling a terminal like Rex off)
        if previousTarget.app.isHidden {
            lock.lock()
            seenActivePIDs.insert(pid)
            lock.unlock()
            return false
        }

        let isAutomated = inspectAndCacheAutomatedBrowser(app)

        lock.lock()
        let justHidPrevious = (now - lastHideOrMinimizeTime) <= 1.0 &&
                              (recentlyHiddenOrMinimizedPID == previousTarget.app.processIdentifier)
        if justHidPrevious && !isAutomated {
            seenActivePIDs.insert(pid)
            lock.unlock()
            return false
        }

        let explicitAllow = isExplicitlyAllowedLocked(pid: pid, bundleID: bundleID, now: now)

        // 1. Automated browser guard (always active unless user explicitly focused this PID)
        if isAutomated {
            if explicitAllow || userAllowedAutomatedPIDs.contains(pid) {
                userAllowedAutomatedPIDs.insert(pid)
                seenActivePIDs.insert(pid)
                lock.unlock()
                return false
            }
            // Refresh guard window in case it tries to activate again shortly
            guardedPIDs[pid] = now + perPIDGuardDuration
            lock.unlock()

            bounceBack(
                from: app,
                to: previousTarget,
                hideOffender: Settings.shared.hideAutomatedBrowsers
            )
            return true
        }

        // User switched to a normal app — clear any previous automated-browser allow so future agent steals are caught
        userAllowedAutomatedPIDs.removeAll()

        // 2. Per-PID unsolicited launch / startup-shield guard window
        if let guardExpiry = guardedPIDs[pid] {
            let recentExplicitHotkey = (now - lastExplicitHotkeyTime) <= launchIntentWindow
            if explicitAllow || recentExplicitHotkey {
                guardedPIDs.removeValue(forKey: pid)
                seenActivePIDs.insert(pid)
                lock.unlock()
                return false
            }
            if now <= guardExpiry {
                lock.unlock()
                bounceBack(from: app, to: previousTarget, hideOffender: false)
                return true
            } else {
                guardedPIDs.removeValue(forKey: pid)
            }
        }

        // 3. Startup shield catch for apps that launched before didLaunch arrived (or raced at login)
        let inStartupShield = launchedNearSystemBoot && ((now - startupTime) < startupShieldDuration)
        if inStartupShield && !seenActivePIDs.contains(pid) && !explicitAllow {
            let recentDirectInput = (now - lastMouseClickTime) <= 1.2 ||
                                    (now - lastExplicitLauncherKeyTime) <= explicitLauncherWindow ||
                                    (now - lastExplicitHotkeyTime) <= launchIntentWindow
            if !recentDirectInput {
                guardedPIDs[pid] = now + perPIDGuardDuration
                lock.unlock()
                bounceBack(from: app, to: previousTarget, hideOffender: false)
                return true
            }
        }

        seenActivePIDs.insert(pid)
        lock.unlock()
        return false
    }

    // MARK: - Private

    private func inspectAndCacheAutomatedBrowser(_ app: NSRunningApplication) -> Bool {
        let pid = app.processIdentifier
        lock.lock()
        if let cached = automatedBrowserCache[pid] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let result = ProcessInspector.isAutomatedBrowser(app: app)
        lock.lock()
        automatedBrowserCache[pid] = result
        lock.unlock()
        return result
    }

    private func isExplicitlyAllowedLocked(pid: pid_t, bundleID: String, now: CFAbsoluteTime) -> Bool {
        if let expiry = allowedPIDs[pid] {
            if now <= expiry {
                return true
            }
            allowedPIDs.removeValue(forKey: pid)
        }
        if !bundleID.isEmpty, let expiry = allowedBundleIDs[bundleID] {
            if now <= expiry {
                return true
            }
            allowedBundleIDs.removeValue(forKey: bundleID)
        }
        return false
    }

    private func bounceBack(
        from offendingApp: NSRunningApplication,
        to target: TrustedWindowTarget,
        hideOffender: Bool
    ) {
        let targetPID = target.app.processIdentifier
        let offenderPID = offendingApp.processIdentifier
        let now = CFAbsoluteTimeGetCurrent()

        lock.lock()
        bounceTargetPID = targetPID
        bounceUntil = now + 0.7
        lock.unlock()

        if hideOffender && !offendingApp.isTerminated {
            offendingApp.hide()
        }

        focusTrustedTarget(target)

        // Secondary checks: Electron/Chromium sometimes re-grabs focus or unhides its first window
        // a beat after initial activation once rendering completes.
        for delay in [0.14, 0.45] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self = self else { return }
                guard !offendingApp.isTerminated, !target.app.isTerminated else { return }

                self.lock.lock()
                let stillAllowed = self.isExplicitlyAllowedLocked(
                    pid: offenderPID,
                    bundleID: (offendingApp.bundleIdentifier ?? "").lowercased(),
                    now: CFAbsoluteTimeGetCurrent()
                ) || self.userAllowedAutomatedPIDs.contains(offenderPID)
                self.lock.unlock()
                guard !stillAllowed else { return }

                let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
                if hideOffender && !offendingApp.isHidden {
                    offendingApp.hide()
                }
                if frontPID == offenderPID {
                    self.focusTrustedTarget(target)
                }
            }
        }
    }

    private func focusTrustedTarget(_ target: TrustedWindowTarget) {
        guard !target.app.isTerminated, !target.app.isHidden else { return }
        if let wid = target.windowID,
           let el = WindowTracker.shared.cachedWindowElement(pid: target.app.processIdentifier, windowID: wid),
           !AXHelpers.isMinimized(el) {
            let item = WindowItem(
                app: target.app,
                windowElement: el,
                windowID: wid,
                title: "",
                isMinimized: false,
                isHidden: false
            )
            SingleWindowFocuser.focusWindow(item)
            return
        }
        // Only focus if the target app actually has a non-minimized window (never unminimize a minimized window!)
        let snapshots = AXHelpers.snapshotWindows(for: target.app.processIdentifier, timeout: 0.08)
        if let visible = snapshots.first(where: { !$0.isMinimized }) {
            let item = WindowItem(
                app: target.app,
                windowElement: visible.element,
                windowID: visible.windowID,
                title: visible.title,
                isMinimized: false,
                isHidden: false
            )
            SingleWindowFocuser.focusWindow(item)
        }
    }
}
