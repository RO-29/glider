import AVFoundation
import CoreGraphics
import Foundation

/// Always-on realtime voice + screen session over native WebSocket (Gemini Live, Full-Duplex Barge-In, OpenAI Realtime, or Demo Live).
@MainActor
public final class LiveSessionManager {
    public static let shared = LiveSessionManager()

    private var sessionToken: UInt64 = 0
    private var sessionStopEpoch: UInt64 = 0
    private var webSocket: URLSessionWebSocketTask?
    private var frameLoopTask: Task<Void, Never>?
    private var receiveTask: Task<Void, Never>?
    private var activeToolTask: Task<Void, Never>?
    private var audioEngine: AVAudioEngine?
    private var lastActionTime: Date = .distantPast
    private var lastFrameHash: UInt64 = 0
    private var isActingBusy = false

    private init() {}

    public var isRunning: Bool {
        RuntimeState.shared.isLiveModeActive
    }

    public func toggle() async {
        if isRunning {
            await stop(reason: "Live mode off")
        } else {
            let res = await start()
            if !res.ok {
                RuntimeState.shared.showReply(
                    title: "Live Mode Unavailable",
                    body: res.detail,
                    accentHex: "#F59E0B",
                    autoHideSeconds: 8,
                    isError: true
                )
            }
        }
    }

    public func start() async -> (ok: Bool, detail: String) {
        let cfg = RuntimeState.shared.config

        // Refuse Live mode with an exact setting name when local-only voice privacy is active.
        if cfg.liveProvider != .demo {
            if cfg.speechBackend == .whisperLocal {
                return (false, "Live mode is off while 'Local Whisper Server (127.0.0.1)' is selected in Settings > Voice. Switch Speech Backend to a hosted option to stream audio to Live mode.")
            }
            if cfg.strictOnDeviceSpeech {
                return (false, "Live mode is off while 'Require on-device speech recognition' is enabled in Settings > Privacy & Voice. Turn it off to allow Live mode audio streaming.")
            }
            if EgressDisclosure.requiresExternalConsent(for: cfg, liveActive: true) {
                return (false, "Review and accept external Live mode data disclosure in Settings > Privacy before starting Live mode.")
            }
        }

        if isRunning {
            return (true, "Live mode is already active.")
        }

        sessionToken &+= 1
        let myToken = sessionToken

        if cfg.liveProvider == .demo {
            RuntimeState.shared.isLiveModeActive = true
            RuntimeState.shared.phase = .listening
            RuntimeState.shared.statusText = "Live Demo (offline)"
            RuntimeState.shared.log("LiveSessionManager started (demo offline)")
            return (true, "Demo Live session started (offline).")
        }

        let wsReq: URLRequest
        switch cfg.liveProvider {
        case .geminiLive, .geminiLiveDuplex:
            guard let key = KeychainStore.load(.gemini) else {
                return (false, "No key for Gemini Live (GEMINI_API_KEY). Add your Gemini key in Settings > Models.")
            }
            let endpoint = "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent?key=\(key)"
            guard let url = URL(string: endpoint) else { return (false, "Invalid Gemini Live URL") }
            wsReq = URLRequest(url: url)

        case .openaiRealtime:
            guard let key = KeychainStore.load(.openai) else {
                return (false, "No key for OpenAI Realtime (OPENAI_API_KEY). Add your OpenAI key in Settings > Models.")
            }
            let model = cfg.liveModel.isEmpty ? "gpt-4o-realtime-preview" : cfg.liveModel
            guard let url = URL(string: "wss://api.openai.com/v1/realtime?model=\(model)") else {
                return (false, "Invalid OpenAI Realtime URL")
            }
            var r = URLRequest(url: url)
            r.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            r.setValue("realtime=v1", forHTTPHeaderField: "OpenAI-Beta")
            wsReq = r

        case .demo:
            return (true, "Demo")
        }

        let ws = URLSession.shared.webSocketTask(with: wsReq)
        ws.resume()
        self.webSocket = ws
        self.sessionStopEpoch = HardwareGuard.shared.currentStopEpoch
        RuntimeState.shared.isLiveModeActive = true
        RuntimeState.shared.phase = .listening
        RuntimeState.shared.statusText = "Live (\(cfg.liveProvider.displayName))"
        RuntimeState.shared.log("LiveSessionManager connected (\(cfg.liveProvider.rawValue))")

        let setupOK = await sendInitialSetup(ws: ws, config: cfg)
        // Re-verify session identity after setup suspension so Stop never races with mic startup.
        guard setupOK, !Task.isCancelled, self.sessionToken == myToken, self.isRunning, self.webSocket === ws else {
            if self.sessionToken == myToken {
                await stop(reason: setupOK ? "Cancelled during Live startup" : "Live setup handshake failed")
            }
            return (false, setupOK ? "Live startup cancelled." : "Live WebSocket setup failed.")
        }
        startFrameStreamingLoop(ws: ws, token: myToken)
        startReceiveLoop(ws: ws, token: myToken, config: cfg)
        startLiveMicrophone(ws: ws, token: myToken, config: cfg)
        return (true, "Live mode started (\(cfg.liveProvider.displayName)).")
    }

    public func stop(reason: String = "Stopped Live mode") async {
        sessionToken &+= 1
        frameLoopTask?.cancel()
        frameLoopTask = nil
        receiveTask?.cancel()
        receiveTask = nil
        activeToolTask?.cancel()
        activeToolTask = nil
        audioEngine?.inputNode.removeTap(onBus: 0)
        audioEngine?.stop()
        audioEngine = nil
        webSocket?.cancel(with: .normalClosure, reason: nil)
        webSocket = nil
        let hadBusyTool = isActingBusy
        isActingBusy = false
        if hadBusyTool {
            await BatchExecutor.shared.stopAndClear(clearHumanPauseLatch: false)
        }
        RuntimeState.shared.isLiveModeActive = false
        RuntimeState.shared.isMicListening = false
        RuntimeState.shared.audioLevel = 0
        if RuntimeState.shared.phase == .listening {
            RuntimeState.shared.phase = .idle
            RuntimeState.shared.statusText = "Ready"
        }
        RuntimeState.shared.log("LiveSessionManager stopped: \(reason)")
    }

    /// Push an already-redacted Screen-Pen annotated frame into the active Live session.
    public func sendAnnotatedFrame(jpegData: Data, caption: String? = nil) async {
        guard isRunning else { return }
        if let thumb = OverlayGeometry.makeThumbnailJPEG(from: jpegData) {
            RuntimeState.shared.setRedactedThumbnail(thumb)
        }
        let cfg = RuntimeState.shared.config
        if cfg.liveProvider == .demo {
            RuntimeState.shared.showReply(
                title: "Live Demo",
                body: "Received circled screen region for inspection.",
                autoHideSeconds: 4
            )
            return
        }
        guard let ws = webSocket else { return }
        let b64 = jpegData.base64EncodedString()
        let imgPayload: [String: Any] = cfg.liveProvider == .openaiRealtime
            ? ["type": "input_image", "image": b64, "mime_type": "image/jpeg"]
            : ["realtimeInput": ["mediaChunks": [["mimeType": "image/jpeg", "data": b64]]]]
        if let data = try? JSONSerialization.data(withJSONObject: imgPayload),
           let str = String(data: data, encoding: .utf8) {
            try? await ws.send(.string(str))
        }
        if let caption, !caption.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            await sendTypedPrompt(caption)
        }
    }

    /// Send a typed request with a fresh screenshot into an active Live session.
    public func sendTypedPrompt(_ text: String) async {
        guard isRunning else { return }
        if RuntimeState.shared.config.liveProvider == .demo {
            let res = await DirectModelClient.runOfflineDemoPlanner(prompt: text, mode: RuntimeState.shared.config.executionMode)
            RuntimeState.shared.showReply(title: "Live Demo", body: res.reply, autoHideSeconds: 6, isError: !res.ok, speakIfEnabled: true)
            return
        }
        guard let ws = webSocket else { return }
        await sendCurrentFrameNow(ws: ws, force: true)
        let cfg = RuntimeState.shared.config
        let payload: [String: Any]
        if cfg.liveProvider == .openaiRealtime {
            payload = [
                "type": "conversation.item.create",
                "item": ["type": "message", "role": "user", "content": [["type": "input_text", "text": text]]]
            ]
        } else {
            payload = [
                "clientContent": [
                    "turns": [["role": "user", "parts": [["text": text]]]],
                    "turnComplete": true
                ]
            ]
        }
        if let data = try? JSONSerialization.data(withJSONObject: payload),
           let str = String(data: data, encoding: .utf8) {
            try? await ws.send(.string(str))
        }
    }

    private func sendInitialSetup(ws: URLSessionWebSocketTask, config: GliderConfig) async -> Bool {
        let toolDefs: [[String: Any]] = [
            ["name": "act", "description": "Execute one or more Glider command grammar lines through SafetyGate.", "parameters": ["type": "object", "properties": ["commands": ["type": "string"]], "required": ["commands"]]],
            ["name": "find", "description": "Locate a UI target via Accessibility or Vision OCR.", "parameters": ["type": "object", "properties": ["target": ["type": "string"]], "required": ["target"]]],
            ["name": "check", "description": "Ask the fast decision engine whether a condition is satisfied.", "parameters": ["type": "object", "properties": ["question": ["type": "string"]], "required": ["question"]]],
            ["name": "say", "description": "Show a short reply card (and speak if enabled).", "parameters": ["type": "object", "properties": ["text": ["type": "string"]], "required": ["text"]]],
            ["name": "task", "description": "Hand a multi-step request to the full planner.", "parameters": ["type": "object", "properties": ["text": ["type": "string"]], "required": ["text"]]]
        ]

        let setup: [String: Any]
        if config.liveProvider == .openaiRealtime {
            setup = [
                "type": "session.update",
                "session": [
                    "instructions": "You are Glider Live, a macOS screen and voice agent. Use tools act, find, check, say, task. Stop immediately if the user says stop.",
                    "tools": toolDefs.map { ["type": "function", "name": $0["name"] ?? "", "description": $0["description"] ?? "", "parameters": $0["parameters"] ?? [:]] }
                ]
            ]
        } else {
            let modelName = config.liveModel.hasPrefix("models/") ? config.liveModel : "models/\(config.liveModel)"
            setup = [
                "setup": [
                    "model": modelName,
                    "systemInstruction": ["parts": [["text": "You are Glider Live, a macOS screen and voice agent. Use act, find, check, say, task. Obey 'stop' immediately."]]],
                    "tools": [["functionDeclarations": toolDefs]]
                ]
            ]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: setup),
              let str = String(data: data, encoding: .utf8) else {
            return false
        }
        do {
            try await ws.send(.string(str))
            return true
        } catch {
            return false
        }
    }

    private func startFrameStreamingLoop(ws: URLSessionWebSocketTask, token: UInt64) {
        frameLoopTask?.cancel()
        frameLoopTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.sessionToken == token, self.isRunning else { return }
                await self.sendCurrentFrameNow(ws: ws, force: false)
                // Send frames faster for 2s immediately after an action; slower when idle.
                let sinceAct = Date().timeIntervalSince(self.lastActionTime)
                let sleepMs: UInt64 = sinceAct < 2.0 ? 500 : (RuntimeState.shared.audioLevel > 0.08 ? 1000 : 2500)
                try? await Task.sleep(nanoseconds: sleepMs * 1_000_000)
            }
        }
    }

    private func sendCurrentFrameNow(ws: URLSessionWebSocketTask, force: Bool) async {
        let cfg = RuntimeState.shared.config
        let privateBid = cfg.isPrivateModeActive ? cfg.validatedPrivateBundleID : nil
        guard let raw = try? await ScreenStream.shared.captureLatest(
            excludedApps: cfg.excludedAppSet,
            privateAppBundleID: privateBid,
            requirePrivateApp: cfg.isPrivateModeActive,
            maxAgeSeconds: 0.45
        ) else { return }
        if !force && !FrameDiff.hasMeaningfulChange(from: lastFrameHash, to: raw.hash, thresholdBits: 2) {
            return
        }
        let visibleSecure = AccessibilityTree.shared.collectAllVisibleSecureFieldRects(in: raw.logicalBounds, excludedApps: cfg.excludedAppSet)
        if cfg.privacyShieldEnabled && !visibleSecure.coverageComplete { return }
        let secretRects: [CGRect]
        if cfg.privacyShieldEnabled {
            guard let obs = try? OCREngine.shared.recognizeThrowing(in: raw.image, accurate: false) else { return }
            secretRects = PrivacyShield.fullFrameSecretLogicalRects(from: obs, logicalBounds: raw.logicalBounds)
        } else {
            secretRects = []
        }
        guard let rendered = FrameRenderer.render(
            image: raw.image,
            logicalBounds: raw.logicalBounds,
            secureFieldLogicalRects: visibleSecure.rects,
            additionalSensitiveLogicalRects: secretRects,
            privacyShieldEnabled: cfg.privacyShieldEnabled,
            maxWidth: 1024,
            jpegQuality: 0.65
        ) else { return }

        lastFrameHash = raw.hash
        let b64 = rendered.frame.jpegData.base64EncodedString()
        let payload: [String: Any]
        if cfg.liveProvider == .openaiRealtime {
            payload = ["type": "input_image", "image": b64, "mime_type": "image/jpeg"]
        } else {
            payload = ["realtimeInput": ["mediaChunks": [["mimeType": "image/jpeg", "data": b64]]]]
        }
        if let data = try? JSONSerialization.data(withJSONObject: payload),
           let str = String(data: data, encoding: .utf8) {
            try? await ws.send(.string(str))
        }
    }

    private func startLiveMicrophone(ws: URLSessionWebSocketTask, token: UInt64, config: GliderConfig) {
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let tapFmt = input.outputFormat(forBus: 0)
        guard tapFmt.sampleRate > 0, tapFmt.channelCount > 0 else { return }
        guard let pcm16 = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: tapFmt, to: pcm16) else { return }

        let isDuplex = (config.liveProvider == .geminiLiveDuplex)
        let isOpenAI = (config.liveProvider == .openaiRealtime)
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 2048, format: nil) { buffer, _ in
            let ratio = 16_000.0 / max(1.0, buffer.format.sampleRate)
            let outFrames = AVAudioFrameCount(max(64, Int(Double(buffer.frameLength) * ratio) + 32))
            guard let outBuf = AVAudioPCMBuffer(pcmFormat: pcm16, frameCapacity: outFrames) else { return }
            final class OneShotAudioFeed: @unchecked Sendable {
                var fed = false
                let buffer: AVAudioPCMBuffer
                init(_ buffer: AVAudioPCMBuffer) { self.buffer = buffer }
            }
            let feed = OneShotAudioFeed(buffer)
            var err: NSError?
            converter.convert(to: outBuf, error: &err) { _, status in
                if feed.fed { status.pointee = .noDataNow; return nil }
                feed.fed = true; status.pointee = .haveData; return feed.buffer
            }
            guard err == nil, outBuf.frameLength > 0, let ptr = outBuf.int16ChannelData?[0] else { return }
            let count = Int(outBuf.frameLength)
            var sum: Double = 0
            for i in 0..<count { let s = Double(ptr[i]) / 32768.0; sum += s * s }
            let rms = sqrt(sum / Double(max(1, count)))
            let level = min(1.0, rms * 8.0)

            // Full-duplex barge-in: user speaking over Live stops spoken reply and cancels running actions immediately.
            if isDuplex && level > 0.22 {
                Task { @MainActor in
                    guard LiveSessionManager.shared.sessionToken == token else { return }
                    SpeechSynthesizer.shared.stopSpeaking()
                    LiveSessionManager.shared.activeToolTask?.cancel()
                    LiveSessionManager.shared.activeToolTask = nil
                    if LiveSessionManager.shared.isActingBusy {
                        await BatchExecutor.shared.stopAndClear(clearHumanPauseLatch: false)
                    }
                }
            }

            let rawBytes = Data(bytes: ptr, count: count * 2)
            let b64 = rawBytes.base64EncodedString()
            let msgObj: [String: Any] = isOpenAI
                ? ["type": "input_audio_buffer.append", "audio": b64]
                : ["realtimeInput": ["mediaChunks": [["mimeType": "audio/pcm;rate=16000", "data": b64]]]]
            if let data = try? JSONSerialization.data(withJSONObject: msgObj),
               let str = String(data: data, encoding: .utf8) {
                ws.send(.string(str)) { _ in }
            }
            Task { @MainActor in
                guard LiveSessionManager.shared.sessionToken == token else { return }
                RuntimeState.shared.audioLevel = level
            }
        }
        engine.prepare()
        if (try? engine.start()) != nil {
            self.audioEngine = engine
            RuntimeState.shared.isMicListening = true
        }
    }

    private func startReceiveLoop(ws: URLSessionWebSocketTask, token: UInt64, config: GliderConfig) {
        receiveTask?.cancel()
        receiveTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    let message = try await ws.receive()
                    guard let self, self.sessionToken == token else { return }
                    let data: Data
                    switch message {
                    case .string(let s): data = Data(s.utf8)
                    case .data(let d): data = d
                    @unknown default: continue
                    }
                    await self.handleServerMessage(data, ws: ws, token: token, config: config)
                } catch {
                    guard let self, self.sessionToken == token else { return }
                    await self.stop(reason: "Disconnected: \(DirectModelClient.scrubProviderError(error.localizedDescription))")
                    RuntimeState.shared.showReply(
                        title: "Live Mode Disconnected",
                        body: DirectModelClient.scrubProviderError(error.localizedDescription),
                        accentHex: "#F59E0B",
                        autoHideSeconds: 6,
                        isError: true
                    )
                    return
                }
            }
        }
    }

    private func isSessionValid(token: UInt64) -> Bool {
        sessionToken == token && isRunning && HardwareGuard.shared.currentStopEpoch == sessionStopEpoch && !HardwareGuard.shared.isHumanPauseLatched
    }

    private func handleServerMessage(_ data: Data, ws: URLSessionWebSocketTask, token: UInt64, config: GliderConfig) async {
        guard isSessionValid(token: token) else { return }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }

        // OpenAI Realtime tool call and transcript events.
        if config.liveProvider == .openaiRealtime, let evType = obj["type"] as? String {
            if evType == "response.function_call_arguments.done",
               let name = obj["name"] as? String,
               let callId = obj["call_id"] as? String {
                let rawArgs = (obj["arguments"] as? String) ?? "{}"
                let parsedArgs = (try? JSONSerialization.jsonObject(with: Data(rawArgs.utf8)) as? [String: Any]) ?? [:]
                guard isSessionValid(token: token) else { return }
                let resultText = await runOwnedLiveTool(name: name, args: parsedArgs, token: token, config: config)
                guard isSessionValid(token: token) else { return }
                let itemObj: [String: Any] = [
                    "type": "conversation.item.create",
                    "item": ["type": "function_call_output", "call_id": callId, "output": resultText]
                ]
                if let itemData = try? JSONSerialization.data(withJSONObject: itemObj),
                   let str = String(data: itemData, encoding: .utf8) {
                    try? await ws.send(.string(str))
                }
                let nextObj: [String: Any] = ["type": "response.create"]
                if let nextData = try? JSONSerialization.data(withJSONObject: nextObj),
                   let str = String(data: nextData, encoding: .utf8) {
                    try? await ws.send(.string(str))
                }
            } else if evType == "response.audio_transcript.done" || evType == "response.text.done" {
                let text = ((obj["transcript"] as? String) ?? (obj["text"] as? String) ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty && isSessionValid(token: token) {
                    RuntimeState.shared.showReply(title: "Glider Live", body: text, autoHideSeconds: 6, speakIfEnabled: true)
                }
            }
            return
        }

        // Gemini Live tool calls (recheck session validity before every individual call).
        if let toolCall = obj["toolCall"] as? [String: Any],
           let fnCalls = toolCall["functionCalls"] as? [[String: Any]] {
            for call in fnCalls {
                guard isSessionValid(token: token) else { return }
                let name = (call["name"] as? String) ?? ""
                let callId = (call["id"] as? String) ?? UUID().uuidString
                let args = (call["args"] as? [String: Any]) ?? [:]
                let resultText = await runOwnedLiveTool(name: name, args: args, token: token, config: config)
                guard isSessionValid(token: token) else { return }
                let respObj: [String: Any] = [
                    "toolResponse": [
                        "functionResponses": [["id": callId, "name": name, "response": ["result": resultText]]]
                    ]
                ]
                if let respData = try? JSONSerialization.data(withJSONObject: respObj),
                   let str = String(data: respData, encoding: .utf8) {
                    try? await ws.send(.string(str))
                }
            }
        }
        // Surface text replies from serverContent.
        if let sc = obj["serverContent"] as? [String: Any],
           let turn = sc["modelTurn"] as? [String: Any],
           let parts = turn["parts"] as? [[String: Any]] {
            let texts = parts.compactMap { $0["text"] as? String }.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            if !texts.isEmpty && isSessionValid(token: token) {
                RuntimeState.shared.showReply(title: "Glider Live", body: texts, autoHideSeconds: 6, speakIfEnabled: true)
            }
        }
    }

    private func runOwnedLiveTool(name: String, args: [String: Any], token: UInt64, config: GliderConfig) async -> String {
        guard isSessionValid(token: token) else { return "Live session stopped." }
        final class ToolResultBox: @unchecked Sendable { var text = "Cancelled." }
        let box = ToolResultBox()
        let task = Task { @MainActor [weak self] in
            guard let self, self.isSessionValid(token: token) else { return }
            box.text = await self.executeLiveTool(name: name, args: args, token: token, config: config)
        }
        activeToolTask = task
        await task.value
        if activeToolTask == task { activeToolTask = nil }
        return box.text
    }

    private func executeLiveTool(name: String, args: [String: Any], token: UInt64, config: GliderConfig) async -> String {
        guard isSessionValid(token: token) else { return "Live session stopped." }
        guard !isActingBusy else { return "Busy executing another live action; wait and retry." }
        isActingBusy = true
        defer { isActingBusy = false; lastActionTime = Date() }

        switch name {
        case "say":
            let text = (args["text"] as? String) ?? ""
            RuntimeState.shared.showReply(title: "Glider Live", body: text, autoHideSeconds: 6, speakIfEnabled: true)
            return "Said."

        case "find":
            let target = (args["target"] as? String) ?? ""
            let hit = await ElementResolver.resolve(
                action: BatchAction(id: "live_find", op: .hover, target: target),
                catalog: [],
                excludedApps: config.excludedAppSet,
                privacyShieldEnabled: config.privacyShieldEnabled,
                vlaEndpoint: config.vlaEndpointURL,
                privateAppBundleID: config.isPrivateModeActive ? config.validatedPrivateBundleID : nil,
                privateAppName: config.privateAppName,
                requirePrivateApp: config.isPrivateModeActive
            )
            if let hit {
                return "Found '\(hit.label)' at (\(Int(hit.point.x)),\(Int(hit.point.y))) via \(hit.tier.rawValue)"
            }
            return "Not found: \(target)"

        case "check":
            let q = (args["question"] as? String) ?? "Is the step done?"
            let dec = await DecisionEngine.decide(question: q, options: ["yes", "no"], contextSummary: "", jpegB64: nil, config: config)
            return "\(dec.answer): \(dec.reason)"

        case "task":
            let prompt = (args["text"] as? String) ?? ""
            let res = await DirectModelClient.runPrompt(prompt: prompt, config: config)
            return res.reply

        case "act":
            let cmds = (args["commands"] as? String) ?? ""
            let bounds = CGDisplayBounds(CGMainDisplayID())
            var actions: [BatchAction] = []
            for (idx, line) in cmds.split(separator: "\n").enumerated() {
                if case .action(let act) = CommandGrammar.parseLine(String(line), stepId: "live_\(idx + 1)", logicalBounds: bounds, grid: .normalized1000) {
                    actions.append(act)
                }
            }
            guard !actions.isEmpty else { return "No valid commands parsed." }
            guard isSessionValid(token: token) else { return "Live session stopped." }
            let res = await BatchExecutor.shared.execute(actions: actions, interactiveGUI: true, modeOverride: config.executionMode)
            return "status=\(res.status.rawValue) \(res.holdReason ?? res.executed.map(\.detail).joined(separator: "; "))"

        default:
            return "Unknown live tool: \(name)"
        }
    }
}
