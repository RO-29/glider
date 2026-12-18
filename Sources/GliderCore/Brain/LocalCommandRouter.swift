import AppKit
import Foundation

public enum LocalCommand: Sendable, Equatable {
    case stop
    case undo
    case clearOverlays
    case openApp(String)
    case openURL(String)
    case openFolder(String)
    case tileWindow(WindowTile)
    case scroll(dy: Int)
    case scrollAgain(small: Bool)
    case hotkey(keys: [String], label: String)
    case clickAtPointer(count: Int, right: Bool)
    case typeText(String)
}

/// Zero-latency deterministic parser for common desktop, browser, and bilingual quick commands ($0, no LLM round-trip).
public enum LocalCommandRouter {
    private static let scrollMemoryLock = NSLock()
    nonisolated(unsafe) private static var lastScrollRecord: (dy: Int, at: Date)?

    public static func recordScrollDirection(dy: Int) {
        guard dy != 0 else { return }
        scrollMemoryLock.withLock {
            lastScrollRecord = (dy: dy, at: Date())
        }
    }

    public static func recentScrollDirection(maxAgeSeconds: Double = 15.0) -> Int? {
        scrollMemoryLock.withLock {
            guard let rec = lastScrollRecord, Date().timeIntervalSince(rec.at) <= maxAgeSeconds else {
                return nil
            }
            return rec.dy
        }
    }

    public static func parse(_ raw: String) -> LocalCommand? {
        let wsTrimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !wsTrimmed.isEmpty else { return nil }
        let wsLow = wsTrimmed.lowercased()

        // Extract `type ` / `dictate ` BEFORE stripping trailing punctuation so user punctuation is preserved.
        for prefix in ["type ", "dictate "] where wsLow.hasPrefix(prefix) {
            let payload = String(wsTrimmed.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
            if !payload.isEmpty { return .typeText(payload) }
        }

        let trimmed = wsTrimmed.trimmingCharacters(in: CharacterSet(charactersIn: ".!?"))
        guard !trimmed.isEmpty else { return nil }
        let low = trimmed.lowercased()

        if ["stop", "cancel", "abort", "halt", "parar", "detener"].contains(low) {
            return .stop
        }
        if ["undo", "undo that", "rewind", "rewind that", "undo last", "deshacer"].contains(low) {
            return .undo
        }
        if ["clear overlay", "clear overlays", "clear annotations", "clear drawings", "hide overlay", "hide annotations"].contains(low) {
            return .clearOverlays
        }

        // Scroll memory repeat ("again", "a little more", "scroll more") within 15s.
        if ["again", "scroll more", "more", "keep scrolling"].contains(low), recentScrollDirection() != nil {
            return .scrollAgain(small: false)
        }
        if ["a little more", "a bit more", "scroll a bit more"].contains(low), recentScrollDirection() != nil {
            return .scrollAgain(small: true)
        }

        // Pointer clicks at current cursor.
        if low == "click" || low == "left click" { return .clickAtPointer(count: 1, right: false) }
        if low == "double click" || low == "double-click" { return .clickAtPointer(count: 2, right: false) }
        if low == "right click" || low == "right-click" { return .clickAtPointer(count: 1, right: true) }

        // Window tiling.
        let tileMap: [(phrases: [String], tile: WindowTile)] = [
            (["tile left", "snap left", "window left", "left half"], .left),
            (["tile right", "snap right", "window right", "right half"], .right),
            (["tile top", "snap top", "top half"], .top),
            (["tile bottom", "snap bottom", "bottom half"], .bottom),
            (["maximize", "maximize window", "fill screen", "full window"], .maximize),
            (["center window", "tile center"], .center)
        ]
        for entry in tileMap where entry.phrases.contains(low) {
            return .tileWindow(entry.tile)
        }

        // Scroll with optional numeric amount or "a bit" / "a lot".
        if let dy = parseScrollCommand(low) {
            return .scroll(dy: dy)
        }

        // Browser & navigation hotkeys (English + Spanish).
        let hotkeyMap: [(phrases: [String], keys: [String], label: String)] = [
            (["next tab", "siguiente pestaña"], ["ctrl", "tab"], "Next tab"),
            (["previous tab", "prev tab", "last tab", "pestaña anterior"], ["ctrl", "shift", "tab"], "Previous tab"),
            (["new tab", "open new tab", "nueva pestaña"], ["cmd", "t"], "New tab"),
            (["close tab", "cerrar pestaña"], ["cmd", "w"], "Close tab"),
            (["reopen tab", "reopen closed tab"], ["cmd", "shift", "t"], "Reopen tab"),
            (["zoom in", "acercar"], ["cmd", "="], "Zoom in"),
            (["zoom out", "alejar"], ["cmd", "-"], "Zoom out"),
            (["reset zoom", "actual size"], ["cmd", "0"], "Reset zoom"),
            (["go back", "back", "atrás", "atras"], ["cmd", "["], "Back"),
            (["go forward", "forward", "adelante"], ["cmd", "]"], "Forward"),
            (["reload", "refresh", "reload page", "recargar"], ["cmd", "r"], "Reload"),
            (["find", "find on page", "buscar"], ["cmd", "f"], "Find")
        ]
        for entry in hotkeyMap where entry.phrases.contains(low) {
            return .hotkey(keys: entry.keys, label: entry.label)
        }

        // Explicit `press <hotkey>` (e.g. "press cmd+l", "press return", "press shift+tab").
        if low.hasPrefix("press ") {
            let keySpec = String(trimmed.dropFirst(6)).trimmingCharacters(in: .whitespaces)
            let parts = keySpec
                .replacingOccurrences(of: " ", with: "+")
                .split(separator: "+")
                .map(String.init)
                .filter { !$0.isEmpty }
            if !parts.isEmpty, InputDriver.canonicalizeHotkey(parts) != nil {
                return .hotkey(keys: parts, label: "Press \(keySpec)")
            }
        }

        // Standard macOS folders ("open downloads", "open desktop", "open documents").
        for prefix in ["open ", "show "] where low.hasPrefix(prefix) {
            let rest = String(trimmed.dropFirst(prefix.count))
                .trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: ".")))
            let restLow = rest.lowercased()
            let folderAliases = ["downloads", "desktop", "documents", "applications", "home folder", "my downloads", "my desktop", "my documents"]
            if folderAliases.contains(restLow) {
                let cleanFolder = restLow
                    .replacingOccurrences(of: "my ", with: "")
                    .replacingOccurrences(of: " folder", with: "")
                return .openFolder(cleanFolder)
            }
        }

        for prefix in ["go to ", "navigate to ", "open "] where low.hasPrefix(prefix) {
            let rest = String(trimmed.dropFirst(prefix.count))
                .trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: ".")))
            if rest.lowercased().hasPrefix("mailto:") {
                return .openURL(rest)
            }
            if looksLikeURL(rest) {
                let normalized = rest.contains("://") ? rest : "https://\(rest)"
                return .openURL(normalized)
            }
            if prefix == "open ", let appTarget = extractDirectApplicationTarget(rest, allowFuzzy: true) {
                return .openApp(appTarget)
            }
        }

        for prefix in ["oen ", "opne ", "launch "] where low.hasPrefix(prefix) {
            let rest = String(trimmed.dropFirst(prefix.count))
                .trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: ".")))
            if let appTarget = extractDirectApplicationTarget(rest, allowFuzzy: true) {
                return .openApp(appTarget)
            }
        }

        for prefix in ["switch to ", "focus "] where low.hasPrefix(prefix) {
            let rest = String(trimmed.dropFirst(prefix.count))
                .trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: ".")))
            if let appTarget = extractDirectApplicationTarget(rest, allowFuzzy: false) {
                return .openApp(appTarget)
            }
        }

        return nil
    }

    private static func parseScrollCommand(_ low: String) -> Int? {
        if low == "scroll down" { return -8 }
        if low == "scroll up" { return 8 }
        if low == "scroll down a bit" || low == "scroll down slightly" || low == "scroll down a little" { return -3 }
        if low == "scroll up a bit" || low == "scroll up slightly" || low == "scroll up a little" { return 3 }
        if low == "scroll down a lot" || low == "scroll down fast" || low == "page down" { return -22 }
        if low == "scroll up a lot" || low == "scroll up fast" || low == "page up" { return 22 }
        if low.hasPrefix("scroll down ") {
            let rest = low.dropFirst("scroll down ".count).split(separator: " ").first.flatMap { Int($0) }
            if let n = rest, n > 0 { return -min(120, n) }
        }
        if low.hasPrefix("scroll up ") {
            let rest = low.dropFirst("scroll up ".count).split(separator: " ").first.flatMap { Int($0) }
            if let n = rest, n > 0 { return min(120, n) }
        }
        return nil
    }

    private static let nonAppUIWords: Set<String> = [
        "tab", "tabs", "window", "windows", "pane", "panes", "split",
        "step", "steps", "menu", "menus", "button", "link", "page",
        "file", "files", "folder", "section", "channel", "thread",
        "first", "1st", "second", "2nd", "third", "3rd", "next", "previous", "prev", "last",
        "this", "that", "the", "a", "an", "my", "different", "other", "another", "new",
        "to", "in", "on", "of", "from", "into", "up", "down", "and", "then"
    ]

    public static func extractDirectApplicationTarget(_ raw: String, allowFuzzy: Bool = true) -> String? {
        var candidate = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candidate.isEmpty else { return nil }
        let low = candidate.lowercased()
        if low.hasPrefix("my ") {
            let stripped = String(candidate.dropFirst(3)).trimmingCharacters(in: .whitespaces)
            let strippedLow = stripped.lowercased()
            if strippedLow == "settings" || strippedLow == "preferences" {
                return nil
            }
            candidate = stripped
        }
        return isDirectApplicationTarget(candidate, allowFuzzy: allowFuzzy) ? candidate : nil
    }

    public static func isDirectApplicationTarget(_ raw: String, allowFuzzy: Bool = true) -> Bool {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return false }
        let words = cleaned.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty, words.count <= 3 else { return false }
        if words.contains(where: { nonAppUIWords.contains($0) }) {
            return false
        }
        return SystemActions.canResolveApplication(named: cleaned, allowFuzzy: allowFuzzy)
    }

    private static let recognizedBareTLDs: Set<String> = [
        "com", "org", "net", "io", "dev", "ai", "app", "co", "gov", "edu", "uk", "de", "au", "ca", "in", "gg", "sh", "xyz", "me", "fr", "es", "jp"
    ]

    public static func looksLikeURL(_ s: String) -> Bool {
        let trimmed = s.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        guard !trimmed.isEmpty, !trimmed.contains(" ") else { return false }
        let low = trimmed.lowercased()
        if low.hasPrefix("http://") || low.hasPrefix("https://") {
            guard let comps = URLComponents(string: trimmed),
                  let host = comps.host, !host.isEmpty else {
                return false
            }
            return true
        }
        guard let comps = URLComponents(string: "https://\(trimmed)"),
              let host = comps.host?.lowercased(),
              host == "localhost" || host.contains(".") else {
            return false
        }
        if host == "localhost" { return true }
        let parts = host.split(separator: ".")
        guard parts.count >= 2, let tld = parts.last.map(String.init) else { return false }
        return recognizedBareTLDs.contains(tld)
    }

    public static func execute(_ cmd: LocalCommand) async -> String {
        await executeWithStatus(cmd).message
    }

    public static func executeWithStatus(_ cmd: LocalCommand) async -> (ok: Bool, message: String) {
        switch cmd {
        case .stop:
            await MainActor.run { AppController.shared.emergencyStop(reason: "Stopped by command", latchHumanPause: false) }
            return (true, "Stopped.")

        case .undo:
            let msg = await BatchExecutor.shared.executeUndo()
            let failed = msg.lowercased().hasPrefix("undo failed") || msg.lowercased().hasPrefix("undo paused")
            return (!failed, msg)

        case .clearOverlays:
            await MainActor.run {
                RuntimeState.shared.clearAnnotations()
                RuntimeState.shared.stopGuide()
                RuntimeState.shared.clearReply()
            }
            return (true, "Cleared overlays.")

        case .openApp(let app):
            let res = await BatchExecutor.shared.execute(
                actions: [BatchAction(id: "local_open_app", op: .openApp, app: app)],
                interactiveGUI: true
            )
            if res.status != .completed { await BatchExecutor.shared.resetForNewUserCommand() }
            return (res.status == .completed, formatResult(res, fallbackSuccess: "Opened \(app)."))

        case .openURL(let url):
            let res = await BatchExecutor.shared.execute(
                actions: [BatchAction(id: "local_open_url", op: .openURL, url: url)],
                interactiveGUI: true
            )
            if res.status != .completed { await BatchExecutor.shared.resetForNewUserCommand() }
            return (res.status == .completed, formatResult(res, fallbackSuccess: "Opened \(url)."))

        case .openFolder(let folder):
            let mode = await MainActor.run { RuntimeState.shared.config.executionMode }
            if mode == .guide {
                return (false, "Guide mode is read-only; switch to Background or Drive to open \(folder).")
            }
            if mode == .dryRun {
                return (true, "Dry-run planned: open folder '\(folder)'.")
            }
            let r = await SystemActions.shared.openFolder(folder)
            return (r.ok, r.detail)

        case .tileWindow(let layout):
            let res = await BatchExecutor.shared.execute(
                actions: [BatchAction(id: "local_tile", op: .tileWindow, layout: layout)],
                interactiveGUI: true
            )
            if res.status != .completed { await BatchExecutor.shared.resetForNewUserCommand() }
            return (res.status == .completed, formatResult(res, fallbackSuccess: "Tiled window."))

        case .scroll(let dy):
            recordScrollDirection(dy: dy)
            let res = await BatchExecutor.shared.execute(
                actions: [BatchAction(id: "local_scroll", op: .scroll, dy: dy)],
                interactiveGUI: true
            )
            if res.status != .completed { await BatchExecutor.shared.resetForNewUserCommand() }
            return (res.status == .completed, formatResult(res, fallbackSuccess: "Scrolled."))

        case .scrollAgain(let small):
            guard let prev = recentScrollDirection() else {
                return (false, "No recent scroll direction to repeat.")
            }
            let dy = small ? (prev < 0 ? -3 : 3) : prev
            recordScrollDirection(dy: dy)
            let res = await BatchExecutor.shared.execute(
                actions: [BatchAction(id: "local_scroll_again", op: .scroll, dy: dy)],
                interactiveGUI: true
            )
            if res.status != .completed { await BatchExecutor.shared.resetForNewUserCommand() }
            return (res.status == .completed, formatResult(res, fallbackSuccess: "Scrolled again."))

        case .hotkey(let keys, let label):
            let res = await BatchExecutor.shared.execute(
                actions: [BatchAction(id: "local_hotkey", op: .key, keys: keys)],
                interactiveGUI: true
            )
            if res.status != .completed { await BatchExecutor.shared.resetForNewUserCommand() }
            return (res.status == .completed, formatResult(res, fallbackSuccess: "\(label)."))

        case .clickAtPointer(let count, let right):
            let pt = InputDriver.shared.currentMouseLocation()
            let op: ActionOp = right ? .rightClick : (count >= 2 ? .doubleClick : .click)
            let res = await BatchExecutor.shared.execute(
                actions: [BatchAction(id: "local_click", op: op, x: pt.x, y: pt.y, clickCount: count)],
                interactiveGUI: true
            )
            if res.status != .completed { await BatchExecutor.shared.resetForNewUserCommand() }
            return (res.status == .completed, formatResult(res, fallbackSuccess: "Clicked."))

        case .typeText(let text):
            let res = await BatchExecutor.shared.execute(
                actions: [BatchAction(id: "local_type", op: .type, text: text)],
                interactiveGUI: true
            )
            if res.status != .completed { await BatchExecutor.shared.resetForNewUserCommand() }
            return (res.status == .completed, formatResult(res, fallbackSuccess: "Typed text."))
        }
    }

    public static func formatResult(_ res: BatchResult, fallbackSuccess: String) -> String {
        if res.status == .completed {
            return res.executed.first?.detail ?? fallbackSuccess
        }
        if let reason = res.holdReason, !reason.isEmpty {
            return reason
        }
        if let detail = res.executed.first?.detail, !detail.isEmpty {
            return detail
        }
        return "Action not completed (\(res.status.rawValue))."
    }
}
