import ApplicationServices
import AppKit
import Carbon
import CoreGraphics
import Foundation

public final class InputDriver: @unchecked Sendable {
    public static let shared = InputDriver()

    private let stateLock = NSLock()
    private var depressedButtons: Set<CGMouseButton> = []
    private var depressedModifiers: Set<CGKeyCode> = []
    private var depressedKeys: Set<CGKeyCode> = []

    private init() {}

    public func currentMouseLocation() -> CGPoint {
        CGEvent(source: nil)?.location ?? .zero
    }

    public func isSecureInputActive() -> Bool {
        IsSecureEventInputEnabled()
    }

    private func isInterrupted() -> Bool {
        HardwareGuard.shared.isTakeoverTriggered || HardwareGuard.shared.isStopTriggered
    }

    @discardableResult
    private func stampAndPost(_ event: CGEvent?, at point: CGPoint? = nil) -> Bool {
        guard AXIsProcessTrusted(), let event else { return false }
        event.setIntegerValueField(.eventSourceUserData, value: HardwareGuard.syntheticTag)
        HardwareGuard.shared.recordSyntheticAction(at: point)
        event.post(tap: .cghidEventTap)
        return true
    }

    public static func glideDurationMs(distance: CGFloat, speed: CursorSpeed) -> Int {
        let cap = speed.maxGlideMs
        if cap <= 0 { return 0 }
        let scaled = Int((Double(distance) / 1100.0) * Double(cap))
        return max(12, min(cap, scaled))
    }

    @discardableResult
    public func glideMouse(to target: CGPoint, speed: CursorSpeed) -> Bool {
        if isInterrupted() { return false }
        let start = currentMouseLocation()
        let dist = hypot(target.x - start.x, target.y - start.y)
        let durationMs = Self.glideDurationMs(distance: dist, speed: speed)

        if durationMs <= 0 || dist < 4 {
            guard moveMouse(to: target) else { return false }
            return !isInterrupted()
        }

        let steps = max(4, min(20, durationMs / 7))
        let stepSleepUs = UInt32((durationMs * 1000) / steps)
        for i in 1...steps {
            if isInterrupted() { return false }
            let t = CGFloat(i) / CGFloat(steps)
            let eased = 1.0 - pow(1.0 - t, 3.0)
            let pt = CGPoint(
                x: start.x + (target.x - start.x) * eased,
                y: start.y + (target.y - start.y) * eased
            )
            guard moveMouse(to: pt, updateOverlay: i == steps || i % 2 == 0) else { return false }
            usleep(stepSleepUs)
        }
        return !isInterrupted()
    }

    @discardableResult
    public func moveMouse(to point: CGPoint, updateOverlay: Bool = true) -> Bool {
        let ev = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left)
        let posted = stampAndPost(ev, at: point)
        if posted && updateOverlay {
            Task { @MainActor in
                RuntimeState.shared.moveOverlayCursor(to: point, clicked: false)
            }
        }
        return posted
    }

    @discardableResult
    public func click(
        at point: CGPoint,
        clickCount: Int = 1,
        rightButton: Bool = false,
        speed: CursorSpeed = .fast,
        actionLabel: String? = nil,
        isBackgroundGhost: Bool = false,
        targetRect: CGRect? = nil,
        verifyBeforeMouseDown: (() -> Bool)? = nil
    ) -> Bool {
        let cursorAction: AgentCursorAction = rightButton
            ? .rightClick(label: actionLabel)
            : (clickCount >= 2 ? .doubleClick(label: actionLabel) : .click(label: actionLabel))
        Task { @MainActor in
            RuntimeState.shared.moveOverlayCursor(
                to: point,
                clicked: false,
                action: cursorAction,
                isBackgroundGhost: isBackgroundGhost,
                targetRect: targetRect
            )
        }
        guard glideMouse(to: point, speed: speed) else { return false }
        if isInterrupted() { return false }
        if let verify = verifyBeforeMouseDown, !verify() {
            return false
        }

        let downType: CGEventType = rightButton ? .rightMouseDown : .leftMouseDown
        let upType: CGEventType = rightButton ? .rightMouseUp : .leftMouseUp
        let button: CGMouseButton = rightButton ? .right : .left

        for c in 1...max(1, clickCount) {
            if isInterrupted() { return false }
            let down = CGEvent(mouseEventSource: nil, mouseType: downType, mouseCursorPosition: point, mouseButton: button)
            down?.setIntegerValueField(.mouseEventClickState, value: Int64(c))
            let up = CGEvent(mouseEventSource: nil, mouseType: upType, mouseCursorPosition: point, mouseButton: button)
            up?.setIntegerValueField(.mouseEventClickState, value: Int64(c))

            stateLock.withLock { _ = depressedButtons.insert(button) }
            guard stampAndPost(down, at: point) else {
                stateLock.withLock { _ = depressedButtons.remove(button) }
                return false
            }
            usleep(14_000)
            let upOK = stampAndPost(up, at: point)
            stateLock.withLock { _ = depressedButtons.remove(button) }
            guard upOK else { return false }
            if c < clickCount { usleep(28_000) }
        }
        Task { @MainActor in
            RuntimeState.shared.moveOverlayCursor(
                to: point,
                clicked: true,
                allowPostClickGrace: true,
                action: cursorAction,
                isBackgroundGhost: isBackgroundGhost,
                targetRect: targetRect
            )
        }
        return !isInterrupted()
    }

    @discardableResult
    public func clickPreservingCursor(
        at point: CGPoint,
        clickCount: Int = 1,
        rightButton: Bool = false,
        actionLabel: String? = nil,
        targetRect: CGRect? = nil,
        verifyBeforeMouseDown: (() -> Bool)? = nil
    ) -> Bool {
        let saved = currentMouseLocation()
        guard click(
            at: point,
            clickCount: clickCount,
            rightButton: rightButton,
            speed: .instant,
            actionLabel: actionLabel,
            isBackgroundGhost: true,
            targetRect: targetRect,
            verifyBeforeMouseDown: verifyBeforeMouseDown
        ) else {
            return false
        }
        usleep(12_000)
        HardwareGuard.shared.recordSyntheticAction(at: saved)
        CGWarpMouseCursorPosition(saved)
        return true
    }

    @discardableResult
    public func drag(
        from start: CGPoint,
        to end: CGPoint,
        speed: CursorSpeed = .fast,
        verifyBeforeMouseDown: (() -> Bool)? = nil
    ) -> Bool {
        guard glideMouse(to: start, speed: speed) else { return false }
        if isInterrupted() { return false }
        if let verify = verifyBeforeMouseDown, !verify() {
            return false
        }

        let down = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: start, mouseButton: .left)
        stateLock.withLock { _ = depressedButtons.insert(.left) }
        guard stampAndPost(down, at: start) else {
            stateLock.withLock { _ = depressedButtons.remove(.left) }
            return false
        }
        Task { @MainActor in
            RuntimeState.shared.moveOverlayCursor(to: start, clicked: false, action: .drag, appendDragTrail: true)
        }
        usleep(25_000)

        let steps = max(8, min(28, max(12, speed.maxGlideMs / 4)))
        for i in 1...steps {
            if isInterrupted() {
                releaseAllModifiersAndButtons(at: currentMouseLocation())
                return false
            }
            let t = CGFloat(i) / CGFloat(steps)
            let pt = CGPoint(
                x: start.x + (end.x - start.x) * t,
                y: start.y + (end.y - start.y) * t
            )
            let dragged = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDragged, mouseCursorPosition: pt, mouseButton: .left)
            guard stampAndPost(dragged, at: pt) else {
                releaseAllModifiersAndButtons(at: pt)
                return false
            }
            if i == steps || i % 2 == 0 {
                Task { @MainActor in
                    RuntimeState.shared.moveOverlayCursor(to: pt, clicked: false, action: .drag, appendDragTrail: true)
                }
            }
            usleep(10_000)
        }

        let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: end, mouseButton: .left)
        let upOK = stampAndPost(up, at: end)
        stateLock.withLock { _ = depressedButtons.remove(.left) }
        guard upOK else { return false }
        Task { @MainActor in
            RuntimeState.shared.moveOverlayCursor(to: end, clicked: true, allowPostClickGrace: true, action: .drag, appendDragTrail: true)
        }
        return !isInterrupted()
    }

    @discardableResult
    public func scroll(deltaY: Int32, deltaX: Int32 = 0, at point: CGPoint? = nil, preserveCursor: Bool = false) -> Bool {
        if isInterrupted() { return false }
        let saved = currentMouseLocation()
        if let point {
            guard moveMouse(to: point) else { return false }
            usleep(10_000)
        }
        let steps = max(1, min(10, abs(Int(deltaY)) + abs(Int(deltaX))))
        let perY = deltaY / Int32(steps)
        let remY = deltaY % Int32(steps)
        let perX = deltaX / Int32(steps)
        let remX = deltaX % Int32(steps)

        var aborted = false
        for i in 0..<steps {
            if isInterrupted() {
                aborted = true
                break
            }
            let sy = perY + (i == 0 ? remY : 0)
            let sx = perX + (i == 0 ? remX : 0)
            let ev = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 2, wheel1: sy, wheel2: sx, wheel3: 0)
            guard stampAndPost(ev, at: point ?? saved) else {
                aborted = true
                break
            }
            usleep(12_000)
        }

        if preserveCursor && point != nil && !aborted {
            HardwareGuard.shared.recordSyntheticAction(at: saved)
            CGWarpMouseCursorPosition(saved)
        }
        return !aborted && !isInterrupted()
    }

    /// Split UTF-16 code units without breaking surrogate pairs for CGEvent unicode injection.
    public static func utf16SafeChunks(_ text: String, maxUnits: Int = 18) -> [[UInt16]] {
        let units = Array(text.utf16)
        guard !units.isEmpty else { return [] }
        var chunks: [[UInt16]] = []
        var idx = 0
        while idx < units.count {
            var end = min(units.count, idx + max(2, maxUnits))
            if end < units.count {
                let last = units[end - 1]
                if last >= 0xD800 && last <= 0xDBFF {
                    end -= 1
                }
            }
            if end <= idx { end = min(units.count, idx + 2) }
            chunks.append(Array(units[idx..<end]))
            idx = end
        }
        return chunks
    }

    @discardableResult
    public func typeText(_ text: String) -> Bool {
        guard !text.isEmpty, !isSecureInputActive(), !isInterrupted() else { return false }
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0

        if text.count >= 80 || text.contains("\n") {
            if frontPID > 0, AccessibilityTree.shared.insertTextAtFocusedElement(text, pid: frontPID) {
                return !isInterrupted()
            }
            if pastePreservingClipboard(text, targetPID: frontPID) { return !isInterrupted() }
        }

        for chunk in Self.utf16SafeChunks(text) {
            if isInterrupted() || isSecureInputActive() { return false }
            let vk: CGKeyCode = (chunk.count == 1 && chunk[0] < 128)
                ? (Self.keyCode(for: String(UnicodeScalar(UInt8(chunk[0]))).lowercased()) ?? 0)
                : 0
            let down = CGEvent(keyboardEventSource: nil, virtualKey: vk, keyDown: true)
            let up = CGEvent(keyboardEventSource: nil, virtualKey: vk, keyDown: false)
            chunk.withUnsafeBufferPointer { buf in
                guard let base = buf.baseAddress else { return }
                down?.keyboardSetUnicodeString(stringLength: buf.count, unicodeString: base)
                up?.keyboardSetUnicodeString(stringLength: buf.count, unicodeString: base)
            }
            guard stampAndPost(down) else { return false }
            usleep(6_000)
            guard stampAndPost(up) else { return false }
            usleep(6_000)
        }
        return !isInterrupted()
    }

    private static func restorePasteboardItems(
        _ savedItems: [[(NSPasteboard.PasteboardType, Data)]],
        onto pb: NSPasteboard
    ) {
        pb.clearContents()
        guard !savedItems.isEmpty else { return }
        let restored: [NSPasteboardItem] = savedItems.compactMap { pairs in
            guard !pairs.isEmpty else { return nil }
            let obj = NSPasteboardItem()
            for (t, d) in pairs { obj.setData(d, forType: t) }
            return obj
        }
        if !restored.isEmpty {
            pb.writeObjects(restored)
        }
    }

    private func pastePreservingClipboard(_ text: String, targetPID: pid_t) -> Bool {
        let pb = NSPasteboard.general
        let savedItems: [[(NSPasteboard.PasteboardType, Data)]] = (pb.pasteboardItems ?? []).map { item in
            item.types.compactMap { t in
                guard let data = item.data(forType: t) else { return nil }
                return (t, data)
            }
        }
        let preChars = targetPID > 0 ? AccessibilityTree.shared.focusedElementValueSnapshot(pid: targetPID).charCount : nil

        pb.clearContents()
        let tempItem = NSPasteboardItem()
        tempItem.setString(text, forType: .string)
        // Mark synthetic pasteboard item transient so clipboard managers ignore it.
        tempItem.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
        tempItem.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.AutoGeneratedType"))
        guard pb.writeObjects([tempItem]) else {
            Self.restorePasteboardItems(savedItems, onto: pb)
            return false
        }

        let changeCount = pb.changeCount
        let ok = pressHotkey(["cmd", "v"])

        // Wait at least 240 ms and poll up to 640 ms for slow Electron/WebKit fields to consume Cmd+V before restoring clipboard.
        usleep(240_000)
        if ok && targetPID > 0 {
            for _ in 0..<8 {
                if pb.changeCount != changeCount { break }
                if let before = preChars,
                   let nowChars = AccessibilityTree.shared.focusedElementValueSnapshot(pid: targetPID).charCount,
                   nowChars != before {
                    break
                }
                usleep(50_000)
            }
        } else if ok {
            usleep(180_000)
        }

        if pb.changeCount == changeCount {
            Self.restorePasteboardItems(savedItems, onto: pb)
        }
        return ok
    }

    public struct CanonicalHotkey: Sendable, Equatable {
        public let keyCode: CGKeyCode
        public let canonicalKey: String
        public let modifiers: CGEventFlags

        public var hasCommand: Bool { modifiers.contains(.maskCommand) }
        public var hasShift: Bool { modifiers.contains(.maskShift) }
        public var hasOption: Bool { modifiers.contains(.maskAlternate) }
        public var hasControl: Bool { modifiers.contains(.maskControl) }

        public var displayString: String {
            var parts: [String] = []
            if hasCommand { parts.append("cmd") }
            if hasControl { parts.append("ctrl") }
            if hasOption { parts.append("opt") }
            if hasShift { parts.append("shift") }
            parts.append(canonicalKey)
            return parts.joined(separator: "+")
        }
    }

    /// Single parser shared by SafetyGate and InputDriver so shortcut matching never diverges.
    public static func canonicalizeHotkey(_ rawKeys: [String]) -> CanonicalHotkey? {
        let tokens = rawKeys
            .flatMap { $0.split(separator: "+").map(String.init) }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
        guard !tokens.isEmpty else { return nil }

        var flags: CGEventFlags = []
        var keyToken: String?

        for tok in tokens {
            switch tok {
            case "cmd", "command", "meta", "super", "⌘": flags.insert(.maskCommand)
            case "shift", "⇧": flags.insert(.maskShift)
            case "alt", "opt", "option", "⌥": flags.insert(.maskAlternate)
            case "ctrl", "control", "⌃": flags.insert(.maskControl)
            case "fn": flags.insert(.maskSecondaryFn)
            default: keyToken = tok
            }
        }

        guard let rawKey = keyToken, let code = Self.keyCode(for: rawKey) else { return nil }
        let canonicalKey: String
        switch code {
        case 51: canonicalKey = "delete"
        case 117: canonicalKey = "forwarddelete"
        case 36: canonicalKey = "return"
        case 53: canonicalKey = "escape"
        case 48: canonicalKey = "tab"
        case 49: canonicalKey = "space"
        default: canonicalKey = rawKey
        }
        return CanonicalHotkey(keyCode: code, canonicalKey: canonicalKey, modifiers: flags)
    }

    public func pressHotkey(_ rawKeys: [String], bypassStopCheck: Bool = false) -> Bool {
        if !bypassStopCheck && isInterrupted() { return false }
        guard let parsed = Self.canonicalizeHotkey(rawKeys) else { return false }
        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: parsed.keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: parsed.keyCode, keyDown: false) else {
            return false
        }
        down.flags = parsed.modifiers
        up.flags = parsed.modifiers
        guard stampAndPost(down) else { return false }
        usleep(14_000)
        return stampAndPost(up)
    }

    private let heldInputQueue = DispatchQueue(label: "dev.rohit.Glider.heldInputQueue")

    @discardableResult
    public func holdKey(_ rawName: String) -> Bool {
        guard let code = Self.keyCode(for: rawName) ?? Self.modifierKeyCode(for: rawName) else { return false }
        return heldInputQueue.sync {
            let epochBefore = HardwareGuard.shared.currentStopEpoch
            if isInterrupted() { return false }
            let down = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true)
            guard HardwareGuard.shared.currentStopEpoch == epochBefore, stampAndPost(down) else {
                return false
            }
            stateLock.withLock { _ = depressedKeys.insert(code) }
            return true
        }
    }

    @discardableResult
    public func releaseKey(_ rawName: String) -> Bool {
        guard let code = Self.keyCode(for: rawName) ?? Self.modifierKeyCode(for: rawName) else { return false }
        return heldInputQueue.sync {
            let up = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false)
            stateLock.withLock {
                _ = depressedKeys.remove(code)
                _ = depressedModifiers.remove(code)
            }
            return stampAndPost(up)
        }
    }

    @discardableResult
    public func holdMouse(button rawButton: String = "left", at point: CGPoint? = nil) -> Bool {
        let pt = point ?? currentMouseLocation()
        let (btn, evType) = Self.mouseButtonSpec(rawButton, isDown: true)
        return heldInputQueue.sync {
            let epochBefore = HardwareGuard.shared.currentStopEpoch
            if isInterrupted() { return false }
            let down = CGEvent(mouseEventSource: nil, mouseType: evType, mouseCursorPosition: pt, mouseButton: btn)
            guard HardwareGuard.shared.currentStopEpoch == epochBefore, stampAndPost(down, at: pt) else {
                return false
            }
            stateLock.withLock { _ = depressedButtons.insert(btn) }
            return true
        }
    }

    @discardableResult
    public func releaseMouse(button rawButton: String = "left", at point: CGPoint? = nil) -> Bool {
        let pt = point ?? currentMouseLocation()
        let (btn, evType) = Self.mouseButtonSpec(rawButton, isDown: false)
        return heldInputQueue.sync {
            let up = CGEvent(mouseEventSource: nil, mouseType: evType, mouseCursorPosition: pt, mouseButton: btn)
            stateLock.withLock { _ = depressedButtons.remove(btn) }
            return stampAndPost(up, at: pt)
        }
    }

    private static func mouseButtonSpec(_ raw: String, isDown: Bool) -> (CGMouseButton, CGEventType) {
        switch raw.lowercased() {
        case "right": return (.right, isDown ? .rightMouseDown : .rightMouseUp)
        case "middle", "center": return (.center, isDown ? .otherMouseDown : .otherMouseUp)
        default: return (.left, isDown ? .leftMouseDown : .leftMouseUp)
        }
    }

    private static func modifierKeyCode(for raw: String) -> CGKeyCode? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "cmd", "command", "meta": return 55
        case "shift": return 56
        case "opt", "option", "alt": return 58
        case "ctrl", "control": return 59
        default: return nil
        }
    }

    /// Only release mouse buttons, modifiers, and held keys that Glider itself depressed and has not yet released.
    public func releaseAllModifiersAndButtons(at point: CGPoint? = nil) {
        heldInputQueue.sync {
            let (heldButtons, heldModifiers, heldKeys): (Set<CGMouseButton>, Set<CGKeyCode>, Set<CGKeyCode>) = stateLock.withLock {
                let b = depressedButtons
                let m = depressedModifiers
                let k = depressedKeys
                depressedButtons.removeAll()
                depressedModifiers.removeAll()
                depressedKeys.removeAll()
                return (b, m, k)
            }
            guard !heldButtons.isEmpty || !heldModifiers.isEmpty || !heldKeys.isEmpty else { return }
            let pt = point ?? currentMouseLocation()
            for btn in heldButtons {
                let evType: CGEventType = (btn == .right) ? .rightMouseUp : (btn == .center ? .otherMouseUp : .leftMouseUp)
                let up = CGEvent(mouseEventSource: nil, mouseType: evType, mouseCursorPosition: pt, mouseButton: btn)
                stampAndPost(up, at: pt)
            }
            for code in heldModifiers.union(heldKeys) {
                let up = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false)
                stampAndPost(up)
            }
        }
    }

    public static func keyCode(for rawName: String) -> CGKeyCode? {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let map: [String: CGKeyCode] = [
            "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
            "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17,
            "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26,
            "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35,
            "return": 36, "enter": 36, "↩": 36, "⏎": 36, "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42,
            ",": 43, "/": 44, "n": 45, "m": 46, ".": 47, "tab": 48, "⇥": 48, "space": 49, "`": 50,
            "delete": 51, "backspace": 51, "bksp": 51, "⌫": 51, "esc": 53, "escape": 53, "⎋": 53,
            "forwarddelete": 117, "del": 117, "⌦": 117, "home": 115, "end": 119, "pageup": 116, "pagedown": 121,
            "left": 123, "arrowleft": 123, "right": 124, "arrowright": 124,
            "down": 125, "arrowdown": 125, "up": 126, "arrowup": 126,
            "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97,
            "f7": 98, "f8": 100, "f9": 101, "f10": 109, "f11": 103, "f12": 111
        ]
        return map[name]
    }
}
