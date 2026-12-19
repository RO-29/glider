import AppKit
import Carbon
import CoreGraphics
import Foundation

public enum ShortcutPressKind: Sendable, Equatable {
    case tap
    case hold
}

/// Event tap + Carbon global hotkeys distinguishing synthetic agent input from real human takeover, with Push-to-Talk hold support.
public final class HardwareGuard: @unchecked Sendable {
    public static let shared = HardwareGuard()
    public static let syntheticTag: Int64 = 0x474C_4452_5359_4E43

    private struct State {
        var isAgentActing = false
        var isConfirming = false
        var isPassiveWait = false
        var executionMode: ExecutionMode = .background
        var pointerTolerance: PointerTolerance = .standard
        var actingTargetPID: pid_t = 0
        var nextToken: UInt64 = 0
        var activeTokens: Set<UInt64> = []
        var stopEpoch: UInt64 = 0
        var lastSyntheticTime: CFAbsoluteTime = 0
        var lastSyntheticPoint: CGPoint = .zero
        var hasSyntheticPoint = false
        var referenceCursorPoint: CGPoint? = nil
        var lastEscapeTime: CFAbsoluteTime = 0
        var lastHardwareStopTime: CFAbsoluteTime = 0
        var physicalMoveAccumulated: CGFloat = 0
        var lastPhysicalMoveTime: CFAbsoluteTime = 0
        var takeoverFlag = false
        var stopFlag = false
        var humanPauseLatched = false
        var pauseReason: String = ""
        var running = false
        var tap: CFMachPort?
        var runLoop: CFRunLoop?
        var protectedFrames: [String: CGRect] = [:]
        var hotKeyWarning: String?
        var commandBarHotKeyOK = false
        var voiceHotKeyOK = false

        // Primary shortcut supports tap-to-type (< 0.35 s) and hold-to-talk (>= 0.35 s).
        var pttKeyCode: UInt32 = 49
        var pttModifiers: UInt32 = UInt32(controlKey)
        var pttActive = false
        var pttHoldDispatched = false
        var pttDownTime: CFAbsoluteTime = 0
        var pttPressGeneration: UInt64 = 0

        var onHumanTakeover: (@Sendable (String) -> Void)?
        var onEmergencyStop: (@Sendable (String) -> Void)?
        var onClearAnnotations: (@Sendable () -> Void)?
        var onToggleCommandBar: (@Sendable () -> Void)?
        var onToggleVoice: (@Sendable () -> Void)?
        var onPrimaryShortcutTap: (@Sendable () -> Void)?
        var onPushToTalkDown: (@Sendable () -> Void)?
        var onPushToTalkUp: (@Sendable () -> Void)?
        var onHumanClick: (@Sendable (CGPoint) -> Void)?
    }

    private let lock = NSLock()
    private var state = State()
    private let ownPID = Int64(ProcessInfo.processInfo.processIdentifier)

    private var hotKeyHandlerRef: EventHandlerRef?
    private var commandBarHotKeyRef: EventHotKeyRef?
    private var voiceHotKeyRef: EventHotKeyRef?
    private static let hotKeySignature: OSType = 0x474C_4452 // 'GLDR'

    public var onHumanTakeover: (@Sendable (String) -> Void)? {
        get { lock.withLock { state.onHumanTakeover } }
        set { lock.withLock { state.onHumanTakeover = newValue } }
    }

    public var onEmergencyStop: (@Sendable (String) -> Void)? {
        get { lock.withLock { state.onEmergencyStop } }
        set { lock.withLock { state.onEmergencyStop = newValue } }
    }

    public var onClearAnnotations: (@Sendable () -> Void)? {
        get { lock.withLock { state.onClearAnnotations } }
        set { lock.withLock { state.onClearAnnotations = newValue } }
    }

    public var onToggleCommandBar: (@Sendable () -> Void)? {
        get { lock.withLock { state.onToggleCommandBar } }
        set { lock.withLock { state.onToggleCommandBar = newValue } }
    }

    public var onToggleVoice: (@Sendable () -> Void)? {
        get { lock.withLock { state.onToggleVoice } }
        set { lock.withLock { state.onToggleVoice = newValue } }
    }

    public var onPrimaryShortcutTap: (@Sendable () -> Void)? {
        get { lock.withLock { state.onPrimaryShortcutTap } }
        set { lock.withLock { state.onPrimaryShortcutTap = newValue } }
    }

    public var onPushToTalkDown: (@Sendable () -> Void)? {
        get { lock.withLock { state.onPushToTalkDown } }
        set { lock.withLock { state.onPushToTalkDown = newValue } }
    }

    public var onPushToTalkUp: (@Sendable () -> Void)? {
        get { lock.withLock { state.onPushToTalkUp } }
        set { lock.withLock { state.onPushToTalkUp = newValue } }
    }

    public static func classifyShortcutPress(holdDuration: Double, threshold: Double = 0.35) -> ShortcutPressKind {
        holdDuration >= threshold ? .hold : .tap
    }

    public var onHumanClick: (@Sendable (CGPoint) -> Void)? {
        get { lock.withLock { state.onHumanClick } }
        set { lock.withLock { state.onHumanClick = newValue } }
    }

    private init() {}

    /// Default Push-to-Talk shortcut avoids Ctrl+Space conflict when macOS has multiple keyboard input sources enabled.
    public static func defaultPushToTalkShortcut() -> (keyCode: UInt32, carbonModifiers: UInt32) {
        let filter = [kTISPropertyInputSourceCategory as String: kTISCategoryKeyboardInputSource as String,
                      kTISPropertyInputSourceIsEnabled as String: true] as CFDictionary
        if let list = TISCreateInputSourceList(filter, false)?.takeRetainedValue() as? [TISInputSource],
           list.count > 1 {
            return (UInt32(kVK_Space), UInt32(controlKey | shiftKey))
        }
        return (UInt32(kVK_Space), UInt32(controlKey))
    }

    public func configurePushToTalk(keyCode: UInt32, carbonModifiers: UInt32) {
        lock.withLock {
            state.pttKeyCode = keyCode
            state.pttModifiers = carbonModifiers
        }
    }

    public var activeTalkShortcutLabel: String {
        let (kc, mods) = lock.withLock { (state.pttKeyCode, state.pttModifiers) }
        var parts: [String] = []
        if (mods & UInt32(controlKey)) != 0 { parts.append("Ctrl") }
        if (mods & UInt32(optionKey)) != 0 { parts.append("Opt") }
        if (mods & UInt32(shiftKey)) != 0 { parts.append("Shift") }
        if (mods & UInt32(cmdKey)) != 0 { parts.append("Cmd") }
        parts.append(ShortcutRecorderView.keyLabel(for: kc))
        return parts.joined(separator: "+")
    }

    public func setExecutionMode(_ mode: ExecutionMode) {
        lock.withLock { state.executionMode = mode }
    }

    public func setPointerTolerance(_ tolerance: PointerTolerance) {
        lock.withLock { state.pointerTolerance = tolerance }
    }

    public func setActingTargetPID(_ pid: pid_t) {
        lock.withLock { state.actingTargetPID = pid }
    }

    public var isTapActive: Bool {
        let tap: CFMachPort? = lock.withLock { state.running ? state.tap : nil }
        guard let tap else { return false }
        return CGEvent.tapIsEnabled(tap: tap)
    }

    public var currentStopEpoch: UInt64 {
        lock.withLock { state.stopEpoch }
    }

    public var isAgentActing: Bool {
        lock.withLock { state.isAgentActing }
    }

    public func setPassiveWaitActive(_ active: Bool) {
        let livePt = active ? nil : CGEvent(source: nil)?.location
        lock.withLock {
            state.isPassiveWait = active
            state.physicalMoveAccumulated = 0
            state.lastPhysicalMoveTime = 0
            if !active, let livePt {
                state.referenceCursorPoint = livePt
                if state.hasSyntheticPoint {
                    state.lastSyntheticPoint = livePt
                }
            }
        }
    }

    public var isHumanPauseLatched: Bool {
        lock.withLock { state.humanPauseLatched }
    }

    public var humanPauseReason: String {
        lock.withLock { state.pauseReason.isEmpty ? "User paused Glider" : state.pauseReason }
    }

    public func clearHumanPauseLatch() {
        lock.withLock {
            state.humanPauseLatched = false
            state.pauseReason = ""
            state.takeoverFlag = false
            state.stopFlag = false
            state.physicalMoveAccumulated = 0
            state.lastPhysicalMoveTime = 0
        }
    }

    public var hotKeyWarning: String? {
        lock.withLock { state.hotKeyWarning }
    }

    public var commandBarHotKeyRegistered: Bool {
        lock.withLock { state.commandBarHotKeyOK }
    }

    public var voiceHotKeyRegistered: Bool {
        lock.withLock { state.voiceHotKeyOK }
    }

    public func setConfirming(_ active: Bool) {
        lock.withLock {
            state.isConfirming = active
            if !active {
                state.physicalMoveAccumulated = 0
                state.lastPhysicalMoveTime = 0
            }
        }
    }

    public func setProtectedOverlayFrame(_ cgFrame: CGRect?, id: String) {
        lock.withLock {
            if let cgFrame, cgFrame.width > 0, cgFrame.height > 0 {
                state.protectedFrames[id] = cgFrame
            } else {
                state.protectedFrames.removeValue(forKey: id)
            }
        }
    }

    public func isPointInProtectedOverlay(_ point: CGPoint) -> Bool {
        lock.withLock {
            state.protectedFrames.values.contains { $0.contains(point) }
        }
    }

    public func beginAgentActing() -> UInt64 {
        let initialCursor = CGEvent(source: nil)?.location
        let now = CFAbsoluteTimeGetCurrent()
        return lock.withLock {
            state.nextToken &+= 1
            let token = state.nextToken
            state.activeTokens.insert(token)
            state.isAgentActing = true
            state.isConfirming = false
            state.isPassiveWait = false
            if !state.humanPauseLatched {
                state.takeoverFlag = false
                state.stopFlag = false
            }
            state.hasSyntheticPoint = false
            state.referenceCursorPoint = initialCursor
            state.lastSyntheticTime = now
            state.physicalMoveAccumulated = 0
            state.lastPhysicalMoveTime = 0
            return token
        }
    }

    public func endAgentActing(token: UInt64) {
        lock.withLock {
            state.activeTokens.remove(token)
            if state.activeTokens.isEmpty {
                state.isAgentActing = false
                state.isConfirming = false
                state.isPassiveWait = false
                state.actingTargetPID = 0
            }
        }
    }

    public func recordSyntheticAction(at point: CGPoint?) {
        lock.withLock {
            let now = CFAbsoluteTimeGetCurrent()
            state.lastSyntheticTime = now
            if let point {
                state.lastSyntheticPoint = point
                state.referenceCursorPoint = point
                state.hasSyntheticPoint = true
            }
            if (now - state.lastPhysicalMoveTime) > 0.12 {
                state.physicalMoveAccumulated = 0
            }
        }
    }

    public func markStopped(latchHumanPause: Bool = false, reason: String = "") {
        lock.withLock {
            state.stopEpoch &+= 1
            state.stopFlag = true
            state.activeTokens.removeAll()
            state.isAgentActing = false
            state.isConfirming = false
            state.isPassiveWait = false
            if latchHumanPause {
                state.humanPauseLatched = true
                if !reason.isEmpty { state.pauseReason = reason }
            }
        }
    }

    public func requestStop(reason: String = "Stopped", latchHumanPause: Bool = false) {
        markStopped(latchHumanPause: latchHumanPause, reason: reason)
    }

    public var isTakeoverTriggered: Bool {
        lock.withLock { state.takeoverFlag }
    }

    public var isStopTriggered: Bool {
        lock.withLock { state.stopFlag }
    }

    public func clearFlags() {
        clearHumanPauseLatch()
    }

    public static func shouldTriggerTakeover(
        sinceSyntheticSeconds: Double,
        distance: CGFloat,
        tolerance: PointerTolerance = .standard
    ) -> Bool {
        let minDelay = tolerance == .assistive ? 0.11 : 0.045
        let minDist: CGFloat = tolerance == .assistive ? 54.0 : 20.0
        if sinceSyntheticSeconds < minDelay { return false }
        return distance >= minDist
    }

    @MainActor
    public func installGlobalHotKeys() {
        var warnings: [String] = []
        if hotKeyHandlerRef == nil {
            var eventType = EventTypeSpec(
                eventClass: OSType(kEventClassKeyboard),
                eventKind: UInt32(kEventHotKeyPressed)
            )
            let selfPtr = Unmanaged.passUnretained(self).toOpaque()
            let status = InstallEventHandler(
                GetApplicationEventTarget(),
                { _, eventRef, userData in
                    guard let eventRef, let userData else { return noErr }
                    var hkID = EventHotKeyID()
                    let rc = GetEventParameter(
                        eventRef,
                        EventParamName(kEventParamDirectObject),
                        EventParamType(typeEventHotKeyID),
                        nil,
                        MemoryLayout<EventHotKeyID>.size,
                        nil,
                        &hkID
                    )
                    guard rc == noErr, hkID.signature == HardwareGuard.hotKeySignature else { return noErr }
                    let guardObj = Unmanaged<HardwareGuard>.fromOpaque(userData).takeUnretainedValue()
                    if hkID.id == 1 {
                        guardObj.onToggleCommandBar?()
                    } else if hkID.id == 2 {
                        guardObj.onToggleVoice?()
                    }
                    return noErr
                },
                1,
                &eventType,
                selfPtr,
                &hotKeyHandlerRef
            )
            if status != noErr {
                hotKeyHandlerRef = nil
                lock.withLock { state.hotKeyWarning = "Shortcut handler failed (status \(status))" }
                return
            }
        }

        if commandBarHotKeyRef == nil {
            let id1 = EventHotKeyID(signature: Self.hotKeySignature, id: 1)
            let rc1 = RegisterEventHotKey(UInt32(kVK_ANSI_T), UInt32(controlKey | optionKey), id1, GetApplicationEventTarget(), 0, &commandBarHotKeyRef)
            if rc1 != noErr {
                commandBarHotKeyRef = nil
                warnings.append("Ctrl+Option+T conflict (status \(rc1))")
            }
        }
        if voiceHotKeyRef == nil {
            let id2 = EventHotKeyID(signature: Self.hotKeySignature, id: 2)
            let rc2 = RegisterEventHotKey(UInt32(kVK_ANSI_V), UInt32(controlKey | optionKey), id2, GetApplicationEventTarget(), 0, &voiceHotKeyRef)
            if rc2 != noErr {
                voiceHotKeyRef = nil
                warnings.append("Ctrl+Option+V conflict (status \(rc2))")
            }
        }
        lock.withLock {
            state.commandBarHotKeyOK = (commandBarHotKeyRef != nil)
            state.voiceHotKeyOK = (voiceHotKeyRef != nil)
            state.hotKeyWarning = warnings.isEmpty ? nil : warnings.joined(separator: "; ")
        }
    }

    @MainActor
    public func uninstallGlobalHotKeys() {
        if let ref = commandBarHotKeyRef {
            UnregisterEventHotKey(ref)
            commandBarHotKeyRef = nil
        }
        if let ref = voiceHotKeyRef {
            UnregisterEventHotKey(ref)
            voiceHotKeyRef = nil
        }
        if let handler = hotKeyHandlerRef {
            RemoveEventHandler(handler)
            hotKeyHandlerRef = nil
        }
    }

    public func ensureStarted() {
        if isTapActive { return }
        start()
    }

    public func start() {
        let shouldLaunch = lock.withLock { () -> Bool in
            if state.running { return false }
            state.running = true
            return true
        }
        if !shouldLaunch { return }

        let thread = Thread { [weak self] in
            self?.runLoopEntry()
        }
        thread.name = "dev.rohit.Glider.hwguard"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    public func stop() {
        let (tap, loop): (CFMachPort?, CFRunLoop?) = lock.withLock {
            state.running = false
            let t = state.tap
            let l = state.runLoop
            state.tap = nil
            state.runLoop = nil
            return (t, l)
        }
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let loop {
            CFRunLoopStop(loop)
        }
    }

    private func runLoopEntry() {
        let events: [CGEventType] = [
            .mouseMoved, .leftMouseDown, .rightMouseDown, .otherMouseDown,
            .leftMouseDragged, .rightMouseDragged, .scrollWheel,
            .keyDown, .keyUp, .flagsChanged
        ]
        var mask: CGEventMask = 0
        for ev in events {
            mask |= (1 << ev.rawValue)
        }

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: { _, type, event, userInfo in
                guard let userInfo else { return Unmanaged.passUnretained(event) }
                let guardObj = Unmanaged<HardwareGuard>.fromOpaque(userInfo).takeUnretainedValue()
                guardObj.handle(type: type, event: event)
                return Unmanaged.passUnretained(event)
            },
            userInfo: selfPtr
        ) else {
            lock.withLock {
                state.running = false
                state.tap = nil
                state.runLoop = nil
            }
            return
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        let loop = CFRunLoopGetCurrent()
        CFRunLoopAddSource(loop, source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        lock.withLock {
            state.tap = tap
            state.runLoop = loop
        }

        CFRunLoopRun()

        lock.withLock {
            state.running = false
            state.tap = nil
            state.runLoop = nil
        }
    }

    private static func matchesCarbonModifiers(_ flags: CGEventFlags, carbonMask: UInt32) -> Bool {
        let wantCtrl = (carbonMask & UInt32(controlKey)) != 0
        let wantOpt = (carbonMask & UInt32(optionKey)) != 0
        let wantShift = (carbonMask & UInt32(shiftKey)) != 0
        let wantCmd = (carbonMask & UInt32(cmdKey)) != 0
        return flags.contains(.maskControl) == wantCtrl
            && flags.contains(.maskAlternate) == wantOpt
            && flags.contains(.maskShift) == wantShift
            && flags.contains(.maskCommand) == wantCmd
    }

    private func handle(type: CGEventType, event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = lock.withLock({ state.tap }) {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return
        }

        let userData = event.getIntegerValueField(.eventSourceUserData)
        let srcPID = event.getIntegerValueField(.eventSourceUnixProcessID)
        if userData == Self.syntheticTag || srcPID == ownPID {
            return
        }

        let now = CFAbsoluteTimeGetCurrent()

        if type == .keyUp || type == .flagsChanged {
            let keyCode = UInt32(event.getIntegerValueField(.keyboardEventKeycode))
            let flags = event.flags
            let releaseAction: (triggered: Bool, wasHold: Bool, elapsed: Double) = lock.withLock {
                guard state.pttActive else { return (false, false, 0) }
                let matchesRelease = (type == .keyUp && keyCode == state.pttKeyCode)
                    || (type == .flagsChanged && !Self.matchesCarbonModifiers(flags, carbonMask: state.pttModifiers))
                guard matchesRelease else { return (false, false, 0) }
                let wasHold = state.pttHoldDispatched
                let elapsed = max(0, now - state.pttDownTime)
                state.pttActive = false
                state.pttHoldDispatched = false
                state.pttPressGeneration &+= 1
                return (true, wasHold, elapsed)
            }
            if releaseAction.triggered {
                if releaseAction.wasHold {
                    onPushToTalkUp?()
                } else if Self.classifyShortcutPress(holdDuration: releaseAction.elapsed) == .tap {
                    onPrimaryShortcutTap?()
                }
            }
            return
        }

        if type == .keyDown {
            let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
            let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
            let flags = event.flags

            // Primary shortcut: tap (< 0.35 s) opens text pill; hold (>= 0.35 s) starts Push-to-Talk.
            if !isRepeat {
                let pressGen: UInt64? = lock.withLock {
                    guard UInt32(keyCode) == state.pttKeyCode,
                          Self.matchesCarbonModifiers(flags, carbonMask: state.pttModifiers),
                          !state.pttActive else {
                        return nil
                    }
                    state.pttActive = true
                    state.pttHoldDispatched = false
                    state.pttDownTime = now
                    state.pttPressGeneration &+= 1
                    return state.pttPressGeneration
                }
                if let gen = pressGen {
                    DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + 0.35) { [weak self] in
                        guard let self else { return }
                        let cb: (@Sendable () -> Void)? = self.lock.withLock {
                            guard self.state.pttActive,
                                  self.state.pttPressGeneration == gen,
                                  !self.state.pttHoldDispatched else {
                                return nil
                            }
                            self.state.pttHoldDispatched = true
                            return self.state.onPushToTalkDown
                        }
                        cb?()
                    }
                    return
                }
            }

            // Escape (53): Option+Esc or Esc x2 within 1.0s stops everything immediately; single Esc clears drawings.
            if keyCode == 53 && !isRepeat {
                if flags.contains(.maskAlternate) {
                    triggerStopFromHardware("Option + Esc pressed", now: now)
                    return
                }
                let escAction: (doubleEsc: Bool, acting: Bool) = lock.withLock {
                    let hit = (now - state.lastEscapeTime) <= 1.0
                    state.lastEscapeTime = hit ? 0 : now
                    return (hit, state.isAgentActing)
                }
                if escAction.doubleEsc {
                    triggerStopFromHardware("Esc pressed twice", now: now)
                    return
                }
                if !escAction.acting {
                    onClearAnnotations?()
                }
            }

            if classifyPhysicalEvent(type: .keyDown, point: .zero, now: now, latchPause: true) {
                onHumanTakeover?("You typed on the keyboard")
            }
            return
        }

        let pt = event.location
        let inProtected = isPointInProtectedOverlay(pt)
        if type == .leftMouseDown && !inProtected {
            onHumanClick?(pt)
        }

        if classifyPhysicalEvent(type: type, point: pt, now: now, latchPause: true) {
            onHumanTakeover?("You took control")
        }
    }

    internal func classifyPhysicalEvent(
        type: CGEventType,
        point pt: CGPoint,
        now: CFAbsoluteTime,
        latchPause: Bool = false
    ) -> Bool {
        let inProtected = isPointInProtectedOverlay(pt)
        let shouldCancelConfirm: Bool = lock.withLock {
            guard state.isAgentActing else { return false }

            // Guide mode never steals the pointer or pauses when the user clicks along.
            if state.executionMode == .guide {
                return false
            }

            // Background mode ignores human activity in other apps while working in the target app.
            if state.executionMode == .background && state.actingTargetPID > 0 {
                if let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier,
                   frontPID != state.actingTargetPID {
                    return false
                }
            }

            let markTakeover = { (reason: String) in
                self.state.stopEpoch &+= 1
                self.state.takeoverFlag = true
                self.state.activeTokens.removeAll()
                self.state.isAgentActing = false
                self.state.isConfirming = false
                self.state.isPassiveWait = false
                if latchPause {
                    self.state.humanPauseLatched = true
                    self.state.pauseReason = reason
                }
            }

            if state.isConfirming {
                if type == .mouseMoved { return false }
                if inProtected && (type == .leftMouseDown || type == .rightMouseDown || type == .otherMouseDown || type == .scrollWheel) {
                    return false
                }
                markTakeover("Human input cancelled confirmation")
                return true
            }
            if type == .keyDown {
                markTakeover("You typed on the keyboard")
                return true
            }
            if inProtected { return false }
            if type == .leftMouseDown || type == .rightMouseDown || type == .otherMouseDown || type == .scrollWheel {
                markTakeover("You clicked or scrolled")
                return true
            }
            if state.isPassiveWait && type == .mouseMoved {
                return false
            }
            let anchor: CGPoint
            if state.hasSyntheticPoint {
                anchor = state.lastSyntheticPoint
            } else if let ref = state.referenceCursorPoint {
                anchor = ref
            } else {
                state.referenceCursorPoint = pt
                return false
            }
            let dt = now - state.lastSyntheticTime
            let dist = hypot(pt.x - anchor.x, pt.y - anchor.y)
            let tolerance = state.pointerTolerance
            if Self.shouldTriggerTakeover(sinceSyntheticSeconds: dt, distance: dist, tolerance: tolerance) {
                markTakeover("You moved the mouse")
                return true
            }
            let driftSampleFloor: CGFloat = tolerance == .assistive ? 8.0 : 3.0
            let driftLimit: CGFloat = tolerance == .assistive ? 72.0 : 30.0
            if dist >= driftSampleFloor {
                if (now - state.lastPhysicalMoveTime) > 0.30 {
                    state.physicalMoveAccumulated = 0
                }
                state.lastPhysicalMoveTime = now
                state.physicalMoveAccumulated += min(dist, 12.0)
                if !state.hasSyntheticPoint {
                    state.referenceCursorPoint = pt
                }
                if state.physicalMoveAccumulated >= driftLimit {
                    markTakeover("You moved the mouse")
                    return true
                }
            }
            return false
        }
        if shouldCancelConfirm {
            Task { @MainActor in
                SafetyGate.shared.resolveInteractiveApproval(approved: false, rememberForSession: false, bypassDebounce: true)
            }
        }
        return shouldCancelConfirm
    }

    internal func simulateTakeoverForTesting(latchPause: Bool = false) {
        lock.withLock {
            state.stopEpoch &+= 1
            state.takeoverFlag = true
            state.activeTokens.removeAll()
            state.isAgentActing = false
            if latchPause {
                state.humanPauseLatched = true
                state.pauseReason = "Simulated human takeover"
            }
        }
    }

    internal func triggerHardwareStopForTesting(_ reason: String = "Esc pressed twice") {
        triggerStopFromHardware(reason, now: CFAbsoluteTimeGetCurrent())
    }

    private func triggerStopFromHardware(_ reason: String, now: CFAbsoluteTime) {
        let callback: (@Sendable (String) -> Void)? = lock.withLock {
            state.stopEpoch &+= 1
            state.stopFlag = true
            state.humanPauseLatched = true
            state.pauseReason = reason
            state.activeTokens.removeAll()
            state.isAgentActing = false
            state.isConfirming = false
            if (now - state.lastHardwareStopTime) < 0.35 {
                return nil
            }
            state.lastHardwareStopTime = now
            return state.onEmergencyStop
        }
        callback?(reason)
    }
}
