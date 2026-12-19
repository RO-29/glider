import CoreGraphics
import Foundation

/// Multi-provider streaming HTTP client supporting Demo, Claude Code, ChatGPT Plan, Anthropic, OpenAI, Gemini, OpenRouter, DeepSeek, Ollama, and Custom OpenAI-compatible servers.
public enum DirectModelClient {
    public struct StreamStats: Sendable {
        public let firstTokenMs: Int
        public let totalMs: Int
        public let truncated: Bool
    }

    public static func runPrompt(
        prompt: String,
        config: GliderConfig,
        modeOverride: ExecutionMode? = nil,
        attachedImage: AttachedImageDraft? = nil
    ) async -> (ok: Bool, reply: String) {
        let effectiveMode = modeOverride ?? config.executionMode

        // Enforce explicit external data disclosure consent before transmitting any screen frame off this Mac.
        if EgressDisclosure.requiresExternalConsent(for: config) {
            return (false, "External data disclosure not accepted for \(config.brainMode.displayName). Open Glider Onboarding or Settings > Privacy to review and accept what leaves your Mac.")
        }

        if config.brainMode == .demo {
            if let attachedImage, attachedImage.isScreenPen {
                let thumb = OverlayGeometry.makeThumbnailJPEG(from: attachedImage.jpegData)
                await MainActor.run { RuntimeState.shared.setRedactedThumbnail(thumb) }
            }
            return await runOfflineDemoPlanner(prompt: prompt, mode: effectiveMode)
        }

        if config.brainMode == .claudeCode {
            return await ClaudeCodeRunner.shared.run(prompt: prompt, config: config)
        }

        let obsStart = Date()
        let excluded = config.excludedAppSet
        let privateBundle: String?
        let axSnap: AXWindowSnapshot
        if config.isPrivateModeActive {
            guard let privBid = config.validatedPrivateBundleID else {
                return (false, "Private Single-App Mode is active, but no shared app is selected. Pick an app in the Glider popover first.")
            }
            privateBundle = privBid
            axSnap = AccessibilityTree.shared.capturePrivateApp(
                bundleID: privBid,
                appName: config.privateAppName,
                maxElements: 60,
                excludedApps: excluded,
                redactSecrets: config.privacyShieldEnabled
            )
            if axSnap.pid <= 0 {
                return (false, "Private Single-App Mode: shared app '\(config.privateAppName.isEmpty ? privBid : config.privateAppName)' is not running or visible.")
            }
        } else {
            privateBundle = nil
            axSnap = AccessibilityTree.shared.captureFrontmost(
                maxElements: 60,
                excludedApps: excluded,
                redactSecrets: config.privacyShieldEnabled
            )
        }

        let preferredPoint = axSnap.windowFrame.map { CGPoint(x: $0.midX, y: $0.midY) }
            ?? InputDriver.shared.currentMouseLocation()

        var effectiveElements = axSnap.elements
        var capturedBounds = axSnap.windowFrame ?? CGDisplayBounds(CGMainDisplayID())
        var encodedWidth = 1280.0
        var encodedHeight = 800.0
        var rawJPEGData: Data? = nil
        var extraJPEGImagesB64: [String] = []

        var jpegB64: String? = await {
            if let penImg = attachedImage, penImg.isScreenPen {
                encodedWidth = Double(penImg.pixelWidth)
                encodedHeight = Double(penImg.pixelHeight)
                rawJPEGData = penImg.jpegData
                let thumb = OverlayGeometry.makeThumbnailJPEG(from: penImg.jpegData)
                await MainActor.run { RuntimeState.shared.setRedactedThumbnail(thumb) }
                return penImg.jpegData.base64EncodedString()
            }
            guard let raw = try? await ScreenStream.shared.captureLatest(
                excludedApps: excluded,
                privateAppBundleID: privateBundle,
                requirePrivateApp: config.isPrivateModeActive,
                nearPoint: preferredPoint,
                maxAgeSeconds: 0.8
            ) else {
                return nil
            }
            capturedBounds = raw.logicalBounds
            let visibleSecure = AccessibilityTree.shared.collectAllVisibleSecureFieldRects(
                in: raw.logicalBounds,
                excludedApps: excluded
            )
            if config.privacyShieldEnabled && !visibleSecure.coverageComplete {
                return nil
            }
            let allSecure = axSnap.secureFieldRects + visibleSecure.rects
            let origSecretRects: [CGRect]
            if config.privacyShieldEnabled {
                guard let fullObs = try? OCREngine.shared.recognizeThrowing(in: raw.image, accurate: false) else {
                    return nil
                }
                origSecretRects = PrivacyShield.fullFrameSecretLogicalRects(from: fullObs, logicalBounds: raw.logicalBounds)
            } else {
                origSecretRects = []
            }
            let sensitiveRects = (allSecure + origSecretRects).map { $0.insetBy(dx: -3, dy: -3) }
            let filteredElements = axSnap.elements.filter { el in
                let r = el.frame.cgRect
                guard r.intersects(raw.logicalBounds) else { return false }
                if config.privacyShieldEnabled && sensitiveRects.contains(where: { $0.intersects(r) }) { return false }
                return true
            }
            guard let rendered = FrameRenderer.render(
                image: raw.image,
                logicalBounds: raw.logicalBounds,
                secureFieldLogicalRects: allSecure,
                additionalSensitiveLogicalRects: origSecretRects,
                privacyShieldEnabled: config.privacyShieldEnabled,
                elementsForSoM: filteredElements,
                drawSoM: true,
                maxWidth: 1280,
                jpegQuality: 0.74
            ) else {
                return nil
            }
            effectiveElements = filteredElements
            encodedWidth = Double(rendered.frame.encodedWidth)
            encodedHeight = Double(rendered.frame.encodedHeight)
            rawJPEGData = rendered.frame.jpegData
            let thumb = OverlayGeometry.makeThumbnailJPEG(from: rendered.frame.jpegData)
            await MainActor.run { RuntimeState.shared.setRedactedThumbnail(thumb) }
            await BatchExecutor.shared.updateCatalog(rendered.frame.elements, snapshotId: axSnap.snapshotId, generation: axSnap.generation)
            return rendered.frame.jpegData.base64EncodedString()
        }()

        if let pasted = attachedImage, !pasted.isScreenPen {
            if jpegB64 == nil {
                jpegB64 = pasted.jpegData.base64EncodedString()
                rawJPEGData = pasted.jpegData
            } else {
                extraJPEGImagesB64.append(pasted.jpegData.base64EncodedString())
            }
        }

        let obsMs = Int(Date().timeIntervalSince(obsStart) * 1000)

        if config.isPrivateModeActive && jpegB64 == nil {
            return (false, "Private mode: '\(config.privateAppName)' has no visible window on screen. Keep its window visible and retry.")
        }
        if config.privacyShieldEnabled && jpegB64 == nil && ScreenStream.shared.hasPermission() {
            return (false, "Observation suppressed: Privacy Shield could not verify all visible windows or OCR redaction.")
        }

        let summaryLines: String = {
            if axSnap.privacyHidden { return "App: [HIDDEN_BY_PRIVACY_SHIELD]" }
            let title = config.privacyShieldEnabled ? PrivacyShield.redactText(axSnap.windowTitle) : axSnap.windowTitle
            var out = ["Snapshot: \(axSnap.snapshotId) | App: \(axSnap.appName) (\(axSnap.bundleID)) | Window: \"\(title)\""]
            for el in effectiveElements {
                out.append("  " + el.compactLine(redactSecrets: config.privacyShieldEnabled))
            }
            return out.joined(separator: "\n")
        }()

        let activeModelName = activeModel(for: config)
        let grid = CoordinateGrid.detectForModel(activeModelName, imageWidth: encodedWidth, imageHeight: encodedHeight)
        let appNotesBlock = AppNotesStore.shared.promptBlock(
            forApp: axSnap.appName,
            bundleID: axSnap.bundleID,
            enabled: config.appNotesEnabled
        )
        let langHint = config.sttLanguage.trimmingCharacters(in: .whitespacesAndNewlines)
        let langLine = langHint.isEmpty ? "" : "\nUser voice language hint: \(langHint). Always output commands in English."

        let modeGuideRule: String = {
            switch effectiveMode {
            case .guide:
                return "ACTIVE MODE: GUIDE. NEVER click, type, press keys, or open apps. Only use `point`, `circle`, `box`, `highlight`, `arrow`, `step`, `say`, and `done` to visually guide the user."
            case .dryRun:
                return "ACTIVE MODE: DRY-RUN. Plan the exact commands normally; Glider will preview targets without posting input."
            case .background:
                return "ACTIVE MODE: BACKGROUND. Prefer element commands (`press #N`, `type #N \"...\"`, `focus #N`) so the user's pointer stays untouched."
            case .drive:
                return "ACTIVE MODE: DRIVE. You may use element commands or pixel coordinates."
            }
        }()

        let coordNote: String = {
            switch grid {
            case .normalized1000:
                return "Use 0-1000 normalized coordinates (0,0 top-left to 1000,1000 bottom-right)."
            default:
                return "Use screenshot pixel coordinates (0,0 top-left to \(Int(encodedWidth)),\(Int(encodedHeight)) bottom-right)."
            }
        }()

        let penHint = (attachedImage?.isScreenPen == true)
            ? "\nThe user circled a region of interest in blue ink on the attached screen image. Focus on the circled region."
            : ""

        let sysPrompt = """
        You are Glider, a fast macOS voice and screen agent.
        \(modeGuideRule)
        \(coordNote)\(langLine)\(penHint)\(appNotesBlock)
        Emit ONE command per line so each step executes immediately as it streams:
          press #N | type #N "text" | focus #N
          click X Y [left|right] | double X Y | drag X1 Y1 X2 Y2 | scroll X Y DX DY
          type "text" | press KEY[+KEY] | hold KEY | release KEY | wait MS
          open "AppOrURL" | inspect X Y W H | point "description"
          point X Y "label" | circle X Y R "label" | box X Y W H "label" | highlight X Y W H "label" | arrow X1 Y1 X2 Y2 "label" | step N X Y "label" | clear
          task add "..." | task activate ID | task done ID | note "..."
          say "short reply" | done "final summary"
        You may also emit JSON {"reply":"...","actions":[...]} instead.
        Desktop context:
        \(summaryLines)
        """

        if config.brainMode == .chatgptPlan {
            var tmpImg: URL?
            if let data = rawJPEGData {
                let u = FileManager.default.temporaryDirectory.appendingPathComponent("glider-codex-\(UUID().uuidString).jpg")
                try? data.write(to: u, options: [.atomic])
                tmpImg = u
            }
            defer { if let u = tmpImg { try? FileManager.default.removeItem(at: u) } }
            let codexRes = await CodexPlanRunner.shared.run(prompt: prompt, systemContext: sysPrompt, imageTempURL: tmpImg, config: config)
            guard codexRes.ok else { return (false, scrubProviderError(codexRes.text)) }
            return await executeFullResponse(
                rawText: codexRes.text,
                truncated: false,
                defaultSnapshotId: axSnap.snapshotId,
                logicalBounds: capturedBounds,
                grid: grid,
                mode: effectiveMode,
                providerLabel: "chatgptPlan",
                observationMs: obsMs
            )
        }

        // Stream line-by-line with one automatic retry if transient failure happens before any action ran.
        let streamingExecutor = StreamingLineDispatcher(
            snapshotId: axSnap.snapshotId,
            logicalBounds: capturedBounds,
            grid: grid,
            mode: effectiveMode,
            providerLabel: config.brainMode.rawValue,
            observationMs: obsMs
        )

        await MainActor.run { RuntimeState.shared.isStreamingReply = true }
        let streamRes = await streamWithSingleRetry(
            config: config,
            system: sysPrompt,
            user: prompt,
            jpegB64: jpegB64,
            extraJPEGImagesB64: extraJPEGImagesB64,
            dispatcher: streamingExecutor
        )
        await MainActor.run { RuntimeState.shared.isStreamingReply = false }

        if !streamRes.ok {
            return (false, scrubProviderError(streamRes.errorText))
        }

        // If the model responded with JSON instead of command lines, parse and run JSON fallback.
        if streamingExecutor.dispatchedCount == 0 {
            let trimmed = streamRes.fullText.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                return (false, "Empty reply from \(config.brainMode.displayName) (\(activeModelName)).")
            }
            if trimmed.contains("{") && trimmed.contains("\"actions\"") {
                return await parseAndExecuteJSONResponse(trimmed, defaultSnapshotId: axSnap.snapshotId, mode: effectiveMode)
            }
            if !trimmed.isEmpty {
                return (true, trimmed)
            }
        }

        if let holdErr = streamingExecutor.holdError {
            return (false, holdErr)
        }
        return (true, streamingExecutor.finalReply ?? "Done.")
    }

    /// Scripted offline Demo planner: zero keys, zero network, works in Dry-run, Guide, and Background.
    public static func runOfflineDemoPlanner(prompt: String, mode: ExecutionMode) async -> (ok: Bool, reply: String) {
        let low = prompt.lowercased()
        let bounds = CGDisplayBounds(CGMainDisplayID())
        let cx = bounds.midX
        let cy = bounds.midY

        if mode == .guide || low.hasPrefix("how do i") || low.hasPrefix("where is") || low.contains("show me") {
            let ann = OverlayAnnotation(
                kind: .arrow,
                rect: RectBox(x: cx - 120, y: cy - 80, w: 120, h: 80),
                endPoint: PointBox(x: cx, y: cy),
                label: "Demo Guide target",
                colorHex: "#38BDF8",
                ttlSeconds: 6.0
            )
            let box = OverlayAnnotation(
                kind: .highlight,
                rect: RectBox(x: cx - 90, y: cy - 26, w: 180, h: 52),
                label: "Click here",
                colorHex: "#FACC15",
                ttlSeconds: 6.0
            )
            await MainActor.run {
                RuntimeState.shared.setAnnotations([ann, box], append: false)
            }
            return (true, "Demo Guide: highlighted the target area on screen without clicking.")
        }

        let demoAction: BatchAction
        if low.contains("scroll") {
            let dy = low.contains("up") ? 6 : -6
            demoAction = BatchAction(id: "demo_scroll", op: .scroll, x: cx, y: cy, dy: dy)
        } else {
            demoAction = BatchAction(id: "demo_click", op: .click, target: "Demo Target", x: cx, y: cy)
        }

        let res = await BatchExecutor.shared.execute(
            actions: [demoAction],
            interactiveGUI: true,
            modeOverride: mode
        )
        if res.status == .completed {
            let detail = res.executed.first?.detail ?? "Demo step completed."
            return (true, "Demo (\(mode.displayName)): \(detail)")
        }
        return (false, res.holdReason ?? "Demo stopped (\(res.status.rawValue)).")
    }

    public static func activeModel(for config: GliderConfig) -> String {
        switch config.brainMode {
        case .demo: return "demo:offline"
        case .claudeCode: return config.claudeModel
        case .chatgptPlan: return config.chatgptModel.isEmpty ? "codex:default" : config.chatgptModel
        case .anthropic: return config.anthropicModel
        case .openai: return config.openaiModel
        case .gemini: return config.geminiModel
        case .openrouter: return config.openrouterModel
        case .deepseek: return config.deepseekModel
        case .ollama: return config.ollamaModel
        case .customOpenAI: return config.customModel
        }
    }

    public static func scrubProviderError(_ raw: String) -> String {
        var out = PrivacyShield.redactText(raw)
        for secret in KeychainStore.loadAllNonEmptySecrets() where secret.count >= 6 {
            out = out.replacingOccurrences(of: secret, with: "[REDACTED_KEY]")
        }
        return out
    }

    private final class SafeRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            // Refuse redirects that downgrade transport or switch destination host.
            guard let origURL = task.originalRequest?.url,
                  let nextURL = request.url,
                  let nextScheme = nextURL.scheme?.lowercased(),
                  let origHost = origURL.host?.lowercased(),
                  let nextHost = nextURL.host?.lowercased(),
                  origHost == nextHost,
                  (nextScheme == "https" || EgressDisclosure.isLoopbackURL(nextURL.absoluteString)) else {
                completionHandler(nil)
                return
            }
            completionHandler(request)
        }
    }

    private static let safeRedirectDelegate = SafeRedirectDelegate()
    private static let safeSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.waitsForConnectivity = false
        return URLSession(configuration: cfg, delegate: safeRedirectDelegate, delegateQueue: nil)
    }()

    /// Enforce HTTPS (or WSS) for every remote endpoint; allow cleartext only on explicit loopback.
    public static func validatedEndpointURL(
        _ raw: String,
        allowWebSocket: Bool = false,
        allowRemoteCleartext: Bool = false
    ) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              let host = url.host, !host.isEmpty else {
            return nil
        }
        let allowedSchemes: Set<String> = allowWebSocket ? ["https", "http", "wss", "ws"] : ["https", "http"]
        guard allowedSchemes.contains(scheme) else { return nil }
        if scheme == "http" || scheme == "ws" {
            let isLocal = EgressDisclosure.isLoopbackURL(trimmed)
            if !isLocal && !allowRemoteCleartext {
                return nil
            }
        }
        return url
    }

    /// Optional Tier-2 VLA / Dexter pointer lane returning normalized (0...1, 0...1) point.
    public static func locateTargetPoint(
        description: String,
        jpegData: Data,
        endpointURL: String,
        allowRemoteCleartext: Bool = false
    ) async -> CGPoint? {
        let envCleartext = ProcessInfo.processInfo.environment["GLIDER_DEXTER_ALLOW_CLEARTEXT"] == "1"
        guard let url = validatedEndpointURL(endpointURL, allowWebSocket: true, allowRemoteCleartext: allowRemoteCleartext || envCleartext),
              let scheme = url.scheme?.lowercased() else {
            await MainActor.run {
                RuntimeState.shared.log("Pointer lane refused invalid or cleartext remote endpoint; use https://, wss://, or loopback.")
            }
            return nil
        }

        if scheme == "ws" || scheme == "wss" {
            return await locateViaWebSocketPointer(url: url, description: description, jpegData: jpegData)
        }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 8
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let key = KeychainStore.load(.vla), !key.isEmpty {
            req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        let body: [String: Any] = [
            "instruction": description,
            "image_jpeg_base64": jpegData.base64EncodedString()
        ]
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        guard let (data, resp) = try? await safeSession.data(for: req),
              let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let x = (obj["x"] as? NSNumber)?.doubleValue,
              let y = (obj["y"] as? NSNumber)?.doubleValue,
              x >= 0, x <= 1, y >= 0, y <= 1 else {
            return nil
        }
        return CGPoint(x: x, y: y)
    }

    private static func locateViaWebSocketPointer(url: URL, description: String, jpegData: Data) async -> CGPoint? {
        var req = URLRequest(url: url)
        req.timeoutInterval = 8
        if let key = KeychainStore.load(.vla), !key.isEmpty {
            req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        let ws = URLSession.shared.webSocketTask(with: req)
        ws.resume()
        defer { ws.cancel(with: .normalClosure, reason: nil) }
        let payload: [String: Any] = [
            "instruction": description,
            "image_jpeg_base64": jpegData.base64EncodedString()
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let text = String(data: data, encoding: .utf8) else { return nil }
        do {
            try await ws.send(.string(text))
            let msg = try await ws.receive()
            let replyData: Data
            switch msg {
            case .string(let s): replyData = Data(s.utf8)
            case .data(let d): replyData = d
            @unknown default: return nil
            }
            if let obj = try? JSONSerialization.jsonObject(with: replyData) as? [String: Any],
               let x = (obj["x"] as? NSNumber)?.doubleValue,
               let y = (obj["y"] as? NSNumber)?.doubleValue,
               x >= 0, x <= 1, y >= 0, y <= 1 {
                return CGPoint(x: x, y: y)
            }
        } catch {
            return nil
        }
        return nil
    }

    /// Test provider reachability within 20 tokens for `glider --doctor --ping`.
    public static func pingProvider(spec: String? = nil, config: GliderConfig) async -> (ok: Bool, detail: String) {
        let vendor: String
        let model: String
        if let spec, spec.contains(":") {
            let parts = spec.split(separator: ":", maxSplits: 1)
            vendor = String(parts[0]).lowercased()
            model = String(parts[1])
        } else {
            vendor = config.brainMode.rawValue.lowercased()
            model = activeModel(for: config)
        }
        let start = Date()
        let elapsed = { Int(Date().timeIntervalSince(start) * 1000) }
        let res: (ok: Bool, text: String)
        switch vendor {
        case "anthropic":
            guard let key = KeychainStore.load(.anthropic) else { return (false, "No key for Anthropic (ANTHROPIC_API_KEY)") }
            res = await oneShotAnthropic(system: "Reply with OK.", user: "Ping", jpegB64: nil, model: model, apiKey: key, maxTokens: 20, timeoutSeconds: 15)
        case "openai":
            guard let key = KeychainStore.load(.openai) else { return (false, "No key for OpenAI (OPENAI_API_KEY)") }
            res = await oneShotOpenAICompatible(endpoint: "https://api.openai.com/v1/chat/completions", system: "Reply with OK.", user: "Ping", jpegB64: nil, model: model, apiKey: key, maxTokens: 20, timeoutSeconds: 15)
        case "gemini":
            guard let key = KeychainStore.load(.gemini) else { return (false, "No key for Gemini (GEMINI_API_KEY)") }
            res = await oneShotGemini(system: "Reply with OK.", user: "Ping", jpegB64: nil, model: model, apiKey: key, maxTokens: 20, timeoutSeconds: 15)
        case "openrouter":
            guard let key = KeychainStore.load(.openrouter) else { return (false, "No key for OpenRouter (OPENROUTER_API_KEY)") }
            res = await oneShotOpenAICompatible(endpoint: "https://openrouter.ai/api/v1/chat/completions", system: "Reply with OK.", user: "Ping", jpegB64: nil, model: model, apiKey: key, maxTokens: 20, timeoutSeconds: 15)
        case "deepseek":
            guard let key = KeychainStore.load(.deepseek) else { return (false, "No key for DeepSeek (DEEPSEEK_API_KEY)") }
            res = await oneShotOpenAICompatible(endpoint: "https://api.deepseek.com/v1/chat/completions", system: "Reply with OK.", user: "Ping", jpegB64: nil, model: model, apiKey: key, maxTokens: 20, timeoutSeconds: 15)
        case "ollama":
            let key = KeychainStore.load(.ollama) ?? ""
            res = await oneShotOpenAICompatible(endpoint: config.ollamaEndpointURL, system: "Reply with OK.", user: "Ping", jpegB64: nil, model: model, apiKey: key, maxTokens: 20, timeoutSeconds: 20)
        case "customopenai":
            let key = KeychainStore.load(.custom) ?? ""
            res = await oneShotOpenAICompatible(endpoint: config.customEndpointURL, system: "Reply with OK.", user: "Ping", jpegB64: nil, model: model, apiKey: key, maxTokens: 20, timeoutSeconds: 20)
        case "demo":
            return (true, "demo:offline OK (0ms)")
        default:
            return (false, "Unsupported ping vendor '\(vendor)'")
        }
        let clean = res.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if res.ok && !clean.isEmpty {
            return (true, "\(vendor):\(model) OK (\(elapsed())ms)")
        }
        if res.ok && clean.isEmpty {
            return (false, "\(vendor):\(model) inconclusive: returned empty text within 20 tokens")
        }
        return (false, "\(vendor):\(model) failed: \(scrubProviderError(clean))")
    }

    // Inline Settings probe for the active BrainMode respecting external egress consent.
    public static func testModelConnection(config: GliderConfig) async -> (ok: Bool, message: String) {
        let start = Date()
        let fmtElapsed: () -> String = {
            String(format: "%.2f s", max(0.01, Date().timeIntervalSince(start)))
        }
        if EgressDisclosure.requiresExternalConsent(for: config) {
            return (false, "Accept external data disclosure in Privacy first.")
        }
        switch config.brainMode {
        case .demo:
            return (true, "Working (\(fmtElapsed()))")
        case .claudeCode:
            guard let bin = ClaudeCodeRunner.resolveClaudeBinary(configuredPath: config.claudeCLIPath) else {
                return (false, "Claude Code CLI not found. Install it or set its path.")
            }
            let ok = await probeLocalBinaryVersion(path: bin)
            return ok
                ? (true, "Working (\(fmtElapsed()))")
                : (false, "Claude CLI failed to run at \(bin).")
        case .chatgptPlan:
            guard let bin = CodexPlanRunner.resolveCodexBinary(configuredPath: config.chatgptCLIPath) else {
                return (false, "Codex CLI not found. Install it or set its path.")
            }
            let ok = await probeLocalBinaryVersion(path: bin)
            return ok
                ? (true, "Working (\(fmtElapsed()))")
                : (false, "Codex CLI failed to run at \(bin).")
        case .anthropic, .openai, .gemini, .openrouter, .deepseek, .ollama, .customOpenAI:
            let res = await pingProvider(config: config)
            return res.ok
                ? (true, "Working (\(fmtElapsed()))")
                : (false, res.detail)
        }
    }

    private static func probeLocalBinaryVersion(path: String) async -> Bool {
        await Task.detached(priority: .utility) {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: path)
            proc.arguments = ["--version"]
            proc.standardOutput = Pipe()
            proc.standardError = Pipe()
            do {
                try proc.run()
                proc.waitUntilExit()
                return proc.terminationStatus == 0
            } catch {
                return false
            }
        }.value
    }

    /// Fetch live vision-capable models from OpenRouter or local Ollama for `glider --models`.
    public static func fetchModelCatalog(config: GliderConfig) async -> (ok: Bool, models: [String], detail: String) {
        if config.brainMode == .ollama {
            guard var comps = URLComponents(string: config.ollamaEndpointURL) else {
                return (false, [], "Invalid Ollama URL")
            }
            comps.path = "/api/tags"
            guard let url = comps.url else { return (false, [], "Invalid Ollama tags URL") }
            var req = URLRequest(url: url)
            req.timeoutInterval = 8
            if let key = KeychainStore.load(.ollama), !key.isEmpty {
                req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            }
            do {
                let (data, resp) = try await URLSession.shared.data(for: req)
                guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let list = obj["models"] as? [[String: Any]] else {
                    return (false, [], "Ollama server did not return a model list at \(url.absoluteString)")
                }
                let names = list.compactMap { $0["name"] as? String }.sorted()
                return (true, names, "Found \(names.count) local Ollama model(s)")
            } catch {
                return (false, [], "Could not reach Ollama at \(url.absoluteString): \(error.localizedDescription)")
            }
        }

        guard let url = URL(string: "https://openrouter.ai/api/v1/models") else {
            return (false, [], "Invalid OpenRouter catalog URL")
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 12
        if let key = KeychainStore.load(.openrouter), !key.isEmpty {
            req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let items = obj["data"] as? [[String: Any]] else {
                return (false, [], "OpenRouter catalog returned an error")
            }
            let visionModels = items.compactMap { item -> String? in
                guard let id = item["id"] as? String else { return nil }
                if let arch = item["architecture"] as? [String: Any],
                   let inputs = arch["input_modalities"] as? [String],
                   inputs.contains("image") {
                    return id
                }
                return nil
            }.sorted()
            return (true, Array(visionModels.prefix(60)), "Loaded \(visionModels.count) OpenRouter vision model(s)")
        } catch {
            return (false, [], "OpenRouter catalog error: \(error.localizedDescription)")
        }
    }

    // MARK: - Streaming transport with single transient retry

    private static func streamWithSingleRetry(
        config: GliderConfig,
        system: String,
        user: String,
        jpegB64: String?,
        extraJPEGImagesB64: [String] = [],
        dispatcher: StreamingLineDispatcher
    ) async -> (ok: Bool, fullText: String, errorText: String) {
        for attempt in 0..<2 {
            let result = await runSingleStreamAttempt(
                config: config,
                system: system,
                user: user,
                jpegB64: jpegB64,
                extraJPEGImagesB64: extraJPEGImagesB64,
                dispatcher: dispatcher
            )
            if result.ok {
                return (true, result.fullText, "")
            }
            let canRetry = attempt == 0 && result.retryable && dispatcher.dispatchedCount == 0 && !Task.isCancelled
            if !canRetry {
                return (false, result.fullText, result.errorText)
            }
            try? await Task.sleep(nanoseconds: 650_000_000)
        }
        return (false, "", "Request failed after retry.")
    }

    private static func runSingleStreamAttempt(
        config: GliderConfig,
        system: String,
        user: String,
        jpegB64: String?,
        extraJPEGImagesB64: [String] = [],
        dispatcher: StreamingLineDispatcher
    ) async -> (ok: Bool, fullText: String, errorText: String, retryable: Bool) {
        switch config.brainMode {
        case .anthropic:
            guard let key = KeychainStore.load(.anthropic) else {
                return (false, "", "No key for Anthropic. Add your key in Glider Settings > Models.", false)
            }
            return await streamAnthropic(system: system, user: user, jpegB64: jpegB64, extraJPEGImagesB64: extraJPEGImagesB64, model: config.anthropicModel, apiKey: key, dispatcher: dispatcher)

        case .openai:
            guard let key = KeychainStore.load(.openai) else {
                return (false, "", "No key for OpenAI. Add your key in Glider Settings > Models.", false)
            }
            return await streamOpenAICompatible(
                endpoint: "https://api.openai.com/v1/chat/completions",
                providerName: "OpenAI",
                system: system,
                user: user,
                jpegB64: jpegB64,
                extraJPEGImagesB64: extraJPEGImagesB64,
                model: config.openaiModel,
                apiKey: key,
                timeoutSeconds: 60,
                disableThinking: false,
                dispatcher: dispatcher
            )

        case .gemini:
            guard let key = KeychainStore.load(.gemini) else {
                return (false, "", "No key for Google Gemini. Add your key in Glider Settings > Models.", false)
            }
            return await streamGemini(system: system, user: user, jpegB64: jpegB64, extraJPEGImagesB64: extraJPEGImagesB64, model: config.geminiModel, apiKey: key, dispatcher: dispatcher)

        case .openrouter:
            guard let key = KeychainStore.load(.openrouter) else {
                return (false, "", "No key for OpenRouter. Add your key in Glider Settings > Models.", false)
            }
            return await streamOpenAICompatible(
                endpoint: "https://openrouter.ai/api/v1/chat/completions",
                providerName: "OpenRouter",
                system: system,
                user: user,
                jpegB64: jpegB64,
                extraJPEGImagesB64: extraJPEGImagesB64,
                model: config.openrouterModel,
                apiKey: key,
                timeoutSeconds: 60,
                disableThinking: false,
                extraHeaders: ["HTTP-Referer": "https://github.com/RO-29/glider", "X-Title": "Glider"],
                dispatcher: dispatcher
            )

        case .deepseek:
            guard let key = KeychainStore.load(.deepseek) else {
                return (false, "", "No key for DeepSeek. Add your key in Glider Settings > Models.", false)
            }
            return await streamOpenAICompatible(
                endpoint: "https://api.deepseek.com/v1/chat/completions",
                providerName: "DeepSeek",
                system: system,
                user: user,
                jpegB64: jpegB64,
                extraJPEGImagesB64: extraJPEGImagesB64,
                model: config.deepseekModel,
                apiKey: key,
                timeoutSeconds: 60,
                disableThinking: true,
                dispatcher: dispatcher
            )

        case .ollama:
            let key = KeychainStore.load(.ollama) ?? ""
            return await streamOpenAICompatible(
                endpoint: config.ollamaEndpointURL,
                providerName: "Ollama",
                system: system,
                user: user,
                jpegB64: jpegB64,
                extraJPEGImagesB64: extraJPEGImagesB64,
                model: config.ollamaModel,
                apiKey: key,
                timeoutSeconds: 300,
                disableThinking: true,
                dispatcher: dispatcher
            )

        case .customOpenAI:
            let key = KeychainStore.load(.custom) ?? ""
            let isLocal = EgressDisclosure.isLoopbackURL(config.customEndpointURL)
            return await streamOpenAICompatible(
                endpoint: config.customEndpointURL,
                providerName: "Custom Endpoint",
                system: system,
                user: user,
                jpegB64: jpegB64,
                extraJPEGImagesB64: extraJPEGImagesB64,
                model: config.customModel,
                apiKey: key,
                timeoutSeconds: isLocal ? 300 : 60,
                disableThinking: false,
                dispatcher: dispatcher
            )

        case .demo, .claudeCode, .chatgptPlan:
            return (false, "", "Unexpected brain dispatch path", false)
        }
    }

    private static func streamAnthropic(
        system: String,
        user: String,
        jpegB64: String?,
        extraJPEGImagesB64: [String] = [],
        model: String,
        apiKey: String,
        dispatcher: StreamingLineDispatcher
    ) async -> (ok: Bool, fullText: String, errorText: String, retryable: Bool) {
        guard let url = URL(string: "https://api.anthropic.com/v1/messages") else {
            return (false, "", "Invalid Anthropic URL", false)
        }
        var content: [[String: Any]] = []
        if let jpegB64 {
            content.append(["type": "image", "source": ["type": "base64", "media_type": "image/jpeg", "data": jpegB64]])
        }
        for extra in extraJPEGImagesB64 {
            content.append(["type": "image", "source": ["type": "base64", "media_type": "image/jpeg", "data": extra]])
        }
        content.append(["type": "text", "text": user])

        let payload: [String: Any] = [
            "model": model,
            "max_tokens": 1024,
            "stream": true,
            "system": system,
            "messages": [["role": "user", "content": content]]
        ]
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 60
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        req.httpBody = try? JSONSerialization.data(withJSONObject: payload)

        var full = ""
        var lineBuf = StreamLineBuffer()
        var truncated = false
        var sawTerminalFinish = false
        var aborted = false
        let reqStart = Date()

        do {
            let (bytes, resp) = try await safeSession.bytes(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard (200...299).contains(code) else {
                var bodyErr = ""
                for try await line in bytes.lines { bodyErr += line; if bodyErr.count > 300 { break } }
                return (false, "", "Anthropic (\(model)) HTTP \(code): \(bodyErr)", code == 429 || code >= 500)
            }
            for try await rawLine in bytes.lines {
                if Task.isCancelled || HardwareGuard.shared.isStopTriggered { aborted = true; break }
                guard rawLine.hasPrefix("data: ") else { continue }
                let jsonStr = String(rawLine.dropFirst(6))
                guard let data = jsonStr.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let eventType = obj["type"] as? String else { continue }
                if eventType == "content_block_delta",
                   let delta = obj["delta"] as? [String: Any],
                   let piece = delta["text"] as? String {
                    full.append(piece)
                    let inferenceMs = Int(Date().timeIntervalSince(reqStart) * 1000)
                    for line in lineBuf.push(piece) {
                        await dispatcher.dispatchLine(line, inferenceMs: inferenceMs)
                    }
                } else if eventType == "message_delta",
                          let delta = obj["delta"] as? [String: Any],
                          let stopReason = delta["stop_reason"] as? String {
                    if stopReason == "max_tokens" { truncated = true }
                    if !stopReason.isEmpty { sawTerminalFinish = true }
                } else if eventType == "message_stop" {
                    sawTerminalFinish = true
                }
            }
            let incomplete = aborted || truncated || !sawTerminalFinish
            let inferenceMs = Int(Date().timeIntervalSince(reqStart) * 1000)
            for tail in lineBuf.finish(truncated: incomplete) {
                await dispatcher.dispatchLine(tail, inferenceMs: inferenceMs)
            }
            if aborted { return (false, full, "Cancelled.", false) }
            if incomplete {
                return (false, full, "Anthropic (\(model)) stream ended before completion (truncated=\(truncated)).", true)
            }
            return (true, full, "", false)
        } catch {
            return (false, full, "Anthropic (\(model)) error: \(error.localizedDescription)", true)
        }
    }

    private static func streamOpenAICompatible(
        endpoint: String,
        providerName: String,
        system: String,
        user: String,
        jpegB64: String?,
        extraJPEGImagesB64: [String] = [],
        model: String,
        apiKey: String,
        timeoutSeconds: Double,
        disableThinking: Bool,
        extraHeaders: [String: String] = [:],
        dispatcher: StreamingLineDispatcher
    ) async -> (ok: Bool, fullText: String, errorText: String, retryable: Bool) {
        guard let url = validatedEndpointURL(endpoint) else {
            return (false, "", "Refused invalid or cleartext remote \(providerName) endpoint URL: \(endpoint) (use https:// or loopback)", false)
        }
        var userContent: [[String: Any]] = [["type": "text", "text": user]]
        if let jpegB64 {
            userContent.append(["type": "image_url", "image_url": ["url": "data:image/jpeg;base64,\(jpegB64)"]])
        }
        for extra in extraJPEGImagesB64 {
            userContent.append(["type": "image_url", "image_url": ["url": "data:image/jpeg;base64,\(extra)"]])
        }
        var payload: [String: Any] = [
            "model": model,
            "max_tokens": 1024,
            "stream": true,
            "messages": [
                ["role": "system", "content": system],
                ["role": "user", "content": userContent]
            ]
        ]
        if disableThinking {
            payload["think"] = false
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = timeoutSeconds
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !apiKey.isEmpty {
            req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        for (k, v) in extraHeaders { req.setValue(v, forHTTPHeaderField: k) }
        req.httpBody = try? JSONSerialization.data(withJSONObject: payload)

        var full = ""
        var lineBuf = StreamLineBuffer()
        var truncated = false
        var sawTerminalFinish = false
        var aborted = false
        let reqStart = Date()

        do {
            let (bytes, resp) = try await safeSession.bytes(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard (200...299).contains(code) else {
                var bodyErr = ""
                for try await line in bytes.lines { bodyErr += line; if bodyErr.count > 300 { break } }
                let hint = code == 404 ? " (check that model '\(model)' is installed or named accurately)" : ""
                return (false, "", "\(providerName) (\(model)) HTTP \(code)\(hint): \(bodyErr)", code == 429 || code >= 500)
            }
            for try await rawLine in bytes.lines {
                if Task.isCancelled || HardwareGuard.shared.isStopTriggered { aborted = true; break }
                guard rawLine.hasPrefix("data: ") else { continue }
                let jsonStr = String(rawLine.dropFirst(6)).trimmingCharacters(in: .whitespaces)
                if jsonStr == "[DONE]" {
                    sawTerminalFinish = true
                    break
                }
                guard let data = jsonStr.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let choices = obj["choices"] as? [[String: Any]],
                      let first = choices.first else { continue }
                if let finish = first["finish_reason"] as? String, !finish.isEmpty {
                    sawTerminalFinish = true
                    if finish == "length" { truncated = true }
                }
                if let delta = first["delta"] as? [String: Any],
                   let piece = delta["content"] as? String, !piece.isEmpty {
                    full.append(piece)
                    let inferenceMs = Int(Date().timeIntervalSince(reqStart) * 1000)
                    for line in lineBuf.push(piece) {
                        await dispatcher.dispatchLine(line, inferenceMs: inferenceMs)
                    }
                }
            }
            let incomplete = aborted || truncated || !sawTerminalFinish
            let inferenceMs = Int(Date().timeIntervalSince(reqStart) * 1000)
            for tail in lineBuf.finish(truncated: incomplete) {
                await dispatcher.dispatchLine(tail, inferenceMs: inferenceMs)
            }
            if aborted { return (false, full, "Cancelled.", false) }
            if incomplete {
                return (false, full, "\(providerName) (\(model)) stream ended before completion (truncated=\(truncated)).", true)
            }
            return (true, full, "", false)
        } catch {
            let localHint = providerName == "Ollama" ? " Run `ollama serve` and `ollama pull \(model)`." : ""
            return (false, full, "\(providerName) (\(model)) error: \(error.localizedDescription)\(localHint)", true)
        }
    }

    private static func streamGemini(
        system: String,
        user: String,
        jpegB64: String?,
        extraJPEGImagesB64: [String] = [],
        model: String,
        apiKey: String,
        dispatcher: StreamingLineDispatcher
    ) async -> (ok: Bool, fullText: String, errorText: String, retryable: Bool) {
        let escapedModel = model.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? model
        let urlStr = "https://generativelanguage.googleapis.com/v1beta/models/\(escapedModel):streamGenerateContent?alt=sse"
        guard let url = URL(string: urlStr) else {
            return (false, "", "Invalid Gemini URL", false)
        }
        var parts: [[String: Any]] = [["text": user]]
        if let jpegB64 {
            parts.append(["inline_data": ["mime_type": "image/jpeg", "data": jpegB64]])
        }
        for extra in extraJPEGImagesB64 {
            parts.append(["inline_data": ["mime_type": "image/jpeg", "data": extra]])
        }
        let payload: [String: Any] = [
            "system_instruction": ["parts": [["text": system]]],
            "contents": [["role": "user", "parts": parts]],
            "generationConfig": ["maxOutputTokens": 1024]
        ]
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 60
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        req.httpBody = try? JSONSerialization.data(withJSONObject: payload)

        var full = ""
        var lineBuf = StreamLineBuffer()
        var truncated = false
        var sawTerminalFinish = false
        var aborted = false
        let reqStart = Date()

        do {
            let (bytes, resp) = try await safeSession.bytes(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard (200...299).contains(code) else {
                var bodyErr = ""
                for try await line in bytes.lines { bodyErr += line; if bodyErr.count > 300 { break } }
                return (false, "", "Gemini (\(model)) HTTP \(code): \(bodyErr)", code == 429 || code >= 500)
            }
            for try await rawLine in bytes.lines {
                if Task.isCancelled || HardwareGuard.shared.isStopTriggered { aborted = true; break }
                guard rawLine.hasPrefix("data: ") else { continue }
                let jsonStr = String(rawLine.dropFirst(6))
                guard let data = jsonStr.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let candidates = obj["candidates"] as? [[String: Any]],
                      let first = candidates.first else { continue }
                if let finish = first["finishReason"] as? String, !finish.isEmpty {
                    sawTerminalFinish = true
                    if finish == "MAX_TOKENS" { truncated = true }
                }
                if let content = first["content"] as? [String: Any],
                   let pArr = content["parts"] as? [[String: Any]] {
                    for p in pArr {
                        if let piece = p["text"] as? String, !piece.isEmpty {
                            full.append(piece)
                            let inferenceMs = Int(Date().timeIntervalSince(reqStart) * 1000)
                            for line in lineBuf.push(piece) {
                                await dispatcher.dispatchLine(line, inferenceMs: inferenceMs)
                            }
                        }
                    }
                }
            }
            let incomplete = aborted || truncated || !sawTerminalFinish
            let inferenceMs = Int(Date().timeIntervalSince(reqStart) * 1000)
            for tail in lineBuf.finish(truncated: incomplete) {
                await dispatcher.dispatchLine(tail, inferenceMs: inferenceMs)
            }
            if aborted { return (false, full, "Cancelled.", false) }
            if incomplete {
                return (false, full, "Gemini (\(model)) stream ended before completion (truncated=\(truncated)).", true)
            }
            return (true, full, "", false)
        } catch {
            return (false, full, "Gemini (\(model)) error: \(error.localizedDescription)", true)
        }
    }

    // MARK: - One-shot helpers for DecisionEngine & --doctor --ping

    public static func oneShotAnthropic(
        system: String,
        user: String,
        jpegB64: String?,
        model: String,
        apiKey: String,
        maxTokens: Int = 512,
        timeoutSeconds: Double = 30
    ) async -> (ok: Bool, text: String) {
        guard let url = URL(string: "https://api.anthropic.com/v1/messages") else {
            return (false, "Invalid Anthropic URL")
        }
        var content: [[String: Any]] = []
        if let jpegB64 {
            content.append(["type": "image", "source": ["type": "base64", "media_type": "image/jpeg", "data": jpegB64]])
        }
        content.append(["type": "text", "text": user])
        let payload: [String: Any] = [
            "model": model,
            "max_tokens": maxTokens,
            "system": system,
            "messages": [["role": "user", "content": content]]
        ]
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = timeoutSeconds
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        req.httpBody = try? JSONSerialization.data(withJSONObject: payload)
        do {
            let (data, resp) = try await safeSession.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard (200...299).contains(code) else { return (false, "Anthropic HTTP \(code)") }
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let blocks = obj["content"] as? [[String: Any]],
               let text = blocks.compactMap({ $0["text"] as? String }).first {
                return (true, text)
            }
            return (false, "Unreadable Anthropic response")
        } catch {
            return (false, "Anthropic error: \(error.localizedDescription)")
        }
    }

    public static func oneShotOpenAICompatible(
        endpoint: String,
        system: String,
        user: String,
        jpegB64: String?,
        model: String,
        apiKey: String,
        maxTokens: Int = 512,
        timeoutSeconds: Double = 30
    ) async -> (ok: Bool, text: String) {
        guard let url = validatedEndpointURL(endpoint) else { return (false, "Refused invalid or cleartext remote endpoint URL") }
        var userContent: [[String: Any]] = [["type": "text", "text": user]]
        if let jpegB64 {
            userContent.append(["type": "image_url", "image_url": ["url": "data:image/jpeg;base64,\(jpegB64)"]])
        }
        let payload: [String: Any] = [
            "model": model,
            "max_tokens": maxTokens,
            "messages": [
                ["role": "system", "content": system],
                ["role": "user", "content": userContent]
            ]
        ]
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = timeoutSeconds
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !apiKey.isEmpty {
            req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        req.httpBody = try? JSONSerialization.data(withJSONObject: payload)
        do {
            let (data, resp) = try await safeSession.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard (200...299).contains(code) else { return (false, "Model HTTP \(code)") }
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let choices = obj["choices"] as? [[String: Any]],
               let msg = choices.first?["message"] as? [String: Any],
               let text = msg["content"] as? String {
                return (true, text)
            }
            return (false, "Unreadable model response")
        } catch {
            return (false, "Model error: \(error.localizedDescription)")
        }
    }

    public static func oneShotGemini(
        system: String,
        user: String,
        jpegB64: String?,
        model: String,
        apiKey: String,
        maxTokens: Int = 512,
        timeoutSeconds: Double = 30
    ) async -> (ok: Bool, text: String) {
        let escapedModel = model.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? model
        guard let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(escapedModel):generateContent") else {
            return (false, "Invalid Gemini URL")
        }
        var parts: [[String: Any]] = [["text": user]]
        if let jpegB64 {
            parts.append(["inline_data": ["mime_type": "image/jpeg", "data": jpegB64]])
        }
        let payload: [String: Any] = [
            "system_instruction": ["parts": [["text": system]]],
            "contents": [["role": "user", "parts": parts]],
            "generationConfig": ["maxOutputTokens": maxTokens]
        ]
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = timeoutSeconds
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        req.httpBody = try? JSONSerialization.data(withJSONObject: payload)
        do {
            let (data, resp) = try await safeSession.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard (200...299).contains(code) else { return (false, "Gemini HTTP \(code)") }
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let candidates = obj["candidates"] as? [[String: Any]],
               let content = candidates.first?["content"] as? [String: Any],
               let pArr = content["parts"] as? [[String: Any]],
               let text = pArr.compactMap({ $0["text"] as? String }).first {
                return (true, text)
            }
            return (false, "Unreadable Gemini response")
        } catch {
            return (false, "Gemini error: \(error.localizedDescription)")
        }
    }

    private static func executeFullResponse(
        rawText: String,
        truncated: Bool,
        defaultSnapshotId: String,
        logicalBounds: CGRect,
        grid: CoordinateGrid,
        mode: ExecutionMode,
        providerLabel: String,
        observationMs: Int
    ) async -> (ok: Bool, reply: String) {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.contains("{") && trimmed.contains("\"actions\"") {
            return await parseAndExecuteJSONResponse(trimmed, defaultSnapshotId: defaultSnapshotId, mode: mode)
        }
        let dispatcher = StreamingLineDispatcher(
            snapshotId: defaultSnapshotId,
            logicalBounds: logicalBounds,
            grid: grid,
            mode: mode,
            providerLabel: providerLabel,
            observationMs: observationMs
        )
        var buf = StreamLineBuffer()
        for line in buf.push(rawText) {
            await dispatcher.dispatchLine(line, inferenceMs: 0)
        }
        for tail in buf.finish(truncated: truncated) {
            await dispatcher.dispatchLine(tail, inferenceMs: 0)
        }
        if let err = dispatcher.holdError { return (false, err) }
        if dispatcher.dispatchedCount == 0 { return (true, trimmed) }
        return (true, dispatcher.finalReply ?? "Done.")
    }

    private struct ModelPlan: Decodable {
        let reply: String?
        let actions: [BatchAction]?
    }

    private static func parseAndExecuteJSONResponse(
        _ raw: String,
        defaultSnapshotId: String,
        mode: ExecutionMode
    ) async -> (ok: Bool, reply: String) {
        guard let start = raw.firstIndex(of: "{"), let end = raw.lastIndex(of: "}") else {
            return (true, raw)
        }
        let slice = String(raw[start...end])
        guard let data = slice.data(using: .utf8),
              let plan = try? JSONDecoder().decode(ModelPlan.self, from: data) else {
            return (true, raw)
        }
        if let actions = plan.actions, !actions.isEmpty {
            let boundActions = actions.map { act -> BatchAction in
                guard act.snapshotId == nil, !defaultSnapshotId.isEmpty else { return act }
                return BatchAction(
                    id: act.id, op: act.op, target: act.target, role: act.role, near: act.near,
                    elementId: act.elementId, x: act.x, y: act.y, toX: act.toX, toY: act.toY,
                    w: act.w, h: act.h, text: act.text, clearFirst: act.clearFirst, keys: act.keys,
                    button: act.button, clickCount: act.clickCount, dx: act.dx, dy: act.dy,
                    ms: act.ms, timeoutMs: act.timeoutMs, expectChange: act.expectChange,
                    background: act.background, app: act.app, url: act.url, windowId: act.windowId,
                    layout: act.layout, menuPath: act.menuPath, annotation: act.annotation,
                    approvalToken: act.approvalToken, snapshotId: defaultSnapshotId
                )
            }
            let res = await BatchExecutor.shared.execute(actions: boundActions, interactiveGUI: true, modeOverride: mode)
            if let reason = res.holdReason, res.status != .completed {
                return (false, reason)
            }
        }
        return (true, plan.reply ?? "Done.")
    }
}

/// Dispatches each parsed command line once as it arrives from a streaming planner and halts if SafetyGate rejects a step.
private final class StreamingLineDispatcher: @unchecked Sendable {
    private let lock = NSLock()
    private let snapshotId: String
    private let logicalBounds: CGRect
    private let grid: CoordinateGrid
    private let mode: ExecutionMode
    private let providerLabel: String
    private let observationMs: Int
    private var stepCounter: Int = 0
    private var seenLineFingerprints: Set<String> = []
    private var aborted = false
    private var _finalReply: String?
    private var _holdError: String?

    init(
        snapshotId: String,
        logicalBounds: CGRect,
        grid: CoordinateGrid,
        mode: ExecutionMode,
        providerLabel: String,
        observationMs: Int
    ) {
        self.snapshotId = snapshotId
        self.logicalBounds = logicalBounds
        self.grid = grid
        self.mode = mode
        self.providerLabel = providerLabel
        self.observationMs = observationMs
    }

    var dispatchedCount: Int { lock.withLock { stepCounter } }
    var finalReply: String? { lock.withLock { _finalReply } }
    var holdError: String? { lock.withLock { _holdError } }

    func dispatchLine(_ line: String, inferenceMs: Int) async {
        let shouldSkip = lock.withLock { aborted }
        if shouldSkip || Task.isCancelled || HardwareGuard.shared.isStopTriggered { return }

        let nextIdx: Int = lock.withLock {
            stepCounter += 1
            return stepCounter
        }
        let stepId = "stream_\(nextIdx)"
        guard let parsed = CommandGrammar.parseLine(
            line,
            stepId: stepId,
            logicalBounds: logicalBounds,
            grid: grid,
            snapshotId: snapshotId.isEmpty ? nil : snapshotId
        ) else {
            lock.withLock { stepCounter -= 1 }
            return
        }

        // Guarantee a streamed line runs at most once even if a transport reconnects.
        let fp = "\(nextIdx):\(line)"
        let inserted = lock.withLock { seenLineFingerprints.insert(fp).inserted }
        guard inserted else { return }

        switch parsed {
        case .taskAdd(let title):
            _ = TaskAndHistoryStore.shared.createTask(title: title, mode: mode, provider: providerLabel)
            await MainActor.run { RuntimeState.shared.refreshTasksAndHistory() }
            return
        case .taskActivate(let id):
            TaskAndHistoryStore.shared.updateTask(id: id, status: .active)
            await MainActor.run { RuntimeState.shared.refreshTasksAndHistory() }
            return
        case .taskDone(let id):
            TaskAndHistoryStore.shared.updateTask(id: id, status: .done)
            await MainActor.run { RuntimeState.shared.refreshTasksAndHistory() }
            return
        case .taskNote(let text):
            TaskAndHistoryStore.shared.addNoteToActiveTask(text)
            await MainActor.run { RuntimeState.shared.refreshTasksAndHistory() }
            return
        case .action(let action):
            if action.op == .done, let txt = action.text {
                lock.withLock { _finalReply = txt }
            }
            if action.op == .say, let txt = action.text {
                lock.withLock { if _finalReply == nil { _finalReply = txt } }
            }
            let dispStart = Date()
            let res = await BatchExecutor.shared.execute(
                actions: [action],
                interactiveGUI: true,
                modeOverride: mode
            )
            let dispMs = Int(Date().timeIntervalSince(dispStart) * 1000)
            TelemetryClock.shared.record(SixClockRecord(
                actionId: action.id,
                op: action.op.rawValue,
                mode: mode.rawValue,
                provider: providerLabel,
                outcome: res.status.rawValue,
                observationMs: nextIdx == 1 ? observationMs : 0,
                inferenceMs: inferenceMs,
                dispatchMs: dispMs
            ))
            // If SafetyGate rejects or user stops a step, halt the rest of this streamed reply immediately.
            if res.status != .completed {
                lock.withLock {
                    aborted = true
                    _holdError = res.holdReason ?? "Stopped at step \(action.id) (\(res.status.rawValue))."
                }
            }
        }
    }
}
