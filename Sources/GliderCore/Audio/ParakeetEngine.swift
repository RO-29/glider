import CoreML
import FluidAudio
import Foundation

public enum ParakeetModelState: Sendable, Equatable {
    case idle
    case loading
    case downloading(progress: Double, phase: String)
    case ready(modelSource: String, vadAvailable: Bool)
    case failed(String)

    public var isReady: Bool {
        if case .ready = self { return true }
        return false
    }

    public var isDownloading: Bool {
        if case .downloading = self { return true }
        return false
    }

    public var displayText: String {
        switch self {
        case .idle:
            return "Not loaded"
        case .loading:
            return "Loading CoreML model..."
        case .downloading(let progress, let phase):
            return "\(phase) (\(Int((progress * 100).rounded()))%)"
        case .ready(let source, let vadAvailable):
            return vadAvailable ? "Ready (\(source), Silero VAD)" : "Ready (\(source), energy VAD)"
        case .failed(let message):
            return "Error: \(message)"
        }
    }
}

public struct ParakeetModelPaths: Sendable, Equatable {
    public let parakeetDir: URL?
    public let parakeetSourceLabel: String?
    public let vadModelURL: URL?
    public let vadSourceLabel: String?

    public init(
        parakeetDir: URL?,
        parakeetSourceLabel: String?,
        vadModelURL: URL?,
        vadSourceLabel: String?
    ) {
        self.parakeetDir = parakeetDir
        self.parakeetSourceLabel = parakeetSourceLabel
        self.vadModelURL = vadModelURL
        self.vadSourceLabel = vadSourceLabel
    }
}

public enum ParakeetError: LocalizedError, Sendable {
    case modelNotInstalled
    case engineBusy
    case failed(String)

    public var errorDescription: String? {
        switch self {
        case .modelNotInstalled:
            return "Parakeet TDT v3 CoreML model is not installed locally. Download it in Settings > Voice."
        case .engineBusy:
            return "Parakeet speech engine is busy."
        case .failed(let msg):
            return msg
        }
    }
}

/// Offline-first CoreML Parakeet TDT v3 and Silero VAD engine backed by FluidAudio.
public actor ParakeetEngine {
    public static let shared = ParakeetEngine()

    public static var gliderModelsRoot: URL {
        ReadinessReporter.appSupportDir().appendingPathComponent("models", isDirectory: true)
    }

    public static var sharedVoiceDictateModelsRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/dev.rohit.voicedictate/models", isDirectory: true)
    }

    private static let requiredParakeetArtifacts: [String] = [
        "Encoder.mlmodelc",
        "Decoder.mlmodelc",
        "Preprocessor.mlmodelc"
    ]

    private var asrManager: AsrManager?
    private var vadManager: VadManager?
    private var loadedParakeetPath: String?
    private var loadedVADPath: String?
    private var isDownloading = false
    private var isLoading = false
    private var state: ParakeetModelState = .idle

    private init() {}

    public func currentState() -> ParakeetModelState {
        state
    }

    public func isReady() -> Bool {
        asrManager != nil
    }

    public func isVADReady() -> Bool {
        vadManager != nil
    }

    /// Pure offline discovery checking Glider's own model folder first, then shared local VoiceDictate models.
    public static func discoverLocalModels(
        gliderModelsRoot: URL = ParakeetEngine.gliderModelsRoot,
        sharedVoiceDictateModelsRoot: URL = ParakeetEngine.sharedVoiceDictateModelsRoot
    ) -> ParakeetModelPaths {
        let fm = FileManager.default

        let parakeetCandidates: [(URL, String)] = [
            (gliderModelsRoot.appendingPathComponent("parakeet-v3/\(Repo.parakeetV3.folderName)", isDirectory: true), "Glider local"),
            (gliderModelsRoot.appendingPathComponent("parakeet-v3", isDirectory: true), "Glider local"),
            (gliderModelsRoot.appendingPathComponent(Repo.parakeetV3.folderName, isDirectory: true), "Glider local"),
            (sharedVoiceDictateModelsRoot.appendingPathComponent("parakeet-v3/\(Repo.parakeetV3.folderName)", isDirectory: true), "Shared local CoreML"),
            (sharedVoiceDictateModelsRoot.appendingPathComponent("parakeet-v3", isDirectory: true), "Shared local CoreML")
        ]

        var foundParakeet: (URL, String)?
        for (candidate, label) in parakeetCandidates {
            if isValidParakeetDirectory(candidate, fileManager: fm) {
                foundParakeet = (candidate, label)
                break
            }
        }

        let vadFile = ModelNames.VAD.sileroVadFile
        let vadFolder = Repo.vad.folderName
        let vadCandidates: [(URL, String)] = [
            (gliderModelsRoot.appendingPathComponent("silero-vad/\(vadFile)", isDirectory: true), "Glider local"),
            (gliderModelsRoot.appendingPathComponent("silero/\(vadFolder)/\(vadFile)", isDirectory: true), "Glider local"),
            (gliderModelsRoot.appendingPathComponent("silero-vad/\(vadFolder)/\(vadFile)", isDirectory: true), "Glider local"),
            (sharedVoiceDictateModelsRoot.appendingPathComponent("silero/\(vadFolder)/\(vadFile)", isDirectory: true), "Shared local CoreML"),
            (sharedVoiceDictateModelsRoot.appendingPathComponent("silero-vad/\(vadFile)", isDirectory: true), "Shared local CoreML")
        ]

        var foundVAD: (URL, String)?
        for (candidate, label) in vadCandidates {
            if fm.fileExists(atPath: candidate.path) {
                foundVAD = (candidate, label)
                break
            }
        }
        if foundVAD == nil {
            let fallbackDirs: [(URL, String)] = [
                (gliderModelsRoot.appendingPathComponent("silero-vad", isDirectory: true), "Glider local"),
                (gliderModelsRoot.appendingPathComponent("silero/\(vadFolder)", isDirectory: true), "Glider local"),
                (sharedVoiceDictateModelsRoot.appendingPathComponent("silero/\(vadFolder)", isDirectory: true), "Shared local CoreML")
            ]
            for (dir, label) in fallbackDirs {
                if let match = findCompiledModel(in: dir, fileManager: fm) {
                    foundVAD = (match, label)
                    break
                }
            }
        }

        return ParakeetModelPaths(
            parakeetDir: foundParakeet?.0,
            parakeetSourceLabel: foundParakeet?.1,
            vadModelURL: foundVAD?.0,
            vadSourceLabel: foundVAD?.1
        )
    }

    public static func hasLocalParakeetModel(
        gliderModelsRoot: URL = ParakeetEngine.gliderModelsRoot,
        sharedVoiceDictateModelsRoot: URL = ParakeetEngine.sharedVoiceDictateModelsRoot
    ) -> Bool {
        discoverLocalModels(
            gliderModelsRoot: gliderModelsRoot,
            sharedVoiceDictateModelsRoot: sharedVoiceDictateModelsRoot
        ).parakeetDir != nil
    }

    public static func hasLocalSileroVADModel(
        gliderModelsRoot: URL = ParakeetEngine.gliderModelsRoot,
        sharedVoiceDictateModelsRoot: URL = ParakeetEngine.sharedVoiceDictateModelsRoot
    ) -> Bool {
        discoverLocalModels(
            gliderModelsRoot: gliderModelsRoot,
            sharedVoiceDictateModelsRoot: sharedVoiceDictateModelsRoot
        ).vadModelURL != nil
    }

    private static func isValidParakeetDirectory(_ dir: URL, fileManager: FileManager) -> Bool {
        var isDir: ObjCBool = false
        guard fileManager.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue else {
            return false
        }
        return requiredParakeetArtifacts.allSatisfy { artifact in
            fileManager.fileExists(atPath: dir.appendingPathComponent(artifact).path)
        }
    }

    private static func findCompiledModel(in directory: URL, fileManager: FileManager) -> URL? {
        guard let items = try? fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else {
            return nil
        }
        return items.first { $0.pathExtension == "mlmodelc" }
    }

    /// Preload local CoreML models already on disk during GUI startup without hitting the network.
    public func preloadIfAvailable() async {
        guard asrManager == nil, !isLoading, !isDownloading else { return }
        let discovered = Self.discoverLocalModels()
        guard discovered.parakeetDir != nil else {
            await publishState(.idle, modelPath: "")
            return
        }
        _ = await loadDiscoveredModels(discovered)
    }

    /// Ensure local models are loaded on demand; never triggers a network download automatically.
    public func ensureLoadedForLiveUse() async -> Bool {
        if asrManager != nil { return true }
        if isDownloading { return false }
        let discovered = Self.discoverLocalModels()
        guard discovered.parakeetDir != nil else { return false }
        return await loadDiscoveredModels(discovered)
    }

    /// Explicitly download Parakeet TDT v3 and Silero VAD into ~/Library/Application Support/Glider/models.
    public func downloadAndLoadModel() async {
        guard !isDownloading, !isLoading else { return }
        isDownloading = true
        defer { isDownloading = false }

        let parakeetRoot = Self.gliderModelsRoot.appendingPathComponent("parakeet-v3", isDirectory: true)
        let sileroRoot = Self.gliderModelsRoot.appendingPathComponent("silero", isDirectory: true)

        do {
            try FileManager.default.createDirectory(at: parakeetRoot, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: sileroRoot, withIntermediateDirectories: true)

            await publishState(.downloading(progress: 0.01, phase: "Downloading Silero VAD"), modelPath: "")
            try await ModelHub.download(.vad, to: sileroRoot) { update in
                let fraction = min(1.0, update.fractionCompleted) * 0.06
                Task { await ParakeetEngine.shared.reportDownloadProgress(fraction, phase: "Downloading Silero VAD") }
            }

            try Task.checkCancellation()
            await publishState(.downloading(progress: 0.06, phase: "Downloading Parakeet TDT v3"), modelPath: "")
            try await ModelHub.download(.parakeetV3, to: parakeetRoot, variant: "int8") { update in
                let fraction = 0.06 + min(1.0, update.fractionCompleted) * 0.92
                Task { await ParakeetEngine.shared.reportDownloadProgress(fraction, phase: "Downloading Parakeet TDT v3") }
            }

            try Task.checkCancellation()
            let discovered = Self.discoverLocalModels()
            _ = await loadDiscoveredModels(discovered)
        } catch is CancellationError {
            await publishState(.idle, modelPath: "")
        } catch {
            await publishState(.failed(error.localizedDescription), modelPath: "")
            await MainActor.run {
                RuntimeState.shared.log("ParakeetEngine download failed: \(error.localizedDescription)")
            }
        }
    }

    private func reportDownloadProgress(_ progress: Double, phase: String) async {
        guard isDownloading else { return }
        await publishState(.downloading(progress: min(0.99, max(0.0, progress)), phase: phase), modelPath: "")
    }

    private func loadDiscoveredModels(_ discovered: ParakeetModelPaths) async -> Bool {
        guard let parakeetDir = discovered.parakeetDir else { return false }
        if isLoading { return asrManager != nil }
        isLoading = true
        defer { isLoading = false }

        let start = ContinuousClock.now
        await publishState(.loading, modelPath: parakeetDir.path)

        // Load Silero VAD first if available locally; continue with energy VAD if missing.
        if let vadURL = discovered.vadModelURL, loadedVADPath != vadURL.path {
            do {
                let mlConfig = MLModelConfiguration()
                mlConfig.computeUnits = .cpuAndNeuralEngine
                let mlModel = try MLModel(contentsOf: vadURL, configuration: mlConfig)
                let vadConfig = VadConfig(defaultThreshold: 0.55, debugMode: false, computeUnits: .cpuAndNeuralEngine)
                vadManager = VadManager(config: vadConfig, vadModel: mlModel)
                loadedVADPath = vadURL.path
            } catch {
                vadManager = nil
                loadedVADPath = nil
                await MainActor.run {
                    RuntimeState.shared.log("ParakeetEngine Silero VAD load warning: \(error.localizedDescription)")
                }
            }
        }

        do {
            if loadedParakeetPath != parakeetDir.path || asrManager == nil {
                if let existing = asrManager {
                    await existing.cleanup()
                }
                let models = try AsrModels.loadLocal(from: parakeetDir, version: .v3)
                let manager = AsrManager()
                try await manager.loadModels(models)
                asrManager = manager
                loadedParakeetPath = parakeetDir.path
            }
            let elapsedMs = Self.milliseconds(start.duration(to: .now))
            let sourceLabel = discovered.parakeetSourceLabel ?? "Local CoreML"
            let vadLoaded = (vadManager != nil)
            await publishState(.ready(modelSource: sourceLabel, vadAvailable: vadLoaded), modelPath: parakeetDir.path)
            await MainActor.run {
                RuntimeState.shared.log("ParakeetEngine ready (\(sourceLabel), vad=\(vadLoaded), \(elapsedMs) ms)")
            }
            return true
        } catch {
            asrManager = nil
            loadedParakeetPath = nil
            await publishState(.failed(error.localizedDescription), modelPath: parakeetDir.path)
            await MainActor.run {
                RuntimeState.shared.log("ParakeetEngine load failed: \(error.localizedDescription)")
            }
            return false
        }
    }

    public func makeVADStreamState() async -> VadStreamState? {
        guard let vadManager else { return nil }
        return await vadManager.makeStreamState()
    }

    public func processStreamingVADChunk(
        _ chunk4096: [Float],
        state: VadStreamState,
        config: VadSegmentationConfig
    ) async -> VadStreamResult? {
        guard let vadManager else { return nil }
        return try? await vadManager.processStreamingChunk(chunk4096, state: state, config: config)
    }

    public func transcribe(
        samples16k: [Float],
        applyVADTrim: Bool = true
    ) async throws -> (text: String, inferenceMs: Int) {
        guard samples16k.count >= 1600 else { return ("", 0) }
        if asrManager == nil {
            let ok = await ensureLoadedForLiveUse()
            guard ok else { throw ParakeetError.modelNotInstalled }
        }
        guard let manager = asrManager else { throw ParakeetError.modelNotInstalled }

        let start = ContinuousClock.now
        var audio = samples16k
        if applyVADTrim, let vad = vadManager {
            if let segments = try? await vad.segmentSpeech(audio),
               let first = segments.first,
               let last = segments.last {
                // Keep 160 ms padding around speech edges so consonants are never clipped.
                let pad = 2560
                let s = max(0, first.startSample(sampleRate: 16_000) - pad)
                let e = min(audio.count, last.endSample(sampleRate: 16_000) + pad)
                if e > s && (e - s) >= 1600 {
                    audio = Array(audio[s..<e])
                }
            }
        }

        var decoderState = try TdtDecoderState()
        let result = try await manager.transcribe(audio, decoderState: &decoderState)
        let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let inferenceMs = Self.milliseconds(start.duration(to: .now))

        TelemetryClock.shared.record(SixClockRecord(
            actionId: "stt_\(UUID().uuidString.prefix(8))",
            op: "stt_transcribe",
            mode: "voice",
            provider: "parakeet-tdt-v3",
            outcome: text.isEmpty ? "empty" : "completed",
            inferenceMs: inferenceMs
        ))
        return (text, inferenceMs)
    }

    private func publishState(_ newState: ParakeetModelState, modelPath: String) async {
        self.state = newState
        await MainActor.run {
            RuntimeState.shared.parakeetState = newState
            if !modelPath.isEmpty {
                RuntimeState.shared.parakeetModelPath = modelPath
            }
        }
    }

    private static func milliseconds(_ duration: Duration) -> Int {
        let secs = Double(duration.components.seconds) * 1000.0
        let frac = Double(duration.components.attoseconds) / 1e15
        return max(0, Int((secs + frac).rounded()))
    }
}

/// Utterance accumulator for continuous Voice Mode supporting both Silero VAD events and energy VAD fallback.
public struct UtteranceSegmenter: Sendable {
    public let sampleRate: Int
    public let preRollSamples: Int
    public let maxUtteranceSamples: Int
    public let minUtteranceSamples: Int
    public let speechOnsetRMS: Float
    public let speechKeepRMS: Float
    public let endSilenceSamples: Int

    private var preRoll: [Float] = []
    private var activeSamples: [Float] = []
    private var inSpeech: Bool = false
    private var trailingSilenceSamples: Int = 0

    public init(
        sampleRate: Int = 16_000,
        preRollSeconds: Double = 0.32,
        maxUtteranceSeconds: Double = 15.0,
        minUtteranceSeconds: Double = 0.20,
        speechOnsetRMS: Float = 0.015,
        speechKeepRMS: Float = 0.010,
        endSilenceSeconds: Double = 0.65
    ) {
        self.sampleRate = sampleRate
        self.preRollSamples = max(0, Int(Double(sampleRate) * preRollSeconds))
        self.maxUtteranceSamples = max(sampleRate, Int(Double(sampleRate) * maxUtteranceSeconds))
        self.minUtteranceSamples = max(800, Int(Double(sampleRate) * minUtteranceSeconds))
        self.speechOnsetRMS = speechOnsetRMS
        self.speechKeepRMS = speechKeepRMS
        self.endSilenceSamples = max(1600, Int(Double(sampleRate) * endSilenceSeconds))
    }

    public var isSpeaking: Bool { inSpeech }

    public mutating func reset() {
        preRoll.removeAll(keepingCapacity: true)
        activeSamples.removeAll(keepingCapacity: true)
        inSpeech = false
        trailingSilenceSamples = 0
    }

    /// Feed a 16 kHz chunk with an optional Silero VAD stream event; returns a completed utterance when speech ends.
    public mutating func ingest(chunk: [Float], sileroEvent: VadStreamEvent.Kind?) -> [Float]? {
        guard !chunk.isEmpty else { return nil }
        if let event = sileroEvent {
            switch event {
            case .speechStart:
                if !inSpeech {
                    inSpeech = true
                    activeSamples = preRoll
                    preRoll.removeAll(keepingCapacity: true)
                }
                activeSamples.append(contentsOf: chunk)
                return flushIfOverMax()
            case .speechEnd:
                if inSpeech {
                    activeSamples.append(contentsOf: chunk)
                    return finalizeUtterance()
                }
                appendPreRoll(chunk)
                return nil
            }
        }
        if inSpeech {
            activeSamples.append(contentsOf: chunk)
            return flushIfOverMax()
        }
        appendPreRoll(chunk)
        return nil
    }

    /// Pure energy VAD fallback when Silero VAD is still loading or unavailable.
    public mutating func ingestEnergyFallback(chunk: [Float]) -> [Float]? {
        guard !chunk.isEmpty else { return nil }
        var sumSq: Float = 0
        for s in chunk { sumSq += s * s }
        let rms = sqrt(sumSq / Float(chunk.count))

        if !inSpeech {
            if rms >= speechOnsetRMS {
                inSpeech = true
                trailingSilenceSamples = 0
                activeSamples = preRoll
                preRoll.removeAll(keepingCapacity: true)
                activeSamples.append(contentsOf: chunk)
                return flushIfOverMax()
            } else {
                appendPreRoll(chunk)
                return nil
            }
        } else {
            activeSamples.append(contentsOf: chunk)
            if rms >= speechKeepRMS {
                trailingSilenceSamples = 0
            } else {
                trailingSilenceSamples += chunk.count
                if trailingSilenceSamples >= endSilenceSamples {
                    return finalizeUtterance()
                }
            }
            return flushIfOverMax()
        }
    }

    private mutating func appendPreRoll(_ chunk: [Float]) {
        guard preRollSamples > 0 else { return }
        preRoll.append(contentsOf: chunk)
        if preRoll.count > preRollSamples {
            preRoll.removeFirst(preRoll.count - preRollSamples)
        }
    }

    private mutating func flushIfOverMax() -> [Float]? {
        guard activeSamples.count >= maxUtteranceSamples else { return nil }
        return finalizeUtterance()
    }

    private mutating func finalizeUtterance() -> [Float]? {
        let out = activeSamples
        activeSamples.removeAll(keepingCapacity: true)
        inSpeech = false
        trailingSilenceSamples = 0
        return out.count >= minUtteranceSamples ? out : nil
    }
}
