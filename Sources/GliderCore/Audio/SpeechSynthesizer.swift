import AVFoundation
import Foundation

/// Optional spoken reply playback (Apple AVSpeechSynthesizer by default, optional OpenAI TTS). Off unless enabled.
@MainActor
public final class SpeechSynthesizer: NSObject {
    public static let shared = SpeechSynthesizer()

    private let synthesizer = AVSpeechSynthesizer()
    private var audioPlayer: AVAudioPlayer?
    private var openaiTask: Task<Void, Never>?

    private override init() {
        super.init()
    }

    public var isSpeaking: Bool {
        synthesizer.isSpeaking || (audioPlayer?.isPlaying == true)
    }

    public func stopSpeaking() {
        let wasSpeaking = isSpeaking
        openaiTask?.cancel()
        openaiTask = nil
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
        if audioPlayer?.isPlaying == true {
            audioPlayer?.stop()
        }
        audioPlayer = nil
        if wasSpeaking {
            SoundFeedback.noteSpeechStopped()
        }
    }

    public func speak(_ rawText: String, config: GliderConfig) {
        guard config.speakRepliesEnabled else { return }
        let cleaned = PrivacyShield.redactText(rawText)
            .replacingOccurrences(of: "`", with: "")
            .replacingOccurrences(of: "**", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        let shortText = String(cleaned.prefix(400))

        stopSpeaking()

        if config.openaiTTSEnabled,
           !EgressDisclosure.requiresExternalConsent(for: config),
           let key = KeychainStore.load(.openai), !key.isEmpty {
            openaiTask = Task { @MainActor [weak self] in
                guard let self else { return }
                if let audioData = await Self.fetchOpenAITTS(text: shortText, apiKey: key), !Task.isCancelled {
                    if let player = try? AVAudioPlayer(data: audioData) {
                        self.audioPlayer = player
                        player.prepareToPlay()
                        player.play()
                        return
                    }
                }
                if !Task.isCancelled {
                    self.speakApple(shortText, language: config.sttLanguage)
                }
            }
            return
        }

        speakApple(shortText, language: config.sttLanguage)
    }

    private func speakApple(_ text: String, language: String) {
        let utterance = AVSpeechUtterance(string: text)
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate * 1.05
        let lang = language.trimmingCharacters(in: .whitespacesAndNewlines)
        if !lang.isEmpty, let voice = AVSpeechSynthesisVoice(language: lang) {
            utterance.voice = voice
        }
        synthesizer.speak(utterance)
    }

    private nonisolated static func fetchOpenAITTS(text: String, apiKey: String) async -> Data? {
        guard let url = URL(string: "https://api.openai.com/v1/audio/speech") else { return nil }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 12
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        let body: [String: Any] = [
            "model": "gpt-4o-mini-tts",
            "voice": "alloy",
            "input": text,
            "response_format": "mp3"
        ]
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              !data.isEmpty else {
            return nil
        }
        return data
    }
}
