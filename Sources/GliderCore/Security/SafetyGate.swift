import CryptoKit
import Foundation
import Security

public struct SafetyRisk: Sendable, Equatable {
    public let reason: String
    public let summary: String
    public let preview: String
    public let targetApp: String
    public let targetBundleID: String
    public let actionDigest: String
    public let hardBlocked: Bool
    public let alwaysAsk: Bool
    public let targetRect: RectBox?
    public let allowSessionRemember: Bool
    public let approvalToken: String
    public let sessionSignature: String

    public init(
        reason: String,
        summary: String,
        preview: String,
        targetApp: String = "",
        targetBundleID: String = "",
        actionDigest: String = "",
        hardBlocked: Bool = false,
        alwaysAsk: Bool = false,
        targetRect: RectBox? = nil,
        allowSessionRemember: Bool = true
    ) {
        self.reason = reason
        self.summary = summary
        self.preview = preview
        self.targetApp = targetApp
        self.targetBundleID = targetBundleID
        self.actionDigest = actionDigest
        self.hardBlocked = hardBlocked
        self.alwaysAsk = alwaysAsk
        self.targetRect = targetRect
        self.allowSessionRemember = (hardBlocked || alwaysAsk) ? false : allowSessionRemember
        self.approvalToken = SafetyGate.token(
            reason: reason,
            summary: summary,
            preview: preview,
            targetApp: targetApp,
            targetBundleID: targetBundleID,
            actionDigest: actionDigest
        )
        self.sessionSignature = SafetyGate.token(
            reason: reason,
            summary: summary,
            preview: "",
            targetApp: targetApp,
            targetBundleID: targetBundleID,
            actionDigest: ""
        )
    }
}

public enum SafetyDecision: Sendable, Equatable {
    case allow
    case confirm(SafetyRisk)
    case hardBlock(SafetyRisk)
}

public enum GuardedVoiceDecision: Sendable, Equatable {
    case approve
    case deny
    case ignore
}

public struct SafetyContext: Sendable {
    public let frontAppName: String
    public let frontBundleID: String
    public let targetAppName: String
    public let targetBundleID: String
    public let targetPid: Int32
    public let targetWindowTitle: String
    public let targetElementLabel: String
    public let focusedElementRole: String
    public let focusedElementLabel: String
    public let targetRect: RectBox?
    public let snapshotId: String
    public let snapshotGeneration: UInt64
    public let effectiveBackground: Bool
    public let excludedApps: Set<String>
    public let secureInputActive: Bool
    public let privateModeBundleID: String?

    public init(
        frontAppName: String = "",
        frontBundleID: String = "",
        targetAppName: String = "",
        targetBundleID: String = "",
        targetPid: Int32 = 0,
        targetWindowTitle: String = "",
        targetElementLabel: String = "",
        focusedElementRole: String = "",
        focusedElementLabel: String = "",
        targetRect: RectBox? = nil,
        snapshotId: String = "",
        snapshotGeneration: UInt64 = 0,
        effectiveBackground: Bool = false,
        excludedApps: Set<String> = [],
        secureInputActive: Bool = false,
        privateModeBundleID: String? = nil
    ) {
        self.frontAppName = frontAppName
        self.frontBundleID = frontBundleID
        self.targetAppName = targetAppName
        self.targetBundleID = targetBundleID
        self.targetPid = targetPid
        self.targetWindowTitle = targetWindowTitle
        self.targetElementLabel = targetElementLabel
        self.focusedElementRole = focusedElementRole
        self.focusedElementLabel = focusedElementLabel
        self.targetRect = targetRect
        self.snapshotId = snapshotId
        self.snapshotGeneration = snapshotGeneration
        self.effectiveBackground = effectiveBackground
        self.excludedApps = excludedApps
        self.secureInputActive = secureInputActive
        self.privateModeBundleID = privateModeBundleID
    }
}

private struct IssuedApproval {
    let riskSignature: String
    let stepId: String
    let targetKey: String
    let expiresAt: Date
}

@MainActor
public final class SafetyGate {
    public static let shared = SafetyGate()

    private var sessionAllowedTokens: Set<String> = []
    private var approvedExternalClients: Set<String> = []
    private var issuedTokens: [String: IssuedApproval] = [:]
    private var pendingContinuation: CheckedContinuation<Bool, Never>?
    private var pendingRisk: SafetyRisk?
    private var pendingRequestId: String?
    private var pendingOpenedAt: Date?
    private var timeoutTask: Task<Void, Never>?

    private nonisolated static let terminalBufferLock = NSLock()
    nonisolated(unsafe) private static var terminalLineBuffers: [String: String] = [:]

    private nonisolated static let hardBlockedTextTokens: [String] = [
        "security find-generic-password",
        "security find-internet-password",
        "security dump-keychain",
        "security export",
        ".ssh/id_",
        ".aws/credentials",
        "keychain-db",
        "dev.rohit.glider"
    ]

    private nonisolated static let unambiguousDestructivePhrases: [String] = [
        "empty trash", "permanently delete", "delete account", "remove account",
        "submit payment", "pay now", "buy now", "place order", "complete purchase",
        "wire transfer", "bank transfer", "shut down", "always allow",
        "grant access", "authorize access", "erase all", "format disk", "cannot be undone"
    ]

    private nonisolated static let shortButtonDestructiveWords: [String] = [
        "delete", "erase", "send", "purchase", "checkout", "withdraw",
        "transfer", "restart", "sign out", "log out", "authorize", "uninstall"
    ]

    private nonisolated static let dialogConfirmWords: Set<String> = [
        "ok", "confirm", "continue", "yes", "proceed"
    ]

    private nonisolated static let browserNames: Set<String> = [
        "safari", "google chrome", "brave browser", "arc", "firefox", "microsoft edge",
        "orion", "vivaldi", "tor browser", "mullvad browser"
    ]

    private nonisolated static let terminalNames: Set<String> = [
        "terminal", "iterm", "iterm2", "warp", "ghostty", "alacritty", "kitty", "wezterm"
    ]

    private nonisolated static let messagingAppNames: Set<String> = [
        "slack", "messages", "discord", "whatsapp", "telegram", "microsoft teams", "signal"
    ]

    private nonisolated static let emailAppNames: Set<String> = [
        "mail", "microsoft outlook", "spark", "superhuman", "mimestream", "thunderbird", "airmail"
    ]

    private nonisolated static let dangerousTerminalWords: [String] = [
        "rm -rf", "sudo", "mkfs", "diskutil erase", "shutdown", "reboot",
        "launchctl", "crontab", "git push --force", "git push -f", "git reset --hard",
        "security", "pbpaste", "keychain", "chmod 777", "chown -r", "dd if="
    ]

    public nonisolated static func terminalBufferKey(bundleID: String, pid: Int32, windowTitle: String) -> String {
        "\(bundleID)|\(pid)|\(windowTitle)"
    }

    public nonisolated static func recordTypedTerminalText(
        bundleID: String,
        pid: Int32,
        windowTitle: String,
        text: String,
        clearFirst: Bool = false
    ) {
        let key = terminalBufferKey(bundleID: bundleID, pid: pid, windowTitle: windowTitle)
        terminalBufferLock.withLock {
            if terminalLineBuffers.count > 64 {
                terminalLineBuffers.removeAll()
            }
            var cur = clearFirst ? "" : (terminalLineBuffers[key] ?? "")
            cur += text
            if let lastNL = cur.lastIndex(of: "\n") {
                cur = String(cur[cur.index(after: lastNL)...])
            }
            if cur.count > 4096 {
                cur = String(cur.suffix(4096))
            }
            terminalLineBuffers[key] = cur
        }
    }

    public nonisolated static func clearTypedTerminalBuffer(bundleID: String = "", pid: Int32 = 0, windowTitle: String = "") {
        terminalBufferLock.withLock {
            if bundleID.isEmpty && pid == 0 {
                terminalLineBuffers.removeAll()
            } else {
                let key = terminalBufferKey(bundleID: bundleID, pid: pid, windowTitle: windowTitle)
                terminalLineBuffers.removeValue(forKey: key)
            }
        }
    }

    public nonisolated static func pendingTerminalText(bundleID: String, pid: Int32, windowTitle: String) -> String {
        let key = terminalBufferKey(bundleID: bundleID, pid: pid, windowTitle: windowTitle)
        return terminalBufferLock.withLock { terminalLineBuffers[key] ?? "" }
    }

    public nonisolated static func isTerminalContext(appName: String, bundleID: String, context: SafetyContext) -> Bool {
        if terminalNames.contains(appName.lowercased()) { return true }
        let bidLow = bundleID.lowercased()
        if bidLow.contains("iterm") || bidLow.contains("terminal") || bidLow.contains("ghostty") || bidLow.contains("warp") {
            return true
        }
        let focusHint = "\(context.focusedElementRole) \(context.focusedElementLabel)".lowercased()
        if focusHint.contains("terminal") || focusHint.contains("xterm") {
            return true
        }
        return false
    }

    /// Detect catastrophic and obfuscated piped/encoded shell commands (curl|python, base64 -d|sh, eval $(, $'\x..).
    public nonisolated static func isCatastrophicShellCommand(_ raw: String) -> Bool {
        let low = raw.lowercased()
        let collapsed = low.filter { !$0.isWhitespace && $0 != "\"" && $0 != "'" && $0 != "\\" }
        let rawPatterns = [
            "rm -rf /", "rm -fr /", "rm -rf ~", "rm -fr ~",
            "--no-preserve-root", "mkfs.", ":(){ :|:& };:",
            "eval $(", "eval `", "$'\\x", "base64 -d", "base64 --decode"
        ]
        if rawPatterns.contains(where: { low.contains($0) }) { return true }
        let collapsedPatterns = [
            "rm-rf/", "rm-fr/", "rm-rf~", "rm-fr~",
            "|sh", "|bash", "|zsh", "|/bin/sh", "|/bin/bash", "|/bin/zsh",
            "|python", "|python3", "|perl", "|ruby", "|node", "|osascript"
        ]
        return collapsedPatterns.contains(where: { collapsed.contains($0) })
    }

    /// Validate and reconstruct a strict mailto: URL permitting valid recipients plus unique subject/body only.
    public nonisolated static func validatedMailtoURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let comps = URLComponents(string: trimmed),
              comps.scheme?.lowercased() == "mailto",
              comps.host == nil, comps.user == nil, comps.password == nil, comps.port == nil,
              comps.fragment == nil else {
            return nil
        }
        let recipients = comps.path
            .split(separator: ",", omittingEmptySubsequences: false)
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
        guard !recipients.isEmpty else { return nil }
        let hasCtrl: (String) -> Bool = { s in
            s.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
        }
        for r in recipients {
            guard !r.isEmpty, !hasCtrl(r), !r.contains(where: \.isWhitespace) else { return nil }
            let parts = r.split(separator: "@", omittingEmptySubsequences: false)
            guard parts.count == 2, !parts[0].isEmpty, parts[1].contains("."),
                  !parts[1].hasPrefix("."), !parts[1].hasSuffix(".") else {
                return nil
            }
        }
        var seen: Set<String> = []
        var cleanItems: [URLQueryItem] = []
        for item in comps.queryItems ?? [] {
            let key = item.name.lowercased()
            guard key == "subject" || key == "body", !seen.contains(key) else { return nil }
            seen.insert(key)
            let val = item.value ?? ""
            if key == "subject" && hasCtrl(val) { return nil }
            if key == "body" && val.unicodeScalars.contains(where: { ($0.value < 0x20 && $0.value != 0x0A && $0.value != 0x0D && $0.value != 0x09) || $0.value == 0x7F }) {
                return nil
            }
            cleanItems.append(URLQueryItem(name: key, value: val))
        }
        var out = URLComponents()
        out.scheme = "mailto"
        out.path = recipients.joined(separator: ",")
        out.queryItems = cleanItems.isEmpty ? nil : cleanItems
        return out.url
    }

    public nonisolated static func isSafeMailtoURL(_ url: URL) -> Bool {
        validatedMailtoURL(url.absoluteString) != nil
    }

    private init() {}

    /// Digest every effective property of an action and verified destination so approval tokens cannot drift.
    public nonisolated static func canonicalActionDigest(action: BatchAction, context: SafetyContext) -> String {
        let appName = context.targetAppName.isEmpty ? context.frontAppName : context.targetAppName
        let bundleID = context.targetBundleID.isEmpty ? context.frontBundleID : context.targetBundleID
        let canonicalKeys = action.keys.flatMap { InputDriver.canonicalizeHotkey($0)?.displayString } ?? (action.keys ?? []).joined(separator: "+")
        let bits: (Double) -> String = { v in String((v == 0 ? 0.0 : v).bitPattern) }
        let rectStr = context.targetRect.map {
            "\(bits($0.x)),\(bits($0.y)),\(bits($0.w)),\(bits($0.h))"
        } ?? ""
        let snapBinding = action.elementId != nil ? "\(context.snapshotId):\(context.snapshotGeneration)" : ""
        let parts: [String] = [
            "op=\(action.op.rawValue)",
            "app=\(appName)",
            "bid=\(bundleID)",
            "pid=\(context.targetPid)",
            "win=\(context.targetWindowTitle)",
            "el=\(context.targetElementLabel)",
            "focus=\(context.focusedElementRole):\(context.focusedElementLabel)",
            "eid=\(action.elementId.map(String.init) ?? "")",
            "snap=\(snapBinding)",
            "target=\(action.target ?? "")",
            "role=\(action.role ?? "")",
            "near=\(action.near ?? "")",
            "xy=\(action.x.map(bits) ?? ""),\(action.y.map(bits) ?? "")",
            "to=\(action.toX.map(bits) ?? ""),\(action.toY.map(bits) ?? "")",
            "rect=\(rectStr)",
            "text=\(action.text ?? "")",
            "clear=\(action.clearFirst == true ? "1" : "0")",
            "keys=\(canonicalKeys)",
            "scroll=\(action.dx ?? 0),\(action.dy ?? 0)",
            "ms=\(action.ms ?? 0)",
            "timeout=\(action.timeoutMs ?? 0)",
            "expect=\(action.expectChange == true ? "1" : "0")",
            "openApp=\(action.app ?? "")",
            "url=\(action.url ?? "")",
            "wid=\(action.windowId.map(String.init) ?? "")",
            "layout=\(action.layout?.rawValue ?? "")",
            "menu=\(action.menuPath ?? "")",
            "bg=\(context.effectiveBackground ? "1" : "0")"
        ]
        let joined = parts.joined(separator: "\u{1F}")
        let digest = SHA256.hash(data: Data(joined.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public nonisolated static func token(
        reason: String,
        summary: String,
        preview: String,
        targetApp: String = "",
        targetBundleID: String = "",
        actionDigest: String = ""
    ) -> String {
        let canonical = "\(reason.lowercased())|\(summary.lowercased())|\(targetApp.lowercased())|\(targetBundleID.lowercased())|\(actionDigest)|\(preview)"
        let digest = SHA256.hash(data: Data(canonical.utf8))
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    public func issueApprovalToken(
        for risk: SafetyRisk,
        stepId: String,
        targetKey: String,
        ttlSeconds: Double = 120
    ) -> String {
        pruneExpiredTokens()
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let nonce = bytes.map { String(format: "%02x", $0) }.joined()
        issuedTokens[nonce] = IssuedApproval(
            riskSignature: risk.approvalToken,
            stepId: stepId,
            targetKey: targetKey,
            expiresAt: Date().addingTimeInterval(max(10, ttlSeconds))
        )
        return nonce
    }

    public func consumeApprovalToken(
        _ token: String?,
        for risk: SafetyRisk,
        stepId: String,
        targetKey: String
    ) -> Bool {
        pruneExpiredTokens()
        guard !risk.hardBlocked, let token, !token.isEmpty else { return false }
        guard let record = issuedTokens[token] else { return false }
        guard record.expiresAt > Date(),
              record.riskSignature == risk.approvalToken,
              record.stepId == stepId,
              record.targetKey == targetKey else {
            return false
        }
        issuedTokens.removeValue(forKey: token)
        return true
    }

    private func pruneExpiredTokens() {
        let now = Date()
        issuedTokens = issuedTokens.filter { $0.value.expiresAt > now }
    }

    public func isSessionApproved(_ risk: SafetyRisk) -> Bool {
        guard !risk.hardBlocked, !risk.alwaysAsk else { return false }
        return sessionAllowedTokens.contains(risk.sessionSignature) || sessionAllowedTokens.contains(risk.approvalToken)
    }

    public func approveForSession(_ risk: SafetyRisk) {
        guard !risk.hardBlocked, !risk.alwaysAsk, risk.allowSessionRemember else { return }
        sessionAllowedTokens.insert(risk.sessionSignature)
    }

    public func clearSessionApprovals() {
        sessionAllowedTokens.removeAll()
        approvedExternalClients.removeAll()
        issuedTokens.removeAll()
        Self.clearTypedTerminalBuffer()
    }

    public func authorizeExternalMCPClient(
        parentPID: pid_t,
        parentStartEpoch: Int,
        parentPath: String
    ) async -> Bool {
        let key = "\(parentPID):\(parentStartEpoch):\(parentPath)"
        if approvedExternalClients.contains(key) {
            return true
        }
        let clientName = parentPath.isEmpty
            ? "Process #\(parentPID)"
            : URL(fileURLWithPath: parentPath).lastPathComponent
        let risk = SafetyRisk(
            reason: "External MCP client wants to observe and control your Mac",
            summary: "Allow \(clientName) (PID \(parentPID))?",
            preview: parentPath.isEmpty ? "Parent PID \(parentPID)" : "\(parentPath) (PID \(parentPID))",
            targetApp: clientName,
            targetBundleID: parentPath,
            actionDigest: key,
            allowSessionRemember: true
        )
        let approved = await requestInteractiveApproval(for: risk, timeoutSeconds: 30.0, forcePrompt: true)
        if approved {
            approvedExternalClients.insert(key)
        }
        return approved
    }

    public nonisolated static func evaluate(action: BatchAction, context: SafetyContext) -> SafetyDecision {
        let appName = context.targetAppName.isEmpty ? context.frontAppName : context.targetAppName
        let bundleID = context.targetBundleID.isEmpty ? context.frontBundleID : context.targetBundleID
        let digest = canonicalActionDigest(action: action, context: context)

        let uiOps: Set<ActionOp> = [
            .click, .doubleClick, .rightClick, .hover, .drag,
            .type, .key, .holdKey, .releaseKey, .holdMouse, .releaseMouse,
            .scroll, .menu, .axSetValue, .focusElement
        ]

        // Private single-app mode isolation: refuse acting on any app other than the shared app or opening external apps/URLs.
        if let privBid = context.privateModeBundleID {
            let cleanPriv = privBid.trimmingCharacters(in: .whitespacesAndNewlines)
            let stateChangingOps: Set<ActionOp> = uiOps.union([.openApp, .openURL, .focusWindow, .tileWindow])
            if stateChangingOps.contains(action.op) {
                if cleanPriv.isEmpty {
                    return .hardBlock(SafetyRisk(
                        reason: "Blocked by Private Mode: no valid shared app bundle ID is selected",
                        summary: "Private Mode incomplete config",
                        preview: action.op.rawValue,
                        targetApp: appName,
                        targetBundleID: bundleID,
                        actionDigest: digest,
                        hardBlocked: true
                    ))
                }
                if action.op == .openURL {
                    return .hardBlock(SafetyRisk(
                        reason: "Blocked opening external URL while Private Mode is active",
                        summary: "Private Mode URL boundary",
                        preview: action.url ?? action.target ?? "",
                        targetApp: appName,
                        targetBundleID: bundleID,
                        actionDigest: digest,
                        hardBlocked: true
                    ))
                }
                if action.op == .openApp {
                    return .hardBlock(SafetyRisk(
                        reason: "Blocked opening another app while Private Mode is active",
                        summary: "Private Mode app boundary",
                        preview: action.app ?? action.target ?? "",
                        targetApp: appName,
                        targetBundleID: bundleID,
                        actionDigest: digest,
                        hardBlocked: true
                    ))
                }
                if bundleID.isEmpty || bundleID.caseInsensitiveCompare(cleanPriv) != .orderedSame {
                    return .hardBlock(SafetyRisk(
                        reason: "Blocked by Private Mode: only the shared app (\(cleanPriv)) may be controlled",
                        summary: "Private Mode app boundary",
                        preview: "\(appName) (\(bundleID.isEmpty ? "unknown" : bundleID))",
                        targetApp: appName,
                        targetBundleID: bundleID,
                        actionDigest: digest,
                        hardBlocked: true
                    ))
                }
            }
        }

        if uiOps.contains(action.op) {
            if PrivacyShield.isProtectedSystemOrSelf(bundleID: bundleID) {
                return .hardBlock(SafetyRisk(
                    reason: "Blocked interacting with Glider or macOS security prompt",
                    summary: "Protected UI target",
                    preview: bundleID,
                    targetApp: appName,
                    targetBundleID: bundleID,
                    actionDigest: digest,
                    hardBlocked: true
                ))
            }
            if PrivacyShield.isAppExcluded(appName: appName, bundleID: bundleID, userExcluded: context.excludedApps) {
                return .hardBlock(SafetyRisk(
                    reason: "Blocked interacting with Privacy Shield app (\(appName))",
                    summary: "Hidden privacy app",
                    preview: appName,
                    targetApp: appName,
                    targetBundleID: bundleID,
                    actionDigest: digest,
                    hardBlocked: true
                ))
            }
        }

        switch action.op {
        case .type, .axSetValue:
            if context.secureInputActive {
                return .hardBlock(SafetyRisk(
                    reason: "Blocked typing while macOS Secure Event Input is active",
                    summary: "Password field active",
                    preview: "[SECURE_FIELD]",
                    targetApp: appName,
                    targetBundleID: bundleID,
                    actionDigest: digest,
                    hardBlocked: true
                ))
            }
            let text = action.text ?? ""
            let low = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let norm = normalizeText(text)
            let inTerminal = isTerminalContext(appName: appName, bundleID: bundleID, context: context)
            let combinedTerminalLine: String = {
                guard inTerminal else { return text }
                let prior = action.clearFirst == true
                    ? ""
                    : pendingTerminalText(bundleID: bundleID, pid: context.targetPid, windowTitle: context.targetWindowTitle)
                return prior.isEmpty ? text : (prior + text)
            }()
            let combinedNorm = normalizeText(combinedTerminalLine)
            if hardBlockedTextTokens.contains(where: { norm.contains($0) || combinedNorm.contains($0) }) {
                return .hardBlock(SafetyRisk(
                    reason: "Blocked credential extraction or self-tampering input",
                    summary: "Blocked sensitive input",
                    preview: String(combinedTerminalLine.prefix(160)),
                    targetApp: appName,
                    targetBundleID: bundleID,
                    actionDigest: digest,
                    hardBlocked: true
                ))
            }
            if browserNames.contains(appName.lowercased()),
               (low.hasPrefix("javascript:") || low.hasPrefix("data:") || low.hasPrefix("file://")) {
                return .hardBlock(SafetyRisk(
                    reason: "Blocked unsafe browser URL scheme injection",
                    summary: "Unsafe browser scheme",
                    preview: String(text.prefix(120)),
                    targetApp: appName,
                    targetBundleID: bundleID,
                    actionDigest: digest,
                    hardBlocked: true
                ))
            }
            if inTerminal {
                if isCatastrophicShellCommand(text) || isCatastrophicShellCommand(combinedTerminalLine) {
                    return .hardBlock(SafetyRisk(
                        reason: "Blocked catastrophic shell command in \(appName)",
                        summary: "Catastrophic terminal input",
                        preview: String(combinedTerminalLine.prefix(240)),
                        targetApp: appName,
                        targetBundleID: bundleID,
                        actionDigest: digest,
                        hardBlocked: true
                    ))
                }
                if dangerousTerminalWords.contains(where: { containsWord($0, in: norm) || containsWord($0, in: combinedNorm) }) {
                    return .confirm(SafetyRisk(
                        reason: "Potentially destructive or privileged command typed into \(appName)",
                        summary: "Type into \(appName)",
                        preview: combinedTerminalLine,
                        targetApp: appName,
                        targetBundleID: bundleID,
                        actionDigest: digest,
                        targetRect: context.targetRect,
                        allowSessionRemember: false
                    ))
                }
            }

        case .key, .holdKey:
            if let hk = InputDriver.canonicalizeHotkey(action.keys ?? []) {
                let isDelete = hk.keyCode == 51 || hk.keyCode == 117
                let isReturn = hk.keyCode == 36
                let isQ = hk.keyCode == 12
                let isW = hk.keyCode == 13
                let isEsc = hk.keyCode == 53

                // Hard-block Lock Screen (Ctrl+Cmd+Q), Log Out (Shift+Cmd+Q / Shift+Opt+Cmd+Q), Force Quit (Opt+Cmd+Esc).
                if isQ && hk.hasCommand && hk.hasControl {
                    return .hardBlock(SafetyRisk(
                        reason: "Blocked Lock Screen shortcut (Ctrl+Cmd+Q)",
                        summary: "Lock Screen blocked",
                        preview: hk.displayString,
                        targetApp: appName,
                        targetBundleID: bundleID,
                        actionDigest: digest,
                        hardBlocked: true
                    ))
                }
                if isQ && hk.hasCommand && hk.hasShift {
                    return .hardBlock(SafetyRisk(
                        reason: "Blocked macOS Log Out shortcut (\(hk.displayString))",
                        summary: "Log Out blocked",
                        preview: hk.displayString,
                        targetApp: appName,
                        targetBundleID: bundleID,
                        actionDigest: digest,
                        hardBlocked: true
                    ))
                }
                if isEsc && hk.hasCommand && hk.hasOption {
                    return .hardBlock(SafetyRisk(
                        reason: "Blocked Force Quit Applications shortcut (Opt+Cmd+Esc)",
                        summary: "Force Quit blocked",
                        preview: hk.displayString,
                        targetApp: appName,
                        targetBundleID: bundleID,
                        actionDigest: digest,
                        hardBlocked: true
                    ))
                }

                if isReturn && isTerminalContext(appName: appName, bundleID: bundleID, context: context) {
                    let buffered = pendingTerminalText(bundleID: bundleID, pid: context.targetPid, windowTitle: context.targetWindowTitle)
                    if !buffered.isEmpty {
                        if isCatastrophicShellCommand(buffered) {
                            return .hardBlock(SafetyRisk(
                                reason: "Blocked executing catastrophic buffered shell command in \(appName)",
                                summary: "Blocked Return in \(appName)",
                                preview: String(buffered.prefix(240)),
                                targetApp: appName,
                                targetBundleID: bundleID,
                                actionDigest: digest,
                                hardBlocked: true
                            ))
                        }
                        let bufNorm = normalizeText(buffered)
                        if dangerousTerminalWords.contains(where: { containsWord($0, in: bufNorm) }) {
                            return .confirm(SafetyRisk(
                                reason: "Execute buffered privileged or destructive command in \(appName)",
                                summary: "Press Return in \(appName)",
                                preview: buffered,
                                targetApp: appName,
                                targetBundleID: bundleID,
                                actionDigest: digest,
                                allowSessionRemember: false
                            ))
                        }
                    }
                }
                if isReturn && !hk.hasShift && messagingAppNames.contains(appName.lowercased()) {
                    return .confirm(SafetyRisk(
                        reason: "Outbound message send shortcut in \(appName)",
                        summary: "Send message in \(appName)",
                        preview: hk.displayString,
                        targetApp: appName,
                        targetBundleID: bundleID,
                        actionDigest: digest
                    ))
                }
                if isReturn && hk.hasCommand && (emailAppNames.contains(appName.lowercased()) || browserNames.contains(appName.lowercased())) {
                    let winLow = context.targetWindowTitle.lowercased()
                    if emailAppNames.contains(appName.lowercased()) || winLow.contains("mail") || winLow.contains("gmail") || winLow.contains("compose") || winLow.contains("outlook") {
                        return .confirm(SafetyRisk(
                            reason: "Outbound email send shortcut (Cmd+Return)",
                            summary: "Send email in \(appName)",
                            preview: hk.displayString,
                            targetApp: appName,
                            targetBundleID: bundleID,
                            actionDigest: digest
                        ))
                    }
                }
                if hk.hasCommand && hk.hasShift && isDelete {
                    return .confirm(SafetyRisk(
                        reason: "Empty Trash / irreversible delete shortcut",
                        summary: "Press Cmd+Shift+Delete",
                        preview: hk.displayString,
                        targetApp: appName,
                        targetBundleID: bundleID,
                        actionDigest: digest
                    ))
                }
                if appName.lowercased() == "finder" && hk.hasCommand && isDelete {
                    return .confirm(SafetyRisk(
                        reason: "Move Finder item to Trash",
                        summary: "Press Cmd+Delete in Finder",
                        preview: hk.displayString,
                        targetApp: appName,
                        targetBundleID: bundleID,
                        actionDigest: digest
                    ))
                }
                // Always prompt on Cmd+Q and Cmd+W even when confirmDestructive is switched off.
                if isQ && hk.hasCommand && !hk.hasShift && !hk.hasControl {
                    return .confirm(SafetyRisk(
                        reason: "Quit application shortcut (Cmd+Q) always requires approval",
                        summary: "Quit \(appName.isEmpty ? "application" : appName)",
                        preview: hk.displayString,
                        targetApp: appName,
                        targetBundleID: bundleID,
                        actionDigest: digest,
                        alwaysAsk: true,
                        allowSessionRemember: false
                    ))
                }
                if isW && hk.hasCommand && !hk.hasControl {
                    return .confirm(SafetyRisk(
                        reason: "Close tab or window shortcut (Cmd+W) always requires approval",
                        summary: "Close window/tab in \(appName.isEmpty ? "application" : appName)",
                        preview: hk.displayString,
                        targetApp: appName,
                        targetBundleID: bundleID,
                        actionDigest: digest,
                        alwaysAsk: true,
                        allowSessionRemember: false
                    ))
                }
            }

        case .openApp:
            let target = (action.app ?? action.target ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let isSafePath = (target.hasPrefix("/Applications/") || target.hasPrefix("/System/Applications/"))
                && target.hasSuffix(".app") && !target.contains("..") && !target.contains("\\")
            if !isSafePath && (target.hasPrefix("-") || target.contains("/") || target.contains("\\") || target.contains("..")) {
                return .hardBlock(SafetyRisk(
                    reason: "Blocked unsafe application path",
                    summary: "Unsafe open_app target",
                    preview: String(target.prefix(120)),
                    targetApp: target,
                    targetBundleID: bundleID,
                    actionDigest: digest,
                    hardBlocked: true
                ))
            }
            if PrivacyShield.isAppExcluded(appName: target, bundleID: "", userExcluded: context.excludedApps) {
                return .hardBlock(SafetyRisk(
                    reason: "Blocked opening Privacy Shield app (\(target))",
                    summary: "Hidden privacy app",
                    preview: target,
                    targetApp: target,
                    targetBundleID: bundleID,
                    actionDigest: digest,
                    hardBlocked: true
                ))
            }

        case .openURL:
            let raw = (action.url ?? action.target ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if PrivacyShield.containsSecret(raw) {
                return .hardBlock(SafetyRisk(
                    reason: "Blocked outbound URL containing a detected secret",
                    summary: "Secret in URL",
                    preview: "[REDACTED_URL]",
                    targetApp: appName,
                    targetBundleID: bundleID,
                    actionDigest: digest,
                    hardBlocked: true
                ))
            }
            let normalized = raw.contains("://") || raw.lowercased().hasPrefix("mailto:") ? raw : "https://\(raw)"
            guard let url = URL(string: normalized), let scheme = url.scheme?.lowercased() else {
                return .hardBlock(SafetyRisk(
                    reason: "Blocked invalid URL",
                    summary: "Unsafe URL",
                    preview: String(raw.prefix(120)),
                    targetApp: appName,
                    targetBundleID: bundleID,
                    actionDigest: digest,
                    hardBlocked: true
                ))
            }
            if scheme == "mailto" {
                if let priv = context.privateModeBundleID, !priv.isEmpty {
                    return .hardBlock(SafetyRisk(
                        reason: "Blocked mailto: launch while Private Mode is active",
                        summary: "Private Mode blocks mailto:",
                        preview: String(raw.prefix(120)),
                        targetApp: appName,
                        targetBundleID: bundleID,
                        actionDigest: digest,
                        hardBlocked: true
                    ))
                }
                if !isSafeMailtoURL(url) {
                    return .hardBlock(SafetyRisk(
                        reason: "Blocked mailto: URL with unsupported parameters (only subject and body are allowed)",
                        summary: "Unsafe mailto: parameters",
                        preview: String(raw.prefix(120)),
                        targetApp: appName,
                        targetBundleID: bundleID,
                        actionDigest: digest,
                        hardBlocked: true
                    ))
                }
                return .confirm(SafetyRisk(
                    reason: "Open new email draft via mailto:",
                    summary: "Draft email",
                    preview: String(raw.prefix(120)),
                    targetApp: appName,
                    targetBundleID: bundleID,
                    actionDigest: digest
                ))
            }
            guard scheme == "http" || scheme == "https" else {
                return .hardBlock(SafetyRisk(
                    reason: "Blocked non-HTTP(S) URL scheme",
                    summary: "Unsafe URL scheme",
                    preview: String(raw.prefix(120)),
                    targetApp: appName,
                    targetBundleID: bundleID,
                    actionDigest: digest,
                    hardBlocked: true
                ))
            }

        case .click, .doubleClick, .menu:
            let labels = [context.targetElementLabel, action.target, action.menuPath]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            let dialogContextLow = "\(context.targetWindowTitle) \(context.focusedElementLabel)".lowercased()
            let dialogSoundsRisky = unambiguousDestructivePhrases.contains { containsWord($0, in: dialogContextLow) }
                || shortButtonDestructiveWords.contains { containsWord($0, in: dialogContextLow) }

            for label in labels {
                let low = label.lowercased()
                let isPhrase = unambiguousDestructivePhrases.contains { containsWord($0, in: low) }
                let isShortWord = label.count <= 36 && shortButtonDestructiveWords.contains { containsWord($0, in: low) }
                let isRiskyDialogOK = dialogSoundsRisky && dialogConfirmWords.contains(low)
                if isPhrase || isShortWord || isRiskyDialogOK {
                    let windowNote = context.targetWindowTitle.isEmpty ? "" : " (\(context.targetWindowTitle))"
                    return .confirm(SafetyRisk(
                        reason: isRiskyDialogOK ? "Confirmation dialog button in destructive context" : "Destructive, outbound, or privileged UI action",
                        summary: "Click \"\(label.prefix(40))\"",
                        preview: "\(label) in \(appName)\(windowNote)",
                        targetApp: appName,
                        targetBundleID: bundleID,
                        actionDigest: digest,
                        targetRect: context.targetRect
                    ))
                }
            }

        default:
            break
        }

        return .allow
    }

    public func requestInteractiveApproval(
        for risk: SafetyRisk,
        timeoutSeconds: Double = 15.0,
        forcePrompt: Bool = false
    ) async -> Bool {
        if risk.hardBlocked { return false }
        if Task.isCancelled || HardwareGuard.shared.isStopTriggered { return false }
        let mustPrompt = forcePrompt || risk.alwaysAsk || RuntimeState.shared.config.confirmDestructive
        if !mustPrompt { return true }
        if !risk.alwaysAsk && isSessionApproved(risk) { return true }

        let reqId = UUID().uuidString
        let now = Date()
        let expiresAt = now.addingTimeInterval(max(1.0, timeoutSeconds))
        pendingRisk = risk
        pendingRequestId = reqId
        pendingOpenedAt = now
        HardwareGuard.shared.setConfirming(true)

        RuntimeState.shared.phase = .confirming
        RuntimeState.shared.statusText = risk.summary
        RuntimeState.shared.pendingConfirmation = PendingConfirmation(
            id: reqId,
            summary: risk.summary,
            reason: risk.reason,
            preview: risk.preview,
            targetApp: risk.targetApp,
            targetRect: risk.targetRect,
            allowSessionRemember: risk.allowSessionRemember,
            openedAt: now,
            expiresAt: expiresAt
        )
        SoundFeedback.play(.confirm)
        if RuntimeState.shared.isVoiceModeEnabled && !VoiceEngine.shared.isListening {
            Task { @MainActor in
                await VoiceEngine.shared.startListening()
            }
        }

        let approved = await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                if Task.isCancelled || HardwareGuard.shared.isStopTriggered {
                    self.pendingRisk = nil
                    self.pendingRequestId = nil
                    self.pendingOpenedAt = nil
                    RuntimeState.shared.pendingConfirmation = nil
                    cont.resume(returning: false)
                    return
                }
                if let prior = pendingContinuation {
                    pendingContinuation = nil
                    prior.resume(returning: false)
                }
                pendingContinuation = cont
                timeoutTask?.cancel()
                let sleepNs = UInt64(max(1.0, timeoutSeconds) * 1_000_000_000)
                timeoutTask = Task { @MainActor [weak self] in
                    do {
                        try await Task.sleep(nanoseconds: sleepNs)
                    } catch {
                        return
                    }
                    guard !Task.isCancelled else { return }
                    self?.resolveInteractiveApproval(requestId: reqId, approved: false, rememberForSession: false, bypassDebounce: true)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.resolveInteractiveApproval(requestId: reqId, approved: false, rememberForSession: false, bypassDebounce: true)
            }
        }
        HardwareGuard.shared.setConfirming(false)
        return approved
    }

    public func resolveInteractiveApproval(
        requestId: String? = nil,
        approved: Bool,
        rememberForSession: Bool,
        bypassDebounce: Bool = false
    ) {
        if let requestId, let current = pendingRequestId, requestId != current {
            return
        }
        // Ignore accidental instant approval within 250ms of prompt display; cancellation is always immediate.
        if approved && !bypassDebounce, let opened = pendingOpenedAt, Date().timeIntervalSince(opened) < 0.25 {
            return
        }
        timeoutTask?.cancel()
        timeoutTask = nil
        if approved && rememberForSession, let risk = pendingRisk {
            approveForSession(risk)
        }
        let hadPending = pendingRequestId != nil
        pendingRisk = nil
        pendingRequestId = nil
        pendingOpenedAt = nil
        HardwareGuard.shared.setConfirming(false)
        RuntimeState.shared.pendingConfirmation = nil
        if hadPending {
            SoundFeedback.play(approved ? .approved : .denied)
        }
        guard let cont = pendingContinuation else { return }
        pendingContinuation = nil
        cont.resume(returning: approved)
    }

    // Allow short spoken yes/no only during active Voice Mode after 0.60 s debounce with silent speakers.
    public nonisolated static func evaluateGuardedVoiceDecision(
        transcript: String,
        voiceModeActive: Bool,
        speakerAudioActive: Bool,
        promptElapsedSeconds: Double
    ) -> GuardedVoiceDecision {
        guard voiceModeActive, !speakerAudioActive, promptElapsedSeconds.isFinite, promptElapsedSeconds >= 0.60 else {
            return .ignore
        }
        let normalized = transcript
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: ".!?,;:"))
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        switch normalized {
        case "yes", "approve":
            return .approve
        case "no", "deny", "cancel":
            return .deny
        default:
            return .ignore
        }
    }

    public nonisolated static func normalizeText(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: "\"", with: "")
            .replacingOccurrences(of: "'", with: "")
            .replacingOccurrences(of: "\\", with: "")
            .lowercased()
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }

    public nonisolated static func containsWord(_ phrase: String, in text: String) -> Bool {
        guard !phrase.isEmpty, !text.isEmpty else { return false }
        var start = text.startIndex
        while let range = text.range(of: phrase, range: start..<text.endIndex) {
            let leftOK = range.lowerBound == text.startIndex || (!text[text.index(before: range.lowerBound)].isLetter && !text[text.index(before: range.lowerBound)].isNumber)
            let rightOK = range.upperBound == text.endIndex || (!text[range.upperBound].isLetter && !text[range.upperBound].isNumber)
            if leftOK && rightOK { return true }
            start = range.upperBound
        }
        return false
    }
}
