import Cocoa
import ApplicationServices
import Darwin

struct PSN {
    var highLongOfPSN: UInt32 = 0
    var lowLongOfPSN: UInt32 = 0
}

enum PrivateAPIs {
    private static let kCPSUserGenerated: UInt32 = 0x200

    private typealias GetProcessForPIDFunc = @convention(c) (pid_t, UnsafeMutableRawPointer) -> OSStatus
    private typealias AXUIElementGetWindowFunc = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError
    private typealias SLPSSetFrontProcessWithOptionsFunc = @convention(c) (UnsafeMutableRawPointer, CGWindowID, UInt32) -> CGError
    private typealias SLPSPostEventRecordToFunc = @convention(c) (UnsafeMutableRawPointer, UnsafeMutablePointer<UInt8>) -> CGError

    private static let skyLightHandle: UnsafeMutableRawPointer? = dlopen(
        "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight",
        RTLD_LAZY
    )

    private static let appServicesHandle: UnsafeMutableRawPointer? = dlopen(
        "/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices",
        RTLD_LAZY
    )

    private static let _getProcessForPID: GetProcessForPIDFunc? = {
        guard let h = appServicesHandle, let sym = dlsym(h, "GetProcessForPID") else { return nil }
        return unsafeBitCast(sym, to: GetProcessForPIDFunc.self)
    }()

    private static let _axUIElementGetWindow: AXUIElementGetWindowFunc? = {
        guard let h = appServicesHandle, let sym = dlsym(h, "_AXUIElementGetWindow") else { return nil }
        return unsafeBitCast(sym, to: AXUIElementGetWindowFunc.self)
    }()

    private static let _slpsSetFrontProcessWithOptions: SLPSSetFrontProcessWithOptionsFunc? = {
        guard let h = skyLightHandle, let sym = dlsym(h, "_SLPSSetFrontProcessWithOptions") else { return nil }
        return unsafeBitCast(sym, to: SLPSSetFrontProcessWithOptionsFunc.self)
    }()

    private static let _slpsPostEventRecordTo: SLPSPostEventRecordToFunc? = {
        guard let h = skyLightHandle, let sym = dlsym(h, "SLPSPostEventRecordTo") else { return nil }
        return unsafeBitCast(sym, to: SLPSPostEventRecordToFunc.self)
    }()

    static var isSingleWindowFocusAvailable: Bool {
        _getProcessForPID != nil &&
        _axUIElementGetWindow != nil &&
        _slpsSetFrontProcessWithOptions != nil &&
        _slpsPostEventRecordTo != nil
    }

    static func windowID(for element: AXUIElement) -> CGWindowID? {
        guard let fn = _axUIElementGetWindow else { return nil }
        var wid: CGWindowID = 0
        let err = fn(element, &wid)
        return (err == .success && wid != 0) ? wid : nil
    }

    static func processSerialNumber(for pid: pid_t) -> PSN? {
        guard let fn = _getProcessForPID else { return nil }
        var psn = PSN()
        let status = withUnsafeMutableBytes(of: &psn) { raw in
            fn(pid, raw.baseAddress!)
        }
        return status == noErr ? psn : nil
    }

    /// Raises and focuses ONLY the specified window of `pid` without bringing the app's
    /// other windows to the front.
    @discardableResult
    static func focusSingleWindow(pid: pid_t, windowElement: AXUIElement, windowID: CGWindowID) -> Bool {
        guard var psn = processSerialNumber(for: pid),
              let setFront = _slpsSetFrontProcessWithOptions,
              let postEvent = _slpsPostEventRecordTo else {
            return false
        }

        // 1. Activate the process for ONLY this specific window ID (not all windows).
        let frontErr = withUnsafeMutableBytes(of: &psn) { raw in
            setFront(raw.baseAddress!, windowID, kCPSUserGenerated)
        }

        // 2. Synthesize key-window event records to the target process for this window ID.
        var bytes1 = [UInt8](repeating: 0, count: 0xf8)
        bytes1[0x04] = 0xf8
        bytes1[0x08] = 0x01
        bytes1[0x3a] = 0x10
        for i in 0x20..<0x30 {
            bytes1[i] = 0xff
        }
        var wid = windowID
        withUnsafeBytes(of: &wid) { raw in
            for i in 0..<4 {
                bytes1[0x3c + i] = raw[i]
            }
        }

        var bytes2 = bytes1
        bytes2[0x08] = 0x02

        withUnsafeMutableBytes(of: &psn) { psnRaw in
            bytes1.withUnsafeMutableBufferPointer { buf in
                _ = postEvent(psnRaw.baseAddress!, buf.baseAddress!)
            }
            bytes2.withUnsafeMutableBufferPointer { buf in
                _ = postEvent(psnRaw.baseAddress!, buf.baseAddress!)
            }
        }

        // 3. Mark window main and raise ONLY this window via Accessibility.
        AXUIElementSetAttributeValue(windowElement, kAXMainAttribute as CFString, kCFBooleanTrue)
        AXUIElementPerformAction(windowElement, kAXRaiseAction as CFString)

        return frontErr == .success
    }
}
