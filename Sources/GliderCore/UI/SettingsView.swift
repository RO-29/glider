import AppKit
import AVFoundation
import Combine
import Speech
import SwiftUI

private enum PrivacyPrompt {
    static func microphone() {
        AVCaptureDevice.requestAccess(for: .audio) { _ in
            Task { @MainActor in AppController.shared.refreshPermissions() }
        }
    }

    static func speech() {
        SFSpeechRecognizer.requestAuthorization { _ in
            Task { @MainActor in AppController.shared.refreshPermissions() }
        }
    }
}

public struct SettingsView: View {
    @ObservedObject var state: RuntimeState
    @State private var keyInputs: [SecretSlot: String] = [:]
    @State private var keySavedStatus: [SecretSlot: Bool] = [:]
    @State private var keychainError: String? = nil
    @State private var copiedBanner: Bool = false
    @State private var diagCopiedBanner: Bool = false
    @State private var newNoteApp: String = ""
    @State private var newNoteText: String = ""
    @State private var notesRevision: Int = 0
    @State private var isTestingModel: Bool = false
    @State private var modelTestResult: (ok: Bool, message: String)? = nil
    @State private var armedClearTarget: String? = nil
    @State private var clearArmTask: Task<Void, Never>? = nil

    public init(state: RuntimeState = .shared) {
        self.state = state
    }

    public var body: some View {
        TabView(selection: $state.selectedSettingsTab) {
            controlTab
                .tabItem { Label("Control", systemImage: "cursorarrow.motionlines") }
                .tag("control")
            modelsTab
                .tabItem { Label("Models & Live", systemImage: "cpu") }
                .tag("models")
            voiceTab
                .tabItem { Label("Voice", systemImage: "waveform") }
                .tag("voice")
            privacyTab
                .tabItem { Label("Privacy & Notes", systemImage: "shield.lefthalf.filled") }
                .tag("privacy")
            diagnosticsTab
                .tabItem { Label("Diagnostics", systemImage: "list.bullet.rectangle") }
                .tag("diagnostics")
        }
        .frame(width: 650, height: 550)
        .padding(12)
        .onAppear {
            AppController.shared.refreshPermissions()
            loadAllKeychainStatus()
        }
        .onDisappear {
            clearArmTask?.cancel()
            armedClearTarget = nil
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            AppController.shared.refreshPermissions()
        }
    }

    private var controlTab: some View {
        let permsOK = state.permissions.accessibility && state.permissions.eventTapActive && state.permissions.screenRecording
        return Form {
            Section {
                Picker("Default Mode", selection: $state.config.executionMode) {
                    ForEach(ExecutionMode.allCases, id: \.self) { m in
                        Text(m.displayName).tag(m)
                    }
                }
                .pickerStyle(.segmented)
                Text(state.config.executionMode.shortSummary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Toggle("Allow Drive mode (hands-free full pointer & keyboard control)", isOn: $state.config.allowDriveMode)
                Picker("Pointer Tolerance", selection: $state.config.pointerTolerance) {
                    ForEach(PointerTolerance.allCases, id: \.self) { t in
                        Text(t.displayName).tag(t)
                    }
                }
                Picker("Mouse Speed", selection: $state.config.cursorSpeed) {
                    ForEach(CursorSpeed.allCases, id: \.self) { s in
                        Text(s.displayName).tag(s)
                    }
                }
                Toggle("Show animated agent cursor & click ripples", isOn: $state.config.showCursorOverlay)
                Toggle("Subtle sound cues", isOn: $state.config.soundCuesEnabled)
            } header: {
                sectionHeader("Execution Mode & Pointer Control", badge: state.config.executionMode.displayName, tint: .blue)
            }

            Section("Shortcuts") {
                LabeledContent("Primary Shortcut (Tap to Type / Hold to Talk)") {
                    ShortcutRecorderView(
                        keyCode: $state.config.pushToTalkKeyCode,
                        carbonModifiers: $state.config.pushToTalkModifiers
                    ) {
                        HardwareGuard.shared.configurePushToTalk(
                            keyCode: state.config.pushToTalkKeyCode,
                            carbonModifiers: state.config.pushToTalkModifiers
                        )
                    }
                }
                Text("Tap primary shortcut to type · Hold to talk · Text Pill: ⌃⌥T · Voice: ⌃⌥V · Clear: Esc · Stop All: Esc×2 or ⌥Esc")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                permissionRow("Accessibility", granted: state.permissions.accessibility) {
                    _ = AccessibilityTree.shared.isTrusted(prompt: true)
                    openSystemPane("x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
                }
                permissionRow("Takeover Event Tap (Input Monitoring)", granted: state.permissions.eventTapActive, buttonTitle: "Restart") {
                    HardwareGuard.shared.stop()
                    HardwareGuard.shared.ensureStarted()
                    if !HardwareGuard.shared.isTapActive {
                        openSystemPane("x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent")
                    }
                    AppController.shared.refreshPermissions()
                }
                permissionRow("Screen Recording", granted: state.permissions.screenRecording) {
                    _ = ScreenStream.shared.requestPermission()
                    openSystemPane("x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
                }
                HStack {
                    Button("Refresh Status") { AppController.shared.refreshPermissions() }
                    Spacer()
                    Button("Run Onboarding Preview") { AppController.shared.openOnboardingWindow() }
                }
            } header: {
                sectionHeader("Permissions & Guard Health", badge: permsOK ? "Permissions OK" : "Action Needed", tint: permsOK ? .green : .orange)
            }
        }
        .formStyle(.grouped)
    }

    private var modelsTab: some View {
        let egress = EgressDisclosure.describe(for: state.config, liveActive: state.isLiveModeActive)
        let modelBadge = modelReadinessBadge()
        return Form {
            Section {
                Picker("Provider", selection: $state.config.brainMode) {
                    ForEach(BrainMode.allCases, id: \.self) { m in
                        Text(m.displayName).tag(m)
                    }
                }
                .onChange(of: state.config.brainMode) { _, _ in
                    modelTestResult = nil
                }

                LabeledContent("Data Egress") {
                    Text(egress.menuBadgeText)
                        .font(.caption.bold())
                        .foregroundStyle(egress.leavesMac ? .orange : .green)
                }

                switch state.config.brainMode {
                case .demo:
                    Text("Offline scripted Demo mode runs with zero API keys and zero network traffic.")
                        .font(.caption).foregroundStyle(.secondary)
                case .claudeCode:
                    let detected = ClaudeCodeRunner.resolveClaudeBinary(configuredPath: state.config.claudeCLIPath)
                    LabeledContent("Claude CLI") {
                        Text(detected ?? "Not found")
                            .foregroundStyle(detected == nil ? .red : .green)
                            .font(.caption.monospaced())
                    }
                    TextField("Custom Claude CLI Path (optional)", text: $state.config.claudeCLIPath)
                    TextField("Claude Model (e.g. sonnet, opus)", text: $state.config.claudeModel)
                case .chatgptPlan:
                    let detected = CodexPlanRunner.resolveCodexBinary(configuredPath: state.config.chatgptCLIPath)
                    LabeledContent("Codex CLI (ChatGPT Plan)") {
                        Text(detected ?? "Not found (run `codex login`)")
                            .foregroundStyle(detected == nil ? .red : .green)
                            .font(.caption.monospaced())
                    }
                    TextField("Custom Codex CLI Path (optional)", text: $state.config.chatgptCLIPath)
                    TextField("Model Override (blank = plan default)", text: $state.config.chatgptModel)
                case .anthropic:
                    TextField("Anthropic Model", text: $state.config.anthropicModel)
                    keychainFieldRow(label: "Anthropic API Key", slot: .anthropic)
                case .openai:
                    TextField("OpenAI Model", text: $state.config.openaiModel)
                    keychainFieldRow(label: "OpenAI API Key", slot: .openai)
                case .gemini:
                    TextField("Gemini Model", text: $state.config.geminiModel)
                    keychainFieldRow(label: "Gemini API Key", slot: .gemini)
                case .openrouter:
                    TextField("OpenRouter Model", text: $state.config.openrouterModel)
                    keychainFieldRow(label: "OpenRouter API Key", slot: .openrouter)
                case .deepseek:
                    TextField("DeepSeek Model", text: $state.config.deepseekModel)
                    keychainFieldRow(label: "DeepSeek API Key", slot: .deepseek)
                case .ollama:
                    TextField("Ollama Endpoint URL", text: $state.config.ollamaEndpointURL)
                    TextField("Ollama Model (e.g. qwen3-vl:4b)", text: $state.config.ollamaModel)
                    keychainFieldRow(label: "Ollama API Key (optional)", slot: .ollama)
                case .customOpenAI:
                    TextField("Endpoint URL", text: $state.config.customEndpointURL)
                    TextField("Model Name", text: $state.config.customModel)
                    keychainFieldRow(label: "Custom API Key (optional)", slot: .custom)
                }

                HStack(spacing: 10) {
                    Button(isTestingModel ? "Testing..." : "Test Model") {
                        runModelTest()
                    }
                    .disabled(isTestingModel)

                    if isTestingModel {
                        ProgressView()
                            .controlSize(.small)
                    } else if let res = modelTestResult {
                        Label(res.message, systemImage: res.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(res.ok ? .green : .red)
                            .lineLimit(2)
                    }
                    Spacer()
                }

                if EgressDisclosure.requiresExternalConsent(for: state.config) {
                    Button("Accept Data Disclosure for \(state.config.brainMode.displayName)") {
                        state.config.consentedEgressSignature = egress.signature
                        modelTestResult = nil
                    }
                    .buttonStyle(.borderedProminent)
                }
            } header: {
                sectionHeader("Primary Planner Model", badge: modelBadge.label, tint: modelBadge.tint)
            }

            Section("Fast Decision Engine & Live Mode") {
                Picker("Decision Model", selection: $state.config.decisionBackend) {
                    ForEach(DecisionBackend.allCases, id: \.self) { b in
                        Text(b.displayName).tag(b)
                    }
                }
                if state.config.decisionBackend != .local {
                    TextField("Decision Model Override (optional)", text: $state.config.decisionModel)
                }
                Picker("Live Mode Provider", selection: $state.config.liveProvider) {
                    ForEach(LiveProvider.allCases, id: \.self) { lp in
                        Text(lp.displayName).tag(lp)
                    }
                }
                TextField("Live Model ID", text: $state.config.liveModel)
                if state.config.liveProvider != .demo && EgressDisclosure.requiresExternalConsent(for: state.config, liveActive: true) {
                    Button("Accept Live Mode Data Disclosure (\(state.config.liveProvider.displayName))") {
                        state.config.consentedEgressSignature = EgressDisclosure.consentSignature(for: state.config, liveActive: true)
                    }
                    .buttonStyle(.borderedProminent)
                }
            }

            Section("Pointer Lane (VLA / Dexter) & MCP") {
                TextField("Pointer Endpoint URL (https://, wss://, or loopback)", text: $state.config.vlaEndpointURL)
                keychainFieldRow(label: "Pointer API Key (optional)", slot: .vla)
                HStack {
                    Button(copiedBanner ? "Copied MCP JSON" : "Copy Claude Code MCP Config") {
                        _ = SystemActions.shared.setClipboard(MCPServer.configSnippet())
                        copiedBanner = true
                        Task { @MainActor in
                            try? await Task.sleep(nanoseconds: 2_000_000_000)
                            copiedBanner = false
                        }
                    }
                    Spacer()
                    Text("Live IPC: \(IPCPaths.defaultSocketPath())")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            if let err = keychainError {
                Section {
                    Label(err, systemImage: "exclamationmark.octagon.fill")
                        .font(.caption).foregroundStyle(.red)
                }
            }
        }
        .formStyle(.grouped)
    }

    private var voiceTab: some View {
        let localPaths = ParakeetEngine.discoverLocalModels()
        let speechBadge = speechSectionBadge(localPaths: localPaths)
        let speechBackendBinding = Binding<SpeechBackend>(
            get: {
                SpeechBackend.selectableCases.contains(state.config.speechBackend)
                    ? state.config.speechBackend
                    : (localPaths.parakeetDir != nil ? .parakeetLocal : .appleOnDevice)
            },
            set: { newBackend in
                state.config.speechBackend = newBackend
                state.config.speechBackendExplicitlyChosen = true
                if newBackend == .parakeetLocal && localPaths.parakeetDir != nil {
                    Task { await ParakeetEngine.shared.preloadIfAvailable() }
                }
            }
        )
        let customVocabBinding = Binding<String>(
            get: { state.config.customVocabulary.joined(separator: "\n") },
            set: { raw in
                state.config.customVocabulary = CustomWords.parseVocabularyLines(raw)
            }
        )
        return Form {
            Section {
                Picker("Speech Backend", selection: speechBackendBinding) {
                    ForEach(SpeechBackend.selectableCases, id: \.self) { sb in
                        Text(sb.displayName).tag(sb)
                    }
                }

                if state.config.speechBackend == .appleOnDevice && localPaths.parakeetDir != nil {
                    HStack {
                        Label("Parakeet TDT v3 Ready (found local CoreML model)", systemImage: "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.green)
                        Spacer()
                        Button("Switch to Parakeet") {
                            state.config.speechBackend = .parakeetLocal
                            state.config.speechBackendExplicitlyChosen = true
                            Task { await ParakeetEngine.shared.preloadIfAvailable() }
                        }
                        .controlSize(.small)
                    }
                }

                if state.config.speechBackend == .parakeetLocal {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Circle()
                                .fill(parakeetIndicatorColor(localPaths: localPaths))
                                .frame(width: 9, height: 9)
                            Text("Parakeet TDT v3: \(parakeetStatusSummary(localPaths: localPaths))")
                                .font(.caption.bold())
                            Spacer()
                            if case .downloading(let progress, _) = state.parakeetState {
                                ProgressView(value: progress)
                                    .frame(width: 110)
                            } else if localPaths.parakeetDir != nil && !state.parakeetState.isReady && state.parakeetState != .loading {
                                Button("Load Model") {
                                    Task { await ParakeetEngine.shared.preloadIfAvailable() }
                                }
                                .controlSize(.small)
                            } else if localPaths.parakeetDir == nil {
                                Button("Download Parakeet Model") {
                                    Task { await ParakeetEngine.shared.downloadAndLoadModel() }
                                }
                                .controlSize(.small)
                                .buttonStyle(.borderedProminent)
                            }
                        }
                        if let dir = localPaths.parakeetDir {
                            Text("Model path: \(dir.path)")
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        } else {
                            Text("Downloads CoreML Parakeet TDT v3 and Silero VAD (~650 MB) to ~/Library/Application Support/Glider/models.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                if state.config.speechBackend == .whisperLocal {
                    TextField("Loopback Whisper URL (127.0.0.1 only)", text: $state.config.whisperLocalURL)
                    TextField("Loopback Model Name (e.g. parakeet-tdt-0.6b-v3, whisper-1)", text: $state.config.whisperLocalModel)
                    Text("Local Whisper strictly refuses non-loopback hosts, HTTP redirects, proxies, and API keys.")
                        .font(.caption).foregroundStyle(.secondary)
                }

                if state.config.speechBackend == .openaiSTT {
                    Picker("OpenAI STT Model", selection: $state.config.openaiSTTModel) {
                        ForEach(LocalWhisperClient.availableOpenAISTTModels, id: \.self) { model in
                            Text(model).tag(model)
                        }
                    }
                }

                TextField("Spoken Language Code (blank = auto, e.g. en, es, fr, ja)", text: $state.config.sttLanguage)
                Toggle("Require on-device speech recognition (blocks Live Mode & remote STT)", isOn: $state.config.strictOnDeviceSpeech)
            } header: {
                sectionHeader("Speech Recognition", badge: speechBadge.label, tint: speechBadge.tint)
            }

            Section("Custom Vocabulary (Applied Across All Backends)") {
                VStack(alignment: .leading, spacing: 4) {
                    Text("One term per line (merged with built-in dev terms and ~/Library/Application Support/Glider/vocabulary.txt)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextEditor(text: customVocabBinding)
                        .font(.system(size: 12, design: .monospaced))
                        .frame(height: 64)
                }
            }

            Section("Speaker Echo Shield & Spoken Replies") {
                Toggle("Ignore audio from Mac speakers (video calls & videos)", isOn: $state.config.ignoreSpeakerAudio)
                Toggle("Require \"Glider\" wake word during active video calls", isOn: $state.config.requireWakeWordDuringCalls)
                Toggle("Always require \"Glider\" wake word in Voice Mode", isOn: $state.config.requireWakeWordAlways)
                Toggle("Speak short replies aloud (off by default)", isOn: $state.config.speakRepliesEnabled)
                if state.config.speakRepliesEnabled {
                    Toggle("Use OpenAI TTS when an OpenAI key is saved", isOn: $state.config.openaiTTSEnabled)
                }
            }

            Section("Voice Permissions") {
                permissionRow("Microphone", granted: state.permissions.microphone) {
                    if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
                        PrivacyPrompt.microphone()
                    } else {
                        openSystemPane("x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
                    }
                }
                permissionRow("Speech Recognition", granted: state.permissions.speechRecognition) {
                    if SFSpeechRecognizer.authorizationStatus() == .notDetermined {
                        PrivacyPrompt.speech()
                    } else {
                        openSystemPane("x-apple.systempreferences:com.apple.preference.security?Privacy_SpeechRecognition")
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private var privacyTab: some View {
        let _ = notesRevision
        let allNotes = AppNotesStore.shared.listAll()
        let totalNotes = allNotes.values.reduce(0) { $0 + $1.count }
        let notesBadge = totalNotes == 1 ? "1 App Note" : "\(totalNotes) App Notes"
        return Form {
            Section {
                Toggle("Mask secrets & password fields in screenshots and text", isOn: $state.config.privacyShieldEnabled)
                Toggle("Confirm destructive, outbound, or privileged actions (Cmd+Q/W always ask)", isOn: $state.config.confirmDestructive)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Additional Excluded Apps (comma-separated; vault apps are always excluded)")
                        .font(.caption).foregroundStyle(.secondary)
                    TextEditor(text: $state.config.excludedAppsCSV)
                        .font(.system(size: 12, design: .monospaced))
                        .frame(height: 54)
                }
                twoClickClearButton(
                    targetId: "session_approvals",
                    idleLabel: "Clear Session & Pending Approvals",
                    confirmLabel: "Confirm Clear?"
                ) {
                    SafetyGate.shared.clearSessionApprovals()
                }
            } header: {
                sectionHeader(
                    "Local Privacy Shield & SafetyGate",
                    badge: state.config.privacyShieldEnabled ? "Shield Active" : "Shield Off",
                    tint: state.config.privacyShieldEnabled ? .green : .orange
                )
            }

            Section {
                Toggle("Enable per-app guidance notes", isOn: $state.config.appNotesEnabled)
                HStack(spacing: 6) {
                    TextField("App (e.g. Safari)", text: $newNoteApp)
                        .frame(width: 130)
                    TextField("Note (e.g. Always use Cmd+L for address bar)", text: $newNoteText)
                    Button("Add") {
                        _ = AppNotesStore.shared.addNote(app: newNoteApp, note: newNoteText)
                        newNoteText = ""
                        notesRevision &+= 1
                    }
                    .disabled(newNoteApp.trimmingCharacters(in: .whitespaces).isEmpty || newNoteText.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                if allNotes.isEmpty {
                    Text("No per-app notes saved.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    ForEach(allNotes.keys.sorted(), id: \.self) { appKey in
                        let items = allNotes[appKey] ?? []
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(appKey).font(.caption.bold())
                                Spacer()
                                twoClickClearButton(
                                    targetId: "app_note_\(appKey)",
                                    idleLabel: "Clear",
                                    confirmLabel: "Confirm Clear?",
                                    mini: true
                                ) {
                                    AppNotesStore.shared.clearNotes(app: appKey)
                                    notesRevision &+= 1
                                }
                            }
                            ForEach(Array(items.enumerated()), id: \.offset) { idx, note in
                                HStack {
                                    Text("• \(note)").font(.caption)
                                    Spacer()
                                    Button("×") {
                                        AppNotesStore.shared.removeNote(app: appKey, index: idx)
                                        notesRevision &+= 1
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }
                }
            } header: {
                sectionHeader("Per-App Notes (injected only for active app, max 5/app)", badge: notesBadge, tint: .secondary)
            }
        }
        .formStyle(.grouped)
    }

    private var diagnosticsTab: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Live Activity Trace (\(state.activityLogs.count))")
                    .font(.headline)
                Spacer()
                Button(diagCopiedBanner ? "Copied Report" : "Copy Diagnostic Report") {
                    let report = ReadinessReporter.diagnosticReport(config: state.config, permissions: state.permissions)
                    _ = SystemActions.shared.setClipboard(report)
                    diagCopiedBanner = true
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 2_000_000_000)
                        diagCopiedBanner = false
                    }
                }
                Button("Open Logs Folder") {
                    let url = ReadinessReporter.logFileURL().deletingLastPathComponent()
                    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                    NSWorkspace.shared.open(url)
                }
                Button("Clear") { state.activityLogs.removeAll() }
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 3) {
                    ForEach(Array(state.activityLogs.enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.system(size: 11, design: .monospaced))
                            .textSelection(.enabled)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(8)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.black.opacity(0.08)))
        }
        .padding(8)
    }

    private func runModelTest() {
        isTestingModel = true
        modelTestResult = nil
        let cfg = state.config
        Task { @MainActor in
            let res = await DirectModelClient.testModelConnection(config: cfg)
            isTestingModel = false
            modelTestResult = res
        }
    }

    private func twoClickClearButton(
        targetId: String,
        idleLabel: String,
        confirmLabel: String,
        mini: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        let isArmed = (armedClearTarget == targetId)
        return Button(isArmed ? confirmLabel : idleLabel) {
            if isArmed {
                clearArmTask?.cancel()
                armedClearTarget = nil
                action()
            } else {
                armedClearTarget = targetId
                clearArmTask?.cancel()
                clearArmTask = Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 4_000_000_000)
                    guard !Task.isCancelled else { return }
                    if armedClearTarget == targetId {
                        armedClearTarget = nil
                    }
                }
            }
        }
        .controlSize(mini ? .mini : .regular)
        .foregroundStyle(isArmed ? .red : .primary)
    }

    private func sectionHeader(_ title: String, badge: String, tint: Color) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(badge)
                .font(.caption2.bold())
                .foregroundStyle(tint)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(Capsule().fill(tint.opacity(0.14)))
        }
    }

    private func modelReadinessBadge() -> (label: String, tint: Color) {
        if EgressDisclosure.requiresExternalConsent(for: state.config) {
            return ("Consent Needed", .orange)
        }
        switch state.config.brainMode {
        case .demo: return ("Offline Ready", .green)
        case .claudeCode:
            let found = ClaudeCodeRunner.resolveClaudeBinary(configuredPath: state.config.claudeCLIPath) != nil
            return (found ? "CLI Ready" : "CLI Missing", found ? .green : .orange)
        case .chatgptPlan:
            let found = CodexPlanRunner.resolveCodexBinary(configuredPath: state.config.chatgptCLIPath) != nil
            return (found ? "CLI Ready" : "CLI Missing", found ? .green : .orange)
        case .anthropic:
            return keySavedStatus[.anthropic] == true ? ("Key Saved", .green) : ("Key Missing", .orange)
        case .openai:
            return keySavedStatus[.openai] == true ? ("Key Saved", .green) : ("Key Missing", .orange)
        case .gemini:
            return keySavedStatus[.gemini] == true ? ("Key Saved", .green) : ("Key Missing", .orange)
        case .openrouter:
            return keySavedStatus[.openrouter] == true ? ("Key Saved", .green) : ("Key Missing", .orange)
        case .deepseek:
            return keySavedStatus[.deepseek] == true ? ("Key Saved", .green) : ("Key Missing", .orange)
        case .ollama:
            return ("Local Ollama", .green)
        case .customOpenAI:
            return ("Custom API", .blue)
        }
    }

    private func speechSectionBadge(localPaths: ParakeetModelPaths) -> (label: String, tint: Color) {
        switch state.config.speechBackend {
        case .parakeetLocal:
            if state.parakeetState.isReady || localPaths.parakeetDir != nil {
                return ("Parakeet Ready", .green)
            }
            if case .downloading = state.parakeetState {
                return ("Downloading", .blue)
            }
            return ("Model Needed", .orange)
        case .appleOnDevice:
            return ("Apple Speech", .green)
        case .whisperLocal:
            return ("Local Whisper", .green)
        case .openaiSTT:
            return ("OpenAI STT", .orange)
        case .geminiSTT:
            return ("Gemini STT", .orange)
        case .deepseekSTT:
            return ("Unsupported", .red)
        }
    }

    private func parakeetIndicatorColor(localPaths: ParakeetModelPaths) -> Color {
        switch state.parakeetState {
        case .ready: return .green
        case .loading, .downloading: return .blue
        case .failed: return .red
        case .idle: return localPaths.parakeetDir != nil ? .green : .orange
        }
    }

    private func parakeetStatusSummary(localPaths: ParakeetModelPaths) -> String {
        switch state.parakeetState {
        case .idle:
            if let source = localPaths.parakeetSourceLabel {
                let vadNote = localPaths.vadModelURL != nil ? "Silero VAD found" : "energy VAD"
                return "Local CoreML found (\(source), \(vadNote))"
            }
            return "Not downloaded"
        default:
            return state.parakeetState.displayText
        }
    }

    private func keychainFieldRow(label: String, slot: SecretSlot) -> some View {
        let binding = Binding<String>(
            get: { keyInputs[slot] ?? "" },
            set: { keyInputs[slot] = $0 }
        )
        return HStack {
            SecureField(keySavedStatus[slot] == true ? "\(label) (saved in Keychain)" : label, text: binding)
            Button("Save") {
                let val = (keyInputs[slot] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !val.isEmpty else { return }
                let res = KeychainStore.saveWithStatus(val, for: slot)
                if res.ok {
                    keySavedStatus[slot] = true
                    keychainError = nil
                    keyInputs[slot] = ""
                } else {
                    keychainError = "Keychain save failed for \(label) (OSStatus \(res.status))."
                }
            }
            .disabled((keyInputs[slot] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

            if keySavedStatus[slot] == true {
                Button("Clear") {
                    let res = KeychainStore.deleteWithStatus(slot)
                    if res.ok {
                        keySavedStatus[slot] = false
                        keychainError = nil
                        keyInputs[slot] = ""
                    } else {
                        keychainError = "Keychain delete failed for \(label) (OSStatus \(res.status))."
                    }
                }
            }
        }
    }

    private func loadAllKeychainStatus() {
        for slot in SecretSlot.allCases {
            keySavedStatus[slot] = (KeychainStore.load(slot) != nil)
        }
    }

    private func permissionRow(_ name: String, granted: Bool, buttonTitle: String = "Grant", action: @escaping () -> Void) -> some View {
        HStack {
            Circle().fill(granted ? Color.green : Color.orange).frame(width: 9, height: 9)
            Text(name)
            Spacer()
            Text(granted ? "Granted" : "Required")
                .font(.caption)
                .foregroundStyle(granted ? .green : .orange)
            if !granted {
                Button(buttonTitle, action: action).controlSize(.small)
            }
        }
    }

    private func openSystemPane(_ urlString: String) {
        if let url = URL(string: urlString) {
            NSWorkspace.shared.open(url)
        }
    }
}
