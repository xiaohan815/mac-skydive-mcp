import AppKit
import CoreGraphics
import Foundation
import QuartzCore

enum HUDState: Equatable {
    case idle
    case acting(String)
    case thinking(String)
    case done(String)
    case error(String)
    case yielding(String)
    case emergencyStopped
}

/// Zero-focus-stealing, click-through native macOS visual HUD for mac-skydive-mcp.
/// Renders three coordinated layers on the main thread:
/// 1. Top-center frosted-glass status pill (Acting / Thinking / Done / Yielded / Emergency Stopped)
/// 2. Subtle glowing perimeter border around the active display while AI holds control
/// 3. Transient expanding ripple ring at every synthetic mouse click point
final class OverlayHUD {
    private let configLock = NSLock()
    private var _enabled: Bool = true
    private var _soundEnabled: Bool = true

    // Main-thread UI state only
    private var pillWindow: NSPanel?
    private var pillVisualEffect: NSVisualEffectView?
    private var pillDotView: NSView?
    private var pillDotLayer: CALayer?
    private var pillLabel: NSTextField?
    private var pillHintLabel: NSTextField?
    private var pillBorderLayer: CALayer?

    private var borderWindow: NSPanel?
    private var borderShapeLayer: CAShapeLayer?

    private var currentState: HUDState = .idle
    private var stateEnteredAt: Date = Date()
    private var autoHideWorkItem: DispatchWorkItem?
    private var waitTicker: Timer?
    private var activeDisplayID: CGDirectDisplayID = CGMainDisplayID()

    var enabled: Bool {
        get { configLock.lock(); defer { configLock.unlock() }; return _enabled }
        set {
            configLock.lock()
            _enabled = newValue
            configLock.unlock()
            if !newValue {
                hide()
            }
        }
    }

    var soundEnabled: Bool {
        get { configLock.lock(); defer { configLock.unlock() }; return _soundEnabled }
        set { configLock.lock(); _soundEnabled = newValue; configLock.unlock() }
    }

    func setActiveDisplay(_ displayID: CGDirectDisplayID) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.activeDisplayID = displayID
            if self.currentState != .idle {
                self.layoutWindowsForActiveScreen()
            }
        }
    }

    func update(state: HUDState, autoHideAfter: TimeInterval? = nil, playSound: Bool = false) {
        guard enabled else { return }
        DispatchQueue.main.async { [weak self] in
            self?.applyStateOnMain(state, autoHideAfter: autoHideAfter, playSound: playSound)
        }
    }

    func hide() {
        DispatchQueue.main.async { [weak self] in
            self?.applyStateOnMain(.idle, autoHideAfter: nil, playSound: false)
        }
    }

    /// Shows a brief expanding ripple ring at `cgPoint` (macOS top-left CoreGraphics screen coordinates).
    func showClickRipple(at cgPoint: CGPoint, isRightClick: Bool = false) {
        guard enabled else { return }
        DispatchQueue.main.async { [weak self] in
            self?.spawnRippleOnMain(at: cgPoint, isRightClick: isRightClick)
        }
    }

    // MARK: - Main-thread rendering

    private func applyStateOnMain(_ state: HUDState, autoHideAfter: TimeInterval?, playSound: Bool) {
        autoHideWorkItem?.cancel()
        autoHideWorkItem = nil
        waitTicker?.invalidate()
        waitTicker = nil
        currentState = state
        stateEnteredAt = Date()

        if state == .idle {
            fadeOutWindows()
            return
        }

        ensureWindowsOnMain()
        layoutWindowsForActiveScreen()

        let (accentColor, text, hint, showBorder, pulseBorder, pulseDot): (NSColor, String, String, Bool, Bool, Bool) = {
            switch state {
            case .idle:
                return (.clear, "", "", false, false, false)
            case .acting(let detail):
                let trimmed = detail.trimmingCharacters(in: .whitespacesAndNewlines)
                let label: String
                if trimmed.isEmpty {
                    label = "AI 正在操作…"
                } else if trimmed.hasPrefix("AI") {
                    label = trimmed
                } else {
                    label = "AI 操作中 · \(trimmed)"
                }
                return (NSColor(calibratedRed: 0.15, green: 0.65, blue: 1.0, alpha: 1.0), label, "Esc×2 急停", true, false, true)
            case .thinking(let detail):
                let trimmed = detail.trimmingCharacters(in: .whitespacesAndNewlines)
                let label = trimmed.isEmpty ? "AI 思考下一步…" : trimmed
                return (NSColor(calibratedRed: 0.58, green: 0.42, blue: 0.98, alpha: 1.0), label, "Esc×2 急停", true, true, true)
            case .done(let msg):
                let trimmed = msg.trimmingCharacters(in: .whitespacesAndNewlines)
                let label = trimmed.isEmpty ? "✓ AI 已完成，可自由操作" : (trimmed.hasPrefix("✓") ? trimmed : "✓ \(trimmed)")
                return (NSColor(calibratedRed: 0.10, green: 0.78, blue: 0.48, alpha: 1.0), label, "已完成", false, false, false)
            case .error(let msg):
                let trimmed = msg.trimmingCharacters(in: .whitespacesAndNewlines)
                let label = trimmed.isEmpty ? "⚠ 操作中断" : (trimmed.hasPrefix("⚠") || trimmed.hasPrefix("■") ? trimmed : "⚠ \(trimmed)")
                return (NSColor(calibratedRed: 0.95, green: 0.35, blue: 0.30, alpha: 1.0), label, "已停止", false, false, false)
            case .yielding(let activity):
                return (NSColor(calibratedRed: 0.96, green: 0.65, blue: 0.14, alpha: 1.0), "已退让 · 检测到你的\(activity)", "你优先", false, false, false)
            case .emergencyStopped:
                return (NSColor(calibratedRed: 0.94, green: 0.27, blue: 0.27, alpha: 1.0), "■ 已急停 (Esc×2) · 控制权已交还", "安全锁定", false, false, false)
            }
        }()

        // 1. Update Pill content & size
        if let label = pillLabel, let hintLbl = pillHintLabel, let dot = pillDotLayer, let rim = pillBorderLayer, let win = pillWindow {
            label.stringValue = text
            hintLbl.stringValue = hint
            hintLbl.textColor = accentColor.withAlphaComponent(0.92)
            dot.backgroundColor = accentColor.cgColor
            rim.borderColor = accentColor.withAlphaComponent(0.55).cgColor

            dot.removeAllAnimations()
            if pulseDot {
                let anim = CABasicAnimation(keyPath: "opacity")
                anim.fromValue = 1.0
                anim.toValue = 0.28
                anim.duration = 0.65
                anim.autoreverses = true
                anim.repeatCount = .infinity
                dot.add(anim, forKey: "pulse")
            } else {
                dot.opacity = 1.0
            }

            layoutPillContent(win: win)
            win.alphaValue = 1.0
            win.orderFrontRegardless()
        }

        // 2. Update Screen Edge Glow Border
        if let bWin = borderWindow, let shape = borderShapeLayer {
            shape.removeAllAnimations()
            if showBorder {
                shape.strokeColor = accentColor.withAlphaComponent(pulseBorder ? 0.62 : 0.88).cgColor
                shape.shadowColor = accentColor.cgColor
                shape.shadowOpacity = pulseBorder ? 0.55 : 0.85
                shape.opacity = 1.0

                if pulseBorder {
                    let glow = CABasicAnimation(keyPath: "opacity")
                    glow.fromValue = 0.85
                    glow.toValue = 0.30
                    glow.duration = 1.05
                    glow.autoreverses = true
                    glow.repeatCount = .infinity
                    shape.add(glow, forKey: "breathe")
                }

                bWin.alphaValue = 1.0
                bWin.orderFrontRegardless()
            } else {
                NSAnimationContext.runAnimationGroup({ ctx in
                    ctx.duration = 0.22
                    bWin.animator().alphaValue = 0.0
                }, completionHandler: { [weak self] in
                    guard let self else { return }
                    switch self.currentState {
                    case .acting, .thinking:
                        break
                    default:
                        bWin.orderOut(nil)
                    }
                })
            }
        }

        // 3. Optional subtle completion sound
        if playSound && soundEnabled {
            NSSound(named: NSSound.Name("Pop"))?.play()
        }

        // 4. Live waiting-elapsed ticker during .thinking so long LLM pauses stay clearly marked
        // instead of vanishing and misleading the user that the task ended.
        if case .thinking = state {
            let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] t in
                guard let self else { t.invalidate(); return }
                guard case .thinking = self.currentState else { t.invalidate(); return }
                let secs = Int(Date().timeIntervalSince(self.stateEnteredAt))
                if secs >= 8, let hintLbl = self.pillHintLabel, let win = self.pillWindow {
                    if secs >= 20 {
                        hintLbl.stringValue = "等待 AI \(secs)s · Esc×2 急停"
                    } else {
                        hintLbl.stringValue = "思考 \(secs)s · Esc×2 急停"
                    }
                    self.layoutPillContent(win: win)
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            waitTicker = timer
        }

        // 5. Optional auto-hide timer (used for transient done/error/yielding or safety watchdog)
        if let delay = autoHideAfter, delay > 0 {
            let item = DispatchWorkItem { [weak self] in
                guard let self, self.currentState == state else { return }
                self.applyStateOnMain(.idle, autoHideAfter: nil, playSound: false)
            }
            autoHideWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
        }
    }

    private func fadeOutWindows() {
        let pWin = pillWindow
        let bWin = borderWindow
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.25
            pWin?.animator().alphaValue = 0.0
            bWin?.animator().alphaValue = 0.0
        }, completionHandler: {
            if self.currentState == .idle {
                pWin?.orderOut(nil)
                bWin?.orderOut(nil)
            }
        })
    }

    private func ensureWindowsOnMain() {
        if pillWindow == nil {
            let panel = NSPanel(
                contentRect: NSRect(x: 0, y: 0, width: 320, height: 36),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            panel.level = .statusBar
            panel.sharingType = .none
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = true
            panel.ignoresMouseEvents = true
            panel.hidesOnDeactivate = false
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]

            let ve = NSVisualEffectView(frame: panel.contentView!.bounds)
            ve.autoresizingMask = [.width, .height]
            ve.material = .hudWindow
            ve.blendingMode = .behindWindow
            ve.state = .active
            ve.wantsLayer = true
            ve.layer?.cornerRadius = 18
            ve.layer?.masksToBounds = true
            ve.layer?.borderWidth = 1.25
            ve.layer?.borderColor = NSColor.white.withAlphaComponent(0.25).cgColor

            let dotView = NSView(frame: NSRect(x: 14, y: 13, width: 10, height: 10))
            dotView.wantsLayer = true
            dotView.layer?.cornerRadius = 5
            ve.addSubview(dotView)

            let lbl = NSTextField(labelWithString: "")
            lbl.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
            lbl.textColor = .labelColor
            lbl.lineBreakMode = .byTruncatingTail
            lbl.maximumNumberOfLines = 1
            ve.addSubview(lbl)

            let hint = NSTextField(labelWithString: "")
            hint.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .medium)
            hint.textColor = .secondaryLabelColor
            hint.alignment = .right
            hint.maximumNumberOfLines = 1
            ve.addSubview(hint)

            panel.contentView?.addSubview(ve)

            pillWindow = panel
            pillVisualEffect = ve
            pillDotView = dotView
            pillDotLayer = dotView.layer
            pillLabel = lbl
            pillHintLabel = hint
            pillBorderLayer = ve.layer
        }

        if borderWindow == nil {
            let screen = targetNSScreen()
            let panel = NSPanel(
                contentRect: screen.frame,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            panel.level = .statusBar
            panel.sharingType = .none
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = false
            panel.ignoresMouseEvents = true
            panel.hidesOnDeactivate = false
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]

            let host = NSView(frame: NSRect(origin: .zero, size: screen.frame.size))
            host.wantsLayer = true
            let shape = CAShapeLayer()
            shape.fillColor = NSColor.clear.cgColor
            shape.lineWidth = 5.0
            shape.shadowRadius = 10.0
            shape.shadowOffset = .zero
            host.layer?.addSublayer(shape)
            panel.contentView = host

            borderWindow = panel
            borderShapeLayer = shape
        }
    }

    private func layoutPillContent(win: NSPanel) {
        guard let lbl = pillLabel, let hint = pillHintLabel else { return }
        lbl.sizeToFit()
        hint.sizeToFit()

        let textW = min(420, ceil(lbl.frame.width))
        let hintW = hint.stringValue.isEmpty ? 0 : ceil(hint.frame.width) + 12
        let totalW = max(180, 32 + textW + hintW + 16)
        let h: CGFloat = 36

        let screen = targetNSScreen()
        let x = screen.frame.midX - totalW / 2.0
        let topY = min(screen.visibleFrame.maxY - h - 12, screen.frame.maxY - h - 38)
        win.setFrame(NSRect(x: x.rounded(), y: topY.rounded(), width: totalW, height: h), display: true)

        pillVisualEffect?.frame = NSRect(x: 0, y: 0, width: totalW, height: h)
        pillDotView?.frame = NSRect(x: 14, y: (h - 10) / 2.0, width: 10, height: 10)
        lbl.frame = NSRect(x: 32, y: (h - lbl.frame.height) / 2.0, width: textW, height: lbl.frame.height)
        if hintW > 0 {
            hint.frame = NSRect(x: totalW - hintW - 4, y: (h - hint.frame.height) / 2.0, width: hintW - 8, height: hint.frame.height)
            hint.isHidden = false
        } else {
            hint.isHidden = true
        }
    }

    private func layoutWindowsForActiveScreen() {
        let screen = targetNSScreen()
        if let bWin = borderWindow, let shape = borderShapeLayer {
            bWin.setFrame(screen.frame, display: true)
            let localBounds = NSRect(origin: .zero, size: screen.frame.size)
            bWin.contentView?.frame = localBounds
            let insetRect = localBounds.insetBy(dx: 2.5, dy: 2.5)
            shape.frame = localBounds
            shape.path = CGPath(roundedRect: insetRect, cornerWidth: 10, cornerHeight: 10, transform: nil)
        }
        if let pWin = pillWindow {
            layoutPillContent(win: pWin)
        }
    }

    private func spawnRippleOnMain(at cgPoint: CGPoint, isRightClick: Bool) {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? CGDisplayBounds(CGMainDisplayID()).height
        let cocoaCenter = CGPoint(x: cgPoint.x, y: primaryHeight - cgPoint.y)
        let size: CGFloat = 76
        let rect = NSRect(x: cocoaCenter.x - size / 2, y: cocoaCenter.y - size / 2, width: size, height: size)

        let panel = NSPanel(
            contentRect: rect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .screenSaver
        panel.sharingType = .none
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]

        let view = NSView(frame: NSRect(x: 0, y: 0, width: size, height: size))
        view.wantsLayer = true
        panel.contentView = view

        let color = isRightClick
            ? NSColor(calibratedRed: 0.98, green: 0.65, blue: 0.15, alpha: 1.0)
            : NSColor(calibratedRed: 0.15, green: 0.68, blue: 1.0, alpha: 1.0)

        let ring = CAShapeLayer()
        ring.frame = view.bounds
        ring.path = CGPath(ellipseIn: view.bounds.insetBy(dx: 6, dy: 6), transform: nil)
        ring.fillColor = color.withAlphaComponent(0.18).cgColor
        ring.strokeColor = color.cgColor
        ring.lineWidth = 3.0
        ring.opacity = 0.0
        view.layer?.addSublayer(ring)

        let scale = CABasicAnimation(keyPath: "transform.scale")
        scale.fromValue = 0.22
        scale.toValue = 1.0
        scale.timingFunction = CAMediaTimingFunction(name: .easeOut)

        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0.95
        fade.toValue = 0.0
        fade.timingFunction = CAMediaTimingFunction(name: .easeIn)

        let group = CAAnimationGroup()
        group.animations = [scale, fade]
        group.duration = 0.36
        group.fillMode = .forwards
        group.isRemovedOnCompletion = false

        panel.orderFrontRegardless()
        ring.add(group, forKey: "ripple")

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.42) {
            panel.orderOut(nil)
        }
    }

    private func targetNSScreen() -> NSScreen {
        for screen in NSScreen.screens {
            if let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
               CGDirectDisplayID(num.uint32Value) == activeDisplayID {
                return screen
            }
        }
        return NSScreen.main ?? NSScreen.screens.first!
    }
}
