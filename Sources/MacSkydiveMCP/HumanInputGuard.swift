import AppKit
import Carbon
import CoreGraphics
import Foundation

/// Magic tag written to CGEventField.eventSourceUserData on every synthetic event
/// so HumanInputGuard reliably distinguishes AI-generated input from physical human input.
let kSkydiveSyntheticEventTag: Int64 = 0x534B594449564501

/// Queries macOS Accessibility Server directly for the true live keyboard-focused application PID
/// (immune to NSWorkspace.frontmostApplication cache staleness in headless processes).
func liveFrontmostApplication() -> NSRunningApplication? {
    if AXIsProcessTrusted() {
        let sys = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(sys, 0.15)
        var focusedAppRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(sys, kAXFocusedApplicationAttribute as CFString, &focusedAppRef) == .success,
           let ref = focusedAppRef,
           CFGetTypeID(ref) == AXUIElementGetTypeID() {
            let appElem = unsafeBitCast(ref, to: AXUIElement.self)
            var pid: pid_t = 0
            if AXUIElementGetPid(appElem, &pid) == .success, pid > 0,
               let running = NSRunningApplication(processIdentifier: pid) {
                return running
            }
        }
    }
    return NSWorkspace.shared.frontmostApplication
}

enum GuardVerdict {
    case allowed
    case emergencyStopped(sinceMs: Int64)
    case humanQuietPeriod(remainingMs: Int64, lastActivity: String)
}

struct GuardStatus: Sendable {
    let tapActive: Bool
    let emergencyStopped: Bool
    let lastHumanActivity: String?
    let msSinceLastHumanInput: Int64?
    let quietPeriodMs: Int64
    let secureInputEnabled: Bool
    let frontmostBundleID: String?
    let frontmostAppName: String?
    let sensitiveAppActive: Bool
}

/// Passive CGEventTap monitor for physical human input detection and emergency stop.
/// - Yields immediately whenever the human user moves the mouse or presses a key (Quiet Period).
/// - Double-pressing Escape within 600ms engages an immediate Emergency Stop.
final class HumanInputGuard {
    private let lock = NSLock()
    private var tapThread: Thread?
    private var runLoop: CFRunLoop?
    private var eventTap: CFMachPort?

    private var _tapActive = false
    private var _emergencyStopped = false
    private var _emergencyStoppedAtMs: Int64 = 0
    private var _lastHumanInputMs: Int64 = 0
    private var _lastHumanActivity: String?
    private var _lastEscapeDownMs: Int64 = 0
    private var _quietPeriodMs: Int64 = 1200

    /// Callback triggered immediately on double-Escape emergency stop (e.g. to release held keys).
    var onEmergencyStop: (() -> Void)?

    /// Sensitive password/authentication apps blocked by default.
    static let defaultSensitiveBundleIDs: Set<String> = [
        "com.apple.Passwords",
        "com.apple.keychainaccess",
        "com.apple.SecurityAgent",
        "com.apple.LocalAuthenticationRemoteService",
        "com.1password.1password",
        "com.1password.safari",
        "com.bitwarden.desktop",
        "com.dashlane.dashlanephonefinal",
        "com.lastpass.LastPass",
        "com.nordsec.nordpass",
        "me.proton.pass.electron",
        "me.proton.pass.catalyst"
    ]

    var quietPeriodMs: Int64 {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _quietPeriodMs
        }
        set {
            lock.lock()
            _quietPeriodMs = max(0, min(10_000, newValue))
            lock.unlock()
        }
    }

    var isEmergencyStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _emergencyStopped
    }

    func start() {
        lock.lock()
        if tapThread != nil {
            lock.unlock()
            return
        }
        lock.unlock()

        let thread = Thread { [weak self] in
            self?.runEventTapLoop()
        }
        thread.name = "com.macskydive.human-input-guard"
        thread.qualityOfService = .userInteractive

        lock.lock()
        tapThread = thread
        lock.unlock()
        thread.start()
    }

    func stop() {
        lock.lock()
        let rl = runLoop
        let tap = eventTap
        eventTap = nil
        runLoop = nil
        _tapActive = false
        lock.unlock()

        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let rl {
            CFRunLoopStop(rl)
        }
    }

    func resumeFromEmergencyStop() {
        lock.lock()
        _emergencyStopped = false
        _emergencyStoppedAtMs = 0
        lock.unlock()
        Logger.info("Emergency stop cleared; input resumed")
    }

    func checkCanInject(ignoreQuietPeriod: Bool = false) -> GuardVerdict {
        let now = ScreenCaptureEngine.uptimeMs()
        lock.lock()
        defer { lock.unlock() }

        if _emergencyStopped {
            return .emergencyStopped(sinceMs: max(0, now - _emergencyStoppedAtMs))
        }
        if !ignoreQuietPeriod && _quietPeriodMs > 0 && _lastHumanInputMs > 0 {
            let elapsed = now - _lastHumanInputMs
            if elapsed < _quietPeriodMs {
                return .humanQuietPeriod(
                    remainingMs: _quietPeriodMs - elapsed,
                    lastActivity: _lastHumanActivity ?? "input"
                )
            }
        }
        return .allowed
    }

    func checkSensitiveTarget(allowSensitive: Bool) -> String? {
        if allowSensitive { return nil }

        if IsSecureEventInputEnabled() {
            return "macOS Secure Event Input is active (e.g. a password field or secure terminal). Automated input is blocked for safety."
        }

        if let front = liveFrontmostApplication(),
           let bundleID = front.bundleIdentifier,
           Self.defaultSensitiveBundleIDs.contains(bundleID) {
            let name = front.localizedName ?? bundleID
            return "Frontmost app '\(name)' (\(bundleID)) is on the sensitive security/password blocklist. Pass allow_sensitive_apps: true only if explicitly authorized by the user."
        }
        return nil
    }

    func status() -> GuardStatus {
        let now = ScreenCaptureEngine.uptimeMs()
        let front = liveFrontmostApplication()
        let bundleID = front?.bundleIdentifier
        let appName = front?.localizedName
        let sensitive = (bundleID.map { Self.defaultSensitiveBundleIDs.contains($0) } ?? false) || IsSecureEventInputEnabled()

        lock.lock()
        defer { lock.unlock() }
        let since: Int64? = _lastHumanInputMs > 0 ? max(0, now - _lastHumanInputMs) : nil
        return GuardStatus(
            tapActive: _tapActive,
            emergencyStopped: _emergencyStopped,
            lastHumanActivity: _lastHumanActivity,
            msSinceLastHumanInput: since,
            quietPeriodMs: _quietPeriodMs,
            secureInputEnabled: IsSecureEventInputEnabled(),
            frontmostBundleID: bundleID,
            frontmostAppName: appName,
            sensitiveAppActive: sensitive
        )
    }

    // MARK: - Private CGEventTap loop

    private func runEventTapLoop() {
        let mask: CGEventMask =
            (1 << CGEventType.mouseMoved.rawValue) |
            (1 << CGEventType.leftMouseDown.rawValue) |
            (1 << CGEventType.rightMouseDown.rawValue) |
            (1 << CGEventType.otherMouseDown.rawValue) |
            (1 << CGEventType.leftMouseDragged.rawValue) |
            (1 << CGEventType.scrollWheel.rawValue) |
            (1 << CGEventType.keyDown.rawValue)

        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let callback: CGEventTapCallBack = { _, type, event, userInfo in
            guard let userInfo else { return Unmanaged.passUnretained(event) }
            let guardObj = Unmanaged<HumanInputGuard>.fromOpaque(userInfo).takeUnretainedValue()
            guardObj.handleTapEvent(type: type, event: event)
            return Unmanaged.passUnretained(event)
        }

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: callback,
            userInfo: refcon
        ) else {
            Logger.warn("HumanInputGuard CGEventTap unavailable (grant Input Monitoring / Accessibility to enable physical interruption & Esc-Esc emergency stop)")
            lock.lock()
            _tapActive = false
            lock.unlock()
            return
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        let rl = CFRunLoopGetCurrent()!
        CFRunLoopAddSource(rl, source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        lock.lock()
        eventTap = tap
        runLoop = rl
        _tapActive = true
        lock.unlock()
        Logger.info("HumanInputGuard CGEventTap active (quiet period + double-Escape emergency stop)")

        CFRunLoopRun()
    }

    private func handleTapEvent(type: CGEventType, event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            lock.lock()
            let tap = eventTap
            lock.unlock()
            if let tap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return
        }

        // Ignore our own synthetic events
        let tag = event.getIntegerValueField(.eventSourceUserData)
        if tag == kSkydiveSyntheticEventTag {
            return
        }

        let now = ScreenCaptureEngine.uptimeMs()
        let activity: String
        var triggerEmergency = false

        switch type {
        case .keyDown:
            activity = "keyboard"
            let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
            if keyCode == Int64(kVK_Escape) {
                lock.lock()
                if _lastEscapeDownMs > 0 && (now - _lastEscapeDownMs) <= 600 {
                    _emergencyStopped = true
                    _emergencyStoppedAtMs = now
                    _lastEscapeDownMs = 0
                    triggerEmergency = true
                } else {
                    _lastEscapeDownMs = now
                }
                _lastHumanInputMs = now
                _lastHumanActivity = activity
                lock.unlock()

                if triggerEmergency {
                    Logger.warn("Double-Escape detected! Emergency stop engaged.")
                    onEmergencyStop?()
                }
                return
            }
        case .mouseMoved:
            activity = "pointer_move"
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            activity = "mouse_click"
        case .leftMouseDragged:
            activity = "mouse_drag"
        case .scrollWheel:
            activity = "scroll"
        default:
            activity = "input"
        }

        lock.lock()
        _lastHumanInputMs = now
        _lastHumanActivity = activity
        lock.unlock()
    }
}
