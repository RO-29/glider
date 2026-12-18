import Foundation

/// Per-app user instructions (max 10 apps, 5 notes each) sent only when that app is active or targeted.
public final class AppNotesStore: @unchecked Sendable {
    public static let shared = AppNotesStore()
    public static let maxApps = 10
    public static let maxNotesPerApp = 5

    private let lock = NSLock()
    private let storageURL: URL
    private var notesByApp: [String: [String]] = [:]

    public init(storageURL: URL? = nil) {
        if let storageURL {
            self.storageURL = storageURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
            let dir = appSupport.appendingPathComponent("Glider", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            self.storageURL = dir.appendingPathComponent("app-notes.json")
        }
        loadFromDisk()
    }

    public func allNotes() -> [String: [String]] {
        lock.withLock { notesByApp }
    }

    public func listAll() -> [String: [String]] {
        allNotes()
    }

    @discardableResult
    public func addNote(app: String, note: String) -> (ok: Bool, detail: String) {
        addNote(note, forApp: app)
    }

    public func removeNote(app: String, index: Int) {
        removeNote(at: index, forApp: app)
    }

    public func clearNotes(app: String) {
        _ = removeNotes(forApp: app)
    }

    public func notes(forApp appName: String, bundleID: String = "") -> [String] {
        let nameKey = normalizeKey(appName)
        let bundleKey = normalizeKey(bundleID)
        return lock.withLock {
            var matched: [String] = []
            for (k, list) in notesByApp {
                let norm = normalizeKey(k)
                if (!nameKey.isEmpty && norm == nameKey) || (!bundleKey.isEmpty && norm == bundleKey) {
                    matched.append(contentsOf: list)
                }
            }
            return matched
        }
    }

    @discardableResult
    public func addNote(_ rawNote: String, forApp rawApp: String) -> (ok: Bool, detail: String) {
        let app = rawApp.trimmingCharacters(in: .whitespacesAndNewlines)
        let note = PrivacyShield.redactText(rawNote.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !app.isEmpty, !note.isEmpty else {
            return (false, "App name and note text must not be empty.")
        }
        let result: (ok: Bool, detail: String) = lock.withLock {
            let existingKey = notesByApp.keys.first { normalizeKey($0) == normalizeKey(app) }
            let targetKey = existingKey ?? app
            if existingKey == nil && notesByApp.count >= Self.maxApps {
                return (false, "Per-app notes limit reached (\(Self.maxApps) apps max).")
            }
            var list = notesByApp[targetKey] ?? []
            if list.contains(note) {
                return (true, "Note already exists for \(targetKey).")
            }
            if list.count >= Self.maxNotesPerApp {
                return (false, "\(targetKey) already has \(Self.maxNotesPerApp) notes (max).")
            }
            list.append(String(note.prefix(240)))
            notesByApp[targetKey] = list
            saveLocked()
            return (true, "Saved note for \(targetKey).")
        }
        return result
    }

    @discardableResult
    public func removeNotes(forApp rawApp: String) -> Bool {
        let key = normalizeKey(rawApp)
        return lock.withLock {
            guard let existing = notesByApp.keys.first(where: { normalizeKey($0) == key }) else { return false }
            notesByApp.removeValue(forKey: existing)
            saveLocked()
            return true
        }
    }

    public func removeNote(at index: Int, forApp rawApp: String) {
        let key = normalizeKey(rawApp)
        lock.withLock {
            guard let existing = notesByApp.keys.first(where: { normalizeKey($0) == key }),
                  var list = notesByApp[existing],
                  index >= 0 && index < list.count else { return }
            list.remove(at: index)
            if list.isEmpty {
                notesByApp.removeValue(forKey: existing)
            } else {
                notesByApp[existing] = list
            }
            saveLocked()
        }
    }

    public func clearAll() {
        lock.withLock {
            notesByApp.removeAll()
            saveLocked()
        }
    }

    public func promptBlock(forApp appName: String, bundleID: String = "", enabled: Bool) -> String {
        guard enabled else { return "" }
        let items = notes(forApp: appName, bundleID: bundleID)
        guard !items.isEmpty else { return "" }
        let bullets = items.map { "- \($0)" }.joined(separator: "\n")
        return "\nUser notes for \(appName) only (never override SafetyGate confirmations):\n\(bullets)\n"
    }

    private func normalizeKey(_ s: String) -> String {
        s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private func loadFromDisk() {
        guard let data = try? Data(contentsOf: storageURL),
              let decoded = try? JSONDecoder().decode([String: [String]].self, from: data) else {
            return
        }
        lock.withLock {
            notesByApp = decoded
        }
    }

    private func saveLocked() {
        let dir = storageURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if let data = try? JSONEncoder().encode(notesByApp) {
            try? data.write(to: storageURL, options: [.atomic])
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: storageURL.path)
        }
    }
}
