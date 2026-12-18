import AppKit
import Foundation

@MainActor
public final class ActionJournal {
    public static let shared = ActionJournal()

    public enum Entry: Sendable, Equatable {
        case switchedFromApp(bundleID: String, appName: String)
        case openedURL(String)
        case typedText(
            charCount: Int,
            bundleID: String?,
            windowTitle: String? = nil,
            previousValue: String? = nil,
            expectedPostValue: String? = nil,
            usedClearFirst: Bool = false
        )
        case modifiedClipboard(previous: String?)
    }

    public struct Snapshot: Sendable, Equatable {
        public let label: String
        public let entries: [Entry]
        public let finishedAt: Date

        public init(label: String, entries: [Entry], finishedAt: Date = Date()) {
            self.label = label
            self.entries = entries
            self.finishedAt = finishedAt
        }
    }

    private var activeLabel: String?
    private var activeEntries: [Entry] = []
    public private(set) var lastCompleted: Snapshot?

    private init() {}

    public func beginBatch(label: String, priorBundleID: String?, priorAppName: String?) {
        activeLabel = label
        activeEntries = []
        if let bid = priorBundleID, !bid.isEmpty, !PrivacyShield.isProtectedSystemOrSelf(bundleID: bid) {
            activeEntries.append(.switchedFromApp(bundleID: bid, appName: priorAppName ?? ""))
        }
    }

    public func record(_ entry: Entry) {
        guard activeLabel != nil else { return }
        if case .switchedFromApp = entry,
           activeEntries.contains(where: { if case .switchedFromApp = $0 { return true }; return false }) {
            return
        }
        activeEntries.append(entry)
    }

    @discardableResult
    public func finishBatch() -> String? {
        defer {
            activeLabel = nil
            activeEntries = []
        }
        guard let label = activeLabel else { return nil }
        let hasMutation = activeEntries.contains { entry in
            if case .switchedFromApp = entry { return false }
            return true
        }
        guard hasMutation else { return nil }
        let snap = Snapshot(label: label, entries: activeEntries)
        lastCompleted = snap
        let summary = Self.summarize(entries: snap.entries)
        RuntimeState.shared.canUndo = true
        RuntimeState.shared.undoSummary = summary
        return summary
    }

    public func clear() {
        activeLabel = nil
        activeEntries = []
        lastCompleted = nil
        RuntimeState.shared.canUndo = false
        RuntimeState.shared.undoSummary = ""
    }

    public nonisolated static func summarize(entries: [Entry]) -> String {
        var parts: [String] = []
        let tabs = entries.filter { if case .openedURL = $0 { return true }; return false }.count
        let typed = entries.reduce(0) { acc, e in
            if case .typedText(let n, _, _, _, _, _) = e { return acc + n }
            return acc
        }
        let clip = entries.contains { if case .modifiedClipboard = $0 { return true }; return false }
        if tabs > 0 { parts.append("\(tabs) tab\(tabs == 1 ? "" : "s")") }
        if typed > 0 { parts.append("typed text") }
        if clip { parts.append("clipboard") }
        return parts.isEmpty ? "last batch" : parts.joined(separator: ", ")
    }

    public nonisolated static func planRewind(for entries: [Entry]) -> [String] {
        var steps: [String] = []
        var restoreApp: String?
        var restoredClip = false
        for entry in entries.reversed() {
            switch entry {
            case .openedURL(let url):
                steps.append("close_tab:\(url)")
            case .typedText(_, _, _, _, _, let usedClearFirst):
                if usedClearFirst {
                    steps.append("cmd_z")
                }
                steps.append("cmd_z")
            case .modifiedClipboard(let prev):
                if !restoredClip {
                    restoredClip = true
                    steps.append("restore_clipboard:\(prev ?? "")")
                }
            case .switchedFromApp(let bid, _):
                restoreApp = bid
            }
        }
        if let bid = restoreApp {
            steps.append("activate_app:\(bid)")
        }
        return steps
    }

    public func peekPlannedRewind() -> [String] {
        guard let snap = lastCompleted else { return [] }
        return Self.planRewind(for: snap.entries)
    }

    public func rewindLastBatch() async -> String {
        guard let snap = lastCompleted else { return "Nothing recent to undo." }

        let hwToken = HardwareGuard.shared.beginAgentActing()
        let undoStopEpoch = HardwareGuard.shared.currentStopEpoch
        defer { HardwareGuard.shared.endAgentActing(token: hwToken) }

        var undone: [String] = []
        var failed: [String] = []
        var remainingReversed: [Entry] = []
        var restoreBundle: String?
        var restoredClip = false

        for entry in snap.entries.reversed() {
            if HardwareGuard.shared.currentStopEpoch != undoStopEpoch || HardwareGuard.shared.isStopTriggered || HardwareGuard.shared.isTakeoverTriggered {
                failed.append("undo interrupted by stop or takeover")
                remainingReversed.append(entry)
                continue
            }
            switch entry {
            case .openedURL(let url):
                let res = await SystemActions.shared.closeBrowserTab(matchingURL: url)
                if res.ok {
                    undone.append("closed tab")
                } else {
                    failed.append("close tab (\(res.detail))")
                    remainingReversed.append(entry)
                }
            case .typedText(_, let bid, let origWindowTitle, let previousValue, let expectedPostValue, let usedClearFirst):
                HardwareGuard.shared.ensureStarted()
                guard HardwareGuard.shared.isTapActive else {
                    failed.append("revert typing (HardwareGuard event tap inactive)")
                    remainingReversed.append(entry)
                    continue
                }
                guard let expectedTitle = origWindowTitle, !expectedTitle.isEmpty else {
                    failed.append("revert typing (original window title unavailable for safe verification)")
                    remainingReversed.append(entry)
                    continue
                }
                if let bid, !bid.isEmpty, !PrivacyShield.isProtectedSystemOrSelf(bundleID: bid),
                   let app = NSRunningApplication.runningApplications(withBundleIdentifier: bid).first {
                    _ = await SystemActions.shared.activateRunningApp(app)
                    let activated = await waitForFrontmost(bundleID: bid, timeoutMs: 600)
                    guard activated else {
                        failed.append("revert typing (could not focus \(app.localizedName ?? bid))")
                        remainingReversed.append(entry)
                        continue
                    }
                    guard HardwareGuard.shared.isTapActive,
                          HardwareGuard.shared.currentStopEpoch == undoStopEpoch,
                          !HardwareGuard.shared.isStopTriggered,
                          !HardwareGuard.shared.isTakeoverTriggered else {
                        failed.append("revert typing (stopped or event tap inactive)")
                        remainingReversed.append(entry)
                        continue
                    }
                    let currentTitle = AccessibilityTree.shared.focusedTargetSignature(pid: app.processIdentifier).windowTitle
                    guard !currentTitle.isEmpty, currentTitle == expectedTitle else {
                        failed.append("revert typing (active window title could not be verified against '\(expectedTitle)')")
                        remainingReversed.append(entry)
                        continue
                    }

                    // Guard against undoing human edits made after the agent batch completed.
                    let currentSnap = AccessibilityTree.shared.focusedElementValueSnapshot(pid: app.processIdentifier)
                    if let expectedPost = expectedPostValue,
                       let liveVal = currentSnap.value,
                       liveVal != expectedPost {
                        failed.append("revert typing (field was edited after batch; skipped to preserve your changes)")
                        continue
                    }

                    if let prevVal = previousValue,
                       AccessibilityTree.shared.replaceFocusedElementValue(prevVal, pid: app.processIdentifier) {
                        undone.append("reverted typing")
                        continue
                    }

                    var sent = InputDriver.shared.pressHotkey(["cmd", "z"], bypassStopCheck: false)
                    try? await Task.sleep(nanoseconds: 50_000_000)
                    if sent && usedClearFirst {
                        sent = InputDriver.shared.pressHotkey(["cmd", "z"], bypassStopCheck: false)
                        try? await Task.sleep(nanoseconds: 50_000_000)
                    }
                    if sent {
                        undone.append("reverted typing")
                    } else {
                        failed.append("revert typing (key event failed or interrupted)")
                        remainingReversed.append(entry)
                    }
                } else {
                    failed.append("revert typing (target app unavailable)")
                    remainingReversed.append(entry)
                }
            case .modifiedClipboard(let prev):
                if !restoredClip {
                    restoredClip = true
                    if let prev {
                        let ok = SystemActions.shared.setClipboard(prev)
                        if ok { undone.append("restored clipboard") } else {
                            failed.append("restore clipboard")
                            remainingReversed.append(entry)
                        }
                    }
                }
            case .switchedFromApp(let bid, _):
                restoreBundle = bid
            }
        }

        if let bid = restoreBundle,
           let app = NSRunningApplication.runningApplications(withBundleIdentifier: bid).first {
            if await SystemActions.shared.activateRunningApp(app) {
                undone.append("restored \(app.localizedName ?? "previous app")")
            }
        }

        let remaining = Array(remainingReversed.reversed())
        if remaining.isEmpty {
            lastCompleted = nil
            RuntimeState.shared.canUndo = false
            RuntimeState.shared.undoSummary = ""
        } else {
            lastCompleted = Snapshot(label: snap.label, entries: remaining, finishedAt: snap.finishedAt)
            RuntimeState.shared.canUndo = true
            RuntimeState.shared.undoSummary = Self.summarize(entries: remaining)
        }

        if !failed.isEmpty && undone.isEmpty {
            return "Undo failed: " + failed.joined(separator: "; ") + "."
        }
        if !failed.isEmpty {
            return "Partially undid: " + Array(Set(undone)).sorted().joined(separator: ", ") + ". Failed: " + failed.joined(separator: "; ") + "."
        }
        return undone.isEmpty ? "Nothing reversible in last batch." : "Undid: " + Array(Set(undone)).sorted().joined(separator: ", ") + "."
    }

    private func waitForFrontmost(bundleID: String, timeoutMs: Int) async -> Bool {
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000.0)
        while Date() < deadline {
            if NSWorkspace.shared.frontmostApplication?.bundleIdentifier == bundleID {
                return true
            }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        return NSWorkspace.shared.frontmostApplication?.bundleIdentifier == bundleID
    }
}
