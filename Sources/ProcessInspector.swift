import Cocoa
import Darwin

struct ProcessArgsInfo {
    let execPath: String
    let args: [String]
}

enum ProcessInspector {
    /// Reads executable path and argv for `pid` using `sysctl` (`KERN_PROCARGS2`).
    /// Returns `nil` if the process exited or isn't readable (e.g. owned by another user).
    static func readProcArgs(pid: pid_t) -> ProcessArgsInfo? {
        guard pid > 0 else { return nil }

        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size: Int = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0,
              size > MemoryLayout<Int32>.size else {
            return nil
        }

        // Add small headroom in case buffer size changed slightly between calls
        var bufSize = size + 256
        var buffer = [UInt8](repeating: 0, count: bufSize)
        guard sysctl(&mib, 3, &buffer, &bufSize, nil, 0) == 0,
              bufSize > MemoryLayout<Int32>.size else {
            return nil
        }

        let argc = buffer.withUnsafeBytes { $0.load(as: Int32.self) }
        var idx = MemoryLayout<Int32>.size

        func readCString() -> String? {
            guard idx < bufSize else { return nil }
            let start = idx
            while idx < bufSize && buffer[idx] != 0 {
                idx += 1
            }
            let s = String(decoding: buffer[start..<idx], as: UTF8.self)
            if idx < bufSize { idx += 1 }
            return s
        }

        guard let execPath = readCString() else { return nil }
        while idx < bufSize && buffer[idx] == 0 {
            idx += 1
        }

        var args: [String] = []
        let argCount = max(0, min(Int(argc), 512))
        args.reserveCapacity(argCount)
        for _ in 0..<argCount {
            guard let arg = readCString() else { break }
            args.append(arg)
        }

        return ProcessArgsInfo(execPath: execPath, args: args)
    }

    /// Detects agent-spawned / automated browsers via bundle ID, executable path,
    /// and `KERN_PROCARGS2` CLI flags (Playwright, Puppeteer, Selenium, Chrome for Testing, CDP, etc.).
    static func isAutomatedBrowser(app: NSRunningApplication) -> Bool {
        let bundleID = (app.bundleIdentifier ?? "").lowercased()
        let localizedName = (app.localizedName ?? "").lowercased()
        let bundlePath = (app.bundleURL?.path ?? "").lowercased()
        let procInfo = readProcArgs(pid: app.processIdentifier)
        let execPath = (procInfo?.execPath ?? "").lowercased()

        // 1. Dedicated automated / testing browser bundle IDs
        let dedicatedBundleIDs: Set<String> = [
            "com.google.chrome.for.testing",
            "com.microsoft.edgemac.testing",
            "org.webkit.playwright"
        ]
        if dedicatedBundleIDs.contains(bundleID) {
            return true
        }
        if bundleID.contains("playwright") || bundleID.contains("puppeteer") ||
           bundleID.contains("chromedriver") || bundleID.contains("geckodriver") {
            return true
        }

        // 2. Known automated browser binary names / install paths
        let combinedMeta = "\(localizedName) \(bundlePath) \(execPath)"
        let dedicatedPathMarkers = [
            "google chrome for testing",
            "chrome-headless-shell",
            "ms-playwright",
            "/playwright/",
            "playwright.app",
            "/puppeteer/",
            "chrome-for-testing",
            "chromium-headless-shell"
        ]
        for marker in dedicatedPathMarkers {
            if combinedMeta.contains(marker) {
                return true
            }
        }

        // 3. Automation CLI flags — restricted to browser processes so normal IDEs/Electron apps
        //    (e.g. VS Code running with a debug port) are never falsely classified as automated browsers.
        guard looksLikeBrowser(bundleID: bundleID, name: localizedName, path: combinedMeta) else {
            return false
        }

        guard let args = procInfo?.args, args.count > 1 else {
            return false
        }

        let automationFlagPrefixes = [
            "--enable-automation",
            "--remote-debugging-port",
            "--remote-debugging-pipe",
            "--test-type",
            "--marionette",
            "-marionette",
            "--webdriver",
            "--headless",
            "--disable-blink-features=automationcontrolled"
        ]

        let automatedProfileMarkers = [
            "playwright",
            "puppeteer",
            "mcp-chrome",
            "selenium",
            "webdriver"
        ]

        for rawArg in args.dropFirst() {
            let arg = rawArg.lowercased()
            for prefix in automationFlagPrefixes {
                if arg == prefix || arg.hasPrefix(prefix + "=") {
                    return true
                }
            }
            if arg.hasPrefix("--user-data-dir=") || arg.hasPrefix("-profile") {
                for marker in automatedProfileMarkers {
                    if arg.contains(marker) {
                        return true
                    }
                }
            }
        }

        return false
    }

    private static func looksLikeBrowser(bundleID: String, name: String, path: String) -> Bool {
        let browserBundleIDs: Set<String> = [
            "com.google.chrome",
            "com.google.chrome.canary",
            "com.google.chrome.beta",
            "com.google.chrome.dev",
            "org.chromium.chromium",
            "com.microsoft.edgemac",
            "com.microsoft.edgemac.canary",
            "com.microsoft.edgemac.beta",
            "com.microsoft.edgemac.dev",
            "com.brave.browser",
            "com.brave.browser.beta",
            "com.brave.browser.nightly",
            "org.mozilla.firefox",
            "org.mozilla.firefoxdeveloperedition",
            "org.mozilla.nightly",
            "com.apple.safari",
            "com.apple.safaritechnologypreview",
            "company.thebrowser.browser", // Arc
            "com.operasoftware.opera",
            "com.vivaldi.vivaldi"
        ]
        if browserBundleIDs.contains(bundleID) {
            return true
        }

        let browserTokens = [
            "chrome",
            "chromium",
            "firefox",
            "webkit",
            "safari",
            "msedge",
            "microsoft edge",
            "brave browser"
        ]
        for token in browserTokens {
            if name.contains(token) || path.contains(token) {
                return true
            }
        }
        return false
    }
}
