import Accelerate
import AppKit
import AudioToolbox
import AVFoundation
import CoreAudio
import Foundation

public enum OutputRouteKind: String, Sendable, Equatable {
    case builtInSpeaker
    case headphones
    case bluetoothAudio
    case externalOutput
    case unknown

    public var canBleedIntoMic: Bool {
        switch self {
        case .builtInSpeaker, .externalOutput, .unknown:
            return true
        case .headphones, .bluetoothAudio:
            return false
        }
    }
}

public struct ActiveAudioSnapshot: Sendable, Equatable {
    public let outputRoute: OutputRouteKind
    public let activeCallApps: [String]
    public let activeSpeakerApps: [String]

    public init(outputRoute: OutputRouteKind, activeCallApps: [String], activeSpeakerApps: [String]) {
        self.outputRoute = outputRoute
        self.activeCallApps = activeCallApps
        self.activeSpeakerApps = activeSpeakerApps
    }

    public var hasActiveCall: Bool { !activeCallApps.isEmpty }
    public var hasActiveSpeakerPlayback: Bool { outputRoute.canBleedIntoMic && !activeSpeakerApps.isEmpty }
    public var primaryCallAppName: String? { activeCallApps.first }
}

/// Zero-permission CoreAudio monitor that detects Mac speaker output and active call apps.
public final class SystemAudioMonitor: @unchecked Sendable {
    public static let shared = SystemAudioMonitor()

    private let lock = NSLock()
    private var cachedSnapshot: ActiveAudioSnapshot?
    private var cachedAt: Double = 0

    private static let ignoredSystemBundlePrefixes: [String] = [
        "com.apple.corespeech",
        "com.apple.siri",
        "com.apple.controlcenter",
        "com.apple.windowserver",
        "com.apple.loginwindow",
        "com.apple.systemuiserver",
        "com.apple.accessibility",
        "dev.rohit.glider"
    ]

    private init() {}

    public func snapshot(maxAgeSeconds: Double = 0.4) -> ActiveAudioSnapshot {
        let now = ProcessInfo.processInfo.systemUptime
        if let existing = lock.withLock({ (now - cachedAt) <= maxAgeSeconds ? cachedSnapshot : nil }) {
            return existing
        }
        let fresh = Self.queryLiveSnapshot(excludingPID: getpid())
        lock.withLock {
            cachedSnapshot = fresh
            cachedAt = now
        }
        return fresh
    }

    public static func defaultOutputRoute() -> OutputRouteKind {
        var devID = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &devID) == noErr,
              devID != kAudioObjectUnknown else {
            return .unknown
        }

        var transport: UInt32 = 0
        var tSize = UInt32(MemoryLayout<UInt32>.size)
        var tAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(devID, &tAddr, 0, nil, &tSize, &transport) == noErr else {
            return .unknown
        }

        if transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE {
            return .bluetoothAudio
        }
        if transport == kAudioDeviceTransportTypeBuiltIn {
            var source: UInt32 = 0
            var sSize = UInt32(MemoryLayout<UInt32>.size)
            var sAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDataSource,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            if AudioObjectGetPropertyData(devID, &sAddr, 0, nil, &sSize, &source) == noErr {
                // 'hdpn' = wired headphones, 'ispk' = internal Mac speaker.
                if source == 0x6864706E { return .headphones }
                if source == 0x6973706B { return .builtInSpeaker }
            }
            return .builtInSpeaker
        }
        return .externalOutput
    }

    public static func processObjectIDs(forPID targetPID: pid_t) -> [AudioObjectID] {
        guard targetPID > 0 else { return [] }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var byteSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &byteSize) == noErr,
              byteSize >= UInt32(MemoryLayout<AudioObjectID>.size) else {
            return []
        }
        let count = Int(byteSize) / MemoryLayout<AudioObjectID>.size
        var objects = [AudioObjectID](repeating: AudioObjectID(kAudioObjectUnknown), count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &byteSize, &objects) == noErr else {
            return []
        }
        return objects.filter { $0 != kAudioObjectUnknown && readPID($0) == targetPID }
    }

    public static func excludedProcessObjectIDsForOwnProcess() -> [AudioObjectID] {
        processObjectIDs(forPID: ProcessInfo.processInfo.processIdentifier)
    }

    public static func queryLiveSnapshot(excludingPID: pid_t) -> ActiveAudioSnapshot {
        let route = defaultOutputRoute()
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var byteSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &byteSize) == noErr,
              byteSize >= UInt32(MemoryLayout<AudioObjectID>.size) else {
            return ActiveAudioSnapshot(outputRoute: route, activeCallApps: [], activeSpeakerApps: [])
        }
        let count = Int(byteSize) / MemoryLayout<AudioObjectID>.size
        var objects = [AudioObjectID](repeating: AudioObjectID(kAudioObjectUnknown), count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &byteSize, &objects) == noErr else {
            return ActiveAudioSnapshot(outputRoute: route, activeCallApps: [], activeSpeakerApps: [])
        }

        var callApps: [String] = []
        var speakerApps: [String] = []
        var seenCalls: Set<String> = []
        var seenSpeakers: Set<String> = []

        for obj in objects where obj != kAudioObjectUnknown {
            let pid = readPID(obj)
            if pid <= 0 || pid == excludingPID { continue }

            let runIn = readUInt32(obj, selector: kAudioProcessPropertyIsRunningInput) != 0
            let runOut = readUInt32(obj, selector: kAudioProcessPropertyIsRunningOutput) != 0
            if !runIn && !runOut { continue }

            let bundleID = (readCFString(obj, selector: kAudioProcessPropertyBundleID) ?? "").lowercased()
            if ignoredSystemBundlePrefixes.contains(where: { bundleID.hasPrefix($0) }) {
                continue
            }

            let displayName = friendlyAppName(pid: pid, bundleID: bundleID)
            if runIn && seenCalls.insert(displayName).inserted {
                callApps.append(displayName)
            }
            if runOut && seenSpeakers.insert(displayName).inserted {
                speakerApps.append(displayName)
            }
        }

        return ActiveAudioSnapshot(
            outputRoute: route,
            activeCallApps: callApps,
            activeSpeakerApps: speakerApps
        )
    }

    private static func friendlyAppName(pid: pid_t, bundleID: String) -> String {
        if let app = NSRunningApplication(processIdentifier: pid),
           let name = app.localizedName,
           !name.isEmpty {
            return name
        }
        if bundleID.contains("zoom") { return "Zoom" }
        if bundleID.contains("slack") { return "Slack" }
        if bundleID.contains("teams") { return "Microsoft Teams" }
        if bundleID.contains("facetime") { return "FaceTime" }
        if bundleID.contains("chrome") { return "Chrome" }
        if bundleID.contains("webkit") || bundleID.contains("safari") { return "Safari" }
        if !bundleID.isEmpty {
            return bundleID.split(separator: ".").last.map(String.init) ?? bundleID
        }
        return "App(\(pid))"
    }

    private static func readPID(_ obj: AudioObjectID) -> pid_t {
        var pid: pid_t = 0
        var size = UInt32(MemoryLayout<pid_t>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyPID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, &pid) == noErr else { return 0 }
        return pid
    }

    private static func readUInt32(_ obj: AudioObjectID, selector: AudioObjectPropertySelector) -> UInt32 {
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, &value) == noErr else { return 0 }
        return value
    }

    private static func readCFString(_ obj: AudioObjectID, selector: AudioObjectPropertySelector) -> String? {
        var raw: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, &raw) == noErr,
              let str = raw?.takeRetainedValue() else {
            return nil
        }
        return str as String
    }
}

public struct SpeakerWindowSnapshot: Sendable, Equatable {
    public let isLive: Bool
    public let maxRMS: Double
    public let latestRMS: Double
    public let waveform4k: [Float]

    public init(isLive: Bool, maxRMS: Double, latestRMS: Double, waveform4k: [Float]) {
        self.isLive = isLive
        self.maxRMS = maxRMS
        self.latestRMS = latestRMS
        self.waveform4k = waveform4k
    }

    public static let unavailable = SpeakerWindowSnapshot(isLive: false, maxRMS: 0, latestRMS: 0, waveform4k: [])
}

/// Pure-Swift vDSP echo detector and acoustic gate that suppresses Mac speaker playback in mic buffers.
public final class SpeakerBleedGate: @unchecked Sendable {
    public struct Decision: Sendable, Equatable {
        public let shouldSuppress: Bool
        public let correlation: Double
        public let energyRatio: Double
        public let speakerRMS: Double
        public let micRMS: Double

        public init(shouldSuppress: Bool, correlation: Double, energyRatio: Double, speakerRMS: Double, micRMS: Double) {
            self.shouldSuppress = shouldSuppress
            self.correlation = correlation
            self.energyRatio = energyRatio
            self.speakerRMS = speakerRMS
            self.micRMS = micRMS
        }
    }

    public static let sampleRate4k: Double = 4000.0
    public static let speakerActiveThreshold: Double = 0.010
    public static let reverbHangoverSeconds: Double = 0.22
    public static let correlationSuppressThreshold: Double = 0.28
    public static let bargeInRatioThreshold: Double = 1.35
    public static let bargeInMinMicRMS: Double = 0.018
    public static let hangoverMinMicRMS: Double = 0.016

    private let lock = NSLock()
    private var hangoverUntil: Double = 0
    private var suppressedStreakFrames: Int = 0

    public init() {}

    public func reset() {
        lock.withLock {
            hangoverUntil = 0
            suppressedStreakFrames = 0
        }
    }

    public var currentSuppressedStreak: Int {
        lock.withLock { suppressedStreakFrames }
    }

    public func evaluate(
        micSamples4k: [Float],
        micRMS: Double,
        speaker: SpeakerWindowSnapshot,
        now: Double
    ) -> Decision {
        guard speaker.isLive else {
            lock.withLock { suppressedStreakFrames = 0 }
            return Decision(shouldSuppress: false, correlation: 0, energyRatio: 0, speakerRMS: 0, micRMS: micRMS)
        }

        let speakerActive = speaker.maxRMS >= Self.speakerActiveThreshold
        let inHangover: Bool = lock.withLock {
            if speakerActive {
                hangoverUntil = max(hangoverUntil, now + Self.reverbHangoverSeconds)
                return true
            }
            return now < hangoverUntil
        }

        guard inHangover else {
            lock.withLock { suppressedStreakFrames = 0 }
            return Decision(shouldSuppress: false, correlation: 0, energyRatio: 0, speakerRMS: speaker.maxRMS, micRMS: micRMS)
        }

        let corr = Self.maxNormalizedCrossCorrelation(mic: micSamples4k, reference: speaker.waveform4k)
        let denom = max(speaker.maxRMS, Self.speakerActiveThreshold)
        let ratio = micRMS / denom

        let suppress: Bool
        if corr >= Self.correlationSuppressThreshold {
            suppress = true
        } else if speakerActive && (ratio <= Self.bargeInRatioThreshold || micRMS < Self.bargeInMinMicRMS) {
            suppress = true
        } else if !speakerActive && micRMS < Self.hangoverMinMicRMS {
            suppress = true
        } else {
            suppress = false
        }

        lock.withLock {
            suppressedStreakFrames = suppress ? (suppressedStreakFrames + 1) : 0
        }
        return Decision(
            shouldSuppress: suppress,
            correlation: corr,
            energyRatio: ratio,
            speakerRMS: speaker.maxRMS,
            micRMS: micRMS
        )
    }

    public static func downsampleTo4k(_ buffer: AVAudioPCMBuffer) -> [Float] {
        guard let channels = buffer.floatChannelData else { return [] }
        let frameCount = Int(buffer.frameLength)
        guard frameCount > 0 else { return [] }
        let sampleRate = max(1.0, buffer.format.sampleRate)
        let step = max(1, Int((sampleRate / sampleRate4k).rounded()))
        let outCount = max(1, frameCount / step)
        let chCount = max(1, Int(buffer.format.channelCount))
        var out = [Float](repeating: 0, count: outCount)
        let invStep = 1.0 / Float(step)
        let invCh = 1.0 / Float(chCount)
        for i in 0..<outCount {
            let base = i * step
            var acc: Float = 0
            for s in 0..<step where (base + s) < frameCount {
                var sampleSum: Float = 0
                for c in 0..<chCount {
                    sampleSum += channels[c][base + s]
                }
                acc += sampleSum * invCh
            }
            out[i] = acc * invStep
        }
        return out
    }

    public static func silenceBuffer(_ buffer: AVAudioPCMBuffer) {
        guard let channels = buffer.floatChannelData else { return }
        let frameCount = Int(buffer.frameLength)
        guard frameCount > 0 else { return }
        let chCount = max(1, Int(buffer.format.channelCount))
        for c in 0..<chCount {
            vDSP_vclr(channels[c], 1, vDSP_Length(frameCount))
        }
    }

    public static func rawRMS(_ buffer: AVAudioPCMBuffer) -> Double {
        guard let channels = buffer.floatChannelData else { return 0 }
        let n = Int(buffer.frameLength)
        guard n > 0 else { return 0 }
        var sumSq: Float = 0
        vDSP_svesq(channels[0], 1, &sumSq, vDSP_Length(n))
        return sqrt(Double(sumSq) / Double(n))
    }

    public static func maxNormalizedCrossCorrelation(mic: [Float], reference: [Float]) -> Double {
        let m = mic.count
        let r = reference.count
        guard m >= 16, r >= m else { return 0 }

        var micEnergy: Float = 0
        vDSP_svesq(mic, 1, &micEnergy, vDSP_Length(m))
        guard micEnergy > 1e-7 else { return 0 }

        let maxLag = min(r - m, 480)
        let strideStep = maxLag > 80 ? 2 : 1
        var best: Double = 0

        mic.withUnsafeBufferPointer { micPtr in
            reference.withUnsafeBufferPointer { refPtr in
                guard let mBase = micPtr.baseAddress, let rBase = refPtr.baseAddress else { return }
                var lag = 0
                while lag <= maxLag {
                    let windowPtr = rBase.advanced(by: r - m - lag)
                    var refEnergy: Float = 0
                    vDSP_svesq(windowPtr, 1, &refEnergy, vDSP_Length(m))
                    if refEnergy > 1e-7 {
                        var dot: Float = 0
                        vDSP_dotpr(mBase, 1, windowPtr, 1, &dot, vDSP_Length(m))
                        let norm = Double(abs(dot)) / sqrt(Double(micEnergy) * Double(refEnergy))
                        if norm > best { best = norm }
                    }
                    lag += strideStep
                }
            }
        }
        return min(1.0, best)
    }
}

/// Private unmuted CoreAudio process tap that captures Mac speaker playback as an echo reference without using VPIO.
@available(macOS 14.2, *)
public final class SystemSpeakerReference: @unchecked Sendable {
    private struct Chunk {
        let at: Double
        let rms: Double
        let samples4k: [Float]
    }

    private let controlQueue = DispatchQueue(label: "dev.rohit.Glider.speaker-ref.control")
    private let audioQueue = DispatchQueue(label: "dev.rohit.Glider.speaker-ref.audio", qos: .userInteractive)
    private let lock = NSLock()

    private var chunks: [Chunk] = []
    private var lastReceivedAt: Double = 0
    private var lastFailure: OSStatus = noErr
    private var hasObservedSignal = false
    private var stopped = true

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private var sourceFormat: AVAudioFormat?
    private var outputListener: AudioObjectPropertyListenerBlock?

    public init() {}

    public var isLive: Bool {
        let now = ProcessInfo.processInfo.systemUptime
        return lock.withLock {
            !stopped && lastFailure == noErr && lastReceivedAt > 0 && (now - lastReceivedAt) <= 0.6
        }
    }

    // CoreAudio feeds digital silence when System Audio Recording permission is denied, so require real signal before trusting the tap.
    public var isEffectivelyCapturing: Bool {
        let now = ProcessInfo.processInfo.systemUptime
        return lock.withLock {
            !stopped && lastFailure == noErr && hasObservedSignal && lastReceivedAt > 0 && (now - lastReceivedAt) <= 0.6
        }
    }

    public var lastErrorStatus: OSStatus {
        lock.withLock { lastFailure }
    }

    public func start() {
        controlQueue.async { [self] in
            let alreadyRunning = lock.withLock { !stopped }
            if alreadyRunning { return }
            lock.withLock {
                stopped = false
                lastFailure = noErr
                lastReceivedAt = 0
                hasObservedSignal = false
                chunks.removeAll(keepingCapacity: true)
            }
            installDefaultOutputListener()
            openTapIfSpeakerRoute()
        }
    }

    public func stop() {
        lock.withLock { stopped = true }
        controlQueue.async { [self] in
            removeDefaultOutputListener()
            closeTap()
        }
    }

    public func snapshot(at hostTimeSeconds: Double, windowSeconds: Double = 0.28) -> SpeakerWindowSnapshot {
        let now = ProcessInfo.processInfo.systemUptime
        return lock.withLock {
            guard !stopped, lastFailure == noErr, lastReceivedAt > 0, (now - lastReceivedAt) <= 0.6 else {
                return .unavailable
            }
            let minTime = hostTimeSeconds - windowSeconds
            let maxTime = hostTimeSeconds + 0.04
            var peakRMS: Double = 0
            var latest: Double = 0
            var wave: [Float] = []
            wave.reserveCapacity(800)

            for chunk in chunks where chunk.at >= minTime && chunk.at <= maxTime {
                if chunk.rms > peakRMS { peakRMS = chunk.rms }
                latest = chunk.rms
                if chunk.at >= hostTimeSeconds - 0.18 {
                    wave.append(contentsOf: chunk.samples4k)
                }
            }
            return SpeakerWindowSnapshot(isLive: true, maxRMS: peakRMS, latestRMS: latest, waveform4k: wave)
        }
    }

    private func installDefaultOutputListener() {
        guard outputListener == nil else { return }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self else { return }
            self.controlQueue.async {
                guard !self.lock.withLock({ self.stopped }) else { return }
                self.closeTap()
                self.openTapIfSpeakerRoute()
            }
        }
        outputListener = block
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, controlQueue, block)
    }

    private func removeDefaultOutputListener() {
        guard let block = outputListener else { return }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, controlQueue, block)
        outputListener = nil
    }

    private func openTapIfSpeakerRoute() {
        guard SystemAudioMonitor.defaultOutputRoute().canBleedIntoMic else {
            return
        }

        let excludedObjects = SystemAudioMonitor.excludedProcessObjectIDsForOwnProcess()
        let description = CATapDescription(monoGlobalTapButExcludeProcesses: excludedObjects)
        description.name = "Glider speaker echo reference"
        description.isPrivate = true
        description.muteBehavior = .unmuted

        var newTap = AudioObjectID(kAudioObjectUnknown)
        var status = AudioHardwareCreateProcessTap(description, &newTap)
        guard status == noErr, newTap != kAudioObjectUnknown else {
            recordFailure(status)
            return
        }
        tapID = newTap

        var fmtAddr = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var asbd = AudioStreamBasicDescription()
        var fmtSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        status = AudioObjectGetPropertyData(tapID, &fmtAddr, 0, nil, &fmtSize, &asbd)
        guard status == noErr,
              let fmt = AVAudioFormat(streamDescription: &asbd),
              fmt.sampleRate > 0,
              fmt.channelCount > 0,
              fmt.channelCount <= 32 else {
            closeTap()
            recordFailure(status == noErr ? -2 : status)
            return
        }
        sourceFormat = fmt

        let spec: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Glider speaker reference",
            kAudioAggregateDeviceUIDKey: "dev.rohit.Glider.speaker-ref.\(UUID().uuidString)",
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapUIDKey: description.uuid.uuidString,
                kAudioSubTapDriftCompensationKey: true
            ]],
            kAudioAggregateDeviceTapAutoStartKey: false
        ]
        var newAgg = AudioObjectID(kAudioObjectUnknown)
        status = AudioHardwareCreateAggregateDevice(spec as CFDictionary, &newAgg)
        guard status == noErr, newAgg != kAudioObjectUnknown else {
            closeTap()
            recordFailure(status)
            return
        }
        aggregateID = newAgg

        var newProc: AudioDeviceIOProcID?
        status = AudioDeviceCreateIOProcIDWithBlock(&newProc, aggregateID, audioQueue) { [weak self] _, inInput, inTime, outOutput, _ in
            let outList = UnsafeMutableAudioBufferListPointer(outOutput)
            for buf in outList {
                if let ptr = buf.mData { memset(ptr, 0, Int(buf.mDataByteSize)) }
            }
            self?.receive(inInput, time: inTime.pointee)
        }
        guard status == noErr, let proc = newProc else {
            closeTap()
            recordFailure(status == noErr ? -3 : status)
            return
        }
        ioProcID = proc

        status = AudioDeviceStart(aggregateID, proc)
        guard status == noErr else {
            closeTap()
            recordFailure(status)
            return
        }
    }

    private func closeTap() {
        if aggregateID != kAudioObjectUnknown {
            if let proc = ioProcID {
                AudioDeviceStop(aggregateID, proc)
                AudioDeviceDestroyIOProcID(aggregateID, proc)
            }
            AudioHardwareDestroyAggregateDevice(aggregateID)
        }
        aggregateID = AudioObjectID(kAudioObjectUnknown)
        ioProcID = nil
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
        }
        tapID = AudioObjectID(kAudioObjectUnknown)
        sourceFormat = nil
        lock.withLock {
            chunks.removeAll(keepingCapacity: true)
            lastReceivedAt = 0
        }
    }

    private func recordFailure(_ status: OSStatus) {
        lock.withLock {
            lastFailure = status
            lastReceivedAt = 0
        }
    }

    private func receive(_ input: UnsafePointer<AudioBufferList>, time: AudioTimeStamp) {
        guard let fmt = sourceFormat else { return }
        let at: Double
        if time.mFlags.contains(.hostTimeValid) {
            at = AVAudioTime.seconds(forHostTime: time.mHostTime)
        } else {
            at = ProcessInfo.processInfo.systemUptime
        }

        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        guard let first = buffers.first, let mData = first.mData else { return }
        let bytesPerFrame = max(1, Int(fmt.streamDescription.pointee.mBytesPerFrame))
        let frameCount = Int(first.mDataByteSize) / bytesPerFrame
        guard frameCount > 0, Double(frameCount) <= fmt.sampleRate * 0.5 else { return }

        let isFloat = (fmt.streamDescription.pointee.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isInterleaved = (fmt.streamDescription.pointee.mFormatFlags & kAudioFormatFlagIsNonInterleaved) == 0
        let channelsPerBuf = max(1, Int(first.mNumberChannels))
        let step = max(1, Int((fmt.sampleRate / SpeakerBleedGate.sampleRate4k).rounded()))
        let outCount = max(1, frameCount / step)
        var samples4k = [Float](repeating: 0, count: outCount)
        var sumSq: Double = 0

        if isFloat {
            let fPtr = mData.assumingMemoryBound(to: Float.self)
            let strideCh = isInterleaved ? channelsPerBuf : 1
            for i in 0..<frameCount {
                let sample = fPtr[i * strideCh]
                sumSq += Double(sample) * Double(sample)
            }
            let invStep = 1.0 / Float(step)
            for i in 0..<outCount {
                let base = i * step
                var acc: Float = 0
                for s in 0..<step where (base + s) < frameCount {
                    acc += fPtr[(base + s) * strideCh]
                }
                samples4k[i] = acc * invStep
            }
        } else {
            let iPtr = mData.assumingMemoryBound(to: Int16.self)
            let strideCh = isInterleaved ? channelsPerBuf : 1
            let scale = 1.0 / 32768.0
            for i in 0..<frameCount {
                let sample = Double(iPtr[i * strideCh]) * scale
                sumSq += sample * sample
            }
            let invStep = Float(scale) / Float(step)
            for i in 0..<outCount {
                let base = i * step
                var acc: Float = 0
                for s in 0..<step where (base + s) < frameCount {
                    acc += Float(iPtr[(base + s) * strideCh])
                }
                samples4k[i] = acc * invStep
            }
        }

        let rms = sqrt(sumSq / Double(frameCount))
        let chunk = Chunk(at: at, rms: rms, samples4k: samples4k)
        let now = ProcessInfo.processInfo.systemUptime
        lock.withLock {
            chunks.append(chunk)
            if chunks.count > 90 {
                chunks.removeFirst(chunks.count - 90)
            }
            if rms > 0.00005 {
                hasObservedSignal = true
            }
            lastReceivedAt = now
            lastFailure = noErr
        }
    }
}
