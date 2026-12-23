import AppKit
import Foundation

// Ensure stdout is unbuffered for low-latency MCP stdio framing.
setbuf(stdout, nil)

if CommandLine.arguments.contains("--self-test-keymap") {
    let injector = InputInjector()
    let res = injector.selfTestPrintableASCIIMapping()
    let report: JSONValue = .object([
        "active_input_source": .string(res.activeInputSourceID),
        "total": .int(Int64(res.total)),
        "matched": .int(Int64(res.matched)),
        "missing": .array(res.missing.map { .string($0) }),
        "ok": .bool(res.matched == res.total)
    ])
    print(report.toCompactJSONString())
    exit(res.matched == res.total ? 0 : 1)
}

// Initialize NSApplication in accessory mode: hidden from Dock/Cmd+Tab,
// while supporting non-activating floating OverlayHUD panels.
_ = NSApplication.shared
NSApp.setActivationPolicy(.accessory)

let router = ToolRouter()
let server = MCPServer(router: router)

signal(SIGINT) { _ in
    exit(0)
}
signal(SIGTERM) { _ in
    exit(0)
}

// Run stdio MCP loop on a dedicated worker thread while RunLoop.main pumps AppKit,
// NSWorkspace, DistributedNotificationCenter, and OverlayHUD panels without triggering
// standalone NSApplication LaunchServices check-in (which can disrupt ScreenCaptureKit XPC
// for unbundled CLI helpers).
let stdioThread = Thread {
    server.runLoop()
    exit(0)
}
stdioThread.name = "com.macskydive.mcp-stdio"
stdioThread.qualityOfService = .userInteractive
stdioThread.start()

RunLoop.main.run()
