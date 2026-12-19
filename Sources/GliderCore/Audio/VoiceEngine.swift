import AVFoundation
import CoreAudio
import CoreMedia
import FluidAudio
import Foundation
#if canImport(Speech)
import Speech
#endif

private final class SpeakerTapHolder: @unchecked Sendable {
    private let ref: AnyObject?

    init() {
        if #available(macOS 14.2, *) {
            self.ref = SystemSpeakerReference()
        } else {
            self.ref = nil
        }
    }

    var isLive: Bool {
        if #available(macOS 14.2, *), let r = ref as? SystemSpeakerReference {
            return r.isEffectivelyCapturing
        }
        return false
    }

    func start() {
        if #available(macOS 14.2, *), let r = ref as? SystemSpeakerReference {
            r.start()
        }
    }

    func stop() {
        if #available(macOS 14.2, *), let r = ref as? SystemSpeakerReference {
            r.stop()
        }
    }

    func snapshot(at hostTimeSeconds: Double) -> SpeakerWindowSnapshot {
        if #available(macOS 14.2, *), let r = ref as? SystemSpeakerReference {
            return r.snapshot(at: hostTimeSeconds)
        }
        return .unavailable
    }
}

private final class OneShotPCMBufferBox: @unchecked Sendable {
    private var buffer: AVAudioPCMBuffer?
    init(_ buffer: AVAudioPCMBuffer) { self.buffer = buffer }
    func take() -> AVAudioPCMBuffer? {
        let out = buffer
        buffer = nil
        return out
    }
}

/// Lock-protected 16 kHz Float32 sample accumulator safe to append from CoreAudio's realtime thread.
private final class PTTCaptureStore: @unchecked Sendable {
    private let lock = NSLock()
    private var samples: [Float] = []
    private var peakRMS: Double = 0
    private let maxSamples: Int

    init(maxSamples: Int = 16_000 * 90) {
        self.maxSamples = maxSamples
    }

    func reset() {
        lock.withLock {
            samples.removeAll(keepingCapacity: true)
            peakRMS = 0
        }
    }

    func append(_ chunk: [Float], rms: Double) {
        lock.withLock {
            let room = max(0, maxSamples - samples.count)
            if room > 0 {
                samples.append(contentsOf: chunk.prefix(room))
            }
            if rms > peakRMS { peakRMS = rms }
        }
    }

    func drain() -> (samples: [Float], peakRMS: Double) {
        lock.withLock {
            let s = samples
            let p = peakRMS
            samples.removeAll(keepingCapacity: false)
            peakRMS = 0
            return (s, p)
        }
    }
}

@MainActor
private final class ModernSegmentState {
    var cutoffTime = CMTime.zero
    var committed = ""
}

/// Converts incoming CoreAudio tap buffers into 16 kHz mono Float32 samples, recreating converter on format changes.
private final class Float16kResampler: @unchecked Sendable {
    private let lock = NSLock()
    private let targetFormat: AVAudioFormat
    private var converter: AVAudioConverter?
    private var sourceFormat: AVAudioFormat?

    init?(initialSourceFormat: AVAudioFormat? = nil) {
        guard let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false) else {
            return nil
        }
        self.targetFormat = fmt
        if let initialSourceFormat, initialSourceFormat.sampleRate > 0, initialSourceFormat.channelCount > 0 {
            self.converter = AVAudioConverter(from: initialSourceFormat, to: fmt)
            self.sourceFormat = initialSourceFormat
        }
    }

    func convert(_ buffer: AVAudioPCMBuffer) -> (samples: [Float], rms: Double)? {
        let conv: AVAudioConverter? = lock.withLock {
            if converter == nil || sourceFormat != buffer.format {
                converter = AVAudioConverter(from: buffer.format, to: targetFormat)
                sourceFormat = buffer.format
            }
            return converter
        }
        guard let conv else { return nil }
        let ratio = 16_000.0 / max(1.0, buffer.format.sampleRate)
        let outCap = AVAudioFrameCount(max(64, Int(ceil(Double(buffer.frameLength) * ratio)) + 64))
        guard let outBuf = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCap) else { return nil }

        var err: NSError?
        let box = OneShotPCMBufferBox(buffer)
        let status = conv.convert(to: outBuf, error: &err) { _, outStatus in
            guard let next = box.take() else {
                outStatus.pointee = .noDataNow
                return nil
            }
            outStatus.pointee = .haveData
            return next
        }
        guard status != .error, err == nil, outBuf.frameLength > 0, let channel = outBuf.floatChannelData?[0] else {
            return nil
        }
        let count = Int(outBuf.frameLength)
        let ptr = UnsafeBufferPointer(start: channel, count: count)
        var sumSq: Double = 0
        for s in ptr {
            let v = Double(s)
            sumSq += v * v
        }
        let rms = sqrt(sumSq / Double(max(1, count)))
        return (Array(ptr), rms)
    }
}

#if canImport(Speech)
@available(macOS 26.0, *)
private final class AnalyzerAudioBridge: @unchecked Sendable {
    private let lock = NSLock()
    private var converter: AVAudioConverter?
    private var sourceFormat: AVAudioFormat?
    private var targetFormat: AVAudioFormat?
    private var continuation: AsyncStream<AnalyzerInput>.Continuation?
    private var sampleCursor: Int64 = 0
    private var conversionFailures: Int = 0

    func configure(to target: AVAudioFormat, continuation: AsyncStream<AnalyzerInput>.Continuation) {
        lock.withLock {
            self.converter = nil
            self.sourceFormat = nil
            self.targetFormat = target
            self.continuation = continuation
            self.sampleCursor = 0
            self.conversionFailures = 0
        }
    }

    func currentTime() -> CMTime {
        lock.withLock {
            guard let fmt = targetFormat else { return .zero }
            return CMTime(value: sampleCursor, timescale: CMTimeScale(max(1, Int(fmt.sampleRate))))
        }
    }

    func feed(_ buffer: AVAudioPCMBuffer) {
        let (conv, tgt, cont) = lock.withLock { () -> (AVAudioConverter?, AVAudioFormat?, AsyncStream<AnalyzerInput>.Continuation?) in
            guard let targetFormat, let continuation else { return (nil, nil, nil) }
            if converter == nil || sourceFormat != buffer.format {
                converter = AVAudioConverter(from: buffer.format, to: targetFormat)
                sourceFormat = buffer.format
            }
            return (converter, targetFormat, continuation)
        }
        guard let conv, let tgt, let cont else { return }

        let ratio = tgt.sampleRate / max(1.0, buffer.format.sampleRate)
        let outCap = AVAudioFrameCount(max(64, Int(Double(buffer.frameLength) * ratio) + 64))
        guard let outBuf = AVAudioPCMBuffer(pcmFormat: tgt, frameCapacity: outCap) else { return }

        var err: NSError?
        let box = OneShotPCMBufferBox(buffer)
        let status = conv.convert(to: outBuf, error: &err) { _, outStatus in
            guard let next = box.take() else {
                outStatus.pointee = .noDataNow
                return nil
            }
            outStatus.pointee = .haveData
            return next
        }
        guard status != .error, err == nil, outBuf.frameLength > 0 else {
            let count = lock.withLock { () -> Int in
                conversionFailures += 1
                return conversionFailures
            }
            if count == 1 || count % 50 == 0 {
                Task { @MainActor in
                    RuntimeState.shared.log("VoiceEngine: audio conversion warning (count=\(count))")
                }
            }
            return
        }

        let startSample: Int64 = lock.withLock {
            let s = sampleCursor
            sampleCursor += Int64(outBuf.frameLength)
            return s
        }
        let startTime = CMTime(value: startSample, timescale: CMTimeScale(max(1, Int(tgt.sampleRate))))
        cont.yield(AnalyzerInput(buffer: outBuf, bufferStartTime: startTime))
    }

    func stop() {
        let cont = lock.withLock { () -> AsyncStream<AnalyzerInput>.Continuation? in
            let c = continuation
            continuation = nil
            converter = nil
            return c
        }
        cont?.finish()
    }
}
#endif

/// Real-time on-device voice command engine supporting Parakeet TDT v3, Silero VAD, macOS 26 DictationTranscriber, and Whisper/hosted STT.
@MainActor
public final class VoiceEngine {
    public static let shared = VoiceEngine()

    public var onCommandCommitted: (@MainActor (String) -> Void)?
    public var onVoiceStopDetected: (@MainActor () -> Void)?

    public private(set) var isListening = false
    public private(set) var isPushToTalkHeld = false

    private var sessionID: UInt64 = 0
    private var audioEngine: AVAudioEngine?
    private var silenceTimer: Task<Void, Never>?
    private var wakeDiscardTimer: Task<Void, Never>?
    private var audioMonitorTask: Task<Void, Never>?
    private var vadConsumerTask: Task<Void, Never>?
    private var vadStreamContinuation: AsyncStream<[Float]>.Continuation?
    private var latestTranscript = ""

    private let speakerTapHolder = SpeakerTapHolder()
    private let speakerBleedGate = SpeakerBleedGate()
    private let cueSuppressionWindow = CueSuppressionWindow()
    private var lastSpeakerSuppressedAt: Double = 0

    private var legacyRecognizer: SFSpeechRecognizer?
    private var legacyRequest: SFSpeechAudioBufferRecognitionRequest?
    private var legacyTask: SFSpeechRecognitionTask?
    private var legacyFinalWaiter: CheckedContinuation<Void, Never>?

    private var modernStopHook: (() async -> Void)?
    private var modernFinalizeHook: (@Sendable () async -> Void)?
    private var modernResetHook: (() -> Void)?
    private var modernFeedHook: (@Sendable (AVAudioPCMBuffer) -> Void)?

    private var activeModernBox: ModernFeedBox?
    private var activeLegacyBox: LegacyRequestBox?
    private var modernReceivedAnyResult = false
    private var modernSpeechAccumulatedSeconds: Double = 0
    private var modernLastSpeechTickAt: Double = 0
    private var modernOwnerSession: UInt64 = 0
    private var legacySegmentID: UInt64 = 0

    // Push-to-Talk raw 16 kHz Float32 capture for Parakeet TDT v3, Local Whisper, and hosted STT.
    private var pttAudioEngine: AVAudioEngine?
    private let pttCaptureStore = PTTCaptureStore()
    private var pttSessionActive = false
    private var pttPendingStart = false
    private var pttGeneration: UInt64 = 0
    private var pttTranscriptionTask: Task<Void, Never>?

    private static let stallRealSpeechRMSThreshold: Double = 0.03
    private static let stallFallbackTimeoutSeconds: Double = 5.0
    private static let pttFinalizeTimeoutNs: UInt64 = 650_000_000

    private init() {}

    // Mute incoming mic buffers briefly while Glider plays an audio cue so chimes never trigger VAD.
    public func suppressMicForCue(duration: Double) {
        cueSuppressionWindow.suppress(for: duration)
    }

    /// Immediately cancel any pending Push-to-Talk startup, active recording, or in-flight transcription.
    public func cancelPushToTalk() {
        pttGeneration &+= 1
        pttPendingStart = false
        pttSessionActive = false
        isPushToTalkHeld = false
        pttTranscriptionTask?.cancel()
        pttTranscriptionTask = nil
        pttAudioEngine?.inputNode.removeTap(onBus: 0)
        pttAudioEngine?.stop()
        pttAudioEngine = nil
        _ = pttCaptureStore.drain()
        RuntimeState.shared.isPushToTalkHeld = false
        RuntimeState.shared.isMicListening = false
        RuntimeState.shared.audioLevel = 0
    }

    /// Hold-to-talk capture: stops spoken reply immediately, records while held, finalizes and transcribes on release.
    public func startPushToTalk() async {
        SpeechSynthesizer.shared.stopSpeaking()
        if pttSessionActive || pttPendingStart { return }

        let initialCfg = RuntimeState.shared.config
        if initialCfg.strictOnDeviceSpeech && !initialCfg.speechBackend.staysOnMac {
            RuntimeState.shared.showReply(
                title: "Hosted Speech Blocked",
                body: "Strict on-device speech is enabled in Settings > Voice. Switch Speech Backend to Parakeet TDT v3, Apple On-Device, or Local Whisper.",
                accentHex: "#F59E0B",
                autoHideSeconds: 6,
                isError: true
            )
            return
        }

        pttGeneration &+= 1
        let myGen = pttGeneration
        pttPendingStart = true
        isPushToTalkHeld = true
        RuntimeState.shared.isPushToTalkHeld = true

        if isListening {
            await stopListening(commitPending: false)
        }
        guard pttGeneration == myGen, pttPendingStart else { return }

        let perms = await Self.requestPermissions(requestSpeech: initialCfg.speechBackend == .appleOnDevice)
        guard pttGeneration == myGen, pttPendingStart else { return }
        guard perms.mic else {
            pttPendingStart = false
            isPushToTalkHeld = false
            RuntimeState.shared.isPushToTalkHeld = false
            RuntimeState.shared.showReply(
                title: "Microphone Required",
                body: "Allow Microphone access in System Settings > Privacy & Security.",
                autoHideSeconds: 5,
                isError: true
            )
            return
        }

        let cfg = RuntimeState.shared.config
        if cfg.strictOnDeviceSpeech && !cfg.speechBackend.staysOnMac {
            pttPendingStart = false
            isPushToTalkHeld = false
            RuntimeState.shared.isPushToTalkHeld = false
            return
        }

        // Reuse live streaming Apple Speech recognizer when Apple On-Device is selected.
        if cfg.speechBackend == .appleOnDevice {
            pttPendingStart = false
            pttSessionActive = true
            await startListening()
            if pttGeneration != myGen {
                await stopListening(commitPending: false)
            }
            return
        }

        let engine = AVAudioEngine()
        let input = engine.inputNode
        let tapFormat = Self.preferredTapFormat(for: input)
        guard let tapFormat, let resampler = Float16kResampler(initialSourceFormat: tapFormat) else {
            pttPendingStart = false
            pttSessionActive = true
            await startListening()
            return
        }

        pttCaptureStore.reset()
        pttPendingStart = false
        pttSessionActive = true
        RuntimeState.shared.isMicListening = true
        RuntimeState.shared.phase = .listening
        RuntimeState.shared.statusText = "Hold to talk (\(cfg.speechBackend.displayName))..."
        SoundFeedback.play(.startListen)

        input.removeTap(onBus: 0)
        input.installTap(
            onBus: 0,
            bufferSize: 1024,
            format: nil,
            block: Self.makePTTTap(resampler: resampler, store: pttCaptureStore, cueWindow: cueSuppressionWindow)
        )

        engine.prepare()
        do {
            try engine.start()
            self.pttAudioEngine = engine
        } catch {
            pttSessionActive = false
            isPushToTalkHeld = false
            RuntimeState.shared.isPushToTalkHeld = false
            RuntimeState.shared.isMicListening = false
            RuntimeState.shared.log("Push-to-Talk start failed: \(error.localizedDescription)")
        }
    }

    public func stopPushToTalk() async {
        // If released during permission suspension, cancel startup so recording never begins late.
        if pttPendingStart && !pttSessionActive {
            pttGeneration &+= 1
            pttPendingStart = false
            isPushToTalkHeld = false
            RuntimeState.shared.isPushToTalkHeld = false
            return
        }
        guard pttSessionActive else { return }
        pttSessionActive = false
        pttPendingStart = false
        let myGen = pttGeneration
        let stopEpochAtRelease = HardwareGuard.shared.currentStopEpoch
        let cfg = RuntimeState.shared.config

        // Apple Speech streaming PTT: finalize buffered trailing audio BEFORE snapshotting transcript.
        if pttAudioEngine == nil {
            await finalizeAndCommitApplePTT(
                generation: myGen,
                stopEpochAtRelease: stopEpochAtRelease,
                config: cfg
            )
            return
        }

        isPushToTalkHeld = false
        RuntimeState.shared.isPushToTalkHeld = false

        // Flush ~80 ms of trailing tap audio so the final word spoken on key release is not clipped.
        try? await Task.sleep(nanoseconds: 80_000_000)

        pttAudioEngine?.inputNode.removeTap(onBus: 0)
        pttAudioEngine?.stop()
        pttAudioEngine = nil
        RuntimeState.shared.isMicListening = false
        RuntimeState.shared.audioLevel = 0
        SoundFeedback.noteSpeechStopped()
        SoundFeedback.play(.stopListen)

        let (samples, peak) = pttCaptureStore.drain()

        // Skip silence-only recordings cleanly.
        if samples.count < 1600 || peak < 0.003 {
            RuntimeState.shared.phase = .idle
            RuntimeState.shared.statusText = "Ready"
            RuntimeState.shared.showReply(
                title: "No Audio Heard",
                body: "Glider captured silence. Check your macOS input microphone in System Settings > Sound.",
                accentHex: "#F59E0B",
                autoHideSeconds: 4,
                isError: true
            )
            return
        }

        RuntimeState.shared.phase = .thinking
        RuntimeState.shared.statusText = "Transcribing (\(cfg.speechBackend.displayName))..."

        pttTranscriptionTask?.cancel()
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            let raw = await self.transcribeSamples(samples, backend: cfg.speechBackend, config: cfg)
            guard !Task.isCancelled,
                  self.pttGeneration == myGen,
                  HardwareGuard.shared.currentStopEpoch == stopEpochAtRelease,
                  !HardwareGuard.shared.isHumanPauseLatched else {
                return
            }
            guard let raw, !raw.isEmpty else {
                RuntimeState.shared.phase = .idle
                RuntimeState.shared.statusText = "Ready"
                return
            }
            let corrected = CustomWords.apply(raw, config: cfg).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !corrected.isEmpty else {
                RuntimeState.shared.phase = .idle
                RuntimeState.shared.statusText = "Ready"
                return
            }
            if Self.isSpokenStopTranscript(corrected) {
                self.onVoiceStopDetected?()
                return
            }
            self.onCommandCommitted?(corrected)
        }
        pttTranscriptionTask = task
        await task.value
    }

    private func finalizeAndCommitApplePTT(
        generation myGen: UInt64,
        stopEpochAtRelease: UInt64,
        config cfg: GliderConfig
    ) async {
        // Stop mic input first while keeping recognizer callbacks open for finalization.
        audioEngine?.inputNode.removeTap(onBus: 0)
        audioEngine?.stop()
        audioEngine = nil
        speakerTapHolder.stop()
        speakerBleedGate.reset()
        RuntimeState.shared.isMicListening = false
        RuntimeState.shared.audioLevel = 0
        SoundFeedback.noteSpeechStopped()
        SoundFeedback.play(.stopListen)

        if let finalizeHook = modernFinalizeHook {
            modernFinalizeHook = nil
            await Self.awaitWithTimeout(timeoutNs: Self.pttFinalizeTimeoutNs) {
                await finalizeHook()
            }
        } else if activeLegacyBox != nil {
            activeLegacyBox?.endAndClear()
            await waitForLegacyFinal(timeoutNs: Self.pttFinalizeTimeoutNs)
        }

        let raw = latestTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        isPushToTalkHeld = false
        RuntimeState.shared.isPushToTalkHeld = false
        await stopListening(commitPending: false)

        guard pttGeneration == myGen,
              HardwareGuard.shared.currentStopEpoch == stopEpochAtRelease,
              !HardwareGuard.shared.isHumanPauseLatched,
              !HardwareGuard.shared.isStopTriggered else {
            return
        }
        guard !raw.isEmpty else {
            RuntimeState.shared.phase = .idle
            RuntimeState.shared.statusText = "Ready"
            return
        }
        let corrected = CustomWords.apply(raw, config: cfg).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !corrected.isEmpty else {
            RuntimeState.shared.phase = .idle
            RuntimeState.shared.statusText = "Ready"
            return
        }
        if Self.isSpokenStopTranscript(corrected) {
            onVoiceStopDetected?()
            return
        }
        onCommandCommitted?(corrected)
    }

    private func waitForLegacyFinal(timeoutNs: UInt64) async {
        let timeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: timeoutNs)
            self?.resolveLegacyFinalWaiter()
        }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            self.legacyFinalWaiter?.resume()
            self.legacyFinalWaiter = cont
        }
        timeoutTask.cancel()
    }

    private func resolveLegacyFinalWaiter() {
        let waiter = legacyFinalWaiter
        legacyFinalWaiter = nil
        waiter?.resume()
    }

    private nonisolated static func awaitWithTimeout(
        timeoutNs: UInt64,
        operation: @escaping @Sendable () async -> Void
    ) async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await operation() }
            group.addTask { try? await Task.sleep(nanoseconds: timeoutNs) }
            _ = await group.next()
            group.cancelAll()
        }
    }

    private func transcribeSamples(
        _ samples: [Float],
        backend: SpeechBackend,
        config cfg: GliderConfig
    ) async -> String? {
        let lang = cfg.sttLanguage
        let vocab = Self.effectiveContextualVocabulary(config: cfg)

        switch backend {
        case .parakeetLocal:
            do {
                let res = try await ParakeetEngine.shared.transcribe(samples16k: samples, applyVADTrim: true)
                if !res.text.isEmpty {
                    RuntimeState.shared.log("Parakeet TDT v3 transcribed in \(res.inferenceMs) ms")
                    return res.text
                }
                return nil
            } catch {
                RuntimeState.shared.log("Parakeet TDT v3 unavailable (\(error.localizedDescription)); falling back to Apple Speech")
                let wav = LocalWhisperClient.encodeWAV(floatSamples: samples)
                return await Self.transcribeWAVWithAppleSpeech(
                    wavData: wav,
                    requireOnDevice: cfg.strictOnDeviceSpeech,
                    languageHint: lang,
                    contextualStrings: vocab
                )
            }

        case .whisperLocal:
            let wav = LocalWhisperClient.encodeWAV(floatSamples: samples)
            let res = await LocalWhisperClient.transcribeLoopbackWhisper(
                wavData: wav,
                endpointURL: cfg.whisperLocalURL,
                model: cfg.whisperLocalModel,
                language: lang
            )
            if res.ok {
                return res.text
            }
            RuntimeState.shared.log("Local Whisper failed (\(res.error)); falling back strictly to Apple on-device STT")
            return await Self.transcribeWAVWithAppleSpeech(
                wavData: wav,
                requireOnDevice: true,
                languageHint: lang,
                contextualStrings: vocab
            )

        case .openaiSTT, .geminiSTT, .deepseekSTT:
            let wav = LocalWhisperClient.encodeWAV(floatSamples: samples)
            if cfg.strictOnDeviceSpeech {
                RuntimeState.shared.log("Blocked hosted STT under strict on-device speech policy")
                return nil
            }
            if EgressDisclosure.requiresExternalConsent(for: cfg) {
                RuntimeState.shared.log("Blocked hosted STT until external data disclosure is accepted in Settings")
                return nil
            }
            let prompt = LocalWhisperClient.buildVocabularyPrompt(terms: vocab)
            let res = await LocalWhisperClient.transcribeHosted(
                backend: backend,
                wavData: wav,
                language: lang,
                strictOnDeviceSpeech: cfg.strictOnDeviceSpeech,
                openaiModel: cfg.openaiSTTModel,
                vocabularyPrompt: prompt
            )
            if res.ok {
                return res.text
            }
            RuntimeState.shared.log("\(backend.displayName) failed (\(res.error)); falling back to Apple Speech")
            return await Self.transcribeWAVWithAppleSpeech(
                wavData: wav,
                requireOnDevice: cfg.strictOnDeviceSpeech,
                languageHint: lang,
                contextualStrings: vocab
            )

        case .appleOnDevice:
            let wav = LocalWhisperClient.encodeWAV(floatSamples: samples)
            return await Self.transcribeWAVWithAppleSpeech(
                wavData: wav,
                requireOnDevice: cfg.strictOnDeviceSpeech,
                languageHint: lang,
                contextualStrings: vocab
            )
        }
    }

    private nonisolated static func transcribeWAVWithAppleSpeech(
        wavData: Data,
        requireOnDevice: Bool,
        languageHint: String,
        contextualStrings: [String]
    ) async -> String? {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("glider-ptt-\(UUID().uuidString).wav")
        do {
            try wavData.write(to: tmp, options: [.atomic])
        } catch {
            return nil
        }
        defer { try? FileManager.default.removeItem(at: tmp) }

        #if canImport(Speech)
        if #available(macOS 26.0, *) {
            if let modern = await transcribeWAVWithModernAnalyzer(
                url: tmp,
                languageHint: languageHint,
                contextualStrings: contextualStrings
            ) {
                return modern
            }
        }
        #endif

        let locale = preferredSpeechLocale(strictOnDevice: requireOnDevice, languageHint: languageHint)
        guard let rec = SFSpeechRecognizer(locale: locale), rec.isAvailable else { return nil }
        if requireOnDevice && !rec.supportsOnDeviceRecognition {
            return nil
        }
        let req = SFSpeechURLRecognitionRequest(url: tmp)
        req.shouldReportPartialResults = false
        req.taskHint = .dictation
        req.addsPunctuation = true
        req.contextualStrings = contextualStrings
        if requireOnDevice {
            req.requiresOnDeviceRecognition = true
        }
        return await withCheckedContinuation { (cont: CheckedContinuation<String?, Never>) in
            let done = VoiceOnceBox()
            rec.recognitionTask(with: req) { res, err in
                if let res, res.isFinal {
                    if done.trigger() { cont.resume(returning: res.bestTranscription.formattedString) }
                } else if err != nil {
                    if done.trigger() { cont.resume(returning: nil) }
                }
            }
        }
    }

    #if canImport(Speech)
    @available(macOS 26.0, *)
    private nonisolated static func transcribeWAVWithModernAnalyzer(
        url: URL,
        languageHint: String,
        contextualStrings: [String]
    ) async -> String? {
        let preferred = preferredSpeechLocale(strictOnDevice: true, languageHint: languageHint)
        var resolved = await DictationTranscriber.supportedLocale(equivalentTo: preferred)
        if resolved == nil {
            resolved = await DictationTranscriber.supportedLocale(equivalentTo: Locale(identifier: "en-US"))
        }
        guard let resolved else {
            return nil
        }
        let module = DictationTranscriber(
            locale: resolved,
            contentHints: [.shortForm],
            transcriptionOptions: [.punctuation],
            reportingOptions: [.frequentFinalization],
            attributeOptions: []
        )
        let status = await AssetInventory.status(forModules: [module])
        guard status != .unsupported else { return nil }
        do {
            _ = try await AssetInventory.reserve(locale: resolved)
            if status != .installed,
               let req = try await AssetInventory.assetInstallationRequest(supporting: [module]) {
                try await req.downloadAndInstall()
            }
            let audioFile = try AVAudioFile(forReading: url)
            let context = AnalysisContext()
            context.contextualStrings[.general] = contextualStrings
            let opts = SpeechAnalyzer.Options(priority: .high, modelRetention: .lingering)
            let analyzer = SpeechAnalyzer(modules: [module], options: opts)
            try await analyzer.setContext(context)

            let collectTask = Task<String, Error> {
                var chunks: [String] = []
                for try await result in module.results {
                    if result.isFinal {
                        let s = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                        if !s.isEmpty { chunks.append(s) }
                    }
                }
                return chunks.joined(separator: " ")
            }

            if let lastTime = try await analyzer.analyzeSequence(from: audioFile) {
                try await analyzer.finalizeAndFinish(through: lastTime)
            } else {
                try await analyzer.finalizeAndFinishThroughEndOfInput()
            }
            let combined = try await collectTask.value.trimmingCharacters(in: .whitespacesAndNewlines)
            return combined.isEmpty ? nil : combined
        } catch {
            Task { @MainActor in
                RuntimeState.shared.log("VoiceEngine file SpeechAnalyzer fallback: \(error.localizedDescription)")
            }
            return nil
        }
    }
    #endif

    public static func permissionStatus() -> (mic: Bool, speech: Bool) {
        let mic = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        let speech = SFSpeechRecognizer.authorizationStatus() == .authorized
        return (mic, speech)
    }

    // TCC invokes these callbacks off the main queue; keep nonisolated so resume never traps.
    public nonisolated static func requestPermissions(requestSpeech: Bool = true) async -> (mic: Bool, speech: Bool) {
        let micGranted: Bool = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            switch AVCaptureDevice.authorizationStatus(for: .audio) {
            case .authorized:
                cont.resume(returning: true)
            case .notDetermined:
                AVCaptureDevice.requestAccess(for: .audio) { ok in
                    cont.resume(returning: ok)
                }
            default:
                cont.resume(returning: false)
            }
        }
        guard requestSpeech else {
            return (micGranted, SFSpeechRecognizer.authorizationStatus() == .authorized)
        }
        let speechGranted: Bool = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            switch SFSpeechRecognizer.authorizationStatus() {
            case .authorized:
                cont.resume(returning: true)
            case .notDetermined:
                SFSpeechRecognizer.requestAuthorization { status in
                    cont.resume(returning: status == .authorized)
                }
            default:
                cont.resume(returning: false)
            }
        }
        return (micGranted, speechGranted)
    }

    public func toggleListening() {
        if isListening || RuntimeState.shared.isVoiceModeEnabled {
            Task { await disableVoiceMode(commitPending: isListening) }
        } else {
            Task { await enableVoiceMode() }
        }
    }

    public func enableVoiceMode() async {
        HardwareGuard.shared.clearHumanPauseLatch()
        RuntimeState.shared.clearHumanPause()
        RuntimeState.shared.isVoiceModeEnabled = true
        await startListening()
    }

    public func disableVoiceMode(commitPending: Bool) async {
        RuntimeState.shared.isVoiceModeEnabled = false
        await stopListening(commitPending: commitPending)
    }

    public func resumeIfVoiceModeEnabled() async {
        guard RuntimeState.shared.isVoiceModeEnabled, !RuntimeState.shared.isHumanPaused, !isListening else {
            return
        }
        // Let the completion chime finish before opening the microphone again.
        try? await Task.sleep(nanoseconds: 350_000_000)
        guard RuntimeState.shared.isVoiceModeEnabled, !RuntimeState.shared.isHumanPaused, !isListening else {
            return
        }
        await startListening()
    }

    public func startListening() async {
        guard !isListening else { return }
        let cfg = RuntimeState.shared.config

        if cfg.strictOnDeviceSpeech && !cfg.speechBackend.staysOnMac {
            RuntimeState.shared.isVoiceModeEnabled = false
            RuntimeState.shared.showReply(
                title: "Hosted Speech Blocked",
                body: "Strict on-device speech is enabled in Settings > Voice. Switch Speech Backend to Parakeet TDT v3, Apple On-Device, or Local Whisper.",
                accentHex: "#F59E0B",
                autoHideSeconds: 6,
                isError: true
            )
            return
        }

        sessionID &+= 1
        let mySession = sessionID
        isListening = true

        let needsAppleAuth = (cfg.speechBackend == .appleOnDevice)
        let perms = await Self.requestPermissions(requestSpeech: needsAppleAuth)
        guard sessionID == mySession && isListening else { return }

        guard perms.mic else {
            isListening = false
            RuntimeState.shared.isMicListening = false
            RuntimeState.shared.isVoiceModeEnabled = false
            RuntimeState.shared.showReply(
                title: "Microphone Required",
                body: "Allow Microphone access in System Settings > Privacy & Security.",
                autoHideSeconds: 5,
                isError: true
            )
            return
        }

        latestTranscript = ""
        RuntimeState.shared.clearLiveTranscript()
        RuntimeState.shared.isMicListening = true
        if RuntimeState.shared.phase == .idle || RuntimeState.shared.phase == .complete || RuntimeState.shared.phase == .userControl || RuntimeState.shared.phase == .error {
            RuntimeState.shared.phase = .listening
            RuntimeState.shared.statusText = "Starting mic..."
        }

        // Route continuous Voice Mode according to the configured speech backend.
        if !isPushToTalkHeld {
            switch cfg.speechBackend {
            case .parakeetLocal:
                let parakeetReady = await ParakeetEngine.shared.ensureLoadedForLiveUse()
                guard sessionID == mySession && isListening else { return }
                if parakeetReady {
                    await startVADContinuousListening(backend: .parakeetLocal, session: mySession)
                    return
                }
                RuntimeState.shared.log("VoiceEngine: Parakeet TDT v3 model not ready locally; falling back to Apple Speech")
                let applePerms = await Self.requestPermissions(requestSpeech: true)
                guard sessionID == mySession && isListening else { return }
                await startAppleStreamingListening(session: mySession, speechAuthorized: applePerms.speech)
                return

            case .whisperLocal, .openaiSTT, .geminiSTT, .deepseekSTT:
                await startVADContinuousListening(backend: cfg.speechBackend, session: mySession)
                return

            case .appleOnDevice:
                break
            }
        }

        await startAppleStreamingListening(session: mySession, speechAuthorized: perms.speech)
    }

    private func startVADContinuousListening(backend: SpeechBackend, session mySession: UInt64) async {
        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        guard let tapFormat = Self.preferredTapFormat(for: inputNode),
              let resampler = Float16kResampler(initialSourceFormat: tapFormat) else {
            isListening = false
            RuntimeState.shared.isMicListening = false
            RuntimeState.shared.isVoiceModeEnabled = false
            RuntimeState.shared.log("VoiceEngine: invalid audio input format for VAD mode")
            return
        }

        let ignoreSpeaker = RuntimeState.shared.config.ignoreSpeakerAudio
        speakerBleedGate.reset()
        lastSpeakerSuppressedAt = 0
        if ignoreSpeaker {
            speakerTapHolder.start()
        } else {
            speakerTapHolder.stop()
        }

        let (stream, cont) = AsyncStream<[Float]>.makeStream(bufferingPolicy: .bufferingNewest(256))
        vadStreamContinuation = cont

        vadConsumerTask?.cancel()
        vadConsumerTask = Task { @MainActor [weak self] in
            await self?.runVADUtteranceLoop(stream: stream, backend: backend, session: mySession)
        }

        inputNode.removeTap(onBus: 0)
        let tap = Self.makeVADInputTap(
            resampler: resampler,
            continuation: cont,
            speakerTap: speakerTapHolder,
            bleedGate: speakerBleedGate,
            cueWindow: cueSuppressionWindow,
            ignoreSpeakerAudio: ignoreSpeaker,
            session: mySession
        )
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: nil, block: tap)

        do {
            engine.prepare()
            try engine.start()
            self.audioEngine = engine
            if RuntimeState.shared.phase == .listening || RuntimeState.shared.phase == .idle || RuntimeState.shared.phase == .complete || RuntimeState.shared.phase == .userControl || RuntimeState.shared.phase == .error {
                RuntimeState.shared.phase = .listening
                updateListeningStatusText()
            }
            startAudioEnvironmentMonitor(session: mySession)
            SoundFeedback.play(.startListen)
            let vadKind = await ParakeetEngine.shared.isVADReady() ? "Silero VAD" : "Energy VAD"
            RuntimeState.shared.log("VoiceEngine started (\(backend.displayName), \(vadKind), speakerGuard=\(ignoreSpeaker))")
        } catch {
            speakerTapHolder.stop()
            RuntimeState.shared.isVoiceModeEnabled = false
            RuntimeState.shared.log("VoiceEngine VAD audio start failed: \(error.localizedDescription)")
            await stopListening(commitPending: false)
        }
    }

    private func runVADUtteranceLoop(
        stream: AsyncStream<[Float]>,
        backend: SpeechBackend,
        session mySession: UInt64
    ) async {
        let chunkSize = VadManager.chunkSize
        let segConfig = VadSegmentationConfig(
            minSpeechDuration: 0.15,
            minSilenceDuration: 0.65,
            maxSpeechDuration: 15.0,
            speechPadding: 0.12
        )
        var pending: [Float] = []
        pending.reserveCapacity(chunkSize * 2)
        var segmenter = UtteranceSegmenter(endSilenceSeconds: 0.65)
        var sileroState = await ParakeetEngine.shared.makeVADStreamState()

        for await samples in stream {
            guard !Task.isCancelled, isListening, sessionID == mySession else { break }
            pending.append(contentsOf: samples)

            while pending.count >= chunkSize {
                guard !Task.isCancelled, isListening, sessionID == mySession else { break }
                let chunk = Array(pending.prefix(chunkSize))
                pending.removeFirst(chunkSize)

                var completedUtterance: [Float]?
                if sileroState == nil {
                    sileroState = await ParakeetEngine.shared.makeVADStreamState()
                }
                if let currentSilero = sileroState,
                   let vadRes = await ParakeetEngine.shared.processStreamingVADChunk(chunk, state: currentSilero, config: segConfig) {
                    sileroState = vadRes.state
                    completedUtterance = segmenter.ingest(chunk: chunk, sileroEvent: vadRes.event?.kind)
                } else {
                    completedUtterance = segmenter.ingestEnergyFallback(chunk: chunk)
                }

                if let utterance = completedUtterance {
                    guard isListening, sessionID == mySession else { break }
                    RuntimeState.shared.statusText = "Transcribing..."
                    let cfg = RuntimeState.shared.config
                    let raw = await transcribeSamples(utterance, backend: backend, config: cfg)
                    guard !Task.isCancelled, isListening, sessionID == mySession else { break }
                    if let raw, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        await handleCompletedContinuousUtterance(raw, session: mySession, config: cfg)
                        if !isListening || sessionID != mySession { break }
                    }
                    updateListeningStatusText()
                }
            }
        }
    }

    private func handleCompletedContinuousUtterance(
        _ raw: String,
        session: UInt64,
        config cfg: GliderConfig
    ) async {
        guard session == sessionID, isListening else { return }
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }

        if handleGuardedVoiceConfirmationIfPending(cleaned) {
            return
        }

        if Self.isSpokenMuteTranscript(cleaned) {
            await disableVoiceMode(commitPending: false)
            return
        }
        if Self.isSpokenStopTranscript(cleaned) {
            onVoiceStopDetected?()
            return
        }

        let snap = SystemAudioMonitor.shared.snapshot()
        let effectiveCommand: String
        if Self.requiresWakeWord(
            config: cfg,
            audioSnapshot: snap,
            speakerTapLive: speakerTapHolder.isLive,
            isPushToTalk: isPushToTalkHeld
        ) {
            let candidate = CustomWords.apply(cleaned, config: cfg)
            guard let wakeCmd = Self.extractWakeWordCommand(candidate) ?? Self.extractWakeWordCommand(cleaned) else {
                RuntimeState.shared.clearLiveTranscript()
                return
            }
            effectiveCommand = CustomWords.apply(wakeCmd, config: cfg)
        } else {
            effectiveCommand = CustomWords.apply(cleaned, config: cfg)
        }

        let finalCmd = effectiveCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !finalCmd.isEmpty else { return }
        let capturedStopEpoch = HardwareGuard.shared.currentStopEpoch
        RuntimeState.shared.setLiveTranscript(committed: finalCmd, interim: "")
        SoundFeedback.noteSpeechStopped()
        await stopListening(commitPending: false)
        guard HardwareGuard.shared.currentStopEpoch == capturedStopEpoch,
              !HardwareGuard.shared.isStopTriggered else { return }
        onCommandCommitted?(finalCmd)
    }

    private func handleGuardedVoiceConfirmationIfPending(_ transcript: String) -> Bool {
        guard let pending = RuntimeState.shared.pendingConfirmation else { return false }
        let snap = SystemAudioMonitor.shared.snapshot()
        let speakerBusy = SpeechSynthesizer.shared.isSpeaking
            || (RuntimeState.shared.config.ignoreSpeakerAudio && snap.hasActiveSpeakerPlayback)
        let elapsed = Date().timeIntervalSince(pending.openedAt)
        let decision = SafetyGate.evaluateGuardedVoiceDecision(
            transcript: transcript,
            voiceModeActive: RuntimeState.shared.isVoiceModeEnabled && !isPushToTalkHeld,
            speakerAudioActive: speakerBusy,
            promptElapsedSeconds: elapsed
        )
        switch decision {
        case .approve:
            latestTranscript = ""
            RuntimeState.shared.clearLiveTranscript()
            SafetyGate.shared.resolveInteractiveApproval(
                requestId: pending.id,
                approved: true,
                rememberForSession: false
            )
            return true
        case .deny:
            latestTranscript = ""
            RuntimeState.shared.clearLiveTranscript()
            SafetyGate.shared.resolveInteractiveApproval(
                requestId: pending.id,
                approved: false,
                rememberForSession: false,
                bypassDebounce: true
            )
            return true
        case .ignore:
            return true
        }
    }

    private func startAppleStreamingListening(session mySession: UInt64, speechAuthorized: Bool) async {
        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        guard let probeFormat = Self.preferredTapFormat(for: inputNode) else {
            isListening = false
            RuntimeState.shared.isMicListening = false
            RuntimeState.shared.isVoiceModeEnabled = false
            RuntimeState.shared.log("VoiceEngine: invalid audio input format")
            return
        }

        var startedModern = false
        #if canImport(Speech)
        if #available(macOS 26.0, *) {
            startedModern = await startModernAnalyzer(nativeFormat: probeFormat, session: mySession)
        }
        #endif

        // Guard after async setup so Stop during startup never leaks a running mic or destroys a newer session.
        guard sessionID == mySession && isListening else {
            await cleanupRecognizers(forSession: mySession)
            return
        }

        if !startedModern {
            guard speechAuthorized else {
                RuntimeState.shared.isVoiceModeEnabled = false
                await stopListening(commitPending: false)
                RuntimeState.shared.showReply(
                    title: "Speech Recognition Required",
                    body: "Allow Speech Recognition in System Settings > Privacy & Security.",
                    autoHideSeconds: 5,
                    isError: true
                )
                return
            }
            let strictLocal = RuntimeState.shared.config.strictOnDeviceSpeech
            let legacyRes = startLegacyRecognizer(strictOnDevice: strictLocal, session: mySession)
            if !legacyRes.ok {
                RuntimeState.shared.isVoiceModeEnabled = false
                await stopListening(commitPending: false)
                RuntimeState.shared.showReply(title: "Speech Unavailable", body: legacyRes.detail, autoHideSeconds: 6, isError: true)
                return
            }
        }

        let modernFeedBox = ModernFeedBox(feed: modernFeedHook)
        let legacyFeedBox = LegacyRequestBox(request: legacyRequest)
        self.activeModernBox = modernFeedBox
        self.activeLegacyBox = legacyFeedBox
        self.modernReceivedAnyResult = false
        self.modernSpeechAccumulatedSeconds = 0
        self.modernLastSpeechTickAt = 0

        let ignoreSpeaker = RuntimeState.shared.config.ignoreSpeakerAudio && !isPushToTalkHeld
        speakerBleedGate.reset()
        lastSpeakerSuppressedAt = 0
        if ignoreSpeaker {
            speakerTapHolder.start()
        } else {
            speakerTapHolder.stop()
        }

        inputNode.removeTap(onBus: 0)
        // Pass format: nil so CoreAudio binds to the live aggregate mic format without throwing -10877.
        let tap = Self.makeInputTap(
            modernFeedBox: modernFeedBox,
            legacyFeedBox: legacyFeedBox,
            speakerTap: speakerTapHolder,
            bleedGate: speakerBleedGate,
            cueWindow: cueSuppressionWindow,
            ignoreSpeakerAudio: ignoreSpeaker,
            session: mySession
        )
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: nil, block: tap)

        do {
            engine.prepare()
            try engine.start()
            self.audioEngine = engine
            if RuntimeState.shared.phase == .listening || RuntimeState.shared.phase == .idle || RuntimeState.shared.phase == .complete || RuntimeState.shared.phase == .userControl || RuntimeState.shared.phase == .error {
                RuntimeState.shared.phase = .listening
                updateListeningStatusText()
            }
            startAudioEnvironmentMonitor(session: mySession)
            SoundFeedback.play(.startListen)
            RuntimeState.shared.log("VoiceEngine started (\(startedModern ? "macOS 26 DictationTranscriber" : "SFSpeechRecognizer"), speakerGuard=\(ignoreSpeaker))")
        } catch {
            speakerTapHolder.stop()
            RuntimeState.shared.isVoiceModeEnabled = false
            RuntimeState.shared.log("VoiceEngine audio start failed: \(error.localizedDescription)")
            await stopListening(commitPending: false)
        }
    }

    public func stopListening(commitPending: Bool) async {
        let closingSession = sessionID
        sessionID &+= 1
        let myNextSession = sessionID
        let stopEpochAtStart = HardwareGuard.shared.currentStopEpoch
        legacySegmentID &+= 1
        let wasActive = isListening || audioEngine != nil || RuntimeState.shared.isMicListening
        isListening = false
        RuntimeState.shared.isMicListening = false
        silenceTimer?.cancel()
        silenceTimer = nil
        wakeDiscardTimer?.cancel()
        wakeDiscardTimer = nil
        audioMonitorTask?.cancel()
        audioMonitorTask = nil
        vadStreamContinuation?.finish()
        vadStreamContinuation = nil
        vadConsumerTask?.cancel()
        vadConsumerTask = nil
        resolveLegacyFinalWaiter()

        // Snapshot and clear transcript BEFORE awaiting cleanup so a new session starting mid-await is never wiped.
        let pending = latestTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        latestTranscript = ""
        RuntimeState.shared.clearLiveTranscript()

        audioEngine?.inputNode.removeTap(onBus: 0)
        audioEngine?.stop()
        audioEngine = nil
        speakerTapHolder.stop()
        speakerBleedGate.reset()
        activeModernBox?.set(nil)
        activeModernBox = nil
        activeLegacyBox?.endAndClear()
        activeLegacyBox = nil

        await cleanupRecognizers(forSession: closingSession)

        RuntimeState.shared.audioLevel = 0
        if wasActive {
            SoundFeedback.play(.stopListen)
        }

        // Never submit a saved transcript if Stop or a newer listening session occurred during async cleanup.
        let allowCommit = commitPending
            && !pending.isEmpty
            && sessionID == myNextSession
            && HardwareGuard.shared.currentStopEpoch == stopEpochAtStart
            && !HardwareGuard.shared.isStopTriggered
        if allowCommit {
            let corrected = CustomWords.apply(pending, config: RuntimeState.shared.config)
            onCommandCommitted?(corrected)
        } else if !isListening && RuntimeState.shared.phase == .listening {
            RuntimeState.shared.phase = .idle
            RuntimeState.shared.statusText = "Ready"
        }
    }

    private func cleanupRecognizers(forSession expectedSession: UInt64) async {
        let stopModern: (() async -> Void)?
        if modernOwnerSession == expectedSession {
            stopModern = modernStopHook
            modernStopHook = nil
            modernFinalizeHook = nil
            modernResetHook = nil
            modernFeedHook = nil
            modernOwnerSession = 0
        } else {
            stopModern = nil
        }

        if sessionID == expectedSession || !isListening {
            activeLegacyBox?.endAndClear()
            legacyRequest?.endAudio()
            legacyTask?.cancel()
            legacyRequest = nil
            legacyTask = nil
            legacyRecognizer = nil
        }

        if let stopModern {
            await stopModern()
        }
    }

    private func resetCurrentRecognizerSegment() {
        if let modernResetHook {
            modernResetHook()
            return
        }
        guard isListening, audioEngine != nil else { return }
        let mySession = sessionID
        legacySegmentID &+= 1
        activeLegacyBox?.endAndClear()
        legacyRequest?.endAudio()
        legacyTask?.cancel()
        legacyRequest = nil
        legacyTask = nil
        let strictLocal = RuntimeState.shared.config.strictOnDeviceSpeech
        let res = startLegacyRecognizer(strictOnDevice: strictLocal, session: mySession)
        activeLegacyBox?.set(res.ok ? legacyRequest : nil)
        if !res.ok {
            RuntimeState.shared.log("VoiceEngine: legacy reset failed: \(res.detail)")
            Task { await stopListening(commitPending: false) }
        }
    }

    internal func shouldAcceptLegacyCallback(session: UInt64, segment: UInt64) -> Bool {
        session == sessionID && segment == legacySegmentID && isListening
    }

    internal func configureTestState(listening: Bool, session: UInt64, segment: UInt64) {
        isListening = listening
        sessionID = session
        legacySegmentID = segment
        silenceTimer?.cancel()
        silenceTimer = nil
        wakeDiscardTimer?.cancel()
        wakeDiscardTimer = nil
        latestTranscript = ""
    }

    internal func configurePushToTalkTestState(held: Bool) {
        isPushToTalkHeld = held
        RuntimeState.shared.isPushToTalkHeld = held
    }

    internal var hasActiveSilenceTimer: Bool {
        silenceTimer != nil
    }

    internal var currentLatestTranscriptForTesting: String {
        latestTranscript
    }

    internal func ingestTestTranscript(_ raw: String, isFinal: Bool, session: UInt64) {
        handleTranscriptUpdate(raw, isFinal: isFinal, session: session)
    }

    public nonisolated static func isSpokenStopTranscript(_ raw: String) -> Bool {
        let stripped = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: ".!?,;:"))
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        return stripped == "stop"
            || stripped == "cancel"
            || stripped == "abort"
            || stripped == "halt"
            || stripped.hasSuffix(" stop now")
    }

    public nonisolated static func isSpokenMuteTranscript(_ raw: String) -> Bool {
        let stripped = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: ".!?,;:"))
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        return stripped == "mute" || stripped == "stop listening" || stripped == "exit voice mode"
    }

    public nonisolated static func requiresWakeWord(
        config: GliderConfig,
        audioSnapshot: ActiveAudioSnapshot,
        speakerTapLive: Bool,
        isPushToTalk: Bool = false
    ) -> Bool {
        if isPushToTalk {
            return false
        }
        if config.requireWakeWordAlways {
            return true
        }
        if config.requireWakeWordDuringCalls && audioSnapshot.hasActiveCall {
            return true
        }
        if config.ignoreSpeakerAudio && !speakerTapLive && audioSnapshot.hasActiveSpeakerPlayback {
            return true
        }
        return false
    }

    private nonisolated static let wakeGreetingTokens: Set<String> = ["hey", "hi", "ok", "okay", "yo"]
    private nonisolated static let wakePhoneticAliases: Set<String> = [
        "glider", "gliter", "glitter", "clider", "klider", "glyder", "clyder", "rider", "ryder"
    ]

    public nonisolated static func isFuzzyWakeToken(_ rawToken: String) -> Bool {
        let cleaned = rawToken.filter(\.isLetter).lowercased()
        guard cleaned.count >= 4, cleaned.count <= 8 else { return false }
        if wakePhoneticAliases.contains(cleaned) { return true }
        let dist = CustomWords.levenshtein(cleaned, "glider")
        if dist <= 1 { return true }
        return CustomWords.soundex(cleaned) == CustomWords.soundex("glider") && dist <= 2
    }

    public nonisolated static func extractWakeWordCommand(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let pattern = #"^(?:[\s,.:;!?-]*)(?:(?:hey|hi|ok|okay|yo)[\s,.:;!?-]+)?glider\b[\s,.:;!?-]*(.*)$"#
        if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
           let match = regex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)),
           let cmdRange = Range(match.range(at: 1), in: trimmed) {
            let command = String(trimmed[cmdRange]).trimmingCharacters(in: .whitespacesAndNewlines)
            return command.isEmpty ? nil : command
        }

        // Fuzzy leading-token fallback so ASR near-misses ("Rider", "Gliter", "Clider") still wake.
        let tokens = trimmed.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !tokens.isEmpty else { return nil }
        let firstNorm = tokens[0].filter(\.isLetter).lowercased()
        let wakeIndex: Int
        if wakeGreetingTokens.contains(firstNorm) {
            guard tokens.count >= 3 else { return nil }
            wakeIndex = 1
        } else {
            guard tokens.count >= 2 else { return nil }
            wakeIndex = 0
        }
        guard isFuzzyWakeToken(tokens[wakeIndex]) else { return nil }
        let remainder = tokens[(wakeIndex + 1)...]
            .joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: " ,.:;!?-"))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return remainder.isEmpty ? nil : remainder
    }

    private func startAudioEnvironmentMonitor(session: UInt64) {
        audioMonitorTask?.cancel()
        audioMonitorTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard !Task.isCancelled, let self, self.isListening, self.sessionID == session else { return }
                self.updateListeningStatusText()
            }
        }
    }

    private func updateListeningStatusText() {
        guard isListening, RuntimeState.shared.phase == .listening else { return }
        let cfg = RuntimeState.shared.config
        if isPushToTalkHeld {
            RuntimeState.shared.statusText = "Hold to talk (\(cfg.speechBackend.displayName))..."
            return
        }
        let snap = SystemAudioMonitor.shared.snapshot()
        let tapLive = speakerTapHolder.isLive
        let now = ProcessInfo.processInfo.systemUptime
        if cfg.ignoreSpeakerAudio && (now - lastSpeakerSuppressedAt) <= 1.2 {
            RuntimeState.shared.statusText = "Ignoring Mac speaker audio..."
        } else if cfg.requireWakeWordDuringCalls, let callApp = snap.primaryCallAppName {
            RuntimeState.shared.statusText = "\(callApp) call · Say \"Glider ...\""
        } else if cfg.ignoreSpeakerAudio && !tapLive && snap.hasActiveSpeakerPlayback {
            RuntimeState.shared.statusText = "Speaker active · Say \"Glider ...\""
        } else if cfg.requireWakeWordAlways {
            RuntimeState.shared.statusText = "Listening... (say \"Glider ...\")"
        } else {
            RuntimeState.shared.statusText = "Listening (\(cfg.speechBackend.displayName))..."
        }
    }

    private func recordSpeakerSuppressed(session: UInt64) {
        guard session == sessionID, isListening else { return }
        lastSpeakerSuppressedAt = ProcessInfo.processInfo.systemUptime
        RuntimeState.shared.audioLevel = 0
        updateListeningStatusText()
    }

    private func handleTranscriptUpdate(
        _ raw: String,
        isFinal: Bool,
        session: UInt64,
        committedPrefix: String? = nil,
        interimSuffix: String? = nil
    ) {
        guard session == sessionID && isListening else { return }
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else {
            if isFinal { resolveLegacyFinalWaiter() }
            return
        }

        if !isPushToTalkHeld && handleGuardedVoiceConfirmationIfPending(cleaned) {
            if isFinal { resolveLegacyFinalWaiter() }
            return
        }

        if !isPushToTalkHeld && Self.isSpokenMuteTranscript(cleaned) {
            latestTranscript = ""
            RuntimeState.shared.clearLiveTranscript()
            Task { await disableVoiceMode(commitPending: false) }
            return
        }

        if !isPushToTalkHeld && Self.isSpokenStopTranscript(cleaned) {
            latestTranscript = ""
            RuntimeState.shared.clearLiveTranscript()
            resetCurrentRecognizerSegment()
            onVoiceStopDetected?()
            return
        }

        let cfg = RuntimeState.shared.config
        let snap = SystemAudioMonitor.shared.snapshot()
        let effectiveCommand: String
        let usedWakeFilter: Bool
        if Self.requiresWakeWord(
            config: cfg,
            audioSnapshot: snap,
            speakerTapLive: speakerTapHolder.isLive,
            isPushToTalk: isPushToTalkHeld
        ) {
            usedWakeFilter = true
            let candidate = CustomWords.apply(cleaned, config: cfg)
            guard let wakeCmd = Self.extractWakeWordCommand(candidate) ?? Self.extractWakeWordCommand(cleaned) else {
                latestTranscript = ""
                RuntimeState.shared.clearLiveTranscript()
                silenceTimer?.cancel()
                silenceTimer = nil
                wakeDiscardTimer?.cancel()
                let capturedSegment = self.legacySegmentID
                wakeDiscardTimer = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 1_800_000_000)
                    guard !Task.isCancelled,
                          let self,
                          self.isListening,
                          self.sessionID == session,
                          self.legacySegmentID == capturedSegment,
                          self.latestTranscript.isEmpty else { return }
                    self.resetCurrentRecognizerSegment()
                }
                return
            }
            wakeDiscardTimer?.cancel()
            wakeDiscardTimer = nil
            effectiveCommand = wakeCmd
        } else {
            usedWakeFilter = false
            effectiveCommand = cleaned
        }

        latestTranscript = effectiveCommand
        if !usedWakeFilter, let committedPrefix, let interimSuffix {
            RuntimeState.shared.setLiveTranscript(committed: committedPrefix, interim: interimSuffix)
        } else if isFinal {
            RuntimeState.shared.setLiveTranscript(committed: effectiveCommand, interim: "")
        } else {
            RuntimeState.shared.setLiveTranscript(committed: "", interim: effectiveCommand)
        }
        if isFinal {
            resolveLegacyFinalWaiter()
        }

        // Never start or fire hands-free silenceTimer while Push-to-Talk is held.
        if isPushToTalkHeld {
            silenceTimer?.cancel()
            silenceTimer = nil
            return
        }

        silenceTimer?.cancel()
        let capturedSegment = self.legacySegmentID
        let capturedStopEpoch = HardwareGuard.shared.currentStopEpoch
        let delayNs: UInt64 = isFinal ? 480_000_000 : 1_150_000_000
        silenceTimer = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: delayNs)
            } catch {
                return
            }
            guard !Task.isCancelled,
                  let self,
                  self.isListening,
                  !self.isPushToTalkHeld,
                  self.sessionID == session,
                  self.legacySegmentID == capturedSegment,
                  HardwareGuard.shared.currentStopEpoch == capturedStopEpoch,
                  !HardwareGuard.shared.isStopTriggered else { return }
            let cmd = self.latestTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cmd.isEmpty else { return }
            self.latestTranscript = ""
            RuntimeState.shared.clearLiveTranscript()
            SoundFeedback.noteSpeechStopped()
            let corrected = CustomWords.apply(cmd, config: RuntimeState.shared.config)
            await self.stopListening(commitPending: false)
            guard HardwareGuard.shared.currentStopEpoch == capturedStopEpoch,
                  !HardwareGuard.shared.isStopTriggered else { return }
            self.onCommandCommitted?(corrected)
        }
    }

    public nonisolated static let desktopContextualVocabulary: [String] = [
        "Glider", "Command Bar", "terminal", "iTerm", "iTerm2", "Cursor", "Claude", "Claude Code",
        "Slack", "Chrome", "Google Chrome", "Safari", "Arc", "Brave", "Finder", "System Settings",
        "first tab", "second tab", "third tab", "fourth tab", "next tab", "previous tab", "last tab",
        "new tab", "close tab", "switch tab", "move to the first tab", "switch to", "window",
        "tile left", "tile right", "maximize", "center window", "scroll down", "scroll up",
        "click", "double click", "right click", "undo", "clear overlays", "tmux"
    ]

    public nonisolated static func effectiveContextualVocabulary(config: GliderConfig) -> [String] {
        var seen: Set<String> = []
        var out: [String] = []
        for term in CustomWords.effectiveVocabulary(userTerms: config.customVocabulary) + desktopContextualVocabulary {
            let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let lower = trimmed.lowercased()
            if seen.insert(lower).inserted {
                out.append(trimmed)
            }
        }
        return out
    }

    public nonisolated static func preferredTapFormat(for inputNode: AVAudioInputNode) -> AVAudioFormat? {
        let outputFmt = inputNode.outputFormat(forBus: 0)
        if outputFmt.sampleRate > 0 && outputFmt.channelCount > 0 {
            return outputFmt
        }
        let hwFmt = inputNode.inputFormat(forBus: 0)
        if hwFmt.sampleRate > 0 && hwFmt.channelCount > 0 {
            return hwFmt
        }
        return nil
    }

    public nonisolated static func preferredSpeechLocale(strictOnDevice: Bool, languageHint: String = "") -> Locale {
        let hint = languageHint.trimmingCharacters(in: .whitespacesAndNewlines)
        if !hint.isEmpty {
            let candidate = Locale(identifier: hint)
            if let rec = SFSpeechRecognizer(locale: candidate),
               rec.isAvailable,
               (!strictOnDevice || rec.supportsOnDeviceRecognition) {
                return candidate
            }
        }
        let rawId = Locale.current.identifier.replacingOccurrences(of: "_", with: "-")
        let candidate = Locale(identifier: rawId)
        if let rec = SFSpeechRecognizer(locale: candidate),
           rec.isAvailable,
           (!strictOnDevice || rec.supportsOnDeviceRecognition) {
            return candidate
        }
        return Locale(identifier: "en-US")
    }

    #if canImport(Speech)
    @available(macOS 26.0, *)
    private func startModernAnalyzer(nativeFormat: AVAudioFormat, session: UInt64) async -> Bool {
        let cfg = RuntimeState.shared.config
        let preferred = Self.preferredSpeechLocale(strictOnDevice: cfg.strictOnDeviceSpeech, languageHint: cfg.sttLanguage)
        let candidateLocales = [preferred, Locale(identifier: "en-US"), Locale(identifier: "en-GB")]
        var readyModule: DictationTranscriber?
        var chosenLocale: Locale?

        for candidate in candidateLocales {
            guard let resolved = await DictationTranscriber.supportedLocale(equivalentTo: candidate) else { continue }
            let mod = DictationTranscriber(
                locale: resolved,
                contentHints: [.shortForm],
                transcriptionOptions: [.punctuation],
                reportingOptions: [.volatileResults, .frequentFinalization],
                attributeOptions: [.audioTimeRange]
            )
            let status = await AssetInventory.status(forModules: [mod])
            if status == .unsupported {
                RuntimeState.shared.log("VoiceEngine: DictationTranscriber asset unsupported for \(resolved.identifier)")
                continue
            }
            do {
                _ = try await AssetInventory.reserve(locale: resolved)
                if status != .installed,
                   let req = try await AssetInventory.assetInstallationRequest(supporting: [mod]) {
                    RuntimeState.shared.log("VoiceEngine: downloading macOS 26 speech assets for \(resolved.identifier)...")
                    try await req.downloadAndInstall()
                }
                let postStatus = await AssetInventory.status(forModules: [mod])
                if postStatus == .installed {
                    readyModule = mod
                    chosenLocale = resolved
                    break
                }
                RuntimeState.shared.log("VoiceEngine: speech asset status for \(resolved.identifier) is \(postStatus)")
            } catch {
                RuntimeState.shared.log("VoiceEngine: DictationTranscriber asset setup failed for \(resolved.identifier): \(error.localizedDescription)")
                continue
            }
        }

        guard let module = readyModule, let locale = chosenLocale else {
            return false
        }
        do {
            guard sessionID == session && isListening else { return false }
            guard let bestFmt = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module], considering: nativeFormat) else {
                RuntimeState.shared.log("VoiceEngine: no compatible SpeechAnalyzer audio format for \(locale.identifier)")
                return false
            }

            let bridge = AnalyzerAudioBridge()
            let (stream, cont) = AsyncStream<AnalyzerInput>.makeStream(bufferingPolicy: .bufferingNewest(128))
            bridge.configure(to: bestFmt, continuation: cont)

            let context = AnalysisContext()
            context.contextualStrings[.general] = Self.effectiveContextualVocabulary(config: cfg)

            let opts = SpeechAnalyzer.Options(priority: .high, modelRetention: .lingering)
            let analyzer = SpeechAnalyzer(modules: [module], options: opts)
            try await analyzer.setContext(context)
            try await analyzer.prepareToAnalyze(in: bestFmt)
            guard sessionID == session && isListening else {
                bridge.stop()
                await analyzer.cancelAndFinishNow()
                return false
            }

            let segmentState = ModernSegmentState()

            let resultsTask = Task { @MainActor [weak self] in
                do {
                    for try await result in module.results {
                        guard !Task.isCancelled, let self, self.isListening, self.sessionID == session else { break }
                        self.modernReceivedAnyResult = true
                        self.modernSpeechAccumulatedSeconds = 0
                        if segmentState.cutoffTime.isValid && segmentState.cutoffTime.isNumeric,
                           result.range.end.isValid && result.range.end.isNumeric,
                           CMTimeCompare(result.range.end, segmentState.cutoffTime) <= 0 {
                            continue
                        }
                        let text = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !text.isEmpty else { continue }
                        let priorCommitted = segmentState.committed
                        let full = priorCommitted.isEmpty ? text : (priorCommitted + " " + text)
                        if result.isFinal {
                            segmentState.committed = full
                            self.handleTranscriptUpdate(full, isFinal: true, session: session, committedPrefix: full, interimSuffix: "")
                        } else {
                            self.handleTranscriptUpdate(full, isFinal: false, session: session, committedPrefix: priorCommitted, interimSuffix: text)
                        }
                    }
                } catch {
                    guard !Task.isCancelled, let self, self.sessionID == session, self.isListening else { return }
                    RuntimeState.shared.log("VoiceEngine DictationTranscriber error: \(error.localizedDescription)")
                    self.switchLiveSessionToLegacy(session: session)
                }
            }

            try await analyzer.start(inputSequence: stream)
            guard sessionID == session && isListening else {
                bridge.stop()
                resultsTask.cancel()
                await analyzer.cancelAndFinishNow()
                return false
            }
            modernOwnerSession = session
            modernFeedHook = { buffer in bridge.feed(buffer) }
            modernResetHook = {
                segmentState.committed = ""
                let nowT = bridge.currentTime()
                segmentState.cutoffTime = nowT
                Task { await analyzer.cancelAnalysis(before: nowT) }
            }
            modernFinalizeHook = { @Sendable in
                bridge.stop()
                try? await analyzer.finalizeAndFinishThroughEndOfInput()
                _ = await resultsTask.value
            }
            modernStopHook = {
                bridge.stop()
                resultsTask.cancel()
                await analyzer.cancelAndFinishNow()
            }
            RuntimeState.shared.log("DictationTranscriber ready (\(locale.identifier))")
            return true
        } catch {
            RuntimeState.shared.log("VoiceEngine modern startup fallback: \(error.localizedDescription)")
            return false
        }
    }
    #endif

    private func recordAudioActivity(level: Double, rms: Double, session: UInt64) {
        guard session == sessionID, isListening else { return }
        RuntimeState.shared.audioLevel = level
        guard activeModernBox?.hasFeed == true, !modernReceivedAnyResult else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if rms >= Self.stallRealSpeechRMSThreshold {
            let dt = modernLastSpeechTickAt > 0 ? min(0.25, max(0.0, now - modernLastSpeechTickAt)) : 0.08
            modernLastSpeechTickAt = now
            modernSpeechAccumulatedSeconds += dt
            if modernSpeechAccumulatedSeconds >= Self.stallFallbackTimeoutSeconds {
                RuntimeState.shared.log("VoiceEngine: DictationTranscriber stalled after \(String(format: "%.1f", modernSpeechAccumulatedSeconds))s of real speech; switching to SFSpeechRecognizer")
                switchLiveSessionToLegacy(session: session)
            }
        } else {
            modernLastSpeechTickAt = 0
        }
    }

    private func switchLiveSessionToLegacy(session: UInt64) {
        guard session == sessionID, isListening else { return }
        guard SFSpeechRecognizer.authorizationStatus() == .authorized else {
            RuntimeState.shared.log("VoiceEngine: cannot fall back to SFSpeechRecognizer without authorization")
            RuntimeState.shared.showReply(
                title: "Speech Recognition Required",
                body: "Allow Speech Recognition in System Settings > Privacy & Security.",
                autoHideSeconds: 5,
                isError: true
            )
            Task { await stopListening(commitPending: false) }
            return
        }
        activeModernBox?.set(nil)
        let oldStop = modernStopHook
        modernStopHook = nil
        modernFinalizeHook = nil
        modernResetHook = nil
        modernFeedHook = nil
        modernOwnerSession = 0
        if let oldStop {
            Task { await oldStop() }
        }
        let strictLocal = RuntimeState.shared.config.strictOnDeviceSpeech
        let res = startLegacyRecognizer(strictOnDevice: strictLocal, session: session)
        if res.ok {
            activeLegacyBox?.set(legacyRequest)
        } else {
            activeLegacyBox?.endAndClear()
            RuntimeState.shared.log("VoiceEngine: legacy fallback failed: \(res.detail)")
            RuntimeState.shared.showReply(title: "Speech Unavailable", body: res.detail, autoHideSeconds: 6, isError: true)
            Task { await stopListening(commitPending: false) }
        }
    }

    private func startLegacyRecognizer(strictOnDevice: Bool, session: UInt64) -> (ok: Bool, detail: String) {
        let cfg = RuntimeState.shared.config
        let locale = Self.preferredSpeechLocale(strictOnDevice: strictOnDevice, languageHint: cfg.sttLanguage)
        let recognizer = SFSpeechRecognizer(locale: locale) ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
        guard let recognizer, recognizer.isAvailable else {
            return (false, "Speech recognizer is unavailable.")
        }
        if strictOnDevice && !recognizer.supportsOnDeviceRecognition {
            return (false, "On-device speech recognition is unavailable on this Mac. Switch to Parakeet TDT v3 or disable Strict On-Device Speech in Settings.")
        }
        legacySegmentID &+= 1
        let segID = legacySegmentID
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        req.taskHint = .dictation
        req.addsPunctuation = true
        req.contextualStrings = Self.effectiveContextualVocabulary(config: cfg)
        if strictOnDevice && recognizer.supportsOnDeviceRecognition {
            req.requiresOnDeviceRecognition = true
        }
        let task = recognizer.recognitionTask(
            with: req,
            resultHandler: Self.legacyResultHandler(session: session, segment: segID)
        )
        legacyRecognizer = recognizer
        legacyRequest = req
        legacyTask = task
        return (true, "ok")
    }

    // CoreAudio calls tap blocks on its realtime thread; keep creation nonisolated to avoid actor traps.
    private nonisolated static func makePTTTap(
        resampler: Float16kResampler,
        store: PTTCaptureStore,
        cueWindow: CueSuppressionWindow
    ) -> AVAudioNodeTapBlock {
        let meterThrottle = MeterThrottle()
        return { buffer, _ in
            if cueWindow.isSuppressed() {
                SpeakerBleedGate.silenceBuffer(buffer)
                return
            }
            guard let converted = resampler.convert(buffer) else { return }
            store.append(converted.samples, rms: converted.rms)
            let level = min(1.0, max(0.0, converted.rms * 9.0))
            if meterThrottle.shouldEmit(level: level) {
                Task { @MainActor in RuntimeState.shared.audioLevel = level }
            }
        }
    }

    private nonisolated static func makeVADInputTap(
        resampler: Float16kResampler,
        continuation: AsyncStream<[Float]>.Continuation,
        speakerTap: SpeakerTapHolder,
        bleedGate: SpeakerBleedGate,
        cueWindow: CueSuppressionWindow,
        ignoreSpeakerAudio: Bool,
        session: UInt64
    ) -> AVAudioNodeTapBlock {
        let meterThrottle = MeterThrottle()
        let suppressThrottle = SuppressNotifyThrottle()
        return { buffer, when in
            var suppressed = false
            if cueWindow.isSuppressed() {
                SpeakerBleedGate.silenceBuffer(buffer)
                suppressed = true
            } else if ignoreSpeakerAudio {
                let hostTime = when.isHostTimeValid
                    ? AVAudioTime.seconds(forHostTime: when.hostTime)
                    : ProcessInfo.processInfo.systemUptime
                let spkSnap = speakerTap.snapshot(at: hostTime)
                if spkSnap.isLive {
                    let micRMS = SpeakerBleedGate.rawRMS(buffer)
                    let mic4k = SpeakerBleedGate.downsampleTo4k(buffer)
                    let decision = bleedGate.evaluate(
                        micSamples4k: mic4k,
                        micRMS: micRMS,
                        speaker: spkSnap,
                        now: hostTime
                    )
                    if decision.shouldSuppress {
                        SpeakerBleedGate.silenceBuffer(buffer)
                        suppressed = true
                        if suppressThrottle.shouldEmit() {
                            Task { @MainActor in
                                VoiceEngine.shared.recordSpeakerSuppressed(session: session)
                            }
                        }
                    }
                }
            }

            guard let converted = resampler.convert(buffer) else { return }
            let rms = suppressed ? 0.0 : converted.rms
            let level = min(1.0, max(0.0, rms * 9.0))
            if meterThrottle.shouldEmit(level: level) {
                Task { @MainActor in
                    VoiceEngine.shared.recordAudioActivity(level: level, rms: rms, session: session)
                }
            }
            continuation.yield(converted.samples)
        }
    }

    private nonisolated static func makeInputTap(
        modernFeedBox: ModernFeedBox,
        legacyFeedBox: LegacyRequestBox,
        speakerTap: SpeakerTapHolder,
        bleedGate: SpeakerBleedGate,
        cueWindow: CueSuppressionWindow,
        ignoreSpeakerAudio: Bool,
        session: UInt64
    ) -> AVAudioNodeTapBlock {
        let meterThrottle = MeterThrottle()
        let suppressThrottle = SuppressNotifyThrottle()
        return { buffer, when in
            var suppressed = false
            if cueWindow.isSuppressed() {
                SpeakerBleedGate.silenceBuffer(buffer)
                suppressed = true
            } else if ignoreSpeakerAudio {
                let hostTime = when.isHostTimeValid
                    ? AVAudioTime.seconds(forHostTime: when.hostTime)
                    : ProcessInfo.processInfo.systemUptime
                let spkSnap = speakerTap.snapshot(at: hostTime)
                if spkSnap.isLive {
                    let micRMS = SpeakerBleedGate.rawRMS(buffer)
                    let mic4k = SpeakerBleedGate.downsampleTo4k(buffer)
                    let decision = bleedGate.evaluate(
                        micSamples4k: mic4k,
                        micRMS: micRMS,
                        speaker: spkSnap,
                        now: hostTime
                    )
                    if decision.shouldSuppress {
                        SpeakerBleedGate.silenceBuffer(buffer)
                        suppressed = true
                        if suppressThrottle.shouldEmit() {
                            Task { @MainActor in
                                VoiceEngine.shared.recordSpeakerSuppressed(session: session)
                            }
                        }
                    }
                }
            }

            let rawRMS = suppressed ? 0.0 : computeRawRMS(buffer)
            let level = min(1.0, max(0.0, rawRMS * 9.0))
            if meterThrottle.shouldEmit(level: level) {
                Task { @MainActor in
                    VoiceEngine.shared.recordAudioActivity(level: level, rms: rawRMS, session: session)
                }
            }
            if !modernFeedBox.feedIfActive(buffer) {
                legacyFeedBox.append(buffer)
            }
        }
    }

    private nonisolated static func legacyResultHandler(
        session: UInt64,
        segment: UInt64
    ) -> (SFSpeechRecognitionResult?, (any Error)?) -> Void {
        return { result, error in
            if let result {
                let txt = result.bestTranscription.formattedString
                let final = result.isFinal
                Task { @MainActor in
                    let engine = VoiceEngine.shared
                    guard engine.shouldAcceptLegacyCallback(session: session, segment: segment) else { return }
                    engine.handleTranscriptUpdate(txt, isFinal: final, session: session)
                }
            } else if let error {
                let message = error.localizedDescription
                Task { @MainActor in
                    let engine = VoiceEngine.shared
                    guard engine.shouldAcceptLegacyCallback(session: session, segment: segment) else { return }
                    engine.resolveLegacyFinalWaiter()
                    RuntimeState.shared.log("VoiceEngine legacy speech error: \(message)")
                    await engine.stopListening(commitPending: false)
                    // Restart automatically on Apple's 60-second SFSpeechRecognizer rollover if Voice Mode stays on.
                    if RuntimeState.shared.isVoiceModeEnabled && !RuntimeState.shared.isHumanPaused {
                        await engine.resumeIfVoiceModeEnabled()
                    }
                }
            }
        }
    }

    private nonisolated static func computeRawRMS(_ buffer: AVAudioPCMBuffer) -> Double {
        guard let data = buffer.floatChannelData?[0] else { return 0 }
        let n = Int(buffer.frameLength)
        guard n > 0 else { return 0 }
        var sum: Float = 0
        for i in 0..<n { sum += data[i] * data[i] }
        return Double(sqrt(sum / Float(n)))
    }
}

private final class MeterThrottle: @unchecked Sendable {
    private let lock = NSLock()
    private var lastTime: CFAbsoluteTime = 0
    private var lastLevel: Double = -1

    func shouldEmit(level: Double) -> Bool {
        let now = CFAbsoluteTimeGetCurrent()
        return lock.withLock {
            if (now - lastTime) >= 0.08 && abs(level - lastLevel) >= 0.03 {
                lastTime = now
                lastLevel = level
                return true
            }
            return false
        }
    }
}

private final class SuppressNotifyThrottle: @unchecked Sendable {
    private let lock = NSLock()
    private var lastTime: CFAbsoluteTime = 0

    func shouldEmit() -> Bool {
        let now = CFAbsoluteTimeGetCurrent()
        return lock.withLock {
            if (now - lastTime) >= 0.35 {
                lastTime = now
                return true
            }
            return false
        }
    }
}

private final class ModernFeedBox: @unchecked Sendable {
    private let lock = NSLock()
    private var feed: (@Sendable (AVAudioPCMBuffer) -> Void)?

    init(feed: (@Sendable (AVAudioPCMBuffer) -> Void)?) {
        self.feed = feed
    }

    var hasFeed: Bool {
        lock.withLock { feed != nil }
    }

    func set(_ newFeed: (@Sendable (AVAudioPCMBuffer) -> Void)?) {
        lock.withLock { feed = newFeed }
    }

    func feedIfActive(_ buffer: AVAudioPCMBuffer) -> Bool {
        let fn = lock.withLock { feed }
        guard let fn else { return false }
        fn(buffer)
        return true
    }
}

private final class LegacyRequestBox: @unchecked Sendable {
    private let lock = NSLock()
    private var request: SFSpeechAudioBufferRecognitionRequest?

    init(request: SFSpeechAudioBufferRecognitionRequest?) {
        self.request = request
    }

    func set(_ req: SFSpeechAudioBufferRecognitionRequest?) {
        lock.withLock { request = req }
    }

    // Hold lock across append and endAudio so CoreAudio tap callbacks never race recognizer shutdown.
    func append(_ buffer: AVAudioPCMBuffer) {
        lock.withLock {
            request?.append(buffer)
        }
    }

    func endAndClear() {
        lock.withLock {
            request?.endAudio()
            request = nil
        }
    }
}

private final class VoiceOnceBox: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    func trigger() -> Bool {
        lock.withLock {
            if fired { return false }
            fired = true
            return true
        }
    }
}

private final class CueSuppressionWindow: @unchecked Sendable {
    private let lock = NSLock()
    private var suppressUntil: CFAbsoluteTime = 0

    func suppress(for duration: Double) {
        guard duration > 0 else { return }
        let deadline = CFAbsoluteTimeGetCurrent() + min(duration, 2.0)
        lock.withLock {
            if deadline > suppressUntil {
                suppressUntil = deadline
            }
        }
    }

    func isSuppressed() -> Bool {
        let now = CFAbsoluteTimeGetCurrent()
        return lock.withLock { now < suppressUntil }
    }
}
