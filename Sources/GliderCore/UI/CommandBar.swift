import AppKit
import SwiftUI

private final class KeyableBarPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
private final class CommandBarModel: ObservableObject {
    @Published var input: String = ""
    @Published var focusTrigger: Int = 0
    var history: [String] = []
    var historyCursor: Int? = nil

    func record(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        history.removeAll { $0 == trimmed }
        history.append(trimmed)
        if history.count > 40 { history.removeFirst() }
        historyCursor = nil
    }

    func stepUp() {
        guard !history.isEmpty else { return }
        let idx = historyCursor.map { max(0, $0 - 1) } ?? (history.count - 1)
        historyCursor = idx
        input = history[idx]
    }

    func stepDown() {
        guard let cur = historyCursor else { return }
        if cur + 1 < history.count {
            historyCursor = cur + 1
            input = history[cur + 1]
        } else {
            historyCursor = nil
            input = ""
        }
    }
}

@MainActor
public final class CommandBarController: NSObject, NSWindowDelegate {
    public static let shared = CommandBarController()

    public var onSubmit: (@MainActor (String) -> Void)?
    public var onSwitchToVoice: (@MainActor () -> Void)?

    private var panel: KeyableBarPanel?
    private let model = CommandBarModel()
    private var priorApp: NSRunningApplication?
    private var isHiding = false
    private var screenObserver: Any?

    private override init() {
        super.init()
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, let p = self.panel, p.isVisible else { return }
                self.positionPanel(p)
            }
        }
    }

    public func toggle() {
        if let panel, panel.isVisible && panel.isKeyWindow {
            hide(restoreFocus: true)
        } else {
            show()
        }
    }

    private func positionPanel(_ p: NSPanel) {
        guard let screen = screenContainingCursor() ?? NSScreen.screens.first ?? NSScreen.main else { return }
        let w: CGFloat = 560
        let h: CGFloat = 68
        let x = screen.visibleFrame.midX - w * 0.5
        let y = screen.visibleFrame.maxY - h - 92
        p.setFrame(NSRect(x: x, y: y, width: w, height: h), display: true)
        let actual = p.frame
        let primaryH = NSScreen.screens.first?.frame.height ?? screen.frame.height
        let cgFrame = CGRect(x: actual.origin.x, y: primaryH - actual.maxY, width: actual.width, height: actual.height)
        HardwareGuard.shared.setProtectedOverlayFrame(cgFrame, id: "command_bar")
    }

    public func show() {
        let front = NSWorkspace.shared.frontmostApplication
        if let front,
           front.bundleIdentifier != PrivacyShield.selfBundleID,
           !front.isTerminated,
           ScreenStream.shared.hasOnScreenWindow(pid: front.processIdentifier) {
            priorApp = front
        } else if let topOnScreen = Self.topmostExternalRunningApp() {
            priorApp = topOnScreen
        } else {
            priorApp = nil
        }

        let p = ensurePanel()
        positionPanel(p)
        // Use ignoringOtherApps so Carbon global hotkeys always focus CommandBar inside Full-Screen Spaces.
        NSApp.activate(ignoringOtherApps: true)
        p.orderFrontRegardless()
        p.makeKeyAndOrderFront(nil)
        // Trigger focus on every presentation, not just initial .onAppear.
        model.focusTrigger &+= 1
    }

    public func hide(restoreFocus: Bool) {
        guard !isHiding else { return }
        isHiding = true
        defer { isHiding = false }

        let appToRestore = priorApp
        priorApp = nil

        if let existing = panel {
            panel = nil
            existing.delegate = nil
            existing.orderOut(nil)
            existing.close()
        }
        HardwareGuard.shared.setProtectedOverlayFrame(nil, id: "command_bar")

        if restoreFocus, let appToRestore, !appToRestore.isTerminated {
            _ = SystemActions.activateApplicationOnMain(appToRestore)
        } else if NSApp.isActive {
            // Never leave Glider as frontmostApplication with no key window after hiding CommandBar.
            NSApp.deactivate()
        }
    }

    public func windowDidResignKey(_ notification: Notification) {
        guard !isHiding else { return }
        hide(restoreFocus: false)
    }

    private static func topmostExternalRunningApp() -> NSRunningApplication? {
        let windows = ScreenStream.shared.listWindows()
        for win in windows {
            if let app = NSRunningApplication(processIdentifier: win.pid),
               app.bundleIdentifier != PrivacyShield.selfBundleID,
               !app.isTerminated {
                return app
            }
        }
        return nil
    }

    private func screenContainingCursor() -> NSScreen? {
        let screens = NSScreen.screens
        guard let primary = screens.first else { return NSScreen.main }
        let primaryH = primary.frame.height
        let pt = InputDriver.shared.currentMouseLocation()
        for screen in screens {
            let cgFrame = AccessibilityTree.appKitVisibleFrameToAXRect(visibleFrame: screen.frame, primaryScreenHeight: primaryH)
            if cgFrame.contains(pt) { return screen }
        }
        return primary
    }

    private func ensurePanel() -> KeyableBarPanel {
        if let panel { return panel }
        let p = KeyableBarPanel(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 68),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.isReleasedWhenClosed = false
        p.hidesOnDeactivate = false
        p.becomesKeyOnlyIfNeeded = false
        p.level = .screenSaver
        p.sharingType = .none
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        p.delegate = self

        let view = CommandBarView(
            model: model,
            onSubmit: { [weak self] text in
                guard let self else { return }
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else {
                    self.hide(restoreFocus: true)
                    return
                }
                self.model.record(trimmed)
                self.model.input = ""
                let parsedLocal = LocalCommandRouter.parse(trimmed)
                if let parsedLocal {
                    switch parsedLocal {
                    case .openApp, .openURL, .openFolder:
                        // Deactivate Glider without re-raising priorApp so the opened app/browser takes focus cleanly.
                        self.hide(restoreFocus: false)
                        self.onSubmit?(trimmed)
                        return
                    case .stop, .clearOverlays:
                        self.hide(restoreFocus: true)
                        self.onSubmit?(trimmed)
                        return
                    case .tileWindow, .scroll, .scrollAgain, .hotkey, .clickAtPointer, .undo, .typeText:
                        break
                    }
                }
                let targetApp = self.priorApp ?? Self.topmostExternalRunningApp()
                self.hide(restoreFocus: targetApp != nil)
                // Restore focus only to an on-screen window on the current Space, never off-Space apps.
                Task { @MainActor [weak self] in
                    if let targetApp {
                        let targetName = targetApp.localizedName ?? "previous application"
                        if targetApp.isTerminated {
                            RuntimeState.shared.showReply(
                                title: "Command Cancelled",
                                body: "\(targetName) closed before focus returned. Focus the target window and retry.",
                                accentHex: "#EF4444",
                                autoHideSeconds: 8.0,
                                isError: true
                            )
                            return
                        }
                        let targetPID = targetApp.processIdentifier
                        var restored = (NSWorkspace.shared.frontmostApplication?.processIdentifier == targetPID)
                        if !restored {
                            _ = SystemActions.activateApplicationOnMain(targetApp)
                            _ = AccessibilityTree.shared.activateFrontmostOnly(pid: targetPID)
                        }
                        let startWait = Date()
                        let deadline = startWait.addingTimeInterval(0.65)
                        var nudgedAgain = false
                        while !restored && Date() < deadline {
                            if NSWorkspace.shared.frontmostApplication?.processIdentifier == targetPID {
                                restored = true
                                break
                            }
                            if !nudgedAgain && Date().timeIntervalSince(startWait) >= 0.18 {
                                nudgedAgain = true
                                _ = await SystemActions.shared.activateRunningApp(targetApp, reopenIfNeeded: false)
                            }
                            try? await Task.sleep(nanoseconds: 20_000_000)
                        }
                        let requiresVerifiedFocus = (parsedLocal != nil || RuntimeState.shared.config.brainMode != .claudeCode)
                        if !restored && requiresVerifiedFocus {
                            RuntimeState.shared.showReply(
                                title: "Command Cancelled",
                                body: "Could not restore focus to \(targetName). Click that window and retry.",
                                accentHex: "#EF4444",
                                autoHideSeconds: 8.0,
                                isError: true
                            )
                            return
                        }
                    } else if parsedLocal != nil || RuntimeState.shared.config.brainMode != .claudeCode {
                        RuntimeState.shared.showReply(
                            title: "Command Cancelled",
                            body: "No target window is open on this Space. Focus a window and retry.",
                            accentHex: "#EF4444",
                            autoHideSeconds: 8.0,
                            isError: true
                        )
                        return
                    }
                    self?.onSubmit?(trimmed)
                }
            },
            onVoice: { [weak self] in
                self?.hide(restoreFocus: true)
                self?.onSwitchToVoice?()
            },
            onDismiss: { [weak self] in
                self?.hide(restoreFocus: true)
            }
        )
        p.contentView = FirstMouseHostingView(rootView: view)
        panel = p
        return p
    }

    public static func isFocusIndependentCommand(_ prompt: String) -> Bool {
        guard let local = LocalCommandRouter.parse(prompt) else { return false }
        switch local {
        case .stop, .clearOverlays, .openApp, .openURL, .openFolder:
            return true
        case .tileWindow, .scroll, .scrollAgain, .hotkey, .clickAtPointer, .undo, .typeText:
            return false
        }
    }
}

private struct CommandBarView: View {
    @ObservedObject var model: CommandBarModel
    let onSubmit: (String) -> Void
    let onVoice: () -> Void
    let onDismiss: () -> Void
    @FocusState private var isFocused: Bool

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "bolt.circle.fill")
                .font(.system(size: 20))
                .foregroundStyle(Color(hex: "#38BDF8"))

            TextField("Ask Glider or Claude Code (Return to run, Esc to close)...", text: $model.input)
                .textFieldStyle(.plain)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(.white)
                .focused($isFocused)
                .onSubmit { onSubmit(model.input) }
                .onKeyPress(.escape) {
                    onDismiss()
                    return .handled
                }
                .onKeyPress(.upArrow) {
                    model.stepUp()
                    return .handled
                }
                .onKeyPress(.downArrow) {
                    model.stepDown()
                    return .handled
                }

            Button(action: onVoice) {
                Image(systemName: "mic.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(8)
                    .background(Circle().fill(Color(hex: "#38BDF8").opacity(0.85)))
            }
            .buttonStyle(.plain)
            .help("Switch to Voice (Ctrl+Option+V)")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .background(
            RoundedRectangle(cornerRadius: 16)
                .fill(Color(red: 0.08, green: 0.09, blue: 0.14).opacity(0.95))
                .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color(hex: "#38BDF8").opacity(0.55), lineWidth: 1.2))
        )
        .shadow(color: .black.opacity(0.42), radius: 18, y: 8)
        .onAppear { isFocused = true }
        .onChange(of: model.focusTrigger) { _, _ in
            isFocused = false
            DispatchQueue.main.async { isFocused = true }
        }
    }
}
