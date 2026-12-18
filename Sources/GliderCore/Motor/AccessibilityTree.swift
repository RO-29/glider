import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

public struct AXHitInfo: Sendable {
    public let appName: String
    public let bundleID: String
    public let pid: Int32
    public let windowTitle: String
    public let label: String
    public let role: String
    public let frame: CGRect?
    public let isSecure: Bool
}

public struct SecureFieldScanResult: Sendable {
    public let rects: [CGRect]
    public let coverageComplete: Bool
    public let failureReason: String?

    public var truncated: Bool { !coverageComplete }

    public init(rects: [CGRect], coverageComplete: Bool, failureReason: String? = nil) {
        self.rects = rects
        self.coverageComplete = coverageComplete
        self.failureReason = failureReason
    }
}

public struct AXWindowSnapshot: Sendable {
    public let snapshotId: String
    public let generation: UInt64
    public let pid: pid_t
    public let appName: String
    public let bundleID: String
    public let windowTitle: String
    public let windowFrame: CGRect?
    public let elements: [ElementRecord]
    public let secureFieldRects: [CGRect]
    public let privacyHidden: Bool

    public func compactSummary(redactSecrets: Bool) -> String {
        if privacyHidden {
            return "App: [HIDDEN_BY_PRIVACY_SHIELD]"
        }
        var lines: [String] = []
        let title = redactSecrets ? PrivacyShield.redactText(windowTitle) : windowTitle
        lines.append("Snapshot: \(snapshotId) | App: \(appName) (\(bundleID)) | Window: \"\(title)\"")
        for el in elements {
            lines.append("  " + el.compactLine(redactSecrets: redactSecrets))
        }
        return lines.joined(separator: "\n")
    }
}

private final class AXHandleBox: @unchecked Sendable {
    let snapshotId: String
    let generation: UInt64
    let pid: pid_t
    let appName: String
    let bundleID: String
    let windowTitle: String
    let elementsByIndex: [Int: AXUIElement]
    let recordsByIndex: [Int: ElementRecord]

    init(
        snapshotId: String,
        generation: UInt64,
        pid: pid_t,
        appName: String,
        bundleID: String,
        windowTitle: String,
        elementsByIndex: [Int: AXUIElement],
        recordsByIndex: [Int: ElementRecord]
    ) {
        self.snapshotId = snapshotId
        self.generation = generation
        self.pid = pid
        self.appName = appName
        self.bundleID = bundleID
        self.windowTitle = windowTitle
        self.elementsByIndex = elementsByIndex
        self.recordsByIndex = recordsByIndex
    }
}

public final class AccessibilityTree: @unchecked Sendable {
    public static let shared = AccessibilityTree()

    private let lock = NSLock()
    private var nextGenerationCounter: UInt64 = 0
    private var snapshotsById: [String: AXHandleBox] = [:]
    private var snapshotOrder: [String] = []
    private var latestSnapshotId: String = ""
    private var enhancedUIPIDs: [pid_t: TimeInterval] = [:]
    private static let maxStoredSnapshots = 8
    private static let defaultMessagingTimeoutSeconds: Float = 0.45

    private func createAppElement(_ pid: pid_t, timeout: Float = AccessibilityTree.defaultMessagingTimeoutSeconds) -> AXUIElement {
        let el = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(el, timeout)
        return el
    }

    private func createSystemWideElement(timeout: Float = AccessibilityTree.defaultMessagingTimeoutSeconds) -> AXUIElement {
        let sys = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(sys, timeout)
        return sys
    }

    private static let interactiveRoles: Set<String> = [
        "AXButton", "AXLink", "AXTextField", "AXTextArea", "AXSearchField",
        "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton",
        "AXMenuItem", "AXTab", "AXComboBox", "AXSlider", "AXDisclosureTriangle",
        "AXSwitch", "AXIncrementor", "AXToolbarButton", "AXSegmentedControl",
        "AXCell", "AXRow", "AXOutlineRow", "AXStaticText", "AXHeading", "AXImage"
    ]

    private static let nonSecureContainerLeafRoles: Set<String> = [
        "AXStaticText", "AXImage", "AXButton", "AXMenuItem", "AXCheckBox",
        "AXRadioButton", "AXSlider", "AXScrollBar", "AXSplitter",
        "AXDisclosureTriangle", "AXLink", "AXHeading", "AXValueIndicator"
    ]

    private init() {}

    public func isTrusted(prompt: Bool = false) -> Bool {
        if prompt {
            let key = "AXTrustedCheckOptionPrompt" as CFString
            let opts = [key: true] as CFDictionary
            return AXIsProcessTrustedWithOptions(opts)
        }
        return AXIsProcessTrusted()
    }

    public func currentGeneration() -> UInt64 {
        lock.withLock { nextGenerationCounter }
    }

    public func currentSnapshotId() -> String {
        lock.withLock { latestSnapshotId }
    }

    private func resolveBox(snapshotId: String?, expectedGeneration: UInt64?) -> AXHandleBox? {
        lock.withLock {
            let box: AXHandleBox?
            if let sid = snapshotId, !sid.isEmpty {
                box = snapshotsById[sid]
            } else {
                box = snapshotsById[latestSnapshotId]
            }
            guard let box else { return nil }
            if let exp = expectedGeneration, exp != 0, exp != box.generation {
                return nil
            }
            // Refresh LRU order on read so actively referenced snapshots stay pinned.
            if let idx = snapshotOrder.firstIndex(of: box.snapshotId), idx != snapshotOrder.count - 1 {
                snapshotOrder.remove(at: idx)
                snapshotOrder.append(box.snapshotId)
            }
            return box
        }
    }

    public func focusedTargetSignature(pid: pid_t) -> (windowTitle: String, elementRole: String, elementLabel: String) {
        guard pid > 0 else { return ("", "", "") }
        let appEl = createAppElement(pid)
        let winEl = copyElement(appEl, attr: kAXFocusedWindowAttribute) ?? copyElement(appEl, attr: kAXMainWindowAttribute)
        let winTitle = winEl.flatMap { copyString($0, attr: kAXTitleAttribute) } ?? ""
        let focused = copyElement(appEl, attr: kAXFocusedUIElementAttribute)
        let role = focused.flatMap { copyString($0, attr: kAXRoleAttribute) } ?? ""
        let label = focused.map {
            firstString(
                copyString($0, attr: kAXTitleAttribute),
                copyString($0, attr: kAXDescriptionAttribute),
                copyString($0, attr: kAXHelpAttribute)
            )
        } ?? ""
        return (winTitle, role, label)
    }

    public func isFocusedElementEditableText(pid: pid_t) -> Bool {
        guard pid > 0 else { return false }
        let appEl = createAppElement(pid)
        guard let focused = copyElement(appEl, attr: kAXFocusedUIElementAttribute) else { return false }
        if isSecureElement(focused) { return false }
        let role = copyString(focused, attr: kAXRoleAttribute) ?? ""
        let editableRoles: Set<String> = [
            "AXTextField", "AXTextArea", "AXSearchField", "AXComboBox"
        ]
        if editableRoles.contains(role) {
            return copyBool(focused, attr: kAXEnabledAttribute) != false
        }
        var settable: DarwinBoolean = false
        if AXUIElementIsAttributeSettable(focused, kAXValueAttribute as CFString, &settable) == .success, settable.boolValue {
            return role != "AXWindow" && role != "AXCheckBox" && role != "AXSlider"
        }
        return false
    }

    public func focusedElementValueSnapshot(pid: pid_t) -> (role: String, value: String?, charCount: Int?) {
        guard pid > 0 else { return ("", nil, nil) }
        let appEl = createAppElement(pid)
        guard let focused = copyElement(appEl, attr: kAXFocusedUIElementAttribute) else { return ("", nil, nil) }
        let role = copyString(focused, attr: kAXRoleAttribute) ?? ""
        if isSecureElement(focused) { return (role, nil, nil) }
        let val = copyString(focused, attr: kAXValueAttribute)
        var rawCount: CFTypeRef?
        let numChars: Int? = (AXUIElementCopyAttributeValue(focused, kAXNumberOfCharactersAttribute as CFString, &rawCount) == .success)
            ? (rawCount as? NSNumber)?.intValue
            : val?.count
        return (role, val, numChars)
    }

    public enum FieldSelectionCheck: Sendable, Equatable {
        case emptyField
        case coversWholeField
        case failed(String)
    }

    public func focusedElementToken(pid: pid_t) -> AXUIElement? {
        guard pid > 0 else { return nil }
        let appEl = createAppElement(pid)
        guard let focused = copyElement(appEl, attr: kAXFocusedUIElementAttribute), !isSecureElement(focused) else {
            return nil
        }
        return focused
    }

    /// Verify after Cmd+A that the same focused field is selected from offset 0 through its exact UTF-16 length.
    public func verifySelectionCoversWholeField(pid: pid_t, expectedElement: AXUIElement? = nil) -> FieldSelectionCheck {
        guard pid > 0 else { return .failed("Invalid target PID") }
        let appEl = createAppElement(pid)
        guard let focused = copyElement(appEl, attr: kAXFocusedUIElementAttribute), !isSecureElement(focused) else {
            return .failed("Focused text field became unavailable or secure")
        }
        if let expectedElement, !CFEqual(focused, expectedElement) {
            return .failed("Focus moved to a different control after Cmd+A")
        }
        guard let val = copyString(focused, attr: kAXValueAttribute) else {
            return .failed("Focused text field value is unavailable; refusing blind Delete")
        }
        let expectedLen = val.utf16.count
        if expectedLen == 0 {
            return .emptyField
        }
        var rangeRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(focused, kAXSelectedTextRangeAttribute as CFString, &rangeRef) == .success,
           let axVal = rangeRef, CFGetTypeID(axVal) == AXValueGetTypeID() {
            var range = CFRange(location: 0, length: 0)
            if AXValueGetValue(axVal as! AXValue, .cfRange, &range) {
                if range.location == 0 && range.length == expectedLen {
                    return .coversWholeField
                }
                return .failed("Selection range (\(range.location), \(range.length)) did not match full field length \(expectedLen)")
            }
        }
        if let selected = copyString(focused, attr: kAXSelectedTextAttribute),
           selected.utf16.count == expectedLen, selected == val {
            return .coversWholeField
        }
        return .failed("Could not verify full-field selection after Cmd+A")
    }

    public func focusElement(
        index: Int,
        snapshotId: String? = nil,
        expectedGeneration: UInt64? = nil
    ) -> (ok: Bool, detail: String) {
        guard let box = resolveBox(snapshotId: snapshotId, expectedGeneration: expectedGeneration),
              let el = box.elementsByIndex[index] else {
            return (false, "AX element #\(index) is stale or not found")
        }
        var livePid: pid_t = 0
        AXUIElementGetPid(el, &livePid)
        guard livePid == box.pid else {
            return (false, "AX element #\(index) owner process changed")
        }
        let err = AXUIElementSetAttributeValue(el, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        return (err == .success, err == .success ? "Focused AX #\(index)" : "AX focus failed (code \(err.rawValue))")
    }

    public func capturePrivateApp(
        bundleID: String,
        appName: String,
        maxElements: Int = 70,
        excludedApps: Set<String> = [],
        redactSecrets: Bool = true
    ) -> AXWindowSnapshot {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first(where: { !$0.isTerminated }) else {
            return AXWindowSnapshot(snapshotId: "", generation: currentGeneration(), pid: 0, appName: appName, bundleID: bundleID, windowTitle: "", windowFrame: nil, elements: [], secureFieldRects: [], privacyHidden: false)
        }
        return captureApplication(
            pid: app.processIdentifier,
            appName: app.localizedName ?? appName,
            bundleID: app.bundleIdentifier ?? bundleID,
            preferredWindowFrame: nil,
            maxElements: maxElements,
            excludedApps: excludedApps,
            redactSecrets: redactSecrets
        )
    }

    public func replaceFocusedElementValue(_ value: String, pid: pid_t) -> Bool {
        guard pid > 0 else { return false }
        let appEl = createAppElement(pid)
        guard let focused = copyElement(appEl, attr: kAXFocusedUIElementAttribute),
              !isSecureElement(focused) else {
            return false
        }
        var settable: DarwinBoolean = false
        guard AXUIElementIsAttributeSettable(focused, kAXValueAttribute as CFString, &settable) == .success,
              settable.boolValue else {
            return false
        }
        return AXUIElementSetAttributeValue(focused, kAXValueAttribute as CFString, value as CFTypeRef) == .success
    }

    public func insertTextAtFocusedElement(_ text: String, pid: pid_t) -> Bool {
        guard pid > 0 else { return false }
        let appEl = createAppElement(pid)
        guard let focused = copyElement(appEl, attr: kAXFocusedUIElementAttribute),
              !isSecureElement(focused) else {
            return false
        }
        var selSettable: DarwinBoolean = false
        if AXUIElementIsAttributeSettable(focused, kAXSelectedTextAttribute as CFString, &selSettable) == .success,
           selSettable.boolValue,
           AXUIElementSetAttributeValue(focused, kAXSelectedTextAttribute as CFString, text as CFTypeRef) == .success {
            return true
        }
        return false
    }

    public func cachedRecord(index: Int, snapshotId: String? = nil, expectedGeneration: UInt64? = nil) -> ElementRecord? {
        resolveBox(snapshotId: snapshotId, expectedGeneration: expectedGeneration)?.recordsByIndex[index]
    }

    public func liveVerifiedElementRecord(
        index: Int,
        snapshotId: String? = nil,
        expectedGeneration: UInt64? = nil
    ) -> ElementRecord? {
        guard let box = resolveBox(snapshotId: snapshotId, expectedGeneration: expectedGeneration),
              let rec = box.recordsByIndex[index],
              let el = box.elementsByIndex[index] else {
            return nil
        }
        var livePid: pid_t = 0
        AXUIElementGetPid(el, &livePid)
        guard livePid == box.pid, !isSecureElement(el) else { return nil }
        guard let liveFrame = copyFrame(el), liveFrame.width >= 2, liveFrame.height >= 2 else {
            return nil
        }
        let enabled = copyBool(el, attr: kAXEnabledAttribute) ?? rec.enabled
        return ElementRecord(
            index: rec.index,
            source: rec.source,
            role: rec.role,
            label: rec.label,
            value: rec.value,
            frame: RectBox(liveFrame),
            enabled: enabled,
            focused: rec.focused,
            secure: false,
            snapshotGeneration: rec.snapshotGeneration,
            ownerPid: box.pid
        )
    }

    public func verifyElementAtPoint(
        index: Int,
        snapshotId: String? = nil,
        expectedGeneration: UInt64? = nil,
        point: CGPoint
    ) -> Bool {
        guard let box = resolveBox(snapshotId: snapshotId, expectedGeneration: expectedGeneration),
              let targetEl = box.elementsByIndex[index] else {
            return false
        }
        var livePid: pid_t = 0
        AXUIElementGetPid(targetEl, &livePid)
        guard livePid == box.pid else { return false }
        if let liveFrame = copyFrame(targetEl), !liveFrame.insetBy(dx: -4, dy: -4).contains(point) {
            return false
        }
        let sys = createSystemWideElement()
        var hitOut: AXUIElement?
        if AXUIElementCopyElementAtPosition(sys, Float(point.x), Float(point.y), &hitOut) == .success,
           let hitEl = hitOut {
            var hitPid: pid_t = 0
            AXUIElementGetPid(hitEl, &hitPid)
            guard hitPid == box.pid else { return false }
            if CFEqual(hitEl, targetEl) { return true }
            // Accept hit on a child or parent control inside the same AX subtree (e.g. text inside button).
            var cursor: AXUIElement? = hitEl
            for _ in 0..<5 {
                guard let cur = cursor else { break }
                if CFEqual(cur, targetEl) { return true }
                cursor = copyElement(cur, attr: kAXParentAttribute)
            }
            var targetAnc: AXUIElement? = targetEl
            for _ in 0..<3 {
                guard let cur = targetAnc else { break }
                if CFEqual(cur, hitEl) { return true }
                targetAnc = copyElement(cur, attr: kAXParentAttribute)
            }
            return false
        }
        return windowOwnerAtPoint(point)?.pid == box.pid
    }

    public func elementTargetInfo(index: Int, snapshotId: String? = nil, expectedGeneration: UInt64? = nil) -> AXHitInfo? {
        guard let box = resolveBox(snapshotId: snapshotId, expectedGeneration: expectedGeneration),
              let el = box.elementsByIndex[index] else { return nil }
        var livePid: pid_t = 0
        AXUIElementGetPid(el, &livePid)
        guard livePid == box.pid else { return nil }
        let app = NSRunningApplication(processIdentifier: livePid)
        let role = copyString(el, attr: kAXRoleAttribute) ?? box.recordsByIndex[index]?.role ?? ""
        let secure = isSecureElement(el) || (box.recordsByIndex[index]?.secure == true)
        return AXHitInfo(
            appName: app?.localizedName ?? box.appName,
            bundleID: app?.bundleIdentifier ?? box.bundleID,
            pid: livePid,
            windowTitle: box.windowTitle,
            label: box.recordsByIndex[index]?.label ?? "",
            role: role,
            frame: copyFrame(el) ?? box.recordsByIndex[index]?.frame.cgRect,
            isSecure: secure
        )
    }

    /// Resolve top on-screen window owner under a CG global point when AX hit-test fails.
    public func windowOwnerAtPoint(_ globalPoint: CGPoint) -> AXHitInfo? {
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        for w in info {
            let layer = (w[kCGWindowLayer as String] as? Int) ?? 0
            if layer < 0 || layer > 50 { continue }
            guard let boundsDict = w[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: boundsDict),
                  rect.contains(globalPoint) else { continue }
            let pid = (w[kCGWindowOwnerPID as String] as? Int32) ?? 0
            guard pid > 0 else { continue }
            let app = NSRunningApplication(processIdentifier: pid)
            let appName = app?.localizedName ?? (w[kCGWindowOwnerName as String] as? String) ?? ""
            let bid = app?.bundleIdentifier ?? ""
            let title = (w[kCGWindowName as String] as? String) ?? ""
            return AXHitInfo(appName: appName, bundleID: bid, pid: pid, windowTitle: title, label: title, role: "Window", frame: rect, isSecure: false)
        }
        return nil
    }

    /// Collect AXSecureTextField rects across all visible non-excluded windows on the captured display.
    public func collectAllVisibleSecureFieldRects(
        in displayBounds: CGRect,
        excludedApps: Set<String>
    ) -> SecureFieldScanResult {
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return SecureFieldScanResult(rects: [], coverageComplete: false, failureReason: "CGWindowList unavailable")
        }
        var seenPids = Set<pid_t>()
        var rects: [CGRect] = []
        var incompleteReason: String?
        let axTrusted = isTrusted(prompt: false)

        for w in info {
            let layer = (w[kCGWindowLayer as String] as? Int) ?? 0
            if layer != 0 { continue }
            let alpha = (w[kCGWindowAlpha as String] as? Double) ?? 1.0
            if alpha <= 0.05 { continue }
            guard let boundsDict = w[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: boundsDict),
                  rect.width > 20, rect.height > 20,
                  rect.intersects(displayBounds) else { continue }
            let pid = (w[kCGWindowOwnerPID as String] as? Int32) ?? 0
            if pid <= 0 {
                incompleteReason = "Visible window missing owner PID"
                continue
            }
            if seenPids.contains(pid) { continue }
            let app = NSRunningApplication(processIdentifier: pid)
            let appName = app?.localizedName ?? (w[kCGWindowOwnerName as String] as? String) ?? ""
            let bid = app?.bundleIdentifier ?? ""
            if appName.isEmpty && bid.isEmpty {
                incompleteReason = "Visible window #\(pid) missing application identity"
                continue
            }
            if PrivacyShield.isProtectedSystemOrSelf(bundleID: bid) ||
               PrivacyShield.isAppExcluded(appName: appName, bundleID: bid, userExcluded: excludedApps) {
                continue
            }
            if !axTrusted {
                return SecureFieldScanResult(rects: [], coverageComplete: false, failureReason: "Accessibility untrusted for secure-field verification")
            }
            if seenPids.count >= 48 {
                incompleteReason = "Visible process count exceeded scan bound (48)"
                break
            }
            seenPids.insert(pid)
            let appEl = createAppElement(pid, timeout: 0.35)
            if let focused = copyElement(appEl, attr: kAXFocusedUIElementAttribute),
               isSecureElement(focused),
               let r = copyFrame(focused),
               r.intersects(displayBounds) {
                rects.append(r)
            }
            let wins = copyElementArray(appEl, attr: kAXWindowsAttribute)
            if wins.count > 32 {
                incompleteReason = "Window count exceeded scan bound for \(appName)"
            }
            for win in wins.prefix(32) {
                if let wf = copyFrame(win), !wf.intersects(displayBounds) { continue }
                var visited = 0
                let hitLimit = collectSecureFields(in: win, depth: 0, visited: &visited, maxVisited: 6000, bounds: displayBounds, out: &rects)
                if hitLimit {
                    incompleteReason = "Element traversal truncated in \(appName)"
                }
            }
        }
        return SecureFieldScanResult(rects: rects, coverageComplete: incompleteReason == nil, failureReason: incompleteReason)
    }

    @discardableResult
    private func collectSecureFields(
        in el: AXUIElement,
        depth: Int,
        visited: inout Int,
        maxVisited: Int,
        bounds: CGRect,
        out: inout [CGRect]
    ) -> Bool {
        if visited >= maxVisited { return true }
        if depth > 28 { return true }
        visited += 1
        let role = copyString(el, attr: kAXRoleAttribute) ?? ""
        let sub = copyString(el, attr: kAXSubroleAttribute) ?? ""
        if role == "AXSecureTextField" || sub == "AXSecureTextField" {
            if let f = copyFrame(el), f.width > 1, f.height > 1, f.intersects(bounds) {
                out.append(f)
            }
            return false
        }
        if Self.nonSecureContainerLeafRoles.contains(role) {
            return false
        }
        let children = copyElementArray(el, attr: kAXVisibleChildrenAttribute)
        let nextChildren = children.isEmpty ? copyElementArray(el, attr: kAXChildrenAttribute) : children
        var hitLimit = nextChildren.count > 300
        for child in nextChildren.prefix(300) {
            if visited >= maxVisited { return true }
            if collectSecureFields(in: child, depth: depth + 1, visited: &visited, maxVisited: maxVisited, bounds: bounds, out: &out) {
                hitLimit = true
            }
        }
        return hitLimit
    }

    /// Virtual CG global bounding box across all active displays so left/top monitors are never clipped.
    public static func virtualDesktopCGBounds() -> CGRect {
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        guard count > 0 else {
            return CGRect(x: -16_000, y: -16_000, width: 32_000, height: 32_000)
        }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetActiveDisplayList(count, &ids, &count)
        var unionRect = CGRect.null
        for id in ids.prefix(Int(count)) {
            unionRect = unionRect.union(CGDisplayBounds(id))
        }
        if unionRect.isNull {
            return CGRect(x: -16_000, y: -16_000, width: 32_000, height: 32_000)
        }
        return unionRect.insetBy(dx: -64, dy: -64)
    }

    public func captureFrontmost(
        maxElements: Int = 70,
        excludedApps: Set<String> = [],
        redactSecrets: Bool = true
    ) -> AXWindowSnapshot {
        guard let front = NSWorkspace.shared.frontmostApplication else {
            return AXWindowSnapshot(snapshotId: "", generation: currentGeneration(), pid: 0, appName: "", bundleID: "", windowTitle: "", windowFrame: nil, elements: [], secureFieldRects: [], privacyHidden: false)
        }
        return captureApplication(
            pid: front.processIdentifier,
            appName: front.localizedName ?? "",
            bundleID: front.bundleIdentifier ?? "",
            preferredWindowFrame: nil,
            maxElements: maxElements,
            excludedApps: excludedApps,
            redactSecrets: redactSecrets
        )
    }

    public func captureWindow(
        pid: pid_t,
        windowFrame: CGRect?,
        maxElements: Int = 70,
        excludedApps: Set<String> = [],
        redactSecrets: Bool = true
    ) -> AXWindowSnapshot {
        let app = NSRunningApplication(processIdentifier: pid)
        return captureApplication(
            pid: pid,
            appName: app?.localizedName ?? "",
            bundleID: app?.bundleIdentifier ?? "",
            preferredWindowFrame: windowFrame,
            maxElements: maxElements,
            excludedApps: excludedApps,
            redactSecrets: redactSecrets
        )
    }

    private func captureApplication(
        pid: pid_t,
        appName: String,
        bundleID: String,
        preferredWindowFrame: CGRect?,
        maxElements: Int,
        excludedApps: Set<String>,
        redactSecrets: Bool
    ) -> AXWindowSnapshot {
        if PrivacyShield.isAppExcluded(appName: appName, bundleID: bundleID, userExcluded: excludedApps) {
            let (gen, sid): (UInt64, String) = lock.withLock {
                nextGenerationCounter &+= 1
                let id = "snap_\(nextGenerationCounter)_\(UUID().uuidString.prefix(8))"
                latestSnapshotId = id
                return (nextGenerationCounter, id)
            }
            return AXWindowSnapshot(snapshotId: sid, generation: gen, pid: pid, appName: appName, bundleID: bundleID, windowTitle: "", windowFrame: nil, elements: [], secureFieldRects: [], privacyHidden: true)
        }

        let appEl = createAppElement(pid)
        let justEnabledEnhanced = enableEnhancedUIIfNeeded(pid: pid, appEl: appEl, bundleID: bundleID)
        if justEnabledEnhanced {
            usleep(120_000)
        }

        let windowEl: AXUIElement?
        if let targetFrame = preferredWindowFrame {
            let allWins = copyElementArray(appEl, attr: kAXWindowsAttribute)
            windowEl = bestMatchingWindow(in: allWins, targetTitle: nil, targetFrame: targetFrame)
                ?? copyElement(appEl, attr: kAXFocusedWindowAttribute)
                ?? copyElement(appEl, attr: kAXMainWindowAttribute)
                ?? allWins.first
        } else {
            windowEl = copyElement(appEl, attr: kAXFocusedWindowAttribute)
                ?? copyElement(appEl, attr: kAXMainWindowAttribute)
                ?? copyElementArray(appEl, attr: kAXWindowsAttribute).first
        }

        let rawTitle = windowEl.flatMap { copyString($0, attr: kAXTitleAttribute) } ?? ""
        let safeTitle = redactSecrets ? PrivacyShield.redactText(rawTitle) : rawTitle
        let windowFrame = windowEl.flatMap { copyFrame($0) }
        let desktopBounds = Self.virtualDesktopCGBounds()
        let (nextGen, snapId): (UInt64, String) = lock.withLock {
            nextGenerationCounter &+= 1
            return (nextGenerationCounter, "snap_\(nextGenerationCounter)_\(UUID().uuidString.prefix(8))")
        }

        var records: [ElementRecord] = []
        var handles: [Int: AXUIElement] = [:]
        var secureRects: [CGRect] = []
        var visited = 0
        let maxVisited = 650

        if let focused = copyElement(appEl, attr: kAXFocusedUIElementAttribute),
           isSecureElement(focused),
           let rect = copyFrame(focused) {
            secureRects.append(rect)
        }

        let bulkAttrs = [
            kAXRoleAttribute,
            kAXSubroleAttribute,
            kAXTitleAttribute,
            kAXDescriptionAttribute,
            kAXHelpAttribute,
            kAXValueAttribute,
            kAXPositionAttribute,
            kAXSizeAttribute,
            kAXEnabledAttribute,
            kAXFocusedAttribute
        ] as CFArray

        func walk(_ el: AXUIElement, depth: Int) {
            if depth > 14 || records.count >= maxElements || visited >= maxVisited { return }
            visited += 1

            let vals = copyMultiple(el, attrs: bulkAttrs, count: 10)
            let role = (vals[0] as? String) ?? ""
            let subrole = (vals[1] as? String) ?? ""
            let frame = extractFrame(pos: vals[6], size: vals[7])
            let isSecure = subrole == "AXSecureTextField" || role == "AXSecureTextField"

            if isSecure, let frame, frame.width > 1, frame.height > 1 {
                secureRects.append(frame)
            }

            if Self.interactiveRoles.contains(role),
               let frame,
               frame.width >= 6, frame.height >= 6,
               frame.intersects(desktopBounds) {
                var title = firstString(vals[2], vals[3], vals[4])
                if title.isEmpty && (role == "AXButton" || role == "AXTab" || role == "AXRadioButton" || role == "AXMenuButton" || role == "AXPopUpButton" || role == "AXLink") {
                    title = childStaticTextFallback(of: el)
                }
                let rawVal = isSecure ? nil : (vals[5] as? String)
                let cleanLabel = redactSecrets ? PrivacyShield.redactText(title) : title
                let cleanVal = rawVal.map { redactSecrets ? PrivacyShield.redactText($0) : $0 }

                let keepTextless = role == "AXTextField" || role == "AXTextArea" || role == "AXSearchField" || role == "AXSlider" || role == "AXCheckBox"
                if !cleanLabel.isEmpty || keepTextless {
                    let idx = records.count + 1
                    let enabled = (vals[8] as? Bool) ?? true
                    let focused = (vals[9] as? Bool) ?? false
                    let shortRole: String
                    if role == "AXRadioButton" && subrole == "AXTabButton" {
                        shortRole = "Tab"
                    } else {
                        shortRole = role.hasPrefix("AX") ? String(role.dropFirst(2)) : role
                    }
                    records.append(ElementRecord(
                        index: idx,
                        source: .ax,
                        role: shortRole,
                        label: cleanLabel.isEmpty ? shortRole : String(cleanLabel.prefix(80)),
                        value: cleanVal.map { String($0.prefix(60)) },
                        frame: RectBox(frame),
                        enabled: enabled,
                        focused: focused,
                        secure: isSecure,
                        snapshotGeneration: nextGen,
                        ownerPid: pid
                    ))
                    handles[idx] = el
                }
            }

            let children = copyElementArray(el, attr: kAXVisibleChildrenAttribute)
            let nextChildren = children.isEmpty ? copyElementArray(el, attr: kAXChildrenAttribute) : children
            for child in nextChildren.prefix(40) {
                if records.count >= maxElements || visited >= maxVisited { break }
                walk(child, depth: depth + 1)
            }
        }

        if let root = windowEl {
            walk(root, depth: 0)
        }

        let recordMap = Dictionary(uniqueKeysWithValues: records.map { ($0.index, $0) })
        let box = AXHandleBox(
            snapshotId: snapId,
            generation: nextGen,
            pid: pid,
            appName: appName,
            bundleID: bundleID,
            windowTitle: safeTitle,
            elementsByIndex: handles,
            recordsByIndex: recordMap
        )
        lock.withLock {
            snapshotsById[snapId] = box
            snapshotOrder.append(snapId)
            latestSnapshotId = snapId
            while snapshotOrder.count > Self.maxStoredSnapshots {
                let evicted = snapshotOrder.removeFirst()
                snapshotsById.removeValue(forKey: evicted)
            }
        }

        return AXWindowSnapshot(
            snapshotId: snapId,
            generation: nextGen,
            pid: pid,
            appName: appName,
            bundleID: bundleID,
            windowTitle: safeTitle,
            windowFrame: windowFrame,
            elements: records,
            secureFieldRects: secureRects,
            privacyHidden: false
        )
    }

    public func pressElement(
        index: Int,
        snapshotId: String? = nil,
        expectedGeneration: UInt64? = nil,
        expectedBundleID: String? = nil,
        backgroundOnly: Bool = false,
        speed: CursorSpeed = .fast
    ) -> (ok: Bool, targetChanged: Bool, point: CGPoint?, detail: String) {
        guard let box = resolveBox(snapshotId: snapshotId, expectedGeneration: expectedGeneration),
              let el = box.elementsByIndex[index] else {
            return (false, true, nil, "AX element #\(index) is stale or missing from snapshot")
        }
        var livePid: pid_t = 0
        AXUIElementGetPid(el, &livePid)
        guard livePid == box.pid else {
            return (false, true, nil, "AX element #\(index) owner process changed")
        }
        if let expBid = expectedBundleID, !expBid.isEmpty, expBid != box.bundleID {
            return (false, true, nil, "AX element #\(index) bundle mismatch (\(box.bundleID) != \(expBid))")
        }

        let rec = box.recordsByIndex[index]
        let pt = copyFrame(el).map { CGPoint(x: $0.midX, y: $0.midY) } ?? rec?.frame.center
        let err = AXUIElementPerformAction(el, kAXPressAction as CFString)
        if err == .success {
            return (true, false, pt, "Pressed AX #\(index) (\(rec?.label ?? ""))")
        }
        if backgroundOnly {
            return (false, false, pt, "AXPress failed for #\(index) (code \(err.rawValue))")
        }
        if let pt {
            let clicked = InputDriver.shared.click(at: pt, speed: speed)
            return (clicked, false, pt, clicked ? "Clicked AX #\(index) fallback at (\(Int(pt.x)),\(Int(pt.y)))" : "Click aborted")
        }
        return (false, false, nil, "AX #\(index) had no clickable frame")
    }

    public func setValue(
        index: Int,
        value: String,
        snapshotId: String? = nil,
        expectedGeneration: UInt64? = nil
    ) -> (ok: Bool, detail: String) {
        guard let box = resolveBox(snapshotId: snapshotId, expectedGeneration: expectedGeneration),
              let el = box.elementsByIndex[index] else {
            return (false, "AX element #\(index) is stale or not found")
        }
        var livePid: pid_t = 0
        AXUIElementGetPid(el, &livePid)
        guard livePid == box.pid else {
            return (false, "AX element #\(index) owner process changed")
        }
        if isSecureElement(el) || box.recordsByIndex[index]?.secure == true {
            return (false, "Blocked setting value on secure password field")
        }
        _ = AXUIElementSetAttributeValue(el, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        let err = AXUIElementSetAttributeValue(el, kAXValueAttribute as CFString, value as CFTypeRef)
        if err == .success {
            return (true, "Set value on AX #\(index)")
        }
        return (false, "AXSetValue failed (code \(err.rawValue))")
    }

    public func hitTest(at globalPoint: CGPoint) -> AXHitInfo? {
        let sys = createSystemWideElement()
        var out: AXUIElement?
        guard AXUIElementCopyElementAtPosition(sys, Float(globalPoint.x), Float(globalPoint.y), &out) == .success,
              let el = out else {
            return nil
        }
        var pid: pid_t = 0
        AXUIElementGetPid(el, &pid)
        let app = NSRunningApplication(processIdentifier: pid)
        let role = copyString(el, attr: kAXRoleAttribute) ?? ""
        let label = firstString(
            copyString(el, attr: kAXTitleAttribute),
            copyString(el, attr: kAXDescriptionAttribute),
            copyString(el, attr: kAXHelpAttribute)
        )
        let winTitle = copyElement(el, attr: kAXWindowAttribute)
            .flatMap { copyString($0, attr: kAXTitleAttribute) }
            ?? windowOwnerAtPoint(globalPoint)?.windowTitle
            ?? ""
        return AXHitInfo(
            appName: app?.localizedName ?? "",
            bundleID: app?.bundleIdentifier ?? "",
            pid: pid,
            windowTitle: winTitle,
            label: label,
            role: role,
            frame: copyFrame(el),
            isSecure: isSecureElement(el)
        )
    }

    public func backgroundPress(at globalPoint: CGPoint, expectedBundleID: String? = nil) -> (ok: Bool, targetChanged: Bool, detail: String) {
        let sys = createSystemWideElement()
        var out: AXUIElement?
        guard AXUIElementCopyElementAtPosition(sys, Float(globalPoint.x), Float(globalPoint.y), &out) == .success,
              let el = out else {
            return (false, false, "No AX element at (\(Int(globalPoint.x)),\(Int(globalPoint.y)))")
        }
        if let expBid = expectedBundleID, !expBid.isEmpty {
            var pid: pid_t = 0
            AXUIElementGetPid(el, &pid)
            let actualBid = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? ""
            if actualBid != expBid {
                return (false, true, "Target app changed before background AXPress")
            }
        }
        if AXUIElementPerformAction(el, kAXPressAction as CFString) == .success {
            return (true, false, "Background AXPress succeeded at (\(Int(globalPoint.x)),\(Int(globalPoint.y)))")
        }
        return (false, false, "Target does not support background AXPress")
    }

    @discardableResult
    public func activateFrontmostOnly(pid: pid_t) -> Bool {
        let appEl = createAppElement(pid)
        return AXUIElementSetAttributeValue(appEl, kAXFrontmostAttribute as CFString, kCFBooleanTrue) == .success
    }

    public func activateAndRaiseApp(pid: pid_t) -> (windowCount: Int, unminimizedAny: Bool, raised: Bool) {
        let appEl = createAppElement(pid)
        let frontErr = AXUIElementSetAttributeValue(appEl, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        var candidates: [AXUIElement] = []
        if let focusedWin = copyElement(appEl, attr: kAXFocusedWindowAttribute) {
            candidates.append(focusedWin)
        }
        if let mainWin = copyElement(appEl, attr: kAXMainWindowAttribute), !candidates.contains(where: { CFEqual($0, mainWin) }) {
            candidates.append(mainWin)
        }
        for w in copyElementArray(appEl, attr: kAXWindowsAttribute) where !candidates.contains(where: { CFEqual($0, w) }) {
            candidates.append(w)
        }
        let windows = candidates.filter { (copyString($0, attr: kAXRoleAttribute) ?? "AXWindow") == "AXWindow" }
        guard !windows.isEmpty else {
            return (0, false, frontErr == .success)
        }

        let nonMinimized = windows.filter { copyBool($0, attr: kAXMinimizedAttribute) != true }
        let target: AXUIElement
        var unminimizedAny = false
        if let firstVisible = nonMinimized.first {
            target = firstVisible
        } else {
            target = windows[0]
            unminimizedAny = AXUIElementSetAttributeValue(target, kAXMinimizedAttribute as CFString, kCFBooleanFalse) == .success
        }

        let mainErr = AXUIElementSetAttributeValue(target, kAXMainAttribute as CFString, kCFBooleanTrue)
        _ = AXUIElementSetAttributeValue(target, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        let raiseErr = AXUIElementPerformAction(target, kAXRaiseAction as CFString)
        _ = AXUIElementSetAttributeValue(appEl, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        return (windows.count, unminimizedAny, mainErr == .success || raiseErr == .success || frontErr == .success)
    }

    public func selectFirstWindowFromWindowMenu(pid: pid_t) -> Bool {
        let appEl = createAppElement(pid)
        var knownWindowTitles: Set<String> = []
        for w in copyElementArray(appEl, attr: kAXWindowsAttribute) {
            let t = (copyString(w, attr: kAXTitleAttribute) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if t.count >= 2 { knownWindowTitles.insert(t) }
        }
        if let cgAll = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] {
            for entry in cgAll {
                let owner = (entry[kCGWindowOwnerPID as String] as? Int32) ?? 0
                let layer = (entry[kCGWindowLayer as String] as? Int) ?? 0
                guard owner == pid, layer == 0 else { continue }
                let t = ((entry[kCGWindowName as String] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if t.count >= 2 { knownWindowTitles.insert(t) }
            }
        }
        // Without a verified window title, never guess menu items to avoid triggering arbitrary app commands.
        guard !knownWindowTitles.isEmpty,
              let menuBar = copyElement(appEl, attr: kAXMenuBarAttribute) else {
            return false
        }

        for barItem in copyElementArray(menuBar, attr: kAXChildrenAttribute) {
            guard let menu = copyElementArray(barItem, attr: kAXChildrenAttribute).first else { continue }
            for item in copyElementArray(menu, attr: kAXChildrenAttribute) {
                guard (copyString(item, attr: kAXRoleAttribute) ?? "") == "AXMenuItem",
                      copyBool(item, attr: kAXEnabledAttribute) != false,
                      copyElementArray(item, attr: kAXChildrenAttribute).isEmpty else {
                    continue
                }
                let rawTitle = (copyString(item, attr: kAXTitleAttribute) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !rawTitle.isEmpty else { continue }
                if knownWindowTitles.contains(where: { rawTitle.caseInsensitiveCompare($0) == .orderedSame }) {
                    return AXUIElementPerformAction(item, kAXPressAction as CFString) == .success
                }
            }
        }
        return false
    }

    public func raiseWindow(pid: pid_t, title: String, frame: CGRect) -> Bool {
        let appEl = createAppElement(pid)
        let windows = copyElementArray(appEl, attr: kAXWindowsAttribute)
        guard let target = bestMatchingWindow(in: windows, targetTitle: title.isEmpty ? nil : title, targetFrame: frame) else {
            return false
        }
        _ = AXUIElementSetAttributeValue(target, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        let mainErr = AXUIElementSetAttributeValue(target, kAXMainAttribute as CFString, kCFBooleanTrue)
        let raiseErr = AXUIElementPerformAction(target, kAXRaiseAction as CFString)
        return mainErr == .success || raiseErr == .success
    }

    public func invokeMenuItem(path: String, excludedApps: Set<String> = []) -> (ok: Bool, detail: String) {
        guard let front = NSWorkspace.shared.frontmostApplication else {
            return (false, "No frontmost application")
        }
        let appName = front.localizedName ?? ""
        let bundleID = front.bundleIdentifier ?? ""
        if PrivacyShield.isAppExcluded(appName: appName, bundleID: bundleID, userExcluded: excludedApps) {
            return (false, "Blocked menu access on Privacy Shield app")
        }

        let appEl = createAppElement(front.processIdentifier)
        guard let menuBar = copyElement(appEl, attr: kAXMenuBarAttribute) else {
            return (false, "App has no accessible menu bar")
        }

        let targetParts = path
            .split(separator: ">")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
        guard let leafTarget = targetParts.last else { return (false, "Empty menu path") }

        var matchedEl: AXUIElement?
        var matchedPath = ""

        func search(_ node: AXUIElement, trail: [String], depth: Int) {
            if depth > 6 || matchedEl != nil { return }
            let children = copyElementArray(node, attr: kAXChildrenAttribute)
            for child in children {
                let role = copyString(child, attr: kAXRoleAttribute) ?? ""
                let title = (copyString(child, attr: kAXTitleAttribute) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let nextTrail = title.isEmpty ? trail : (trail + [title])
                if role == "AXMenuItem" && !title.isEmpty {
                    let normTrail = nextTrail.map { $0.lowercased() }
                    let exactSuffix = targetParts.count <= normTrail.count
                        && Array(normTrail.suffix(targetParts.count)) == targetParts
                    if exactSuffix || title.lowercased() == leafTarget {
                        matchedEl = child
                        matchedPath = nextTrail.joined(separator: " > ")
                        return
                    }
                }
                search(child, trail: nextTrail, depth: depth + 1)
                if matchedEl != nil { return }
            }
        }

        search(menuBar, trail: [], depth: 0)
        guard let hit = matchedEl else {
            return (false, "Menu item '\(path)' not found in \(appName)")
        }
        let err = AXUIElementPerformAction(hit, kAXPressAction as CFString)
        if err == .success {
            return (true, "Invoked menu '\(matchedPath)'")
        }
        return (false, "Failed to invoke menu '\(matchedPath)' (code \(err.rawValue))")
    }

    /// Convert an AppKit bottom-left screen visibleFrame to AX/CG global top-left coordinates using primary screen height.
    public static func appKitVisibleFrameToAXRect(visibleFrame: CGRect, primaryScreenHeight: CGFloat) -> CGRect {
        CGRect(
            x: visibleFrame.origin.x,
            y: primaryScreenHeight - (visibleFrame.origin.y + visibleFrame.height),
            width: visibleFrame.width,
            height: visibleFrame.height
        )
    }

    public func tileFrontmostWindow(_ layout: WindowTile, excludedApps: Set<String> = []) -> (ok: Bool, detail: String) {
        guard let front = NSWorkspace.shared.frontmostApplication else {
            return (false, "No frontmost application")
        }
        if PrivacyShield.isAppExcluded(appName: front.localizedName ?? "", bundleID: front.bundleIdentifier ?? "", userExcluded: excludedApps) {
            return (false, "Blocked tiling Privacy Shield app")
        }
        let appEl = createAppElement(front.processIdentifier)
        guard let win = copyElement(appEl, attr: kAXFocusedWindowAttribute) ?? copyElement(appEl, attr: kAXMainWindowAttribute) else {
            return (false, "No focused window to tile")
        }
        if copyBool(win, attr: "AXFullScreen") == true {
            return (false, "Window is in macOS Full Screen; exit Full Screen before tiling")
        }

        let screens = NSScreen.screens
        guard let primary = screens.first ?? NSScreen.main else { return (false, "No active screen") }
        let primaryHeight = primary.frame.height

        // Pick the screen that actually contains the focused window's center.
        let winCenter = copyFrame(win).map { CGPoint(x: $0.midX, y: $0.midY) }
        let chosenScreen: NSScreen = {
            if let winCenter {
                for s in screens {
                    let cgFrame = Self.appKitVisibleFrameToAXRect(visibleFrame: s.frame, primaryScreenHeight: primaryHeight)
                    if cgFrame.contains(winCenter) { return s }
                }
            }
            return NSScreen.main ?? primary
        }()

        let area = Self.appKitVisibleFrameToAXRect(visibleFrame: chosenScreen.visibleFrame, primaryScreenHeight: primaryHeight)

        let target: CGRect
        switch layout {
        case .left:
            target = CGRect(x: area.minX, y: area.minY, width: area.width * 0.5, height: area.height)
        case .right:
            target = CGRect(x: area.minX + area.width * 0.5, y: area.minY, width: area.width * 0.5, height: area.height)
        case .top:
            target = CGRect(x: area.minX, y: area.minY, width: area.width, height: area.height * 0.5)
        case .bottom:
            target = CGRect(x: area.minX, y: area.minY + area.height * 0.5, width: area.width, height: area.height * 0.5)
        case .topLeft:
            target = CGRect(x: area.minX, y: area.minY, width: area.width * 0.5, height: area.height * 0.5)
        case .topRight:
            target = CGRect(x: area.minX + area.width * 0.5, y: area.minY, width: area.width * 0.5, height: area.height * 0.5)
        case .bottomLeft:
            target = CGRect(x: area.minX, y: area.minY + area.height * 0.5, width: area.width * 0.5, height: area.height * 0.5)
        case .bottomRight:
            target = CGRect(x: area.minX + area.width * 0.5, y: area.minY + area.height * 0.5, width: area.width * 0.5, height: area.height * 0.5)
        case .maximize:
            target = area
        case .center:
            let w = area.width * 0.72
            let h = area.height * 0.78
            target = CGRect(x: area.midX - w * 0.5, y: area.midY - h * 0.5, width: w, height: h)
        }

        var origin = target.origin
        var size = target.size
        guard let posVal = AXValueCreate(.cgPoint, &origin),
              let sizeVal = AXValueCreate(.cgSize, &size) else {
            return (false, "Failed to encode target window geometry")
        }
        let posErr = AXUIElementSetAttributeValue(win, kAXPositionAttribute as CFString, posVal)
        let sizeErr = AXUIElementSetAttributeValue(win, kAXSizeAttribute as CFString, sizeVal)
        if posErr != .success && sizeErr != .success {
            return (false, "Window rejected tile \(layout.rawValue) (pos=\(posErr.rawValue), size=\(sizeErr.rawValue))")
        }
        if posErr != .success || sizeErr != .success {
            return (false, "Window partially rejected tile \(layout.rawValue) (pos=\(posErr.rawValue), size=\(sizeErr.rawValue))")
        }
        return (true, "Tiled \(front.localizedName ?? "window") to \(layout.rawValue)")
    }

    private func bestMatchingWindow(in windows: [AXUIElement], targetTitle: String?, targetFrame: CGRect) -> AXUIElement? {
        var best: (win: AXUIElement, score: Double)?
        for w in windows {
            var score: Double = 0
            if let f = copyFrame(w) {
                let dOrigin = hypot(f.origin.x - targetFrame.origin.x, f.origin.y - targetFrame.origin.y)
                let dSize = hypot(f.width - targetFrame.width, f.height - targetFrame.height)
                score += max(0, 100.0 - Double(dOrigin + dSize) * 0.25)
            }
            if let targetTitle, !targetTitle.isEmpty,
               let actual = copyString(w, attr: kAXTitleAttribute),
               actual == targetTitle {
                score += 60
            }
            if best == nil || score > best!.score {
                best = (w, score)
            }
        }
        return best?.win
    }

    private func enableEnhancedUIIfNeeded(pid: pid_t, appEl: AXUIElement, bundleID: String) -> Bool {
        let low = bundleID.lowercased()
        let wantsEnhanced = low.contains("chrome") || low.contains("brave") || low.contains("arc")
            || low.contains("edge") || low.contains("electron") || low.contains("cursor")
            || low.contains("vscode") || low.contains("slack") || low.contains("discord")
            || low.contains("figma") || low.contains("notion")
        guard wantsEnhanced else { return false }
        let launchEpoch = NSRunningApplication(processIdentifier: pid)?.launchDate?.timeIntervalSince1970 ?? 0
        let firstTime = lock.withLock {
            if enhancedUIPIDs.count > 64 {
                enhancedUIPIDs = enhancedUIPIDs.filter { Darwin.kill($0.key, 0) == 0 }
            }
            if let recorded = enhancedUIPIDs[pid], abs(recorded - launchEpoch) < 0.5 {
                return false
            }
            enhancedUIPIDs[pid] = launchEpoch
            return true
        }
        _ = AXUIElementSetAttributeValue(appEl, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        return firstTime
    }

    private func childStaticTextFallback(of element: AXUIElement) -> String {
        let kids = copyElementArray(element, attr: kAXChildrenAttribute)
        for child in kids.prefix(4) {
            let s = firstString(
                copyString(child, attr: kAXTitleAttribute),
                copyString(child, attr: kAXValueAttribute),
                copyString(child, attr: kAXDescriptionAttribute)
            )
            if !s.isEmpty { return s }
        }
        return ""
    }

    private func isSecureElement(_ el: AXUIElement) -> Bool {
        let role = copyString(el, attr: kAXRoleAttribute) ?? ""
        let sub = copyString(el, attr: kAXSubroleAttribute) ?? ""
        return role == "AXSecureTextField" || sub == "AXSecureTextField"
    }

    private func copyMultiple(_ el: AXUIElement, attrs: CFArray, count: Int) -> [Any?] {
        var values: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(el, attrs, [], &values) == .success,
              let arr = values as? [Any] else {
            return Array(repeating: nil, count: count)
        }
        var result: [Any?] = []
        result.reserveCapacity(count)
        for idx in 0..<count {
            if idx < arr.count {
                let item = arr[idx]
                if CFGetTypeID(item as CFTypeRef) == AXValueGetTypeID() {
                    let axVal = item as! AXValue
                    if AXValueGetType(axVal) == .axError {
                        result.append(nil)
                    } else {
                        result.append(item)
                    }
                } else {
                    result.append(item)
                }
            } else {
                result.append(nil)
            }
        }
        return result
    }

    private func copyElement(_ el: AXUIElement, attr: String) -> AXUIElement? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &raw) == .success, let raw else { return nil }
        guard CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
        return (raw as! AXUIElement)
    }

    private func copyElementArray(_ el: AXUIElement, attr: String) -> [AXUIElement] {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &raw) == .success,
              let list = raw as? [AXUIElement] else {
            return []
        }
        return list
    }

    private func copyString(_ el: AXUIElement, attr: String) -> String? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &raw) == .success else { return nil }
        return raw as? String
    }

    private func copyBool(_ el: AXUIElement, attr: String) -> Bool? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &raw) == .success, let raw else { return nil }
        if CFGetTypeID(raw) == CFBooleanGetTypeID() {
            return CFBooleanGetValue((raw as! CFBoolean))
        }
        return (raw as? NSNumber)?.boolValue
    }

    private func copyFrame(_ el: AXUIElement) -> CGRect? {
        var pRaw: CFTypeRef?
        var sRaw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &pRaw) == .success,
              AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sRaw) == .success else {
            return nil
        }
        return extractFrame(pos: pRaw, size: sRaw)
    }

    private func extractFrame(pos: Any?, size: Any?) -> CGRect? {
        guard let pos, let size,
              CFGetTypeID(pos as CFTypeRef) == AXValueGetTypeID(),
              CFGetTypeID(size as CFTypeRef) == AXValueGetTypeID() else {
            return nil
        }
        var pt = CGPoint.zero
        var sz = CGSize.zero
        guard AXValueGetValue(pos as! AXValue, .cgPoint, &pt),
              AXValueGetValue(size as! AXValue, .cgSize, &sz) else {
            return nil
        }
        return CGRect(origin: pt, size: sz)
    }

    private func firstString(_ a: Any?, _ b: Any?, _ c: Any?) -> String {
        for item in [a, b, c] {
            if let s = item as? String {
                let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty { return t }
            }
        }
        return ""
    }
}
