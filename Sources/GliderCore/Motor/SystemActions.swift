import AppKit
import Foundation

public struct SystemActionResult: Sendable {
    public let ok: Bool
    public let detail: String
    public let openedNewTab: Bool

    public init(ok: Bool, detail: String, openedNewTab: Bool = false) {
        self.ok = ok
        self.detail = detail
        self.openedNewTab = openedNewTab
    }
}

public actor SystemActions {
    public static let shared = SystemActions()

    private init() {}

    // Exclude ambiguous single-word nouns like "code" or "settings" so natural-language prompts are not hijacked.
    private nonisolated static let knownAppAliases: [String: (names: [String], bundleIDs: [String])] = [
        "vscode": (["Visual Studio Code", "Visual Studio Code - Insiders"], ["com.microsoft.VSCode", "com.microsoft.VSCodeInsiders"]),
        "vs code": (["Visual Studio Code", "Visual Studio Code - Insiders"], ["com.microsoft.VSCode", "com.microsoft.VSCodeInsiders"]),
        "visual studio": (["Visual Studio Code"], ["com.microsoft.VSCode"]),
        "visual studio code": (["Visual Studio Code"], ["com.microsoft.VSCode"]),
        "vscodium": (["VSCodium"], ["com.visualstudio.code.oss"]),
        "chrome": (["Google Chrome"], ["com.google.Chrome"]),
        "google chrome": (["Google Chrome"], ["com.google.Chrome"]),
        "brave": (["Brave Browser"], ["com.brave.Browser"]),
        "edge": (["Microsoft Edge"], ["com.microsoft.edgemac"]),
        "firefox": (["Firefox"], ["org.mozilla.firefox"]),
        "iterm": (["iTerm", "iTerm2"], ["com.googlecode.iterm2"]),
        "iterm2": (["iTerm", "iTerm2"], ["com.googlecode.iterm2"]),
        "terminal": (["Terminal"], ["com.apple.Terminal"]),
        "finder": (["Finder"], ["com.apple.finder"]),
        "system settings": (["System Settings"], ["com.apple.systempreferences"]),
        "system preferences": (["System Settings"], ["com.apple.systempreferences"]),
        "activity monitor": (["Activity Monitor"], ["com.apple.ActivityMonitor"])
    ]

    private struct InstalledAppEntry: Sendable {
        let baseLower: String
        let baseCompact: String
        let localizedLower: String
        let localizedCompact: String
        let url: URL
    }

    private nonisolated static let appScanLock = NSLock()
    nonisolated(unsafe) private static var cachedInstalledApps: (fetchedAt: CFAbsoluteTime, entries: [InstalledAppEntry])?

    private nonisolated static func installedApplications() -> [InstalledAppEntry] {
        let now = CFAbsoluteTimeGetCurrent()
        if let cached = appScanLock.withLock({ cachedInstalledApps }), (now - cached.fetchedAt) < 10.0 {
            return cached.entries
        }
        let searchDirs = [
            "/Applications",
            "/System/Applications",
            "/System/Applications/Utilities",
            "/System/Library/CoreServices",
            "/System/Volumes/Preboot/Cryptexes/App/System/Applications",
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications").path
        ]
        var entries: [InstalledAppEntry] = []
        for dir in searchDirs {
            guard let items = try? FileManager.default.contentsOfDirectory(atPath: dir) else { continue }
            for item in items where item.hasSuffix(".app") {
                let base = String(item.dropLast(4)).lowercased()
                let url = URL(fileURLWithPath: dir).appendingPathComponent(item)
                let localized = FileManager.default.displayName(atPath: url.path)
                    .replacingOccurrences(of: ".app", with: "", options: .caseInsensitive)
                    .lowercased()
                entries.append(InstalledAppEntry(
                    baseLower: base,
                    baseCompact: compactAlphanumeric(base),
                    localizedLower: localized,
                    localizedCompact: compactAlphanumeric(localized),
                    url: url
                ))
            }
        }
        appScanLock.withLock { cachedInstalledApps = (now, entries) }
        return entries
    }

    @MainActor
    @discardableResult
    public static func activateApplicationOnMain(_ app: NSRunningApplication) -> Bool {
        guard !app.isTerminated else { return false }
        if app.isHidden {
            app.unhide()
        }
        if NSApp.isActive {
            if #available(macOS 14.0, *) {
                NSApp.yieldActivation(to: app)
            }
        }
        let ok: Bool
        if #available(macOS 14.0, *) {
            ok = app.activate()
        } else {
            ok = app.activate(options: [.activateIgnoringOtherApps])
        }
        if NSApp.isActive {
            NSApp.deactivate()
        }
        return ok
    }

    private static func runOpenCLI(bundlePath: String) async -> Bool {
        await withCheckedContinuation { cont in
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            proc.arguments = ["-a", bundlePath]
            proc.standardInput = FileHandle.nullDevice
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            proc.terminationHandler = { p in
                cont.resume(returning: p.terminationStatus == 0)
            }
            do {
                try proc.run()
            } catch {
                cont.resume(returning: false)
            }
        }
    }

    private func isAppFrontAndVisible(pid: pid_t) async -> Bool {
        let frontPID = await MainActor.run { NSWorkspace.shared.frontmostApplication?.processIdentifier }
        guard frontPID == pid else { return false }
        return ScreenStream.shared.hasOnScreenWindow(pid: pid)
    }

    @discardableResult
    public func activateRunningApp(_ app: NSRunningApplication, reopenIfNeeded: Bool = true) async -> Bool {
        guard !app.isTerminated else { return false }
        let pid = app.processIdentifier
        _ = await MainActor.run { Self.activateApplicationOnMain(app) }
        let axRaise = AccessibilityTree.shared.activateAndRaiseApp(pid: pid)
        let hasExistingWindow = axRaise.windowCount > 0 || ScreenStream.shared.hasAnyNormalWindow(pid: pid)

        if !reopenIfNeeded {
            for _ in 0..<8 {
                let frontPID = await MainActor.run { NSWorkspace.shared.frontmostApplication?.processIdentifier }
                if frontPID == pid { return true }
                _ = AccessibilityTree.shared.activateFrontmostOnly(pid: pid)
                try? await Task.sleep(nanoseconds: 40_000_000)
            }
            let finalPID = await MainActor.run { NSWorkspace.shared.frontmostApplication?.processIdentifier }
            return finalPID == pid
        }

        // Allow up to 1.08s for Full-Screen Tile Space transitions before attempting any fallback.
        if hasExistingWindow {
            let pollCount = axRaise.unminimizedAny ? 30 : 27
            for i in 0..<pollCount {
                if await isAppFrontAndVisible(pid: pid) {
                    return true
                }
                if i == 10 {
                    _ = await MainActor.run { Self.activateApplicationOnMain(app) }
                    _ = AccessibilityTree.shared.activateAndRaiseApp(pid: pid)
                }
                try? await Task.sleep(nanoseconds: 40_000_000)
            }
        } else {
            try? await Task.sleep(nanoseconds: 60_000_000)
            if await isAppFrontAndVisible(pid: pid) {
                return true
            }
        }

        // Never send reopen (`open -a`) when the app already owns a window on another Full-Screen Space,
        // because reopen spawns a new window on the Desktop Space and strands the user on an empty Desktop.
        if !hasExistingWindow, let bundleURL = app.bundleURL {
            let cliOpened = await Self.runOpenCLI(bundlePath: bundleURL.path)
            if !cliOpened {
                let cfg = NSWorkspace.OpenConfiguration()
                cfg.activates = true
                _ = try? await NSWorkspace.shared.openApplication(at: bundleURL, configuration: cfg)
            }
            _ = AccessibilityTree.shared.activateAndRaiseApp(pid: pid)
            for _ in 0..<18 {
                if await isAppFrontAndVisible(pid: pid) {
                    return true
                }
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
        }

        if !ScreenStream.shared.hasOnScreenWindow(pid: pid) {
            _ = AccessibilityTree.shared.activateAndRaiseApp(pid: pid)
            if AccessibilityTree.shared.selectFirstWindowFromWindowMenu(pid: pid) {
                for _ in 0..<16 {
                    if await isAppFrontAndVisible(pid: pid) {
                        return true
                    }
                    try? await Task.sleep(nanoseconds: 50_000_000)
                }
            }
        }

        return await isAppFrontAndVisible(pid: pid)
    }

    public nonisolated static func canResolveApplication(named query: String, allowFuzzy: Bool = true) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if findRunningApplication(named: trimmed, allowPrefix: false, allowSubstringFallback: false, allowFuzzy: allowFuzzy) != nil {
            return true
        }
        return resolveApplicationURLStatic(named: trimmed, allowPrefix: false, allowSubstringFallback: false, allowFuzzy: allowFuzzy) != nil
    }

    public func openFolder(_ folderName: String) async -> SystemActionResult {
        let low = folderName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let home = FileManager.default.homeDirectoryForCurrentUser
        let url: URL
        switch low {
        case "downloads", "download": url = home.appendingPathComponent("Downloads")
        case "desktop": url = home.appendingPathComponent("Desktop")
        case "documents", "docs": url = home.appendingPathComponent("Documents")
        case "applications", "apps": url = URL(fileURLWithPath: "/Applications")
        case "home": url = home
        default:
            return SystemActionResult(ok: false, detail: "Unknown standard folder '\(folderName)'")
        }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true
        do {
            _ = try await NSWorkspace.shared.open(url, configuration: cfg)
            return SystemActionResult(ok: true, detail: "Opened \(url.lastPathComponent)")
        } catch {
            return SystemActionResult(ok: false, detail: "Failed to open \(folderName): \(error.localizedDescription)")
        }
    }

    public func openMailto(_ rawMailto: String, privateModeActive: Bool) async -> SystemActionResult {
        guard !privateModeActive else {
            return SystemActionResult(ok: false, detail: "Blocked mailto: launch in Private Mode")
        }
        guard let url = SafetyGate.validatedMailtoURL(rawMailto) else {
            return SystemActionResult(ok: false, detail: "Blocked invalid or unsafe mailto: URL")
        }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true
        do {
            _ = try await NSWorkspace.shared.open(url, configuration: cfg)
            return SystemActionResult(ok: true, detail: "Opened email draft")
        } catch {
            return SystemActionResult(ok: false, detail: "Failed to open mailto: \(error.localizedDescription)")
        }
    }

    public func openApp(_ query: String, excludedApps: Set<String> = [], activate: Bool = true) async -> SystemActionResult {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return SystemActionResult(ok: false, detail: "Empty app name") }

        if PrivacyShield.isAppExcluded(appName: trimmed, bundleID: "", userExcluded: excludedApps) {
            return SystemActionResult(ok: false, detail: "Blocked opening Privacy Shield app (\(trimmed))")
        }

        if let running = Self.findRunningApplication(named: trimmed, allowPrefix: true, allowSubstringFallback: true, allowFuzzy: true) {
            let appName = running.localizedName ?? trimmed
            if PrivacyShield.isAppExcluded(appName: appName, bundleID: running.bundleIdentifier ?? "", userExcluded: excludedApps) {
                return SystemActionResult(ok: false, detail: "Blocked activating Privacy Shield app")
            }
            if !activate {
                return SystemActionResult(ok: true, detail: "\(appName) is already running (background)")
            }
            let ok = await activateRunningApp(running, reopenIfNeeded: true)
            if ok {
                return SystemActionResult(ok: true, detail: "Opened \(appName)")
            }
            return SystemActionResult(ok: false, detail: "Could not bring a visible window of \(appName) to the front")
        }

        guard let appURL = Self.resolveApplicationURLStatic(named: trimmed, allowPrefix: true, allowSubstringFallback: true, allowFuzzy: true) else {
            return SystemActionResult(ok: false, detail: "Could not find installed app '\(trimmed)'")
        }
        let appDisplayName = appURL.deletingPathExtension().lastPathComponent
        let targetBundleID = Bundle(url: appURL)?.bundleIdentifier ?? ""
        if PrivacyShield.isAppExcluded(appName: appDisplayName, bundleID: targetBundleID, userExcluded: excludedApps) {
            return SystemActionResult(ok: false, detail: "Blocked opening Privacy Shield app (\(appDisplayName))")
        }

        if !activate {
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = false
            do {
                _ = try await NSWorkspace.shared.openApplication(at: appURL, configuration: cfg)
                return SystemActionResult(ok: true, detail: "Launched \(appDisplayName) in background")
            } catch {
                return SystemActionResult(ok: false, detail: "Failed to launch \(appDisplayName): \(error.localizedDescription)")
            }
        }

        let cliOpened = await Self.runOpenCLI(bundlePath: appURL.path)
        if !cliOpened {
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = true
            do {
                _ = try await NSWorkspace.shared.openApplication(at: appURL, configuration: cfg)
            } catch {
                return SystemActionResult(ok: false, detail: "Failed to open \(appDisplayName): \(error.localizedDescription)")
            }
        }

        for _ in 0..<30 {
            let launched: NSRunningApplication? = {
                if !targetBundleID.isEmpty,
                   let byBundle = NSRunningApplication.runningApplications(withBundleIdentifier: targetBundleID).first(where: { !$0.isTerminated }) {
                    return byBundle
                }
                return Self.findRunningApplication(named: appDisplayName, allowPrefix: false, allowSubstringFallback: false, allowFuzzy: false)
            }()
            if let launched {
                if launched.activationPolicy != .regular {
                    return SystemActionResult(ok: true, detail: "Opened \(appDisplayName)")
                }
                _ = AccessibilityTree.shared.activateAndRaiseApp(pid: launched.processIdentifier)
                if await isAppFrontAndVisible(pid: launched.processIdentifier) {
                    return SystemActionResult(ok: true, detail: "Opened \(launched.localizedName ?? appDisplayName)")
                }
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return SystemActionResult(ok: false, detail: "Launched \(appDisplayName), but no visible window appeared within 3 seconds")
    }

    public nonisolated static func canonicalURLKey(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = trimmed.contains("://") ? trimmed : "https://\(trimmed)"
        guard var comps = URLComponents(string: normalized),
              let scheme = comps.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = comps.host?.lowercased(), !host.isEmpty else {
            return nil
        }
        let cleanHost = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        var path = comps.path
        while path.hasSuffix("/") && path.count > 1 { path.removeLast() }
        if path == "/" { path = "" }
        let query = comps.percentEncodedQuery.map { "?\($0)" } ?? ""
        comps.host = cleanHost
        return "\(cleanHost)\(path)\(query)"
    }

    public func openURL(_ rawURL: String, reuseExistingTab: Bool = true, activateBrowser: Bool = true) async -> SystemActionResult {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = trimmed.contains("://") ? trimmed : "https://\(trimmed)"
        guard let url = URL(string: normalized),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let matchKey = Self.canonicalURLKey(normalized) else {
            return SystemActionResult(ok: false, detail: "Blocked invalid or non-HTTP(S) URL")
        }

        if reuseExistingTab {
            if await focusExistingBrowserTab(matchingKey: matchKey, activate: activateBrowser) {
                return SystemActionResult(ok: true, detail: "Switched to existing tab for \(matchKey)", openedNewTab: false)
            }
        }

        if Task.isCancelled || HardwareGuard.shared.isStopTriggered || HardwareGuard.shared.isTakeoverTriggered {
            return SystemActionResult(ok: false, detail: "Cancelled before opening URL")
        }

        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = activateBrowser
        do {
            _ = try await NSWorkspace.shared.open(url, configuration: cfg)
            return SystemActionResult(ok: true, detail: "Opened \(url.absoluteString)", openedNewTab: true)
        } catch {
            return SystemActionResult(ok: false, detail: "Failed to open URL: \(error.localizedDescription)")
        }
    }

    public func closeBrowserTab(matchingURL: String) async -> SystemActionResult {
        guard let matchKey = Self.canonicalURLKey(matchingURL) else {
            return SystemActionResult(ok: false, detail: "Invalid URL to close")
        }
        for browser in ["Google Chrome", "Brave Browser", "Arc", "Safari"] {
            guard isAppRunning(named: browser) else { continue }
            let script = makeBrowserTabScript(browser: browser, matchKey: matchKey, action: .close, activate: false)
            if await runAppleScriptOnMain(script) == "ok" {
                return SystemActionResult(ok: true, detail: "Closed \(browser) tab for \(matchKey)")
            }
        }
        return SystemActionResult(ok: false, detail: "No matching browser tab found")
    }

    public func focusWindow(windowID: UInt32, excludedApps: Set<String> = []) async -> SystemActionResult {
        let windows = ScreenStream.shared.listWindows(excludedApps: excludedApps)
        guard let target = windows.first(where: { $0.windowId == windowID }) else {
            return SystemActionResult(ok: false, detail: "Window #\(windowID) not found")
        }
        guard let app = NSRunningApplication(processIdentifier: target.pid) else {
            return SystemActionResult(ok: false, detail: "Process \(target.pid) not found")
        }
        _ = await activateRunningApp(app)
        let raised = AccessibilityTree.shared.raiseWindow(
            pid: target.pid,
            title: target.title,
            frame: target.frame.cgRect
        )
        let suffix = raised ? "" : " (app activated; AX raise unsupported)"
        return SystemActionResult(ok: true, detail: "Focused \(target.appName) window #\(windowID)\(suffix)")
    }

    public nonisolated func getClipboard() -> String? {
        NSPasteboard.general.string(forType: .string)
    }

    @discardableResult
    public nonisolated func setClipboard(_ text: String) -> Bool {
        let pb = NSPasteboard.general
        pb.clearContents()
        return pb.setString(text, forType: .string)
    }

    private enum TabScriptAction {
        case focus
        case close
    }

    private func focusExistingBrowserTab(matchingKey: String, activate: Bool) async -> Bool {
        for browser in ["Google Chrome", "Brave Browser", "Arc", "Safari"] {
            guard isAppRunning(named: browser) else { continue }
            let script = makeBrowserTabScript(browser: browser, matchKey: matchingKey, action: .focus, activate: activate)
            if await runAppleScriptOnMain(script) == "ok" {
                return true
            }
        }
        return false
    }

    private func makeBrowserTabScript(browser: String, matchKey: String, action: TabScriptAction, activate: Bool) -> String {
        let escapedKey = escapeAS(matchKey)
        let activateLine = activate ? "activate" : ""
        let actionBody: String
        switch action {
        case .close:
            actionBody = "close t\nreturn \"ok\""
        case .focus:
            if browser == "Safari" {
                actionBody = "set current tab of w to t\nset index of w to 1\n\(activateLine)\nreturn \"ok\""
            } else {
                actionBody = "set active tab index of w to idx\nset index of w to 1\n\(activateLine)\nreturn \"ok\""
            }
        }
        // Match exact scheme+host+path variants so path suffixes on another domain never match.
        return """
        tell application "\(escapeAS(browser))"
          repeat with w in windows
            set idx to 1
            repeat with t in tabs of w
              set rawUrl to (URL of t as text)
              if rawUrl is "https://\(escapedKey)" or rawUrl is "https://\(escapedKey)/" or rawUrl is "http://\(escapedKey)" or rawUrl is "http://\(escapedKey)/" or rawUrl is "https://www.\(escapedKey)" or rawUrl is "https://www.\(escapedKey)/" or rawUrl is "http://www.\(escapedKey)" or rawUrl is "http://www.\(escapedKey)/" then
                \(actionBody)
              end if
              set idx to idx + 1
            end repeat
          end repeat
        end tell
        return "miss"
        """
    }

    private func isAppRunning(named name: String) -> Bool {
        NSWorkspace.shared.runningApplications.contains {
            ($0.localizedName ?? "").caseInsensitiveCompare(name) == .orderedSame
        }
    }

    @MainActor
    private func runAppleScriptOnMain(_ source: String) -> String? {
        var errorDict: NSDictionary?
        guard let script = NSAppleScript(source: source) else { return nil }
        let res = script.executeAndReturnError(&errorDict)
        if errorDict != nil { return nil }
        return res.stringValue
    }

    private func escapeAS(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }

    private nonisolated static func compactAlphanumeric(_ s: String) -> String {
        String(s.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
    }

    public nonisolated static func isWithinOneEdit(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        let ac = Array(a)
        let bc = Array(b)
        let m = ac.count
        let n = bc.count
        if abs(m - n) > 1 { return false }
        var i = 0
        var j = 0
        var edits = 0
        while i < m && j < n {
            if ac[i] == bc[j] {
                i += 1
                j += 1
            } else {
                // Only accept an adjacent transposition when no earlier edit has occurred.
                if edits == 0 && i + 1 < m && j + 1 < n && ac[i] == bc[j + 1] && ac[i + 1] == bc[j] {
                    return Array(ac[(i + 2)...]) == Array(bc[(j + 2)...])
                }
                edits += 1
                if edits > 1 { return false }
                if m > n {
                    i += 1
                } else if n > m {
                    j += 1
                } else {
                    i += 1
                    j += 1
                }
            }
        }
        if i < m || j < n { edits += 1 }
        return edits <= 1
    }

    private nonisolated static func resolvedAliasCandidates(for raw: String, allowFuzzy: Bool) -> (names: [String], bundleIDs: [String])? {
        let low = raw.lowercased().replacingOccurrences(of: ".app", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        if let exact = knownAppAliases[low] { return exact }
        let compact = compactAlphanumeric(low)
        for (key, val) in knownAppAliases where compactAlphanumeric(key) == compact {
            return val
        }
        if allowFuzzy && compact.count >= 5 {
            for (key, val) in knownAppAliases {
                let kc = compactAlphanumeric(key)
                if kc.count >= 5 && isWithinOneEdit(compact, kc) {
                    return val
                }
            }
        }
        return nil
    }

    private nonisolated static func findRunningApplication(
        named query: String,
        allowPrefix: Bool,
        allowSubstringFallback: Bool,
        allowFuzzy: Bool
    ) -> NSRunningApplication? {
        let low = query.lowercased().replacingOccurrences(of: ".app", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        let compact = compactAlphanumeric(low)
        guard !low.isEmpty else { return nil }
        let regularApps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular && !$0.isTerminated }

        if let alias = resolvedAliasCandidates(for: low, allowFuzzy: allowFuzzy) {
            for bid in alias.bundleIDs {
                if let hit = regularApps.first(where: { ($0.bundleIdentifier ?? "").caseInsensitiveCompare(bid) == .orderedSame }) {
                    return hit
                }
            }
            for name in alias.names {
                if let hit = regularApps.first(where: { ($0.localizedName ?? "").caseInsensitiveCompare(name) == .orderedSame }) {
                    return hit
                }
            }
        }

        if let exact = regularApps.first(where: { app in
            let name = (app.localizedName ?? "").lowercased()
            let bid = (app.bundleIdentifier ?? "").lowercased()
            let bidTail = bid.split(separator: ".").last.map(String.init) ?? ""
            return name == low || bid == low || (!compact.isEmpty && (compactAlphanumeric(name) == compact || bidTail == compact))
        }) {
            return exact
        }

        if allowPrefix && low.count >= 4, let prefix = regularApps.first(where: { app in
            let name = (app.localizedName ?? "").lowercased()
            return name.hasPrefix(low) || compactAlphanumeric(name).hasPrefix(compact)
        }) {
            return prefix
        }

        if allowSubstringFallback && low.count >= 4, let sub = regularApps.first(where: { app in
            let name = (app.localizedName ?? "").lowercased()
            return name.contains(low) || compactAlphanumeric(name).contains(compact)
        }) {
            return sub
        }

        if allowFuzzy && compact.count >= 5, let fuzzy = regularApps.first(where: { app in
            let nc = compactAlphanumeric(app.localizedName ?? "")
            return nc.count >= 5 && isWithinOneEdit(compact, nc)
        }) {
            return fuzzy
        }

        return nil
    }

    private nonisolated static func resolveApplicationURLStatic(
        named query: String,
        allowPrefix: Bool,
        allowSubstringFallback: Bool,
        allowFuzzy: Bool = false
    ) -> URL? {
        if query.hasPrefix("/") && query.hasSuffix(".app") && FileManager.default.fileExists(atPath: query) {
            return URL(fileURLWithPath: query)
        }
        let low = query.lowercased().replacingOccurrences(of: ".app", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        let compact = compactAlphanumeric(low)
        guard !low.isEmpty else { return nil }

        if let alias = resolvedAliasCandidates(for: low, allowFuzzy: allowFuzzy) {
            for bid in alias.bundleIDs {
                if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bid) {
                    return url
                }
            }
            for candidateName in alias.names {
                if let url = resolveApplicationURLStatic(named: candidateName, allowPrefix: false, allowSubstringFallback: false, allowFuzzy: false) {
                    return url
                }
            }
        }

        var localizedExactHits: [URL] = []
        var prefixHit: URL?
        var partialHit: URL?
        var fuzzyHit: URL?
        for entry in installedApplications() {
            if entry.baseLower == low || (!compact.isEmpty && entry.baseCompact == compact) {
                return entry.url
            }
            if entry.localizedLower == low || (!compact.isEmpty && entry.localizedCompact == compact) {
                localizedExactHits.append(entry.url)
            }
            if allowPrefix && prefixHit == nil && low.count >= 4 && (entry.baseLower.hasPrefix(low) || entry.baseCompact.hasPrefix(compact)) {
                prefixHit = entry.url
            }
            if allowSubstringFallback && partialHit == nil && low.count >= 4 && (entry.baseLower.contains(low) || entry.baseCompact.contains(compact)) {
                partialHit = entry.url
            }
            if allowFuzzy && fuzzyHit == nil && compact.count >= 5 && entry.baseCompact.count >= 5 && isWithinOneEdit(compact, entry.baseCompact) {
                fuzzyHit = entry.url
            }
        }
        // Only accept localized display-name match when unambiguous.
        if localizedExactHits.count == 1 {
            return localizedExactHits[0]
        }
        return prefixHit ?? partialHit ?? fuzzyHit
    }
}
