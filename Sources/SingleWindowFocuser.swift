import Cocoa
import ApplicationServices

enum SingleWindowFocuser {
    enum Result {
        case focusedSingleWindow
        case noWindows
        case fallbackActivatedApp
    }

    /// Raises and focuses ONLY a specific window item (from the all-windows switcher).
    @discardableResult
    static func focusWindow(_ item: WindowItem) -> Result {
        let app = item.app
        let pid = app.processIdentifier

        guard let winEl = item.windowElement else {
            app.activate(options: [])
            WindowTracker.shared.promoteApp(pid)
            return .fallbackActivatedApp
        }

        let wasHidden = app.isHidden
        if wasHidden {
            app.unhide()
        }

        let wasMinimized = AXHelpers.isMinimized(winEl)
        if wasMinimized {
            AXUIElementSetAttributeValue(winEl, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        }

        let wid = item.windowID ?? PrivateAPIs.windowID(for: winEl)
        if let wid = wid {
            let ok = PrivateAPIs.focusSingleWindow(pid: pid, windowElement: winEl, windowID: wid)
            if !ok {
                AXUIElementSetAttributeValue(winEl, kAXMainAttribute as CFString, kCFBooleanTrue)
                AXUIElementPerformAction(winEl, kAXRaiseAction as CFString)
                app.activate(options: [])
            } else if wasMinimized || wasHidden {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
                    PrivateAPIs.focusSingleWindow(pid: pid, windowElement: winEl, windowID: wid)
                }
            }
            WindowTracker.shared.promoteApp(pid)
            WindowTracker.shared.recordFocusedWindow(pid: pid, windowID: wid)
            return .focusedSingleWindow
        } else {
            AXUIElementSetAttributeValue(winEl, kAXMainAttribute as CFString, kCFBooleanTrue)
            AXUIElementPerformAction(winEl, kAXRaiseAction as CFString)
            app.activate(options: [])
            WindowTracker.shared.promoteApp(pid)
            return .fallbackActivatedApp
        }
    }

    /// Attempts to close a specific window via its AXCloseButton (for Cmd+W in switcher).
    @discardableResult
    static func closeWindow(_ item: WindowItem) -> Bool {
        guard let winEl = item.windowElement,
              let closeBtn = AXHelpers.copyAttribute(winEl, kAXCloseButtonAttribute),
              CFGetTypeID(closeBtn) == AXUIElementGetTypeID() else {
            return false
        }
        let err = AXUIElementPerformAction(closeBtn as! AXUIElement, kAXPressAction as CFString)
        return err == .success
    }

    /// Finds the single most recently used window for `app` and raises ONLY that window.
    /// Does not bring the app's other windows to the front.
    @discardableResult
    static func focusLatestWindow(
        of app: NSRunningApplication,
        activateIfNoWindows: Bool,
        reopenIfNoWindows: Bool = false
    ) -> Result {
        let pid = app.processIdentifier

        let wasHidden = app.isHidden
        if wasHidden {
            app.unhide()
        }

        let snapshots = AXHelpers.snapshotWindows(for: pid, timeout: 0.1)
        guard !snapshots.isEmpty else {
            WindowTracker.shared.refreshAppAsync(pid)
            if reopenIfNoWindows, let bundleURL = app.bundleURL {
                // Triggers macOS's standard Dock reopen event (e.g. opens a new Finder window)
                let config = NSWorkspace.OpenConfiguration()
                config.activates = true
                NSWorkspace.shared.openApplication(at: bundleURL, configuration: config, completionHandler: nil)
                WindowTracker.shared.promoteApp(pid)
                return .fallbackActivatedApp
            }
            if activateIfNoWindows {
                app.activate(options: [])
                WindowTracker.shared.promoteApp(pid)
                return .fallbackActivatedApp
            }
            return .noWindows
        }

        var byWID: [CGWindowID: AXWindowSnapshot] = [:]
        var nonMinimized: [(AXUIElement, CGWindowID)] = []
        var minimized: [(AXUIElement, CGWindowID)] = []

        for snap in snapshots {
            guard let wid = snap.windowID else { continue }
            byWID[wid] = snap
            if snap.isMinimized {
                minimized.append((snap.element, wid))
            } else {
                nonMinimized.append((snap.element, wid))
            }
        }

        let target = pickBestWindow(
            pid: pid,
            byWID: byWID,
            nonMinimized: nonMinimized,
            minimized: minimized
        )

        guard let (targetEl, targetWID) = target else {
            if let first = snapshots.first {
                if first.isMinimized {
                    AXUIElementSetAttributeValue(first.element, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
                }
                AXUIElementSetAttributeValue(first.element, kAXMainAttribute as CFString, kCFBooleanTrue)
                AXUIElementPerformAction(first.element, kAXRaiseAction as CFString)
            }
            if activateIfNoWindows {
                app.activate(options: [])
                WindowTracker.shared.promoteApp(pid)
                return .fallbackActivatedApp
            }
            return .noWindows
        }

        let wasMinimized = AXHelpers.isMinimized(targetEl)
        if wasMinimized {
            AXUIElementSetAttributeValue(targetEl, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        }

        let ok = PrivateAPIs.focusSingleWindow(pid: pid, windowElement: targetEl, windowID: targetWID)
        if !ok {
            AXUIElementSetAttributeValue(targetEl, kAXMainAttribute as CFString, kCFBooleanTrue)
            AXUIElementPerformAction(targetEl, kAXRaiseAction as CFString)
            app.activate(options: [])
        } else if wasMinimized || wasHidden {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
                PrivateAPIs.focusSingleWindow(pid: pid, windowElement: targetEl, windowID: targetWID)
            }
        }

        WindowTracker.shared.promoteApp(pid)
        WindowTracker.shared.recordFocusedWindow(pid: pid, windowID: targetWID)
        return .focusedSingleWindow
    }

    private static func pickBestWindow(
        pid: pid_t,
        byWID: [CGWindowID: AXWindowSnapshot],
        nonMinimized: [(AXUIElement, CGWindowID)],
        minimized: [(AXUIElement, CGWindowID)]
    ) -> (AXUIElement, CGWindowID)? {
        let trackedIDs = WindowTracker.shared.trackedWindowIDs(for: pid)

        for wid in trackedIDs {
            if let snap = byWID[wid], !snap.isMinimized {
                return (snap.element, wid)
            }
        }

        if let focused = AXHelpers.focusedWindow(for: pid, timeout: 0.06),
           let wid = PrivateAPIs.windowID(for: focused),
           let snap = byWID[wid],
           !snap.isMinimized {
            return (snap.element, wid)
        }

        if !nonMinimized.isEmpty {
            let zOrder = AXHelpers.onScreenWindowZOrder()
            for entry in zOrder where entry.pid == pid {
                if let snap = byWID[entry.wid], !snap.isMinimized {
                    return (snap.element, entry.wid)
                }
            }
            return nonMinimized.first
        }

        for wid in trackedIDs {
            if let snap = byWID[wid] {
                return (snap.element, wid)
            }
        }
        return minimized.first
    }
}
