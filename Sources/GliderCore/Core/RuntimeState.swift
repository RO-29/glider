import Combine
import CoreGraphics
import Foundation

@MainActor
public final class RuntimeState: ObservableObject {
    public static let shared = RuntimeState()

    @Published public var phase: HUDPhase = .idle
    @Published public var isMicListening: Bool = false
    @Published public var isVoiceModeEnabled: Bool = false
    @Published public var isPushToTalkHeld: Bool = false
    @Published public var isLiveModeActive: Bool = false
    @Published public var parakeetState: ParakeetModelState = .idle
    @Published public var parakeetModelPath: String = ""
    @Published public var statusText: String = "Ready"
    @Published public var liveTranscript: String = ""
    @Published public var audioLevel: Double = 0
    @Published public var stepIndex: Int = 0
    @Published public var totalSteps: Int = 0
    @Published public var currentStepLabel: String = ""
    @Published public var cursorPoint: CGPoint = .zero
    @Published public var cursorVisible: Bool = false
    @Published public var clickPulseId: Int = 0
    @Published public var annotations: [OverlayAnnotation] = []
    @Published public var guideSteps: [GuideStep] = []
    @Published public var guideIndex: Int = 0
    @Published public var replyTitle: String = ""
    @Published public var replyBody: String = ""
    @Published public var replyAccentHex: String = "#38BDF8"
    @Published public var replyIsError: Bool = false
    @Published public var pendingConfirmation: PendingConfirmation?
    @Published public var canUndo: Bool = false
    @Published public var undoSummary: String = ""
    @Published public var isHumanPaused: Bool = false
    @Published public var activityLogs: [String] = []
    @Published public var historyEntries: [CommandHistoryEntry] = []
    @Published public var tasks: [AgentTaskRecord] = []
    @Published public var permissions: PermissionSnapshot = PermissionSnapshot(
        accessibility: false,
        screenRecording: false,
        microphone: false,
        speechRecognition: false,
        eventTapActive: false
    )
    @Published public var config: GliderConfig {
        didSet {
            if config.executionMode == .background && !config.backgroundModeDefault {
                config.backgroundModeDefault = true
            } else if config.executionMode == .drive && config.backgroundModeDefault {
                config.backgroundModeDefault = false
            }
            config.save()
            HardwareGuard.shared.setExecutionMode(config.executionMode)
            HardwareGuard.shared.setPointerTolerance(config.pointerTolerance)
        }
    }

    private var annotationTimers: [String: Task<Void, Never>] = [:]
    private var replyHideTask: Task<Void, Never>?
    private var userControlResetTask: Task<Void, Never>?
    private var cursorHideTask: Task<Void, Never>?
    private var lastClickPulseTime: CFAbsoluteTime = 0

    public var activeGuideStep: GuideStep? {
        guard guideIndex >= 0, guideIndex < guideSteps.count else { return nil }
        return guideSteps[guideIndex]
    }

    public init() {
        let loaded = GliderConfig.load()
        self.config = loaded
        self.parakeetModelPath = ParakeetEngine.discoverLocalModels().parakeetDir?.path ?? ""
        self.historyEntries = TaskAndHistoryStore.shared.listHistory()
        self.tasks = TaskAndHistoryStore.shared.listTasks()
        HardwareGuard.shared.setExecutionMode(loaded.executionMode)
        HardwareGuard.shared.setPointerTolerance(loaded.pointerTolerance)
    }

    public func refreshTasksAndHistory() {
        historyEntries = TaskAndHistoryStore.shared.listHistory()
        tasks = TaskAndHistoryStore.shared.listTasks()
    }

    public func log(_ message: String) {
        let ts = Self.timeFormatter.string(from: Date())
        let safe = PrivacyShield.redactText(message)
        let line = "[\(ts)] \(safe)"
        activityLogs.append(line)
        if activityLogs.count > 250 {
            activityLogs.removeFirst(activityLogs.count - 250)
        }
        ReadinessReporter.appendPersistentLog(line)
    }

    public func setAnnotations(_ items: [OverlayAnnotation], append: Bool) {
        if !append {
            clearAnnotations()
        }
        let desktopBounds = AccessibilityTree.virtualDesktopCGBounds()
        let secureRects: [CGRect]
        if config.privacyShieldEnabled && AccessibilityTree.shared.isTrusted(prompt: false) {
            secureRects = AccessibilityTree.shared.collectAllVisibleSecureFieldRects(
                in: desktopBounds,
                excludedApps: config.excludedAppSet
            ).rects
        } else {
            secureRects = []
        }

        for rawItem in items {
            guard let item = rawItem.validated(within: desktopBounds, secureRects: secureRects) else {
                continue
            }
            annotations.removeAll { $0.id == item.id }
            annotations.append(item)
            annotationTimers[item.id]?.cancel()
            let fallbackTTL: Double = (item.kind == .spotlight) ? 6.0 : 8.0
            let rawTTL = (item.ttlSeconds != nil && item.ttlSeconds!.isFinite && item.ttlSeconds! > 0) ? item.ttlSeconds! : fallbackTTL
            let maxTTL: Double = (item.kind == .spotlight) ? 20.0 : 120.0
            let clampedTTL = min(max(rawTTL, 0.05), maxTTL)
            let targetId = item.id
            annotationTimers[targetId] = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(clampedTTL * 1_000_000_000))
                guard !Task.isCancelled else { return }
                self?.annotations.removeAll { $0.id == targetId }
                self?.annotationTimers.removeValue(forKey: targetId)
            }
        }
    }

    public func clearAnnotations() {
        for task in annotationTimers.values { task.cancel() }
        annotationTimers.removeAll()
        annotations.removeAll()
    }

    public func startGuide(_ steps: [GuideStep]) {
        guideSteps = steps
        guideIndex = 0
        if let first = steps.first {
            statusText = "Guide 1/\(steps.count): \(first.title)"
        }
    }

    public func advanceGuideIfClicked(at point: CGPoint) {
        guard let step = activeGuideStep else { return }
        if HardwareGuard.shared.isPointInProtectedOverlay(point) { return }
        let expanded = step.targetRect.cgRect.insetBy(dx: -8, dy: -8)
        guard expanded.contains(point) else { return }
        advanceGuide()
    }

    public func advanceGuide() {
        guard !guideSteps.isEmpty else { return }
        if guideIndex + 1 < guideSteps.count {
            guideIndex += 1
            let step = guideSteps[guideIndex]
            statusText = "Guide \(guideIndex + 1)/\(guideSteps.count): \(step.title)"
        } else {
            stopGuide()
            showReply(title: "Guide Complete", body: "All steps completed.", autoHideSeconds: 4)
        }
    }

    public func stopGuide() {
        guideSteps = []
        guideIndex = 0
    }

    public func showReply(
        title: String = "",
        body: String,
        accentHex: String? = nil,
        autoHideSeconds: Double? = nil,
        isError: Bool = false,
        speakIfEnabled: Bool = false
    ) {
        replyHideTask?.cancel()
        replyTitle = config.privacyShieldEnabled ? PrivacyShield.redactText(title) : title
        replyBody = config.privacyShieldEnabled ? PrivacyShield.redactText(body) : body
        replyIsError = isError
        if let accentHex { replyAccentHex = accentHex }
        let defaultSecs: Double = (isError || replyBody.count > 260) ? 12.0 : 8.0
        let rawSecs = (autoHideSeconds != nil && autoHideSeconds!.isFinite && autoHideSeconds! > 0) ? autoHideSeconds! : defaultSecs
        let clampedSecs = min(max(rawSecs, 0.05), 30.0)
        replyHideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(clampedSecs * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.clearReply()
        }
        if speakIfEnabled && config.speakRepliesEnabled && !isError && !replyBody.isEmpty {
            SpeechSynthesizer.shared.speak(replyBody, config: config)
        }
    }

    public func clearReply() {
        replyHideTask?.cancel()
        replyHideTask = nil
        replyTitle = ""
        replyBody = ""
        replyIsError = false
    }

    public func moveOverlayCursor(to point: CGPoint, clicked: Bool = false, allowPostClickGrace: Bool = false) {
        guard config.showCursorOverlay,
              (HardwareGuard.shared.isAgentActing || (allowPostClickGrace && !HardwareGuard.shared.isStopTriggered && !HardwareGuard.shared.isTakeoverTriggered)) else {
            cursorVisible = false
            return
        }
        cursorHideTask?.cancel()
        cursorPoint = point
        cursorVisible = true
        if clicked {
            lastClickPulseTime = CFAbsoluteTimeGetCurrent()
            clickPulseId &+= 1
        }
        cursorHideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 850_000_000)
            guard !Task.isCancelled else { return }
            self?.cursorVisible = false
        }
    }

    public func hideOverlayCursor(immediate: Bool = false) {
        cursorHideTask?.cancel()
        cursorHideTask = nil
        if immediate {
            cursorVisible = false
            return
        }
        let elapsed = CFAbsoluteTimeGetCurrent() - lastClickPulseTime
        let remaining = 0.38 - elapsed
        if remaining > 0.02 && cursorVisible {
            cursorHideTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
                guard !Task.isCancelled else { return }
                self?.cursorVisible = false
            }
        } else {
            cursorVisible = false
        }
    }

    public func markUserTookControl(reason: String) {
        userControlResetTask?.cancel()
        isHumanPaused = true
        phase = .userControl
        statusText = reason
        hideOverlayCursor(immediate: true)
        clearAnnotations()
        stopGuide()
        SpeechSynthesizer.shared.stopSpeaking()
        log("Human takeover: \(reason)")
        userControlResetTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            guard !Task.isCancelled, let self, self.phase == .userControl else { return }
            if HardwareGuard.shared.isHumanPauseLatched {
                self.statusText = "Paused (human control)"
            } else {
                self.isHumanPaused = false
                self.phase = self.isMicListening ? .listening : .idle
                self.statusText = self.isMicListening ? "Listening..." : "Ready"
            }
        }
    }

    public func clearHumanPause() {
        userControlResetTask?.cancel()
        isHumanPaused = false
        if phase == .userControl {
            phase = isMicListening ? .listening : .idle
            statusText = isMicListening ? "Listening..." : "Ready"
        }
    }

    private static let timeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss"
        return df
    }()
}
