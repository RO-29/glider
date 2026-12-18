import AppKit
import Combine
import SwiftUI

private final class FloatingPillPanel: NSPanel {
    override var canBecomeKey: Bool { false }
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
public final class StatusPillController {
    public static let shared = StatusPillController()

    private var panel: FloatingPillPanel?
    private var hostingView: FirstMouseHostingView<StatusPillView>?
    private var cancellables: Set<AnyCancellable> = []
    private var lingerHideTask: Task<Void, Never>?
    private var wasPersistentlyVisible = false
    private var lastTransientSignature = ""

    private init() {}

    public var isPanelAllocated: Bool { panel != nil }

    public nonisolated static func requiresPersistentVisibility(
        phase: HUDPhase,
        hasPendingConfirmation: Bool,
        hasActiveGuide: Bool,
        isMicListening: Bool,
        isVoiceModeEnabled: Bool
    ) -> Bool {
        if hasPendingConfirmation || hasActiveGuide || isMicListening || isVoiceModeEnabled {
            return true
        }
        switch phase {
        case .listening, .thinking, .acting, .confirming:
            return true
        case .idle, .userControl, .error:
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
        .combineLatest(state.$statusText)
        .receive(on: RunLoop.main)
        .sink { [weak self] nested, statusText in
            guard let self else { return }
            let (combined, isMic, isVoiceMode, isPaused) = nested
            let (phase, pending, canUndo, guides) = combined
            let persistent = Self.requiresPersistentVisibility(
                phase: phase,
                hasPendingConfirmation: pending != nil,
                hasActiveGuide: !guides.isEmpty,
                isMicListening: isMic,
                isVoiceModeEnabled: isVoiceMode
            )
            if persistent {
                self.lingerHideTask?.cancel()
                self.lingerHideTask = nil
                self.wasPersistentlyVisible = true
                self.sync(visible: true, state: state)
                return
            }

            let hasTransientInfo = canUndo || isPaused || phase == .userControl || phase == .error
            let signature = "\(phase.rawValue)|\(canUndo)|\(isPaused)|\(statusText)"
            if hasTransientInfo && (self.wasPersistentlyVisible || signature != self.lastTransientSignature) {
                self.wasPersistentlyVisible = false
                self.lastTransientSignature = signature
                self.sync(visible: true, state: state)
                self.scheduleAutoHide(afterSeconds: 4.5, state: state)
            } else if !hasTransientInfo {
                self.wasPersistentlyVisible = false
                self.lastTransientSignature = ""
                self.lingerHideTask?.cancel()
                self.lingerHideTask = nil
                self.sync(visible: false, state: state)
            } else if let p = self.panel, p.isVisible {
                self.positionPanel(p, state: state)
            }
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
                isVoiceModeEnabled: state.isVoiceModeEnabled
            )
            if !stillPersistent {
                self.sync(visible: false, state: state)
            }
        }
    }

    public func dismissImmediately(state: RuntimeState = .shared) {
        lingerHideTask?.cancel()
        lingerHideTask = nil
        wasPersistentlyVisible = false
        sync(visible: false, state: state)
    }

    private func sync(visible: Bool, state: RuntimeState) {
        guard visible else {
            if let existing = panel {
                existing.orderOut(nil)
                existing.close()
                hostingView = nil
                panel = nil
            }
            HardwareGuard.shared.setProtectedOverlayFrame(nil, id: "status_pill")
            return
        }
        let p = ensurePanel(state: state)
        positionPanel(p, state: state)
        p.orderFrontRegardless()
    }

    private func ensurePanel(state: RuntimeState) -> FloatingPillPanel {
        if let panel { return panel }
        let p = FloatingPillPanel(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 64),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.isReleasedWhenClosed = false
        p.hidesOnDeactivate = false
        p.level = .screenSaver
        p.sharingType = .none
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        let hv = FirstMouseHostingView(rootView: StatusPillView(state: state))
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
        let targetWidth: CGFloat = isConfirming ? 500 : 476

        var height: CGFloat = isConfirming ? 220 : 56
        if let hv = hostingView {
            hv.frame = NSRect(x: 0, y: 0, width: targetWidth, height: 340)
            hv.layoutSubtreeIfNeeded()
            let fit = hv.fittingSize
            if fit.height.isFinite && fit.height > 40 {
                height = min(340, max(54, ceil(fit.height)))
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
    }
}

private struct StatusPillView: View {
    @ObservedObject var state: RuntimeState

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
        HStack(spacing: 10) {
            statusIndicator

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(primaryLine)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text(state.config.executionMode.displayName)
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(.white.opacity(0.9))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(Capsule().fill(Color.white.opacity(0.14)))
                    if state.isLiveModeActive {
                        Text("LIVE")
                            .font(.system(size: 9.5, weight: .heavy))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Capsule().fill(Color(hex: "#10B981")))
                    }
                }
                if state.isMicListening && !state.liveTranscript.isEmpty {
                    Text(state.liveTranscript)
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.78))
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 8)

            if state.isMicListening || state.isVoiceModeEnabled {
                pillButton("Mute", tint: Color(hex: "#0284C7")) {
                    Task { await VoiceEngine.shared.disableVoiceMode(commitPending: false) }
                }
            }

            if state.isHumanPaused {
                pillButton("Resume", tint: Color(hex: "#10B981")) {
                    AppController.shared.resumeFromHumanPause()
                }
            }

            if showModeButtons {
                pillButton("Text", tint: Color(hex: "#38BDF8")) {
                    CommandBarController.shared.show()
                }
                if !state.isMicListening && !state.isVoiceModeEnabled {
                    pillButton("Voice", tint: Color(hex: "#0EA5E9")) {
                        Task { await VoiceEngine.shared.enableVoiceMode() }
                    }
                }
            }

            if state.canUndo && (state.phase == .idle || state.phase == .userControl || state.phase == .error) && !state.isMicListening {
                pillButton("Undo", tint: Color(hex: "#F59E0B")) {
                    Task {
                        let msg = await BatchExecutor.shared.executeUndo()
                        state.showReply(title: "Undo", body: msg, autoHideSeconds: 3)
                    }
                }
            }

            if !state.guideSteps.isEmpty {
                pillButton("Next", tint: Color(hex: "#38BDF8")) {
                    state.advanceGuide()
                }
                pillButton("Exit", tint: .white.opacity(0.25)) {
                    state.stopGuide()
                }
            }

            if showStopButton {
                pillButton("Stop", tint: Color(hex: "#EF4444")) {
                    AppController.shared.emergencyStop(reason: "Stopped from Status Pill")
                }
            } else if showDismissButton {
                Button {
                    HardwareGuard.shared.clearHumanPauseLatch()
                    state.clearHumanPause()
                    state.phase = .idle
                    state.statusText = "Ready"
                    StatusPillController.shared.dismissImmediately(state: state)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.white.opacity(0.82))
                        .padding(5)
                        .background(Circle().fill(Color.white.opacity(0.14)))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(
            Capsule()
                .fill(Color(red: 0.08, green: 0.09, blue: 0.13).opacity(0.94))
                .overlay(Capsule().stroke(phaseColor.opacity(0.65), lineWidth: 1.2))
        )
        .shadow(color: .black.opacity(0.35), radius: 14, y: 6)
    }

    private var showModeButtons: Bool {
        (state.phase == .idle || state.phase == .userControl || state.phase == .error)
            && state.pendingConfirmation == nil
            && state.guideSteps.isEmpty
    }

    private var showDismissButton: Bool {
        (state.phase == .idle || state.phase == .userControl || state.phase == .error)
            && !state.isMicListening
            && !state.isVoiceModeEnabled
            && state.pendingConfirmation == nil
            && state.guideSteps.isEmpty
    }

    private var showStopButton: Bool {
        state.phase == .acting
            || state.phase == .thinking
            || state.phase == .listening
            || state.phase == .confirming
            || state.isMicListening
    }

    private func confirmCard(_ pending: PendingConfirmation) -> some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { context in
            let remaining = max(0, Int(ceil(pending.expiresAt.timeIntervalSince(context.date))))
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "shield.lefthalf.filled")
                        .foregroundStyle(Color(hex: "#F59E0B"))
                    Text(pending.summary)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(2)
                    Spacer(minLength: 6)
                    if !pending.targetApp.isEmpty {
                        Text(pending.targetApp)
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.white.opacity(0.85))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(Color.white.opacity(0.14)))
                    }
                    Text("\(remaining)s")
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .foregroundStyle(remaining <= 5 ? Color(hex: "#EF4444") : Color(hex: "#F59E0B"))
                }

                Text(pending.reason)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.white.opacity(0.82))
                    .fixedSize(horizontal: false, vertical: true)

                if !pending.preview.isEmpty {
                    ScrollView {
                        Text(pending.preview)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.95))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 62)
                    .padding(7)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.black.opacity(0.35)))
                }

                HStack(spacing: 8) {
                    pillButton("Approve", tint: Color(hex: "#10B981")) {
                        SafetyGate.shared.resolveInteractiveApproval(
                            requestId: pending.id,
                            approved: true,
                            rememberForSession: false
                        )
                    }
                    if pending.allowSessionRemember {
                        pillButton("Allow Session", tint: Color(hex: "#38BDF8")) {
                            SafetyGate.shared.resolveInteractiveApproval(
                                requestId: pending.id,
                                approved: true,
                                rememberForSession: true
                            )
                        }
                    }
                    Spacer()
                    pillButton("Deny", tint: Color(hex: "#EF4444")) {
                        SafetyGate.shared.resolveInteractiveApproval(
                            requestId: pending.id,
                            approved: false,
                            rememberForSession: false
                        )
                    }
                }
            }
            .padding(12)
            .background(
                RoundedRectangle(cornerRadius: 14)
                    .fill(Color(red: 0.08, green: 0.09, blue: 0.13).opacity(0.97))
                    .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color(hex: "#F59E0B").opacity(0.75), lineWidth: 1.3))
            )
        }
    }

    @ViewBuilder
    private var statusIndicator: some View {
        if state.isMicListening {
            HStack(spacing: 2.5) {
                ForEach(0..<4, id: \.self) { idx in
                    let h = max(5, CGFloat(state.audioLevel * 18.0) * (idx % 2 == 0 ? 1.0 : 0.72) + 4)
                    RoundedRectangle(cornerRadius: 2)
                        .fill(Color(hex: "#38BDF8"))
                        .frame(width: 3, height: min(20, h))
                }
            }
            .frame(width: 22, height: 20)
        } else {
            Circle()
                .fill(phaseColor)
                .frame(width: 10, height: 10)
                .shadow(color: phaseColor.opacity(0.8), radius: 5)
        }
    }

    private func pillButton(_ title: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Capsule().fill(tint.opacity(0.88)))
        }
        .buttonStyle(.plain)
    }

    private var primaryLine: String {
        if !state.statusText.isEmpty { return state.statusText }
        return state.phase.rawValue.capitalized
    }

    private var phaseColor: Color {
        switch state.phase {
        case .idle: return state.isMicListening ? Color(hex: "#38BDF8") : Color(hex: "#64748B")
        case .listening: return Color(hex: "#38BDF8")
        case .thinking: return Color(hex: "#A78BFA")
        case .acting: return Color(hex: "#10B981")
        case .confirming: return Color(hex: "#F59E0B")
        case .userControl: return Color(hex: "#FB923C")
        case .error: return Color(hex: "#EF4444")
        }
    }
}
