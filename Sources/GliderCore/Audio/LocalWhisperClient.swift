import Foundation

private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        // Refuse all redirects so loopback Whisper audio can never be bounced off-device.
        completionHandler(nil)
    }
}

/// Strict loopback-only Whisper HTTP client (127.0.0.1 / ::1, no redirects, no proxies, no API keys) plus opt-in hosted STT adapters.
public enum LocalWhisperClient {
    public static let availableOpenAISTTModels: [String] = [
        "gpt-4o-transcribe",
        "gpt-4o-mini-transcribe"
    ]

    private static let loopbackSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.connectionProxyDictionary = [:]
        cfg.httpShouldSetCookies = false
        cfg.timeoutIntervalForRequest = 20
        return URLSession(configuration: cfg, delegate: NoRedirectDelegate(), delegateQueue: nil)
    }()

    public static func isStrictLoopbackWhisperURL(_ raw: String) -> Bool {
        guard let comps = URLComponents(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = comps.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = comps.host?.lowercased() else {
            return false
        }
        return host == "127.0.0.1" || host == "::1" || host == "[::1]"
    }

    /// Encode 16 kHz mono Int16 PCM samples into a RIFF WAVE payload.
    public static func encodeWAV(pcm16Data: Data, sampleRate: UInt32 = 16_000) -> Data {
        var out = Data()
        let numChannels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let byteRate = sampleRate * UInt32(numChannels) * UInt32(bitsPerSample / 8)
        let blockAlign = numChannels * (bitsPerSample / 8)
        let dataSize = UInt32(pcm16Data.count)
        let riffSize = 36 + dataSize

        func appendLE<T: FixedWidthInteger>(_ val: T) {
            var le = val.littleEndian
            withUnsafeBytes(of: &le) { out.append(contentsOf: $0) }
        }
        out.append(contentsOf: Array("RIFF".utf8))
        appendLE(riffSize)
        out.append(contentsOf: Array("WAVE".utf8))
        out.append(contentsOf: Array("fmt ".utf8))
        appendLE(UInt32(16))
        appendLE(UInt16(1))
        appendLE(numChannels)
        appendLE(sampleRate)
        appendLE(byteRate)
        appendLE(blockAlign)
        appendLE(bitsPerSample)
        out.append(contentsOf: Array("data".utf8))
        appendLE(dataSize)
        out.append(pcm16Data)
        return out
    }

    /// Convert normalized 16 kHz mono Float32 samples into a RIFF WAVE Int16 payload.
    public static func encodeWAV(floatSamples: [Float], sampleRate: UInt32 = 16_000) -> Data {
        var pcm = Data(capacity: floatSamples.count * 2)
        for sample in floatSamples {
            let clamped = max(-1.0, min(1.0, sample))
            var intVal = Int16((clamped * 32767.0).rounded()).littleEndian
            withUnsafeBytes(of: &intVal) { pcm.append(contentsOf: $0) }
        }
        return encodeWAV(pcm16Data: pcm, sampleRate: sampleRate)
    }

    public static func transcribeLoopbackWhisper(
        wavData: Data,
        endpointURL: String,
        model: String = "",
        language: String = ""
    ) async -> (ok: Bool, text: String, error: String) {
        let trimmed = endpointURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isStrictLoopbackWhisperURL(trimmed), let url = URL(string: trimmed) else {
            return (false, "", "Local Whisper server must use literal 127.0.0.1 or ::1 (refused: \(trimmed)).")
        }
        let boundary = "GliderWhisper-\(UUID().uuidString)"
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 20
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        // Send no Authorization header to local whisper.cpp / mlx-whisper / Parakeet loopback endpoints.
        req.httpBody = buildMultipartAudio(
            wavData: wavData,
            boundary: boundary,
            model: trimmedModel.isEmpty ? nil : trimmedModel,
            language: language,
            prompt: nil
        )

        do {
            let (data, resp) = try await loopbackSession.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard (200...299).contains(code) else {
                return (false, "", "Local Whisper HTTP \(code)")
            }
            if let text = extractTranscript(from: data) {
                return (true, text, "")
            }
            return (false, "", "Local Whisper returned empty transcript")
        } catch {
            return (false, "", "Local Whisper unreachable: \(error.localizedDescription)")
        }
    }

    public static func transcribeHosted(
        backend: SpeechBackend,
        wavData: Data,
        language: String = "",
        strictOnDeviceSpeech: Bool = false,
        openaiModel: String = "gpt-4o-transcribe",
        vocabularyPrompt: String = ""
    ) async -> (ok: Bool, text: String, error: String) {
        if strictOnDeviceSpeech {
            return (false, "", "Blocked hosted STT: 'Require on-device speech recognition' is enabled")
        }
        switch backend {
        case .parakeetLocal, .appleOnDevice, .whisperLocal:
            return (false, "", "Not a hosted STT backend")

        case .openaiSTT:
            guard let key = KeychainStore.load(.openai) else {
                return (false, "", "No OpenAI API key for OpenAI STT")
            }
            guard let url = URL(string: "https://api.openai.com/v1/audio/transcriptions") else {
                return (false, "", "Invalid OpenAI STT URL")
            }
            let resolvedModel = openaiModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "gpt-4o-transcribe"
                : openaiModel.trimmingCharacters(in: .whitespacesAndNewlines)
            let boundary = "GliderSTT-\(UUID().uuidString)"
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.timeoutInterval = 20
            req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
            req.httpBody = buildMultipartAudio(
                wavData: wavData,
                boundary: boundary,
                model: resolvedModel,
                language: language,
                prompt: vocabularyPrompt
            )
            do {
                let (data, resp) = try await URLSession.shared.data(for: req)
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                guard (200...299).contains(code), let text = extractTranscript(from: data) else {
                    return (false, "", "OpenAI STT HTTP \(code)")
                }
                return (true, text, "")
            } catch {
                return (false, "", "OpenAI STT error: \(error.localizedDescription)")
            }

        case .geminiSTT:
            guard let key = KeychainStore.load(.gemini) else {
                return (false, "", "No Gemini API key for Gemini STT")
            }
            guard let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:generateContent") else {
                return (false, "", "Invalid Gemini STT URL")
            }
            let langNote = language.isEmpty ? "" : " Spoken language hint: \(language)."
            let vocabTrimmed = vocabularyPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
            let vocabNote = vocabTrimmed.isEmpty ? "" : " Domain vocabulary: \(vocabTrimmed)."
            let payload: [String: Any] = [
                "contents": [[
                    "role": "user",
                    "parts": [
                        ["text": "Transcribe this short macOS voice command verbatim. Output only the spoken words.\(langNote)\(vocabNote)"],
                        ["inline_data": ["mime_type": "audio/wav", "data": wavData.base64EncodedString()]]
                    ]
                ]],
                "generationConfig": ["maxOutputTokens": 120]
            ]
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.timeoutInterval = 20
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue(key, forHTTPHeaderField: "x-goog-api-key")
            req.httpBody = try? JSONSerialization.data(withJSONObject: payload)
            do {
                let (data, resp) = try await URLSession.shared.data(for: req)
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                guard (200...299).contains(code),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let cands = obj["candidates"] as? [[String: Any]],
                      let content = cands.first?["content"] as? [String: Any],
                      let parts = content["parts"] as? [[String: Any]],
                      let txt = parts.compactMap({ $0["text"] as? String }).first?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !txt.isEmpty else {
                    return (false, "", "Gemini STT HTTP \(code)")
                }
                return (true, txt, "")
            } catch {
                return (false, "", "Gemini STT error: \(error.localizedDescription)")
            }

        case .deepseekSTT:
            return (false, "", "DeepSeek does not expose a native audio STT endpoint; falling back to on-device speech.")
        }
    }

    public static func buildVocabularyPrompt(terms: [String], maxCharacters: Int = 500) -> String {
        var result = ""
        for term in terms {
            let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let next = result.isEmpty ? trimmed : "\(result), \(trimmed)"
            if next.count > maxCharacters { break }
            result = next
        }
        return result
    }

    internal static func buildMultipartAudio(
        wavData: Data,
        boundary: String,
        model: String?,
        language: String,
        prompt: String? = nil
    ) -> Data {
        var body = Data()
        func addField(_ name: String, _ value: String) {
            body.append(Data("--\(boundary)\r\n".utf8))
            body.append(Data("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".utf8))
            body.append(Data("\(value)\r\n".utf8))
        }
        if let model {
            let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedModel.isEmpty { addField("model", trimmedModel) }
        }
        let lang = language.trimmingCharacters(in: .whitespacesAndNewlines)
        if !lang.isEmpty { addField("language", lang) }
        if let prompt {
            let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedPrompt.isEmpty { addField("prompt", trimmedPrompt) }
        }
        addField("response_format", "json")

        body.append(Data("--\(boundary)\r\n".utf8))
        body.append(Data("Content-Disposition: form-data; name=\"file\"; filename=\"speech.wav\"\r\n".utf8))
        body.append(Data("Content-Type: audio/wav\r\n\r\n".utf8))
        body.append(wavData)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        return body
    }

    private static func extractTranscript(from data: Data) -> String? {
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let txt = (obj["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !txt.isEmpty {
            return txt
        }
        let plain = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return plain.isEmpty ? nil : plain
    }
}
