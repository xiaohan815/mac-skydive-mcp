import AppKit
import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

struct DisplayInfo: Sendable {
    let displayID: CGDirectDisplayID
    let isMain: Bool
    let logicalBounds: CGRect
    let pixelWidth: Int
    let pixelHeight: Int
    let scaleFactor: Double

    func toJSON() -> JSONValue {
        .object([
            "display_id": .int(Int64(displayID)),
            "is_main": .bool(isMain),
            "x": .double(logicalBounds.origin.x),
            "y": .double(logicalBounds.origin.y),
            "width": .double(logicalBounds.size.width),
            "height": .double(logicalBounds.size.height),
            "pixel_width": .int(Int64(pixelWidth)),
            "pixel_height": .int(Int64(pixelHeight)),
            "scale_factor": .double(scaleFactor)
        ])
    }
}

struct EncodedFrame: Sendable {
    let frameID: UInt64
    let displayID: CGDirectDisplayID
    let logicalBounds: CGRect
    let sourcePixelWidth: Int
    let sourcePixelHeight: Int
    let imageWidth: Int
    let imageHeight: Int
    let cropLogicalRect: CGRect?
    let capturedAtUptimeMs: Int64
    let ageMs: Int64
    let encodeMs: Double
    let byteCount: Int
    let mimeType: String
    let base64Data: String
    let dirtyNormalizedRect: CGRect?
}

struct CaptureStats: Sendable {
    let running: Bool
    let displayID: CGDirectDisplayID
    let frameID: UInt64
    let totalDeliveredFrames: UInt64
    let totalVisualChangeFrames: UInt64
    let lastFrameAgeMs: Int64?
    let showsCursor: Bool
    let lastError: String?
}

/// High-speed persistent ScreenCaptureKit hot-frame engine.
/// Keeps the latest CVPixelBuffer zero-copy in memory, computes <0.1ms luma-grid change diffs,
/// and encodes resized JPEG/PNG snapshots on demand in ~8-20ms.
final class ScreenCaptureEngine: NSObject, SCStreamOutput, SCStreamDelegate {
    private let condition = NSCondition()
    private let sampleQueue = DispatchQueue(label: "com.macskydive.capture.samples", qos: .userInteractive)
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    private var stream: SCStream?
    private var activeDisplayID: CGDirectDisplayID = CGMainDisplayID()
    private var activeLogicalBounds: CGRect = CGDisplayBounds(CGMainDisplayID())
    private var showsCursor: Bool = true
    private var maxFPS: Int = 15

    // Protected by `condition` — store an owned CGImage (never retain SCStream's pooled CVPixelBuffer!)
    private var latestCGImage: CGImage?
    private var latestFrameID: UInt64 = 0
    private var latestVisualFrameID: UInt64 = 0
    private var latestCapturedAtMs: Int64 = 0
    private var latestSourceWidth: Int = 0
    private var latestSourceHeight: Int = 0
    private var latestDirtyRect: CGRect?
    private var previousLumaGrid: [UInt8]?
    private var totalDelivered: UInt64 = 0
    private var totalVisualChanges: UInt64 = 0
    private var lastStreamError: String?
    private var isRunning: Bool = false

    // Sampling grid dimensions for ultra-fast visual change detection (32x18 = 576 samples)
    private let gridW = 32
    private let gridH = 18

    static func uptimeMs() -> Int64 {
        Int64(ProcessInfo.processInfo.systemUptime * 1000.0)
    }

    static func hasScreenRecordingPermission() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    static func listDisplays() -> [DisplayInfo] {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else {
            let main = CGMainDisplayID()
            let bounds = CGDisplayBounds(main)
            return [DisplayInfo(
                displayID: main,
                isMain: true,
                logicalBounds: bounds,
                pixelWidth: CGDisplayPixelsWide(main),
                pixelHeight: CGDisplayPixelsHigh(main),
                scaleFactor: 1.0
            )]
        }

        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &ids, &count) == .success else { return [] }
        let mainID = CGMainDisplayID()

        return ids.prefix(Int(count)).map { id in
            let bounds = CGDisplayBounds(id)
            let mode = CGDisplayCopyDisplayMode(id)
            let pw = mode?.pixelWidth ?? Int(bounds.width)
            let ph = mode?.pixelHeight ?? Int(bounds.height)
            let scale = bounds.width > 0 ? Double(pw) / Double(bounds.width) : 1.0
            return DisplayInfo(
                displayID: id,
                isMain: id == mainID,
                logicalBounds: bounds,
                pixelWidth: pw,
                pixelHeight: ph,
                scaleFactor: scale
            )
        }
    }

    func currentDisplayBounds() -> (displayID: CGDirectDisplayID, bounds: CGRect) {
        condition.lock()
        defer { condition.unlock() }
        return (activeDisplayID, activeLogicalBounds)
    }

    func currentFrameID() -> UInt64 {
        condition.lock()
        defer { condition.unlock() }
        return latestVisualFrameID
    }

    func stats() -> CaptureStats {
        condition.lock()
        defer { condition.unlock() }
        let age: Int64? = latestCapturedAtMs > 0 ? max(0, Self.uptimeMs() - latestCapturedAtMs) : nil
        return CaptureStats(
            running: isRunning,
            displayID: activeDisplayID,
            frameID: latestVisualFrameID,
            totalDeliveredFrames: totalDelivered,
            totalVisualChangeFrames: totalVisualChanges,
            lastFrameAgeMs: age,
            showsCursor: showsCursor,
            lastError: lastStreamError
        )
    }

    func setShowsCursor(_ show: Bool) {
        let needsRestart: Bool
        let targetDisplay: CGDirectDisplayID
        condition.lock()
        let changed = (showsCursor != show)
        showsCursor = show
        needsRestart = changed && isRunning
        targetDisplay = activeDisplayID
        condition.unlock()

        if needsRestart {
            _ = try? ensureStarted(displayID: targetDisplay, forceRestart: true)
        }
    }

    func ensureStarted(displayID: CGDirectDisplayID? = nil, forceRestart: Bool = false) throws {
        guard Self.hasScreenRecordingPermission() else {
            throw CaptureFailure.permissionDenied
        }

        let targetID = displayID ?? {
            condition.lock()
            defer { condition.unlock() }
            return activeDisplayID
        }()

        condition.lock()
        let alreadyGood = isRunning && !forceRestart && activeDisplayID == targetID && stream != nil
        condition.unlock()
        if alreadyGood { return }

        stop()

        let sem = DispatchSemaphore(value: 0)
        var startError: Error?
        let sigLock = NSLock()
        var signaled = false
        func signalOnce() {
            sigLock.lock()
            defer { sigLock.unlock() }
            if !signaled {
                signaled = true
                sem.signal()
            }
        }

        Task {
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                guard let display = content.displays.first(where: { $0.displayID == targetID })
                        ?? content.displays.first(where: { $0.displayID == CGMainDisplayID() })
                        ?? content.displays.first else {
                    throw CaptureFailure.noDisplayAvailable
                }

                // OverlayHUD panels set NSWindow.sharingType = .none so WindowServer excludes them
                // natively from ScreenCaptureKit without needing cross-process filter lists.
                let filter = SCContentFilter(display: display, excludingWindows: [])
                let config = SCStreamConfiguration()

                let bounds = CGDisplayBounds(display.displayID)
                let mode = CGDisplayCopyDisplayMode(display.displayID)
                let pixelW = mode?.pixelWidth ?? Int(bounds.width)
                let pixelH = mode?.pixelHeight ?? Int(bounds.height)

                // Capture at native resolution (capped at 3840 wide to stay ultra-fast on 5K/6K displays)
                let capScale = pixelW > 3840 ? 3840.0 / Double(pixelW) : 1.0
                config.width = max(1, Int((Double(pixelW) * capScale).rounded()))
                config.height = max(1, Int((Double(pixelH) * capScale).rounded()))
                config.pixelFormat = kCVPixelFormatType_32BGRA
                config.queueDepth = 5
                config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(1, self.maxFPS)))
                config.showsCursor = self.showsCursor
                if #available(macOS 14.0, *) {
                    config.scalesToFit = true
                }

                let newStream = SCStream(filter: filter, configuration: config, delegate: self)
                try newStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: self.sampleQueue)
                // Retain stream BEFORE startCapture so ARC never drops it mid-handshake
                self.retainPendingStream(newStream)

                try await newStream.startCapture()

                self.recordStreamStarted(newStream, displayID: display.displayID, bounds: bounds)
                Logger.info("SCStream started on display \(display.displayID) (\(config.width)x\(config.height), logical \(Int(bounds.width))x\(Int(bounds.height)))")
            } catch {
                let nsErr = error as NSError
                startError = error
                self.recordStreamFailed("\(nsErr.domain)(\(nsErr.code)): \(error.localizedDescription)")
                Logger.error("SCStream start failed: \(nsErr.domain)(\(nsErr.code)) \(error.localizedDescription)")
            }
            signalOnce()
        }

        if sem.wait(timeout: .now() + 6.0) == .timedOut {
            self.recordStreamFailed("Timed out waiting for ScreenCaptureKit stream start (6s)")
            throw CaptureFailure.streamStartFailed("Timed out waiting for ScreenCaptureKit stream start (6s)")
        }
        if let err = startError {
            throw err
        }

        // Wait briefly for the very first frame to arrive so immediate observe succeeds
        let deadline = Date().addingTimeInterval(1.5)
        condition.lock()
        while latestCGImage == nil && isRunning {
            if !condition.wait(until: deadline) { break }
        }
        condition.unlock()
    }

    private func retainPendingStream(_ newStream: SCStream) {
        condition.lock()
        stream = newStream
        condition.unlock()
    }

    private func recordStreamStarted(_ newStream: SCStream, displayID: CGDirectDisplayID, bounds: CGRect) {
        condition.lock()
        stream = newStream
        activeDisplayID = displayID
        activeLogicalBounds = bounds
        latestCGImage = nil
        previousLumaGrid = nil
        lastStreamError = nil
        isRunning = true
        condition.unlock()
    }

    private func recordStreamFailed(_ message: String) {
        condition.lock()
        lastStreamError = message
        isRunning = false
        condition.unlock()
    }

    func stop() {
        condition.lock()
        let oldStream = stream
        stream = nil
        isRunning = false
        condition.unlock()

        if let oldStream {
            let sem = DispatchSemaphore(value: 0)
            Task {
                try? await oldStream.stopCapture()
                sem.signal()
            }
            _ = sem.wait(timeout: .now() + 1.0)
        }
    }

    // MARK: - SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen else { return }
        guard sampleBuffer.isValid else { return }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
           let statusRaw = attachments.first?[.status] as? Int,
           let status = SCFrameStatus(rawValue: statusRaw),
           status != .complete {
            return
        }

        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        guard width > 0, height > 0 else { return }

        let nowMs = Self.uptimeMs()
        let grid = sampleLumaGrid(pixelBuffer: pixelBuffer, width: width, height: height)

        condition.lock()
        let prevGrid = previousLumaGrid
        let needFirstImage = (latestCGImage == nil)
        condition.unlock()

        let (changed, dirtyRect) = compareGrids(old: prevGrid, new: grid)

        // Materialize an owned CGImage immediately (outside SCStream's IOSurface pool) so
        // the CVPixelBuffer returns to ScreenCaptureKit before this callback finishes.
        var ownedImage: CGImage? = nil
        if changed || needFirstImage {
            let ciImg = CIImage(cvPixelBuffer: pixelBuffer)
            ownedImage = ciContext.createCGImage(ciImg, from: ciImg.extent)
        }

        condition.lock()
        totalDelivered += 1
        latestFrameID += 1
        latestSourceWidth = width
        latestSourceHeight = height
        latestCapturedAtMs = nowMs

        if let ownedImage {
            latestCGImage = ownedImage
            previousLumaGrid = grid
            latestVisualFrameID += 1
            totalVisualChanges += 1
            latestDirtyRect = dirtyRect
        }
        condition.broadcast()
        condition.unlock()
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        Logger.error("SCStream stopped with error: \(error.localizedDescription)")
        condition.lock()
        lastStreamError = error.localizedDescription
        isRunning = false
        self.stream = nil
        condition.broadcast()
        condition.unlock()
    }

    // MARK: - Ultra-fast change detection (<0.1ms)

    private func sampleLumaGrid(pixelBuffer: CVPixelBuffer, width: Int, height: Int) -> [UInt8] {
        var grid = [UInt8](repeating: 0, count: gridW * gridH)
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return grid }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let ptr = base.assumingMemoryBound(to: UInt8.self)

        for gy in 0..<gridH {
            let py = min(height - 1, (gy * height) / gridH + height / (gridH * 2))
            let rowPtr = ptr.advanced(by: py * bytesPerRow)
            for gx in 0..<gridW {
                let px = min(width - 1, (gx * width) / gridW + width / (gridW * 2))
                let off = px * 4
                let b = Int(rowPtr[off])
                let g = Int(rowPtr[off + 1])
                let r = Int(rowPtr[off + 2])
                // Fast integer luma approximation
                grid[gy * gridW + gx] = UInt8((r * 77 + g * 150 + b * 29) >> 8)
            }
        }
        return grid
    }

    private func compareGrids(old: [UInt8]?, new: [UInt8]) -> (changed: Bool, dirtyNormalized: CGRect?) {
        guard let old, old.count == new.count else {
            return (true, CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        var changedCells = 0
        var minX = gridW, minY = gridH, maxX = -1, maxY = -1
        for gy in 0..<gridH {
            for gx in 0..<gridW {
                let idx = gy * gridW + gx
                let diff = abs(Int(new[idx]) - Int(old[idx]))
                if diff >= 8 {
                    changedCells += 1
                    if gx < minX { minX = gx }
                    if gy < minY { minY = gy }
                    if gx > maxX { maxX = gx }
                    if gy > maxY { maxY = gy }
                }
            }
        }
        if changedCells >= 2 {
            let rect = CGRect(
                x: Double(minX) / Double(gridW),
                y: Double(minY) / Double(gridH),
                width: Double(maxX - minX + 1) / Double(gridW),
                height: Double(maxY - minY + 1) / Double(gridH)
            )
            return (true, rect)
        }
        return (false, nil)
    }

    // MARK: - Wait for change + Encode snapshot

    /// Waits for a visual frame update after `afterFrameID`, then waits briefly (`settleMs`)
    /// for rapid animations to settle, bounded by `timeoutMs`.
    func waitForVisualChange(afterFrameID: UInt64, timeoutMs: Int, settleMs: Int) -> Bool {
        let totalDeadline = Date().addingTimeInterval(Double(max(0, timeoutMs)) / 1000.0)
        condition.lock()
        defer { condition.unlock() }

        // 1. Wait for first visual change
        while latestVisualFrameID <= afterFrameID && isRunning {
            if !condition.wait(until: totalDeadline) {
                return latestVisualFrameID > afterFrameID
            }
        }

        guard latestVisualFrameID > afterFrameID else { return false }

        // 2. Brief settle window so multi-frame transitions finish cleanly
        if settleMs > 0 {
            let settleDeadline = min(totalDeadline, Date().addingTimeInterval(Double(settleMs) / 1000.0))
            while Date() < settleDeadline && isRunning {
                let before = latestVisualFrameID
                _ = condition.wait(until: settleDeadline)
                if latestVisualFrameID == before {
                    break
                }
            }
        }
        return true
    }

    /// Encodes the latest in-memory frame (optionally cropped in logical display points) as JPEG or PNG.
    func captureEncodedFrame(
        displayID: CGDirectDisplayID? = nil,
        maxWidth: Int = 1280,
        quality: Double = 0.78,
        format: String = "jpeg",
        cropLogicalRect: CGRect? = nil
    ) throws -> EncodedFrame {
        try ensureStarted(displayID: displayID)

        let t0 = CFAbsoluteTimeGetCurrent()

        condition.lock()
        let ownedCG = latestCGImage
        let fID = latestVisualFrameID
        let dispID = activeDisplayID
        let logical = activeLogicalBounds
        let srcW = latestSourceWidth
        let srcH = latestSourceHeight
        let capMs = latestCapturedAtMs
        let dirty = latestDirtyRect
        condition.unlock()

        guard let baseCGImage = ownedCG else {
            throw CaptureFailure.noFrameYet
        }

        let ciImage = CIImage(cgImage: baseCGImage)
        let fullExtent = ciImage.extent

        var workingImage = ciImage
        var effectiveCrop: CGRect? = nil

        if let crop = cropLogicalRect, crop.width > 1, crop.height > 1, logical.width > 0, logical.height > 0 {
            let clampedX = max(0, min(logical.width - 1, crop.origin.x))
            let clampedY = max(0, min(logical.height - 1, crop.origin.y))
            let clampedW = max(1, min(logical.width - clampedX, crop.width))
            let clampedH = max(1, min(logical.height - clampedY, crop.height))
            effectiveCrop = CGRect(x: clampedX, y: clampedY, width: clampedW, height: clampedH)

            let scaleX = fullExtent.width / logical.width
            let scaleY = fullExtent.height / logical.height
            // CIImage origin is bottom-left, logical screen origin is top-left
            let ciX = clampedX * scaleX
            let ciW = clampedW * scaleX
            let ciH = clampedH * scaleY
            let ciY = fullExtent.height - (clampedY * scaleY) - ciH
            let cropPx = CGRect(x: ciX, y: max(0, ciY), width: ciW, height: ciH).intersection(fullExtent)
            if !cropPx.isEmpty {
                workingImage = ciImage.cropped(to: cropPx)
                workingImage = workingImage.transformed(by: CGAffineTransform(translationX: -cropPx.origin.x, y: -cropPx.origin.y))
            }
        }

        let currentExtent = workingImage.extent
        let targetMaxW = max(256, min(3840, maxWidth))
        if Int(currentExtent.width) > targetMaxW {
            let scale = Double(targetMaxW) / Double(currentExtent.width)
            workingImage = workingImage.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        }

        let outExtent = workingImage.extent.integral
        guard let cgImage = ciContext.createCGImage(workingImage, from: outExtent) else {
            throw CaptureFailure.encodeFailed("Failed to create CGImage from CVPixelBuffer")
        }

        let isPNG = format.lowercased() == "png"
        let utType = isPNG ? UTType.png.identifier as CFString : UTType.jpeg.identifier as CFString
        let mime = isPNG ? "image/png" : "image/jpeg"

        let mutableData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(mutableData, utType, 1, nil) else {
            throw CaptureFailure.encodeFailed("Failed to create CGImageDestination")
        }

        let options: [CFString: Any] = isPNG
            ? [:]
            : [kCGImageDestinationLossyCompressionQuality: max(0.3, min(0.98, quality))]
        CGImageDestinationAddImage(dest, cgImage, options as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw CaptureFailure.encodeFailed("Failed to finalize image encoding")
        }

        let data = mutableData as Data
        let encodeMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
        let ageMs = max(0, Self.uptimeMs() - capMs)

        return EncodedFrame(
            frameID: fID,
            displayID: dispID,
            logicalBounds: logical,
            sourcePixelWidth: srcW,
            sourcePixelHeight: srcH,
            imageWidth: cgImage.width,
            imageHeight: cgImage.height,
            cropLogicalRect: effectiveCrop,
            capturedAtUptimeMs: capMs,
            ageMs: ageMs,
            encodeMs: (encodeMs * 100).rounded() / 100,
            byteCount: data.count,
            mimeType: mime,
            base64Data: data.base64EncodedString(),
            dirtyNormalizedRect: dirty
        )
    }
}

enum CaptureFailure: LocalizedError {
    case permissionDenied
    case noDisplayAvailable
    case noFrameYet
    case streamStartFailed(String)
    case encodeFailed(String)

    var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "Screen Recording permission is not granted. Enable it in System Settings -> Privacy & Security -> Screen & System Audio Recording for your host app/terminal, then retry."
        case .noDisplayAvailable:
            return "No shareable display found by ScreenCaptureKit."
        case .noFrameYet:
            return "ScreenCaptureKit stream started but no frame has been delivered yet."
        case .streamStartFailed(let msg):
            return "ScreenCaptureKit stream failed to start: \(msg)"
        case .encodeFailed(let msg):
            return "Image encoding failed: \(msg)"
        }
    }
}
