import Foundation

public enum AgentTaskStatus: String, Codable, Sendable {
    case pending
    case active
    case needsInput = "needs_input"
    case done
    case stopped
    case failed
}

public struct AgentTaskRecord: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public var title: String
    public var status: AgentTaskStatus
    public var mode: ExecutionMode
    public var provider: String
    public var notes: [String]
    public var summary: String
    public let createdAt: Date
    public var updatedAt: Date

    public init(
        id: String,
        title: String,
        status: AgentTaskStatus = .pending,
        mode: ExecutionMode = .background,
        provider: String = "",
        notes: [String] = [],
        summary: String = "",
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.title = title
        self.status = status
        self.mode = mode
        self.provider = provider
        self.notes = notes
        self.summary = summary
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

public struct CommandHistoryEntry: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let prompt: String
    public let reply: String
    public let mode: ExecutionMode
    public let provider: String
    public let ok: Bool
    public let durationMs: Int
    public let timestamp: Date

    public init(
        id: String = UUID().uuidString,
        prompt: String,
        reply: String,
        mode: ExecutionMode,
        provider: String,
        ok: Bool,
        durationMs: Int,
        timestamp: Date = Date()
    ) {
        self.id = id
        self.prompt = prompt
        self.reply = reply
        self.mode = mode
        self.provider = provider
        self.ok = ok
        self.durationMs = durationMs
        self.timestamp = timestamp
    }
}

/// Persistent task list with unique monotonic IDs across restarts and bounded searchable command history.
public final class TaskAndHistoryStore: @unchecked Sendable {
    public static let shared = TaskAndHistoryStore()
    public static let maxHistoryEntries = 100
    public static let maxTaskEntries = 200

    private struct PersistedBlob: Codable {
        var nextTaskSeq: Int
        var tasks: [AgentTaskRecord]
        var history: [CommandHistoryEntry]
    }

    private let lock = NSLock()
    private let storageURL: URL
    private var nextTaskSeq: Int = 1
    private var tasks: [AgentTaskRecord] = []
    private var history: [CommandHistoryEntry] = []

    public init(storageURL: URL? = nil) {
        if let storageURL {
            self.storageURL = storageURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
            let dir = appSupport.appendingPathComponent("Glider", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            self.storageURL = dir.appendingPathComponent("tasks-history.json")
        }
        load()
    }

    @discardableResult
    public func createTask(
        title: String,
        mode: ExecutionMode = .background,
        provider: String = "",
        activate: Bool = true
    ) -> AgentTaskRecord {
        let safeTitle = PrivacyShield.redactText(title.trimmingCharacters(in: .whitespacesAndNewlines))
        return lock.withLock {
            let id = "task_\(nextTaskSeq)_\(UUID().uuidString.prefix(4).lowercased())"
            nextTaskSeq += 1
            if activate {
                for i in tasks.indices where tasks[i].status == .active {
                    tasks[i].status = .pending
                }
            }
            let record = AgentTaskRecord(
                id: id,
                title: safeTitle,
                status: activate ? .active : .pending,
                mode: mode,
                provider: provider
            )
            tasks.append(record)
            if tasks.count > Self.maxTaskEntries {
                tasks.removeFirst(tasks.count - Self.maxTaskEntries)
            }
            saveLocked()
            return record
        }
    }

    public func task(id: String) -> AgentTaskRecord? {
        lock.withLock { tasks.first { $0.id == id } }
    }

    public func listTasks() -> [AgentTaskRecord] {
        lock.withLock { tasks }
    }

    public func updateTask(id: String, status: AgentTaskStatus? = nil, summary: String? = nil, appendNote: String? = nil) {
        lock.withLock {
            guard let idx = tasks.firstIndex(where: { $0.id == id }) else { return }
            if let status {
                if status == .active {
                    for i in tasks.indices where tasks[i].status == .active && i != idx {
                        tasks[i].status = .pending
                    }
                }
                tasks[idx].status = status
            }
            if let summary {
                tasks[idx].summary = PrivacyShield.redactText(summary)
            }
            if let appendNote {
                let clean = PrivacyShield.redactText(appendNote.trimmingCharacters(in: .whitespacesAndNewlines))
                if !clean.isEmpty {
                    tasks[idx].notes.append(clean)
                    if tasks[idx].notes.count > 20 {
                        tasks[idx].notes.removeFirst(tasks[idx].notes.count - 20)
                    }
                }
            }
            tasks[idx].updatedAt = Date()
            saveLocked()
        }
    }

    public func addNoteToActiveTask(_ note: String) {
        lock.withLock {
            guard let idx = tasks.lastIndex(where: { $0.status == .active || $0.status == .needsInput }) else { return }
            let clean = PrivacyShield.redactText(note.trimmingCharacters(in: .whitespacesAndNewlines))
            guard !clean.isEmpty else { return }
            tasks[idx].notes.append(clean)
            tasks[idx].updatedAt = Date()
            saveLocked()
        }
    }

    @discardableResult
    public func recordHistory(
        prompt: String,
        reply: String,
        mode: ExecutionMode,
        provider: String,
        ok: Bool,
        durationMs: Int
    ) -> CommandHistoryEntry {
        let entry = CommandHistoryEntry(
            prompt: PrivacyShield.redactText(prompt.trimmingCharacters(in: .whitespacesAndNewlines)),
            reply: PrivacyShield.redactText(String(reply.prefix(400))),
            mode: mode,
            provider: provider,
            ok: ok,
            durationMs: max(0, durationMs)
        )
        lock.withLock {
            history.insert(entry, at: 0)
            if history.count > Self.maxHistoryEntries {
                history.removeLast(history.count - Self.maxHistoryEntries)
            }
            saveLocked()
        }
        return entry
    }

    public func listHistory() -> [CommandHistoryEntry] {
        lock.withLock { history }
    }

    /// Search history ignoring leading, trailing, and repeated spaces.
    public func searchHistory(query: String) -> [CommandHistoryEntry] {
        let normalized = query
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .lowercased()
        let items = listHistory()
        guard !normalized.isEmpty else { return items }
        let tokens = normalized.split(separator: " ").map(String.init)
        return items.filter { entry in
            let hay = "\(entry.prompt) \(entry.reply) \(entry.mode.rawValue) \(entry.provider)".lowercased()
            return tokens.allSatisfy { hay.contains($0) }
        }
    }

    public func clearHistory() {
        lock.withLock {
            history.removeAll()
            saveLocked()
        }
    }

    private func load() {
        guard let data = try? Data(contentsOf: storageURL),
              let blob = try? JSONDecoder().decode(PersistedBlob.self, from: data) else {
            return
        }
        lock.withLock {
            nextTaskSeq = max(1, blob.nextTaskSeq)
            tasks = Array(blob.tasks.suffix(Self.maxTaskEntries))
            history = Array(blob.history.prefix(Self.maxHistoryEntries))
        }
    }

    private func saveLocked() {
        let dir = storageURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let blob = PersistedBlob(nextTaskSeq: nextTaskSeq, tasks: tasks, history: history)
        if let data = try? JSONEncoder().encode(blob) {
            try? data.write(to: storageURL, options: [.atomic])
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: storageURL.path)
        }
    }
}
