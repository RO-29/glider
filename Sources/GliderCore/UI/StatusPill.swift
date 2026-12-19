import AppKit
import Combine
import SwiftUI

private final class NonActivatingKeyPanel: NSPanel {
    var allowKeyFocus: Bool = false
    override var canBecomeKey: Bool { allowKeyFocus }
    override var canBecomeMain: Bool { false }
}

final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override var isOpaque: Bool { false }

    required init(rootView: Content) {
        super.init(rootView: rootView)
        enforceTransparentBacking()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        enforceTransparentBacking()
    }

    override func layout() {
        super.layout()
        enforceTransparentBacking()
    }

    private func enforceTransparentBacking() {
        wantsLayer = true
        layer?.isOpaque = false
        layer?.backgroundColor = NSColor.clear.cgColor
    }
}

@MainActor
private final class PillInputHistoryModel: ObservableObject {
    @Published var focusTrigger: Int = 0
    var history: [String] = []
    var cursor: Int? = nil

    func record(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        history.removeAll { $0 == trimmed }
        history.append(trimmed)
        if history.count > 40 { history.removeFirst() }
        cursor = nil
    }

    func stepUp(current: String) -> String? {
        guard !history.isEmpty else { return nil }
        let idx = cursor.map { max(0, $0 - 1) } ?? (history.count - 1)
        cursor = idx
        return history[idx]
    }

    func stepDown() -> String {
        guard let cur = cursor else { return "" }
        if cur + 1 < history.count {
            cursor = cur + 1
            return history[cur + 1]
        }
        cursor = nil
        return ""
    }
}

@MainActor
public final class StatusPillController: NSObject, NSWindowDelegate {
    public static let shared = StatusPillController()

    private var panel: NonActivatingKeyPanel?
    private var hostingView: FirstMouseHostingView<StatusPillView>?
    private let inputHistory = PillInputHistoryModel()
    private var cancellables: Set<AnyCancellable> = []
    private var lingerHideTask: Task<Void, Never>?
    private var keyMonitor: Any?
    private var wasPersistentlyVisible = false
    private var lastTransientSignature = ""

    private override init() {
        super.init()
    }

    public var isPanelAllocated: Bool { panel != nil }

    public var currentAppKitFrame: NSRect? {
        guard let p = panel, p.isVisible else { return nil }
        return p.frame
    }

    public nonisolated static func requiresPersistentVisibility(
        phase: HUDPhase,
        hasPendingConfirmation: Bool,
        hasActiveGuide: Bool,
        isMicListening: Bool,
        isVoiceModeEnabled: Bool,
        isPillInputActive: Bool = false,
        isLiveModeActive: Bool = false,
        hasBlockerCard: Bool = false,
        isScreenPenActive: Bool = false
    ) -> Bool {
        if hasPendingConfirmation || hasActiveGuide || isMicListening || isVoiceModeEnabled
            || isPillInputActive || isLiveModeActive || hasBlockerCard || isScreenPenActive {
            return true
        }
        switch phase {
        case .listening, .thinking, .acting, .confirming:
            return true
        case .idle, .complete, .userControl, .error:
            return false
        }
    }

    public func start(state: RuntimeState = .shared) {
        Publishers.CombineLatest4(
            state.$phase,
            state.$pendingConfirmation,
            state.$canUndo,
            state.$guideSteps
        )
        .combineLatest(state.$isMicListening, state.$isVoiceModeEnabled, state.$isHumanPaused)
        .combineLatest(state.$isPillInputActive, state.$isLiveModeActive, state.$blockerCard)
        .combineLatest(state.$statusText, state.$attachedImage, state.$isScreenPenActive)
        .receive(on: RunLoop.main)
        .sink { [weak self] _, _, _, _ in
            self?.evaluateVisibility(state: state)
        }
        .store(in: &cancellables)

        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, let p = self.panel, p.isVisible else { return }
                self.positionPanel(p, state: state)
            }
            .store(in: &cancellables)
    }

    public func openInput(prefill: String? = nil, typeOverCharacter: String? = nil, state: RuntimeState = .shared) {
        if let ch = typeOverCharacter {
            _ = state.beginTypeOver(character: ch)
        } else {
            state.activatePillInput(prefill: prefill)
        }
        lingerHideTask?.cancel()
        lingerHideTask = nil
        wasPersistentlyVisible = true
        let p = ensurePanel(state: state)
        p.allowKeyFocus = true
        positionPanel(p, state: state)
        // Non-activating key focus keeps the user's frontmost app active without stealing focus.
        p.orderFrontRegardless()
        p.makeKey()
        inputHistory.focusTrigger &+= 1
    }

    public func toggleInput(state: RuntimeState = .shared) {
        if state.isPillInputActive && (panel?.isVisible == true) {
            closeInput(clearDraft: false, state: state)
        } else {
            openInput(state: state)
        }
    }

    public func closeInput(clearDraft: Bool = false, state: RuntimeState = .shared) {
        state.dismissPillInput(clearDraft: clearDraft)
        if let p = panel {
            p.allowKeyFocus = false
            p.resignKey()
        }
        evaluateVisibility(state: state)
    }

    public func submitCurrentInput(state: RuntimeState = .shared) {
        let trimmed = state.pillDraftText.trimmingCharacters(in: .whitespacesAndNewlines)
        let image = state.attachedImage
        guard !trimmed.isEmpty || image != nil else {
            closeInput(clearDraft: false, state: state)
            return
        }
        let prompt = trimmed.isEmpty ? "Explain and help with this image." : trimmed
        inputHistory.record(prompt)
        closeInput(clearDraft: true, state: state)
        if let onSubmit = CommandBarController.shared.onSubmit, image == nil {
            onSubmit(prompt)
        } else {
            AppController.shared.submitTextCommand(prompt, attachedImage: image)
        }
    }

    public func dismissImmediately(state: RuntimeState = .shared) {
        lingerHideTask?.cancel()
        lingerHideTask = nil
        wasPersistentlyVisible = false
        state.dismissPillInput(clearDraft: false)
        sync(visible: false, state: state)
    }

    public func windowDidResignKey(_ notification: Notification) {
        let state = RuntimeState.shared
        if state.isPillInputActive && state.pillDraftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && state.attachedImage == nil {
            closeInput(clearDraft: false, state: state)
        }
    }

    private func evaluateVisibility(state: RuntimeState) {
        let persistent = Self.requiresPersistentVisibility(
            phase: state.phase,
            hasPendingConfirmation: state.pendingConfirmation != nil,
            hasActiveGuide: !state.guideSteps.isEmpty,
            isMicListening: state.isMicListening,
            isVoiceModeEnabled: state.isVoiceModeEnabled,
            isPillInputActive: state.isPillInputActive,
            isLiveModeActive: state.isLiveModeActive,
            hasBlockerCard: state.blockerCard != nil,
            isScreenPenActive: state.isScreenPenActive
        )
        if persistent {
            lingerHideTask?.cancel()
            lingerHideTask = nil
            wasPersistentlyVisible = true
            sync(visible: true, state: state)
            if state.isPillInputActive, let p = panel {
                p.allowKeyFocus = true
                if !p.isKeyWindow { p.makeKey() }
            }
            return
        }

        let hasTransientInfo = state.canUndo
            || state.isHumanPaused
            || state.phase == .complete
            || state.phase == .userControl
            || state.phase == .error
        let signature = "\(state.phase.rawValue)|\(state.canUndo)|\(state.isHumanPaused)|\(state.statusText)"
        if hasTransientInfo && (wasPersistentlyVisible || signature != lastTransientSignature) {
            wasPersistentlyVisible = false
            lastTransientSignature = signature
            sync(visible: true, state: state)
            scheduleAutoHide(afterSeconds: 4.5, state: state)
        } else if !hasTransientInfo {
            wasPersistentlyVisible = false
            lastTransientSignature = ""
            lingerHideTask?.cancel()
            lingerHideTask = nil
            sync(visible: false, state: state)
        } else if let p = panel, p.isVisible {
            positionPanel(p, state: state)
        }
    }

    private func scheduleAutoHide(afterSeconds seconds: Double, state: RuntimeState) {
        lingerHideTask?.cancel()
        lingerHideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(0.5, seconds) * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            let stillPersistent = Self.requiresPersistentVisibility(
                phase: state.phase,
                hasPendingConfirmation: state.pendingConfirmation != nil,
                hasActiveGuide: !state.guideSteps.isEmpty,
                isMicListening: state.isMicListening,
                isVoiceModeEnabled: state.isVoiceModeEnabled,
                isPillInputActive: state.isPillInputActive,
                isLiveModeActive: state.isLiveModeActive,
                hasBlockerCard: state.blockerCard != nil,
                isScreenPenActive: state.isScreenPenActive
            )
            if !stillPersistent {
                self.sync(visible: false, state: state)
            }
        }
    }

    private func sync(visible: Bool, state: RuntimeState) {
        guard visible else {
            removeKeyMonitor()
            if let existing = panel {
                existing.delegate = nil
                existing.orderOut(nil)
                existing.close()
                hostingView = nil
                panel = nil
            }
            HardwareGuard.shared.setProtectedOverlayFrame(nil, id: "status_pill")
            ReplyPanelController.shared.repositionIfVisible()
            return
        }
        let p = ensurePanel(state: state)
        p.allowKeyFocus = state.isPillInputActive || state.pendingConfirmation != nil
        installKeyMonitor(state: state)
        positionPanel(p, state: state)
        p.orderFrontRegardless()
        ReplyPanelController.shared.repositionIfVisible()
    }

    private func installKeyMonitor(state: RuntimeState) {
        if keyMonitor != nil { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let p = self.panel, p.isVisible else { return event }
            if let pending = state.pendingConfirmation, event.keyCode == 53 {
                SafetyGate.shared.resolveInteractiveApproval(
                    requestId: pending.id,
                    approved: false,
                    rememberForSession: false,
                    bypassDebounce: true
                )
                return nil
            }
            if state.supportsTypeOver,
               p.isKeyWindow,
               event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
               let chars = event.characters, !chars.isEmpty,
               chars.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) {
                self.openInput(typeOverCharacter: chars, state: state)
                return nil
            }
            return event
        }
    }

    private func removeKeyMonitor() {
        if let mon = keyMonitor {
            NSEvent.removeMonitor(mon)
            keyMonitor = nil
        }
    }

    private func ensurePanel(state: RuntimeState) -> NonActivatingKeyPanel {
        if let panel { return panel }
        let p = NonActivatingKeyPanel(
            contentRect: NSRect(x: 0, y: 0, width: 484, height: 64),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.isReleasedWhenClosed = false
        p.hidesOnDeactivate = false
        p.becomesKeyOnlyIfNeeded = true
        p.level = .screenSaver
        p.sharingType = .none
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        p.delegate = self

        let view = StatusPillView(
            state: state,
            inputHistory: inputHistory,
            onSubmit: { [weak self] in self?.submitCurrentInput(state: state) },
            onDismissInput: { [weak self] in self?.closeInput(clearDraft: false, state: state) },
            onTapOpenInput: { [weak self] in self?.openInput(state: state) }
        )
        let hv = FirstMouseHostingView(rootView: view)
        hv.autoresizingMask = [.width, .height]
        hv.sizingOptions = []
        p.contentView = hv
        hostingView = hv
        panel = p
        return p
    }

    private func targetScreen(for state: RuntimeState) -> NSScreen? {
        let screens = NSScreen.screens
        guard let primary = screens.first ?? NSScreen.main else { return nil }
        let primaryH = primary.frame.height
        let probePoint = state.pendingConfirmation?.targetRect?.center ?? InputDriver.shared.currentMouseLocation()
        for screen in screens {
            let cgFrame = AccessibilityTree.appKitVisibleFrameToAXRect(visibleFrame: screen.frame, primaryScreenHeight: primaryH)
            if cgFrame.contains(probePoint) { return screen }
        }
        return NSScreen.main ?? primary
    }

    private func positionPanel(_ panel: NSPanel, state: RuntimeState) {
        guard let screen = targetScreen(for: state) else { return }
        let isConfirming = state.pendingConfirmation != nil
        let targetWidth: CGFloat = isConfirming ? 508 : (state.isPillInputActive ? 520 : 484)

        var height: CGFloat = isConfirming ? 228 : 56
        if let hv = hostingView {
            hv.frame = NSRect(x: 0, y: 0, width: targetWidth, height: 360)
            hv.layoutSubtreeIfNeeded()
            let fit = hv.fittingSize
            if fit.height.isFinite && fit.height > 40 {
                height = min(360, max(54, ceil(fit.height)))
            }
        }

        let x = screen.visibleFrame.midX - targetWidth * 0.5
        let y = screen.visibleFrame.minY + 18
        panel.setFrame(NSRect(x: x, y: y, width: targetWidth, height: height), display: true, animate: false)
        if let hv = hostingView {
            hv.frame = NSRect(x: 0, y: 0, width: targetWidth, height: height)
            hv.layoutSubtreeIfNeeded()
        }
        let actual = panel.frame
        let primaryH = NSScreen.screens.first?.frame.height ?? screen.frame.height
        let cgFrame = CGRect(x: actual.origin.x, y: primaryH - actual.maxY, width: actual.width, height: actual.height)
        HardwareGuard.shared.setProtectedOverlayFrame(cgFrame, id: "status_pill")
        ReplyPanelController.shared.repositionIfVisible()
    }
}

private struct StatusPillView: View {
    @ObservedObject var state: RuntimeState
    @ObservedObject var inputHistory: PillInputHistoryModel
    let onSubmit: () -> Void
    let onDismissInput: () -> Void
    let onTapOpenInput: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 8) {
            if let pending = state.pendingConfirmation {
                confirmCard(pending)
            }
            capsuleBar
        }
        .padding(4)
        .frame(maxWidth: .infinity)
    }

    private var capsuleBar: some View {
        HStack(spacing: 8) {
            modeBadges

            centerZone
                .frame(maxWidth: .infinity, alignment: .leading)

            transientActionChips

            penToggleButton

            primaryMorphButton
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .gliderGlassCapsule(accentColor: phaseColor, accentLineWidth: 1.15)
    }

    private var modeBadges: some View {
        HStack(spacing: 5) {
            Text(compactModeLabel)
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.primary.opacity(0.86))
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Capsule().fill(GliderPalette.subtleFill(for: colorScheme)))

            if state.isLiveModeActive {
                Text("LIVE")
                    .font(.system(size: 9.5, weight: .heavy))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2.5)
                    .background(Capsule().fill(GliderPalette.emerald))
            }
        }
    }

    @ViewBuilder
    private var centerZone: some View {
        if state.isPillInputActive {
            HStack(spacing: 6) {
                if let img = state.attachedImage {
                    HStack(spacing: 4) {
                        Image(systemName: img.isScreenPen ? "pencil.tip.crop.circle" : "photo")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(GliderPalette.cyan)
                        Text(img.label)
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Button {
                            state.setAttachedImage(nil)
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 8.5, weight: .bold))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(GliderPalette.cyan.opacity(0.16)))
                }

                GliderPasteableTextField(
                    text: $state.pillDraftText,
                    placeholder: state.attachedImage?.isScreenPen == true
                        ? "Region circled · type or speak..."
                        : "Ask Glider...",
                    focusTrigger: inputHistory.focusTrigger,
                    onSubmit: onSubmit,
                    onEscape: onDismissInput,
                    onUpArrow: {
                        if let prev = inputHistory.stepUp(current: state.pillDraftText) {
                            state.pillDraftText = prev
                        }
                    },
                    onDownArrow: {
                        state.pillDraftText = inputHistory.stepDown()
                    },
                    onPasteImage: { draft in
                        state.setAttachedImage(draft)
                    }
                )
                .frame(height: 22)
            }
        } else if state.isMicListening && !state.liveTranscript.isEmpty {
            TrailingPinnedTranscriptView(
                committed: state.committedTranscript,
                interim: state.interimTranscript,
                fallback: state.liveTranscript
            )
            .frame(height: 22)
        } else {
            HStack(spacing: 6) {
                Text(primaryLine)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .gliderShimmer(active: state.phase == .thinking)

                if state.phase == .complete, let secs = state.lastCommandDurationSeconds {
                    Text(String(format: "%.2f s", secs))
                        .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                        .foregroundStyle(GliderPalette.emerald)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(GliderPalette.emerald.opacity(0.14)))
                }
            }
            .contentShape(Rectangle())
            .onTapGesture {
                onTapOpenInput()
            }
        }
    }

    @ViewBuilder
    private var transientActionChips: some View {
        if state.isHumanPaused {
            chipButton("Resume", tint: GliderPalette.emerald) {
                AppController.shared.resumeFromHumanPause()
            }
        }

        if state.canUndo
            && (state.phase == .idle || state.phase == .complete || state.phase == .userControl || state.phase == .error)
            && !state.isMicListening
            && !state.isPillInputActive {
            chipButton("Undo", tint: GliderPalette.amber) {
                Task {
                    let msg = await BatchExecutor.shared.executeUndo()
                    state.showReply(title: "Undo", body: msg, autoHideSeconds: 3)
                }
            }
        }

        if !state.guideSteps.isEmpty {
            chipButton("Next", tint: GliderPalette.cyan) {
                state.advanceGuide()
            }
        }
    }

    private var penToggleButton: some View {
        Button {
            ScreenPenOverlayController.shared.toggle()
        } label: {
            Image(systemName: "pencil.tip.crop.circle")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(state.isScreenPenActive ? .white : .secondary)
                .frame(width: 28, height: 28)
                .background(
                    Circle().fill(
                        state.isScreenPenActive
                            ? GliderPalette.cyan
                            : GliderPalette.subtleFill(for: colorScheme)
                    )
                )
        }
        .buttonStyle(.plain)
        .help("Circle a region on screen (Screen-Pen)")
    }

    private var primaryMorphButton: some View {
        let canSend = state.isPillInputActive
            && (!state.pillDraftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || state.attachedImage != nil)
        let isBusyStop = state.phase == .thinking
            || state.phase == .acting
            || state.phase == .confirming
            || state.isLiveModeActive

        return Button {
            if canSend {
                onSubmit()
            } else if isBusyStop {
                AppController.shared.emergencyStop(reason: "Stopped from Status Pill")
            } else if state.isMicListening {
                Task { await VoiceEngine.shared.disableVoiceMode(commitPending: true) }
            } else {
                Task { await VoiceEngine.shared.enableVoiceMode() }
            }
        } label: {
            ZStack {
                Circle()
                    .fill(primaryButtonFill(canSend: canSend, isBusyStop: isBusyStop))
                    .frame(width: 32, height: 32)

                if canSend {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(.white)
                } else if isBusyStop {
                    RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                        .fill(Color.white)
                        .frame(width: 11, height: 11)
                } else if state.isMicListening {
                    FiveBarEqualizerView(audioLevel: state.audioLevel, reduceMotion: reduceMotion)
                } else {
                    Image(systemName: "mic.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                }
            }
        }
        .buttonStyle(.plain)
        .help(primaryButtonHelp(canSend: canSend, isBusyStop: isBusyStop))
    }

    private func primaryButtonFill(canSend: Bool, isBusyStop: Bool) -> Color {
        if canSend { return GliderPalette.cyan }
        if isBusyStop { return GliderPalette.coral }
        if state.isMicListening { return GliderPalette.cyan }
        return GliderPalette.cyan.opacity(0.92)
    }

    private func primaryButtonHelp(canSend: Bool, isBusyStop: Bool) -> String {
        if canSend { return "Send command (Return)" }
        if isBusyStop { return "Stop all actions (Esc x2)" }
        if state.isMicListening { return "Stop listening" }
        return "Start Voice Mode"
    }

    private func confirmCard(_ pending: PendingConfirmation) -> some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { context in
            let remaining = max(0, Int(ceil(pending.expiresAt.timeIntervalSince(context.date))))
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "shield.lefthalf.filled")
                        .foregroundStyle(GliderPalette.amber)
                    Text(pending.summary)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                    Spacer(minLength: 6)
                    if !pending.targetApp.isEmpty {
                        Text(pending.targetApp)
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(GliderPalette.subtleFill(for: colorScheme)))
                    }
                    Text("\(remaining)s")
                        .font(.system(size: 11, weight: .bold).monospacedDigit())
                        .foregroundStyle(remaining <= 5 ? GliderPalette.coral : GliderPalette.amber)
                }

                Text(pending.reason)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if !pending.preview.isEmpty {
                    ScrollView {
                        Text(pending.preview)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.primary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 64)
                    .padding(7)
                    .background(
                        RoundedRectangle(cornerRadius: 8)
                            .fill(GliderPalette.subtleFill(for: colorScheme))
                    )
                }

                HStack(spacing: 8) {
                    chipButton("Approve", tint: GliderPalette.emerald) {
                        SafetyGate.shared.resolveInteractiveApproval(
                            requestId: pending.id,
                            approved: true,
                            rememberForSession: false
                        )
                    }
                    if pending.allowSessionRemember {
                        chipButton("Allow Session", tint: GliderPalette.cyan) {
                            SafetyGate.shared.resolveInteractiveApproval(
                                requestId: pending.id,
                                approved: true,
                                rememberForSession: true
                            )
                        }
                    }
                    Spacer()
                    if state.isVoiceModeEnabled {
                        Text("Say \"yes\" or \"no\"")
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                    }
                    Button {
                        SafetyGate.shared.resolveInteractiveApproval(
                            requestId: pending.id,
                            approved: false,
                            rememberForSession: false,
                            bypassDebounce: true
                        )
                    } label: {
                        Text("Deny (Esc)")
                            .font(.system(size: 11.5, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 5)
                            .background(
                                Capsule()
                                    .fill(GliderPalette.coral)
                                    .overlay(Capsule().stroke(Color.white.opacity(0.45), lineWidth: 1.2))
                            )
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.cancelAction)
                }
            }
            .padding(12)
            .gliderGlassSurface(cornerRadius: 16, accentColor: GliderPalette.amber, accentLineWidth: 1.3)
        }
    }

    private func chipButton(_ title: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(Capsule().fill(tint.opacity(0.90)))
        }
        .buttonStyle(.plain)
    }

    private var compactModeLabel: String {
        switch state.config.executionMode {
        case .dryRun: return "Dry-run"
        case .background: return "Bg"
        case .drive: return "Drive"
        case .guide: return "Guide"
        }
    }

    private var primaryLine: String {
        if !state.statusText.isEmpty { return state.statusText }
        return state.phase.rawValue.capitalized
    }

    private var phaseColor: Color {
        switch state.phase {
        case .idle: return state.isMicListening ? GliderPalette.cyan : .secondary
        case .listening: return GliderPalette.cyan
        case .thinking: return GliderPalette.violet
        case .acting: return GliderPalette.emerald
        case .confirming: return GliderPalette.amber
        case .complete: return GliderPalette.emerald
        case .userControl: return GliderPalette.orange
        case .error: return GliderPalette.coral
        }
    }
}

private struct TrailingPinnedTranscriptView: View {
    let committed: String
    let interim: String
    let fallback: String

    var body: some View {
        GeometryReader { geo in
            HStack(spacing: 4) {
                if !committed.isEmpty || !interim.isEmpty {
                    if !committed.isEmpty {
                        Text(committed)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    if !interim.isEmpty {
                        Text(interim)
                            .font(.system(size: 12.5, weight: .regular))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                } else {
                    Text(fallback)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            .frame(minWidth: geo.size.width, alignment: .trailing)
            .frame(width: geo.size.width, height: geo.size.height, alignment: .trailing)
            .clipped()
            .mask(
                LinearGradient(
                    stops: [
                        .init(color: .clear, location: 0.0),
                        .init(color: .black, location: min(0.16, 24.0 / max(40.0, geo.size.width))),
                        .init(color: .black, location: 1.0)
                    ],
                    startPoint: .leading,
                    endPoint: .trailing
                )
            )
        }
    }
}

private struct FiveBarEqualizerView: View {
    let audioLevel: Double
    let reduceMotion: Bool
    @State private var phase: Double = 0

    private let weights: [Double] = [0.55, 0.85, 1.0, 0.80, 0.50]

    var body: some View {
        HStack(spacing: 2) {
            ForEach(0..<5, id: \.self) { idx in
                let wave = reduceMotion ? 0.5 : (0.5 + 0.5 * sin(phase + Double(idx) * 1.1))
                let levelBoost = max(0.15, min(1.0, audioLevel))
                let height = max(4, min(17, CGFloat((0.35 + levelBoost * 0.65) * weights[idx] * (10.0 + wave * 8.0))))
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(Color.white)
                    .frame(width: 2.3, height: height)
            }
        }
        .frame(width: 20, height: 18)
        .task {
            guard !reduceMotion else { return }
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 75_000_000)
                phase += 0.45
            }
        }
    }
}

private final class PasteableCommandTextField: NSTextField {
    var onPasteImage: ((AttachedImageDraft) -> Void)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.contains(.command),
           event.charactersIgnoringModifiers?.lowercased() == "v" {
            if let img = Self.extractClipboardImage(from: .general),
               let draft = OverlayGeometry.preparePastedImageJPEG(img, maxDimension: 1280) {
                onPasteImage?(draft)
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    private static func extractClipboardImage(from pb: NSPasteboard) -> NSImage? {
        let hasPlainString = pb.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        if let img = NSImage(pasteboard: pb), !hasPlainString {
            return img
        }
        let imageTypes: [NSPasteboard.PasteboardType] = [
            .png,
            .tiff,
            NSPasteboard.PasteboardType("public.jpeg")
        ]
        for type in imageTypes {
            if let data = pb.data(forType: type), let img = NSImage(data: data), !hasPlainString {
                return img
            }
        }
        return nil
    }
}

private struct GliderPasteableTextField: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let focusTrigger: Int
    let onSubmit: () -> Void
    let onEscape: () -> Void
    let onUpArrow: () -> Void
    let onDownArrow: () -> Void
    let onPasteImage: (AttachedImageDraft) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> PasteableCommandTextField {
        let tf = PasteableCommandTextField()
        tf.isBordered = false
        tf.drawsBackground = false
        tf.focusRingType = .none
        tf.font = .systemFont(ofSize: 13, weight: .medium)
        tf.textColor = .labelColor
        tf.placeholderString = placeholder
        tf.lineBreakMode = .byTruncatingHead
        tf.cell?.usesSingleLineMode = true
        tf.cell?.isScrollable = true
        tf.delegate = context.coordinator
        tf.onPasteImage = onPasteImage
        tf.stringValue = text
        return tf
    }

    func updateNSView(_ nsView: PasteableCommandTextField, context: Context) {
        context.coordinator.parent = self
        nsView.onPasteImage = onPasteImage
        nsView.placeholderString = placeholder
        if nsView.stringValue != text {
            nsView.stringValue = text
            if let editor = nsView.currentEditor() {
                editor.selectedRange = NSRange(location: (text as NSString).length, length: 0)
            }
        }
        if context.coordinator.lastFocusTrigger != focusTrigger {
            context.coordinator.lastFocusTrigger = focusTrigger
            DispatchQueue.main.async {
                nsView.window?.makeFirstResponder(nsView)
                if let editor = nsView.currentEditor() {
                    editor.selectedRange = NSRange(location: (nsView.stringValue as NSString).length, length: 0)
                }
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: GliderPasteableTextField
        var lastFocusTrigger: Int = -1

        init(parent: GliderPasteableTextField) {
            self.parent = parent
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let tf = obj.object as? NSTextField else { return }
            if parent.text != tf.stringValue {
                parent.text = tf.stringValue
            }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                parent.onSubmit()
                return true
            }
            if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                parent.onEscape()
                return true
            }
            if commandSelector == #selector(NSResponder.moveUp(_:)) {
                parent.onUpArrow()
                return true
            }
            if commandSelector == #selector(NSResponder.moveDown(_:)) {
                parent.onDownArrow()
                return true
            }
            return false
        }
    }
}
