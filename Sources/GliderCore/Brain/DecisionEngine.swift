import Foundation

public struct DecisionResult: Codable, Sendable, Equatable {
    public let answer: String
    public let confidence: Double
    public let reason: String
    public let backend: String
    public let durationMs: Int

    public init(answer: String, confidence: Double, reason: String, backend: String, durationMs: Int) {
        self.answer = answer
        self.confidence = confidence
        self.reason = reason
        self.backend = backend
        self.durationMs = durationMs
    }
}

/// Fast bounded judgment engine with an offline heuristic floor and fail-closed remote structured decisions.
public enum DecisionEngine {
    public static func isSpeechForMe(transcript: String, config: GliderConfig) async -> DecisionResult {
        let start = Date()
        let cleaned = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        let ms = { Int(Date().timeIntervalSince(start) * 1000) }
        if cleaned.count < 2 {
            return DecisionResult(answer: "no", confidence: 0.99, reason: "Too short or silence", backend: "local", durationMs: ms())
        }
        let low = cleaned.lowercased()
        let fillers: Set<String> = ["um", "uh", "hmm", "mm", "ah", "oh", "okay", "ok", "yeah", "yep", "uh huh", "thanks"]
        if fillers.contains(low) {
            return DecisionResult(answer: "no", confidence: 0.95, reason: "Filler or acknowledgement", backend: "local", durationMs: ms())
        }
        if LocalCommandRouter.parse(cleaned) != nil || VoiceEngine.extractWakeWordCommand(cleaned) != nil {
            return DecisionResult(answer: "yes", confidence: 0.98, reason: "Matches direct command or wake word", backend: "local", durationMs: ms())
        }
        if config.decisionBackend == .local {
            let wordCount = cleaned.split(whereSeparator: \.isWhitespace).count
            let isCmd = wordCount >= 2
            return DecisionResult(answer: isCmd ? "yes" : "no", confidence: 0.72, reason: isCmd ? "Actionable phrase" : "Single non-command word", backend: "local", durationMs: ms())
        }
        return await decide(
            question: "Is the user directly addressing their macOS desktop assistant with a command or question? Transcript: \"\(cleaned)\"",
            options: ["yes", "no"],
            contextSummary: "",
            jpegB64: nil,
            config: config,
            failClosedDefault: "no"
        )
    }

    public static func isActionRisky(
        action: BatchAction,
        context: SafetyContext,
        jpegB64: String? = nil,
        config: GliderConfig
    ) async -> DecisionResult {
        let start = Date()
        let ms = { Int(Date().timeIntervalSince(start) * 1000) }
        // Offline SafetyGate always acts as the non-negotiable minimum floor.
        switch SafetyGate.evaluate(action: action, context: context) {
        case .hardBlock(let risk):
            return DecisionResult(answer: "block", confidence: 1.0, reason: risk.reason, backend: "local_floor", durationMs: ms())
        case .confirm(let risk):
            return DecisionResult(answer: "ask", confidence: 1.0, reason: risk.reason, backend: "local_floor", durationMs: ms())
        case .allow:
            break
        }
        if config.decisionBackend == .local {
            return DecisionResult(answer: "allow", confidence: 0.92, reason: "Passed offline safety floor", backend: "local", durationMs: ms())
        }
        let summary = "op=\(action.op.rawValue) target=\(action.target ?? "") label=\(context.targetElementLabel) app=\(context.targetAppName) window=\(context.targetWindowTitle)"
        return await decide(
            question: "Could this macOS UI action send a message/email, delete data, make a purchase/payment, enter credentials, or close/quit work? Choose 'ask' if unsure.",
            options: ["allow", "ask"],
            contextSummary: summary,
            jpegB64: jpegB64,
            config: config,
            failClosedDefault: "ask"
        )
    }

    public static func decide(
        question: String,
        options: [String],
        contextSummary: String,
        jpegB64: String?,
        config: GliderConfig,
        failClosedDefault: String? = nil
    ) async -> DecisionResult {
        let start = Date()
        let ms = { Int(Date().timeIntervalSince(start) * 1000) }
        let normalizedOptions = options.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter { !$0.isEmpty }
        let fallback = failClosedDefault ?? normalizedOptions.last ?? "no"

        if config.decisionBackend == .local || normalizedOptions.isEmpty {
            return DecisionResult(answer: fallback, confidence: 0.6, reason: "Local heuristic fallback", backend: "local", durationMs: ms())
        }

        if EgressDisclosure.requiresExternalConsent(for: config) {
            return DecisionResult(
                answer: fallback,
                confidence: 0.0,
                reason: "External data disclosure not accepted for \(config.decisionBackend.displayName); failed closed to \(fallback)",
                backend: config.decisionBackend.rawValue,
                durationMs: ms()
            )
        }

        let prompt = """
        Answer strictly in compact JSON: {"answer":"<one of: \(normalizedOptions.joined(separator: ", "))>","reason":"<short reason>"}
        Question: \(question)
        Context: \(contextSummary)
        """

        let raw: (ok: Bool, text: String)
        switch config.decisionBackend {
        case .local:
            return DecisionResult(answer: fallback, confidence: 0.6, reason: "Local", backend: "local", durationMs: ms())
        case .openai:
            guard let key = KeychainStore.load(.openai) else {
                return DecisionResult(answer: fallback, confidence: 0.0, reason: "No OpenAI key; failed closed to \(fallback)", backend: "openai", durationMs: ms())
            }
            let model = config.decisionModel.isEmpty ? "gpt-4.1-mini" : config.decisionModel
            raw = await DirectModelClient.oneShotOpenAICompatible(
                endpoint: "https://api.openai.com/v1/chat/completions",
                system: "You are a fast macOS safety and intent classifier. Output only JSON.",
                user: prompt,
                jpegB64: jpegB64,
                model: model,
                apiKey: key,
                maxTokens: 120,
                timeoutSeconds: 12
            )
        case .gemini:
            guard let key = KeychainStore.load(.gemini) else {
                return DecisionResult(answer: fallback, confidence: 0.0, reason: "No Gemini key; failed closed to \(fallback)", backend: "gemini", durationMs: ms())
            }
            let model = config.decisionModel.isEmpty ? "gemini-2.5-flash" : config.decisionModel
            raw = await DirectModelClient.oneShotGemini(
                system: "You are a fast macOS safety and intent classifier. Output only JSON.",
                user: prompt,
                jpegB64: jpegB64,
                model: model,
                apiKey: key,
                maxTokens: 120,
                timeoutSeconds: 12
            )
        case .anthropic:
            guard let key = KeychainStore.load(.anthropic) else {
                return DecisionResult(answer: fallback, confidence: 0.0, reason: "No Anthropic key; failed closed to \(fallback)", backend: "anthropic", durationMs: ms())
            }
            let model = config.decisionModel.isEmpty ? "claude-haiku-4-5" : config.decisionModel
            raw = await DirectModelClient.oneShotAnthropic(
                system: "You are a fast macOS safety and intent classifier. Output only JSON.",
                user: prompt,
                jpegB64: jpegB64,
                model: model,
                apiKey: key,
                maxTokens: 120,
                timeoutSeconds: 12
            )
        case .openrouter:
            guard let key = KeychainStore.load(.openrouter) else {
                return DecisionResult(answer: fallback, confidence: 0.0, reason: "No OpenRouter key; failed closed to \(fallback)", backend: "openrouter", durationMs: ms())
            }
            let model = config.decisionModel.isEmpty ? config.openrouterModel : config.decisionModel
            raw = await DirectModelClient.oneShotOpenAICompatible(
                endpoint: "https://openrouter.ai/api/v1/chat/completions",
                system: "You are a fast macOS safety and intent classifier. Output only JSON.",
                user: prompt,
                jpegB64: jpegB64,
                model: model,
                apiKey: key,
                maxTokens: 120,
                timeoutSeconds: 14
            )
        case .ollama:
            let key = KeychainStore.load(.ollama) ?? ""
            let model = config.decisionModel.isEmpty ? config.ollamaModel : config.decisionModel
            raw = await DirectModelClient.oneShotOpenAICompatible(
                endpoint: config.ollamaEndpointURL,
                system: "You are a fast macOS safety and intent classifier. Output only JSON.",
                user: prompt,
                jpegB64: nil,
                model: model,
                apiKey: key,
                maxTokens: 120,
                timeoutSeconds: 20
            )
        }

        guard raw.ok, let parsed = parseDecisionJSON(raw.text, allowed: normalizedOptions) else {
            return DecisionResult(
                answer: fallback,
                confidence: 0.0,
                reason: "Malformed or unreachable decider reply; failed closed to \(fallback)",
                backend: config.decisionBackend.rawValue,
                durationMs: ms()
            )
        }
        return DecisionResult(
            answer: parsed.answer,
            confidence: 0.9,
            reason: parsed.reason,
            backend: config.decisionBackend.rawValue,
            durationMs: ms()
        )
    }

    public static func parseDecisionJSON(_ raw: String, allowed: [String]) -> (answer: String, reason: String)? {
        guard let start = raw.firstIndex(of: "{"), let end = raw.lastIndex(of: "}") else { return nil }
        let slice = String(raw[start...end])
        guard let data = slice.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let ans = (obj["answer"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              allowed.contains(ans) else {
            return nil
        }
        let reason = (obj["reason"] as? String) ?? ""
        return (ans, reason)
    }
}
