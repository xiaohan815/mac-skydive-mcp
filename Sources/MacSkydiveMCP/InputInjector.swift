import AppKit
import Carbon
import CoreGraphics
import Foundation
import IOKit
import IOKit.hidsystem

enum MouseBackend: String, Sendable {
    case cgevent
    case iohid
}

enum InputError: LocalizedError {
    case accessibilityDenied
    case invalidKey(String)
    case iohidUnavailable(String)
    case eventCreationFailed(String)

    var errorDescription: String? {
        switch self {
        case .accessibilityDenied:
            return "Accessibility permission is required to inject mouse and keyboard events. Enable it in System Settings -> Privacy & Security -> Accessibility."
        case .invalidKey(let k):
            return "Unsupported key specification: '\(k)'"
        case .iohidUnavailable(let msg):
            return "IOHIDPostEvent backend unavailable: \(msg). Switch mouse_backend to 'cgevent' or grant Accessibility."
        case .eventCreationFailed(let msg):
            return "Failed to create CGEvent: \(msg)"
        }
    }
}

/// Dual-backend native macOS input injector (CGEvent + optional IOHIDPostEvent).
/// Tags every synthetic CGEvent with `kSkydiveSyntheticEventTag` so HumanInputGuard ignores AI actions.
final class InputInjector {
    private let lock = NSLock()
    private var _mouseBackend: MouseBackend = .cgevent
    private var _typingDelayMs: Double = 0.5 // 0.5ms inter-key pacing is ultra-fast & reliable
    private var hidConnection: io_connect_t = 0
    private var cachedLayoutMap: [Character: (CGKeyCode, Bool)]?
    private var inputSourceObserver: NSObjectProtocol?

    init() {
        inputSourceObserver = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String),
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.invalidateKeyboardLayoutCache()
        }
    }

    func invalidateKeyboardLayoutCache() {
        lock.lock()
        cachedLayoutMap = nil
        lock.unlock()
    }

    var mouseBackend: MouseBackend {
        get { lock.lock(); defer { lock.unlock() }; return _mouseBackend }
        set { lock.lock(); _mouseBackend = newValue; lock.unlock() }
    }

    var typingDelayMs: Double {
        get { lock.lock(); defer { lock.unlock() }; return _typingDelayMs }
        set { lock.lock(); _typingDelayMs = max(0.0, min(100.0, newValue)); lock.unlock() }
    }

    static func hasAccessibilityPermission() -> Bool {
        AXIsProcessTrusted()
    }

    static func hasPostEventPermission() -> Bool {
        CGPreflightPostEventAccess()
    }

    deinit {
        if let obs = inputSourceObserver {
            DistributedNotificationCenter.default().removeObserver(obs)
        }
        if hidConnection != 0 {
            IOServiceClose(hidConnection)
        }
    }

    private func makeEventSource() -> CGEventSource? {
        guard let src = CGEventSource(stateID: .hidSystemState) else { return nil }
        src.localEventsSuppressionInterval = 0.0
        src.userData = kSkydiveSyntheticEventTag
        return src
    }

    private func post(_ event: CGEvent) {
        event.setIntegerValueField(.eventSourceUserData, value: kSkydiveSyntheticEventTag)
        event.post(tap: .cghidEventTap)
    }

    private func ensureAccessibility() throws {
        guard Self.hasAccessibilityPermission() || Self.hasPostEventPermission() else {
            throw InputError.accessibilityDenied
        }
    }

    // MARK: - Mouse Actions (CGEvent + IOHIDPostEvent)

    func moveMouse(to screenPoint: CGPoint, smoothSteps: Int = 1) throws {
        try ensureAccessibility()

        if mouseBackend == .iohid {
            try moveMouseIOHID(to: screenPoint)
            return
        }

        guard let src = makeEventSource() else {
            throw InputError.eventCreationFailed("CGEventSource")
        }

        let current = CGEvent(source: nil)?.location ?? screenPoint
        let steps = max(1, min(30, smoothSteps))

        if steps == 1 {
            guard let ev = CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: screenPoint, mouseButton: .left) else {
                throw InputError.eventCreationFailed("mouseMoved")
            }
            post(ev)
        } else {
            for i in 1...steps {
                let t = Double(i) / Double(steps)
                let pt = CGPoint(
                    x: current.x + (screenPoint.x - current.x) * t,
                    y: current.y + (screenPoint.y - current.y) * t
                )
                if let ev = CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: pt, mouseButton: .left) {
                    post(ev)
                }
                usleep(4_000)
            }
        }
    }

    func click(
        at screenPoint: CGPoint,
        button: String = "left",
        clickCount: Int = 1,
        modifiers: CGEventFlags = [],
        holdMs: Int = 25
    ) throws {
        try ensureAccessibility()
        guard let src = makeEventSource() else {
            throw InputError.eventCreationFailed("CGEventSource")
        }

        let (downType, upType, cgBtn): (CGEventType, CGEventType, CGMouseButton) = {
            switch button.lowercased() {
            case "right", "r": return (.rightMouseDown, .rightMouseUp, .right)
            case "middle", "m": return (.otherMouseDown, .otherMouseUp, .center)
            default: return (.leftMouseDown, .leftMouseUp, .left)
            }
        }()

        // First position cursor cleanly
        if mouseBackend == .iohid {
            try moveMouseIOHID(to: screenPoint)
        } else if let moveEv = CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: screenPoint, mouseButton: cgBtn) {
            moveEv.flags = modifiers
            post(moveEv)
            usleep(6_000)
        }

        let count = max(1, min(3, clickCount))
        for seq in 1...count {
            guard let down = CGEvent(mouseEventSource: src, mouseType: downType, mouseCursorPosition: screenPoint, mouseButton: cgBtn),
                  let up = CGEvent(mouseEventSource: src, mouseType: upType, mouseCursorPosition: screenPoint, mouseButton: cgBtn) else {
                throw InputError.eventCreationFailed("mouse click")
            }
            down.flags = modifiers
            up.flags = modifiers
            down.setIntegerValueField(.mouseEventClickState, value: Int64(seq))
            up.setIntegerValueField(.mouseEventClickState, value: Int64(seq))
            post(down)
            usleep(UInt32(max(5, min(2000, holdMs)) * 1000))
            post(up)
            if seq < count {
                usleep(35_000)
            }
        }
    }

    func drag(from start: CGPoint, to end: CGPoint, button: String = "left", steps: Int = 12, durationMs: Int = 220) throws {
        try ensureAccessibility()
        guard let src = makeEventSource() else {
            throw InputError.eventCreationFailed("CGEventSource")
        }

        let (downType, dragType, upType, cgBtn): (CGEventType, CGEventType, CGEventType, CGMouseButton) = {
            switch button.lowercased() {
            case "right", "r": return (.rightMouseDown, .rightMouseDragged, .rightMouseUp, .right)
            case "middle", "m": return (.otherMouseDown, .otherMouseDragged, .otherMouseUp, .center)
            default: return (.leftMouseDown, .leftMouseDragged, .leftMouseUp, .left)
            }
        }()

        if let moveEv = CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: start, mouseButton: cgBtn) {
            post(moveEv)
            usleep(10_000)
        }
        guard let down = CGEvent(mouseEventSource: src, mouseType: downType, mouseCursorPosition: start, mouseButton: cgBtn) else {
            throw InputError.eventCreationFailed("dragDown")
        }
        post(down)
        usleep(25_000)

        let n = max(2, min(60, steps))
        let stepDelayUs = UInt32(max(4_000, (max(40, durationMs) * 1000) / n))
        for i in 1...n {
            let t = Double(i) / Double(n)
            let pt = CGPoint(
                x: start.x + (end.x - start.x) * t,
                y: start.y + (end.y - start.y) * t
            )
            if let dragEv = CGEvent(mouseEventSource: src, mouseType: dragType, mouseCursorPosition: pt, mouseButton: cgBtn) {
                post(dragEv)
            }
            usleep(stepDelayUs)
        }

        if let up = CGEvent(mouseEventSource: src, mouseType: upType, mouseCursorPosition: end, mouseButton: cgBtn) {
            post(up)
        }
    }

    func scroll(at screenPoint: CGPoint?, deltaX: Int32, deltaY: Int32, pixelMode: Bool = true) throws {
        try ensureAccessibility()
        if let pt = screenPoint {
            try moveMouse(to: pt, smoothSteps: 1)
            usleep(8_000)
        }
        guard let src = makeEventSource() else {
            throw InputError.eventCreationFailed("CGEventSource")
        }
        let unit: CGScrollEventUnit = pixelMode ? .pixel : .line
        guard let ev = CGEvent(scrollWheelEvent2Source: src, units: unit, wheelCount: 2, wheel1: deltaY, wheel2: deltaX, wheel3: 0) else {
            throw InputError.eventCreationFailed("scrollWheel")
        }
        post(ev)
    }

    // MARK: - Optional IOHIDPostEvent Relative Mouse (for Pointer Lock / Games / Low-level HID)

    private func openIOHIDConnection() throws -> io_connect_t {
        lock.lock()
        defer { lock.unlock() }
        if hidConnection != 0 { return hidConnection }

        guard let matching = IOServiceMatching(kIOHIDSystemClass) else {
            throw InputError.iohidUnavailable("IOServiceMatching(IOHIDSystem) failed")
        }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        guard service != 0 else {
            throw InputError.iohidUnavailable("IOHIDSystem service not found")
        }
        defer { IOObjectRelease(service) }

        var connect: io_connect_t = 0
        let kr = IOServiceOpen(service, mach_task_self_, UInt32(kIOHIDParamConnectType), &connect)
        guard kr == KERN_SUCCESS, connect != 0 else {
            throw InputError.iohidUnavailable("IOServiceOpen returned kern_return=\(kr)")
        }
        hidConnection = connect
        return connect
    }

    private func moveMouseIOHID(to screenPoint: CGPoint) throws {
        let conn = try openIOHIDConnection()
        var eventData = NXEventData()
        // Warp cursor smoothly via IOHIDPostEvent absolute screen bounds
        let loc = IOGPoint(x: Int16(clamping: Int(screenPoint.x.rounded())), y: Int16(clamping: Int(screenPoint.y.rounded())))
        let kr = IOHIDPostEvent(conn, UInt32(NX_MOUSEMOVED), loc, &eventData, UInt32(kNXEventDataVersion), 0, UInt32(kIOHIDSetCursorPosition))
        if kr != KERN_SUCCESS {
            throw InputError.iohidUnavailable("IOHIDPostEvent returned kern_return=\(kr)")
        }
    }

    // MARK: - Keyboard Actions & Ultra-fast Unicode Typing

    func pressKeyCombo(_ combo: String, holdMs: Int = 20) throws {
        try ensureAccessibility()
        let parts = combo.split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard !parts.isEmpty else { throw InputError.invalidKey(combo) }

        var flags: CGEventFlags = []
        var mainKeyName: String?

        for (idx, part) in parts.enumerated() {
            let lower = part.lowercased()
            let isLast = (idx == parts.count - 1)
            if !isLast {
                switch lower {
                case "cmd", "command", "super", "meta": flags.insert(.maskCommand)
                case "ctrl", "control": flags.insert(.maskControl)
                case "alt", "opt", "option": flags.insert(.maskAlternate)
                case "shift": flags.insert(.maskShift)
                case "fn": flags.insert(.maskSecondaryFn)
                default:
                    throw InputError.invalidKey("Unknown modifier '\(part)' in '\(combo)'")
                }
            } else {
                mainKeyName = part
            }
        }

        guard let keyName = mainKeyName else { throw InputError.invalidKey(combo) }
        guard let (keyCode, implicitShift) = resolveKeyCode(keyName) else {
            throw InputError.invalidKey(combo)
        }
        if implicitShift {
            flags.insert(.maskShift)
        }

        guard let src = makeEventSource(),
              let down = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: false) else {
            throw InputError.eventCreationFailed("keyboardEvent")
        }

        down.flags = flags
        up.flags = flags
        post(down)
        usleep(UInt32(max(5, min(2000, holdMs)) * 1000))
        post(up)
    }

    /// Ultra-fast Unicode + hardware-keycode text typing (0.5ms default pacing).
    /// Resolves real hardware CGKeyCode + Shift flags via current keyboard layout for ASCII chars
    /// so keycode-driven apps (Calculator, games, shortcuts) work alongside standard text inputs.
    func typeText(_ text: String) throws {
        try ensureAccessibility()
        guard let src = makeEventSource() else {
            throw InputError.eventCreationFailed("CGEventSource")
        }

        let delayUs = UInt32(max(0, (typingDelayMs * 1000.0).rounded()))
        let layoutMap = getCachedLayoutCharMap()

        for ch in text {
            if ch == "\n" || ch == "\r" {
                try pressKeyCombo("Return", holdMs: 12)
                continue
            }
            if ch == "\t" {
                try pressKeyCombo("Tab", holdMs: 12)
                continue
            }

            let mapped: (CGKeyCode, Bool)? = ch.isASCII ? (layoutMap[ch] ?? fallbackANSIKeyCode(for: ch)) : nil
            let vKey: CGKeyCode = mapped?.0 ?? 0
            let flags: CGEventFlags = (mapped?.1 == true) ? .maskShift : []

            let utf16 = Array(String(ch).utf16)
            guard let down = CGEvent(keyboardEventSource: src, virtualKey: vKey, keyDown: true),
                  let up = CGEvent(keyboardEventSource: src, virtualKey: vKey, keyDown: false) else {
                throw InputError.eventCreationFailed("unicodeKey")
            }
            down.flags = flags
            up.flags = flags
            utf16.withUnsafeBufferPointer { buf in
                down.keyboardSetUnicodeString(stringLength: buf.count, unicodeString: buf.baseAddress)
                up.keyboardSetUnicodeString(stringLength: buf.count, unicodeString: buf.baseAddress)
            }
            post(down)
            if delayUs > 0 { usleep(delayUs) }
            post(up)
            if delayUs > 0 { usleep(delayUs) }
        }
    }

    /// Clipboard-safe paste (ideal for CJK / Chinese / multiline text):
    /// saves current string pasteboard, pastes via Cmd+V, restores previous clipboard content.
    func pasteText(_ text: String, restoreClipboard: Bool = true) throws {
        try ensureAccessibility()
        let pb = NSPasteboard.general
        let previousString = restoreClipboard ? pb.string(forType: .string) : nil
        let previousChangeCount = pb.changeCount

        pb.clearContents()
        pb.setString(text, forType: .string)
        let ourChangeCount = pb.changeCount

        usleep(20_000)
        try pressKeyCombo("cmd+v", holdMs: 25)

        if restoreClipboard {
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.18) {
                if pb.changeCount == ourChangeCount, let prev = previousString, previousChangeCount != ourChangeCount {
                    pb.clearContents()
                    pb.setString(prev, forType: .string)
                }
            }
        }
    }

    /// Best-effort release of common modifier keys on Emergency Stop.
    func releaseAllModifiers() {
        guard let src = makeEventSource() else { return }
        let modCodes: [CGKeyCode] = [
            CGKeyCode(kVK_Command), CGKeyCode(kVK_RightCommand),
            CGKeyCode(kVK_Shift), CGKeyCode(kVK_RightShift),
            CGKeyCode(kVK_Option), CGKeyCode(kVK_RightOption),
            CGKeyCode(kVK_Control), CGKeyCode(kVK_RightControl)
        ]
        for code in modCodes {
            if let up = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: false) {
                up.flags = []
                post(up)
            }
        }
    }

    // MARK: - Keycode resolution (Special keys + TIS/UCKeyTranslate dynamic layout mapping)

    private func resolveKeyCode(_ raw: String) -> (CGKeyCode, Bool)? {
        let lower = raw.lowercased()
        switch lower {
        case "return", "enter": return (CGKeyCode(kVK_Return), false)
        case "tab": return (CGKeyCode(kVK_Tab), false)
        case "space", " ": return (CGKeyCode(kVK_Space), false)
        case "backspace", "delete", "del": return (CGKeyCode(kVK_Delete), false)
        case "forwarddelete", "forward_delete": return (CGKeyCode(kVK_ForwardDelete), false)
        case "escape", "esc": return (CGKeyCode(kVK_Escape), false)
        case "up", "arrowup": return (CGKeyCode(kVK_UpArrow), false)
        case "down", "arrowdown": return (CGKeyCode(kVK_DownArrow), false)
        case "left", "arrowleft": return (CGKeyCode(kVK_LeftArrow), false)
        case "right", "arrowright": return (CGKeyCode(kVK_RightArrow), false)
        case "home": return (CGKeyCode(kVK_Home), false)
        case "end": return (CGKeyCode(kVK_End), false)
        case "pageup", "page_up", "prior": return (CGKeyCode(kVK_PageUp), false)
        case "pagedown", "page_down", "next": return (CGKeyCode(kVK_PageDown), false)
        case "f1": return (CGKeyCode(kVK_F1), false)
        case "f2": return (CGKeyCode(kVK_F2), false)
        case "f3": return (CGKeyCode(kVK_F3), false)
        case "f4": return (CGKeyCode(kVK_F4), false)
        case "f5": return (CGKeyCode(kVK_F5), false)
        case "f6": return (CGKeyCode(kVK_F6), false)
        case "f7": return (CGKeyCode(kVK_F7), false)
        case "f8": return (CGKeyCode(kVK_F8), false)
        case "f9": return (CGKeyCode(kVK_F9), false)
        case "f10": return (CGKeyCode(kVK_F10), false)
        case "f11": return (CGKeyCode(kVK_F11), false)
        case "f12": return (CGKeyCode(kVK_F12), false)
        case "cmd", "command", "super": return (CGKeyCode(kVK_Command), false)
        case "shift": return (CGKeyCode(kVK_Shift), false)
        case "option", "alt": return (CGKeyCode(kVK_Option), false)
        case "control", "ctrl": return (CGKeyCode(kVK_Control), false)
        default: break
        }

        if raw.count == 1, let ch = raw.first {
            if let mapped = lookupCurrentLayoutKeyCode(for: ch) {
                return mapped
            }
            // Fallback US ANSI map
            return fallbackANSIKeyCode(for: ch)
        }
        return nil
    }

    private func getCachedLayoutCharMap() -> [Character: (CGKeyCode, Bool)] {
        lock.lock()
        if let cached = cachedLayoutMap {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let built = buildASCIICapableLayoutCharMap()
        lock.lock()
        cachedLayoutMap = built
        lock.unlock()
        return built
    }

    /// Builds a character -> (CGKeyCode, needsShift) map from the ASCII-capable physical keyboard layout
    /// so that Chinese/CJK IMEs still resolve all 95 printable ASCII characters to real hardware keycodes.
    private func buildASCIICapableLayoutCharMap() -> [Character: (CGKeyCode, Bool)] {
        var result: [Character: (CGKeyCode, Bool)] = [:]
        let source = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue()
            ?? TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue()
        guard let source,
              let rawPtr = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else {
            return result
        }
        let layoutData = Unmanaged<CFData>.fromOpaque(rawPtr).takeUnretainedValue() as Data
        let kbdType = UInt32(LMGetKbdType())

        layoutData.withUnsafeBytes { rawBuf in
            guard let ptr = rawBuf.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else { return }
            for shift in [false, true] {
                let mods: UInt32 = shift ? UInt32(shiftKey >> 8) : 0
                for code in UInt16(0)..<UInt16(128) {
                    var deadKeyState: UInt32 = 0
                    var chars = [UniChar](repeating: 0, count: 4)
                    var length = 0
                    let status = UCKeyTranslate(
                        ptr,
                        code,
                        UInt16(kUCKeyActionDisplay),
                        mods,
                        kbdType,
                        OptionBits(kUCKeyTranslateNoDeadKeysBit),
                        &deadKeyState,
                        chars.count,
                        &length,
                        &chars
                    )
                    if status == noErr && length == 1 {
                        let str = String(utf16CodeUnits: chars, count: 1)
                        if let ch = str.first, ch.isASCII, result[ch] == nil {
                            result[ch] = (CGKeyCode(code), shift)
                        }
                    }
                }
            }
        }
        return result
    }

    private func lookupCurrentLayoutKeyCode(for target: Character) -> (CGKeyCode, Bool)? {
        getCachedLayoutCharMap()[target]
    }

    /// Self-test verifying all 95 printable ASCII characters (0x20..0x7E) resolve to hardware keycodes.
    func selfTestPrintableASCIIMapping() -> (total: Int, matched: Int, missing: [String], activeInputSourceID: String) {
        let currentSource = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue()
        var sourceID = "unknown"
        if let currentSource,
           let idPtr = TISGetInputSourceProperty(currentSource, kTISPropertyInputSourceID) {
            sourceID = Unmanaged<CFString>.fromOpaque(idPtr).takeUnretainedValue() as String
        }
        invalidateKeyboardLayoutCache()
        let layoutMap = getCachedLayoutCharMap()
        var matched = 0
        var missing: [String] = []
        for scalarVal in 32...126 {
            let ch = Character(UnicodeScalar(scalarVal)!)
            if let _ = layoutMap[ch] ?? fallbackANSIKeyCode(for: ch) {
                matched += 1
            } else {
                missing.append(String(ch))
            }
        }
        return (total: 95, matched: matched, missing: missing, activeInputSourceID: sourceID)
    }

    private func fallbackANSIKeyCode(for ch: Character) -> (CGKeyCode, Bool)? {
        let map: [Character: (Int, Bool)] = [
            " ": (kVK_Space, false),
            "a": (kVK_ANSI_A, false), "b": (kVK_ANSI_B, false), "c": (kVK_ANSI_C, false), "d": (kVK_ANSI_D, false),
            "e": (kVK_ANSI_E, false), "f": (kVK_ANSI_F, false), "g": (kVK_ANSI_G, false), "h": (kVK_ANSI_H, false),
            "i": (kVK_ANSI_I, false), "j": (kVK_ANSI_J, false), "k": (kVK_ANSI_K, false), "l": (kVK_ANSI_L, false),
            "m": (kVK_ANSI_M, false), "n": (kVK_ANSI_N, false), "o": (kVK_ANSI_O, false), "p": (kVK_ANSI_P, false),
            "q": (kVK_ANSI_Q, false), "r": (kVK_ANSI_R, false), "s": (kVK_ANSI_S, false), "t": (kVK_ANSI_T, false),
            "u": (kVK_ANSI_U, false), "v": (kVK_ANSI_V, false), "w": (kVK_ANSI_W, false), "x": (kVK_ANSI_X, false),
            "y": (kVK_ANSI_Y, false), "z": (kVK_ANSI_Z, false),
            "0": (kVK_ANSI_0, false), "1": (kVK_ANSI_1, false), "2": (kVK_ANSI_2, false), "3": (kVK_ANSI_3, false),
            "4": (kVK_ANSI_4, false), "5": (kVK_ANSI_5, false), "6": (kVK_ANSI_6, false), "7": (kVK_ANSI_7, false),
            "8": (kVK_ANSI_8, false), "9": (kVK_ANSI_9, false),
            "-": (kVK_ANSI_Minus, false), "=": (kVK_ANSI_Equal, false), "[": (kVK_ANSI_LeftBracket, false),
            "]": (kVK_ANSI_RightBracket, false), "\\": (kVK_ANSI_Backslash, false), ";": (kVK_ANSI_Semicolon, false),
            "'": (kVK_ANSI_Quote, false), ",": (kVK_ANSI_Comma, false), ".": (kVK_ANSI_Period, false),
            "/": (kVK_ANSI_Slash, false), "`": (kVK_ANSI_Grave, false),
            // Complete shifted ASCII symbols (covers all 14 symbols that map to full-width under CJK layouts)
            "!": (kVK_ANSI_1, true), "@": (kVK_ANSI_2, true), "#": (kVK_ANSI_3, true), "$": (kVK_ANSI_4, true),
            "%": (kVK_ANSI_5, true), "^": (kVK_ANSI_6, true), "&": (kVK_ANSI_7, true), "*": (kVK_ANSI_8, true),
            "(": (kVK_ANSI_9, true), ")": (kVK_ANSI_0, true), "_": (kVK_ANSI_Minus, true), "+": (kVK_ANSI_Equal, true),
            "{": (kVK_ANSI_LeftBracket, true), "}": (kVK_ANSI_RightBracket, true), "|": (kVK_ANSI_Backslash, true),
            ":": (kVK_ANSI_Semicolon, true), "\"": (kVK_ANSI_Quote, true), "<": (kVK_ANSI_Comma, true),
            ">": (kVK_ANSI_Period, true), "?": (kVK_ANSI_Slash, true), "~": (kVK_ANSI_Grave, true)
        ]
        if let (code, shift) = map[ch] {
            return (CGKeyCode(code), shift)
        }
        let lower = Character(String(ch).lowercased())
        if let (code, _) = map[lower] {
            return (CGKeyCode(code), ch.isUppercase)
        }
        return nil
    }
}
