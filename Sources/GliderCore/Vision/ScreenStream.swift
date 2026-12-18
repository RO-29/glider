import AppKit
import CoreGraphics
import CoreImage
import CoreMedia
import Foundation
import ScreenCaptureKit

public struct RawScreenFrame: @unchecked Sendable {
    public let image: CGImage
    public let logicalBounds: CGRect
    public let displayID: CGDirectDisplayID
    public let capturedAt: Date
    public let hash: UInt64
    public let excludedApps: Set<String>
    public let filterExcludedPIDs: Set<pid_t>
    public let policyVersion: UInt64

    public init(
        image: CGImage,
        logicalBounds: CGRect,
        displayID: CGDirectDisplayID,
        capturedAt: Date,
        hash: UInt64,
        excludedApps: Set<String> = [],
        filterExcludedPIDs: Set<pid_t> = [],
        policyVersion: UInt64 = 0
    ) {
        self.image = image
        self.logicalBounds = logicalBounds
        self.displayID = displayID
        self.capturedAt = capturedAt
        self.hash = hash
        self.excludedApps = excludedApps
        self.filterExcludedPIDs = filterExcludedPIDs
        self.policyVersion = policyVersion
    }
}

private struct StreamInstanceMetadata: Sendable {
    let streamID: UUID
    let displayID: CGDirectDisplayID
    let logicalBounds: CGRect
    let excludedApps: Set<String>
    let filterExcludedPIDs: Set<pid_t>
    let policyVersion: UInt64
}

private final class StreamReceiver: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let metadata: StreamInstanceMetadata
    let onFrame: @Sendable (CVPixelBuffer, StreamInstanceMetadata) -> Void
    let onError: @Sendable (Error, UUID) -> Void

    init(
        metadata: StreamInstanceMetadata,
        onFrame: @escaping @Sendable (CVPixelBuffer, StreamInstanceMetadata) -> Void,
        onError: @escaping @Sendable (Error, UUID) -> Void
    ) {
        self.metadata = metadata
        self.onFrame = onFrame
        self.onError = onError
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen else { return }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
           let statusRaw = attachments.first?[.status] as? Int,
           let status = SCFrameStatus(rawValue: statusRaw),
           status != .complete {
            return
        }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        onFrame(pixelBuffer, metadata)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        onError(error, metadata.streamID)
    }
}

public enum ScreenStreamError: Error, LocalizedError, Sendable {
    case permissionDenied
    case displayNotFound
    case privateAppNotVisible(String)
    case captureFailed(String)

    public var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "Screen Recording permission is disabled for Glider. Enable it in System Settings > Privacy & Security > Screen Recording."
        case .displayNotFound:
            return "No active macOS display matched the requested target."
        case .privateAppNotVisible(let appName):
            return "Private mode: '\(appName)' has no visible window on screen. Glider will not capture the rest of your screen."
        case .captureFailed(let msg):
            return "Screen capture failed: \(msg)"
        }
    }
}

/// Persistent ScreenCaptureKit frame ring with policy-versioned Privacy Shield exclusion and dynamic FPS.
public final class ScreenStream: @unchecked Sendable {
    public static let shared = ScreenStream()

    private let lock = NSLock()
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private let frameQueue = DispatchQueue(label: "dev.rohit.Glider.scstream", qos: .userInitiated)

    private var stream: SCStream?
    private var receiver: StreamReceiver?
    private var activeStreamID: UUID?
    private var activeDisplayID: CGDirectDisplayID = CGMainDisplayID()
    private var activeBounds: CGRect = .zero
    private var activeScale: Double = 2.0
    private var highFPSCount: Int = 0
    private var excludedAppTokens: Set<String> = []
    private var activeFilterExcludedPIDs: Set<pid_t> = []
    private var policyVersion: UInt64 = 1
    private var latestFrame: RawScreenFrame?
    private var latestHashByDisplay: [CGDirectDisplayID: UInt64] = [:]
    private var frameGeneration: UInt64 = 0
    private var idleStopGeneration: UInt64 = 0

    private init() {}

    public func hasPermission() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    @discardableResult
    public func requestPermission() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    public func isStreaming() -> Bool {
        lock.withLock { stream != nil }
    }

    public static func displayScaleFactor(for displayID: CGDirectDisplayID) -> Double {
        let bounds = CGDisplayBounds(displayID)
        guard bounds.width > 0, let mode = CGDisplayCopyDisplayMode(displayID) else { return 1.0 }
        return max(1.0, min(3.0, Double(mode.pixelWidth) / Double(bounds.width)))
    }

    public func listDisplays() -> [DisplayRecord] {
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        guard count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetActiveDisplayList(count, &ids, &count)
        let mainID = CGMainDisplayID()
        return ids.prefix(Int(count)).map { id in
            let bounds = CGDisplayBounds(id)
            let scale = Self.displayScaleFactor(for: id)
            return DisplayRecord(displayId: id, frame: RectBox(bounds), scaleFactor: scale, isMain: id == mainID)
        }
    }

    public func hasOnScreenWindow(pid: pid_t) -> Bool {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let rawList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return false
        }
        let activeDisplayRects = listDisplays().map { $0.frame.cgRect }
        for item in rawList {
            let layer = (item[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            guard layer == 0 else { continue }
            guard let ownerPID = (item[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  ownerPID == pid else { continue }
            let alpha = (item[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0
            guard alpha > 0.05 else { continue }
            guard let boundsDict = item[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: boundsDict),
                  rect.width >= 44, rect.height >= 44 else {
                continue
            }
            // Reject Show-Desktop edge slivers (~14pt) and off-display helpers while allowing compact utility windows.
            if activeDisplayRects.isEmpty {
                return true
            }
            let intersectsSubstantially = activeDisplayRects.contains { disp in
                let inter = rect.intersection(disp)
                return !inter.isNull && inter.width >= 44 && inter.height >= 44
            }
            if intersectsSubstantially {
                return true
            }
        }
        return false
    }

    public func hasAnyNormalWindow(pid: pid_t) -> Bool {
        let options: CGWindowListOption = [.optionAll, .excludeDesktopElements]
        guard let rawList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return false
        }
        for item in rawList {
            let layer = (item[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            guard layer == 0 else { continue }
            guard let ownerPID = (item[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  ownerPID == pid else { continue }
            let alpha = (item[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0
            guard alpha > 0.05 else { continue }
            guard let boundsDict = item[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: boundsDict),
                  rect.width >= 44, rect.height >= 44 else {
                continue
            }
            return true
        }
        return false
    }

    public static func visibleExcludedPIDs(
        from rawWindowList: [[String: Any]]? = nil,
        excludedApps: Set<String>
    ) -> Set<pid_t> {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let list = rawWindowList ?? (CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]]) else {
            return []
        }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        var pids: Set<pid_t> = []
        for item in list {
            guard let pid = (item[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  pid > 0, pid != ownPID else { continue }
            let running = NSRunningApplication(processIdentifier: pid)
            let appName = running?.localizedName ?? ((item[kCGWindowOwnerName as String] as? String) ?? "")
            let bundleID = running?.bundleIdentifier ?? ((item["kCGWindowOwnerBundleID"] as? String) ?? "")
            if PrivacyShield.isAppExcluded(appName: appName, bundleID: bundleID, userExcluded: excludedApps) {
                pids.insert(pid)
            }
        }
        return pids
    }

    public func listWindows(excludedApps: Set<String> = []) -> [WindowRecord] {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let rawList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        var out: [WindowRecord] = []
        for item in rawList {
            let layer = (item[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            guard layer == 0 else { continue }
            let alpha = (item[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0
            guard alpha > 0.05 else { continue }
            guard let wid = (item[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  let pid = (item[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  let boundsDict = item[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: boundsDict),
                  rect.width >= 40, rect.height >= 40 else {
                continue
            }
            let appName = (item[kCGWindowOwnerName as String] as? String) ?? ""
            let title = (item[kCGWindowName as String] as? String) ?? ""
            let running = NSRunningApplication(processIdentifier: pid)
            let bundleID = running?.bundleIdentifier ?? ""
            if PrivacyShield.isAppExcluded(appName: appName, bundleID: bundleID, userExcluded: excludedApps) {
                continue
            }
            out.append(WindowRecord(
                windowId: wid,
                pid: pid,
                appName: appName,
                bundleId: bundleID,
                title: PrivacyShield.redactText(title),
                frame: RectBox(rect),
                isOnScreen: true,
                layer: layer
            ))
        }
        return out
    }

    public func currentHash(forDisplay displayID: CGDirectDisplayID? = nil) -> UInt64 {
        lock.withLock {
            if let displayID {
                return latestHashByDisplay[displayID] ?? 0
            }
            return latestFrame?.hash ?? 0
        }
    }

    public func displayID(containing point: CGPoint?) -> CGDirectDisplayID {
        if let point {
            for d in listDisplays() {
                if d.frame.cgRect.contains(point) { return d.displayId }
            }
        }
        return CGMainDisplayID()
    }

    public func currentGeneration() -> UInt64 {
        lock.withLock { frameGeneration }
    }

    public func invalidateCacheForPolicyChange(excludedApps: Set<String>) {
        lock.withLock {
            policyVersion &+= 1
            activeStreamID = nil
            excludedAppTokens = excludedApps
            latestFrame = nil
            latestHashByDisplay.removeAll()
        }
        OCREngine.shared.invalidateCache()
    }

    public func updateExcludedApps(_ excludedApps: Set<String>) async {
        let hadStream: Bool = lock.withLock {
            guard excludedAppTokens != excludedApps else { return false }
            policyVersion &+= 1
            activeStreamID = nil
            excludedAppTokens = excludedApps
            latestFrame = nil
            latestHashByDisplay.removeAll()
            return stream != nil
        }
        OCREngine.shared.invalidateCache()
        if hadStream {
            await stop()
            if hasPermission() {
                try? await start(excludedApps: excludedApps)
            }
        }
    }

    public func handleScreenParametersChanged(excludedApps: Set<String>) async {
        let wasRunning: Bool = lock.withLock {
            policyVersion &+= 1
            activeStreamID = nil
            latestFrame = nil
            latestHashByDisplay.removeAll()
            return stream != nil
        }
        OCREngine.shared.invalidateCache()
        if wasRunning {
            await stop()
            if hasPermission() {
                try? await start(excludedApps: excludedApps)
            }
        }
    }

    public func refreshExclusionFilterIfNeeded(excludedApps: Set<String>) async {
        let needsRestart: Bool = lock.withLock {
            guard stream != nil else { return false }
            let visibleExcl = Self.visibleExcludedPIDs(excludedApps: excludedApps)
            if !visibleExcl.isSubset(of: activeFilterExcludedPIDs) || excludedAppTokens != excludedApps {
                policyVersion &+= 1
                activeStreamID = nil
                latestFrame = nil
                return true
            }
            return false
        }
        if needsRestart {
            OCREngine.shared.invalidateCache()
            await stop()
            if hasPermission() {
                try? await start(excludedApps: excludedApps)
            }
        }
    }

    private func scheduleIdleStopIfNeeded() {
        let gen: UInt64? = lock.withLock {
            guard stream != nil, highFPSCount == 0 else { return nil }
            idleStopGeneration &+= 1
            return idleStopGeneration
        }
        guard let expectedGen = gen else { return }
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 20_000_000_000)
            guard let self else { return }
            let shouldStop: Bool = self.lock.withLock {
                self.stream != nil && self.highFPSCount == 0 && self.idleStopGeneration == expectedGen
            }
            if shouldStop {
                await self.stop()
            }
        }
    }

    public func start(excludedApps: Set<String>, preferredPoint: CGPoint? = nil) async throws {
        guard hasPermission() else { throw ScreenStreamError.permissionDenied }
        // Retire any previous stream before fetching content so old callbacks can never inherit new policy metadata.
        await stop()

        // Fetch all running apps (including menu-bar/windowless vault apps) so they are excluded before opening windows.
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let display = Self.pickDisplay(from: content.displays, near: preferredPoint) else {
            throw ScreenStreamError.displayNotFound
        }

        let scale = Self.displayScaleFactor(for: display.displayID)
        let built = Self.makeFilter(content: content, display: display, excludedApps: excludedApps)
        let isHigh = lock.withLock { highFPSCount > 0 }
        let config = Self.makeConfig(display: display, scale: scale, highFPS: isHigh)
        let streamID = UUID()

        let pVer: UInt64 = lock.withLock {
            self.policyVersion &+= 1
            self.activeDisplayID = display.displayID
            self.activeBounds = display.frame
            self.activeScale = scale
            self.excludedAppTokens = excludedApps
            self.activeFilterExcludedPIDs = built.excludedPIDs
            self.latestFrame = nil
            return self.policyVersion
        }
        let meta = StreamInstanceMetadata(
            streamID: streamID,
            displayID: display.displayID,
            logicalBounds: display.frame,
            excludedApps: excludedApps,
            filterExcludedPIDs: built.excludedPIDs,
            policyVersion: pVer
        )

        let rx = StreamReceiver(
            metadata: meta,
            onFrame: { [weak self] pb, metadata in
                self?.ingest(pixelBuffer: pb, metadata: metadata)
            },
            onError: { [weak self] _, failedID in
                Task { await self?.stopIfMatching(streamID: failedID) }
            }
        )
        let scStream = SCStream(filter: built.filter, configuration: config, delegate: rx)
        try scStream.addStreamOutput(rx, type: .screen, sampleHandlerQueue: frameQueue)

        lock.withLock {
            self.stream = scStream
            self.receiver = rx
            self.activeStreamID = streamID
        }
        do {
            try await scStream.startCapture()
            scheduleIdleStopIfNeeded()
        } catch {
            await stopIfMatching(streamID: streamID)
            throw error
        }
    }

    private func stopIfMatching(streamID: UUID) async {
        let current: SCStream? = lock.withLock {
            guard activeStreamID == streamID else { return nil }
            let s = stream
            stream = nil
            receiver = nil
            activeStreamID = nil
            latestFrame = nil
            return s
        }
        if let current {
            try? await current.stopCapture()
        }
    }

    public func stop() async {
        let current: SCStream? = lock.withLock {
            let s = stream
            stream = nil
            receiver = nil
            activeStreamID = nil
            latestFrame = nil
            return s
        }
        if let current {
            try? await current.stopCapture()
        }
    }

    public func pushHighFPS() async {
        let state: (needsUpdate: Bool, needsStart: Bool, excluded: Set<String>) = lock.withLock {
            highFPSCount += 1
            idleStopGeneration &+= 1
            return (highFPSCount == 1 && stream != nil, stream == nil, excludedAppTokens)
        }
        if state.needsStart && hasPermission() {
            let excl = state.excluded.isEmpty ? (await MainActor.run { RuntimeState.shared.config.excludedAppSet }) : state.excluded
            try? await start(excludedApps: excl)
        } else if state.needsUpdate {
            await reconfigureFPS()
        }
    }

    public func popHighFPS() async {
        let needsUpdate: Bool = lock.withLock {
            highFPSCount = max(0, highFPSCount - 1)
            return highFPSCount == 0 && stream != nil
        }
        if needsUpdate {
            await reconfigureFPS()
            scheduleIdleStopIfNeeded()
        }
    }

    private func reconfigureFPS() async {
        let snapshot: (SCStream?, CGRect, Double, Bool) = lock.withLock {
            (stream, activeBounds, activeScale, highFPSCount > 0)
        }
        guard let sc = snapshot.0, snapshot.1.width > 0 else { return }
        let cfg = SCStreamConfiguration()
        cfg.width = max(1, Int((snapshot.1.width * snapshot.2).rounded()))
        cfg.height = max(1, Int((snapshot.1.height * snapshot.2).rounded()))
        cfg.pixelFormat = kCVPixelFormatType_32BGRA
        cfg.showsCursor = false
        cfg.queueDepth = 3
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: snapshot.3 ? 15 : 2)
        try? await sc.updateConfiguration(cfg)
    }

    /// Return a policy-matching hot frame from SCStream or capture via SCScreenshotManager (supports Private Single-App isolation).
    public func captureLatest(
        excludedApps: Set<String>,
        windowID: UInt32? = nil,
        privateAppBundleID: String? = nil,
        requirePrivateApp: Bool = false,
        nearPoint: CGPoint? = nil,
        maxAgeSeconds: Double = 0.6
    ) async throws -> RawScreenFrame {
        guard hasPermission() else { throw ScreenStreamError.permissionDenied }

        // Private Single-App Mode: capture ONLY the chosen app's visible windows and never fall back to the whole display.
        if requirePrivateApp || privateAppBundleID != nil {
            let privBid = privateAppBundleID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !privBid.isEmpty else {
                throw ScreenStreamError.privateAppNotVisible("no app selected")
            }
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            guard let scApp = content.applications.first(where: { $0.bundleIdentifier.caseInsensitiveCompare(privBid) == .orderedSame }) else {
                throw ScreenStreamError.privateAppNotVisible(privBid)
            }
            let appWindows = content.windows.filter { win in
                win.owningApplication?.processID == scApp.processID && win.isOnScreen && win.frame.width >= 40 && win.frame.height >= 40
            }
            guard let primaryWin = appWindows.first else {
                throw ScreenStreamError.privateAppNotVisible(scApp.applicationName.isEmpty ? privBid : scApp.applicationName)
            }
            let winCenter = CGPoint(x: primaryWin.frame.midX, y: primaryWin.frame.midY)
            guard let display = Self.pickDisplay(from: content.displays, near: winCenter) else {
                throw ScreenStreamError.displayNotFound
            }
            let scale = Self.displayScaleFactor(for: display.displayID)
            let filter = SCContentFilter(display: display, including: [scApp], exceptingWindows: [])
            let cfg = Self.makeConfig(display: display, scale: scale, highFPS: false)
            let img = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
            let pVer = lock.withLock { policyVersion }
            return RawScreenFrame(
                image: img,
                logicalBounds: display.frame,
                displayID: display.displayID,
                capturedAt: Date(),
                hash: FrameDiff.dHash(img),
                excludedApps: excludedApps,
                filterExcludedPIDs: [],
                policyVersion: pVer
            )
        }

        // If exclusions changed, flush stale cache and reconfigure the live stream before capturing.
        let policyMismatch: Bool = lock.withLock {
            stream != nil && excludedAppTokens != excludedApps
        }
        if policyMismatch {
            await updateExcludedApps(excludedApps)
        }

        if windowID == nil {
            let targetDisplayID = displayID(containing: nearPoint)
            let visibleExcl = Self.visibleExcludedPIDs(excludedApps: excludedApps)
            var staleExcludedPID = false
            let cached: RawScreenFrame? = lock.withLock {
                guard let f = latestFrame,
                      f.displayID == targetDisplayID,
                      f.excludedApps == excludedApps,
                      f.policyVersion == policyVersion,
                      Date().timeIntervalSince(f.capturedAt) <= maxAgeSeconds else {
                    return nil
                }
                if !visibleExcl.isSubset(of: f.filterExcludedPIDs) {
                    staleExcludedPID = true
                    latestFrame = nil
                    return nil
                }
                if let pt = nearPoint, !f.logicalBounds.contains(pt) {
                    return nil
                }
                return f
            }
            if staleExcludedPID {
                await refreshExclusionFilterIfNeeded(excludedApps: excludedApps)
            } else if let cached {
                scheduleIdleStopIfNeeded()
                return cached
            }
        }

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)

        if let wid = windowID {
            guard let scWin = content.windows.first(where: { $0.windowID == wid }) else {
                throw ScreenStreamError.captureFailed("Window #\(wid) not found")
            }
            guard let owningApp = scWin.owningApplication else {
                throw ScreenStreamError.captureFailed("Target window has unknown application owner")
            }
            let ownerName = owningApp.applicationName
            let ownerBundle = owningApp.bundleIdentifier
            if PrivacyShield.isProtectedSystemOrSelf(bundleID: ownerBundle)
                || PrivacyShield.isAppExcluded(appName: ownerName, bundleID: ownerBundle, userExcluded: excludedApps) {
                throw ScreenStreamError.captureFailed("Target window belongs to Privacy Shield excluded app")
            }
            let winCenter = CGPoint(x: scWin.frame.midX, y: scWin.frame.midY)
            let targetDisplay = Self.pickDisplay(from: content.displays, near: winCenter)
            let winDisplayID = targetDisplay?.displayID ?? CGMainDisplayID()
            let scale = Self.displayScaleFactor(for: winDisplayID)

            let filter = SCContentFilter(desktopIndependentWindow: scWin)
            let cfg = SCStreamConfiguration()
            cfg.width = max(1, Int((scWin.frame.width * scale).rounded()))
            cfg.height = max(1, Int((scWin.frame.height * scale).rounded()))
            cfg.showsCursor = false
            let img = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
            let pVer = lock.withLock { policyVersion }
            return RawScreenFrame(
                image: img,
                logicalBounds: scWin.frame,
                displayID: winDisplayID,
                capturedAt: Date(),
                hash: FrameDiff.dHash(img),
                excludedApps: excludedApps,
                filterExcludedPIDs: [],
                policyVersion: pVer
            )
        }

        guard let display = Self.pickDisplay(from: content.displays, near: nearPoint) else {
            throw ScreenStreamError.displayNotFound
        }
        let scale = Self.displayScaleFactor(for: display.displayID)
        let built = Self.makeFilter(content: content, display: display, excludedApps: excludedApps)
        let cfg = Self.makeConfig(display: display, scale: scale, highFPS: false)
        let img = try await SCScreenshotManager.captureImage(contentFilter: built.filter, configuration: cfg)
        let pVer = lock.withLock { policyVersion }
        let hash = FrameDiff.dHash(img)
        let frame = RawScreenFrame(
            image: img,
            logicalBounds: display.frame,
            displayID: display.displayID,
            capturedAt: Date(),
            hash: hash,
            excludedApps: excludedApps,
            filterExcludedPIDs: built.excludedPIDs,
            policyVersion: pVer
        )
        lock.withLock {
            if excludedApps == excludedAppTokens || stream == nil {
                excludedAppTokens = excludedApps
                activeFilterExcludedPIDs = built.excludedPIDs
                latestFrame = frame
            }
            latestHashByDisplay[display.displayID] = hash
            frameGeneration &+= 1
        }
        return frame
    }

    /// Wait until perceptual frame hash on the target display diverges from baselineHash.
    public func waitForChange(
        from baselineHash: UInt64,
        excludedApps: Set<String>,
        nearPoint: CGPoint? = nil,
        timeoutMs: Int,
        pollMs: Int = 55
    ) async -> (changed: Bool, latestHash: UInt64) {
        let deadline = Date().addingTimeInterval(Double(max(100, timeoutMs)) / 1000.0)
        await pushHighFPS()
        defer { Task { await self.popHighFPS() } }

        var refHash = baselineHash
        if refHash == 0,
           let initial = try? await captureLatest(excludedApps: excludedApps, nearPoint: nearPoint, maxAgeSeconds: 0.12) {
            refHash = FrameDiff.dHash(initial.image, logicalBounds: initial.logicalBounds, focusPoint: nearPoint)
        }

        while Date() < deadline {
            if Task.isCancelled { break }
            if let f = try? await captureLatest(excludedApps: excludedApps, nearPoint: nearPoint, maxAgeSeconds: 0.12) {
                let candidateHash = nearPoint != nil
                    ? FrameDiff.dHash(f.image, logicalBounds: f.logicalBounds, focusPoint: nearPoint)
                    : f.hash
                if refHash != 0 && FrameDiff.hasMeaningfulChange(from: refHash, to: candidateHash, thresholdBits: 2) {
                    return (true, candidateHash)
                }
            }
            try? await Task.sleep(nanoseconds: UInt64(pollMs) * 1_000_000)
        }
        let targetDisp = displayID(containing: nearPoint)
        return (false, currentHash(forDisplay: targetDisp))
    }

    /// Wait until the UI on the target display stops animating for quietMs consecutive milliseconds.
    public func waitForSettle(
        excludedApps: Set<String>,
        nearPoint: CGPoint? = nil,
        timeoutMs: Int = 2500,
        quietMs: Int = 240,
        pollMs: Int = 70
    ) async -> (settled: Bool, changedFromStart: Bool, finalHash: UInt64) {
        let start = Date()
        let deadline = start.addingTimeInterval(Double(max(200, timeoutMs)) / 1000.0)
        await pushHighFPS()
        defer { Task { await self.popHighFPS() } }

        let initialHash: UInt64 = await {
            guard let initial = try? await captureLatest(excludedApps: excludedApps, nearPoint: nearPoint, maxAgeSeconds: 0.15) else {
                return 0
            }
            return FrameDiff.dHash(initial.image, logicalBounds: initial.logicalBounds, focusPoint: nearPoint)
        }()
        var lastHash = initialHash
        var stableSince = Date()
        var sawAnyChange = false

        while Date() < deadline {
            if Task.isCancelled { break }
            try? await Task.sleep(nanoseconds: UInt64(pollMs) * 1_000_000)
            guard let f = try? await captureLatest(excludedApps: excludedApps, nearPoint: nearPoint, maxAgeSeconds: 0.1) else { continue }
            let h = FrameDiff.dHash(f.image, logicalBounds: f.logicalBounds, focusPoint: nearPoint)
            if FrameDiff.hasMeaningfulChange(from: lastHash, to: h, thresholdBits: 2) {
                sawAnyChange = true
                lastHash = h
                stableSince = Date()
            } else if Date().timeIntervalSince(stableSince) * 1000.0 >= Double(quietMs) {
                return (true, sawAnyChange || FrameDiff.hasMeaningfulChange(from: initialHash, to: h), h)
            }
        }
        return (false, sawAnyChange, lastHash)
    }

    private func ingest(pixelBuffer: CVPixelBuffer, metadata: StreamInstanceMetadata) {
        // Reject callbacks from retired streams before allocating a CGImage.
        let isActive: Bool = lock.withLock {
            activeStreamID == metadata.streamID && policyVersion == metadata.policyVersion
        }
        guard isActive else { return }

        let ci = CIImage(cvPixelBuffer: pixelBuffer)
        let extent = ci.extent
        guard extent.width > 0, extent.height > 0,
              let cg = ciContext.createCGImage(ci, from: extent) else {
            return
        }
        ingestImage(cg, metadata: metadata)
    }

    @discardableResult
    internal func ingestImageForTesting(
        _ cg: CGImage,
        streamID: UUID,
        displayID: CGDirectDisplayID,
        logicalBounds: CGRect,
        excludedApps: Set<String>,
        filterExcludedPIDs: Set<pid_t> = [],
        policyVersion: UInt64
    ) -> Bool {
        let meta = StreamInstanceMetadata(
            streamID: streamID,
            displayID: displayID,
            logicalBounds: logicalBounds,
            excludedApps: excludedApps,
            filterExcludedPIDs: filterExcludedPIDs,
            policyVersion: policyVersion
        )
        return ingestImage(cg, metadata: meta)
    }

    internal func registerActiveStreamForTesting(
        streamID: UUID,
        excludedApps: Set<String>,
        filterExcludedPIDs: Set<pid_t> = []
    ) -> UInt64 {
        lock.withLock {
            policyVersion &+= 1
            activeStreamID = streamID
            excludedAppTokens = excludedApps
            activeFilterExcludedPIDs = filterExcludedPIDs
            latestFrame = nil
            return policyVersion
        }
    }

    internal func cachedFrameForTesting() -> RawScreenFrame? {
        lock.withLock { latestFrame }
    }

    @discardableResult
    private func ingestImage(_ cg: CGImage, metadata: StreamInstanceMetadata) -> Bool {
        let hash = FrameDiff.dHash(cg)
        let frame = RawScreenFrame(
            image: cg,
            logicalBounds: metadata.logicalBounds,
            displayID: metadata.displayID,
            capturedAt: Date(),
            hash: hash,
            excludedApps: metadata.excludedApps,
            filterExcludedPIDs: metadata.filterExcludedPIDs,
            policyVersion: metadata.policyVersion
        )
        return lock.withLock {
            guard activeStreamID == metadata.streamID,
                  policyVersion == metadata.policyVersion,
                  excludedAppTokens == metadata.excludedApps else {
                return false
            }
            latestFrame = frame
            latestHashByDisplay[metadata.displayID] = hash
            frameGeneration &+= 1
            return true
        }
    }

    private static func pickDisplay(from displays: [SCDisplay], near point: CGPoint?) -> SCDisplay? {
        if let pt = point, let hit = displays.first(where: { $0.frame.contains(pt) }) {
            return hit
        }
        let mainID = CGMainDisplayID()
        return displays.first(where: { $0.displayID == mainID }) ?? displays.first
    }

    private static func makeFilter(
        content: SCShareableContent,
        display: SCDisplay,
        excludedApps: Set<String>
    ) -> (filter: SCContentFilter, excludedPIDs: Set<pid_t>) {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let excluded = content.applications.filter { app in
            if app.processID == ownPID { return true }
            return PrivacyShield.isAppExcluded(
                appName: app.applicationName,
                bundleID: app.bundleIdentifier,
                userExcluded: excludedApps
            )
        }
        let pids = Set(excluded.map { pid_t($0.processID) })
        return (SCContentFilter(display: display, excludingApplications: excluded, exceptingWindows: []), pids)
    }

    private static func makeConfig(display: SCDisplay, scale: Double, highFPS: Bool) -> SCStreamConfiguration {
        let cfg = SCStreamConfiguration()
        cfg.width = max(1, Int((display.frame.width * scale).rounded()))
        cfg.height = max(1, Int((display.frame.height * scale).rounded()))
        cfg.pixelFormat = kCVPixelFormatType_32BGRA
        cfg.showsCursor = false
        cfg.queueDepth = 3
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: highFPS ? 15 : 2)
        return cfg
    }
}
