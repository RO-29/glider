import AVFoundation
import Foundation

public enum SoundCue: String, CaseIterable, Sendable {
    case startListen
    case stopListen
    case confirm
    case approved
    case denied
    case complete
    case error
}

private struct HarmonicToneSpec: Sendable {
    let startOffset: Double
    let duration: Double
    let fundamentalHz: Double
    let partials: [(ratio: Double, weight: Double)]
    let attackSeconds: Double
    let decayRate: Double
    let gain: Float
}

private final class SynthesizedChimePlayer: @unchecked Sendable {
    static let shared = SynthesizedChimePlayer()

    private let queue = DispatchQueue(label: "dev.rohit.glider.chime-player", qos: .userInitiated)
    private let sampleRate: Double = 44_100
    private var engine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    private var cachedBuffers: [SoundCue: AVAudioPCMBuffer] = [:]

    private init() {}

    func play(cue: SoundCue) {
        queue.async { [self] in
            guard let format = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: sampleRate,
                channels: 1,
                interleaved: false
            ) else {
                return
            }

            let buffer: AVAudioPCMBuffer
            if let existing = cachedBuffers[cue] {
                buffer = existing
            } else {
                let samples = SoundFeedback.synthesizeCueSamples(for: cue, sampleRate: sampleRate)
                guard !samples.isEmpty,
                      let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
                      let dst = pcm.floatChannelData?[0] else {
                    return
                }
                pcm.frameLength = AVAudioFrameCount(samples.count)
                for i in 0..<samples.count {
                    dst[i] = samples[i]
                }
                cachedBuffers[cue] = pcm
                buffer = pcm
            }

            do {
                if engine == nil || playerNode == nil {
                    let eng = AVAudioEngine()
                    let node = AVAudioPlayerNode()
                    eng.attach(node)
                    eng.connect(node, to: eng.mainMixerNode, format: format)
                    eng.prepare()
                    try eng.start()
                    engine = eng
                    playerNode = node
                } else if let eng = engine, !eng.isRunning {
                    try eng.start()
                }
                guard let node = playerNode else { return }
                node.scheduleBuffer(buffer, at: nil, options: [], completionHandler: nil)
                if !node.isPlaying {
                    node.play()
                }
            } catch {
                // Audio hardware may be unavailable in headless or test environments.
            }
        }
    }
}

@MainActor
public enum SoundFeedback {
    public typealias Cue = SoundCue

    private static var lastSpeechStopAt: CFAbsoluteTime = 0
    private static var pendingCompleteTask: Task<Void, Never>?

    public static func noteSpeechStopped() {
        lastSpeechStopAt = CFAbsoluteTimeGetCurrent()
    }

    public static func play(_ cue: SoundCue) {
        guard RuntimeState.shared.config.soundCuesEnabled else { return }
        guard !isRunningUnderTests() else { return }

        // Debounce the completion chime shortly after speech stops so audio never overlaps.
        if cue == .complete {
            let elapsed = CFAbsoluteTimeGetCurrent() - lastSpeechStopAt
            if elapsed < 0.35 {
                let waitNs = UInt64(max(0.05, 0.35 - elapsed) * 1_000_000_000)
                pendingCompleteTask?.cancel()
                pendingCompleteTask = Task { @MainActor in
                    try? await Task.sleep(nanoseconds: waitNs)
                    guard !Task.isCancelled else { return }
                    dispatchChime(.complete)
                }
                return
            }
        }
        dispatchChime(cue)
    }

    private static func dispatchChime(_ cue: SoundCue) {
        let duration = cueDurationSeconds(for: cue)
        VoiceEngine.shared.suppressMicForCue(duration: duration + 0.14)
        SynthesizedChimePlayer.shared.play(cue: cue)
    }

    public nonisolated static func cueDurationSeconds(for kind: SoundCue) -> Double {
        let specs = toneSpecs(for: kind)
        return specs.reduce(0.0) { max($0, $1.startOffset + $1.duration) }
    }

    // Pure harmonic chime synthesizer with raised-cosine attack, exponential decay, and bounded amplitude <= 0.35.
    public nonisolated static func synthesizeCueSamples(for kind: SoundCue, sampleRate: Double = 44_100) -> [Float] {
        guard sampleRate >= 8_000 else { return [] }
        let specs = toneSpecs(for: kind)
        let totalDuration = specs.reduce(0.0) { max($0, $1.startOffset + $1.duration) }
        let totalSamples = max(1, Int((totalDuration * sampleRate).rounded()))
        var out = [Float](repeating: 0, count: totalSamples)

        for spec in specs {
            let startIdx = max(0, Int((spec.startOffset * sampleRate).rounded()))
            let count = max(1, Int((spec.duration * sampleRate).rounded()))
            let endIdx = min(totalSamples, startIdx + count)
            let attackSamples = max(1.0, spec.attackSeconds * sampleRate)
            let weightSum = max(0.001, spec.partials.reduce(0.0) { $0 + abs($1.weight) })

            for idx in startIdx..<endIdx {
                let local = Double(idx - startIdx)
                let t = local / sampleRate
                let attackEnv: Double = local < attackSamples
                    ? 0.5 * (1.0 - cos(Double.pi * local / attackSamples))
                    : 1.0
                let decayEnv = exp(-spec.decayRate * max(0.0, t - spec.attackSeconds))
                let tailFadeStart = spec.duration - 0.015
                let tailEnv: Double = t > tailFadeStart
                    ? max(0.0, (spec.duration - t) / 0.015)
                    : 1.0

                var sampleVal = 0.0
                for partial in spec.partials {
                    let freq = spec.fundamentalHz * partial.ratio
                    let partialDecay = exp(-Double(partial.ratio - 1.0) * 3.5 * t)
                    sampleVal += sin(2.0 * Double.pi * freq * t) * partial.weight * partialDecay
                }
                let normalized = Float((sampleVal / weightSum) * attackEnv * decayEnv * tailEnv) * spec.gain
                out[idx] += normalized
            }
        }

        var peak: Float = 0
        for s in out {
            let a = abs(s)
            if a > peak { peak = a }
        }
        let ceiling: Float = 0.34
        if peak > ceiling && peak.isFinite {
            let scale = ceiling / peak
            for i in 0..<out.count {
                out[i] *= scale
            }
        }
        return out
    }

    private nonisolated static func toneSpecs(for kind: SoundCue) -> [HarmonicToneSpec] {
        let glassyPartials: [(Double, Double)] = [(1.0, 1.0), (2.0, 0.34), (3.0, 0.14), (4.2, 0.05)]
        let warmPartials: [(Double, Double)] = [(1.0, 1.0), (2.0, 0.25), (3.0, 0.08)]
        switch kind {
        case .startListen:
            return [
                HarmonicToneSpec(startOffset: 0.0, duration: 0.14, fundamentalHz: 523.25, partials: glassyPartials, attackSeconds: 0.008, decayRate: 16.0, gain: 0.26),
                HarmonicToneSpec(startOffset: 0.055, duration: 0.18, fundamentalHz: 698.46, partials: glassyPartials, attackSeconds: 0.008, decayRate: 14.0, gain: 0.28)
            ]
        case .stopListen:
            return [
                HarmonicToneSpec(startOffset: 0.0, duration: 0.14, fundamentalHz: 466.16, partials: warmPartials, attackSeconds: 0.006, decayRate: 18.0, gain: 0.22)
            ]
        case .confirm:
            return [
                HarmonicToneSpec(startOffset: 0.0, duration: 0.19, fundamentalHz: 587.33, partials: glassyPartials, attackSeconds: 0.010, decayRate: 12.0, gain: 0.28),
                HarmonicToneSpec(startOffset: 0.075, duration: 0.24, fundamentalHz: 880.00, partials: glassyPartials, attackSeconds: 0.010, decayRate: 10.5, gain: 0.30)
            ]
        case .approved:
            return [
                HarmonicToneSpec(startOffset: 0.0, duration: 0.15, fundamentalHz: 659.25, partials: glassyPartials, attackSeconds: 0.008, decayRate: 15.0, gain: 0.26),
                HarmonicToneSpec(startOffset: 0.06, duration: 0.22, fundamentalHz: 987.77, partials: glassyPartials, attackSeconds: 0.008, decayRate: 12.0, gain: 0.29)
            ]
        case .denied:
            return [
                HarmonicToneSpec(startOffset: 0.0, duration: 0.15, fundamentalHz: 440.00, partials: warmPartials, attackSeconds: 0.008, decayRate: 15.0, gain: 0.25),
                HarmonicToneSpec(startOffset: 0.07, duration: 0.20, fundamentalHz: 329.63, partials: warmPartials, attackSeconds: 0.010, decayRate: 13.0, gain: 0.26)
            ]
        case .complete:
            return [
                HarmonicToneSpec(startOffset: 0.0, duration: 0.16, fundamentalHz: 587.33, partials: glassyPartials, attackSeconds: 0.008, decayRate: 14.0, gain: 0.24),
                HarmonicToneSpec(startOffset: 0.055, duration: 0.18, fundamentalHz: 783.99, partials: glassyPartials, attackSeconds: 0.008, decayRate: 13.0, gain: 0.26),
                HarmonicToneSpec(startOffset: 0.11, duration: 0.26, fundamentalHz: 1046.50, partials: glassyPartials, attackSeconds: 0.010, decayRate: 10.0, gain: 0.28)
            ]
        case .error:
            return [
                HarmonicToneSpec(startOffset: 0.0, duration: 0.17, fundamentalHz: 311.13, partials: warmPartials, attackSeconds: 0.010, decayRate: 12.0, gain: 0.28),
                HarmonicToneSpec(startOffset: 0.095, duration: 0.24, fundamentalHz: 233.08, partials: warmPartials, attackSeconds: 0.012, decayRate: 10.0, gain: 0.30)
            ]
        }
    }

    private nonisolated static func isRunningUnderTests() -> Bool {
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            return true
        }
        return NSClassFromString("XCTestCase") != nil
    }
}
