import Cocoa
import ApplicationServices

struct AXWindowSnapshot {
    let element: AXUIElement
    let windowID: CGWindowID?
    let title: String
    let isMinimized: Bool
    let isUsable: Bool
}

enum AXHelpers {
    static func copyAttribute(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        return err == .success ? value : nil
    }

    static func stringAttribute(_ element: AXUIElement, _ attribute: String) -> String? {
        copyAttribute(element, attribute) as? String
    }

    static func boolAttribute(_ element: AXUIElement, _ attribute: String) -> Bool? {
        guard let val = copyAttribute(element, attribute) else { return nil }
        if let num = val as? NSNumber {
            return num.boolValue
        }
        return nil
    }

    static func urlAttribute(_ element: AXUIElement, _ attribute: String) -> URL? {
        guard let val = copyAttribute(element, attribute) else { return nil }
        if let url = val as? URL {
            return url
        }
        if let nsurl = val as? NSURL {
            return nsurl as URL
        }
        return nil
    }

    static func pid(of element: AXUIElement) -> pid_t? {
        var pid: pid_t = 0
        let err = AXUIElementGetPid(element, &pid)
        return err == .success ? pid : nil
    }

    static func appElement(for pid: pid_t, timeout: Float = 0.08) -> AXUIElement {
        let el = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(el, timeout)
        return el
    }

    static func windows(for pid: pid_t, timeout: Float = 0.08) -> [AXUIElement] {
        let appEl = appElement(for: pid, timeout: timeout)
        guard let raw = copyAttribute(appEl, kAXWindowsAttribute) as? [AXUIElement] else {
            return []
        }
        return raw
    }

    static func focusedWindow(for pid: pid_t, timeout: Float = 0.08) -> AXUIElement? {
        let appEl = appElement(for: pid, timeout: timeout)
        if let focused = copyAttribute(appEl, kAXFocusedWindowAttribute),
           CFGetTypeID(focused) == AXUIElementGetTypeID() {
            return (focused as! AXUIElement)
        }
        if let main = copyAttribute(appEl, kAXMainWindowAttribute),
           CFGetTypeID(main) == AXUIElementGetTypeID() {
            return (main as! AXUIElement)
        }
        return nil
    }

    static func isMinimized(_ window: AXUIElement) -> Bool {
        boolAttribute(window, kAXMinimizedAttribute) ?? false
    }

    /// Fetches role, subrole, size, title, and minimized in a SINGLE AX IPC round-trip per window.
    static func snapshotWindow(_ window: AXUIElement, timeout: Float = 0.06) -> AXWindowSnapshot {
        AXUIElementSetMessagingTimeout(window, timeout)

        let attrs: [String] = [
            kAXRoleAttribute,
            kAXSubroleAttribute,
            kAXSizeAttribute,
            kAXTitleAttribute,
            kAXMinimizedAttribute
        ]
        var valuesRef: CFArray?
        let err = AXUIElementCopyMultipleAttributeValues(window, attrs as CFArray, [], &valuesRef)

        var role: String?
        var subrole: String?
        var size: CGSize?
        var title = ""
        var minimized = false

        if err == .success, let arr = valuesRef as? [AnyObject], arr.count == attrs.count {
            role = arr[0] as? String
            subrole = arr[1] as? String
            let sizeObj = arr[2]
            if CFGetTypeID(sizeObj) == AXValueGetTypeID() {
                var s = CGSize.zero
                if AXValueGetValue(sizeObj as! AXValue, .cgSize, &s) {
                    size = s
                }
            }
            title = (arr[3] as? String) ?? ""
            if let num = arr[4] as? NSNumber {
                minimized = num.boolValue
            }
        } else {
            // Fallback to individual queries if app doesn't support batch attribute fetch
            role = stringAttribute(window, kAXRoleAttribute)
            subrole = stringAttribute(window, kAXSubroleAttribute)
            title = stringAttribute(window, kAXTitleAttribute) ?? ""
            minimized = isMinimized(window)
        }

        var usable = true
        if let role = role, role != kAXWindowRole {
            usable = false
        }
        if let subrole = subrole {
            let excluded: Set<String> = [
                "AXSystemDialog",
                "AXUnknown",
                "AXFloatingWindow",
                "AXSystemFloatingWindow"
            ]
            if excluded.contains(subrole) {
                usable = false
            }
        }
        if let size = size, (size.width < 40 || size.height < 40) {
            usable = false
        }

        let wid = PrivateAPIs.windowID(for: window)
        return AXWindowSnapshot(
            element: window,
            windowID: wid,
            title: title,
            isMinimized: minimized,
            isUsable: usable
        )
    }

    static func snapshotWindows(for pid: pid_t, timeout: Float = 0.08) -> [AXWindowSnapshot] {
        let raw = windows(for: pid, timeout: timeout)
        guard !raw.isEmpty else { return [] }
        let snapshots = raw.map { snapshotWindow($0, timeout: timeout) }
        let usable = snapshots.filter { $0.isUsable }
        return usable.isEmpty ? snapshots : usable
    }

    /// Returns on-screen window IDs in front-to-back z-order for all normal-layer windows.
    /// Runs in-process against WindowServer (no cross-process AX IPC, <1ms).
    static func onScreenWindowZOrder() -> [(pid: pid_t, wid: CGWindowID)] {
        guard let infoList = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return []
        }

        var result: [(pid: pid_t, wid: CGWindowID)] = []
        result.reserveCapacity(infoList.count)
        for info in infoList {
            guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
                  let pid = info[kCGWindowOwnerPID as String] as? pid_t,
                  let widNum = info[kCGWindowNumber as String] as? UInt32 else {
                continue
            }
            if let alpha = info[kCGWindowAlpha as String] as? Double, alpha <= 0.01 {
                continue
            }
            result.append((pid: pid, wid: CGWindowID(widNum)))
        }
        return result
    }

    /// Fast (<0.3ms) in-process WindowServer hit-test returning the PID of the topmost normal-layer
    /// window under `point` (in Quartz global coordinates), with zero cross-process AX IPC.
    static func topmostWindowOwnerPID(at point: CGPoint) -> pid_t? {
        guard let infoList = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return nil
        }

        for info in infoList {
            guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
                  let pid = info[kCGWindowOwnerPID as String] as? pid_t,
                  let boundsDict = info[kCGWindowBounds as String] as? NSDictionary else {
                continue
            }
            if let alpha = info[kCGWindowAlpha as String] as? Double, alpha <= 0.01 {
                continue
            }
            var rect = CGRect.zero
            if CGRectMakeWithDictionaryRepresentation(boundsDict, &rect), rect.contains(point) {
                return pid
            }
        }
        return nil
    }

    /// Fast (<1ms) check via Quartz window list whether `pid` has any normal-layer window (on-screen or minimized).
    static func hasQuartzWindows(for pid: pid_t) -> Bool {
        guard let infoList = CGWindowListCopyWindowInfo(
            [.excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return false
        }
        for info in infoList {
            guard let ownerPID = info[kCGWindowOwnerPID as String] as? pid_t, ownerPID == pid,
                  let layer = info[kCGWindowLayer as String] as? Int, layer == 0 else {
                continue
            }
            if let bounds = info[kCGWindowBounds as String] as? [String: Any],
               let w = bounds["Width"] as? Double,
               let h = bounds["Height"] as? Double,
               w >= 40, h >= 40 {
                return true
            }
        }
        return false
    }
}
