import AppKit
import ApplicationServices
import Foundation

struct AXNodeSummary {
    let index: Int
    let depth: Int
    let role: String
    let subrole: String?
    let title: String?
    let description: String?
    let value: String?
    let enabled: Bool?
    let focused: Bool?
    let frameLogical: CGRect?
    let centerImageX: Double?
    let centerImageY: Double?
    let actions: [String]
}

/// On-demand macOS Accessibility inspector.
/// - Not run in the main vision loop (keeping actions fast), invoked only when structured UI inspection is requested.
/// - Supports enabling `AXManualAccessibility` on Electron/Chromium apps so DOM nodes appear.
/// - Projects element centers into the current image pixel coordinate space for 1-click handoff to `skydive_act`.
final class AccessibilityInspector {
    func inspectApplication(
        appQuery: String?,
        maxDepth: Int = 6,
        maxElements: Int = 180,
        enableElectronAX: Bool = true,
        displayBounds: CGRect,
        imageSize: CGSize?
    ) throws -> (appName: String, bundleID: String, pid: pid_t, nodes: [AXNodeSummary], textTree: String) {
        guard AXIsProcessTrusted() else {
            throw InputError.accessibilityDenied
        }

        let targetApp: NSRunningApplication
        if let query = appQuery, !query.trimmingCharacters(in: .whitespaces).isEmpty {
            let q = query.lowercased()
            guard let found = NSWorkspace.shared.runningApplications.first(where: {
                ($0.bundleIdentifier?.lowercased() == q) ||
                ($0.localizedName?.lowercased() == q) ||
                ($0.localizedName?.lowercased().contains(q) == true)
            }) else {
                throw NSError(domain: "AccessibilityInspector", code: 404, userInfo: [
                    NSLocalizedDescriptionKey: "Running application '\(query)' not found"
                ])
            }
            targetApp = found
        } else if let front = liveFrontmostApplication() {
            targetApp = front
        } else {
            throw NSError(domain: "AccessibilityInspector", code: 404, userInfo: [
                NSLocalizedDescriptionKey: "No frontmost application found"
            ])
        }

        let appElem = AXUIElementCreateApplication(targetApp.processIdentifier)
        AXUIElementSetMessagingTimeout(appElem, 0.35)

        if enableElectronAX {
            AXUIElementSetAttributeValue(appElem, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        }

        var rootElements: [AXUIElement] = []
        if let focusedWin = copyElementAttribute(appElem, kAXFocusedWindowAttribute as CFString) {
            rootElements.append(focusedWin)
        } else if let mainWin = copyElementAttribute(appElem, kAXMainWindowAttribute as CFString) {
            rootElements.append(mainWin)
        } else if let wins = copyElementArrayAttribute(appElem, kAXWindowsAttribute as CFString), !wins.isEmpty {
            rootElements.append(wins[0])
        } else {
            rootElements.append(appElem)
        }

        var results: [AXNodeSummary] = []
        let clampedDepth = max(1, min(14, maxDepth))
        let clampedMax = max(10, min(500, maxElements))

        for root in rootElements {
            walk(
                element: root,
                depth: 0,
                maxDepth: clampedDepth,
                maxElements: clampedMax,
                displayBounds: displayBounds,
                imageSize: imageSize,
                out: &results
            )
        }

        let lines = results.map { n -> String in
            let indent = String(repeating: "  ", count: min(n.depth, 10))
            var parts: [String] = ["[\(n.index)] \(n.role)"]
            if let sr = n.subrole, !sr.isEmpty { parts.append("(\(sr))") }
            if let t = n.title, !t.isEmpty { parts.append("\"\(truncate(t, 80))\"") }
            if let d = n.description, !d.isEmpty, d != n.title { parts.append("desc=\"\(truncate(d, 60))\"") }
            if let v = n.value, !v.isEmpty, v != n.title { parts.append("val=\"\(truncate(v, 80))\"") }
            if let cx = n.centerImageX, let cy = n.centerImageY {
                parts.append("@img(\(Int(cx.rounded())),\(Int(cy.rounded())))")
            } else if let f = n.frameLogical {
                parts.append("@scr(\(Int(f.midX.rounded())),\(Int(f.midY.rounded())))")
            }
            if n.focused == true { parts.append("[focused]") }
            if !n.actions.isEmpty {
                let useful = n.actions.filter { $0 == "AXPress" || $0 == "AXShowMenu" || $0 == "AXConfirm" }
                if !useful.isEmpty {
                    parts.append("{\(useful.joined(separator: ","))}")
                }
            }
            return indent + parts.joined(separator: " ")
        }

        return (
            appName: targetApp.localizedName ?? "Unknown",
            bundleID: targetApp.bundleIdentifier ?? "",
            pid: targetApp.processIdentifier,
            nodes: results,
            textTree: lines.joined(separator: "\n")
        )
    }

    func elementAtScreenPoint(_ point: CGPoint, displayBounds: CGRect, imageSize: CGSize?) throws -> AXNodeSummary? {
        guard AXIsProcessTrusted() else {
            throw InputError.accessibilityDenied
        }
        let sys = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(sys, 0.35)
        var elem: AXUIElement?
        let err = AXUIElementCopyElementAtPosition(sys, Float(point.x), Float(point.y), &elem)
        guard err == .success, let el = elem else { return nil }
        return summarize(element: el, index: 0, depth: 0, displayBounds: displayBounds, imageSize: imageSize)
    }

    // MARK: - Helpers

    private func walk(
        element: AXUIElement,
        depth: Int,
        maxDepth: Int,
        maxElements: Int,
        displayBounds: CGRect,
        imageSize: CGSize?,
        out: inout [AXNodeSummary]
    ) {
        guard depth <= maxDepth, out.count < maxElements else { return }

        if let summary = summarize(element: element, index: out.count, depth: depth, displayBounds: displayBounds, imageSize: imageSize) {
            let isContainer = (summary.role == "AXGroup" || summary.role == "AXSplitGroup" || summary.role == "AXScrollArea" || summary.role == "AXGenericElement")
            let hasInfo = !(summary.title?.isEmpty ?? true) || !(summary.description?.isEmpty ?? true) || !(summary.value?.isEmpty ?? true) || summary.focused == true || !summary.actions.isEmpty
            if !isContainer || hasInfo || depth <= 1 {
                out.append(summary)
            }
        }

        guard depth < maxDepth, out.count < maxElements else { return }
        let children = copyElementArrayAttribute(element, kAXVisibleChildrenAttribute as CFString)
            ?? copyElementArrayAttribute(element, kAXChildrenAttribute as CFString)
            ?? []

        for child in children.prefix(60) {
            if out.count >= maxElements { break }
            walk(
                element: child,
                depth: depth + 1,
                maxDepth: maxDepth,
                maxElements: maxElements,
                displayBounds: displayBounds,
                imageSize: imageSize,
                out: &out
            )
        }
    }

    private func summarize(
        element: AXUIElement,
        index: Int,
        depth: Int,
        displayBounds: CGRect,
        imageSize: CGSize?
    ) -> AXNodeSummary? {
        let role = copyStringAttribute(element, kAXRoleAttribute as CFString) ?? "AXUnknown"
        let subrole = copyStringAttribute(element, kAXSubroleAttribute as CFString)
        let title = copyStringAttribute(element, kAXTitleAttribute as CFString)
        let desc = copyStringAttribute(element, kAXDescriptionAttribute as CFString)
        let value = copyValueString(element)
        let enabled = copyBoolAttribute(element, kAXEnabledAttribute as CFString)
        let focused = copyBoolAttribute(element, kAXFocusedAttribute as CFString)
        let frame = copyFrame(element)

        var actions: [String] = []
        var namesRef: CFArray?
        if AXUIElementCopyActionNames(element, &namesRef) == .success, let arr = namesRef as? [String] {
            actions = arr
        }

        var imgX: Double? = nil
        var imgY: Double? = nil
        if let f = frame, let imgSize = imageSize, displayBounds.width > 0, displayBounds.height > 0 {
            let relX = (f.midX - displayBounds.origin.x) / displayBounds.width
            let relY = (f.midY - displayBounds.origin.y) / displayBounds.height
            if relX >= 0 && relX <= 1 && relY >= 0 && relY <= 1 {
                imgX = relX * imgSize.width
                imgY = relY * imgSize.height
            }
        }

        return AXNodeSummary(
            index: index,
            depth: depth,
            role: role,
            subrole: subrole,
            title: title,
            description: desc,
            value: value,
            enabled: enabled,
            focused: focused,
            frameLogical: frame,
            centerImageX: imgX,
            centerImageY: imgY,
            actions: actions
        )
    }

    private func copyStringAttribute(_ el: AXUIElement, _ attr: CFString) -> String? {
        var val: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr, &val) == .success, let s = val as? String else { return nil }
        return s
    }

    private func copyBoolAttribute(_ el: AXUIElement, _ attr: CFString) -> Bool? {
        var val: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr, &val) == .success, let b = val as? Bool else { return nil }
        return b
    }

    private func copyValueString(_ el: AXUIElement) -> String? {
        var val: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXValueAttribute as CFString, &val) == .success, let v = val else { return nil }
        if let s = v as? String { return s }
        if let n = v as? NSNumber { return n.stringValue }
        return nil
    }

    private func copyElementAttribute(_ el: AXUIElement, _ attr: CFString) -> AXUIElement? {
        var val: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr, &val) == .success, let ref = val else { return nil }
        guard CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
        return unsafeBitCast(ref, to: AXUIElement.self)
    }

    private func copyElementArrayAttribute(_ el: AXUIElement, _ attr: CFString) -> [AXUIElement]? {
        var val: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr, &val) == .success, let arr = val as? [AXUIElement] else { return nil }
        return arr
    }

    private func copyFrame(_ el: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let pRef = posRef, let sRef = sizeRef,
              CFGetTypeID(pRef) == AXValueGetTypeID(),
              CFGetTypeID(sRef) == AXValueGetTypeID() else {
            return nil
        }
        var pt = CGPoint.zero
        var sz = CGSize.zero
        let pVal = unsafeBitCast(pRef, to: AXValue.self)
        let sVal = unsafeBitCast(sRef, to: AXValue.self)
        guard AXValueGetValue(pVal, .cgPoint, &pt), AXValueGetValue(sVal, .cgSize, &sz) else { return nil }
        return CGRect(origin: pt, size: sz)
    }

    private func truncate(_ s: String, _ limit: Int) -> String {
        let clean = s.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " ")
        if clean.count <= limit { return clean }
        return String(clean.prefix(limit)) + "…"
    }
}
