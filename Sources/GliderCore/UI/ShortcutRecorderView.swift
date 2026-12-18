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

    public static func formatShortcut(keyCode: UInt32, carbonModifiers: UInt32) -> String {
        var s = ""
        if (carbonModifiers & UInt32(controlKey)) != 0 { s += "⌃" }
        if (carbonModifiers & UInt32(optionKey)) != 0 { s += "⌥" }
        if (carbonModifiers & UInt32(shiftKey)) != 0 { s += "⇧" }
        if (carbonModifiers & UInt32(cmdKey)) != 0 { s += "⌘" }
        let keyLabel: String
        switch Int(keyCode) {
        case 49: keyLabel = "Space"
        case 36: keyLabel = "Return"
        case 48: keyLabel = "Tab"
        case 51: keyLabel = "Delete"
        case 122: keyLabel = "F1"
        case 120: keyLabel = "F2"
        case 99: keyLabel = "F3"
        case 118: keyLabel = "F4"
        case 96: keyLabel = "F5"
        case 0: keyLabel = "A"
        case 9: keyLabel = "V"
        case 17: keyLabel = "T"
        case 5: keyLabel = "G"
        default: keyLabel = "Key(\(keyCode))"
        }
        return s + keyLabel
    }
}
