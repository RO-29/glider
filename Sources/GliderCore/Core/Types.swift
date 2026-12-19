import CoreGraphics
import Foundation

public enum CursorSpeed: String, Codable, CaseIterable, Sendable {
    case instant
    case fast
    case smooth
    case teaching

    public var maxGlideMs: Int {
        switch self {
        case .instant: return 0
        case .fast: return 28
        case .smooth: return 75
        case .teaching: return 165
        }
    }

    public var displayName: String {
        switch self {
        case .instant: return "Instant"
        case .fast: return "Fast"
        case .smooth: return "Smooth"
        case .teaching: return "Teaching"
        }
    }
}

public enum ExecutionMode: String, Codable, CaseIterable, Sendable {
    case dryRun = "dry-run"
    case background
    case drive
    case guide

    public var displayName: String {
        switch self {
        case .dryRun: return "Dry-run"
        case .background: return "Background"
        case .drive: return "Drive"
        case .guide: return "Guide"
        }
    }

    public var shortDescription: String {
        switch self {
        case .dryRun: return "Plans and highlights targets; posts zero input."
        case .background: return "Acts inside target app via Accessibility; pointer stays put."
        case .drive: return "Uses real mouse and keyboard; your input takes over."
        case .guide: return "Explains and draws on screen; refuses all acting commands."
        }
    }

    public var shortSummary: String { shortDescription }

    public static func parse(_ raw: String) -> ExecutionMode? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "dry-run", "dry_run", "dryrun": return .dryRun
        case "background": return .background
        case "drive": return .drive
        case "guide": return .guide
        default: return nil
        }
    }

    public var symbolName: String {
        switch self {
        case .dryRun: return "eye"
        case .background: return "rectangle.on.rectangle"
        case .drive: return "cursorarrow.motionlines"
        case .guide: return "pencil.and.outline"
        }
    }
}

public enum BrainMode: String, Codable, CaseIterable, Sendable {
    case demo
    case claudeCode
    case chatgptPlan
    case anthropic
    case openai
    case gemini
    case openrouter
    case deepseek
    case ollama
    case customOpenAI

    public var displayName: String {
        switch self {
        case .demo: return "Demo (Offline, No Key)"
        case .claudeCode: return "Claude Code (Local CLI)"
        case .chatgptPlan: return "ChatGPT Plan (Codex CLI)"
        case .anthropic: return "Anthropic (Direct API)"
        case .openai: return "OpenAI (Direct API)"
        case .gemini: return "Google Gemini (Direct API)"
        case .openrouter: return "OpenRouter (Any Model)"
        case .deepseek: return "DeepSeek (Direct API)"
        case .ollama: return "Local Model (Ollama)"
        case .customOpenAI: return "Custom OpenAI-Compatible"
        }
    }

    public var isLocalOrOffline: Bool {
        switch self {
        case .demo, .ollama:
            return true
        case .claudeCode, .chatgptPlan, .anthropic, .openai, .gemini, .openrouter, .deepseek, .customOpenAI:
            return false
        }
    }
}

public enum DecisionBackend: String, Codable, CaseIterable, Sendable {
    case local
    case openai
    case gemini
    case anthropic
    case openrouter
    case ollama

    public var displayName: String {
        switch self {
        case .local: return "Local Heuristics (Offline)"
        case .openai: return "OpenAI Decisions"
        case .gemini: return "Gemini Decisions"
        case .anthropic: return "Anthropic Structured"
        case .openrouter: return "OpenRouter Structured"
        case .ollama: return "Local Ollama Structured"
        }
    }
}

public enum SpeechBackend: String, Codable, CaseIterable, Sendable {
    case parakeetLocal = "parakeet-local"
    case appleOnDevice
    case whisperLocal
    case openaiSTT
    case geminiSTT
    case deepseekSTT

    public var displayName: String {
        switch self {
        case .parakeetLocal: return "Parakeet TDT v3 (On-Device)"
        case .appleOnDevice: return "Apple On-Device Speech"
        case .whisperLocal: return "Local Whisper Server (127.0.0.1)"
        case .openaiSTT: return "OpenAI Transcribe"
        case .geminiSTT: return "Google Gemini Audio"
        case .deepseekSTT: return "DeepSeek ASR (Unsupported)"
        }
    }

    public static var selectableCases: [SpeechBackend] {
        [.parakeetLocal, .appleOnDevice, .whisperLocal, .openaiSTT, .geminiSTT]
    }

    public var staysOnMac: Bool {
        self == .parakeetLocal || self == .appleOnDevice || self == .whisperLocal
    }
}

public enum LiveProvider: String, Codable, CaseIterable, Sendable {
    case geminiLive = "gemini-live"
    case geminiLiveDuplex = "gemini-live-duplex"
    case openaiRealtime = "openai-realtime"
    case demo = "demo"

    public var displayName: String {
        switch self {
        case .geminiLive: return "Gemini Live"
        case .geminiLiveDuplex: return "Gemini Live Full-Duplex (Barge-In)"
        case .openaiRealtime: return "OpenAI Realtime"
        case .demo: return "Demo Live (Offline)"
        }
    }
}

public enum PointerTolerance: String, Codable, CaseIterable, Sendable {
    case standard
    case assistive

    public var displayName: String {
        switch self {
        case .standard: return "Standard (Mouse / Trackpad)"
        case .assistive: return "Assistive (Head Pointer / Gamepad)"
        }
    }

    public var takeoverDistancePoints: CGFloat {
        switch self {
        case .standard: return 20.0
        case .assistive: return 76.0
        }
    }

    public var driftAccumulationThreshold: CGFloat {
        switch self {
        case .standard: return 30.0
        case .assistive: return 120.0
        }
    }

    public var driftMinimumSample: CGFloat {
        switch self {
        case .standard: return 3.0
        case .assistive: return 10.0
        }
    }
}

public enum PrivacyCaptureScope: String, Codable, CaseIterable, Sendable {
    case wholeScreen = "whole_screen"
    case privateSingleApp = "private_single_app"

    public var displayName: String {
        switch self {
        case .wholeScreen: return "Whole Screen (with Vault Exclusion)"
        case .privateSingleApp: return "Private Mode (One App Only)"
        }
    }
}

public enum HUDPhase: String, Sendable, Equatable {
    case idle
    case listening
    case thinking
    case acting
    case confirming
    case complete
    case userControl
    case error
}

public enum AgentCursorAction: Sendable, Equatable {
    case idle
    case move
    case click(label: String?)
    case doubleClick(label: String?)
    case rightClick(label: String?)
    case type
    case key(shortcut: String)
    case scroll(direction: String)
    case drag
}

public struct AgentCursorChipPlacement: Sendable, Equatable {
    public let offset: CGPoint
    public let flippedLeft: Bool
    public let flippedAbove: Bool

    public init(offset: CGPoint, flippedLeft: Bool, flippedAbove: Bool) {
        self.offset = offset
        self.flippedLeft = flippedLeft
        self.flippedAbove = flippedAbove
    }
}

public enum AgentCursorState {
    // Produce a short safe action chip label; typed text is never included.
    public static func sanitizedChipLabel(for action: AgentCursorAction) -> String? {
        switch action {
        case .idle, .move:
            return nil
        case .click(let label):
            if let clean = cleanShortTarget(label) { return "Clicking \(clean)" }
            return "Clicking"
        case .doubleClick(let label):
            if let clean = cleanShortTarget(label) { return "Double-clicking \(clean)" }
            return "Double-clicking"
        case .rightClick(let label):
            if let clean = cleanShortTarget(label) { return "Right-clicking \(clean)" }
            return "Right-clicking"
        case .type:
            return "Typing"
        case .key(let shortcut):
            let formatted = formatShortcutForChip(shortcut)
            return formatted.isEmpty ? "Pressing key" : "Pressing \(formatted)"
        case .scroll(let direction):
            let dir = direction.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            switch dir {
            case "up", "down", "left", "right":
                return "Scrolling \(dir)"
            default:
                return "Scrolling"
            }
        case .drag:
            return "Dragging"
        }
    }

    public static func chipPlacement(
        cursorPoint: CGPoint,
        chipSize: CGSize,
        screenBounds: CGRect,
        gap: CGFloat = 14
    ) -> AgentCursorChipPlacement {
        let rightEdge = cursorPoint.x + gap + chipSize.width
        let flippedLeft = rightEdge > screenBounds.maxX - 12
        let bottomEdge = cursorPoint.y + gap + chipSize.height
        let flippedAbove = bottomEdge > screenBounds.maxY - 12
        let dx: CGFloat = flippedLeft ? -(gap + chipSize.width) : gap
        let dy: CGFloat = flippedAbove ? -(gap + chipSize.height) : gap
        return AgentCursorChipPlacement(
            offset: CGPoint(x: dx, y: dy),
            flippedLeft: flippedLeft,
            flippedAbove: flippedAbove
        )
    }

    private static func cleanShortTarget(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let singleLine = raw
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !singleLine.isEmpty, !PrivacyShield.containsSecret(singleLine) else { return nil }
        let redacted = PrivacyShield.redactText(singleLine)
        if redacted.contains("[REDACTED") { return nil }
        return redacted.count > 22 ? String(redacted.prefix(21)) + "..." : redacted
    }

    private static func formatShortcutForChip(_ raw: String) -> String {
        let tokens = raw
            .split(whereSeparator: { $0 == "+" || $0 == " " })
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
        guard !tokens.isEmpty else { return "" }
        var out = ""
        for tok in tokens {
            switch tok {
            case "cmd", "command", "meta", "super": out += "⌘"
            case "ctrl", "control": out += "⌃"
            case "opt", "option", "alt": out += "⌥"
            case "shift": out += "⇧"
            case "return", "enter": out += "↩"
            case "escape", "esc": out += "⎋"
            case "tab": out += "⇥"
            case "space": out += "Space"
            case "delete", "backspace": out += "⌫"
            default: out += tok.count == 1 ? tok.uppercased() : tok.capitalized
            }
        }
        return out
    }
}

public enum StepTimelineStatus: String, Sendable, Equatable {
    case pending
    case running
    case done
    case failed
}

public struct StepTimelineItem: Sendable, Equatable, Identifiable {
    public let id: String
    public var label: String
    public var status: StepTimelineStatus
    public var durationMs: Int?

    public init(
        id: String = UUID().uuidString,
        label: String,
        status: StepTimelineStatus = .pending,
        durationMs: Int? = nil
    ) {
        self.id = id
        self.label = label
        self.status = status
        self.durationMs = durationMs
    }
}

public enum BlockerRecoveryAction: Sendable, Equatable, Identifiable {
    case retry
    case switchToGuide
    case openSettings(tab: String)
    case openSystemPrivacy(pane: String)
    case cancel

    public var id: String {
        switch self {
        case .retry: return "retry"
        case .switchToGuide: return "switch_to_guide"
        case .openSettings(let tab): return "open_settings_\(tab)"
        case .openSystemPrivacy(let pane): return "open_privacy_\(pane)"
        case .cancel: return "cancel"
        }
    }

    public var title: String {
        switch self {
        case .retry: return "Retry"
        case .switchToGuide: return "Switch to Guide"
        case .openSettings: return "Open Settings"
        case .openSystemPrivacy: return "Open Privacy"
        case .cancel: return "Dismiss"
        }
    }
}

public struct BlockerCardState: Sendable, Equatable, Identifiable {
    public let id: String
    public let title: String
    public let reason: String
    public let actions: [BlockerRecoveryAction]
    public let failedPrompt: String?

    public init(
        id: String = UUID().uuidString,
        title: String,
        reason: String,
        actions: [BlockerRecoveryAction],
        failedPrompt: String? = nil
    ) {
        self.id = id
        self.title = title
        self.reason = reason
        self.actions = actions
        self.failedPrompt = failedPrompt
    }
}

public struct AttachedImageDraft: Sendable, Equatable {
    public let id: String
    public let jpegData: Data
    public let label: String
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let isScreenPen: Bool

    public init(
        id: String = UUID().uuidString,
        jpegData: Data,
        label: String,
        pixelWidth: Int,
        pixelHeight: Int,
        isScreenPen: Bool = false
    ) {
        self.id = id
        self.jpegData = jpegData
        self.label = label
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.isScreenPen = isScreenPen
    }
}

public struct ScreenPenStroke: Sendable, Equatable, Identifiable {
    public let id: String
    public var points: [CGPoint]
    public let colorHex: String
    public let lineWidth: CGFloat

    public init(
        id: String = UUID().uuidString,
        points: [CGPoint],
        colorHex: String = "#38BDF8",
        lineWidth: CGFloat = 4.0
    ) {
        self.id = id
        self.points = points
        self.colorHex = colorHex
        self.lineWidth = lineWidth
    }
}

public enum WindowTile: String, Codable, CaseIterable, Sendable {
    case left
    case right
    case top
    case bottom
    case topLeft
    case topRight
    case bottomLeft
    case bottomRight
    case maximize
    case center
}

public enum GroundingTier: String, Codable, Sendable {
    case ax
    case ocr
    case som
    case coord
    case vla
    case system
    case none
}

public enum ActionOp: String, Codable, Sendable {
    case click
    case doubleClick = "double_click"
    case rightClick = "right_click"
    case hover
    case drag
    case type
    case key
    case holdKey = "hold_key"
    case releaseKey = "release_key"
    case holdMouse = "hold_mouse"
    case releaseMouse = "release_mouse"
    case scroll
    case wait
    case waitChange = "wait_change"
    case waitSettle = "wait_settle"
    case openApp = "open_app"
    case openURL = "open_url"
    case focusWindow = "focus_window"
    case focusElement = "focus_element"
    case tileWindow = "tile_window"
    case menu
    case axSetValue = "ax_set_value"
    case inspect
    case point
    case say
    case done
    case annotate
    case clearAnnotations = "clear_annotations"

    public var isMutatingOrInputAction: Bool {
        switch self {
        case .annotate, .clearAnnotations, .inspect, .say, .done, .wait, .waitChange, .waitSettle:
            return false
        case .click, .doubleClick, .rightClick, .hover, .drag, .type, .key,
             .holdKey, .releaseKey, .holdMouse, .releaseMouse, .scroll,
             .openApp, .openURL, .focusWindow, .focusElement, .tileWindow,
             .menu, .axSetValue, .point:
            return true
        }
    }
}

public struct RectBox: Codable, Sendable, Equatable {
    public let x: Double
    public let y: Double
    public let w: Double
    public let h: Double

    public init(x: Double, y: Double, w: Double, h: Double) {
        self.x = x
        self.y = y
        self.w = w
        self.h = h
    }

    public init(_ rect: CGRect) {
        self.x = Double(rect.origin.x)
        self.y = Double(rect.origin.y)
        self.w = Double(rect.size.width)
        self.h = Double(rect.size.height)
    }

    public var cgRect: CGRect {
        CGRect(x: x, y: y, width: w, height: h)
    }

    public var center: CGPoint {
        CGPoint(x: x + w * 0.5, y: y + h * 0.5)
    }
}

public struct PointBox: Codable, Sendable, Equatable {
    public let x: Double
    public let y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }

    public init(_ point: CGPoint) {
        self.x = Double(point.x)
        self.y = Double(point.y)
    }

    public var cgPoint: CGPoint {
        CGPoint(x: x, y: y)
    }
}

public enum AnnotationKind: String, Codable, Sendable {
    case circle
    case ellipse
    case box
    case highlight
    case spotlight
    case arrow
    case callout
    case freehand
    case numberedStep = "numbered_step"
    case point
}

public struct OverlayAnnotation: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let kind: AnnotationKind
    public let rect: RectBox
    public let endPoint: PointBox?
    public let points: [PointBox]?
    public let stepNumber: Int?
    public let lineWidth: Double?
    public let label: String?
    public let colorHex: String?
    public let ttlSeconds: Double?
    public let createdAt: Date

    public init(
        id: String = UUID().uuidString,
        kind: AnnotationKind,
        rect: RectBox,
        endPoint: PointBox? = nil,
        points: [PointBox]? = nil,
        stepNumber: Int? = nil,
        lineWidth: Double? = nil,
        label: String? = nil,
        colorHex: String? = nil,
        ttlSeconds: Double? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.kind = kind
        self.rect = rect
        self.endPoint = endPoint
        self.points = points
        self.stepNumber = stepNumber
        self.lineWidth = lineWidth
        self.label = label
        self.colorHex = colorHex
        self.ttlSeconds = ttlSeconds
        self.createdAt = createdAt
    }

    /// Reject zero-length arrows, skip password fields, and clip shape bounds to the visible frame.
    public func validated(within displayBounds: CGRect, secureRects: [CGRect] = []) -> OverlayAnnotation? {
        if kind == .arrow {
            let start = CGPoint(x: rect.x, y: rect.y)
            let end = endPoint?.cgPoint ?? CGPoint(x: rect.x + rect.w, y: rect.y + rect.h)
            if hypot(end.x - start.x, end.y - start.y) < 1.0 {
                return nil
            }
        }
        let targetRect = rect.cgRect
        if !secureRects.isEmpty {
            let paddedSecure = secureRects.map { $0.insetBy(dx: -4, dy: -4) }
            if kind == .freehand, let pts = points, !pts.isEmpty {
                let filtered = pts.filter { pt in
                    !paddedSecure.contains(where: { $0.contains(pt.cgPoint) })
                }
                guard filtered.count >= 2 else { return nil }
                return OverlayAnnotation(
                    id: id, kind: kind, rect: rect, endPoint: endPoint, points: filtered,
                    stepNumber: stepNumber, lineWidth: lineWidth, label: label,
                    colorHex: colorHex, ttlSeconds: ttlSeconds, createdAt: createdAt
                )
            } else if paddedSecure.contains(where: { $0.intersects(targetRect) }) {
                return nil
            }
        }
        if kind == .box || kind == .highlight || kind == .ellipse || kind == .circle || kind == .spotlight {
            let clipped = targetRect.intersection(displayBounds)
            if clipped.isNull || clipped.width < 2 || clipped.height < 2 {
                return nil
            }
            return OverlayAnnotation(
                id: id, kind: kind, rect: RectBox(clipped), endPoint: endPoint, points: points,
                stepNumber: stepNumber, lineWidth: lineWidth, label: label,
                colorHex: colorHex, ttlSeconds: ttlSeconds, createdAt: createdAt
            )
        }
        return self
    }
}

public struct GuideStep: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let title: String
    public let detail: String
    public let targetRect: RectBox
    public let targetLabel: String?

    public init(
        id: String = UUID().uuidString,
        title: String,
        detail: String,
        targetRect: RectBox,
        targetLabel: String? = nil
    ) {
        self.id = id
        self.title = title
        self.detail = detail
        self.targetRect = targetRect
        self.targetLabel = targetLabel
    }
}

public struct BatchAction: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let op: ActionOp
    public let target: String?
    public let role: String?
    public let near: String?
    public let elementId: Int?
    public let x: Double?
    public let y: Double?
    public let toX: Double?
    public let toY: Double?
    public let w: Double?
    public let h: Double?
    public let text: String?
    public let clearFirst: Bool?
    public let keys: [String]?
    public let button: String?
    public let clickCount: Int?
    public let dx: Int?
    public let dy: Int?
    public let ms: Int?
    public let timeoutMs: Int?
    public let expectChange: Bool?
    public let background: Bool?
    public let app: String?
    public let url: String?
    public let windowId: UInt32?
    public let layout: WindowTile?
    public let menuPath: String?
    public let annotation: OverlayAnnotation?
    public let approvalToken: String?
    public let snapshotId: String?

    public init(
        id: String,
        op: ActionOp,
        target: String? = nil,
        role: String? = nil,
        near: String? = nil,
        elementId: Int? = nil,
        x: Double? = nil,
        y: Double? = nil,
        toX: Double? = nil,
        toY: Double? = nil,
        w: Double? = nil,
        h: Double? = nil,
        text: String? = nil,
        clearFirst: Bool? = nil,
        keys: [String]? = nil,
        button: String? = nil,
        clickCount: Int? = nil,
        dx: Int? = nil,
        dy: Int? = nil,
        ms: Int? = nil,
        timeoutMs: Int? = nil,
        expectChange: Bool? = nil,
        background: Bool? = nil,
        app: String? = nil,
        url: String? = nil,
        windowId: UInt32? = nil,
        layout: WindowTile? = nil,
        menuPath: String? = nil,
        annotation: OverlayAnnotation? = nil,
        approvalToken: String? = nil,
        snapshotId: String? = nil
    ) {
        self.id = id
        self.op = op
        self.target = target
        self.role = role
        self.near = near
        self.elementId = elementId
        self.x = x
        self.y = y
        self.toX = toX
        self.toY = toY
        self.w = w
        self.h = h
        self.text = text
        self.clearFirst = clearFirst
        self.keys = keys
        self.button = button
        self.clickCount = clickCount
        self.dx = dx
        self.dy = dy
        self.ms = ms
        self.timeoutMs = timeoutMs
        self.expectChange = expectChange
        self.background = background
        self.app = app
        self.url = url
        self.windowId = windowId
        self.layout = layout
        self.menuPath = menuPath
        self.annotation = annotation
        self.approvalToken = approvalToken
        self.snapshotId = snapshotId
    }
}

public enum StepOutcome: String, Codable, Sendable {
    case succeeded
    case failed
    case dryRunPlanned = "dry_run_planned"
    case heldForConfirmation = "held_for_confirmation"
    case cancelledByUser = "cancelled_by_user"
    case skipped
}

public struct StepReport: Codable, Sendable, Equatable {
    public let id: String
    public let op: ActionOp
    public let outcome: StepOutcome
    public let detail: String
    public let tier: GroundingTier
    public let resolvedPoint: PointBox?
    public let durationMs: Int
    public let screenChanged: Bool?

    public init(
        id: String,
        op: ActionOp,
        outcome: StepOutcome,
        detail: String,
        tier: GroundingTier = .none,
        resolvedPoint: PointBox? = nil,
        durationMs: Int = 0,
        screenChanged: Bool? = nil
    ) {
        self.id = id
        self.op = op
        self.outcome = outcome
        self.detail = detail
        self.tier = tier
        self.resolvedPoint = resolvedPoint
        self.durationMs = durationMs
        self.screenChanged = screenChanged
    }
}

public enum BatchStatus: String, Codable, Sendable {
    case idle
    case running
    case held
    case completed
    case userTookControl = "user_took_control"
    case stopped
}

public struct BatchResult: Codable, Sendable, Equatable {
    public let status: BatchStatus
    public let executed: [StepReport]
    public let queuedIds: [String]
    public let heldId: String?
    public let holdReason: String?
    public let approvalToken: String?
    public let userTookControl: Bool
    public let elapsedMs: Int

    public init(
        status: BatchStatus,
        executed: [StepReport],
        queuedIds: [String],
        heldId: String? = nil,
        holdReason: String? = nil,
        approvalToken: String? = nil,
        userTookControl: Bool = false,
        elapsedMs: Int = 0
    ) {
        self.status = status
        self.executed = executed
        self.queuedIds = queuedIds
        self.heldId = heldId
        self.holdReason = holdReason
        self.approvalToken = approvalToken
        self.userTookControl = userTookControl
        self.elapsedMs = elapsedMs
    }
}

public struct ElementRecord: Codable, Sendable, Equatable {
    public let index: Int
    public let source: GroundingTier
    public let role: String
    public let label: String
    public let value: String?
    public let frame: RectBox
    public let enabled: Bool
    public let focused: Bool
    public let secure: Bool
    public let snapshotGeneration: UInt64
    public let ownerPid: Int32?

    public init(
        index: Int,
        source: GroundingTier,
        role: String,
        label: String,
        value: String? = nil,
        frame: RectBox,
        enabled: Bool = true,
        focused: Bool = false,
        secure: Bool = false,
        snapshotGeneration: UInt64 = 0,
        ownerPid: Int32? = nil
    ) {
        self.index = index
        self.source = source
        self.role = role
        self.label = label
        self.value = value
        self.frame = frame
        self.enabled = enabled
        self.focused = focused
        self.secure = secure
        self.snapshotGeneration = snapshotGeneration
        self.ownerPid = ownerPid
    }

    public func compactLine(redactSecrets: Bool = true) -> String {
        let cx = Int(frame.center.x.rounded())
        let cy = Int(frame.center.y.rounded())
        let safeLabel = redactSecrets ? PrivacyShield.redactText(label) : label
        var parts = ["#\(index)", "[\(role)]", "\"\(safeLabel)\""]
        if !secure, let value, !value.isEmpty {
            let safeVal = redactSecrets ? PrivacyShield.redactText(value) : value
            parts.append("val=\"\(safeVal.prefix(40))\"")
        }
        parts.append("@(\(cx),\(cy))")
        if focused { parts.append("*focused") }
        if !enabled { parts.append("!disabled") }
        return parts.joined(separator: " ")
    }
}

public struct WindowRecord: Codable, Sendable, Equatable {
    public let windowId: UInt32
    public let pid: Int32
    public let appName: String
    public let bundleId: String
    public let title: String
    public let frame: RectBox
    public let isOnScreen: Bool
    public let layer: Int

    public init(
        windowId: UInt32,
        pid: Int32,
        appName: String,
        bundleId: String,
        title: String,
        frame: RectBox,
        isOnScreen: Bool,
        layer: Int
    ) {
        self.windowId = windowId
        self.pid = pid
        self.appName = appName
        self.bundleId = bundleId
        self.title = title
        self.frame = frame
        self.isOnScreen = isOnScreen
        self.layer = layer
    }
}

public struct DisplayRecord: Codable, Sendable, Equatable {
    public let displayId: UInt32
    public let frame: RectBox
    public let scaleFactor: Double
    public let isMain: Bool

    public init(displayId: UInt32, frame: RectBox, scaleFactor: Double, isMain: Bool) {
        self.displayId = displayId
        self.frame = frame
        self.scaleFactor = scaleFactor
        self.isMain = isMain
    }
}

public struct PermissionSnapshot: Codable, Sendable, Equatable {
    public let accessibility: Bool
    public let screenRecording: Bool
    public let microphone: Bool
    public let speechRecognition: Bool
    public let eventTapActive: Bool
    public let hotKeyWarning: String?

    public init(
        accessibility: Bool,
        screenRecording: Bool,
        microphone: Bool,
        speechRecognition: Bool,
        eventTapActive: Bool = false,
        hotKeyWarning: String? = nil
    ) {
        self.accessibility = accessibility
        self.screenRecording = screenRecording
        self.microphone = microphone
        self.speechRecognition = speechRecognition
        self.eventTapActive = eventTapActive
        self.hotKeyWarning = hotKeyWarning
    }
}

public struct PendingConfirmation: Sendable, Equatable, Identifiable {
    public let id: String
    public let summary: String
    public let reason: String
    public let preview: String
    public let targetApp: String
    public let targetRect: RectBox?
    public let allowSessionRemember: Bool
    public let openedAt: Date
    public let expiresAt: Date

    public init(
        id: String = UUID().uuidString,
        summary: String,
        reason: String,
        preview: String,
        targetApp: String = "",
        targetRect: RectBox? = nil,
        allowSessionRemember: Bool = true,
        openedAt: Date = Date(),
        expiresAt: Date = Date().addingTimeInterval(15)
    ) {
        self.id = id
        self.summary = summary
        self.reason = reason
        self.preview = preview
        self.targetApp = targetApp
        self.targetRect = targetRect
        self.allowSessionRemember = allowSessionRemember
        self.openedAt = openedAt
        self.expiresAt = expiresAt
    }
}

public struct GliderConfig: Codable, Sendable, Equatable {
    public var brainMode: BrainMode
    public var executionMode: ExecutionMode
    public var allowDriveMode: Bool
    public var claudeCLIPath: String
    public var claudeModel: String
    public var chatgptCLIPath: String
    public var chatgptModel: String
    public var anthropicModel: String
    public var openaiModel: String
    public var geminiModel: String
    public var openrouterModel: String
    public var deepseekModel: String
    public var ollamaEndpointURL: String
    public var ollamaModel: String
    public var customEndpointURL: String
    public var customModel: String
    public var decisionBackend: DecisionBackend
    public var decisionModel: String
    public var liveProvider: LiveProvider
    public var liveModel: String
    public var vlaEndpointURL: String
    public var allowRemoteCleartextPointer: Bool
    public var cursorSpeed: CursorSpeed
    public var pointerTolerance: PointerTolerance
    public var privacyShieldEnabled: Bool
    public var privacyScope: PrivacyCaptureScope
    public var privateAppBundleID: String
    public var privateAppName: String
    public var excludedAppsCSV: String
    public var appNotesEnabled: Bool
    public var confirmDestructive: Bool
    public var backgroundModeDefault: Bool
    public var soundCuesEnabled: Bool
    public var showCursorOverlay: Bool
    public var strictOnDeviceSpeech: Bool
    public var speechBackend: SpeechBackend
    public var speechBackendExplicitlyChosen: Bool
    public var whisperLocalURL: String
    public var whisperLocalModel: String
    public var openaiSTTModel: String
    public var customVocabulary: [String]
    public var sttLanguage: String
    public var speakRepliesEnabled: Bool
    public var openaiTTSEnabled: Bool
    public var pushToTalkKeyCode: UInt32
    public var pushToTalkModifiers: UInt32
    public var ignoreSpeakerAudio: Bool
    public var requireWakeWordDuringCalls: Bool
    public var requireWakeWordAlways: Bool
    public var hasCompletedOnboarding: Bool
    public var consentedEgressSignature: String

    public static let defaultsKey = "dev.rohit.Glider.config.v1"

    public static let defaultExcludedApps = "1Password, Passwords, Keychain Access, Bitwarden, Dashlane, KeePassXC, Signal"

    public init(
        brainMode: BrainMode = .claudeCode,
        executionMode: ExecutionMode = .background,
        allowDriveMode: Bool = false,
        claudeCLIPath: String = "",
        claudeModel: String = "sonnet",
        chatgptCLIPath: String = "",
        chatgptModel: String = "",
        anthropicModel: String = "claude-sonnet-4-5",
        openaiModel: String = "gpt-5",
        geminiModel: String = "gemini-2.5-flash",
        openrouterModel: String = "anthropic/claude-sonnet-4-5",
        deepseekModel: String = "deepseek-chat",
        ollamaEndpointURL: String = "http://127.0.0.1:11434/v1/chat/completions",
        ollamaModel: String = "qwen3-vl:4b",
        customEndpointURL: String = "http://127.0.0.1:11434/v1/chat/completions",
        customModel: String = "qwen3-vl:4b",
        decisionBackend: DecisionBackend = .local,
        decisionModel: String = "",
        liveProvider: LiveProvider = .geminiLive,
        liveModel: String = "gemini-2.5-flash-native-audio-preview",
        vlaEndpointURL: String = "",
        allowRemoteCleartextPointer: Bool = false,
        cursorSpeed: CursorSpeed = .fast,
        pointerTolerance: PointerTolerance = .standard,
        privacyShieldEnabled: Bool = true,
        privacyScope: PrivacyCaptureScope = .wholeScreen,
        privateAppBundleID: String = "",
        privateAppName: String = "",
        excludedAppsCSV: String = GliderConfig.defaultExcludedApps,
        appNotesEnabled: Bool = true,
        confirmDestructive: Bool = true,
        backgroundModeDefault: Bool = true,
        soundCuesEnabled: Bool = true,
        showCursorOverlay: Bool = true,
        strictOnDeviceSpeech: Bool = true,
        speechBackend: SpeechBackend = .parakeetLocal,
        speechBackendExplicitlyChosen: Bool = false,
        whisperLocalURL: String = "http://127.0.0.1:8178/v1/audio/transcriptions",
        whisperLocalModel: String = "parakeet-tdt-0.6b-v3",
        openaiSTTModel: String = "gpt-4o-transcribe",
        customVocabulary: [String] = [],
        sttLanguage: String = "",
        speakRepliesEnabled: Bool = false,
        openaiTTSEnabled: Bool = false,
        pushToTalkKeyCode: UInt32 = 49,
        pushToTalkModifiers: UInt32 = 4096,
        ignoreSpeakerAudio: Bool = true,
        requireWakeWordDuringCalls: Bool = true,
        requireWakeWordAlways: Bool = false,
        hasCompletedOnboarding: Bool = false,
        consentedEgressSignature: String = ""
    ) {
        self.brainMode = brainMode
        self.executionMode = executionMode
        self.allowDriveMode = allowDriveMode
        self.claudeCLIPath = claudeCLIPath
        self.claudeModel = claudeModel
        self.chatgptCLIPath = chatgptCLIPath
        self.chatgptModel = chatgptModel
        self.anthropicModel = anthropicModel
        self.openaiModel = openaiModel
        self.geminiModel = geminiModel
        self.openrouterModel = openrouterModel
        self.deepseekModel = deepseekModel
        self.ollamaEndpointURL = ollamaEndpointURL
        self.ollamaModel = ollamaModel
        self.customEndpointURL = customEndpointURL
        self.customModel = customModel
        self.decisionBackend = decisionBackend
        self.decisionModel = decisionModel
        self.liveProvider = liveProvider
        self.liveModel = liveModel
        self.vlaEndpointURL = vlaEndpointURL
        self.allowRemoteCleartextPointer = allowRemoteCleartextPointer
        self.cursorSpeed = cursorSpeed
        self.pointerTolerance = pointerTolerance
        self.privacyShieldEnabled = privacyShieldEnabled
        self.privacyScope = privacyScope
        self.privateAppBundleID = privateAppBundleID
        self.privateAppName = privateAppName
        self.excludedAppsCSV = excludedAppsCSV
        self.appNotesEnabled = appNotesEnabled
        self.confirmDestructive = confirmDestructive
        self.backgroundModeDefault = backgroundModeDefault
        self.soundCuesEnabled = soundCuesEnabled
        self.showCursorOverlay = showCursorOverlay
        self.strictOnDeviceSpeech = strictOnDeviceSpeech
        self.speechBackend = speechBackend
        self.speechBackendExplicitlyChosen = speechBackendExplicitlyChosen
        self.whisperLocalURL = whisperLocalURL
        self.whisperLocalModel = whisperLocalModel
        self.openaiSTTModel = openaiSTTModel
        self.customVocabulary = customVocabulary
        self.sttLanguage = sttLanguage
        self.speakRepliesEnabled = speakRepliesEnabled
        self.openaiTTSEnabled = openaiTTSEnabled
        self.pushToTalkKeyCode = pushToTalkKeyCode
        self.pushToTalkModifiers = pushToTalkModifiers
        self.ignoreSpeakerAudio = ignoreSpeakerAudio
        self.requireWakeWordDuringCalls = requireWakeWordDuringCalls
        self.requireWakeWordAlways = requireWakeWordAlways
        self.hasCompletedOnboarding = hasCompletedOnboarding
        self.consentedEgressSignature = consentedEgressSignature
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = GliderConfig()
        self.brainMode = try c.decodeIfPresent(BrainMode.self, forKey: .brainMode) ?? d.brainMode
        self.allowDriveMode = try c.decodeIfPresent(Bool.self, forKey: .allowDriveMode) ?? d.allowDriveMode
        let decodedBg = try c.decodeIfPresent(Bool.self, forKey: .backgroundModeDefault) ?? d.backgroundModeDefault
        self.backgroundModeDefault = decodedBg
        if let mode = try c.decodeIfPresent(ExecutionMode.self, forKey: .executionMode) {
            self.executionMode = mode
        } else {
            self.executionMode = decodedBg ? .background : .drive
        }
        self.claudeCLIPath = try c.decodeIfPresent(String.self, forKey: .claudeCLIPath) ?? d.claudeCLIPath
        self.claudeModel = try c.decodeIfPresent(String.self, forKey: .claudeModel) ?? d.claudeModel
        self.chatgptCLIPath = try c.decodeIfPresent(String.self, forKey: .chatgptCLIPath) ?? d.chatgptCLIPath
        self.chatgptModel = try c.decodeIfPresent(String.self, forKey: .chatgptModel) ?? d.chatgptModel
        self.anthropicModel = try c.decodeIfPresent(String.self, forKey: .anthropicModel) ?? d.anthropicModel
        self.openaiModel = try c.decodeIfPresent(String.self, forKey: .openaiModel) ?? d.openaiModel
        self.geminiModel = try c.decodeIfPresent(String.self, forKey: .geminiModel) ?? d.geminiModel
        self.openrouterModel = try c.decodeIfPresent(String.self, forKey: .openrouterModel) ?? d.openrouterModel
        self.deepseekModel = try c.decodeIfPresent(String.self, forKey: .deepseekModel) ?? d.deepseekModel
        self.ollamaEndpointURL = try c.decodeIfPresent(String.self, forKey: .ollamaEndpointURL) ?? d.ollamaEndpointURL
        self.ollamaModel = try c.decodeIfPresent(String.self, forKey: .ollamaModel) ?? d.ollamaModel
        self.customEndpointURL = try c.decodeIfPresent(String.self, forKey: .customEndpointURL) ?? d.customEndpointURL
        self.customModel = try c.decodeIfPresent(String.self, forKey: .customModel) ?? d.customModel
        self.decisionBackend = try c.decodeIfPresent(DecisionBackend.self, forKey: .decisionBackend) ?? d.decisionBackend
        self.decisionModel = try c.decodeIfPresent(String.self, forKey: .decisionModel) ?? d.decisionModel
        self.liveProvider = try c.decodeIfPresent(LiveProvider.self, forKey: .liveProvider) ?? d.liveProvider
        self.liveModel = try c.decodeIfPresent(String.self, forKey: .liveModel) ?? d.liveModel
        self.vlaEndpointURL = try c.decodeIfPresent(String.self, forKey: .vlaEndpointURL) ?? d.vlaEndpointURL
        self.allowRemoteCleartextPointer = try c.decodeIfPresent(Bool.self, forKey: .allowRemoteCleartextPointer) ?? d.allowRemoteCleartextPointer
        self.cursorSpeed = try c.decodeIfPresent(CursorSpeed.self, forKey: .cursorSpeed) ?? d.cursorSpeed
        self.pointerTolerance = try c.decodeIfPresent(PointerTolerance.self, forKey: .pointerTolerance) ?? d.pointerTolerance
        self.privacyShieldEnabled = try c.decodeIfPresent(Bool.self, forKey: .privacyShieldEnabled) ?? d.privacyShieldEnabled
        self.privacyScope = try c.decodeIfPresent(PrivacyCaptureScope.self, forKey: .privacyScope) ?? d.privacyScope
        self.privateAppBundleID = try c.decodeIfPresent(String.self, forKey: .privateAppBundleID) ?? d.privateAppBundleID
        self.privateAppName = try c.decodeIfPresent(String.self, forKey: .privateAppName) ?? d.privateAppName
        self.excludedAppsCSV = try c.decodeIfPresent(String.self, forKey: .excludedAppsCSV) ?? d.excludedAppsCSV
        self.appNotesEnabled = try c.decodeIfPresent(Bool.self, forKey: .appNotesEnabled) ?? d.appNotesEnabled
        self.confirmDestructive = try c.decodeIfPresent(Bool.self, forKey: .confirmDestructive) ?? d.confirmDestructive
        self.soundCuesEnabled = try c.decodeIfPresent(Bool.self, forKey: .soundCuesEnabled) ?? d.soundCuesEnabled
        self.showCursorOverlay = try c.decodeIfPresent(Bool.self, forKey: .showCursorOverlay) ?? d.showCursorOverlay
        self.strictOnDeviceSpeech = try c.decodeIfPresent(Bool.self, forKey: .strictOnDeviceSpeech) ?? d.strictOnDeviceSpeech
        self.speechBackend = try c.decodeIfPresent(SpeechBackend.self, forKey: .speechBackend) ?? d.speechBackend
        self.speechBackendExplicitlyChosen = try c.decodeIfPresent(Bool.self, forKey: .speechBackendExplicitlyChosen) ?? d.speechBackendExplicitlyChosen
        self.whisperLocalURL = try c.decodeIfPresent(String.self, forKey: .whisperLocalURL) ?? d.whisperLocalURL
        self.whisperLocalModel = try c.decodeIfPresent(String.self, forKey: .whisperLocalModel) ?? d.whisperLocalModel
        self.openaiSTTModel = try c.decodeIfPresent(String.self, forKey: .openaiSTTModel) ?? d.openaiSTTModel
        self.customVocabulary = try c.decodeIfPresent([String].self, forKey: .customVocabulary) ?? d.customVocabulary
        self.sttLanguage = try c.decodeIfPresent(String.self, forKey: .sttLanguage) ?? d.sttLanguage
        self.speakRepliesEnabled = try c.decodeIfPresent(Bool.self, forKey: .speakRepliesEnabled) ?? d.speakRepliesEnabled
        self.openaiTTSEnabled = try c.decodeIfPresent(Bool.self, forKey: .openaiTTSEnabled) ?? d.openaiTTSEnabled
        self.pushToTalkKeyCode = try c.decodeIfPresent(UInt32.self, forKey: .pushToTalkKeyCode) ?? d.pushToTalkKeyCode
        self.pushToTalkModifiers = try c.decodeIfPresent(UInt32.self, forKey: .pushToTalkModifiers) ?? d.pushToTalkModifiers
        self.ignoreSpeakerAudio = try c.decodeIfPresent(Bool.self, forKey: .ignoreSpeakerAudio) ?? d.ignoreSpeakerAudio
        self.requireWakeWordDuringCalls = try c.decodeIfPresent(Bool.self, forKey: .requireWakeWordDuringCalls) ?? d.requireWakeWordDuringCalls
        self.requireWakeWordAlways = try c.decodeIfPresent(Bool.self, forKey: .requireWakeWordAlways) ?? d.requireWakeWordAlways
        self.hasCompletedOnboarding = try c.decodeIfPresent(Bool.self, forKey: .hasCompletedOnboarding) ?? d.hasCompletedOnboarding
        self.consentedEgressSignature = try c.decodeIfPresent(String.self, forKey: .consentedEgressSignature) ?? d.consentedEgressSignature
    }

    public var isPrivateModeActive: Bool {
        privacyScope == .privateSingleApp
    }

    public var validatedPrivateBundleID: String? {
        guard privacyScope == .privateSingleApp else { return nil }
        let trimmed = privateAppBundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    public var effectiveVoiceStaysOnMac: Bool {
        strictOnDeviceSpeech || speechBackend.staysOnMac
    }

    public var excludedAppSet: Set<String> {
        guard privacyShieldEnabled else { return [] }
        return Set(
            excludedAppsCSV
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
        )
    }

    /// Upgrade untouched v1.0.0 appleOnDevice defaults to parakeetLocal when local CoreML models exist.
    public func migratedSpeechBackend(parakeetModelAvailable: Bool) -> GliderConfig {
        var copy = self
        if !copy.speechBackendExplicitlyChosen && copy.speechBackend == .appleOnDevice && parakeetModelAvailable {
            copy.speechBackend = .parakeetLocal
        } else if copy.speechBackend == .deepseekSTT {
            copy.speechBackend = parakeetModelAvailable ? .parakeetLocal : .appleOnDevice
        }
        return copy
    }

    public static func load() -> GliderConfig {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              let cfg = try? JSONDecoder().decode(GliderConfig.self, from: data) else {
            return GliderConfig()
        }
        return cfg.migratedSpeechBackend(parakeetModelAvailable: ParakeetEngine.hasLocalParakeetModel())
    }

    public func save() {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
    }
}
