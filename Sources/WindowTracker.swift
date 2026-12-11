import Cocoa
import ApplicationServices

struct WindowKey: Hashable {
    let pid: pid_t
    let wid: CGWindowID
}

struct TrustedWindowTarget {
    let app: NSRunningApplication
    let windowID: CGWindowID?
}

struct WindowItem {
    let app: NSRunningApplication
    let windowElement: AXUIElement?
    let windowID: CGWindowID?
    let title: String
    let isMinimized: Bool
    let isHidden: Bool

    var displayTitle: String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return trimmed
        }
        return app.localizedName ?? "Window"
    }

    var appName: String {
        app.localizedName ?? ""
    }

    var key: WindowKey? {
        windowID.map { WindowKey(pid: app.processIdentifier, wid: $0) }
    }
}

final class WindowTracker {
    static let shared = WindowTracker()

    /// Running regular apps in Most-Recently-Used order (index 0 = most recent).
    private var mruAppPIDs: [pid_t] = []

    /// Per-app MRU list of CGWindowIDs (index 0 = most recently focused window of that app).
    private var mruWindowIDsByPID: [pid_t: [CGWindowID]] = [:]

    /// Global MRU list of individual windows across all apps (index 0 = most recently focused window).
    private var globalMRUWindows: [WindowKey] = []

    /// Cached per-PID AX window snapshots so Cmd+Tab opens in <1ms with zero synchronous AX IPC.
    private var cachedSnapshotsByPID: [pid_t: [AXWindowSnapshot]] = [:]

    /// Thread-safe window-count cache for the background CGEventTap thread (Dock click check).
    private let countLock = NSLock()
    private var cachedWindowCountByPID: [pid_t: Int] = [:]

    /// Active AXObservers keyed by app PID so we catch same-app window switches, creates, closes, minimizes.
    private var observers: [pid_t: AXObserver] = [:]

    private let myPID = ProcessInfo.processInfo.processIdentifier
    private let refreshQueue = DispatchQueue(label: "local.jakob.OneWindow.refresh", qos: .userInteractive)
    private var workspaceObservers: [NSObjectProtocol] = []
    private var periodicRefreshTimer: Timer?
    private var isFullRefreshRunning = false

    private init() {}

    func start() {
        seedInitialOrder()
        subscribeWorkspaceNotifications()
        if AXIsProcessTrusted() {
            onAccessibilityGranted()
        }
    }

    func onAccessibilityGranted() {
        attachObserversToAllRegularApps()
        refreshAllAppsAsync()
        startPeriodicRefresh()
    }

    /// Returns currently running regular apps ordered by MRU (instant, no AX IPC).
    func orderedApps() -> [NSRunningApplication] {
        let regularApps = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && $0.processIdentifier != myPID && !$0.isTerminated
        }
        var byPID: [pid_t: NSRunningApplication] = [:]
        for app in regularApps {
            byPID[app.processIdentifier] = app
        }

        var ordered: [NSRunningApplication] = []
        var seen = Set<pid_t>()

        if let front = NSWorkspace.shared.frontmostApplication,
           let frontApp = byPID[front.processIdentifier] {
            ordered.append(frontApp)
            seen.insert(frontApp.processIdentifier)
            promoteApp(frontApp.processIdentifier)
        }

        for pid in mruAppPIDs {
            if !seen.contains(pid), let app = byPID[pid] {
                ordered.append(app)
                seen.insert(pid)
            }
        }

        for app in regularApps where !seen.contains(app.processIdentifier) {
            ordered.append(app)
            mruAppPIDs.append(app.processIdentifier)
            seen.insert(app.processIdentifier)
        }

        mruAppPIDs = ordered.map { $0.processIdentifier }
        return ordered
    }

    /// Instant (<1ms, zero cross-process AX IPC) ordered window list built from the live cache + Quartz z-order.
    func cachedOrderedWindows() -> [WindowItem] {
        let apps = orderedApps()
        let zOrder = AXHelpers.onScreenWindowZOrder()

        var zRank: [WindowKey: Int] = [:]
        for (idx, entry) in zOrder.enumerated() {
            let key = WindowKey(pid: entry.pid, wid: entry.wid)
            if zRank[key] == nil {
                zRank[key] = idx
            }
        }

        var mruRank: [WindowKey: Int] = [:]
        for (idx, key) in globalMRUWindows.enumerated() {
            if mruRank[key] == nil {
                mruRank[key] = idx
            }
        }

        struct Candidate {
            let item: WindowItem
            let key: WindowKey?
            let appIndex: Int
            let localIndex: Int
        }

        var activeCandidates: [Candidate] = []
        var minimizedCandidates: [Candidate] = []
        var windowlessApps: [WindowItem] = []

        for (aIdx, app) in apps.enumerated() {
            let pid = app.processIdentifier
            let snapshots = cachedSnapshotsByPID[pid] ?? []

            if snapshots.isEmpty {
                windowlessApps.append(
                    WindowItem(
                        app: app,
                        windowElement: nil,
                        windowID: nil,
                        title: app.localizedName ?? "",
                        isMinimized: false,
                        isHidden: app.isHidden
                    )
                )
                continue
            }

            var seenWIDs = Set<CGWindowID>()
            for (wIdx, snap) in snapshots.enumerated() {
                if let w = snap.windowID {
                    if seenWIDs.contains(w) { continue }
                    seenWIDs.insert(w)
                }

                let item = WindowItem(
                    app: app,
                    windowElement: snap.element,
                    windowID: snap.windowID,
                    title: snap.title,
                    isMinimized: snap.isMinimized,
                    isHidden: app.isHidden
                )
                let key = snap.windowID.map { WindowKey(pid: pid, wid: $0) }
                let candidate = Candidate(item: item, key: key, appIndex: aIdx, localIndex: wIdx)

                if snap.isMinimized {
                    minimizedCandidates.append(candidate)
                } else {
                    activeCandidates.append(candidate)
                }
            }
        }

        let comparator: (Candidate, Candidate) -> Bool = { lhs, rhs in
            let lhsMRU = lhs.key.flatMap { mruRank[$0] }
            let rhsMRU = rhs.key.flatMap { mruRank[$0] }
            if let l = lhsMRU, let r = rhsMRU, l != r {
                return l < r
            }
            if lhsMRU != nil && rhsMRU == nil { return true }
            if lhsMRU == nil && rhsMRU != nil { return false }

            let lhsZ = lhs.key.flatMap { zRank[$0] }
            let rhsZ = rhs.key.flatMap { zRank[$0] }
            if let l = lhsZ, let r = rhsZ, l != r {
                return l < r
            }
            if lhsZ != nil && rhsZ == nil { return true }
            if lhsZ == nil && rhsZ != nil { return false }

            if lhs.appIndex != rhs.appIndex {
                return lhs.appIndex < rhs.appIndex
            }
            return lhs.localIndex < rhs.localIndex
        }

        activeCandidates.sort(by: comparator)
        minimizedCandidates.sort(by: comparator)

        return activeCandidates.map(\.item) + minimizedCandidates.map(\.item) + windowlessApps
    }

    func trackedWindowIDs(for pid: pid_t) -> [CGWindowID] {
        mruWindowIDsByPID[pid] ?? []
    }

    func recordFocusedWindow(pid: pid_t, windowID: CGWindowID) {
        guard windowID != 0, pid != myPID else { return }

        var list = mruWindowIDsByPID[pid] ?? []
        list.removeAll { $0 == windowID }
        list.insert(windowID, at: 0)
        if list.count > 40 {
            list.removeLast(list.count - 40)
        }
        mruWindowIDsByPID[pid] = list

        let key = WindowKey(pid: pid, wid: windowID)
        globalMRUWindows.removeAll { $0 == key }
        globalMRUWindows.insert(key, at: 0)
        if globalMRUWindows.count > 200 {
            globalMRUWindows.removeLast(globalMRUWindows.count - 200)
        }
    }

    func promoteApp(_ pid: pid_t) {
        guard pid != myPID else { return }
        mruAppPIDs.removeAll { $0 == pid }
        mruAppPIDs.insert(pid, at: 0)
    }

    /// Returns the most recently trusted focused window (excluding `excludedPID`), used by FocusGuard
    /// to bounce focus back to the exact single window the user was working in.
    func lastTrustedWindow(excluding excludedPID: pid_t) -> TrustedWindowTarget? {
        // 1. Prefer the most recent window in globalMRUWindows whose owning app is still running
        for key in globalMRUWindows where key.pid != excludedPID && key.pid != myPID {
            if let app = NSRunningApplication(processIdentifier: key.pid),
               !app.isTerminated,
               app.activationPolicy == .regular {
                return TrustedWindowTarget(app: app, windowID: key.wid)
            }
        }

        // 2. Fallback to the most recent app in mruAppPIDs
        for pid in mruAppPIDs where pid != excludedPID && pid != myPID {
            if let app = NSRunningApplication(processIdentifier: pid),
               !app.isTerminated,
               app.activationPolicy == .regular {
                let wid = mruWindowIDsByPID[pid]?.first
                return TrustedWindowTarget(app: app, windowID: wid)
            }
        }

        return nil
    }

    /// Looks up a cached AXUIElement for `(pid, windowID)` without doing cross-process AX IPC.
    func cachedWindowElement(pid: pid_t, windowID: CGWindowID) -> AXUIElement? {
        cachedSnapshotsByPID[pid]?.first(where: { $0.windowID == windowID })?.element
    }

    /// Thread-safe, zero-IPC check used by the Dock click tap to see if an app has any real open AX windows.
    func hasCachedWindows(for pid: pid_t) -> Bool {
        countLock.lock()
        defer { countLock.unlock() }
        return (cachedWindowCountByPID[pid] ?? 0) > 0
    }

    private func setCachedSnapshots(_ snapshots: [AXWindowSnapshot], for pid: pid_t) {
        cachedSnapshotsByPID[pid] = snapshots
        countLock.lock()
        cachedWindowCountByPID[pid] = snapshots.count
        countLock.unlock()
    }

    /// Asynchronously refreshes AX window snapshots for a single app without blocking the main thread.
    func refreshAppAsync(_ pid: pid_t, completion: (() -> Void)? = nil) {
        guard AXIsProcessTrusted(), pid != myPID else {
            completion?()
            return
        }
        refreshQueue.async { [weak self] in
            let snapshots = AXHelpers.snapshotWindows(for: pid, timeout: 0.08)
            var focusedWID: CGWindowID?
            if let focused = AXHelpers.focusedWindow(for: pid, timeout: 0.06) {
                focusedWID = PrivateAPIs.windowID(for: focused)
            }
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.setCachedSnapshots(snapshots, for: pid)
                if let wid = focusedWID, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid {
                    self.recordFocusedWindow(pid: pid, windowID: wid)
                }
                completion?()
            }
        }
    }

    /// Asynchronously refreshes AX window snapshots for all running regular apps off the main thread.
    func refreshAllAppsAsync(completion: (() -> Void)? = nil) {
        guard AXIsProcessTrusted() else {
            completion?()
            return
        }
        let pids = orderedApps().map(\.processIdentifier)
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier

        refreshQueue.async { [weak self] in
            guard let self = self else { return }
            if self.isFullRefreshRunning {
                if let completion = completion {
                    DispatchQueue.main.async(execute: completion)
                }
                return
            }
            self.isFullRefreshRunning = true
            defer { self.isFullRefreshRunning = false }

            var results: [pid_t: [AXWindowSnapshot]] = [:]
            var frontFocusedWID: CGWindowID?

            for pid in pids {
                results[pid] = AXHelpers.snapshotWindows(for: pid, timeout: 0.06)
                if pid == frontPID, let focused = AXHelpers.focusedWindow(for: pid, timeout: 0.05) {
                    frontFocusedWID = PrivateAPIs.windowID(for: focused)
                }
            }

            DispatchQueue.main.async {
                for (pid, snaps) in results {
                    self.setCachedSnapshots(snaps, for: pid)
                }
                if let fpid = frontPID, let wid = frontFocusedWID {
                    self.recordFocusedWindow(pid: fpid, windowID: wid)
                }
                completion?()
            }
        }
    }

    // MARK: - Private

    private func startPeriodicRefresh() {
        periodicRefreshTimer?.invalidate()
        periodicRefreshTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            guard let self = self, !SwitcherController.shared.isVisible else { return }
            self.refreshAllAppsAsync()
        }
    }

    private func seedInitialOrder() {
        let regularApps = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && $0.processIdentifier != myPID && !$0.isTerminated
        }
        let regularPIDs = Set(regularApps.map { $0.processIdentifier })

        var ordered: [pid_t] = []
        var seen = Set<pid_t>()

        if let front = NSWorkspace.shared.frontmostApplication,
           regularPIDs.contains(front.processIdentifier) {
            ordered.append(front.processIdentifier)
            seen.insert(front.processIdentifier)
        }

        let zOrder = AXHelpers.onScreenWindowZOrder()
        for entry in zOrder {
            if regularPIDs.contains(entry.pid) {
                if !seen.contains(entry.pid) {
                    ordered.append(entry.pid)
                    seen.insert(entry.pid)
                }
                if mruWindowIDsByPID[entry.pid] == nil {
                    mruWindowIDsByPID[entry.pid] = [entry.wid]
                } else if !(mruWindowIDsByPID[entry.pid]!.contains(entry.wid)) {
                    mruWindowIDsByPID[entry.pid]!.append(entry.wid)
                }
                let key = WindowKey(pid: entry.pid, wid: entry.wid)
                if !globalMRUWindows.contains(key) {
                    globalMRUWindows.append(key)
                }
            }
        }

        for app in regularApps where !seen.contains(app.processIdentifier) {
            ordered.append(app.processIdentifier)
            seen.insert(app.processIdentifier)
        }

        mruAppPIDs = ordered
    }

    private func subscribeWorkspaceNotifications() {
        let nc = NSWorkspace.shared.notificationCenter

        let actObs = nc.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self = self,
                  let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.processIdentifier != self.myPID else { return }

            // Check focus-steal guard BEFORE promoting this app in MRU order
            if FocusGuard.shared.handleAppActivated(app) {
                return
            }

            guard app.activationPolicy == .regular else { return }
            let pid = app.processIdentifier
            self.promoteApp(pid)
            self.attachObserver(for: pid)
            self.refreshAppAsync(pid)
        }

        let launchObs = nc.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self = self,
                  let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.processIdentifier != self.myPID else { return }

            FocusGuard.shared.handleAppLaunched(app)

            guard app.activationPolicy == .regular else { return }
            let pid = app.processIdentifier
            if !self.mruAppPIDs.contains(pid) {
                self.mruAppPIDs.append(pid)
            }
            self.attachObserver(for: pid)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                self.refreshAppAsync(pid)
            }
        }

        let termObs = nc.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self = self,
                  let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            let pid = app.processIdentifier
            FocusGuard.shared.handleAppTerminated(pid: pid)
            self.mruAppPIDs.removeAll { $0 == pid }
            self.mruWindowIDsByPID.removeValue(forKey: pid)
            self.globalMRUWindows.removeAll { $0.pid == pid }
            self.cachedSnapshotsByPID.removeValue(forKey: pid)
            self.countLock.lock()
            self.cachedWindowCountByPID.removeValue(forKey: pid)
            self.countLock.unlock()
            self.detachObserver(for: pid)
        }

        let hideObs = nc.addObserver(
            forName: NSWorkspace.didHideApplicationNotification,
            object: nil,
            queue: .main
        ) { note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            FocusGuard.shared.recordAppHiddenOrMinimized(pid: app.processIdentifier)
        }

        workspaceObservers = [actObs, launchObs, termObs, hideObs]
    }

    private func attachObserversToAllRegularApps() {
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular && app.processIdentifier != myPID {
            attachObserver(for: app.processIdentifier)
        }
    }

    private func attachObserver(for pid: pid_t) {
        guard AXIsProcessTrusted(), observers[pid] == nil else { return }

        var observerRef: AXObserver?
        let callback: AXObserverCallback = { _, element, notification, refcon in
            guard let refcon = refcon else { return }
            let tracker = Unmanaged<WindowTracker>.fromOpaque(refcon).takeUnretainedValue()
            let notifName = notification as String
            guard let elPID = AXHelpers.pid(of: element) else { return }

            if notifName == kAXWindowMiniaturizedNotification {
                DispatchQueue.main.async {
                    FocusGuard.shared.recordAppHiddenOrMinimized(pid: elPID)
                    tracker.refreshAppAsync(elPID)
                }
            } else if notifName == kAXFocusedWindowChangedNotification || notifName == kAXMainWindowChangedNotification {
                let wid = PrivateAPIs.windowID(for: element)
                DispatchQueue.main.async {
                    if let wid = wid {
                        tracker.recordFocusedWindow(pid: elPID, windowID: wid)
                    }
                    tracker.refreshAppAsync(elPID)
                }
            } else {
                DispatchQueue.main.async {
                    tracker.refreshAppAsync(elPID)
                }
            }
        }

        let err = AXObserverCreate(pid, callback, &observerRef)
        guard err == .success, let observer = observerRef else { return }

        let appEl = AXHelpers.appElement(for: pid)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let notifications = [
            kAXFocusedWindowChangedNotification,
            kAXMainWindowChangedNotification,
            kAXWindowCreatedNotification,
            kAXUIElementDestroyedNotification,
            kAXWindowMiniaturizedNotification,
            kAXWindowDeminiaturizedNotification,
            kAXTitleChangedNotification
        ]
        for notif in notifications {
            AXObserverAddNotification(observer, appEl, notif as CFString, refcon)
        }

        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
        observers[pid] = observer
    }

    private func detachObserver(for pid: pid_t) {
        guard let observer = observers.removeValue(forKey: pid) else { return }
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
    }
}
