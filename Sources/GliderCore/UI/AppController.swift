import AppKit
import Combine
import SwiftUI

private final class KeyableSettingsPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

@MainActor
public final class AppController: NSObject, NSApplicationDelegate, NSWindowDelegate {
    public static let shared = AppController()

    private var statusItem: NSStatusItem?
    private var popover: NSPopover?
    private var contextMenu: NSMenu?
    private var commandBarMenuItem: NSMenuItem?
    private var voiceMenuItem: NSMenuItem?
    private var settingsWindow: KeyableSettingsPanel?
    private var onboardingWindow: KeyableSettingsPanel?
    private var ipcServer: IPCServer?
    private var activeCommandTask: Task<Void, Never>?
    private var cancellables: Set<AnyCancellable> = []
    private var lastAppliedExcludedApps: Set<String> = []
    private var isStopping = false
    private var openedSettingsForPermissions = false
    private var cachedVoicePermissions: (mic: Bool, speech: Bool) = (false, false)
    public private(set) var lastExternalApp: NSRunningApplication?

    private override init() {
        super.init()
    }

    public func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        if let front = NSWorkspace.shared.frontmostApplication,
           front.bundleIdentifier != PrivacyShield.selfBundleID,
           !front.isTerminated {
            lastExternalApp = front
        }

        // Apply smart Push-to-Talk default if user hasn't customized it yet.
        if RuntimeState.shared.config.pushToTalkKeyCode == 49 && RuntimeState.shared.config.pushToTalkModifiers == 4096 {
            let def = HardwareGuard.defaultPushToTalkShortcut()
            HardwareGuard.shared.configurePushToTalk(keyCode: def.keyCode, carbonModifiers: def.carbonModifiers)
        } else {
            HardwareGuard.shared.configurePushToTalk(
                keyCode: RuntimeState.shared.config.pushToTalkKeyCode,
                carbonModifiers: RuntimeState.shared.config.pushToTalkModifiers
            )
        }
        HardwareGuard.shared.setExecutionMode(RuntimeState.shared.config.executionMode)
        HardwareGuard.shared.setPointerTolerance(RuntimeState.shared.config.pointerTolerance)

        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didActivateApplicationNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] note in
                guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      app.bundleIdentifier != PrivacyShield.selfBundleID,
                      !app.isTerminated else { return }
                self?.lastExternalApp = app
            }
            .store(in: &cancellables)

        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didLaunchApplicationNotification)
            .merge(with: NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didUnhideApplicationNotification))
            .receive(on: RunLoop.main)
            .sink { note in
                guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
                let excluded = RuntimeState.shared.config.excludedAppSet
                if PrivacyShield.isAppExcluded(
                    appName: app.localizedName ?? "",
                    bundleID: app.bundleIdentifier ?? "",
                    userExcluded: excluded
                ) {
                    Task { await ScreenStream.shared.refreshExclusionFilterIfNeeded(excludedApps: excluded) }
                }
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .receive(on: RunLoop.main)
            .sink { _ in
                let excluded = RuntimeState.shared.config.excludedAppSet
                Task { await ScreenStream.shared.handleScreenParametersChanged(excludedApps: excluded) }
            }
            .store(in: &cancellables)

        setupMenuBar()
        lastAppliedExcludedApps = RuntimeState.shared.config.excludedAppSet

        AgentCursorOverlayController.shared.start(state: .shared)
        OverlayCanvasController.shared.start(state: .shared)
        ReplyPanelController.shared.start(state: .shared)
        StatusPillController.shared.start(state: .shared)

        CommandBarController.shared.onSubmit = { [weak self] prompt in
            self?.dispatchUserCommand(prompt)
        }
        CommandBarController.shared.onSwitchToVoice = {
            Task { await VoiceEngine.shared.enableVoiceMode() }
        }

        VoiceEngine.shared.onCommandCommitted = { [weak self] transcript in
            self?.dispatchUserCommand(transcript)
        }
        VoiceEngine.shared.onVoiceStopDetected = { [weak self] in
            self?.emergencyStop(reason: "Voice stop command", latchHumanPause: true)
        }

        HardwareGuard.shared.onHumanTakeover = { [weak self] reason in
            Task { @MainActor in self?.handleHumanTakeover(reason: reason) }
        }
        HardwareGuard.shared.onEmergencyStop = { [weak self] reason in
            Task { @MainActor in self?.emergencyStop(reason: reason, latchHumanPause: true) }
        }
        HardwareGuard.shared.onClearAnnotations = {
            Task { @MainActor in
                SpeechSynthesizer.shared.stopSpeaking()
                RuntimeState.shared.clearAnnotations()
            }
        }
        HardwareGuard.shared.onPrimaryShortcutTap = {
            Task { @MainActor in StatusPillController.shared.toggleInput() }
        }
        HardwareGuard.shared.onPushToTalkDown = {
            Task { @MainActor in await VoiceEngine.shared.startPushToTalk() }
        }
        HardwareGuard.shared.onPushToTalkUp = {
            Task { @MainActor in await VoiceEngine.shared.stopPushToTalk() }
        }
        HardwareGuard.shared.onToggleCommandBar = {
            Task { @MainActor in CommandBarController.shared.toggle() }
        }
        HardwareGuard.shared.onToggleVoice = {
            Task { @MainActor in VoiceEngine.shared.toggleListening() }
        }
        HardwareGuard.shared.onHumanClick = { pt in
            Task { @MainActor in RuntimeState.shared.advanceGuideIfClicked(at: pt) }
        }
        HardwareGuard.shared.installGlobalHotKeys()
        updateMenuBarHotKeyLabels()
        HardwareGuard.shared.start()

        RuntimeState.shared.$config
            .map(\.excludedAppSet)
            .removeDuplicates()
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] newExcluded in
                guard let self, newExcluded != self.lastAppliedExcludedApps else { return }
                self.lastAppliedExcludedApps = newExcluded
                Task { await ScreenStream.shared.updateExcludedApps(newExcluded) }
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.refreshPermissions(includeVoiceAuth: true) }
            .store(in: &cancellables)

        Timer.publish(every: 2.0, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in
                guard let self else { return }
                let perms = RuntimeState.shared.permissions
                if !perms.accessibility || !perms.screenRecording {
                    self.refreshPermissions(includeVoiceAuth: false)
                }
            }
            .store(in: &cancellables)

        startLiveIPCServer()
        refreshPermissions(includeVoiceAuth: true)
        ReadinessReporter.writeSnapshot(
            config: RuntimeState.shared.config,
            permissions: RuntimeState.shared.permissions,
            ipcAlive: ipcServer != nil
        )

        if !RuntimeState.shared.config.hasCompletedOnboarding {
            openOnboardingWindow()
        } else if !RuntimeState.shared.permissions.accessibility {
            _ = AccessibilityTree.shared.isTrusted(prompt: true)
            openSettingsWindow(forPermissionPrompt: true)
        }
        RuntimeState.shared.log("Glider ready (Brain: \(RuntimeState.shared.config.brainMode.displayName), Mode: \(RuntimeState.shared.config.executionMode.displayName))")

        // Preload local Parakeet TDT v3 CoreML model if already on disk so first dictation has zero compile stall.
        if ParakeetEngine.hasLocalParakeetModel() {
            Task.detached(priority: .utility) {
                await ParakeetEngine.shared.preloadIfAvailable()
            }
        }
    }

    public func applicationWillTerminate(_ notification: Notification) {
        ipcServer?.stop()
        SpeechSynthesizer.shared.stopSpeaking()
        HardwareGuard.shared.uninstallGlobalHotKeys()
        HardwareGuard.shared.stop()
        Task {
            await LiveSessionManager.shared.stop(reason: "App quit")
            await ScreenStream.shared.stop()
        }
    }

    public func refreshPermissions(includeVoiceAuth: Bool = true) {
        let axGranted = AccessibilityTree.shared.isTrusted(prompt: false)
        let screenGranted = ScreenStream.shared.hasPermission()
        if axGranted && !HardwareGuard.shared.isTapActive {
            HardwareGuard.shared.ensureStarted()
        }
        if includeVoiceAuth {
            cachedVoicePermissions = VoiceEngine.permissionStatus()
        }
        let voice = cachedVoicePermissions
        updateMenuBarHotKeyLabels()
        RuntimeState.shared.permissions = PermissionSnapshot(
            accessibility: axGranted,
            screenRecording: screenGranted,
            microphone: voice.mic,
            speechRecognition: voice.speech,
            eventTapActive: HardwareGuard.shared.isTapActive,
            hotKeyWarning: HardwareGuard.shared.hotKeyWarning
        )
        ReadinessReporter.writeSnapshot(
            config: RuntimeState.shared.config,
            permissions: RuntimeState.shared.permissions,
            ipcAlive: ipcServer != nil
        )
        if openedSettingsForPermissions && axGranted && screenGranted {
            openedSettingsForPermissions = false
            settingsWindow?.close()
            RuntimeState.shared.clearReply()
            restoreLastExternalAppIfNeeded()
        }
    }

    public func resumeFromHumanPause() {
        HardwareGuard.shared.clearHumanPauseLatch()
        RuntimeState.shared.clearHumanPause()
        RuntimeState.shared.showReply(title: "Resumed", body: "Motor execution unlocked.", accentHex: "#10B981", autoHideSeconds: 2.0)
        if RuntimeState.shared.isVoiceModeEnabled {
            Task { await VoiceEngine.shared.resumeIfVoiceModeEnabled() }
        }
    }

    public func handleBlockerAction(_ action: BlockerRecoveryAction) {
        let failedPrompt = RuntimeState.shared.blockerCard?.failedPrompt
        RuntimeState.shared.clearBlocker()
        switch action {
        case .retry:
            if let failedPrompt, !failedPrompt.isEmpty {
                submitTextCommand(failedPrompt, attachedImage: nil)
            }
        case .switchToGuide:
            RuntimeState.shared.config.executionMode = .guide
            if let failedPrompt, !failedPrompt.isEmpty {
                submitTextCommand(failedPrompt, attachedImage: nil)
            } else {
                RuntimeState.shared.showReply(title: "Guide Mode", body: "Switched to read-only Guide mode.", accentHex: "#38BDF8", autoHideSeconds: 3)
            }
        case .openSettings(let tab):
            RuntimeState.shared.selectedSettingsTab = tab
            openSettingsWindow(forPermissionPrompt: false)
        case .openSystemPrivacy(let pane):
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
                NSWorkspace.shared.open(url)
            }
        case .cancel:
            break
        }
    }

    public func dispatchUserCommand(_ rawPrompt: String) {
        submitTextCommand(rawPrompt, attachedImage: nil)
    }

    public func submitTextCommand(_ rawPrompt: String, attachedImage: AttachedImageDraft? = nil) {
        let prompt = rawPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty || attachedImage != nil else { return }
        let effectivePrompt = prompt.isEmpty ? "Explain and help with this image." : prompt
        SpeechSynthesizer.shared.stopSpeaking()
        refreshPermissions()
        HardwareGuard.shared.clearHumanPauseLatch()
        RuntimeState.shared.clearHumanPause()
        RuntimeState.shared.clearBlocker()
        RuntimeState.shared.clearStepTimeline()
        RuntimeState.shared.clearAnnotations()
        RuntimeState.shared.hideOverlayCursor(immediate: true)
        RuntimeState.shared.lastUserPrompt = effectivePrompt

        // If Live Mode is active, route typed text and any attached image straight into the Live session.
        if LiveSessionManager.shared.isRunning {
            Task {
                if let img = attachedImage {
                    await LiveSessionManager.shared.sendAnnotatedFrame(jpegData: img.jpegData, caption: effectivePrompt)
                } else {
                    await LiveSessionManager.shared.sendTypedPrompt(effectivePrompt)
                }
            }
            return
        }

        let start = Date()
        let activeMode = RuntimeState.shared.config.executionMode

        if attachedImage == nil, let local = LocalCommandRouter.parse(effectivePrompt) {
            if case .stop = local {
                emergencyStop(reason: "Stopped by command", latchHumanPause: false)
                return
            }
            let localNeedsAX: Bool
            switch local {
            case .stop, .clearOverlays, .openApp, .openURL, .openFolder:
                localNeedsAX = false
            case .undo, .tileWindow, .scroll, .scrollAgain, .hotkey, .clickAtPointer, .typeText:
                localNeedsAX = (activeMode != .dryRun && activeMode != .guide)
            }
            if localNeedsAX && !RuntimeState.shared.permissions.accessibility {
                promptForMissingAccessibility(failedPrompt: effectivePrompt)
                return
            }
            activeCommandTask?.cancel()
            let stopEpochAtLaunch = HardwareGuard.shared.currentStopEpoch
            activeCommandTask = Task {
                await BatchExecutor.shared.resetForNewUserCommand()
                guard !Task.isCancelled, HardwareGuard.shared.currentStopEpoch == stopEpochAtLaunch else { return }
                let outcome = await LocalCommandRouter.executeWithStatus(local)
                if Task.isCancelled || HardwareGuard.shared.currentStopEpoch != stopEpochAtLaunch { return }
                let elapsedSec = Date().timeIntervalSince(start)
                let elapsed = Int(elapsedSec * 1000)
                TaskAndHistoryStore.shared.recordHistory(
                    prompt: effectivePrompt,
                    reply: outcome.message,
                    mode: activeMode,
                    provider: "instant",
                    ok: outcome.ok,
                    durationMs: elapsed
                )
                RuntimeState.shared.refreshTasksAndHistory()
                RuntimeState.shared.hideOverlayCursor(immediate: true)
                if outcome.ok {
                    RuntimeState.shared.markCommandCompleted(durationSeconds: elapsedSec, status: "Done")
                } else {
                    RuntimeState.shared.phase = .error
                    RuntimeState.shared.statusText = "Failed"
                }
                RuntimeState.shared.showReply(
                    title: outcome.ok ? "Instant Action" : "Action Failed",
                    body: outcome.message,
                    accentHex: outcome.ok ? "#38BDF8" : "#EF4444",
                    autoHideSeconds: outcome.ok ? 3.0 : nil,
                    isError: !outcome.ok,
                    speakIfEnabled: outcome.ok
                )
                SoundFeedback.play(outcome.ok ? .complete : .error)
                await VoiceEngine.shared.resumeIfVoiceModeEnabled()
            }
            return
        }

        if activeMode != .dryRun && activeMode != .guide && RuntimeState.shared.config.brainMode != .demo && !RuntimeState.shared.permissions.accessibility {
            promptForMissingAccessibility(failedPrompt: effectivePrompt)
            return
        }

        activeCommandTask?.cancel()
        activeCommandTask = Task {
            await BatchExecutor.shared.resetForNewUserCommand()
            let cfg = RuntimeState.shared.config
            RuntimeState.shared.phase = .thinking
            RuntimeState.shared.statusText = "Working on: \(effectivePrompt.prefix(38))"

            let result = await DirectModelClient.runPrompt(
                prompt: effectivePrompt,
                config: cfg,
                attachedImage: attachedImage
            )

            if Task.isCancelled { return }
            let elapsedSec = Date().timeIntervalSince(start)
            let elapsed = Int(elapsedSec * 1000)
            TaskAndHistoryStore.shared.recordHistory(
                prompt: effectivePrompt,
                reply: result.reply,
                mode: cfg.executionMode,
                provider: cfg.brainMode.rawValue,
                ok: result.ok,
                durationMs: elapsed
            )
            RuntimeState.shared.refreshTasksAndHistory()
            RuntimeState.shared.hideOverlayCursor(immediate: true)
            RuntimeState.shared.finishStepTimeline()
            if result.ok {
                RuntimeState.shared.markCommandCompleted(durationSeconds: elapsedSec, status: "Done")
            } else {
                RuntimeState.shared.phase = .error
                RuntimeState.shared.statusText = "Failed"
                if result.reply.localizedCaseInsensitiveContains("external data disclosure") {
                    RuntimeState.shared.showBlocker(BlockerCardState(
                        title: "External Disclosure Required",
                        reason: result.reply,
                        actions: [.openSettings(tab: "models"), .cancel],
                        failedPrompt: effectivePrompt
                    ))
                }
            }
            RuntimeState.shared.showReply(
                title: result.ok ? "Glider" : "Error",
                body: result.reply,
                accentHex: result.ok ? "#38BDF8" : "#EF4444",
                autoHideSeconds: result.ok ? 8.0 : 12.0,
                isError: !result.ok,
                speakIfEnabled: result.ok
            )
            SoundFeedback.play(result.ok ? .complete : .error)
            await VoiceEngine.shared.resumeIfVoiceModeEnabled()
        }
    }

    public func emergencyStop(reason: String, latchHumanPause: Bool = true) {
        guard !isStopping else { return }
        isStopping = true
        defer { isStopping = false }

        activeCommandTask?.cancel()
        activeCommandTask = nil
        SpeechSynthesizer.shared.stopSpeaking()
        VoiceEngine.shared.cancelPushToTalk()
        HardwareGuard.shared.markStopped(latchHumanPause: latchHumanPause)
        if latchHumanPause {
            RuntimeState.shared.isHumanPaused = true
        }
        InputDriver.shared.releaseAllModifiersAndButtons()
        SafetyGate.shared.resolveInteractiveApproval(approved: false, rememberForSession: false, bypassDebounce: true)
        RuntimeState.shared.hideOverlayCursor(immediate: true)
        RuntimeState.shared.clearAnnotations()
        RuntimeState.shared.stopGuide()
        RuntimeState.shared.clearBlocker()
        RuntimeState.shared.isStreamingReply = false
        ScreenPenOverlayController.shared.deactivate()
        OverlayCanvasController.shared.closeAllPanels()
        Task { await BatchExecutor.shared.stopAndClear(clearHumanPauseLatch: !latchHumanPause) }
        Task { await ClaudeCodeRunner.shared.cancelActive() }
        Task { await CodexPlanRunner.shared.cancelActive() }
        Task { await LiveSessionManager.shared.stop(reason: reason) }
        Task { await VoiceEngine.shared.disableVoiceMode(commitPending: false) }
        RuntimeState.shared.showReply(title: "Stopped", body: reason, accentHex: "#FB923C", autoHideSeconds: 2.5)
    }

    private func handleHumanTakeover(reason: String) {
        activeCommandTask?.cancel()
        activeCommandTask = nil
        SpeechSynthesizer.shared.stopSpeaking()
        VoiceEngine.shared.cancelPushToTalk()
        ScreenPenOverlayController.shared.deactivate()
        InputDriver.shared.releaseAllModifiersAndButtons()
        Task { await ClaudeCodeRunner.shared.cancelActive() }
        Task { await CodexPlanRunner.shared.cancelActive() }
        Task { await VoiceEngine.shared.disableVoiceMode(commitPending: false) }
        RuntimeState.shared.markUserTookControl(reason: reason)
    }

    private func startLiveIPCServer() {
        let server = IPCServer(
            onClientDisconnected: { ctx in
                Task { await BatchExecutor.shared.cancelClient(clientID: ctx.clientID) }
            },
            contextualHandler: { requestData, ctx in
                await MCPServer.handleRequest(requestData, interactiveGUI: true, connectionContext: ctx)
            }
        )
        do {
            try server.start()
            ipcServer = server
            RuntimeState.shared.log("Live MCP IPC socket ready")
        } catch {
            RuntimeState.shared.log("IPC server failed: \(error.localizedDescription)")
        }
    }

    private func promptForMissingAccessibility(failedPrompt: String? = nil) {
        _ = AccessibilityTree.shared.isTrusted(prompt: true)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
        openSettingsWindow(forPermissionPrompt: true)
        RuntimeState.shared.showBlocker(BlockerCardState(
            title: "Accessibility Permission Required",
            reason: "Enable Glider in System Settings > Privacy & Security > Accessibility (and Screen Recording), then retry.",
            actions: [.openSystemPrivacy(pane: "Privacy_Accessibility"), .openSettings(tab: "control"), .retry, .cancel],
            failedPrompt: failedPrompt
        ))
        SoundFeedback.play(.error)
    }

    private func setupMenuBar() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let btn = item.button {
            let img = NSImage(systemSymbolName: "cursorarrow.motionlines", accessibilityDescription: "Glider")
            img?.isTemplate = true
            btn.image = img
            btn.target = self
            btn.action = #selector(statusItemClicked(_:))
            btn.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }

        let pop = NSPopover()
        pop.behavior = .transient
        pop.contentViewController = NSHostingController(rootView: PopoverView(state: .shared))
        popover = pop

        let menu = NSMenu()
        commandBarMenuItem = menu.addItem(withTitle: "Open Text Pill", action: #selector(openBarAction), keyEquivalent: "")
        voiceMenuItem = menu.addItem(withTitle: "Toggle Voice Mode", action: #selector(toggleVoiceAction), keyEquivalent: "")
        menu.addItem(withTitle: "Screen-Pen (Circle Region)", action: #selector(toggleScreenPenAction), keyEquivalent: "")
        updateMenuBarHotKeyLabels()
        menu.addItem(.separator())
        menu.addItem(withTitle: "Stop All Actions (Esc×2)", action: #selector(stopAction), keyEquivalent: "")
        menu.addItem(withTitle: "Undo Last Batch", action: #selector(undoAction), keyEquivalent: "")
        menu.addItem(withTitle: "Clear Screen Overlays", action: #selector(clearOverlaysAction), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Copy Claude Code MCP Config", action: #selector(copyMCPAction), keyEquivalent: "")
        menu.addItem(withTitle: "Onboarding...", action: #selector(openOnboardingAction), keyEquivalent: "")
        menu.addItem(withTitle: "Settings...", action: #selector(openSettingsAction), keyEquivalent: ",")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Glider", action: #selector(quitAction), keyEquivalent: "q")
        for m in menu.items { m.target = self }
        contextMenu = menu
        statusItem = item
    }

    @objc private func statusItemClicked(_ sender: AnyObject?) {
        guard let btn = statusItem?.button else { return }
        if NSApp.currentEvent?.type == .rightMouseUp, let menu = contextMenu {
            statusItem?.menu = menu
            btn.performClick(nil)
            statusItem?.menu = nil
            return
        }
        if let pop = popover {
            if pop.isShown {
                pop.performClose(sender)
            } else {
                pop.show(relativeTo: btn.bounds, of: btn, preferredEdge: .minY)
            }
        }
    }

    public func closePopover() {
        popover?.performClose(nil)
    }

    public func openSettingsWindowExternal() {
        openSettingsWindow(forPermissionPrompt: false)
    }

    public func openOnboardingWindow() {
        if let win = onboardingWindow {
            NSApp.activate(ignoringOtherApps: true)
            win.orderFrontRegardless()
            win.makeKeyAndOrderFront(nil)
            return
        }
        let win = KeyableSettingsPanel(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 430),
            styleMask: [.titled, .closable, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        win.title = "Welcome to Glider"
        win.isReleasedWhenClosed = false
        win.hidesOnDeactivate = false
        win.level = .floating
        win.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        win.center()
        win.contentView = NSHostingView(rootView: OnboardingView(state: .shared) { [weak win] in
            win?.close()
        })
        onboardingWindow = win
        NSApp.activate(ignoringOtherApps: true)
        win.orderFrontRegardless()
        win.makeKeyAndOrderFront(nil)
    }

    private func updateMenuBarHotKeyLabels() {
        commandBarMenuItem?.title = HardwareGuard.shared.commandBarHotKeyRegistered
            ? "Open Text Pill (⌃⌥T)"
            : "Open Text Pill (Shortcut conflict, see Settings)"
        voiceMenuItem?.title = HardwareGuard.shared.voiceHotKeyRegistered
            ? "Toggle Voice Mode (⌃⌥V)"
            : "Toggle Voice Mode (Shortcut conflict, see Settings)"
    }

    @objc private func openBarAction() { CommandBarController.shared.show() }
    @objc private func toggleVoiceAction() { VoiceEngine.shared.toggleListening() }
    @objc private func toggleScreenPenAction() { ScreenPenOverlayController.shared.toggle() }
    @objc private func stopAction() { emergencyStop(reason: "Stopped from menu bar", latchHumanPause: true) }
    @objc private func undoAction() {
        Task {
            let msg = await BatchExecutor.shared.executeUndo()
            RuntimeState.shared.showReply(title: "Undo", body: msg, autoHideSeconds: 3)
        }
    }
    @objc private func clearOverlaysAction() {
        RuntimeState.shared.clearAnnotations()
        RuntimeState.shared.stopGuide()
        RuntimeState.shared.clearReply()
        RuntimeState.shared.clearBlocker()
        RuntimeState.shared.clearStepTimeline()
        RuntimeState.shared.hideOverlayCursor(immediate: true)
        ScreenPenOverlayController.shared.deactivate()
        OverlayCanvasController.shared.closeAllPanels()
        StatusPillController.shared.dismissImmediately()
    }
    @objc private func copyMCPAction() {
        _ = SystemActions.shared.setClipboard(MCPServer.configSnippet())
        RuntimeState.shared.showReply(title: "MCP Config Copied", body: "Paste into your Claude Code MCP settings.", autoHideSeconds: 3)
    }
    @objc private func openOnboardingAction() { openOnboardingWindow() }
    @objc private func openSettingsAction() { openSettingsWindow(forPermissionPrompt: false) }

    private func restoreLastExternalAppIfNeeded() {
        if let app = lastExternalApp, !app.isTerminated {
            _ = SystemActions.activateApplicationOnMain(app)
        } else if NSApp.isActive {
            NSApp.deactivate()
        }
    }

    public func windowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSWindow, closing === settingsWindow else { return }
        restoreLastExternalAppIfNeeded()
    }

    private func openSettingsWindow(forPermissionPrompt: Bool) {
        openedSettingsForPermissions = forPermissionPrompt
        if let win = settingsWindow {
            NSApp.activate(ignoringOtherApps: true)
            win.orderFrontRegardless()
            win.makeKeyAndOrderFront(nil)
            return
        }
        let win = KeyableSettingsPanel(
            contentRect: NSRect(x: 0, y: 0, width: 670, height: 575),
            styleMask: [.titled, .closable, .miniaturizable, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        win.title = "Glider Settings"
        win.isReleasedWhenClosed = false
        win.hidesOnDeactivate = false
        win.becomesKeyOnlyIfNeeded = false
        win.level = .floating
        win.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        win.delegate = self
        win.center()
        win.contentView = NSHostingView(rootView: SettingsView(state: .shared))
        settingsWindow = win
        NSApp.activate(ignoringOtherApps: true)
        win.orderFrontRegardless()
        win.makeKeyAndOrderFront(nil)
    }
    @objc private func quitAction() { NSApp.terminate(nil) }
}
