import Foundation

public struct EgressServiceDescriptor: Sendable, Equatable {
    public let role: String
    public let vendor: String
    public let detail: String
    public let endpointIdentity: String
    public let isExternal: Bool

    public init(role: String, vendor: String, detail: String, endpointIdentity: String = "", isExternal: Bool) {
        self.role = role
        self.vendor = vendor
        self.detail = detail
        self.endpointIdentity = endpointIdentity
        self.isExternal = isExternal
    }
}

public struct EgressSummary: Sendable, Equatable {
    public let leavesMac: Bool
    public let menuBadgeText: String
    public let signature: String
    public let destinations: [String]

    public init(leavesMac: Bool, menuBadgeText: String, signature: String, destinations: [String]) {
        self.leavesMac = leavesMac
        self.menuBadgeText = menuBadgeText
        self.signature = signature
        self.destinations = destinations
    }
}

/// Computes exact external destinations for frames, text, and audio, plus consent and readiness state.
public enum EgressDisclosure {
    public static func describe(for config: GliderConfig, liveActive: Bool = false) -> EgressSummary {
        let items = describeDestinations(for: config, liveActive: liveActive)
        let leaves = items.contains(where: \.isExternal)
        let badge = liveStatusBadge(for: config, isActing: false, liveActive: liveActive)
        let sig = consentSignature(for: config, liveActive: liveActive)
        let lines = items.map { "\($0.role): \($0.vendor) (\($0.detail))" }
        return EgressSummary(leavesMac: leaves, menuBadgeText: badge, signature: sig, destinations: lines)
    }

    public static func describeDestinations(for config: GliderConfig, liveActive: Bool = false) -> [EgressServiceDescriptor] {
        var list: [EgressServiceDescriptor] = []

        // 1. Planner
        switch config.brainMode {
        case .demo:
            list.append(EgressServiceDescriptor(role: "Planner", vendor: "Offline Demo", detail: "Scripted offline model (nothing leaves Mac)", isExternal: false))
        case .ollama:
            let external = !isLoopbackURL(config.ollamaEndpointURL)
            list.append(EgressServiceDescriptor(role: "Planner", vendor: external ? "Remote Ollama" : "Local Ollama", detail: config.ollamaModel, endpointIdentity: canonicalEndpointIdentity(config.ollamaEndpointURL), isExternal: external))
        case .claudeCode:
            list.append(EgressServiceDescriptor(role: "Planner", vendor: "Anthropic (Claude Code CLI)", detail: config.claudeModel, endpointIdentity: "cli://claude", isExternal: true))
        case .chatgptPlan:
            list.append(EgressServiceDescriptor(role: "Planner", vendor: "OpenAI (ChatGPT Plan / Codex CLI)", detail: config.chatgptModel.isEmpty ? "default" : config.chatgptModel, endpointIdentity: "cli://codex", isExternal: true))
        case .anthropic:
            list.append(EgressServiceDescriptor(role: "Planner", vendor: "Anthropic", detail: config.anthropicModel, endpointIdentity: "https://api.anthropic.com:443", isExternal: true))
        case .openai:
            list.append(EgressServiceDescriptor(role: "Planner", vendor: "OpenAI", detail: config.openaiModel, endpointIdentity: "https://api.openai.com:443", isExternal: true))
        case .gemini:
            list.append(EgressServiceDescriptor(role: "Planner", vendor: "Google Gemini", detail: config.geminiModel, endpointIdentity: "https://generativelanguage.googleapis.com:443", isExternal: true))
        case .openrouter:
            let subVendor = config.openrouterModel.split(separator: "/").first.map(String.init) ?? "routed model"
            list.append(EgressServiceDescriptor(role: "Planner", vendor: "OpenRouter (\(subVendor))", detail: config.openrouterModel, endpointIdentity: "https://openrouter.ai:443", isExternal: true))
        case .deepseek:
            list.append(EgressServiceDescriptor(role: "Planner", vendor: "DeepSeek", detail: config.deepseekModel, endpointIdentity: "https://api.deepseek.com:443", isExternal: true))
        case .customOpenAI:
            let external = !isLoopbackURL(config.customEndpointURL)
            list.append(EgressServiceDescriptor(role: "Planner", vendor: external ? "Custom Remote API" : "Local OpenAI-Compatible", detail: config.customModel, endpointIdentity: canonicalEndpointIdentity(config.customEndpointURL), isExternal: external))
        }

        // 2. Decision model
        switch config.decisionBackend {
        case .local:
            list.append(EgressServiceDescriptor(role: "Safety / Decisions", vendor: "Local Heuristics", detail: "Offline floor", isExternal: false))
        case .ollama:
            let ext = !isLoopbackURL(config.ollamaEndpointURL)
            list.append(EgressServiceDescriptor(role: "Safety / Decisions", vendor: ext ? "Remote Ollama" : "Local Ollama", detail: config.decisionModel.isEmpty ? config.ollamaModel : config.decisionModel, endpointIdentity: canonicalEndpointIdentity(config.ollamaEndpointURL), isExternal: ext))
        case .openai:
            list.append(EgressServiceDescriptor(role: "Safety / Decisions", vendor: "OpenAI", detail: config.decisionModel.isEmpty ? "gpt-4.1-mini" : config.decisionModel, endpointIdentity: "https://api.openai.com:443", isExternal: true))
        case .gemini:
            list.append(EgressServiceDescriptor(role: "Safety / Decisions", vendor: "Google Gemini", detail: config.decisionModel.isEmpty ? "gemini-2.5-flash" : config.decisionModel, endpointIdentity: "https://generativelanguage.googleapis.com:443", isExternal: true))
        case .anthropic:
            list.append(EgressServiceDescriptor(role: "Safety / Decisions", vendor: "Anthropic", detail: config.decisionModel.isEmpty ? "claude-haiku-4-5" : config.decisionModel, endpointIdentity: "https://api.anthropic.com:443", isExternal: true))
        case .openrouter:
            list.append(EgressServiceDescriptor(role: "Safety / Decisions", vendor: "OpenRouter", detail: config.decisionModel.isEmpty ? config.openrouterModel : config.decisionModel, endpointIdentity: "https://openrouter.ai:443", isExternal: true))
        }

        // 3. Speech-to-Text
        switch config.speechBackend {
        case .parakeetLocal:
            list.append(EgressServiceDescriptor(role: "Voice STT", vendor: "Parakeet TDT v3 (On-Device)", detail: "CoreML on this Mac", endpointIdentity: "local://parakeet-tdt-v3", isExternal: false))
        case .appleOnDevice:
            let ext = !config.strictOnDeviceSpeech
            list.append(EgressServiceDescriptor(role: "Voice STT", vendor: ext ? "Apple Speech" : "Apple On-Device", detail: ext ? "May use Apple servers" : "Stays on this Mac", endpointIdentity: ext ? "apple://speech" : "local://apple-speech", isExternal: ext))
        case .whisperLocal:
            list.append(EgressServiceDescriptor(role: "Voice STT", vendor: "Local Whisper (127.0.0.1)", detail: "Stays on this Mac", endpointIdentity: canonicalEndpointIdentity(config.whisperLocalURL), isExternal: false))
        case .openaiSTT:
            let sttModel = config.openaiSTTModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "gpt-4o-transcribe" : config.openaiSTTModel
            list.append(EgressServiceDescriptor(role: "Voice STT", vendor: "OpenAI", detail: sttModel, endpointIdentity: "https://api.openai.com:443", isExternal: true))
        case .geminiSTT:
            list.append(EgressServiceDescriptor(role: "Voice STT", vendor: "Google Gemini", detail: config.geminiModel, endpointIdentity: "https://generativelanguage.googleapis.com:443", isExternal: true))
        case .deepseekSTT:
            list.append(EgressServiceDescriptor(role: "Voice STT", vendor: "DeepSeek", detail: "deepseek:asr (unsupported)", endpointIdentity: "https://api.deepseek.com:443", isExternal: true))
        }

        // 4. Optional hosted TTS
        if config.speakRepliesEnabled && config.openaiTTSEnabled {
            list.append(EgressServiceDescriptor(role: "Spoken Replies (TTS)", vendor: "OpenAI TTS", detail: "gpt-4o-mini-tts", endpointIdentity: "https://api.openai.com:443", isExternal: true))
        }

        // 5. Optional Live mode
        if liveActive {
            switch config.liveProvider {
            case .demo:
                list.append(EgressServiceDescriptor(role: "Live Mode", vendor: "Offline Demo Live", detail: "Simulated", isExternal: false))
            case .geminiLive, .geminiLiveDuplex:
                list.append(EgressServiceDescriptor(role: "Live Mode", vendor: "Google Gemini Live", detail: config.liveModel, endpointIdentity: "wss://generativelanguage.googleapis.com:443", isExternal: true))
            case .openaiRealtime:
                list.append(EgressServiceDescriptor(role: "Live Mode", vendor: "OpenAI Realtime", detail: config.liveModel, endpointIdentity: "wss://api.openai.com:443", isExternal: true))
            }
        }

        // 6. Optional pointer lane
        let ptrURL = config.vlaEndpointURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !ptrURL.isEmpty {
            let ext = !isLoopbackURL(ptrURL)
            list.append(EgressServiceDescriptor(role: "Pointer Lane", vendor: ext ? "Remote Pointer Server" : "Local Pointer Server", detail: ptrURL, endpointIdentity: canonicalEndpointIdentity(ptrURL), isExternal: ext))
        }

        return list
    }

    public static func canonicalEndpointIdentity(_ raw: String) -> String {
        guard let comps = URLComponents(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = comps.scheme?.lowercased(),
              let host = comps.host?.lowercased(), !host.isEmpty else {
            return "invalid-endpoint"
        }
        let defaultPort: Int = (scheme == "https" || scheme == "wss") ? 443 : 80
        let port = comps.port ?? defaultPort
        return "\(scheme)://\(host):\(port)"
    }

    public static func consentSignature(for config: GliderConfig, liveActive: Bool = false) -> String {
        let external = describeDestinations(for: config, liveActive: liveActive)
            .filter(\.isExternal)
            .map { "\($0.role)=\($0.vendor)@\($0.endpointIdentity)" }
            .sorted()
        return external.joined(separator: ";")
    }

    public static func requiresExternalConsent(for config: GliderConfig, liveActive: Bool = false) -> Bool {
        let requiredTokens = Set(consentSignature(for: config, liveActive: liveActive).split(separator: ";").map(String.init))
        guard !requiredTokens.isEmpty else { return false }
        let consentedTokens = Set(config.consentedEgressSignature.split(separator: ";").map(String.init))
        return !requiredTokens.isSubset(of: consentedTokens)
    }

    public static func liveStatusBadge(for config: GliderConfig, isActing: Bool, liveActive: Bool = false) -> String {
        let scopePrefix = config.isPrivateModeActive ? "Private (\(config.privateAppName)) · " : ""
        let planner = describeDestinations(for: config, liveActive: liveActive).first
        guard let planner else { return "\(scopePrefix)Local only" }
        if !planner.isExternal {
            return "\(scopePrefix)\(planner.vendor)"
        }
        if liveActive {
            return "\(scopePrefix)Live -> \(planner.vendor)"
        }
        if isActing {
            return "\(scopePrefix)Screen -> \(planner.vendor)"
        }
        return "\(scopePrefix)Shared with \(planner.vendor) when you ask"
    }

    public static func isLoopbackURL(_ raw: String) -> Bool {
        guard let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              let host = url.host?.lowercased() else {
            return false
        }
        return host == "127.0.0.1" || host == "::1" || host == "localhost"
    }
}

/// Writes readiness.json (no keys, no user text), rotates ~/Library/Logs/Glider/glider.log, and formats diagnostics.
public enum ReadinessReporter {
    public static func appSupportDir() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        let dir = base.appendingPathComponent("Glider", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return dir
    }

    public static func readinessURL() -> URL {
        appSupportDir().appendingPathComponent("readiness.json")
    }

    public static func logFileURL() -> URL {
        let logs = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Glider", isDirectory: true)
        try? FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return logs.appendingPathComponent("glider.log")
    }

    public static func appendPersistentLog(_ line: String) {
        let url = logFileURL()
        let safe = PrivacyShield.redactText(line) + "\n"
        guard let data = safe.data(using: .utf8) else { return }
        if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
           let size = attrs[.size] as? UInt64, size > 512_000 {
            let backup = url.deletingLastPathComponent().appendingPathComponent("glider.prev.log")
            try? FileManager.default.removeItem(at: backup)
            try? FileManager.default.moveItem(at: url, to: backup)
        }
        if FileManager.default.fileExists(atPath: url.path),
           let fh = try? FileHandle(forWritingTo: url) {
            _ = try? fh.seekToEnd()
            try? fh.write(contentsOf: data)
            try? fh.close()
        } else {
            try? data.write(to: url, options: [.atomic])
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
    }

    public static func hasRequiredKey(for config: GliderConfig) -> Bool {
        switch config.brainMode {
        case .demo, .ollama:
            return true
        case .claudeCode:
            return ClaudeCodeRunner.resolveClaudeBinary(configuredPath: config.claudeCLIPath) != nil
        case .chatgptPlan:
            return CodexPlanRunner.resolveCodexBinary(configuredPath: config.chatgptCLIPath) != nil
        case .anthropic:
            return KeychainStore.load(.anthropic) != nil
        case .openai:
            return KeychainStore.load(.openai) != nil
        case .gemini:
            return KeychainStore.load(.gemini) != nil
        case .openrouter:
            return KeychainStore.load(.openrouter) != nil
        case .deepseek:
            return KeychainStore.load(.deepseek) != nil
        case .customOpenAI:
            return !config.customEndpointURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    public static func writeReadinessSnapshot(
        permissions: PermissionSnapshot,
        config: GliderConfig,
        shortcutDescription: String
    ) {
        var problems: [String] = []
        if !permissions.accessibility {
            problems.append("Accessibility permission missing: System Settings > Privacy & Security > Accessibility")
        }
        if !permissions.screenRecording {
            problems.append("Screen Recording permission missing: System Settings > Privacy & Security > Screen & System Audio Recording")
        }
        if !permissions.microphone {
            problems.append("Microphone permission missing: System Settings > Privacy & Security > Microphone")
        }
        if !hasRequiredKey(for: config) {
            problems.append("No key or CLI available for selected brain: \(config.brainMode.displayName)")
        }
        if EgressDisclosure.requiresExternalConsent(for: config) {
            problems.append("External data disclosure not yet accepted for \(config.brainMode.displayName)")
        }
        let payload: [String: Any] = [
            "app": "Glider",
            "version": MCPServer.serverVersion,
            "updated_at": ISO8601DateFormatter().string(from: Date()),
            "architecture": currentArchitecture(),
            "mode": config.executionMode.rawValue,
            "brain": config.brainMode.rawValue,
            "decision_backend": config.decisionBackend.rawValue,
            "speech_backend": config.speechBackend.rawValue,
            "parakeet_model_ready": ParakeetEngine.hasLocalParakeetModel(),
            "silero_vad_ready": ParakeetEngine.hasLocalSileroVADModel(),
            "privacy_scope": config.privacyScope.rawValue,
            "talk_shortcut": shortcutDescription,
            "model_key_ready": hasRequiredKey(for: config),
            "permissions": [
                "accessibility": permissions.accessibility,
                "screen_recording": permissions.screenRecording,
                "microphone": permissions.microphone,
                "speech_recognition": permissions.speechRecognition,
                "event_tap": permissions.eventTapActive
            ],
            "problems": problems
        ]
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: readinessURL(), options: [.atomic])
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: readinessURL().path)
        }
    }

    public static func currentArchitecture() -> String {
        #if arch(arm64)
        return "arm64"
        #elseif arch(x86_64)
        return "x86_64"
        #else
        return "unknown"
        #endif
    }

    public static func isAppleSilicon() -> Bool {
        currentArchitecture() == "arm64"
    }

    public struct ReadinessSnapshotPayload: Codable, Sendable {
        public let app: String
        public let version: String
        public let updatedAt: String
        public let architecture: String
        public let mode: String
        public let brain: String
        public let speechBackend: String
        public let parakeetModelReady: Bool
        public let sileroVADReady: Bool
        public let ipcAlive: Bool
        public let modelKeyReady: Bool
        public let accessibility: Bool
        public let screenRecording: Bool
        public let microphone: Bool
        public let speechRecognition: Bool
        public let eventTap: Bool
    }

    @discardableResult
    public static func writeSnapshot(
        config: GliderConfig,
        permissions: PermissionSnapshot,
        ipcAlive: Bool
    ) -> ReadinessSnapshotPayload {
        writeReadinessSnapshot(permissions: permissions, config: config, shortcutDescription: HardwareGuard.shared.activeTalkShortcutLabel)
        return ReadinessSnapshotPayload(
            app: "Glider",
            version: MCPServer.serverVersion,
            updatedAt: ISO8601DateFormatter().string(from: Date()),
            architecture: currentArchitecture(),
            mode: config.executionMode.rawValue,
            brain: config.brainMode.rawValue,
            speechBackend: config.speechBackend.rawValue,
            parakeetModelReady: ParakeetEngine.hasLocalParakeetModel(),
            sileroVADReady: ParakeetEngine.hasLocalSileroVADModel(),
            ipcAlive: ipcAlive,
            modelKeyReady: hasRequiredKey(for: config),
            accessibility: permissions.accessibility,
            screenRecording: permissions.screenRecording,
            microphone: permissions.microphone,
            speechRecognition: permissions.speechRecognition,
            eventTap: permissions.eventTapActive
        )
    }

    public static func diagnosticReport(
        config: GliderConfig,
        permissions: PermissionSnapshot,
        recentLogs: [String] = []
    ) -> String {
        buildDiagnosticReport(
            permissions: permissions,
            config: config,
            shortcutDescription: HardwareGuard.shared.activeTalkShortcutLabel,
            recentLogs: recentLogs
        )
    }

    /// Build a diagnostic report with zero API keys, zero request text, and zero screen content.
    public static func buildDiagnosticReport(
        permissions: PermissionSnapshot,
        config: GliderConfig,
        shortcutDescription: String,
        recentLogs: [String]
    ) -> String {
        let destinations = EgressDisclosure.describeDestinations(for: config)
            .map { "  - \($0.role): \($0.vendor) (\($0.isExternal ? "external" : "local"))" }
            .joined(separator: "\n")
        let keyStatus = SecretSlot.allCases
            .map { "  - \($0.envVarName): \(KeychainStore.load($0) != nil ? "present" : "missing")" }
            .joined(separator: "\n")
        let safeLogs = recentLogs.suffix(25).map { PrivacyShield.redactText($0) }.joined(separator: "\n")
        return """
        Glider Diagnostic Report
        Version: \(MCPServer.serverVersion) | Arch: \(currentArchitecture()) | macOS: \(ProcessInfo.processInfo.operatingSystemVersionString)
        Mode: \(config.executionMode.displayName) (Allow Drive: \(config.allowDriveMode))
        Brain: \(config.brainMode.displayName) | Key/CLI Ready: \(hasRequiredKey(for: config))
        Decision Backend: \(config.decisionBackend.displayName)
        Speech Backend: \(config.speechBackend.displayName) | Language: \(config.sttLanguage.isEmpty ? "auto" : config.sttLanguage) | Parakeet Local: \(ParakeetEngine.hasLocalParakeetModel()) | Silero VAD: \(ParakeetEngine.hasLocalSileroVADModel())
        Privacy Scope: \(config.privacyScope.displayName) | Shield: \(config.privacyShieldEnabled)
        Pointer Tolerance: \(config.pointerTolerance.displayName) | Talk Shortcut: \(shortcutDescription)
        Permissions:
          - Accessibility: \(permissions.accessibility)
          - Screen Recording: \(permissions.screenRecording)
          - Microphone: \(permissions.microphone)
          - Speech Recognition: \(permissions.speechRecognition)
          - Event Tap Active: \(permissions.eventTapActive)
        Data Destinations:
        \(destinations)
        Key Presence (names only, never values):
        \(keyStatus)
        Readiness File: \(readinessURL().path)
        Log File: \(logFileURL().path)
        Recent Activity (redacted):
        \(safeLogs)
        """
    }
}
