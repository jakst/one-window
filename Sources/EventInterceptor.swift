import Cocoa
import ApplicationServices

final class EventInterceptor {
    static let shared = EventInterceptor()

    private let stateLock = NSLock()
    private var tapThread: Thread?
    private var tapRunLoop: CFRunLoop?
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var _isRunning: Bool = false

    /// Tracked synchronously on the tap thread so rapid Cmd+Tab / Cmd-release never races main-thread UI.
    private var isSwitcherSessionActive: Bool = false
    private var swallowNextLeftMouseUp: Bool = false

    private let systemWideAX = AXUIElementCreateSystemWide()
    private let dockEdgeMargin: CGFloat = 180

    private init() {
        AXUIElementSetMessagingTimeout(systemWideAX, 0.05)
    }

    var isRunning: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _isRunning
    }

    func clearSwitcherSession() {
        stateLock.lock()
        isSwitcherSessionActive = false
        stateLock.unlock()
    }

    @discardableResult
    func start() -> Bool {
        stateLock.lock()
        if _isRunning {
            stateLock.unlock()
            return true
        }
        stateLock.unlock()

        let readySem = DispatchSemaphore(value: 0)
        var succeeded = false

        let thread = Thread { [weak self] in
            guard let self = self else {
                readySem.signal()
                return
            }

            let mask: CGEventMask =
                (1 << CGEventType.keyDown.rawValue) |
                (1 << CGEventType.flagsChanged.rawValue) |
                (1 << CGEventType.leftMouseDown.rawValue) |
                (1 << CGEventType.leftMouseUp.rawValue)

            let refcon = Unmanaged.passUnretained(self).toOpaque()
            guard let tap = CGEvent.tapCreate(
                tap: .cgSessionEventTap,
                place: .headInsertEventTap,
                options: .defaultTap,
                eventsOfInterest: mask,
                callback: { proxy, type, event, refcon in
                    guard let refcon = refcon else {
                        return Unmanaged.passUnretained(event)
                    }
                    let interceptor = Unmanaged<EventInterceptor>.fromOpaque(refcon).takeUnretainedValue()
                    return interceptor.handleEvent(proxy: proxy, type: type, event: event)
                },
                userInfo: refcon
            ) else {
                succeeded = false
                readySem.signal()
                return
            }

            let rl = CFRunLoopGetCurrent()
            let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
            CFRunLoopAddSource(rl, source, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)

            self.stateLock.lock()
            self.eventTap = tap
            self.runLoopSource = source
            self.tapRunLoop = rl
            self._isRunning = true
            self.stateLock.unlock()

            succeeded = true
            readySem.signal()

            CFRunLoopRun()

            self.stateLock.lock()
            if let t = self.eventTap {
                CGEvent.tapEnable(tap: t, enable: false)
            }
            if let s = self.runLoopSource, let r = self.tapRunLoop {
                CFRunLoopRemoveSource(r, s, .commonModes)
            }
            self.eventTap = nil
            self.runLoopSource = nil
            self.tapRunLoop = nil
            self._isRunning = false
            self.isSwitcherSessionActive = false
            self.swallowNextLeftMouseUp = false
            self.stateLock.unlock()
        }

        thread.name = "local.jakob.OneWindow.eventTap"
        thread.qualityOfService = .userInteractive
        self.tapThread = thread
        thread.start()

        _ = readySem.wait(timeout: .now() + 2.0)
        return succeeded
    }

    func stop() {
        stateLock.lock()
        let rl = tapRunLoop
        stateLock.unlock()
        if let rl = rl {
            CFRunLoopStop(rl)
        }
        tapThread = nil
    }

    // MARK: - Event Handling (runs on dedicated high-priority tap thread — must return immediately!)

    private func handleEvent(
        proxy: CGEventTapProxy,
        type: CGEventType,
        event: CGEvent
    ) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            stateLock.lock()
            let tap = eventTap
            stateLock.unlock()
            if let tap = tap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        switch type {
        case .keyDown:
            if handleKeyDown(event) {
                return nil
            }
        case .flagsChanged:
            handleFlagsChanged(event)
        case .leftMouseDown:
            if handleLeftMouseDown(event) {
                return nil
            }
        case .leftMouseUp:
            if swallowNextLeftMouseUp {
                swallowNextLeftMouseUp = false
                return nil
            }
        default:
            break
        }

        return Unmanaged.passUnretained(event)
    }

    // MARK: - Keyboard (Cmd+Tab) — ZERO blocking IPC, <10µs callback!

    private func handleKeyDown(_ event: CGEvent) -> Bool {
        guard Settings.shared.interceptCmdTab else { return false }

        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
        let flags = event.flags
        let hasCmd = flags.contains(.maskCommand)
        let hasShift = flags.contains(.maskShift)
        let hasExtraMods = flags.contains(.maskControl) || flags.contains(.maskAlternate)

        // Open / step with Cmd+Tab (keyCode 48)
        if keyCode == 48 && hasCmd && !hasExtraMods {
            stateLock.lock()
            isSwitcherSessionActive = true
            stateLock.unlock()

            DispatchQueue.main.async {
                SwitcherController.shared.showOrStep(reverse: hasShift)
            }
            return true
        }

        stateLock.lock()
        let active = isSwitcherSessionActive
        stateLock.unlock()

        guard active else { return false }

        switch keyCode {
        case 53: // Escape
            stateLock.lock()
            isSwitcherSessionActive = false
            stateLock.unlock()
            DispatchQueue.main.async {
                SwitcherController.shared.cancel()
            }
            return true
        case 123, 126: // Left / Up arrow
            DispatchQueue.main.async {
                SwitcherController.shared.step(reverse: true)
            }
            return true
        case 124, 125: // Right / Down arrow
            DispatchQueue.main.async {
                SwitcherController.shared.step(reverse: false)
            }
            return true
        case 50 where hasCmd && !hasExtraMods: // Cmd+` steps backward while HUD is open
            DispatchQueue.main.async {
                SwitcherController.shared.step(reverse: true)
            }
            return true
        case 13 where hasCmd && !hasExtraMods: // Cmd+W closes selected window
            DispatchQueue.main.async {
                SwitcherController.shared.closeSelectedWindow()
            }
            return true
        case 12 where hasCmd && !hasExtraMods: // Cmd+Q quits selected app
            DispatchQueue.main.async {
                SwitcherController.shared.quitSelectedApp()
            }
            return true
        case 4 where hasCmd && !hasExtraMods: // Cmd+H hides/unhides selected app
            DispatchQueue.main.async {
                SwitcherController.shared.toggleHideSelectedApp()
            }
            return true
        default:
            return false
        }
    }

    private func handleFlagsChanged(_ event: CGEvent) {
        stateLock.lock()
        let active = isSwitcherSessionActive
        if active && !event.flags.contains(.maskCommand) {
            isSwitcherSessionActive = false
            stateLock.unlock()
            DispatchQueue.main.async {
                SwitcherController.shared.commit()
            }
        } else {
            stateLock.unlock()
        }
    }

    // MARK: - Mouse (Dock clicks)

    private func handleLeftMouseDown(_ event: CGEvent) -> Bool {
        guard Settings.shared.interceptDockClicks else { return false }

        stateLock.lock()
        let switcherActive = isSwitcherSessionActive
        stateLock.unlock()
        guard !switcherActive else { return false }

        let flags = event.flags
        if flags.contains(.maskCommand) ||
           flags.contains(.maskAlternate) ||
           flags.contains(.maskControl) ||
           flags.contains(.maskShift) {
            return false
        }

        let loc = event.location
        guard isNearPotentialDockEdge(loc) else {
            return false
        }

        var elementRef: AXUIElement?
        let err = AXUIElementCopyElementAtPosition(systemWideAX, Float(loc.x), Float(loc.y), &elementRef)
        guard err == .success, let element = elementRef else {
            return false
        }

        guard let role = AXHelpers.stringAttribute(element, kAXRoleAttribute),
              role == "AXDockItem",
              let subrole = AXHelpers.stringAttribute(element, kAXSubroleAttribute),
              subrole == "AXApplicationDockItem" else {
            return false
        }

        if let elPID = AXHelpers.pid(of: element),
           let owner = NSRunningApplication(processIdentifier: elPID),
           owner.bundleIdentifier != "com.apple.dock" {
            return false
        }

        guard let targetApp = resolveRunningApp(fromDockItem: element) else {
            return false
        }

        // Check real cached AX windows (avoids false positives like Finder's offscreen Quartz helper windows).
        // If the app has 0 open windows, let the Dock click pass through so macOS opens a new window normally.
        if !WindowTracker.shared.hasCachedWindows(for: targetApp.processIdentifier) {
            return false
        }

        swallowNextLeftMouseUp = true
        DispatchQueue.main.async {
            SingleWindowFocuser.focusLatestWindow(
                of: targetApp,
                activateIfNoWindows: false,
                reopenIfNoWindows: true
            )
        }
        return true
    }

    private func isNearPotentialDockEdge(_ point: CGPoint) -> Bool {
        var displayCount: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &displayCount) == .success, displayCount > 0 else {
            return true
        }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(displayCount))
        guard CGGetActiveDisplayList(displayCount, &displays, &displayCount) == .success else {
            return true
        }

        for displayID in displays {
            let bounds = CGDisplayBounds(displayID)
            if bounds.contains(point) {
                let nearBottom = (bounds.maxY - point.y) <= dockEdgeMargin
                let nearLeft = (point.x - bounds.minX) <= dockEdgeMargin
                let nearRight = (bounds.maxX - point.x) <= dockEdgeMargin
                return nearBottom || nearLeft || nearRight
            }
        }
        return false
    }

    private func resolveRunningApp(fromDockItem element: AXUIElement) -> NSRunningApplication? {
        if let url = AXHelpers.urlAttribute(element, kAXURLAttribute),
           let bundle = Bundle(url: url),
           let bundleID = bundle.bundleIdentifier {
            if let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first(where: { !$0.isTerminated }) {
                return running
            }
        }

        if let title = AXHelpers.stringAttribute(element, kAXTitleAttribute) {
            return NSWorkspace.shared.runningApplications.first {
                $0.activationPolicy == .regular &&
                !$0.isTerminated &&
                $0.localizedName == title
            }
        }

        return nil
    }
}
