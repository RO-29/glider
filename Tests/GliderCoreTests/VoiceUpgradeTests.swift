import Foundation
import XCTest
@testable import GliderCore

final class VoiceUpgradeTests: XCTestCase {
    func testCustomWordsAppliesPhoneticAndEditDistanceCorrectionsSafely() {
        let vocab = CustomWords.effectiveVocabulary(
            userTerms: ["ClickStack", "HyperDX"],
            fileURL: nil
        )

        // Exact multi-word merges and brand casing.
        XCTAssertEqual(CustomWords.apply("open git hub", terms: vocab), "open GitHub")
        XCTAssertEqual(CustomWords.apply("open click house", terms: vocab), "open ClickHouse")
        XCTAssertEqual(CustomWords.apply("switch to i term on mac os", terms: vocab), "switch to iTerm on macOS")
        XCTAssertEqual(CustomWords.apply("check mongo db and val key", terms: vocab), "check MongoDB and Valkey")

        // Phonetic and edit-distance corrections for developer tools.
        XCTAssertEqual(CustomWords.apply("open gliter", terms: vocab), "open Glider")
        XCTAssertEqual(CustomWords.apply("open clider", terms: vocab), "open Glider")
        XCTAssertEqual(CustomWords.apply("open jenkens", terms: vocab), "open Jenkins")
        XCTAssertEqual(CustomWords.apply("check clickhose logs", terms: vocab), "check ClickHouse logs")
        XCTAssertEqual(CustomWords.apply("open cloud code", terms: vocab), "open Claude Code")
        XCTAssertEqual(CustomWords.apply("check hyper dx and click stack", terms: vocab), "check HyperDX and ClickStack")

        // Common English phrases and short words must not be corrupted.
        XCTAssertEqual(CustomWords.apply("get up early", terms: vocab), "get up early")
        XCTAssertEqual(CustomWords.apply("dim the screen per pro", terms: vocab), "dim the screen per pro")
        XCTAssertEqual(CustomWords.apply("upload to cloud storage", terms: vocab), "upload to cloud storage")
        XCTAssertEqual(CustomWords.apply("taxi rider arrived", terms: vocab), "taxi rider arrived")

        // Trailing punctuation is preserved.
        XCTAssertEqual(CustomWords.apply("Open gethub, please!", terms: vocab), "Open GitHub, please!")
    }

    func testSpeechBackendParakeetCodableEgressAndLegacyMigration() throws {
        // Parakeet TDT v3 stays strictly on-device with zero external egress.
        XCTAssertEqual(SpeechBackend.parakeetLocal.rawValue, "parakeet-local")
        XCTAssertTrue(SpeechBackend.parakeetLocal.staysOnMac)
        XCTAssertFalse(SpeechBackend.selectableCases.contains(.deepseekSTT))
        XCTAssertTrue(SpeechBackend.selectableCases.contains(.parakeetLocal))

        var cfg = GliderConfig()
        cfg.brainMode = .demo
        cfg.speechBackend = .parakeetLocal
        cfg.strictOnDeviceSpeech = true
        let egress = EgressDisclosure.describe(for: cfg)
        XCTAssertFalse(egress.leavesMac)
        XCTAssertFalse(EgressDisclosure.requiresExternalConsent(for: cfg))
        XCTAssertTrue(cfg.effectiveVoiceStaysOnMac)

        // Round-trip Codable preserves parakeetLocal, new STT fields, and custom vocabulary.
        cfg.whisperLocalModel = "whisper-1"
        cfg.openaiSTTModel = "gpt-4o-transcribe"
        cfg.customVocabulary = ["ClickStack", "HyperDX"]
        let encoded = try JSONEncoder().encode(cfg)
        let decoded = try JSONDecoder().decode(GliderConfig.self, from: encoded)
        XCTAssertEqual(decoded.speechBackend, .parakeetLocal)
        XCTAssertEqual(decoded.whisperLocalModel, "whisper-1")
        XCTAssertEqual(decoded.openaiSTTModel, "gpt-4o-transcribe")
        XCTAssertEqual(decoded.customVocabulary, ["ClickStack", "HyperDX"])

        // Legacy v1.0.0 saved config with default appleOnDevice upgrades when local Parakeet exists.
        let legacyJSON = Data(#"{"speechBackend":"appleOnDevice","confirmDestructive":true}"#.utf8)
        let legacyDecoded = try JSONDecoder().decode(GliderConfig.self, from: legacyJSON)
        XCTAssertEqual(legacyDecoded.speechBackend, .appleOnDevice)
        XCTAssertFalse(legacyDecoded.speechBackendExplicitlyChosen)
        XCTAssertEqual(legacyDecoded.migratedSpeechBackend(parakeetModelAvailable: true).speechBackend, .parakeetLocal)
        XCTAssertEqual(legacyDecoded.migratedSpeechBackend(parakeetModelAvailable: false).speechBackend, .appleOnDevice)

        // Explicit user choice of appleOnDevice is preserved even when local Parakeet exists.
        var explicitApple = legacyDecoded
        explicitApple.speechBackendExplicitlyChosen = true
        XCTAssertEqual(explicitApple.migratedSpeechBackend(parakeetModelAvailable: true).speechBackend, .appleOnDevice)

        // Legacy deepseekSTT decodes safely without crashing and migrates off the broken backend.
        let deepseekJSON = Data(#"{"speechBackend":"deepseekSTT"}"#.utf8)
        let deepseekDecoded = try JSONDecoder().decode(GliderConfig.self, from: deepseekJSON)
        XCTAssertEqual(deepseekDecoded.speechBackend, .deepseekSTT)
        XCTAssertEqual(deepseekDecoded.migratedSpeechBackend(parakeetModelAvailable: true).speechBackend, .parakeetLocal)
        XCTAssertEqual(deepseekDecoded.migratedSpeechBackend(parakeetModelAvailable: false).speechBackend, .appleOnDevice)
    }

    func testSpeakerEchoGuardOwnPIDHelperRelaxedBargeInAndFuzzyWakeWord() {
        // Own PID helper handles invalid PID cleanly and returns an array for the current process without crashing.
        XCTAssertTrue(SystemAudioMonitor.processObjectIDs(forPID: -1).isEmpty)
        _ = SystemAudioMonitor.excludedProcessObjectIDsForOwnProcess()

        let gate = SpeakerBleedGate()
        let refCount = 400
        let micCount = 128

        // Normal laptop speech (0.025 RMS) passes over light uncorrelated speaker playback (0.014 RMS).
        let lightSpeakerWave: [Float] = (0..<refCount).map { i in
            0.02 * sin(2 * .pi * 150 * Float(i) / 4000.0)
        }
        let normalLaptopSpeech: [Float] = (0..<micCount).map { i in
            0.036 * cos(2 * .pi * 623 * Float(i) / 4000.0)
        }
        let lightSpeaker = SpeakerWindowSnapshot(isLive: true, maxRMS: 0.014, latestRMS: 0.014, waveform4k: lightSpeakerWave)
        let passNormal = gate.evaluate(micSamples4k: normalLaptopSpeech, micRMS: 0.025, speaker: lightSpeaker, now: 20.0)
        XCTAssertFalse(passNormal.shouldSuppress)

        // Loud speaker playback still suppresses lower-energy bleed.
        let loudSpeaker = SpeakerWindowSnapshot(isLive: true, maxRMS: 0.16, latestRMS: 0.16, waveform4k: lightSpeakerWave)
        let suppressLoud = gate.evaluate(micSamples4k: normalLaptopSpeech, micRMS: 0.04, speaker: loudSpeaker, now: 20.5)
        XCTAssertTrue(suppressLoud.shouldSuppress)

        // Fuzzy leading-token wake-word matching recovers common ASR near-misses.
        XCTAssertEqual(VoiceEngine.extractWakeWordCommand("Rider, open Chrome"), "open Chrome")
        XCTAssertEqual(VoiceEngine.extractWakeWordCommand("Hey Rider tile left"), "tile left")
        XCTAssertEqual(VoiceEngine.extractWakeWordCommand("Gliter open Slack"), "open Slack")
        XCTAssertEqual(VoiceEngine.extractWakeWordCommand("Clider scroll down"), "scroll down")
        XCTAssertNil(VoiceEngine.extractWakeWordCommand("Open Safari"))
        XCTAssertNil(VoiceEngine.extractWakeWordCommand("Rider"))
    }

    @MainActor
    func testPushToTalkHoldSuppressesSilenceTimerAndWakeWordRequirement() {
        let savedConfig = RuntimeState.shared.config
        var wakeCfg = savedConfig
        wakeCfg.requireWakeWordAlways = true
        RuntimeState.shared.config = wakeCfg
        VoiceEngine.shared.configureTestState(listening: true, session: 42, segment: 7)
        VoiceEngine.shared.configurePushToTalkTestState(held: true)
        defer {
            VoiceEngine.shared.configurePushToTalkTestState(held: false)
            VoiceEngine.shared.configureTestState(listening: false, session: 43, segment: 8)
            RuntimeState.shared.config = savedConfig
        }

        let zoomCall = ActiveAudioSnapshot(outputRoute: .builtInSpeaker, activeCallApps: ["Zoom"], activeSpeakerApps: ["Zoom"])
        XCTAssertFalse(VoiceEngine.requiresWakeWord(config: wakeCfg, audioSnapshot: zoomCall, speakerTapLive: false, isPushToTalk: true))
        XCTAssertTrue(VoiceEngine.requiresWakeWord(config: wakeCfg, audioSnapshot: zoomCall, speakerTapLive: false, isPushToTalk: false))

        // While PTT is held, transcripts without wake word are accepted and hands-free silenceTimer stays nil.
        VoiceEngine.shared.ingestTestTranscript("open Safari", isFinal: true, session: 42)
        XCTAssertEqual(VoiceEngine.shared.currentLatestTranscriptForTesting, "open Safari")
        XCTAssertFalse(VoiceEngine.shared.hasActiveSilenceTimer)

        // When PTT is NOT held, hands-free silenceTimer schedules normally for valid wake-word commands.
        VoiceEngine.shared.configurePushToTalkTestState(held: false)
        VoiceEngine.shared.ingestTestTranscript("Glider open Safari", isFinal: false, session: 42)
        XCTAssertTrue(VoiceEngine.shared.hasActiveSilenceTimer)
    }

    func testLocalWhisperClientMultipartModelAndOpenAIPromptPayloads() {
        let wav = LocalWhisperClient.encodeWAV(floatSamples: [Float](repeating: 0.1, count: 32))
        XCTAssertEqual(String(decoding: wav.prefix(4), as: UTF8.self), "RIFF")
        XCTAssertEqual(wav.count, 44 + 64)

        let loopbackBody = LocalWhisperClient.buildMultipartAudio(
            wavData: wav,
            boundary: "BOUNDARY",
            model: "parakeet-tdt-0.6b-v3",
            language: "en"
        )
        let loopbackText = String(decoding: loopbackBody, as: UTF8.self)
        XCTAssertTrue(loopbackText.contains("name=\"model\"\r\n\r\nparakeet-tdt-0.6b-v3"))
        XCTAssertTrue(loopbackText.contains("name=\"language\"\r\n\r\nen"))
        XCTAssertFalse(loopbackText.contains("name=\"prompt\""))

        let prompt = LocalWhisperClient.buildVocabularyPrompt(terms: ["Glider", "ClickHouse", "GitHub"])
        XCTAssertEqual(prompt, "Glider, ClickHouse, GitHub")
        let openaiBody = LocalWhisperClient.buildMultipartAudio(
            wavData: wav,
            boundary: "BOUNDARY",
            model: "gpt-4o-transcribe",
            language: "",
            prompt: prompt
        )
        let openaiText = String(decoding: openaiBody, as: UTF8.self)
        XCTAssertTrue(openaiText.contains("name=\"model\"\r\n\r\ngpt-4o-transcribe"))
        XCTAssertTrue(openaiText.contains("name=\"prompt\"\r\n\r\nGlider, ClickHouse, GitHub"))
        XCTAssertFalse(openaiText.contains("name=\"language\""))
    }

    func testParakeetLocalModelDiscoveryAndEnergyVADSegmentation() throws {
        let fm = FileManager.default
        let tmpRoot = fm.temporaryDirectory.appendingPathComponent("glider-parakeet-test-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpRoot) }

        let gliderModels = tmpRoot.appendingPathComponent("glider-models", isDirectory: true)
        let sharedModels = tmpRoot.appendingPathComponent("shared-models", isDirectory: true)

        // Empty directories report no local models cleanly without touching the network.
        let empty = ParakeetEngine.discoverLocalModels(
            gliderModelsRoot: gliderModels,
            sharedVoiceDictateModelsRoot: sharedModels
        )
        XCTAssertNil(empty.parakeetDir)
        XCTAssertNil(empty.vadModelURL)
        XCTAssertFalse(ParakeetEngine.hasLocalParakeetModel(
            gliderModelsRoot: gliderModels,
            sharedVoiceDictateModelsRoot: sharedModels
        ))

        // Populate shared VoiceDictate layout and verify read-only reuse discovery.
        let sharedParakeet = sharedModels.appendingPathComponent("parakeet-v3/parakeet-tdt-0.6b-v3", isDirectory: true)
        let sharedVAD = sharedModels.appendingPathComponent("silero/silero-vad/silero-vad-unified-256ms-v6.2.1.mlmodelc", isDirectory: true)
        try fm.createDirectory(at: sharedParakeet, withIntermediateDirectories: true)
        for artifact in ["Encoder.mlmodelc", "Decoder.mlmodelc", "Preprocessor.mlmodelc"] {
            try fm.createDirectory(at: sharedParakeet.appendingPathComponent(artifact, isDirectory: true), withIntermediateDirectories: true)
        }
        try fm.createDirectory(at: sharedVAD, withIntermediateDirectories: true)

        let fromShared = ParakeetEngine.discoverLocalModels(
            gliderModelsRoot: gliderModels,
            sharedVoiceDictateModelsRoot: sharedModels
        )
        XCTAssertEqual(fromShared.parakeetDir?.path, sharedParakeet.path)
        XCTAssertEqual(fromShared.parakeetSourceLabel, "Shared local CoreML")
        XCTAssertEqual(fromShared.vadModelURL?.path, sharedVAD.path)

        // Glider's own model folder takes precedence over the shared folder.
        let gliderParakeet = gliderModels.appendingPathComponent("parakeet-v3/parakeet-tdt-0.6b-v3", isDirectory: true)
        try fm.createDirectory(at: gliderParakeet, withIntermediateDirectories: true)
        for artifact in ["Encoder.mlmodelc", "Decoder.mlmodelc", "Preprocessor.mlmodelc"] {
            try fm.createDirectory(at: gliderParakeet.appendingPathComponent(artifact, isDirectory: true), withIntermediateDirectories: true)
        }
        let fromGlider = ParakeetEngine.discoverLocalModels(
            gliderModelsRoot: gliderModels,
            sharedVoiceDictateModelsRoot: sharedModels
        )
        XCTAssertEqual(fromGlider.parakeetDir?.path, gliderParakeet.path)
        XCTAssertEqual(fromGlider.parakeetSourceLabel, "Glider local")

        // Energy VAD fallback segments a speech burst followed by silence cleanly.
        var segmenter = UtteranceSegmenter(endSilenceSeconds: 0.5)
        let silenceChunk = [Float](repeating: 0.0005, count: 4096)
        let speechChunk = [Float](repeating: 0.08, count: 4096)
        XCTAssertNil(segmenter.ingestEnergyFallback(chunk: silenceChunk))
        XCTAssertNil(segmenter.ingestEnergyFallback(chunk: speechChunk))
        XCTAssertTrue(segmenter.isSpeaking)
        XCTAssertNil(segmenter.ingestEnergyFallback(chunk: silenceChunk))
        let emitted = segmenter.ingestEnergyFallback(chunk: silenceChunk)
        XCTAssertNotNil(emitted)
        XCTAssertFalse(segmenter.isSpeaking)
        XCTAssertGreaterThanOrEqual(emitted?.count ?? 0, 12_000)
    }
}
