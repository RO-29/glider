import AppKit
import SwiftUI

public struct PopoverView: View {
    @ObservedObject var state: RuntimeState
    @State private var quickPrompt = ""
    @State private var historyQuery = ""
    @State private var runningApps: [(name: String, bundleID: String)] = []

    public init(state: RuntimeState = .shared) {
        self.state = state
    }

    public var body: some View {
        let egress = EgressDisclosure.describe(for: state.config, liveActive: state.isLiveModeActive)
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "cursorarrow.motionlines")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(Color(hex: "#38BDF8"))
                VStack(alignment: .leading, spacing: 1) {
                    Text("Glider")
                        .font(.system(size: 14, weight: .bold))
                    Text(egress.menuBadgeText)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(egress.leavesMac ? Color.orange : Color.green)
                }
                Spacer()
                Button {
                    AppController.shared.emergencyStop(reason: "Stopped from popover", latchHumanPause: true)
                } label: {
                    Text("Stop")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(Color(hex: "#EF4444")))
                }
                .buttonStyle(.plain)
            }

            Divider()

            VStack(alignment: .leading, spacing: 4) {
                Text("Control Mode")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                Picker("Mode", selection: $state.config.executionMode) {
                    ForEach(ExecutionMode.allCases, id: \.self) { m in
                        Text(m.displayName).tag(m)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                Text(state.config.executionMode.shortSummary)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 6) {
                actionChip(
                    state.isLiveModeActive ? "Live: ON" : "Live",
                    icon: "waveform.badge.mic",
                    active: state.isLiveModeActive
                ) {
                    Task { await LiveSessionManager.shared.toggle() }
                }
                actionChip(
                    state.isMicListening ? "Voice: ON" : "Voice",
                    icon: "mic.fill",
                    active: state.isMicListening
                ) {
                    VoiceEngine.shared.toggleListening()
                }
                actionChip("Text", icon: "text.bubble", active: state.isPillInputActive) {
                    AppController.shared.closePopover()
                    CommandBarController.shared.show()
                }
                actionChip("Pen", icon: "pencil.tip.crop.circle", active: state.isScreenPenActive) {
                    AppController.shared.closePopover()
                    ScreenPenOverlayController.shared.toggle()
                }
            }

            // Private Single-App Mode selector.
            HStack(spacing: 6) {
                Toggle("Private App Only", isOn: Binding(
                    get: { state.config.privacyScope == .privateSingleApp },
                    set: { enabled in
                        state.config.privacyScope = enabled ? .privateSingleApp : .wholeScreen
                        if enabled && state.config.privateAppBundleID.isEmpty, let first = runningApps.first {
                            state.config.privateAppBundleID = first.bundleID
                            state.config.privateAppName = first.name
                        }
                    }
                ))
                .font(.system(size: 11.5))

                if state.config.privacyScope == .privateSingleApp {
                    Picker("", selection: $state.config.privateAppBundleID) {
                        ForEach(runningApps, id: \.bundleID) { app in
                            Text(app.name).tag(app.bundleID)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 145)
                    .onChange(of: state.config.privateAppBundleID) { _, bid in
                        if let hit = runningApps.first(where: { $0.bundleID == bid }) {
                            state.config.privateAppName = hit.name
                        }
                    }
                }
            }

            // Quick Ask input.
            HStack(spacing: 6) {
                TextField("Ask Glider or run a command...", text: $quickPrompt)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12))
                    .onSubmit { submitQuickPrompt() }
                Button("Run") { submitQuickPrompt() }
                    .controlSize(.small)
                    .disabled(quickPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            Divider()

            // Searchable recent history.
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text("History")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    TextField("Search", text: $historyQuery)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11))
                        .frame(width: 145)
                }
                let matches = TaskAndHistoryStore.shared.searchHistory(query: historyQuery)
                if matches.isEmpty {
                    Text("No commands yet. Try `open Safari` or press ⌃⌥T.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 6)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 4) {
                            ForEach(matches.prefix(8)) { entry in
                                Button {
                                    quickPrompt = entry.prompt
                                    submitQuickPrompt()
                                } label: {
                                    HStack(spacing: 6) {
                                        Circle()
                                            .fill(entry.ok ? Color.green : Color.red)
                                            .frame(width: 6, height: 6)
                                        Text(entry.prompt)
                                            .font(.system(size: 11.5, weight: .medium))
                                            .lineLimit(1)
                                        Spacer()
                                        Text(entry.mode.displayName)
                                            .font(.system(size: 9.5, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                    }
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 3)
                                    .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.05)))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .frame(maxHeight: 130)
                }
            }

            Divider()

            HStack(spacing: 8) {
                Button("Onboarding") {
                    AppController.shared.closePopover()
                    AppController.shared.openOnboardingWindow()
                }
                .controlSize(.small)
                Button("Settings...") {
                    AppController.shared.closePopover()
                    AppController.shared.openSettingsWindowExternal()
                }
                .controlSize(.small)
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }
                    .controlSize(.small)
            }
        }
        .padding(12)
        .frame(width: 356)
        .onAppear {
            refreshRunningApps()
            state.refreshTasksAndHistory()
        }
    }

    private func submitQuickPrompt() {
        let p = quickPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !p.isEmpty else { return }
        quickPrompt = ""
        AppController.shared.closePopover()
        AppController.shared.dispatchUserCommand(p)
    }

    private func refreshRunningApps() {
        let apps = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && !$0.isTerminated && $0.bundleIdentifier != PrivacyShield.selfBundleID }
            .compactMap { app -> (name: String, bundleID: String)? in
                guard let name = app.localizedName, let bid = app.bundleIdentifier, !bid.isEmpty else { return nil }
                return (name, bid)
            }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        runningApps = apps
    }

    private func actionChip(_ title: String, icon: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 10.5, weight: .semibold))
                Text(title)
                    .font(.system(size: 11, weight: .semibold))
            }
            .foregroundStyle(active ? Color.white : Color.primary)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(active ? Color(hex: "#0EA5E9") : Color.primary.opacity(0.08))
            )
        }
        .buttonStyle(.plain)
    }
}
