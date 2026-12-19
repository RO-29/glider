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
    @Published public var committedTranscript: String = ""
    @Published public var interimTranscript: String = ""
    @Published public var lastCommandDurationSeconds: Double?
    @Published public var audioLevel: Double = 0
    @Published public var stepIndex: Int = 0
    @Published public var totalSteps: Int = 0
    @Published public var currentStepLabel: String = ""
    @Published public var cursorPoint: CGPoint = .zero
    @Published public var cursorVisible: Bool = false
    @Published public var cursorAction: AgentCursorAction = .idle
    @Published public var cursorIsBackgroundGhost: Bool = false
    @Published public var cursorTargetRect: CGRect?
    @Published public var cursorDragTrail: [CGPoint] = []
    @Published public var clickPulseId: Int = 0
    @Published public var annotations: [OverlayAnnotation] = []
    @Published public var guideSteps: [GuideStep] = []
    @Published public var guideIndex: Int = 0
    @Published public var lastUserPrompt: String = ""
    @Published public var lastRedactedThumbnailJPEG: Data?
    @Published public var stepTimeline: [StepTimelineItem] = []
    @Published public var stepTimelineStartedAt: Date?
    @Published public var stepTimelineFinishedAt: Date?
    @Published public var isStreamingReply: Bool = false
    @Published public var blockerCard: BlockerCardState?
    @Published public var isPillInputActive: Bool = false
    @Published public var pillDraftText: String = ""
    @Published public var attachedImage: AttachedImageDraft?
    @Published public var isScreenPenActive: Bool = false
    @Published public var selectedSettingsTab: String = "control"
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
    private var targetRectClearTask: Task<Void, Never>?
    private var completeResetTask: Task<Void, Never>?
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
        isStreamingReply = false
    }

    public func setLiveTranscript(committed: String, interim: String) {
        committedTranscript = committed
        interimTranscript = interim
        let parts = [committed, interim]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        liveTranscript = parts.joined(separator: " ")
    }

    public func clearLiveTranscript() {
        committedTranscript = ""
        interimTranscript = ""
        liveTranscript = ""
    }

    public func markCommandCompleted(durationSeconds: Double, status: String = "Done") {
        completeResetTask?.cancel()
        lastCommandDurationSeconds = max(0, durationSeconds)
        statusText = status
        if !isMicListening && pendingConfirmation == nil && !isHumanPaused {
            phase = .complete
            completeResetTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 3_500_000_000)
                guard !Task.isCancelled, let self, self.phase == .complete else { return }
                self.phase = self.isMicListening ? .listening : .idle
                self.statusText = self.isMicListening ? "Listening..." : "Ready"
                self.lastCommandDurationSeconds = nil
            }
        }
    }

    public func setRedactedThumbnail(_ jpegData: Data?) {
        lastRedactedThumbnailJPEG = jpegData
    }

    public func beginStepTimeline(labels: [String]) {
        stepTimelineStartedAt = Date()
        stepTimelineFinishedAt = nil
        stepTimeline = labels.enumerated().map { idx, label in
            StepTimelineItem(id: "step-\(idx)-\(UUID().uuidString.prefix(6))", label: label, status: .pending)
        }
    }

    public func appendOrUpdateTimelineStep(id: String, label: String, status: StepTimelineStatus, durationMs: Int? = nil) {
        if stepTimelineStartedAt == nil {
            stepTimelineStartedAt = Date()
        }
        stepTimelineFinishedAt = nil
        let safeLabel = config.privacyShieldEnabled ? PrivacyShield.redactText(label) : label
        if let idx = stepTimeline.firstIndex(where: { $0.id == id }) {
            stepTimeline[idx].label = safeLabel
            stepTimeline[idx].status = status
            if let durationMs {
                stepTimeline[idx].durationMs = durationMs
            }
        } else {
            stepTimeline.append(StepTimelineItem(id: id, label: safeLabel, status: status, durationMs: durationMs))
        }
    }

    public func finishStepTimeline() {
        if stepTimelineStartedAt != nil && stepTimelineFinishedAt == nil {
            stepTimelineFinishedAt = Date()
        }
    }

    public func clearStepTimeline() {
        stepTimeline = []
        stepTimelineStartedAt = nil
        stepTimelineFinishedAt = nil
    }

    public func showBlocker(_ card: BlockerCardState) {
        let safeReason = config.privacyShieldEnabled ? PrivacyShield.redactText(card.reason) : card.reason
        let safeTitle = config.privacyShieldEnabled ? PrivacyShield.redactText(card.title) : card.title
        blockerCard = BlockerCardState(
            id: card.id,
            title: safeTitle,
            reason: safeReason,
            actions: card.actions,
            failedPrompt: card.failedPrompt
        )
    }

    public func clearBlocker() {
        blockerCard = nil
    }

    public var supportsTypeOver: Bool {
        guard !isPillInputActive, !isMicListening, pendingConfirmation == nil else { return false }
        return phase == .complete || phase == .error || phase == .userControl || statusText.localizedCaseInsensitiveContains("stopped")
    }

    public func activatePillInput(prefill: String? = nil) {
        completeResetTask?.cancel()
        isPillInputActive = true
        if let prefill {
            pillDraftText = prefill
        }
    }

    @discardableResult
    public func beginTypeOver(character: String) -> Bool {
        guard supportsTypeOver else { return false }
        let scalars = character.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        guard !scalars.isEmpty else { return false }
        completeResetTask?.cancel()
        isPillInputActive = true
        pillDraftText = String(String.UnicodeScalarView(scalars))
        if phase == .complete || phase == .error || phase == .userControl {
            phase = .idle
            statusText = "Ready"
        }
        return true
    }

    public func dismissPillInput(clearDraft: Bool = false) {
        isPillInputActive = false
        if clearDraft {
            pillDraftText = ""
            attachedImage = nil
        }
    }

    public func setAttachedImage(_ draft: AttachedImageDraft?) {
        attachedImage = draft
    }

    public func moveOverlayCursor(
        to point: CGPoint,
        clicked: Bool = false,
        allowPostClickGrace: Bool = false,
        action: AgentCursorAction? = nil,
        isBackgroundGhost: Bool? = nil,
        targetRect: CGRect? = nil,
        appendDragTrail: Bool = false
    ) {
        guard config.showCursorOverlay,
              (HardwareGuard.shared.isAgentActing || (allowPostClickGrace && !HardwareGuard.shared.isStopTriggered && !HardwareGuard.shared.isTakeoverTriggered)) else {
            cursorVisible = false
            return
        }
        cursorHideTask?.cancel()
        cursorPoint = point
        cursorVisible = true
        if let action {
            cursorAction = action
        } else if clicked {
            cursorAction = .click(label: nil)
        }
        if let isBackgroundGhost {
            cursorIsBackgroundGhost = isBackgroundGhost
        }
        if appendDragTrail {
            cursorDragTrail.append(point)
            if cursorDragTrail.count > 20 {
                cursorDragTrail.removeFirst(cursorDragTrail.count - 20)
            }
        } else if action != .drag {
            if !cursorDragTrail.isEmpty { cursorDragTrail.removeAll() }
        }
        if let targetRect, targetRect.width >= 2, targetRect.height >= 2 {
            cursorTargetRect = targetRect
            targetRectClearTask?.cancel()
            targetRectClearTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 550_000_000)
                guard !Task.isCancelled else { return }
                self?.cursorTargetRect = nil
            }
        }
        if clicked {
            lastClickPulseTime = CFAbsoluteTimeGetCurrent()
            clickPulseId &+= 1
        }
        cursorHideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 850_000_000)
            guard !Task.isCancelled else { return }
            self?.cursorVisible = false
            self?.cursorAction = .idle
            self?.cursorDragTrail.removeAll()
        }
    }

    public func hideOverlayCursor(immediate: Bool = false) {
        cursorHideTask?.cancel()
        cursorHideTask = nil
        targetRectClearTask?.cancel()
        targetRectClearTask = nil
        if immediate {
            cursorVisible = false
            cursorAction = .idle
            cursorIsBackgroundGhost = false
            cursorTargetRect = nil
            cursorDragTrail.removeAll()
            return
        }
        let elapsed = CFAbsoluteTimeGetCurrent() - lastClickPulseTime
        let remaining = 0.38 - elapsed
        if remaining > 0.02 && cursorVisible {
            cursorHideTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
                guard !Task.isCancelled else { return }
                self?.cursorVisible = false
                self?.cursorAction = .idle
                self?.cursorIsBackgroundGhost = false
                self?.cursorTargetRect = nil
                self?.cursorDragTrail.removeAll()
            }
        } else {
            cursorVisible = false
            cursorAction = .idle
            cursorIsBackgroundGhost = false
            cursorTargetRect = nil
            cursorDragTrail.removeAll()
        }
    }

    public func markUserTookControl(reason: String) {
        userControlResetTask?.cancel()
        completeResetTask?.cancel()
        isHumanPaused = true
        phase = .userControl
        statusText = reason
        isStreamingReply = false
        isScreenPenActive = false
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
