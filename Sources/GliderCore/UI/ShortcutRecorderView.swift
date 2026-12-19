import AppKit
import Carbon
import SwiftUI

public struct ShortcutRecorderView: View {
    @Binding var keyCode: UInt32
    @Binding var carbonModifiers: UInt32
    var onChanged: (() -> Void)?

    @State private var isRecording = false
    @State private var eventMonitor: Any?

    public init(keyCode: Binding<UInt32>, carbonModifiers: Binding<UInt32>, onChanged: (() -> Void)? = nil) {
        self._keyCode = keyCode
        self._carbonModifiers = carbonModifiers
        self.onChanged = onChanged
    }

    public var body: some View {
        HStack(spacing: 8) {
            Text(Self.formatShortcut(keyCode: keyCode, carbonModifiers: carbonModifiers))
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.08)))

            Button(isRecording ? "Press keys..." : "Record Shortcut") {
                if isRecording { stopRecording() } else { startRecording() }
            }
            .controlSize(.small)

            Button("Reset Default") {
                stopRecording()
                let def = HardwareGuard.defaultPushToTalkShortcut()
                keyCode = def.keyCode
                carbonModifiers = def.carbonModifiers
                onChanged?()
            }
            .controlSize(.small)
        }
        .onDisappear { stopRecording() }
    }

    private func startRecording() {
        stopRecording()
        isRecording = true
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let flags = event.modifierFlags.intersection([.control, .option, .shift, .command])
            if event.keyCode == 53 && flags.isEmpty {
                stopRecording()
                return nil
            }
            guard !flags.isEmpty else { return nil }
            var carbon: UInt32 = 0
            if flags.contains(.control) { carbon |= UInt32(controlKey) }
            if flags.contains(.option) { carbon |= UInt32(optionKey) }
            if flags.contains(.shift) { carbon |= UInt32(shiftKey) }
            if flags.contains(.command) { carbon |= UInt32(cmdKey) }
            keyCode = UInt32(event.keyCode)
            carbonModifiers = carbon
            stopRecording()
            onChanged?()
            return nil
        }
    }

    private func stopRecording() {
        isRecording = false
        if let m = eventMonitor {
            NSEvent.removeMonitor(m)
            eventMonitor = nil
        }
    }

    public nonisolated static func keyLabel(for keyCode: UInt32) -> String {
        switch Int(keyCode) {
        // Letters A-Z
        case 0: return "A"
        case 1: return "S"
        case 2: return "D"
        case 3: return "F"
        case 4: return "H"
        case 5: return "G"
        case 6: return "Z"
        case 7: return "X"
        case 8: return "C"
        case 9: return "V"
        case 11: return "B"
        case 12: return "Q"
        case 13: return "W"
        case 14: return "E"
        case 15: return "R"
        case 16: return "Y"
        case 17: return "T"
        case 31: return "O"
        case 32: return "U"
        case 34: return "I"
        case 35: return "P"
        case 37: return "L"
        case 38: return "J"
        case 40: return "K"
        case 45: return "N"
        case 46: return "M"
        // Digits 0-9
        case 29: return "0"
        case 18: return "1"
        case 19: return "2"
        case 20: return "3"
        case 21: return "4"
        case 23: return "5"
        case 22: return "6"
        case 26: return "7"
        case 28: return "8"
        case 25: return "9"
        // Punctuation
        case 27: return "-"
        case 24: return "="
        case 33: return "["
        case 30: return "]"
        case 42: return "\\"
        case 41: return ";"
        case 39: return "'"
        case 43: return ","
        case 47: return "."
        case 44: return "/"
        case 50: return "`"
        // Editing, whitespace, and navigation
        case 36: return "Return"
        case 76: return "Enter"
        case 48: return "Tab"
        case 49: return "Space"
        case 51: return "Delete"
        case 117: return "Forward Delete"
        case 53: return "Escape"
        case 115: return "Home"
        case 119: return "End"
        case 116: return "PageUp"
        case 121: return "PageDown"
        case 123: return "←"
        case 124: return "→"
        case 125: return "↓"
        case 126: return "↑"
        // Function keys F1-F20
        case 122: return "F1"
        case 120: return "F2"
        case 99: return "F3"
        case 118: return "F4"
        case 96: return "F5"
        case 97: return "F6"
        case 98: return "F7"
        case 100: return "F8"
        case 101: return "F9"
        case 109: return "F10"
        case 103: return "F11"
        case 111: return "F12"
        case 105: return "F13"
        case 107: return "F14"
        case 113: return "F15"
        case 106: return "F16"
        case 64: return "F17"
        case 79: return "F18"
        case 80: return "F19"
        case 90: return "F20"
        default: return "Key(\(keyCode))"
        }
    }

    public nonisolated static func formatShortcut(keyCode: UInt32, carbonModifiers: UInt32) -> String {
        var s = ""
        if (carbonModifiers & UInt32(controlKey)) != 0 { s += "⌃" }
        if (carbonModifiers & UInt32(optionKey)) != 0 { s += "⌥" }
        if (carbonModifiers & UInt32(shiftKey)) != 0 { s += "⇧" }
        if (carbonModifiers & UInt32(cmdKey)) != 0 { s += "⌘" }
        return s + keyLabel(for: keyCode)
    }
}
