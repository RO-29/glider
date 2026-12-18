import Foundation

/// Six-clock local latency record written to JSONL under Application Support/Glider/runs (no external telemetry).
public struct SixClockRecord: Codable, Sendable, Equatable {
    public let timestampISO: String
    public let actionId: String
    public let op: String
    public let mode: String
    public let provider: String
    public let outcome: String
    public let observationMs: Int
    public let transportMs: Int
    public let inferenceMs: Int
    public let dispatchMs: Int
    public let appResponseMs: Int
    public let feedbackMs: Int

    public var totalMs: Int {
        observationMs + transportMs + inferenceMs + dispatchMs + appResponseMs + feedbackMs
    }

    public init(
        timestampISO: String = ISO8601DateFormatter().string(from: Date()),
        actionId: String,
        op: String,
        mode: String,
        provider: String,
        outcome: String,
        observationMs: Int = 0,
        transportMs: Int = 0,
        inferenceMs: Int = 0,
        dispatchMs: Int = 0,
        appResponseMs: Int = 0,
        feedbackMs: Int = 0
    ) {
        self.timestampISO = timestampISO
        self.actionId = actionId
        self.op = op
        self.mode = mode
        self.provider = provider
        self.outcome = outcome
        self.observationMs = max(0, observationMs)
        self.transportMs = max(0, transportMs)
        self.inferenceMs = max(0, inferenceMs)
        self.dispatchMs = max(0, dispatchMs)
        self.appResponseMs = max(0, appResponseMs)
        self.feedbackMs = max(0, feedbackMs)
    }
}

public final class TelemetryClock: @unchecked Sendable {
    public static let shared = TelemetryClock()

    private let lock = NSLock()
    public let runsDirectory: URL
    private let currentRunFile: URL
    private var recentRecords: [SixClockRecord] = []

    public init(runsDirectory: URL? = nil) {
        if let runsDirectory {
            self.runsDirectory = runsDirectory
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
            self.runsDirectory = appSupport.appendingPathComponent("Glider/runs", isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: self.runsDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let df = DateFormatter()
        df.dateFormat = "yyyyMMdd-HHmmss"
        self.currentRunFile = self.runsDirectory.appendingPathComponent("run-\(df.string(from: Date())).jsonl")
    }

    public func record(_ entry: SixClockRecord) {
        lock.withLock {
            recentRecords.append(entry)
            if recentRecords.count > 200 {
                recentRecords.removeFirst(recentRecords.count - 200)
            }
            guard let json = try? JSONEncoder().encode(entry),
                  var line = String(data: json, encoding: .utf8) else { return }
            line.append("\n")
            if let data = line.data(using: .utf8) {
                if FileManager.default.fileExists(atPath: currentRunFile.path),
                   let fh = try? FileHandle(forWritingTo: currentRunFile) {
                    _ = try? fh.seekToEnd()
                    try? fh.write(contentsOf: data)
                    try? fh.close()
                } else {
                    try? data.write(to: currentRunFile, options: [.atomic])
                    try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: currentRunFile.path)
                }
            }
        }
    }

    public func latestRecords(limit: Int = 50) -> [SixClockRecord] {
        let mem = lock.withLock { recentRecords }
        if !mem.isEmpty {
            return Array(mem.suffix(limit))
        }
        return loadLatestRunFromDisk(limit: limit)
    }

    public func loadLatestRunFromDisk(limit: Int = 100) -> [SixClockRecord] {
        guard let files = try? FileManager.default.contentsOfDirectory(at: runsDirectory, includingPropertiesForKeys: [.contentModificationDateKey]),
              let newest = files.filter({ $0.pathExtension == "jsonl" }).sorted(by: { $0.lastPathComponent > $1.lastPathComponent }).first,
              let content = try? String(contentsOf: newest, encoding: .utf8) else {
            return []
        }
        let decoder = JSONDecoder()
        var out: [SixClockRecord] = []
        for line in content.split(separator: "\n") {
            if let data = line.data(using: .utf8), let rec = try? decoder.decode(SixClockRecord.self, from: data) {
                out.append(rec)
            }
        }
        return Array(out.suffix(limit))
    }

    public static func percentile(_ values: [Int], p: Double) -> Int {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let idx = min(sorted.count - 1, max(0, Int(ceil(p * Double(sorted.count))) - 1))
        return sorted[idx]
    }

    public func loadRecentRecords(limit: Int = 50) -> [SixClockRecord] {
        latestRecords(limit: limit)
    }

    public static func formatReplayTable(_ records: [SixClockRecord]) -> String {
        shared.formatReplayTable(records: records)
    }

    public func formatReplayTable(records: [SixClockRecord]? = nil) -> String {
        let rows = records ?? latestRecords(limit: 40)
        guard !rows.isEmpty else {
            return "No Glider timing runs recorded yet in \(runsDirectory.path)."
        }
        var lines: [String] = []
        lines.append("Six-Clock Timing Replay (\(rows.count) steps)")
        lines.append("ID            OP            MODE        OBS  TRNS INFR DISP RESP FDBK TOTAL")
        lines.append(String(repeating: "-", count: 78))
        for r in rows {
            let idStr = String(r.actionId.prefix(12)).padding(toLength: 13, withPad: " ", startingAt: 0)
            let opStr = String(r.op.prefix(12)).padding(toLength: 13, withPad: " ", startingAt: 0)
            let mdStr = String(r.mode.prefix(10)).padding(toLength: 11, withPad: " ", startingAt: 0)
            lines.append(String(
                format: "%@ %@ %@ %4d %4d %4d %4d %4d %4d %5dms",
                idStr, opStr, mdStr, r.observationMs, r.transportMs, r.inferenceMs,
                r.dispatchMs, r.appResponseMs, r.feedbackMs, r.totalMs
            ))
        }
        let totals = rows.map(\.totalMs)
        let p50 = Self.percentile(totals, p: 0.50)
        let p95 = Self.percentile(totals, p: 0.95)
        lines.append(String(repeating: "-", count: 78))
        lines.append("Summary: count=\(rows.count) p50=\(p50)ms p95=\(p95)ms")
        return lines.joined(separator: "\n")
    }
}
