import AppKit
import SwiftUI

public struct OnboardingView: View {
    @ObservedObject var state: RuntimeState
    @State private var step = 0
    @State private var previewRan = false
    var onFinished: (() -> Void)?

    public init(state: RuntimeState = .shared, onFinished: (() -> Void)? = nil) {
        self.state = state
        self.onFinished = onFinished
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "cursorarrow.motionlines")
                    .font(.system(size: 26, weight: .bold))
                    .foregroundStyle(Color(hex: "#38BDF8"))
                VStack(alignment: .leading, spacing: 2) {
                    Text("Welcome to Glider")
                        .font(.title2.bold())
                    Text("Step \(step + 1) of 3 · Fast, private voice & screen automation for macOS")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("See it work first") {
                    runZeroPermissionPreview()
                }
                .buttonStyle(.borderedProminent)
            }

            Divider()

            Group {
                if step == 0 {
                    stepModelAndDisclosure
                } else if step == 1 {
                    stepPermissions
                } else {
                    stepReady
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

            Divider()

            HStack {
                if step > 0 {
                    Button("Back") { step -= 1 }
                }
                Spacer()
                if step < 2 {
                    Button("Continue") {
                        acceptDisclosureIfNeeded()
                        step += 1
                    }
                    .buttonStyle(.borderedProminent)
                } else {
                    Button("Finish & Open Glider") {
                        acceptDisclosureIfNeeded()
                        state.config.hasCompletedOnboarding = true
                        onFinished?()
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
        }
        .padding(18)
        .frame(width: 560, height: 430)
    }

    private var stepModelAndDisclosure: some View {
        let egress = EgressDisclosure.describe(for: state.config)
        return VStack(alignment: .leading, spacing: 12) {
            Text("1. Choose your model and review what leaves this Mac")
                .font(.headline)

            Picker("Brain", selection: $state.config.brainMode) {
                ForEach(BrainMode.allCases, id: \.self) { m in
                    Text(m.displayName).tag(m)
                }
            }

            Picker("Default Mode", selection: $state.config.executionMode) {
                ForEach(ExecutionMode.allCases, id: \.self) { m in
                    Text(m.displayName).tag(m)
                }
            }
            .pickerStyle(.segmented)

            VStack(alignment: .leading, spacing: 6) {
                Label("Data Disclosure: \(egress.menuBadgeText)", systemImage: egress.leavesMac ? "network" : "lock.shield")
                    .font(.subheadline.bold())
                    .foregroundStyle(egress.leavesMac ? .orange : .green)
                ForEach(egress.destinations, id: \.self) { d in
                    Text("• \(d)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Text("Privacy Shield masks password fields, secrets, and vault apps locally before any frame leaves this Mac.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.05)))
        }
    }

    private var stepPermissions: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("2. Grant macOS Permissions")
                .font(.headline)
            Text("You can skip any permission and still explore Dry-run or Guide preview.")
                .font(.caption)
                .foregroundStyle(.secondary)

            permRow("Accessibility", granted: state.permissions.accessibility) {
                _ = AccessibilityTree.shared.isTrusted(prompt: true)
                if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") { NSWorkspace.shared.open(u) }
            }
            permRow("Screen Recording", granted: state.permissions.screenRecording) {
                _ = ScreenStream.shared.requestPermission()
                if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") { NSWorkspace.shared.open(u) }
            }
            permRow("Microphone & Speech", granted: state.permissions.microphone && state.permissions.speechRecognition) {
                Task { _ = await VoiceEngine.requestPermissions(); AppController.shared.refreshPermissions(includeVoiceAuth: true) }
            }

            Button("Refresh Permission Status") {
                AppController.shared.refreshPermissions(includeVoiceAuth: true)
            }
        }
    }

    private var stepReady: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("3. You are always in control")
                .font(.headline)
            VStack(alignment: .leading, spacing: 6) {
                Text("• Tap \(ShortcutRecorderView.formatShortcut(keyCode: state.config.pushToTalkKeyCode, carbonModifiers: state.config.pushToTalkModifiers)) to type, or hold it to talk. Secondary shortcuts: ⌃⌥T text, ⌃⌥V voice.")
                Text("• Press Esc once to clear drawings, or Esc twice (or Option+Esc) to stop everything immediately.")
                Text("• Move the mouse or type anytime in Drive mode to take back control.")
                Text("• Risky actions like Quit (⌘Q), Close (⌘W), Send, Delete, and Pay always ask first.")
            }
            .font(.subheadline)
            if previewRan {
                Label("Zero-permission Guide overlay preview ran on screen.", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .font(.caption.bold())
            }
        }
    }

    private func permRow(_ title: String, granted: Bool, action: @escaping () -> Void) -> some View {
        HStack {
            Circle().fill(granted ? Color.green : Color.orange).frame(width: 9, height: 9)
            Text(title).font(.subheadline)
            Spacer()
            if granted {
                Text("Granted").font(.caption).foregroundStyle(.green)
            } else {
                Button("Grant", action: action).controlSize(.small)
            }
        }
    }

    private func acceptDisclosureIfNeeded() {
        let egress = EgressDisclosure.describe(for: state.config)
        state.config.consentedEgressSignature = egress.signature
    }

    private func runZeroPermissionPreview() {
        previewRan = true
        let bounds = CGDisplayBounds(CGMainDisplayID())
        let cx = bounds.midX
        let cy = bounds.midY
        let spotlight = OverlayAnnotation(
            kind: .spotlight,
            rect: RectBox(x: cx - 105, y: cy - 34, w: 210, h: 68),
            label: "Animated Guide Spotlight",
            colorHex: "#38BDF8",
            ttlSeconds: 5.5
        )
        let arrow = OverlayAnnotation(
            kind: .arrow,
            rect: RectBox(x: cx - 220, y: cy - 125, w: 120, h: 90),
            endPoint: PointBox(x: cx - 92, y: cy - 20),
            label: "Curved Ink Arrow",
            colorHex: "#FB923C",
            ttlSeconds: 5.5
        )
        state.setAnnotations([spotlight, arrow], append: false)
        SoundFeedback.play(.approved)
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 750_000_000)
            state.showReply(
                title: "Zero-Permission Preview",
                body: "Glider drew an animated spotlight and curved ink arrow on screen without posting input or requiring permissions.",
                accentHex: "#38BDF8",
                autoHideSeconds: 6
            )
        }
    }
}
