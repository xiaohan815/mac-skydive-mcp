import AppKit
import CoreGraphics
import Foundation

private struct ActiveTaskSession {
    let id: String
    let task: String
    let expectedApp: String?
    let maxIdleSec: Int
    let startedAt: Date
    var lastActivityAt: Date
    var stepCount: Int
}

final class ToolRouter {
    private let capture = ScreenCaptureEngine()
    private let guardMonitor = HumanInputGuard()
    private let injector = InputInjector()
    private let axInspector = AccessibilityInspector()
    private let hud = OverlayHUD()
    private let stateLock = NSLock()

    // Explicit task session lifecycle state
    private var activeSession: ActiveTaskSession? = nil

    // Configurable defaults
    private var defaultMaxWidth: Int = 1280
    private var defaultQuality: Double = 0.78
    private var defaultFormat: String = "jpeg"
    private var defaultDisplayID: CGDirectDisplayID? = nil

    // Last observed coordinate mapping so image-pixel coords map cleanly to screen points
    private var lastImageWidth: Int = 1280
    private var lastImageHeight: Int = 720
    private var lastLogicalOriginRect: CGRect = CGDisplayBounds(CGMainDisplayID())

    init() {
        guardMonitor.onEmergencyStop = { [weak self] in
            self?.injector.releaseAllModifiers()
            self?.clearActiveSession()
            self?.hud.update(state: .emergencyStopped, autoHideAfter: 4.5, playSound: true)
        }
        guardMonitor.start()
    }

    deinit {
        hud.hide()
        guardMonitor.stop()
        capture.stop()
    }

    // MARK: - Tool Schema Definitions

    func toolDefinitions() -> [MCPToolDefinition] {
        [
            MCPToolDefinition(
                name: "skydive_status",
                description: "Check mac-skydive-mcp permissions (Screen Recording, Accessibility, Input Monitoring), online displays, frontmost app, HumanInputGuard status, and live SCStream frame stats.",
                inputSchema: .object([
                    "type": .string("object"),
                    "properties": .object([:]),
                    "additionalProperties": .bool(false)
                ])
            ),
            MCPToolDefinition(
                name: "skydive_observe",
                description: "Zero-cold-start screenshot from the persistent ScreenCaptureKit hot-frame buffer (~8-20ms). Returns frame_id, image dimensions, coordinate mapping, and an inline JPEG/PNG image. Use crop (in image pixels or screen points) to zoom in on small text.",
                inputSchema: .object([
                    "type": .string("object"),
                    "properties": .object([
                        "display_id": .object(["type": .string("integer"), "description": .string("Optional macOS CGDirectDisplayID; defaults to main/active display.")]),
                        "max_width": .object(["type": .string("integer"), "description": .string("Max output image width in pixels (256..3840). Default 1280.")]),
                        "quality": .object(["type": .string("number"), "description": .string("JPEG quality 0.3..0.98. Default 0.78.")]),
                        "format": .object(["type": .string("string"), "enum": .array([.string("jpeg"), .string("png")]), "description": .string("Image format. Default jpeg.")]),
                        "crop": .object([
                            "type": .string("object"),
                            "description": .string("Optional crop rectangle to zoom in for high-DPI clarity."),
                            "properties": .object([
                                "x": .object(["type": .string("number")]),
                                "y": .object(["type": .string("number")]),
                                "width": .object(["type": .string("number")]),
                                "height": .object(["type": .string("number")]),
                                "coord_space": .object(["type": .string("string"), "enum": .array([.string("image"), .string("screen")])])
                            ]),
                            "required": .array([.string("x"), .string("y"), .string("width"), .string("height")])
                        ]),
                        "wait_for_change_ms": .object(["type": .string("integer"), "description": .string("Optional: wait up to N ms for a visual change before returning.")])
                    ]),
                    "additionalProperties": .bool(false)
                ])
            ),
            MCPToolDefinition(
                name: "skydive_act",
                description: "Execute one action or a batch of actions (click, double_click, right_click, move, drag, scroll, press_key, type_text, paste_text, sleep, open_app) with optional stale-frame fence (expected_frame_id), human-interruption guard, and automatic post-action visual-change wait + inline screenshot return (3 MCP turns compressed into 1).",
                inputSchema: .object([
                    "type": .string("object"),
                    "properties": .object([
                        "action": .object([
                            "type": .string("string"),
                            "enum": .array([
                                .string("click"), .string("double_click"), .string("right_click"),
                                .string("move"), .string("drag"), .string("scroll"),
                                .string("press_key"), .string("type_text"), .string("paste_text"),
                                .string("sleep"), .string("open_app")
                            ]),
                            "description": .string("Single-action shorthand. Omit if passing 'actions' array.")
                        ]),
                        "x": .object(["type": .string("number"), "description": .string("Target X coordinate (default in last returned image pixel space).")]),
                        "y": .object(["type": .string("number"), "description": .string("Target Y coordinate (default in last returned image pixel space).")]),
                        "from_x": .object(["type": .string("number")]),
                        "from_y": .object(["type": .string("number")]),
                        "to_x": .object(["type": .string("number")]),
                        "to_y": .object(["type": .string("number")]),
                        "button": .object(["type": .string("string"), "enum": .array([.string("left"), .string("right"), .string("middle")])]),
                        "delta_x": .object(["type": .string("integer"), "description": .string("Horizontal scroll pixels (positive = right/left depending on macOS natural scroll).")]),
                        "delta_y": .object(["type": .string("integer"), "description": .string("Vertical scroll pixels (negative = scroll down on standard wheel).")]),
                        "key": .object(["type": .string("string"), "description": .string("Key or combo like 'Return', 'Escape', 'Tab', 'cmd+c', 'cmd+shift+p'.")]),
                        "text": .object(["type": .string("string"), "description": .string("Text for type_text or paste_text (prefer paste_text for Chinese/CJK or multiline text).")]),
                        "ms": .object(["type": .string("integer"), "description": .string("Duration in ms for sleep or drag.")]),
                        "app": .object(["type": .string("string"), "description": .string("App name or bundle ID for open_app.")]),
                        "actions": .object([
                            "type": .string("array"),
                            "description": .string("Ordered batch of actions executed sequentially without intermediate LLM round-trips. Each item has the same fields as single-action shorthand."),
                            "items": .object(["type": .string("object")])
                        ]),
                        "coord_space": .object([
                            "type": .string("string"),
                            "enum": .array([.string("image"), .string("screen")]),
                            "description": .string("'image' (default, matches the exact pixel dimensions of the last returned image) or 'screen' (macOS logical points).")
                        ]),
                        "expected_frame_id": .object([
                            "type": .string("integer"),
                            "description": .string("Stale-frame fence: if current screen frame_id differs, skip action and return fresh screenshot instead of clicking blindly.")
                        ]),
                        "expected_app": .object([
                            "type": .string("string"),
                            "description": .string("Target-focus fence: require frontmost app (localized name or bundle ID, e.g. 'com.apple.calculator' or 'Google Chrome') to match before every input step, preventing keystrokes/clicks from leaking into the wrong window.")
                        ]),
                        "verify_changed": .object([
                            "type": .string("boolean"),
                            "description": .string("Require a visual screen change after actions; sets verified=false if the display did not visibly change.")
                        ]),
                        "verify_text": .object([
                            "type": .string("string"),
                            "description": .string("Optional post-action outcome verification: checks whether this substring appears in the frontmost app's AX tree after actions settle, setting verified=true/false.")
                        ]),
                        "return_screenshot": .object(["type": .string("boolean"), "description": .string("Wait for screen change and return updated screenshot inline. Default true.")]),
                        "wait_timeout_ms": .object(["type": .string("integer"), "description": .string("Max ms to wait for visual change after actions. Default 700.")]),
                        "settle_ms": .object(["type": .string("integer"), "description": .string("Brief settle window after first visual change so animations finish. Default 140.")]),
                        "max_width": .object(["type": .string("integer"), "description": .string("Output screenshot max width. Default 1280.")]),
                        "ignore_quiet_period": .object(["type": .string("boolean"), "description": .string("Bypass human quiet period check (never bypasses double-Escape emergency stop). Default false.")]),
                        "allow_sensitive_apps": .object(["type": .string("boolean"), "description": .string("Allow input into password/security apps if explicitly requested by user. Default false.")])
                    ]),
                    "additionalProperties": .bool(false)
                ])
            ),
            MCPToolDefinition(
                name: "skydive_inspect_ui",
                description: "On-demand macOS Accessibility (AXUIElement) tree inspection for the frontmost app, a named app, or a specific (x,y) point. Automatically enables AXManualAccessibility for Electron/Chrome apps and projects element centers into image pixel coordinates.",
                inputSchema: .object([
                    "type": .string("object"),
                    "properties": .object([
                        "app": .object(["type": .string("string"), "description": .string("Optional app name or bundle ID. Defaults to frontmost app.")]),
                        "x": .object(["type": .string("number"), "description": .string("Optional X coordinate to inspect single element at point.")]),
                        "y": .object(["type": .string("number"), "description": .string("Optional Y coordinate to inspect single element at point.")]),
                        "coord_space": .object(["type": .string("string"), "enum": .array([.string("image"), .string("screen")])]),
                        "max_depth": .object(["type": .string("integer"), "description": .string("Tree depth limit (1..14). Default 6.")]),
                        "max_elements": .object(["type": .string("integer"), "description": .string("Max elements returned (10..500). Default 180.")]),
                        "enable_electron_ax": .object(["type": .string("boolean"), "description": .string("Set AXManualAccessibility=true for Chrome/Electron apps. Default true.")])
                    ]),
                    "additionalProperties": .bool(false)
                ])
            ),
            MCPToolDefinition(
                name: "skydive_list_apps",
                description: "List running macOS regular GUI applications (name, bundle_id, pid, is_active, is_hidden).",
                inputSchema: .object([
                    "type": .string("object"),
                    "properties": .object([:]),
                    "additionalProperties": .bool(false)
                ])
            ),
            MCPToolDefinition(
                name: "skydive_open_app",
                description: "Open or activate a macOS app by display name, bundle identifier, or .app path, and optionally return the updated screenshot.",
                inputSchema: .object([
                    "type": .string("object"),
                    "properties": .object([
                        "app": .object(["type": .string("string"), "description": .string("App name (e.g. 'Safari'), bundle ID (e.g. 'com.apple.Safari'), or full .app path.")]),
                        "return_screenshot": .object(["type": .string("boolean"), "description": .string("Return updated screenshot after activation. Default true.")]),
                        "wait_timeout_ms": .object(["type": .string("integer"), "description": .string("Max ms to wait for screen change. Default 900.")])
                    ]),
                    "required": .array([.string("app")]),
                    "additionalProperties": .bool(false)
                ])
            ),
            MCPToolDefinition(
                name: "skydive_clipboard",
                description: "Read or write the macOS general pasteboard string.",
                inputSchema: .object([
                    "type": .string("object"),
                    "properties": .object([
                        "mode": .object(["type": .string("string"), "enum": .array([.string("read"), .string("write")])]),
                        "text": .object(["type": .string("string"), "description": .string("Text to write when mode='write'.")])
                    ]),
                    "required": .array([.string("mode")]),
                    "additionalProperties": .bool(false)
                ])
            ),
            MCPToolDefinition(
                name: "skydive_resume",
                description: "Clear double-Escape emergency stop state after user confirmation, and optionally return the latest screenshot.",
                inputSchema: .object([
                    "type": .string("object"),
                    "properties": .object([
                        "return_screenshot": .object(["type": .string("boolean"), "description": .string("Default false.")])
                    ]),
                    "additionalProperties": .bool(false)
                ])
            ),
            MCPToolDefinition(
                name: "skydive_begin",
                description: "Start an explicit macOS automation task session. Lights up the on-screen perimeter border and top status pill continuously until skydive_finish or skydive_cancel is called (or the user presses Escape twice), so long LLM thinking pauses never falsely look like the task ended. Always prefer wrapping multi-step tasks in skydive_begin -> ... -> skydive_finish / skydive_cancel.",
                inputSchema: .object([
                    "type": .string("object"),
                    "properties": .object([
                        "task": .object(["type": .string("string"), "description": .string("Short human-readable task title shown in the HUD pill (e.g. '在 Chrome 中搜索并提交表单').")]),
                        "expected_app": .object(["type": .string("string"), "description": .string("Optional default target-focus fence (app name or bundle ID) inherited by skydive_act calls in this session unless overridden.")]),
                        "max_idle_sec": .object(["type": .string("integer"), "description": .string("Safety watchdog timeout in seconds if client crashes without calling skydive_finish (30..1800, default 300).")])
                    ]),
                    "required": .array([.string("task")]),
                    "additionalProperties": .bool(false)
                ])
            ),
            MCPToolDefinition(
                name: "skydive_finish",
                description: "Explicitly finish the current automation task session, turn off the glowing screen edge border immediately, and show a green completion pill (with optional soft Pop sound) so the user clearly knows control has returned.",
                inputSchema: .object([
                    "type": .string("object"),
                    "properties": .object([
                        "message": .object(["type": .string("string"), "description": .string("Optional concise completion summary (e.g. '已提交并保存，可自由操作').")]),
                        "play_sound": .object(["type": .string("boolean"), "description": .string("Play subtle macOS completion sound. Default true.")])
                    ]),
                    "additionalProperties": .bool(false)
                ])
            ),
            MCPToolDefinition(
                name: "skydive_cancel",
                description: "Explicitly cancel/abort the current automation task session, immediately turn off the screen edge border, and hand control back to the user.",
                inputSchema: .object([
                    "type": .string("object"),
                    "properties": .object([
                        "reason": .object(["type": .string("string"), "description": .string("Optional cancellation reason shown briefly in the HUD pill.")]),
                        "play_sound": .object(["type": .string("boolean"), "description": .string("Play subtle sound. Default false.")])
                    ]),
                    "additionalProperties": .bool(false)
                ])
            ),
            MCPToolDefinition(
                name: "skydive_notify",
                description: "Update the on-screen visual status HUD directly for ad-hoc status messages. Prefer skydive_begin / skydive_finish / skydive_cancel for full task lifecycles; calling skydive_notify with state='done', 'error', or 'hide' also ends any active task session.",
                inputSchema: .object([
                    "type": .string("object"),
                    "properties": .object([
                        "state": .object([
                            "type": .string("string"),
                            "enum": .array([.string("working"), .string("thinking"), .string("done"), .string("error"), .string("hide")]),
                            "description": .string("HUD state: 'done' turns off edge border and flashes green completion pill; 'hide' dismisses HUD immediately.")
                        ]),
                        "message": .object(["type": .string("string"), "description": .string("Short human-readable status message (e.g. '已打开百度并完成搜索').")]),
                        "play_sound": .object(["type": .string("boolean"), "description": .string("Optional subtle system sound (defaults to true for 'done', false otherwise).")])
                    ]),
                    "required": .array([.string("state")]),
                    "additionalProperties": .bool(false)
                ])
            ),
            MCPToolDefinition(
                name: "skydive_set_config",
                description: "Tune runtime settings: mouse_backend ('cgevent' or 'iohid'), typing_delay_ms, quiet_period_ms, max_width, quality, shows_cursor, hud_enabled, hud_sound, or display_id.",
                inputSchema: .object([
                    "type": .string("object"),
                    "properties": .object([
                        "mouse_backend": .object(["type": .string("string"), "enum": .array([.string("cgevent"), .string("iohid")])]),
                        "typing_delay_ms": .object(["type": .string("number")]),
                        "quiet_period_ms": .object(["type": .string("integer")]),
                        "max_width": .object(["type": .string("integer")]),
                        "quality": .object(["type": .string("number")]),
                        "shows_cursor": .object(["type": .string("boolean")]),
                        "hud_enabled": .object(["type": .string("boolean")]),
                        "hud_sound": .object(["type": .string("boolean")]),
                        "display_id": .object(["type": .string("integer")])
                    ]),
                    "additionalProperties": .bool(false)
                ])
            ),
            MCPToolDefinition(
                name: "skydive_doctor",
                description: "Diagnose macOS TCC permissions and return exact System Settings URLs and actionable setup steps.",
                inputSchema: .object([
                    "type": .string("object"),
                    "properties": .object([:]),
                    "additionalProperties": .bool(false)
                ])
            )
        ]
    }

    // MARK: - Tool Dispatch

    func callTool(name: String, arguments: [String: JSONValue]) -> MCPToolResult {
        switch name {
        case "skydive_status":
            return handleStatus()
        case "skydive_observe":
            return handleObserve(arguments)
        case "skydive_act":
            return handleAct(arguments)
        case "skydive_inspect_ui":
            return handleInspectUI(arguments)
        case "skydive_list_apps":
            return handleListApps()
        case "skydive_open_app":
            return handleOpenApp(arguments)
        case "skydive_clipboard":
            return handleClipboard(arguments)
        case "skydive_resume":
            return handleResume(arguments)
        case "skydive_begin":
            return handleBegin(arguments)
        case "skydive_finish":
            return handleFinish(arguments)
        case "skydive_cancel":
            return handleCancel(arguments)
        case "skydive_notify":
            return handleNotify(arguments)
        case "skydive_set_config":
            return handleSetConfig(arguments)
        case "skydive_doctor":
            return handleDoctor()
        default:
            return .error("Unknown tool: \(name)", code: "unknown_tool")
        }
    }

    // MARK: - Handlers

    private func handleStatus() -> MCPToolResult {
        let capStats = capture.stats()
        let guardSt = guardMonitor.status()
        let displays = ScreenCaptureEngine.listDisplays().map { $0.toJSON() }

        stateLock.lock()
        let mw = defaultMaxWidth
        let q = defaultQuality
        let fmt = defaultFormat
        stateLock.unlock()

        let obj: JSONValue = .object([
            "ok": .bool(true),
            "server": serverMetadataJSON(),
            "session": sessionMetadataJSON(),
            "permissions": .object([
                "screen_recording": .bool(ScreenCaptureEngine.hasScreenRecordingPermission()),
                "accessibility": .bool(InputInjector.hasAccessibilityPermission()),
                "post_event": .bool(InputInjector.hasPostEventPermission()),
                "input_guard_tap": .bool(guardSt.tapActive)
            ]),
            "capture": .object([
                "running": .bool(capStats.running),
                "display_id": .int(Int64(capStats.displayID)),
                "frame_id": .int(Int64(capStats.frameID)),
                "total_delivered_frames": .int(Int64(capStats.totalDeliveredFrames)),
                "total_visual_change_frames": .int(Int64(capStats.totalVisualChangeFrames)),
                "last_frame_age_ms": capStats.lastFrameAgeMs.map { .int($0) } ?? .null,
                "shows_cursor": .bool(capStats.showsCursor),
                "last_error": capStats.lastError.map { .string($0) } ?? .null
            ]),
            "guard": .object([
                "emergency_stopped": .bool(guardSt.emergencyStopped),
                "quiet_period_ms": .int(guardSt.quietPeriodMs),
                "last_human_activity": guardSt.lastHumanActivity.map { .string($0) } ?? .null,
                "ms_since_last_human_input": guardSt.msSinceLastHumanInput.map { .int($0) } ?? .null,
                "secure_input_enabled": .bool(guardSt.secureInputEnabled),
                "sensitive_app_active": .bool(guardSt.sensitiveAppActive)
            ]),
            "frontmost_app": .object([
                "name": guardSt.frontmostAppName.map { .string($0) } ?? .null,
                "bundle_id": guardSt.frontmostBundleID.map { .string($0) } ?? .null
            ]),
            "config": .object([
                "mouse_backend": .string(injector.mouseBackend.rawValue),
                "typing_delay_ms": .double(injector.typingDelayMs),
                "default_max_width": .int(Int64(mw)),
                "default_quality": .double(q),
                "default_format": .string(fmt),
                "hud_enabled": .bool(hud.enabled),
                "hud_sound": .bool(hud.soundEnabled)
            ]),
            "displays": .array(displays)
        ])
        return .text(obj)
    }

    private func handleObserve(_ args: [String: JSONValue]) -> MCPToolResult {
        let t0 = CFAbsoluteTimeGetCurrent()
        let displayID = args["display_id"]?.intValue.map { CGDirectDisplayID($0) } ?? currentDefaultDisplay()
        let maxW = args["max_width"]?.intValue ?? currentDefaultMaxWidth()
        let quality = args["quality"]?.doubleValue ?? currentDefaultQuality()
        let format = args["format"]?.stringValue ?? currentDefaultFormat()

        if let session = touchActiveSession(incrementStep: false) {
            hud.update(state: .thinking("\(session.task) · 观察画面"), autoHideAfter: TimeInterval(session.maxIdleSec))
        }

        do {
            try capture.ensureStarted(displayID: displayID)

            var changed = false
            if let waitMs = args["wait_for_change_ms"]?.intValue, waitMs > 0 {
                let before = capture.currentFrameID()
                changed = capture.waitForVisualChange(afterFrameID: before, timeoutMs: waitMs, settleMs: 80)
            }

            let cropLogical = resolveCropLogicalRect(args["crop"]?.objectValue)
            let frame = try capture.captureEncodedFrame(
                displayID: displayID,
                maxWidth: maxW,
                quality: quality,
                format: format,
                cropLogicalRect: cropLogical
            )
            recordLastFrameGeometry(frame)

            let totalMs = ((CFAbsoluteTimeGetCurrent() - t0) * 1000.0 * 100).rounded() / 100
            let meta = buildFrameMetadata(frame: frame, extra: [
                "ok": .bool(true),
                "changed": .bool(changed),
                "total_ms": .double(totalMs)
            ])
            return .textWithImage(metadata: meta, base64Image: frame.base64Data, mimeType: frame.mimeType)
        } catch {
            return .error(error.localizedDescription, code: "capture_failed")
        }
    }

    private func handleAct(_ args: [String: JSONValue]) -> MCPToolResult {
        let t0 = CFAbsoluteTimeGetCurrent()
        let coordSpace = args["coord_space"]?.stringValue ?? "image"
        let returnScreenshot = args["return_screenshot"]?.boolValue ?? true
        let waitTimeoutMs = args["wait_timeout_ms"]?.intValue ?? 700
        let settleMs = args["settle_ms"]?.intValue ?? 140
        let maxW = args["max_width"]?.intValue ?? currentDefaultMaxWidth()
        let ignoreQuiet = args["ignore_quiet_period"]?.boolValue ?? false
        let allowSensitive = args["allow_sensitive_apps"]?.boolValue ?? false
        let sessionExpectedApp = currentActiveSession()?.expectedApp
        let explicitExpectedApp = args["expected_app"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let expectedApp = (explicitExpectedApp?.isEmpty == false) ? explicitExpectedApp : sessionExpectedApp
        let verifyChanged = args["verify_changed"]?.boolValue ?? false
        let verifyText = args["verify_text"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)

        // Build ordered list of actions
        var actionList: [[String: JSONValue]] = []
        if let arr = args["actions"]?.arrayValue {
            for item in arr {
                if let obj = item.objectValue {
                    actionList.append(obj)
                }
            }
        } else if args["action"]?.stringValue != nil {
            actionList.append(args)
        }

        guard !actionList.isEmpty else {
            return .error("Provide either 'action' or a non-empty 'actions' array.", code: "invalid_arguments")
        }

        // 1. Check Emergency Stop & Human Quiet Period
        switch guardMonitor.checkCanInject(ignoreQuietPeriod: ignoreQuiet) {
        case .emergencyStopped(let sinceMs):
            hud.update(state: .emergencyStopped, autoHideAfter: 4.5)
            return resultWithOptionalScreenshot(
                extra: [
                    "ok": .bool(false),
                    "code": .string("emergency_stopped"),
                    "error": .string("Emergency stop is active (user pressed Escape twice \(sinceMs)ms ago). Call skydive_resume after confirming with the user."),
                    "emergency_stopped": .bool(true)
                ],
                includeImage: returnScreenshot,
                maxWidth: maxW,
                isError: true
            )
        case .humanQuietPeriod(let remainingMs, let activity):
            hud.update(state: .yielding(localizeActivity(activity)), autoHideAfter: 2.0)
            return resultWithOptionalScreenshot(
                extra: [
                    "ok": .bool(false),
                    "code": .string("interrupted_by_user"),
                    "error": .string("Human input (\(activity)) detected. Yielding for \(remainingMs)ms quiet period."),
                    "interrupted_by_user": .bool(true),
                    "quiet_remaining_ms": .int(remainingMs)
                ],
                includeImage: returnScreenshot,
                maxWidth: maxW,
                isError: false
            )
        case .allowed:
            break
        }

        // 2. Check Stale-Frame Fence (if expected_frame_id supplied)
        if let expectedFID = args["expected_frame_id"]?.uint64Value {
            let currentFID = capture.currentFrameID()
            if currentFID > 0 && currentFID != expectedFID {
                return resultWithOptionalScreenshot(
                    extra: [
                        "ok": .bool(false),
                        "code": .string("stale_frame"),
                        "error": .string("Screen changed since frame_id \(expectedFID) (now \(currentFID)). Skipped action to prevent blind click; inspect the updated screenshot."),
                        "stale_frame": .bool(true),
                        "expected_frame_id": .int(Int64(expectedFID)),
                        "current_frame_id": .int(Int64(currentFID))
                    ],
                    includeImage: true,
                    maxWidth: maxW,
                    isError: false
                )
            }
        }

        // Ensure capture stream is warm before actions so frameID baseline is exact
        if returnScreenshot && ScreenCaptureEngine.hasScreenRecordingPermission() {
            try? capture.ensureStarted(displayID: currentDefaultDisplay())
        }
        let baselineFrameID = capture.currentFrameID()

        // 3. Execute actions sequentially with per-step safety & interruption checks
        let actionSummary = actionList.compactMap { $0["action"]?.stringValue }.prefix(3).joined(separator: " → ")
        if let session = touchActiveSession(incrementStep: true) {
            hud.update(state: .acting("\(session.task) · \(actionSummary)"), autoHideAfter: nil)
        } else {
            hud.update(state: .acting(actionSummary), autoHideAfter: 25.0)
        }

        let actStart = CFAbsoluteTimeGetCurrent()
        var executedCount = 0
        var executedKinds: [JSONValue] = []

        for step in actionList {
            // Re-check human interruption between batch steps
            switch guardMonitor.checkCanInject(ignoreQuietPeriod: ignoreQuiet) {
            case .emergencyStopped:
                hud.update(state: .emergencyStopped, autoHideAfter: 4.5)
                return resultWithOptionalScreenshot(
                    extra: [
                        "ok": .bool(false),
                        "code": .string("emergency_stopped"),
                        "error": .string("Aborted mid-batch after \(executedCount)/\(actionList.count) actions due to double-Escape emergency stop."),
                        "executed_count": .int(Int64(executedCount)),
                        "executed_actions": .array(executedKinds),
                        "emergency_stopped": .bool(true)
                    ],
                    includeImage: returnScreenshot,
                    maxWidth: maxW,
                    isError: true
                )
            case .humanQuietPeriod(let rem, let activity):
                hud.update(state: .yielding(localizeActivity(activity)), autoHideAfter: 2.0)
                return resultWithOptionalScreenshot(
                    extra: [
                        "ok": .bool(false),
                        "code": .string("interrupted_by_user"),
                        "error": .string("Paused mid-batch after \(executedCount)/\(actionList.count) actions due to human \(activity)."),
                        "executed_count": .int(Int64(executedCount)),
                        "executed_actions": .array(executedKinds),
                        "interrupted_by_user": .bool(true),
                        "quiet_remaining_ms": .int(rem)
                    ],
                    includeImage: returnScreenshot,
                    maxWidth: maxW,
                    isError: false
                )
            case .allowed:
                break
            }

            guard let kind = step["action"]?.stringValue else {
                return .error("Action item #\(executedCount) missing 'action' field.", code: "invalid_arguments")
            }

            if kind != "sleep" && kind != "open_app" {
                // Target-focus fence: ensure frontmost app matches expected_app before injecting input
                if let expected = expectedApp, !expected.isEmpty {
                    let (matched, actualName, actualBundle) = checkFrontmostMatches(expected)
                    if !matched {
                        return resultWithOptionalScreenshot(
                            extra: [
                                "ok": .bool(false),
                                "dispatched": .bool(executedCount > 0),
                                "verified": .bool(false),
                                "code": .string("wrong_frontmost_app"),
                                "error": .string("Target-focus fence blocked '\(kind)' at step \(executedCount): expected frontmost app '\(expected)', but actual frontmost app is '\(actualName)' (\(actualBundle))."),
                                "expected_app": .string(expected),
                                "actual_frontmost_app": .string(actualName),
                                "actual_frontmost_bundle_id": .string(actualBundle),
                                "executed_count": .int(Int64(executedCount)),
                                "executed_actions": .array(executedKinds)
                            ],
                            includeImage: returnScreenshot,
                            maxWidth: maxW,
                            isError: false
                        )
                    }
                }

                if let blockedReason = guardMonitor.checkSensitiveTarget(allowSensitive: allowSensitive) {
                    return resultWithOptionalScreenshot(
                        extra: [
                            "ok": .bool(false),
                            "code": .string("sensitive_target_blocked"),
                            "error": .string(blockedReason),
                            "executed_count": .int(Int64(executedCount))
                        ],
                        includeImage: returnScreenshot,
                        maxWidth: maxW,
                        isError: true
                    )
                }
            }

            do {
                try performSingleAction(step, defaultCoordSpace: coordSpace)
                executedCount += 1
                executedKinds.append(.string(kind))
            } catch {
                return resultWithOptionalScreenshot(
                    extra: [
                        "ok": .bool(false),
                        "code": .string("action_failed"),
                        "error": .string("Action '\(kind)' failed at step \(executedCount): \(error.localizedDescription)"),
                        "executed_count": .int(Int64(executedCount)),
                        "executed_actions": .array(executedKinds)
                    ],
                    includeImage: returnScreenshot,
                    maxWidth: maxW,
                    isError: true
                )
            }
        }

        let actionMs = ((CFAbsoluteTimeGetCurrent() - actStart) * 1000.0 * 100).rounded() / 100

        // 4. Automatically wait for visual change & run optional outcome verification
        var changed = false
        var waitMs = 0.0
        var encodedFrame: EncodedFrame? = nil
        var screenshotWarning: String? = nil

        if (returnScreenshot || verifyChanged) && ScreenCaptureEngine.hasScreenRecordingPermission() {
            let waitStart = CFAbsoluteTimeGetCurrent()
            changed = capture.waitForVisualChange(
                afterFrameID: baselineFrameID,
                timeoutMs: waitTimeoutMs,
                settleMs: settleMs
            )
            waitMs = ((CFAbsoluteTimeGetCurrent() - waitStart) * 1000.0 * 100).rounded() / 100

            if returnScreenshot {
                do {
                    let frame = try capture.captureEncodedFrame(
                        displayID: currentDefaultDisplay(),
                        maxWidth: maxW,
                        quality: currentDefaultQuality(),
                        format: currentDefaultFormat()
                    )
                    recordLastFrameGeometry(frame)
                    encodedFrame = frame
                } catch {
                    screenshotWarning = error.localizedDescription
                }
            }
        }

        // Optional post-action verification: distinguish "events dispatched" from "outcome verified"
        var verified: Bool? = nil
        var verifyDetails: [String: JSONValue] = [:]
        if verifyChanged || (verifyText != nil && !verifyText!.isEmpty) {
            var passed = true
            if verifyChanged && !changed {
                passed = false
                verifyDetails["verify_changed_passed"] = .bool(false)
            } else if verifyChanged {
                verifyDetails["verify_changed_passed"] = .bool(true)
            }

            if let targetText = verifyText, !targetText.isEmpty {
                let (found, matchedLine) = verifyFrontmostAXContains(targetText)
                verifyDetails["verify_text_target"] = .string(targetText)
                verifyDetails["verify_text_found"] = .bool(found)
                if let matchedLine {
                    verifyDetails["verify_text_match"] = .string(matchedLine)
                }
                if !found { passed = false }
            }
            verified = passed
        }

        let totalMs = ((CFAbsoluteTimeGetCurrent() - t0) * 1000.0 * 100).rounded() / 100
        // Keep border persistently lit during an active session (never falsely hide on long LLM pauses);
        // for ad-hoc calls outside skydive_begin, clearly indicate waiting for next command.
        if let session = touchActiveSession(incrementStep: false) {
            hud.update(state: .thinking("AI 任务中 · \(session.task)"), autoHideAfter: TimeInterval(session.maxIdleSec))
        } else {
            hud.update(state: .thinking("AI 思考下一步（未调用 skydive_finish）"), autoHideAfter: 25.0)
        }
        let focusWinTitle = focusedWindowTitleForFrontmost()
        var extra: [String: JSONValue] = [
            "ok": .bool(true),
            "dispatched": .bool(true),
            "executed_count": .int(Int64(executedCount)),
            "executed_actions": .array(executedKinds),
            "changed": .bool(changed),
            "action_ms": .double(actionMs),
            "wait_ms": .double(waitMs),
            "total_ms": .double(totalMs),
            "focused_window_title": focusWinTitle.map { .string($0) } ?? .null
        ]
        if let v = verified {
            extra["verified"] = .bool(v)
        }
        for (k, v) in verifyDetails {
            extra[k] = v
        }
        if let warn = screenshotWarning {
            extra["screenshot_warning"] = .string(warn)
        }

        if let frame = encodedFrame {
            let meta = buildFrameMetadata(frame: frame, extra: extra)
            return .textWithImage(metadata: meta, base64Image: frame.base64Data, mimeType: frame.mimeType)
        }
        let front = liveFrontmostApplication()
        extra["frontmost_app"] = .string(front?.localizedName ?? "")
        extra["frontmost_bundle_id"] = .string(front?.bundleIdentifier ?? "")
        return .text(.object(extra))
    }

    private func performSingleAction(_ step: [String: JSONValue], defaultCoordSpace: String) throws {
        guard let kind = step["action"]?.stringValue else { return }
        let cs = step["coord_space"]?.stringValue ?? defaultCoordSpace

        switch kind {
        case "move":
            guard let x = step["x"]?.doubleValue, let y = step["y"]?.doubleValue else {
                throw InputError.eventCreationFailed("move requires x and y")
            }
            let pt = mapToScreenPoint(x: x, y: y, coordSpace: cs)
            try injector.moveMouse(to: pt, smoothSteps: 1)

        case "click":
            guard let x = step["x"]?.doubleValue, let y = step["y"]?.doubleValue else {
                throw InputError.eventCreationFailed("click requires x and y")
            }
            let pt = mapToScreenPoint(x: x, y: y, coordSpace: cs)
            let btn = step["button"]?.stringValue ?? "left"
            let count = step["click_count"]?.intValue ?? 1
            hud.showClickRipple(at: pt, isRightClick: btn.lowercased().hasPrefix("r"))
            try injector.click(at: pt, button: btn, clickCount: count)

        case "double_click":
            guard let x = step["x"]?.doubleValue, let y = step["y"]?.doubleValue else {
                throw InputError.eventCreationFailed("double_click requires x and y")
            }
            let pt = mapToScreenPoint(x: x, y: y, coordSpace: cs)
            hud.showClickRipple(at: pt, isRightClick: false)
            try injector.click(at: pt, button: "left", clickCount: 2)

        case "right_click":
            guard let x = step["x"]?.doubleValue, let y = step["y"]?.doubleValue else {
                throw InputError.eventCreationFailed("right_click requires x and y")
            }
            let pt = mapToScreenPoint(x: x, y: y, coordSpace: cs)
            hud.showClickRipple(at: pt, isRightClick: true)
            try injector.click(at: pt, button: "right", clickCount: 1)

        case "drag":
            guard let fx = step["from_x"]?.doubleValue, let fy = step["from_y"]?.doubleValue,
                  let tx = step["to_x"]?.doubleValue, let ty = step["to_y"]?.doubleValue else {
                throw InputError.eventCreationFailed("drag requires from_x, from_y, to_x, to_y")
            }
            let p1 = mapToScreenPoint(x: fx, y: fy, coordSpace: cs)
            let p2 = mapToScreenPoint(x: tx, y: ty, coordSpace: cs)
            let btn = step["button"]?.stringValue ?? "left"
            let dur = step["ms"]?.intValue ?? 220
            hud.showClickRipple(at: p1, isRightClick: btn.lowercased().hasPrefix("r"))
            try injector.drag(from: p1, to: p2, button: btn, durationMs: dur)

        case "scroll":
            let dx = Int32(step["delta_x"]?.intValue ?? 0)
            let dy = Int32(step["delta_y"]?.intValue ?? -180)
            var pt: CGPoint? = nil
            if let x = step["x"]?.doubleValue, let y = step["y"]?.doubleValue {
                pt = mapToScreenPoint(x: x, y: y, coordSpace: cs)
            }
            try injector.scroll(at: pt, deltaX: dx, deltaY: dy, pixelMode: true)

        case "press_key":
            guard let key = step["key"]?.stringValue else {
                throw InputError.invalidKey("(missing)")
            }
            try injector.pressKeyCombo(key)

        case "type_text":
            guard let text = step["text"]?.stringValue else {
                throw InputError.eventCreationFailed("type_text requires text")
            }
            try injector.typeText(text)

        case "paste_text":
            guard let text = step["text"]?.stringValue else {
                throw InputError.eventCreationFailed("paste_text requires text")
            }
            try injector.pasteText(text, restoreClipboard: true)

        case "sleep":
            let ms = max(1, min(10_000, step["ms"]?.intValue ?? 150))
            usleep(UInt32(ms * 1000))

        case "open_app":
            guard let app = step["app"]?.stringValue else {
                throw InputError.eventCreationFailed("open_app requires app")
            }
            _ = try openOrActivateApp(app, activateTimeoutMs: 1200)

        default:
            throw InputError.eventCreationFailed("Unknown action '\(kind)'")
        }
    }

    private func handleInspectUI(_ args: [String: JSONValue]) -> MCPToolResult {
        let t0 = CFAbsoluteTimeGetCurrent()
        let (_, dispBounds) = capture.currentDisplayBounds()

        stateLock.lock()
        let imgSize = CGSize(width: lastImageWidth, height: lastImageHeight)
        stateLock.unlock()

        do {
            if let x = args["x"]?.doubleValue, let y = args["y"]?.doubleValue {
                let cs = args["coord_space"]?.stringValue ?? "image"
                let pt = mapToScreenPoint(x: x, y: y, coordSpace: cs)
                guard let node = try axInspector.elementAtScreenPoint(pt, displayBounds: dispBounds, imageSize: imgSize) else {
                    return .text(.object(["ok": .bool(true), "element": .null]))
                }
                let elapsed = ((CFAbsoluteTimeGetCurrent() - t0) * 1000.0 * 100).rounded() / 100
                return .text(.object([
                    "ok": .bool(true),
                    "elapsed_ms": .double(elapsed),
                    "element": .object([
                        "role": .string(node.role),
                        "subrole": node.subrole.map { .string($0) } ?? .null,
                        "title": node.title.map { .string($0) } ?? .null,
                        "description": node.description.map { .string($0) } ?? .null,
                        "value": node.value.map { .string($0) } ?? .null,
                        "focused": node.focused.map { .bool($0) } ?? .null,
                        "center_image_x": node.centerImageX.map { .double($0.rounded()) } ?? .null,
                        "center_image_y": node.centerImageY.map { .double($0.rounded()) } ?? .null,
                        "actions": .array(node.actions.map { .string($0) })
                    ])
                ]))
            }

            let appQuery = args["app"]?.stringValue
            let maxDepth = args["max_depth"]?.intValue ?? 6
            let maxElements = args["max_elements"]?.intValue ?? 180
            let enableElectron = args["enable_electron_ax"]?.boolValue ?? true

            let res = try axInspector.inspectApplication(
                appQuery: appQuery,
                maxDepth: maxDepth,
                maxElements: maxElements,
                enableElectronAX: enableElectron,
                displayBounds: dispBounds,
                imageSize: imgSize
            )
            let elapsed = ((CFAbsoluteTimeGetCurrent() - t0) * 1000.0 * 100).rounded() / 100
            return .text(.object([
                "ok": .bool(true),
                "app_name": .string(res.appName),
                "bundle_id": .string(res.bundleID),
                "pid": .int(Int64(res.pid)),
                "element_count": .int(Int64(res.nodes.count)),
                "coord_note": .string("@img(x,y) coordinates match the last screenshot image dimensions (\(Int(imgSize.width))x\(Int(imgSize.height)))"),
                "elapsed_ms": .double(elapsed),
                "tree": .string(res.textTree)
            ]))
        } catch {
            return .error(error.localizedDescription, code: "ax_inspect_failed")
        }
    }

    private func handleListApps() -> MCPToolResult {
        let apps = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular }
            .map { app -> JSONValue in
                .object([
                    "name": .string(app.localizedName ?? ""),
                    "bundle_id": .string(app.bundleIdentifier ?? ""),
                    "pid": .int(Int64(app.processIdentifier)),
                    "is_active": .bool(app.isActive),
                    "is_hidden": .bool(app.isHidden)
                ])
            }
        return .text(.object(["ok": .bool(true), "apps": .array(apps)]))
    }

    private func handleOpenApp(_ args: [String: JSONValue]) -> MCPToolResult {
        guard let app = args["app"]?.stringValue, !app.isEmpty else {
            return .error("Missing 'app' parameter.", code: "invalid_arguments")
        }
        let returnShot = args["return_screenshot"]?.boolValue ?? true
        let waitTimeout = args["wait_timeout_ms"]?.intValue ?? 900

        if returnShot && ScreenCaptureEngine.hasScreenRecordingPermission() {
            try? capture.ensureStarted(displayID: currentDefaultDisplay())
        }
        let baseline = capture.currentFrameID()

        if let session = touchActiveSession(incrementStep: true) {
            hud.update(state: .acting("\(session.task) · 打开 \(app)"), autoHideAfter: nil)
        } else {
            hud.update(state: .acting("打开 \(app)"), autoHideAfter: 20.0)
        }
        let activation: (activated: Bool, activateMs: Double, frontName: String, frontBundle: String, focusedWindow: String?)
        do {
            activation = try openOrActivateApp(app, activateTimeoutMs: max(800, waitTimeout))
        } catch {
            hud.update(state: .error("打开 \(app) 失败"), autoHideAfter: 2.8)
            return .error(error.localizedDescription, code: "open_app_failed")
        }
        if let session = touchActiveSession(incrementStep: false) {
            hud.update(state: .thinking("AI 任务中 · \(session.task)"), autoHideAfter: TimeInterval(session.maxIdleSec))
        } else {
            hud.update(state: .thinking("AI 思考下一步（未调用 skydive_finish）"), autoHideAfter: 25.0)
        }

        let baseExtra: [String: JSONValue] = [
            "ok": .bool(activation.activated),
            "app": .string(app),
            "activated": .bool(activation.activated),
            "activate_ms": .double(activation.activateMs),
            "focused_window_title": activation.focusedWindow.map { .string($0) } ?? .null
        ]

        if returnShot && ScreenCaptureEngine.hasScreenRecordingPermission() {
            let changed = capture.waitForVisualChange(afterFrameID: baseline, timeoutMs: waitTimeout, settleMs: 180)
            if let frame = try? capture.captureEncodedFrame(
                displayID: currentDefaultDisplay(),
                maxWidth: currentDefaultMaxWidth(),
                quality: currentDefaultQuality(),
                format: currentDefaultFormat()
            ) {
                recordLastFrameGeometry(frame)
                var metaExtra = baseExtra
                metaExtra["changed"] = .bool(changed)
                let meta = buildFrameMetadata(frame: frame, extra: metaExtra)
                return .textWithImage(metadata: meta, base64Image: frame.base64Data, mimeType: frame.mimeType, isError: !activation.activated)
            }
        }
        var out = baseExtra
        out["frontmost_app"] = .string(activation.frontName)
        out["frontmost_bundle_id"] = .string(activation.frontBundle)
        return .text(.object(out), isError: !activation.activated)
    }

    private func handleClipboard(_ args: [String: JSONValue]) -> MCPToolResult {
        guard let mode = args["mode"]?.stringValue else {
            return .error("Missing 'mode' ('read' or 'write').", code: "invalid_arguments")
        }
        let pb = NSPasteboard.general
        switch mode {
        case "read":
            let text = pb.string(forType: .string)
            return .text(.object([
                "ok": .bool(true),
                "text": text.map { .string($0) } ?? .null
            ]))
        case "write":
            guard let text = args["text"]?.stringValue else {
                return .error("Missing 'text' for clipboard write.", code: "invalid_arguments")
            }
            pb.clearContents()
            pb.setString(text, forType: .string)
            return .text(.object(["ok": .bool(true), "written_bytes": .int(Int64(text.utf8.count))]))
        default:
            return .error("Invalid mode '\(mode)'.", code: "invalid_arguments")
        }
    }

    private func handleResume(_ args: [String: JSONValue]) -> MCPToolResult {
        guardMonitor.resumeFromEmergencyStop()
        hud.hide()
        let wantShot = args["return_screenshot"]?.boolValue ?? false
        return resultWithOptionalScreenshot(
            extra: ["ok": .bool(true), "emergency_stopped": .bool(false)],
            includeImage: wantShot,
            maxWidth: currentDefaultMaxWidth(),
            isError: false
        )
    }

    private func handleBegin(_ args: [String: JSONValue]) -> MCPToolResult {
        guard let rawTask = args["task"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !rawTask.isEmpty else {
            return .error("Missing non-empty 'task' parameter.", code: "invalid_arguments")
        }
        let expectedApp = args["expected_app"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let maxIdleSec = max(30, min(1800, args["max_idle_sec"]?.intValue ?? 300))
        let now = Date()
        let session = ActiveTaskSession(
            id: String(UUID().uuidString.prefix(8)).lowercased(),
            task: rawTask,
            expectedApp: (expectedApp?.isEmpty == false) ? expectedApp : nil,
            maxIdleSec: maxIdleSec,
            startedAt: now,
            lastActivityAt: now,
            stepCount: 0
        )

        stateLock.lock()
        activeSession = session
        stateLock.unlock()

        hud.update(state: .thinking("AI 任务中 · \(session.task)"), autoHideAfter: TimeInterval(maxIdleSec))

        return .text(.object([
            "ok": .bool(true),
            "session_id": .string(session.id),
            "task": .string(session.task),
            "expected_app": session.expectedApp.map { .string($0) } ?? .null,
            "max_idle_sec": .int(Int64(session.maxIdleSec))
        ]))
    }

    private func handleFinish(_ args: [String: JSONValue]) -> MCPToolResult {
        let prev = clearActiveSession()
        let customMsg = args["message"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let playSound = args["play_sound"]?.boolValue ?? true

        let displayMsg: String
        if let customMsg, !customMsg.isEmpty {
            displayMsg = customMsg
        } else if let prev {
            displayMsg = "已完成 · \(prev.task)"
        } else {
            displayMsg = "AI 已完成，可自由操作"
        }

        hud.update(state: .done(displayMsg), autoHideAfter: 2.8, playSound: playSound)

        let durationMs: Double = prev.map { ((Date().timeIntervalSince($0.startedAt) * 1000.0) * 100).rounded() / 100 } ?? 0
        return .text(.object([
            "ok": .bool(true),
            "finished": .bool(true),
            "had_active_session": .bool(prev != nil),
            "session_id": prev.map { .string($0.id) } ?? .null,
            "task": prev.map { .string($0.task) } ?? .null,
            "steps": .int(Int64(prev?.stepCount ?? 0)),
            "duration_ms": .double(durationMs),
            "message": .string(displayMsg)
        ]))
    }

    private func handleCancel(_ args: [String: JSONValue]) -> MCPToolResult {
        let prev = clearActiveSession()
        let reason = args["reason"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let playSound = args["play_sound"]?.boolValue ?? false

        let displayMsg: String
        if let reason, !reason.isEmpty {
            displayMsg = "■ 任务已取消 · \(reason)"
        } else if let prev {
            displayMsg = "■ 已取消 · \(prev.task)"
        } else {
            displayMsg = "■ 任务已取消，屏幕已交还"
        }

        hud.update(state: .error(displayMsg), autoHideAfter: 2.8, playSound: playSound)

        return .text(.object([
            "ok": .bool(true),
            "cancelled": .bool(true),
            "had_active_session": .bool(prev != nil),
            "session_id": prev.map { .string($0.id) } ?? .null,
            "reason": reason.map { .string($0) } ?? .null
        ]))
    }

    private func handleNotify(_ args: [String: JSONValue]) -> MCPToolResult {
        guard let stateStr = args["state"]?.stringValue else {
            return .error("Missing 'state' parameter.", code: "invalid_arguments")
        }
        let message = args["message"]?.stringValue ?? ""
        let playSound = args["play_sound"]?.boolValue ?? (stateStr == "done")
        let sessionIdle: TimeInterval? = currentActiveSession().map { TimeInterval($0.maxIdleSec) }

        switch stateStr {
        case "working":
            hud.update(state: .acting(message), autoHideAfter: sessionIdle ?? 25.0, playSound: playSound)
        case "thinking":
            hud.update(state: .thinking(message), autoHideAfter: sessionIdle ?? 25.0, playSound: playSound)
        case "done":
            _ = clearActiveSession()
            hud.update(state: .done(message), autoHideAfter: 2.8, playSound: playSound)
        case "error":
            _ = clearActiveSession()
            hud.update(state: .error(message), autoHideAfter: 3.5, playSound: playSound)
        case "hide":
            _ = clearActiveSession()
            hud.hide()
        default:
            return .error("Invalid HUD state '\(stateStr)'.", code: "invalid_arguments")
        }
        return .text(.object([
            "ok": .bool(true),
            "state": .string(stateStr),
            "message": .string(message)
        ]))
    }

    private func currentActiveSession() -> ActiveTaskSession? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return activeSession
    }

    @discardableResult
    private func touchActiveSession(incrementStep: Bool) -> ActiveTaskSession? {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard var s = activeSession else { return nil }
        s.lastActivityAt = Date()
        if incrementStep { s.stepCount += 1 }
        activeSession = s
        return s
    }

    @discardableResult
    private func clearActiveSession() -> ActiveTaskSession? {
        stateLock.lock()
        defer { stateLock.unlock() }
        let prev = activeSession
        activeSession = nil
        return prev
    }

    private func serverMetadataJSON() -> JSONValue {
        .object([
            "name": .string(MacSkydiveMetadata.name),
            "version": .string(MacSkydiveMetadata.version),
            "pid": .int(Int64(ProcessInfo.processInfo.processIdentifier)),
            "executable_path": .string(CommandLine.arguments.first ?? ""),
            "started_at": .string(MacSkydiveMetadata.startedAtISO8601)
        ])
    }

    private func sessionMetadataJSON() -> JSONValue {
        guard let s = currentActiveSession() else {
            return .object(["active": .bool(false)])
        }
        let now = Date()
        let elapsedMs = ((now.timeIntervalSince(s.startedAt) * 1000.0) * 100).rounded() / 100
        let idleMs = ((now.timeIntervalSince(s.lastActivityAt) * 1000.0) * 100).rounded() / 100
        return .object([
            "active": .bool(true),
            "session_id": .string(s.id),
            "task": .string(s.task),
            "expected_app": s.expectedApp.map { .string($0) } ?? .null,
            "step_count": .int(Int64(s.stepCount)),
            "elapsed_ms": .double(elapsedMs),
            "idle_ms": .double(idleMs),
            "max_idle_sec": .int(Int64(s.maxIdleSec))
        ])
    }

    private func localizeActivity(_ activity: String) -> String {
        switch activity {
        case "pointer_move": return "鼠标移动"
        case "mouse_click": return "鼠标点击"
        case "mouse_drag": return "鼠标拖拽"
        case "scroll": return "滚轮操作"
        case "keyboard": return "键盘输入"
        default: return "输入"
        }
    }

    private func handleSetConfig(_ args: [String: JSONValue]) -> MCPToolResult {
        if let mb = args["mouse_backend"]?.stringValue, let backend = MouseBackend(rawValue: mb) {
            injector.mouseBackend = backend
        }
        if let td = args["typing_delay_ms"]?.doubleValue {
            injector.typingDelayMs = td
        }
        if let qp = args["quiet_period_ms"]?.intValue {
            guardMonitor.quietPeriodMs = Int64(qp)
        }
        if let sc = args["shows_cursor"]?.boolValue {
            capture.setShowsCursor(sc)
        }
        if let he = args["hud_enabled"]?.boolValue {
            hud.enabled = he
        }
        if let hs = args["hud_sound"]?.boolValue {
            hud.soundEnabled = hs
        }
        stateLock.lock()
        if let mw = args["max_width"]?.intValue {
            defaultMaxWidth = max(256, min(3840, mw))
        }
        if let q = args["quality"]?.doubleValue {
            defaultQuality = max(0.3, min(0.98, q))
        }
        if let did = args["display_id"]?.intValue {
            defaultDisplayID = CGDirectDisplayID(did)
            hud.setActiveDisplay(CGDirectDisplayID(did))
        }
        stateLock.unlock()

        if let did = args["display_id"]?.intValue, capture.stats().running {
            _ = try? capture.ensureStarted(displayID: CGDirectDisplayID(did), forceRestart: true)
        }

        return handleStatus()
    }

    private func handleDoctor() -> MCPToolResult {
        let hasScreen = ScreenCaptureEngine.hasScreenRecordingPermission()
        let hasAX = InputInjector.hasAccessibilityPermission()
        let hasPost = InputInjector.hasPostEventPermission()
        let guardSt = guardMonitor.status()

        var issues: [JSONValue] = []
        if !hasScreen {
            issues.append(.object([
                "permission": .string("Screen Recording"),
                "status": .string("missing"),
                "settings_url": .string("x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"),
                "hint": .string("Grant Screen & System Audio Recording to the host app launching mac-skydive-mcp (e.g. Antigravity or Terminal), then restart the MCP server.")
            ]))
        }
        if !hasAX {
            issues.append(.object([
                "permission": .string("Accessibility"),
                "status": .string("missing"),
                "settings_url": .string("x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"),
                "hint": .string("Grant Accessibility to enable mouse/keyboard injection and AXUIElement inspection.")
            ]))
        }
        if !guardSt.tapActive {
            issues.append(.object([
                "permission": .string("Input Monitoring (Optional for Human Guard)"),
                "status": .string("inactive"),
                "settings_url": .string("x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent"),
                "hint": .string("Grant Input Monitoring to enable automatic human-interruption quiet periods and double-Escape emergency stop.")
            ]))
        }

        return .text(.object([
            "ok": .bool(hasScreen && hasAX),
            "ready": .bool(hasScreen && hasAX),
            "server": serverMetadataJSON(),
            "checks": .object([
                "screen_recording": .bool(hasScreen),
                "accessibility": .bool(hasAX),
                "post_event": .bool(hasPost),
                "human_input_guard_tap": .bool(guardSt.tapActive)
            ]),
            "issues": .array(issues)
        ]))
    }

    // MARK: - Helpers

    private func openOrActivateApp(_ query: String, activateTimeoutMs: Int = 1200) throws -> (activated: Bool, activateMs: Double, frontName: String, frontBundle: String, focusedWindow: String?) {
        let t0 = CFAbsoluteTimeGetCurrent()
        let lower = query.lowercased()
        let running = NSWorkspace.shared.runningApplications.first(where: {
            $0.bundleIdentifier?.lowercased() == lower || $0.localizedName?.lowercased() == lower
        })

        let expectedMatchTarget: String
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        if let bundleID = running?.bundleIdentifier, !bundleID.isEmpty {
            running?.unhide()
            proc.arguments = ["-b", bundleID]
            expectedMatchTarget = bundleID
        } else if query.hasPrefix("/") {
            proc.arguments = [query]
            expectedMatchTarget = URL(fileURLWithPath: query).deletingPathExtension().lastPathComponent
        } else if query.contains(".") && !query.lowercased().hasSuffix(".app") {
            proc.arguments = ["-b", query]
            expectedMatchTarget = query
        } else {
            proc.arguments = ["-a", query]
            expectedMatchTarget = query
        }

        try proc.run()
        proc.waitUntilExit()
        if proc.terminationStatus != 0 {
            if let running {
                running.unhide()
                running.activate(options: [.activateAllWindows])
            } else {
                throw NSError(domain: "OpenApp", code: Int(proc.terminationStatus), userInfo: [
                    NSLocalizedDescriptionKey: "Failed to open application '\(query)' (exit \(proc.terminationStatus))"
                ])
            }
        }

        // Actively poll until target app actually becomes frontmost (and has a focused/visible window when AX is available)
        let deadline = Date().addingTimeInterval(Double(max(200, activateTimeoutMs)) / 1000.0)
        var activated = false
        var actualName = ""
        var actualBundle = ""
        var focusWin: String? = nil

        while Date() < deadline {
            let (matched, fn, fb) = checkFrontmostMatches(expectedMatchTarget)
            actualName = fn
            actualBundle = fb
            if matched {
                focusWin = focusedWindowTitleForFrontmost()
                if !AXIsProcessTrusted() || focusWin != nil {
                    activated = true
                    break
                }
                activated = true
            }
            usleep(25_000)
        }

        // If still matched without window title after deadline, try AXRaise on its first window
        if activated && focusWin == nil && AXIsProcessTrusted(), let front = liveFrontmostApplication() {
            raiseFirstWindow(pid: front.processIdentifier)
            usleep(40_000)
            focusWin = focusedWindowTitleForFrontmost()
        }

        let elapsed = ((CFAbsoluteTimeGetCurrent() - t0) * 1000.0 * 100).rounded() / 100
        return (activated, elapsed, actualName, actualBundle, focusWin)
    }

    private func checkFrontmostMatches(_ expected: String) -> (matched: Bool, actualName: String, actualBundle: String) {
        guard let front = liveFrontmostApplication() else {
            return (false, "", "")
        }
        let name = front.localizedName ?? ""
        let bundle = front.bundleIdentifier ?? ""
        let exp = expected.lowercased()
        let matched = (bundle.lowercased() == exp)
            || (name.lowercased() == exp)
            || (bundle.lowercased().hasSuffix("." + exp))
            || (name.lowercased().contains(exp))
        return (matched, name, bundle)
    }

    private func focusedWindowTitleForFrontmost() -> String? {
        guard AXIsProcessTrusted(), let front = liveFrontmostApplication() else { return nil }
        let appElem = AXUIElementCreateApplication(front.processIdentifier)
        AXUIElementSetMessagingTimeout(appElem, 0.15)
        var winRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(appElem, kAXFocusedWindowAttribute as CFString, &winRef) != .success || winRef == nil {
            AXUIElementCopyAttributeValue(appElem, kAXMainWindowAttribute as CFString, &winRef)
        }
        guard let ref = winRef, CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
        let win = unsafeBitCast(ref, to: AXUIElement.self)
        var titleRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(win, kAXTitleAttribute as CFString, &titleRef) == .success, let t = titleRef as? String {
            return t
        }
        return ""
    }

    private func raiseFirstWindow(pid: pid_t) {
        let appElem = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElem, 0.2)
        var winsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElem, kAXWindowsAttribute as CFString, &winsRef) == .success,
              let wins = winsRef as? [AXUIElement], let first = wins.first else { return }
        AXUIElementPerformAction(first, kAXRaiseAction as CFString)
        AXUIElementSetAttributeValue(first, kAXMainAttribute as CFString, kCFBooleanTrue)
    }

    private func verifyFrontmostAXContains(_ needle: String) -> (found: Bool, matchedLine: String?) {
        guard AXIsProcessTrusted() else { return (false, nil) }
        let (_, bounds) = capture.currentDisplayBounds()
        stateLock.lock()
        let imgSize = CGSize(width: lastImageWidth, height: lastImageHeight)
        stateLock.unlock()
        guard let res = try? axInspector.inspectApplication(
            appQuery: nil,
            maxDepth: 7,
            maxElements: 200,
            enableElectronAX: true,
            displayBounds: bounds,
            imageSize: imgSize
        ) else {
            return (false, nil)
        }
        // Normalize directional markers (e.g. U+200E in macOS Calculator) when comparing
        let cleanNeedle = needle.replacingOccurrences(of: "\u{200E}", with: "").lowercased()
        for line in res.textTree.split(separator: "\n") {
            let cleanLine = String(line).replacingOccurrences(of: "\u{200E}", with: "")
            if cleanLine.lowercased().contains(cleanNeedle) {
                return (true, cleanLine.trimmingCharacters(in: .whitespaces))
            }
        }
        return (false, nil)
    }

    private func recordLastFrameGeometry(_ frame: EncodedFrame) {
        stateLock.lock()
        lastImageWidth = frame.imageWidth
        lastImageHeight = frame.imageHeight
        if let crop = frame.cropLogicalRect {
            lastLogicalOriginRect = CGRect(
                x: frame.logicalBounds.origin.x + crop.origin.x,
                y: frame.logicalBounds.origin.y + crop.origin.y,
                width: crop.width,
                height: crop.height
            )
        } else {
            lastLogicalOriginRect = frame.logicalBounds
        }
        stateLock.unlock()
    }

    private func mapToScreenPoint(x: Double, y: Double, coordSpace: String) -> CGPoint {
        if coordSpace.lowercased() == "screen" {
            return CGPoint(x: x, y: y)
        }
        stateLock.lock()
        let imgW = max(1, lastImageWidth)
        let imgH = max(1, lastImageHeight)
        let rect = lastLogicalOriginRect
        stateLock.unlock()

        let sx = rect.origin.x + (x / Double(imgW)) * rect.width
        let sy = rect.origin.y + (y / Double(imgH)) * rect.height
        return CGPoint(x: sx, y: sy)
    }

    private func resolveCropLogicalRect(_ cropObj: [String: JSONValue]?) -> CGRect? {
        guard let c = cropObj,
              let x = c["x"]?.doubleValue,
              let y = c["y"]?.doubleValue,
              let w = c["width"]?.doubleValue,
              let h = c["height"]?.doubleValue else {
            return nil
        }
        let cs = c["coord_space"]?.stringValue ?? "image"
        if cs.lowercased() == "screen" {
            let (_, bounds) = capture.currentDisplayBounds()
            return CGRect(x: x - bounds.origin.x, y: y - bounds.origin.y, width: w, height: h)
        }
        stateLock.lock()
        let imgW = max(1, lastImageWidth)
        let imgH = max(1, lastImageHeight)
        let rect = lastLogicalOriginRect
        stateLock.unlock()
        let (_, bounds) = capture.currentDisplayBounds()
        let lx = (rect.origin.x - bounds.origin.x) + (x / Double(imgW)) * rect.width
        let ly = (rect.origin.y - bounds.origin.y) + (y / Double(imgH)) * rect.height
        let lw = (w / Double(imgW)) * rect.width
        let lh = (h / Double(imgH)) * rect.height
        return CGRect(x: lx, y: ly, width: lw, height: lh)
    }

    private func buildFrameMetadata(frame: EncodedFrame, extra: [String: JSONValue]) -> JSONValue {
        let front = liveFrontmostApplication()
        var dict = extra
        dict["frame_id"] = .int(Int64(frame.frameID))
        dict["display_id"] = .int(Int64(frame.displayID))
        dict["image_width"] = .int(Int64(frame.imageWidth))
        dict["image_height"] = .int(Int64(frame.imageHeight))
        dict["logical_width"] = .double(frame.logicalBounds.width)
        dict["logical_height"] = .double(frame.logicalBounds.height)
        dict["age_ms"] = .int(frame.ageMs)
        dict["encode_ms"] = .double(frame.encodeMs)
        dict["bytes"] = .int(Int64(frame.byteCount))
        dict["frontmost_app"] = .string(front?.localizedName ?? "")
        dict["frontmost_bundle_id"] = .string(front?.bundleIdentifier ?? "")
        if let crop = frame.cropLogicalRect {
            dict["crop_logical"] = .object([
                "x": .double(crop.origin.x),
                "y": .double(crop.origin.y),
                "width": .double(crop.width),
                "height": .double(crop.height)
            ])
        }
        if let dirty = frame.dirtyNormalizedRect {
            dict["dirty_region_image"] = .object([
                "x": .int(Int64((dirty.origin.x * Double(frame.imageWidth)).rounded())),
                "y": .int(Int64((dirty.origin.y * Double(frame.imageHeight)).rounded())),
                "width": .int(Int64((dirty.width * Double(frame.imageWidth)).rounded())),
                "height": .int(Int64((dirty.height * Double(frame.imageHeight)).rounded()))
            ])
        }
        return .object(dict)
    }

    private func resultWithOptionalScreenshot(
        extra: [String: JSONValue],
        includeImage: Bool,
        maxWidth: Int,
        isError: Bool
    ) -> MCPToolResult {
        if includeImage && ScreenCaptureEngine.hasScreenRecordingPermission() {
            if let frame = try? capture.captureEncodedFrame(
                displayID: currentDefaultDisplay(),
                maxWidth: maxWidth,
                quality: currentDefaultQuality(),
                format: currentDefaultFormat()
            ) {
                recordLastFrameGeometry(frame)
                let meta = buildFrameMetadata(frame: frame, extra: extra)
                return .textWithImage(metadata: meta, base64Image: frame.base64Data, mimeType: frame.mimeType, isError: isError)
            }
        }
        return .text(.object(extra), isError: isError)
    }

    private func currentDefaultDisplay() -> CGDirectDisplayID? {
        stateLock.lock(); defer { stateLock.unlock() }; return defaultDisplayID
    }
    private func currentDefaultMaxWidth() -> Int {
        stateLock.lock(); defer { stateLock.unlock() }; return defaultMaxWidth
    }
    private func currentDefaultQuality() -> Double {
        stateLock.lock(); defer { stateLock.unlock() }; return defaultQuality
    }
    private func currentDefaultFormat() -> String {
        stateLock.lock(); defer { stateLock.unlock() }; return defaultFormat
    }
}
