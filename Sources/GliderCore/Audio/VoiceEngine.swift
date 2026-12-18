import AVFoundation
import CoreAudio
import CoreMedia
import Foundation
import Speech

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

/// Real-time on-device voice command engine (macOS 26 SpeechAnalyzer with SFSpeechRecognizer fallback).
@MainActor
public final class VoiceEngine {
    public static let shared = VoiceEngine()

    public var onCommandCommitted: (@MainActor (String) -> Void)?
    public var onVoiceStopDetected: (@MainActor () -> Void)?

    public private(set) var isListening = false

    private var sessionID: UInt64 = 0
    private var audioEngine: AVAudioEngine?
    private var silenceTimer: Task<Void, Never>?
    private var wakeDiscardTimer: Task<Void, Never>?
    private var audioMonitorTask: Task<Void, Never>?
    private var latestTranscript = ""

    private let speakerTapHolder = SpeakerTapHolder()
    private let speakerBleedGate = SpeakerBleedGate()
    private var lastSpeakerSuppressedAt: Double = 0

    private var legacyRecognizer: SFSpeechRecognizer?
    private var legacyRequest: SFSpeechAudioBufferRecognitionRequest?
    private var legacyTask: SFSpeechRecognitionTask?
    private var isRestartingLegacy = false

    private var modernStopHook: (() async -> Void)?
    private var modernResetHook: (() -> Void)?
    private var modernFeedHook: (@Sendable (AVAudioPCMBuffer) -> Void)?

    // Push-to-Talk raw PCM capture for Local Whisper / hosted STT / Apple On-Device fallback.
    private var pttAudioEngine: AVAudioEngine?
    private let pttBufferLock = NSLock()
    private var pttPCMData = Data()
    private var pttPeakRMS: Double = 0
    private var pttSessionActive = false
    private var pttPendingStart = false
    private var pttGeneration: UInt64 = 0
    private var pttTranscriptionTask: Task<Void, Never>?

    private init() {}

    /// Immediately cancel any pending Push-to-Talk startup, active recording, or in-flight transcription.
    public func cancelPushToTalk() {
        pttGeneration &+= 1
        pttPendingStart = false
        pttSessionActive = false
        pttTranscriptionTask?.cancel()
        pttTranscriptionTask = nil
        pttAudioEngine?.inputNode.removeTap(onBus: 0)
        pttAudioEngine?.stop()
        pttAudioEngine = nil
        pttBufferLock.withLock {
            pttPCMData.removeAll(keepingCapacity: false)
            pttPeakRMS = 0
        }
        RuntimeState.shared.isPushToTalkHeld = false
        RuntimeState.shared.isMicListening = false
        RuntimeState.shared.audioLevel = 0
    }

    /// Hold-to-talk capture: stops any spoken reply immediately, records while held, transcribes on release.
    public func startPushToTalk() async {
        SpeechSynthesizer.shared.stopSpeaking()
        if pttSessionActive || pttPendingStart { return }

        let initialCfg = RuntimeState.shared.config
        if initialCfg.strictOnDeviceSpeech && !initialCfg.speechBackend.staysOnMac {
            RuntimeState.shared.showReply(
                title: "Hosted Speech Blocked",
                body: "Strict on-device speech is enabled in Settings > Voice. Switch Speech Backend to Apple On-Device or Local Whisper.",
                accentHex: "#F59E0B",
                autoHideSeconds: 6,
                isError: true
            )
            return
        }

        pttGeneration &+= 1
        let myGen = pttGeneration
        pttPendingStart = true
        RuntimeState.shared.isPushToTalkHeld = true

        if isListening {
            await stopListening(commitPending: false)
        }
        guard pttGeneration == myGen, pttPendingStart else { return }

        let perms = await Self.requestPermissions()
        guard pttGeneration == myGen, pttPendingStart else { return }
        guard perms.mic else {
            pttPendingStart = false
            RuntimeState.shared.isPushToTalkHeld = false
            RuntimeState.shared.showReply(title: "Microphone Required", body: "Allow Microphone access in System Settings > Privacy & Security.", autoHideSeconds: 5, isError: true)
            return
        }

        let cfg = RuntimeState.shared.config
        if cfg.strictOnDeviceSpeech && !cfg.speechBackend.staysOnMac {
            pttPendingStart = false
            RuntimeState.shared.isPushToTalkHeld = false
            return
        }

        // When Apple On-Device is chosen, reuse the live streaming recognizer for lowest latency.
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
        let hwFmt = input.inputFormat(forBus: 0)
        guard hwFmt.sampleRate > 0,
              let pcm16 = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: hwFmt, to: pcm16) else {
            pttPendingStart = false
            pttSessionActive = true
            await startListening()
            return
        }

        pttBufferLock.withLock {
            pttPCMData.removeAll(keepingCapacity: true)
            pttPeakRMS = 0
        }
        pttPendingStart = false
        pttSessionActive = true
        RuntimeState.shared.isMicListening = true
        RuntimeState.shared.phase = .listening
        RuntimeState.shared.statusText = "Hold to talk (\(cfg.speechBackend.displayName))..."
        SoundFeedback.play(.startListen)

        let lockRef = pttBufferLock
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: nil) { [weak self] buffer, _ in
            guard let self else { return }
            let ratio = 16_000.0 / max(1.0, buffer.format.sampleRate)
            let outCap = AVAudioFrameCount(max(64, Int(Double(buffer.frameLength) * ratio) + 32))
            guard let outBuf = AVAudioPCMBuffer(pcmFormat: pcm16, frameCapacity: outCap) else { return }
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
            let bytes = Data(bytes: ptr, count: count * 2)
            lockRef.withLock {
                if self.pttPCMData.count < 3_200_000 {
                    self.pttPCMData.append(bytes)
                }
                if rms > self.pttPeakRMS { self.pttPeakRMS = rms }
            }
            let level = min(1.0, rms * 9.0)
            Task { @MainActor in RuntimeState.shared.audioLevel = level }
        }
        engine.prepare()
        do {
            try engine.start()
            self.pttAudioEngine = engine
        } catch {
            pttSessionActive = false
            RuntimeState.shared.isPushToTalkHeld = false
            RuntimeState.shared.isMicListening = false
            RuntimeState.shared.log("Push-to-Talk start failed: \(error.localizedDescription)")
        }
    }

    public func stopPushToTalk() async {
        // If released during startup permission suspension, invalidate startup cleanly so recording never begins late.
        if pttPendingStart && !pttSessionActive {
            pttGeneration &+= 1
            pttPendingStart = false
            RuntimeState.shared.isPushToTalkHeld = false
            return
        }
        guard pttSessionActive else { return }
        pttSessionActive = false
        pttPendingStart = false
        RuntimeState.shared.isPushToTalkHeld = false
        let myGen = pttGeneration
        let stopEpochAtRelease = HardwareGuard.shared.currentStopEpoch

        let cfg = RuntimeState.shared.config
        if pttAudioEngine == nil {
            await stopListening(commitPending: true)
            return
        }

        pttAudioEngine?.inputNode.removeTap(onBus: 0)
        pttAudioEngine?.stop()
        pttAudioEngine = nil
        RuntimeState.shared.isMicListening = false
        RuntimeState.shared.audioLevel = 0
        SoundFeedback.play(.stopListen)

        let (pcm, peak): (Data, Double) = pttBufferLock.withLock {
            let d = pttPCMData
            let p = pttPeakRMS
            pttPCMData.removeAll(keepingCapacity: false)
            pttPeakRMS = 0
            return (d, p)
        }

        // Detect dead or muted microphone before sending empty audio.
        if pcm.count < 1600 || peak < 0.003 {
            RuntimeState.shared.phase = .idle
            RuntimeState.shared.statusText = "No audio heard"
            RuntimeState.shared.showReply(
                title: "No Audio Heard",
                body: "Glider captured silence. Check your macOS input microphone in System Settings > Sound.",
                accentHex: "#F59E0B",
                autoHideSeconds: 5,
                isError: true
            )
            return
        }

        RuntimeState.shared.phase = .thinking
        RuntimeState.shared.statusText = "Transcribing..."
        let wav = LocalWhisperClient.encodeWAV(pcm16Data: pcm)
        let lang = cfg.sttLanguage

        pttTranscriptionTask?.cancel()
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            let transcript: String?
            switch cfg.speechBackend {
            case .whisperLocal:
                let res = await LocalWhisperClient.transcribeLoopbackWhisper(wavData: wav, endpointURL: cfg.whisperLocalURL, language: lang)
                if res.ok {
                    transcript = res.text
                } else {
                    RuntimeState.shared.log("Local Whisper failed (\(res.error)); falling back strictly to Apple on-device STT")
                    // Always enforce on-device recognition when falling back from Local Whisper.
                    transcript = await Self.transcribeWAVWithAppleSpeech(wavData: wav, requireOnDevice: true, languageHint: lang)
                }
            case .openaiSTT, .geminiSTT, .deepseekSTT:
                if cfg.strictOnDeviceSpeech {
                    RuntimeState.shared.log("Blocked hosted STT under strict on-device speech policy")
                    transcript = nil
                } else {
                    let res = await LocalWhisperClient.transcribeHosted(
                        backend: cfg.speechBackend,
                        wavData: wav,
                        language: lang,
                        strictOnDeviceSpeech: cfg.strictOnDeviceSpeech
                    )
                    if res.ok {
                        transcript = res.text
                    } else {
                        RuntimeState.shared.log("\(cfg.speechBackend.displayName) failed (\(res.error)); falling back to Apple Speech")
                        transcript = await Self.transcribeWAVWithAppleSpeech(wavData: wav, requireOnDevice: cfg.strictOnDeviceSpeech, languageHint: lang)
                    }
                }
            case .appleOnDevice:
                transcript = await Self.transcribeWAVWithAppleSpeech(wavData: wav, requireOnDevice: cfg.strictOnDeviceSpeech, languageHint: lang)
            }

            guard !Task.isCancelled,
                  self.pttGeneration == myGen,
                  HardwareGuard.shared.currentStopEpoch == stopEpochAtRelease,
                  !HardwareGuard.shared.isHumanPauseLatched else {
                return
            }
            guard let clean = transcript?.trimmingCharacters(in: .whitespacesAndNewlines), !clean.isEmpty else {
                RuntimeState.shared.phase = .idle
                RuntimeState.shared.statusText = "Ready"
                return
            }
            self.onCommandCommitted?(clean)
        }
        pttTranscriptionTask = task
        await task.value
    }

    private nonisolated static func transcribeWAVWithAppleSpeech(
        wavData: Data,
        requireOnDevice: Bool,
        languageHint: String
    ) async -> String? {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("glider-ptt-\(UUID().uuidString).wav")
        do {
            try wavData.write(to: tmp, options: [.atomic])
        } catch {
            return nil
        }
        defer { try? FileManager.default.removeItem(at: tmp) }

        let locale = preferredSpeechLocale(strictOnDevice: requireOnDevice, languageHint: languageHint)
        guard let rec = SFSpeechRecognizer(locale: locale), rec.isAvailable else { return nil }
        if requireOnDevice && !rec.supportsOnDeviceRecognition {
            return nil
        }
        let req = SFSpeechURLRecognitionRequest(url: tmp)
        req.shouldReportPartialResults = false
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

    public static func permissionStatus() -> (mic: Bool, speech: Bool) {
        let mic = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        let speech = SFSpeechRecognizer.authorizationStatus() == .authorized
        return (mic, speech)
    }

    // TCC invokes these callbacks off the main queue. This method stays nonisolated so resume does not trap.
    public nonisolated static func requestPermissions() async -> (mic: Bool, speech: Bool) {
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
        sessionID &+= 1
        let mySession = sessionID
        isListening = true

        let perms = await Self.requestPermissions()
        guard sessionID == mySession && isListening else { return }

        guard perms.mic else {
            isListening = false
            RuntimeState.shared.isMicListening = false
            RuntimeState.shared.isVoiceModeEnabled = false
            RuntimeState.shared.showReply(title: "Microphone Required", body: "Allow Microphone access in System Settings > Privacy & Security.", autoHideSeconds: 5, isError: true)
            return
        }

        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        let hwFormat = inputNode.inputFormat(forBus: 0)
        let probeFormat = hwFormat.sampleRate > 0 ? hwFormat : inputNode.outputFormat(forBus: 0)
        guard probeFormat.sampleRate > 0 else {
            isListening = false
            RuntimeState.shared.isMicListening = false
            RuntimeState.shared.isVoiceModeEnabled = false
            RuntimeState.shared.log("VoiceEngine: invalid audio input format")
            return
        }

        latestTranscript = ""
        RuntimeState.shared.liveTranscript = ""
        RuntimeState.shared.isMicListening = true
        if RuntimeState.shared.phase == .idle || RuntimeState.shared.phase == .userControl || RuntimeState.shared.phase == .error {
            RuntimeState.shared.phase = .listening
            RuntimeState.shared.statusText = "Starting mic..."
        }

        var startedModern = false
        if #available(macOS 26.0, *) {
            startedModern = await startModernAnalyzer(nativeFormat: probeFormat, session: mySession)
        }

        // Guard after async setup so Stop during startup never leaks a running microphone or destroys a newer session.
        guard sessionID == mySession && isListening else {
            await cleanupRecognizers(forSession: mySession)
            return
        }

        if !startedModern {
            guard perms.speech else {
                RuntimeState.shared.isVoiceModeEnabled = false
                await stopListening(commitPending: false)
                RuntimeState.shared.showReply(title: "Speech Recognition Required", body: "Allow Speech Recognition in System Settings > Privacy & Security.", autoHideSeconds: 5, isError: true)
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
        self.modernSpeechDetectedFrames = 0

        let ignoreSpeaker = RuntimeState.shared.config.ignoreSpeakerAudio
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
            ignoreSpeakerAudio: ignoreSpeaker,
            session: mySession
        )
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: nil, block: tap)

        do {
            engine.prepare()
            try engine.start()
            self.audioEngine = engine
            if RuntimeState.shared.phase == .listening || RuntimeState.shared.phase == .idle || RuntimeState.shared.phase == .userControl || RuntimeState.shared.phase == .error {
                RuntimeState.shared.phase = .listening
                updateListeningStatusText()
            }
            startAudioEnvironmentMonitor(session: mySession)
            SoundFeedback.play(.startListen)
            RuntimeState.shared.log("VoiceEngine started (\(startedModern ? "macOS 26 SpeechAnalyzer" : "SFSpeechRecognizer"), speakerGuard=\(ignoreSpeaker))")
        } catch {
            speakerTapHolder.stop()
            RuntimeState.shared.isVoiceModeEnabled = false
            RuntimeState.shared.log("VoiceEngine audio start failed: \(error.localizedDescription)")
            await stopListening(commitPending: false)
        }
    }

    private var activeModernBox: ModernFeedBox?
    private var activeLegacyBox: LegacyRequestBox?
    private var modernReceivedAnyResult = false
    private var modernSpeechDetectedFrames = 0
    private var modernOwnerSession: UInt64 = 0
    private var legacySegmentID: UInt64 = 0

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

        // Snapshot and clear transcript BEFORE awaiting cleanup so a new session starting mid-await is never wiped.
        let pending = latestTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        latestTranscript = ""
        RuntimeState.shared.liveTranscript = ""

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
            onCommandCommitted?(pending)
        } else if !isListening && RuntimeState.shared.phase == .listening {
            RuntimeState.shared.phase = .idle
            RuntimeState.shared.statusText = "Ready"
        }
    }

    private func cleanupRecognizers(forSession expectedSession: UInt64) async {
        let stopModern: (() async -> Void)?
        if modernOwnerSession == expectedSession {
            // Snapshot and clear hooks BEFORE awaiting so a newer session starting mid-await is never wiped.
            stopModern = modernStopHook
            modernStopHook = nil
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
        // Restart legacy recognition request with a fresh segment generation so retired callbacks are ignored.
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
        speakerTapLive: Bool
    ) -> Bool {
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

    public nonisolated static func extractWakeWordCommand(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let pattern = #"^(?:[\s,.:;!?-]*)(?:(?:hey|hi|ok|okay|yo)[\s,.:;!?-]+)?glider\b[\s,.:;!?-]*(.*)$"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)),
              let cmdRange = Range(match.range(at: 1), in: trimmed) else {
            return nil
        }
        let command = String(trimmed[cmdRange]).trimmingCharacters(in: .whitespacesAndNewlines)
        return command.isEmpty ? nil : command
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
            RuntimeState.shared.statusText = "Listening... (speak command)"
        }
    }

    private func recordSpeakerSuppressed(session: UInt64) {
        guard session == sessionID, isListening else { return }
        lastSpeakerSuppressedAt = ProcessInfo.processInfo.systemUptime
        RuntimeState.shared.audioLevel = 0
        updateListeningStatusText()
    }

    private func handleTranscriptUpdate(_ raw: String, isFinal: Bool, session: UInt64) {
        guard session == sessionID && isListening else { return }
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }

        if Self.isSpokenMuteTranscript(cleaned) {
            latestTranscript = ""
            RuntimeState.shared.liveTranscript = ""
            Task { await disableVoiceMode(commitPending: false) }
            return
        }

        if Self.isSpokenStopTranscript(cleaned) {
            latestTranscript = ""
            RuntimeState.shared.liveTranscript = ""
            resetCurrentRecognizerSegment()
            onVoiceStopDetected?()
            return
        }

        let cfg = RuntimeState.shared.config
        let snap = SystemAudioMonitor.shared.snapshot()
        let effectiveCommand: String
        if Self.requiresWakeWord(config: cfg, audioSnapshot: snap, speakerTapLive: speakerTapHolder.isLive) {
            guard let wakeCmd = Self.extractWakeWordCommand(cleaned) else {
                // Ignore non-wake-word call or speaker speech and clear the recognizer buffer after a short pause.
                latestTranscript = ""
                RuntimeState.shared.liveTranscript = ""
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
            effectiveCommand = cleaned
        }

        latestTranscript = effectiveCommand
        RuntimeState.shared.liveTranscript = effectiveCommand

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
                  self.sessionID == session,
                  self.legacySegmentID == capturedSegment,
                  HardwareGuard.shared.currentStopEpoch == capturedStopEpoch,
                  !HardwareGuard.shared.isStopTriggered else { return }
            let cmd = self.latestTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cmd.isEmpty else { return }
            self.latestTranscript = ""
            RuntimeState.shared.liveTranscript = ""
            // Stop the live mic before running the command so speaker chimes or ambient noise do not cancel it.
            await self.stopListening(commitPending: false)
            guard HardwareGuard.shared.currentStopEpoch == capturedStopEpoch,
                  !HardwareGuard.shared.isStopTriggered else { return }
            self.onCommandCommitted?(cmd)
        }
    }

    private nonisolated static let desktopContextualVocabulary: [String] = [
        "Glider", "Command Bar", "terminal", "iTerm", "iTerm2", "Cursor", "Claude", "Claude Code",
        "Slack", "Chrome", "Google Chrome", "Safari", "Arc", "Brave", "Finder", "System Settings",
        "first tab", "second tab", "third tab", "fourth tab", "next tab", "previous tab", "last tab",
        "new tab", "close tab", "switch tab", "move to the first tab", "switch to", "window",
        "tile left", "tile right", "maximize", "center window", "scroll down", "scroll up",
        "click", "double click", "right click", "undo", "clear overlays", "tmux"
    ]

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

    @available(macOS 26.0, *)
    private func startModernAnalyzer(nativeFormat: AVAudioFormat, session: UInt64) async -> Bool {
        guard SpeechTranscriber.isAvailable else { return false }
        let cfg = RuntimeState.shared.config
        let preferred = Self.preferredSpeechLocale(strictOnDevice: cfg.strictOnDeviceSpeech, languageHint: cfg.sttLanguage)
        let candidateLocales = [preferred, Locale(identifier: "en-US"), Locale(identifier: "en-GB")]
        var readyModule: SpeechTranscriber?
        var chosenLocale: Locale?

        for candidate in candidateLocales {
            guard let resolved = await SpeechTranscriber.supportedLocale(equivalentTo: candidate) else { continue }
            let mod = SpeechTranscriber(
                locale: resolved,
                transcriptionOptions: [],
                reportingOptions: [.volatileResults],
                attributeOptions: [.audioTimeRange]
            )
            do {
                if try await AssetInventory.assetInstallationRequest(supporting: [mod]) == nil {
                    readyModule = mod
                    chosenLocale = resolved
                    break
                }
            } catch {
                continue
            }
        }

        guard let module = readyModule, let locale = chosenLocale else {
            return false
        }
        do {
            guard sessionID == session && isListening else { return false }

            guard let bestFmt = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module], considering: nativeFormat) else {
                return false
            }
            let bridge = AnalyzerAudioBridge()
            let (stream, cont) = AsyncStream<AnalyzerInput>.makeStream(bufferingPolicy: .bufferingNewest(128))
            bridge.configure(to: bestFmt, continuation: cont)

            let opts = SpeechAnalyzer.Options(priority: .high, modelRetention: .whileInUse)
            let analyzer = SpeechAnalyzer(modules: [module], options: opts)
            try await analyzer.prepareToAnalyze(in: bestFmt)
            guard sessionID == session && isListening else {
                bridge.stop()
                await analyzer.cancelAndFinishNow()
                return false
            }

            var cutoffTime = CMTime.zero
            var committed = ""

            let resultsTask = Task { @MainActor [weak self] in
                do {
                    for try await result in module.results {
                        guard !Task.isCancelled, let self, self.isListening, self.sessionID == session else { break }
                        self.modernReceivedAnyResult = true
                        if cutoffTime.isValid && cutoffTime.isNumeric,
                           result.range.end.isValid && result.range.end.isNumeric,
                           CMTimeCompare(result.range.end, cutoffTime) <= 0 {
                            continue
                        }
                        let text = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !text.isEmpty else { continue }
                        let full = committed.isEmpty ? text : (committed + " " + text)
                        if result.isFinal {
                            committed = full
                        }
                        self.handleTranscriptUpdate(full, isFinal: result.isFinal, session: session)
                    }
                } catch {
                    guard !Task.isCancelled, let self, self.sessionID == session, self.isListening else { return }
                    RuntimeState.shared.log("VoiceEngine SpeechAnalyzer error: \(error.localizedDescription)")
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
                committed = ""
                let nowT = bridge.currentTime()
                cutoffTime = nowT
                Task { await analyzer.cancelAnalysis(before: nowT) }
            }
            modernStopHook = {
                bridge.stop()
                resultsTask.cancel()
                await analyzer.cancelAndFinishNow()
            }
            RuntimeState.shared.log("SpeechAnalyzer ready (\(locale.identifier))")
            return true
        } catch {
            RuntimeState.shared.log("VoiceEngine modern startup fallback: \(error.localizedDescription)")
            return false
        }
    }

    private func recordAudioActivity(level: Double, session: UInt64) {
        guard session == sessionID, isListening else { return }
        RuntimeState.shared.audioLevel = level
        guard activeModernBox?.hasFeed == true, !modernReceivedAnyResult else { return }
        if level >= 0.08 {
            modernSpeechDetectedFrames += 1
            if modernSpeechDetectedFrames >= 18 {
                RuntimeState.shared.log("VoiceEngine: SpeechAnalyzer stalled on live speech; switching to SFSpeechRecognizer")
                switchLiveSessionToLegacy(session: session)
            }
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
        let locale = Self.preferredSpeechLocale(strictOnDevice: strictOnDevice, languageHint: RuntimeState.shared.config.sttLanguage)
        let recognizer = SFSpeechRecognizer(locale: locale) ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
        guard let recognizer, recognizer.isAvailable else {
            return (false, "Speech recognizer is unavailable.")
        }
        if strictOnDevice && !recognizer.supportsOnDeviceRecognition {
            return (false, "On-device speech recognition is unavailable on this Mac. Disable Strict On-Device Speech in Settings to allow Apple Speech servers.")
        }
        legacySegmentID &+= 1
        let segID = legacySegmentID
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        req.addsPunctuation = true
        req.contextualStrings = Self.desktopContextualVocabulary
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

    // Audio and Speech call these blocks off the main queue. Create them here so entry does not trap.
    private nonisolated static func makeInputTap(
        modernFeedBox: ModernFeedBox,
        legacyFeedBox: LegacyRequestBox,
        speakerTap: SpeakerTapHolder,
        bleedGate: SpeakerBleedGate,
        ignoreSpeakerAudio: Bool,
        session: UInt64
    ) -> AVAudioNodeTapBlock {
        let meterThrottle = MeterThrottle()
        let suppressThrottle = SuppressNotifyThrottle()
        return { buffer, when in
            var suppressed = false
            if ignoreSpeakerAudio {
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

            let level = suppressed ? 0.0 : computeRMSLevel(buffer)
            if meterThrottle.shouldEmit(level: level) {
                Task { @MainActor in
                    VoiceEngine.shared.recordAudioActivity(level: level, session: session)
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
                    RuntimeState.shared.log("VoiceEngine legacy speech error: \(message)")
                    await engine.stopListening(commitPending: false)
                    // Restart automatically on Apple's 60-second SFSpeechRecognizer segment rollover if Voice Mode stays enabled.
                    if RuntimeState.shared.isVoiceModeEnabled && !RuntimeState.shared.isHumanPaused {
                        await engine.resumeIfVoiceModeEnabled()
                    }
                }
            }
        }
    }

    private nonisolated static func computeRMSLevel(_ buffer: AVAudioPCMBuffer) -> Double {
        guard let data = buffer.floatChannelData?[0] else { return 0 }
        let n = Int(buffer.frameLength)
        guard n > 0 else { return 0 }
        var sum: Float = 0
        for i in 0..<n { sum += data[i] * data[i] }
        let rms = sqrt(sum / Float(n))
        return min(1.0, max(0.0, Double(rms * 9.0)))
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
