import Darwin
import Foundation

private final class LockedPipeBuffers: @unchecked Sendable {
    private let lock = NSLock()
    private var stdoutLineBuffer = Data()
    private var stderrData = Data()
    private var stdoutEOF = false
    private var stderrEOF = false
    private var finalResult = ""
    private var lastAssistantText = ""
    private var sawErrorFlag = false
    private var permissionDenials: [String] = []
    private var statusCallback: (@Sendable (String) -> Void)?

    init(statusCallback: (@Sendable (String) -> Void)? = nil) {
        self.statusCallback = statusCallback
    }

    func appendStdout(_ chunk: Data) {
        guard !chunk.isEmpty else { return }
        let lines: [Data] = lock.withLock {
            stdoutLineBuffer.append(chunk)
            var out: [Data] = []
            while let nl = stdoutLineBuffer.firstIndex(of: 0x0A) {
                out.append(Data(stdoutLineBuffer[..<nl]))
                stdoutLineBuffer.removeSubrange(...nl)
            }
            return out
        }
        for line in lines {
            parseNDJSONLine(line)
        }
    }

    func flushStdout() {
        let remainder: Data = lock.withLock {
            let rem = stdoutLineBuffer
            stdoutLineBuffer.removeAll()
            return rem
        }
        if !remainder.isEmpty {
            parseNDJSONLine(remainder)
        }
    }

    func appendStderr(_ chunk: Data) {
        guard !chunk.isEmpty else { return }
        lock.withLock {
            // Keep stderr bounded to 128 KB so verbose logs never exhaust memory.
            if stderrData.count < 128 * 1024 {
                stderrData.append(chunk.prefix(128 * 1024 - stderrData.count))
            }
        }
    }

    func markStdoutEOF() {
        lock.withLock { stdoutEOF = true }
    }

    func markStderrEOF() {
        lock.withLock { stderrEOF = true }
    }

    func bothEOFReached() -> Bool {
        lock.withLock { stdoutEOF && stderrEOF }
    }

    func snapshot() -> (result: String, assistant: String, isError: Bool, denials: [String], stderrText: String) {
        lock.withLock {
            let errStr = String(decoding: stderrData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            return (finalResult, lastAssistantText, sawErrorFlag, permissionDenials, errStr)
        }
    }

    private func parseNDJSONLine(_ lineData: Data) {
        guard let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
              let type = obj["type"] as? String else {
            return
        }

        if type == "result" {
            let text = (obj["result"] as? String) ?? ""
            let isErr = (obj["is_error"] as? Bool) ?? false
            let subtype = (obj["subtype"] as? String) ?? ""
            var deniedNames: [String] = []
            if let denials = obj["permission_denials"] as? [[String: Any]] {
                deniedNames = denials.compactMap { $0["tool_name"] as? String }
            }
            lock.withLock {
                if !text.isEmpty { finalResult = text }
                if isErr || subtype.contains("error") { sawErrorFlag = true }
                if !deniedNames.isEmpty { permissionDenials.append(contentsOf: deniedNames) }
            }
        } else if type == "assistant",
                  let msg = obj["message"] as? [String: Any],
                  let content = msg["content"] as? [[String: Any]] {
            var toolStatus: String?
            for block in content {
                guard let bType = block["type"] as? String else { continue }
                if bType == "text", let t = block["text"] as? String, !t.isEmpty {
                    lock.withLock { lastAssistantText = t }
                } else if bType == "tool_use", let name = block["name"] as? String {
                    let shortName = name.replacingOccurrences(of: "mcp__glider__", with: "")
                    switch shortName {
                    case "glider_observe": toolStatus = "Observing screen..."
                    case "glider_act": toolStatus = "Executing actions..."
                    case "glider_annotate": toolStatus = "Drawing overlay..."
                    case "glider_undo": toolStatus = "Undoing last batch..."
                    default: toolStatus = "Claude: \(shortName)"
                    }
                }
            }
            if let toolStatus {
                statusCallback?(toolStatus)
            }
        }
    }
}

/// Non-blocking bridge driving local Claude Code CLI with Glider's live MCP server attached.
public final class ClaudeCodeRunner: @unchecked Sendable {
    public static let shared = ClaudeCodeRunner()

    private let lock = NSLock()
    private var activeRunID: UUID?
    private var activeProcess: Process?
    private var ownedSubprocessPIDs: Set<pid_t> = []
    private var wasCancelled = false

    private init() {}

    public func isOwnedSubprocess(pid: pid_t) -> Bool {
        guard pid > 0 else { return false }
        return lock.withLock { ownedSubprocessPIDs.contains(pid) }
    }

    public nonisolated static func resolveClaudeBinary(configuredPath: String) -> String? {
        let fm = FileManager.default
        let trimmed = configuredPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty && fm.isExecutableFile(atPath: trimmed) {
            return trimmed
        }
        let home = fm.homeDirectoryForCurrentUser.path
        let candidates = [
            "\(home)/.local/bin/claude",
            "/opt/homebrew/bin/claude",
            "/usr/local/bin/claude",
            "\(home)/.npm-global/bin/claude"
        ]
        for path in candidates where fm.isExecutableFile(atPath: path) {
            return path
        }
        return nil
    }

    /// Immediately terminate any active Claude Code subprocess without blocking on pipe reads.
    public func cancelActive() async {
        let procToStop: Process? = lock.withLock {
            wasCancelled = true
            activeRunID = nil
            let p = activeProcess
            activeProcess = nil
            return p
        }
        if let proc = procToStop {
            terminateWithEscalation(proc)
        }
    }

    public func run(
        prompt: String,
        config: GliderConfig,
        timeoutSeconds: Double = 300
    ) async -> (ok: Bool, reply: String) {
        if Task.isCancelled {
            return (false, "Cancelled.")
        }

        // Atomically supersede any active run and register the new runID in one lock acquisition.
        let runID = UUID()
        let priorProc: Process? = lock.withLock {
            let p = activeProcess
            activeProcess = nil
            activeRunID = runID
            wasCancelled = false
            return p
        }
        if let priorProc {
            terminateWithEscalation(priorProc)
        }

        guard let claudePath = Self.resolveClaudeBinary(configuredPath: config.claudeCLIPath) else {
            clearIfOwned(runID: runID)
            return (false, "Claude Code CLI not found. Set its path in Glider Settings (expected ~/.local/bin/claude) or switch Brain Mode to BYOK API.")
        }

        let selfExec = Bundle.main.executablePath ?? ProcessInfo.processInfo.arguments.first ?? "/Applications/Glider.app/Contents/MacOS/Glider"
        guard let mcpCfgURL = Self.writeTempMCPConfig(gliderExecutable: selfExec) else {
            clearIfOwned(runID: runID)
            return (false, "Failed to create temporary Glider MCP config.")
        }
        defer {
            try? FileManager.default.removeItem(at: mcpCfgURL)
        }

        await MainActor.run {
            RuntimeState.shared.phase = .thinking
            RuntimeState.shared.statusText = "Claude Code thinking..."
            RuntimeState.shared.log("ClaudeCodeRunner: command started")
        }

        let cancelledBeforeSetup: Bool = lock.withLock {
            Task.isCancelled || wasCancelled || activeRunID != runID
        }
        if cancelledBeforeSetup {
            clearIfOwned(runID: runID)
            return (false, "Cancelled.")
        }

        let systemPrompt = Self.desktopAgentSystemPrompt

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: claudePath)
        proc.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        proc.arguments = Self.buildCLIArguments(
            mcpConfigPath: mcpCfgURL.path,
            model: config.claudeModel,
            systemPrompt: systemPrompt
        )

        var env = ProcessInfo.processInfo.environment
        // Strip nested Claude and monitor session variables so child CLI never stalls or relinks hosts.
        for key in ["CLAUDECODE", "CLAUDE_CODE_ENTRYPOINT", "CLAUDE_CODE_SESSION_ID", "AM_HOST_ID"] {
            env.removeValue(forKey: key)
        }
        let extraPath = "\(FileManager.default.homeDirectoryForCurrentUser.path)/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
        env["PATH"] = extraPath + ":" + (env["PATH"] ?? "")
        proc.environment = env

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        // Feed prompt via stdin pipe rather than argv so user prompts never appear in `ps`.
        proc.standardInput = stdinPipe
        proc.standardOutput = stdoutPipe
        proc.standardError = stderrPipe

        let buffers = LockedPipeBuffers { statusText in
            Task { @MainActor in
                RuntimeState.shared.statusText = statusText
            }
        }

        let stdoutHandle = stdoutPipe.fileHandleForReading
        let stderrHandle = stderrPipe.fileHandleForReading

        // Drain stdout and stderr concurrently so neither 64 KB pipe buffer can deadlock the child.
        stdoutHandle.readabilityHandler = { h in
            let data = h.availableData
            if data.isEmpty {
                h.readabilityHandler = nil
                buffers.markStdoutEOF()
            } else {
                buffers.appendStdout(data)
            }
        }
        stderrHandle.readabilityHandler = { h in
            let data = h.availableData
            if data.isEmpty {
                h.readabilityHandler = nil
                buffers.markStderrEOF()
            } else {
                buffers.appendStderr(data)
            }
        }

        let cancelledBeforeAttach: Bool = lock.withLock {
            if Task.isCancelled || wasCancelled || activeRunID != runID {
                return true
            }
            activeProcess = proc
            return false
        }
        if cancelledBeforeAttach {
            stdoutHandle.readabilityHandler = nil
            stderrHandle.readabilityHandler = nil
            try? stdinPipe.fileHandleForWriting.close()
            try? stdinPipe.fileHandleForReading.close()
            try? stdoutHandle.close()
            try? stderrHandle.close()
            clearIfOwned(runID: runID)
            return (false, "Cancelled.")
        }

        let exitCode: Int32
        let timedOutFlag = LockedFlag()
        let preLaunchCancelled = LockedFlag()

        do {
            exitCode = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Int32, Error>) in
                    let resumed = LockedFlag()
                    // Re-check cancellation right before launch so pre-launch cancel never spawns a child.
                    let alreadyCancelled: Bool = lock.withLock {
                        Task.isCancelled || wasCancelled || activeRunID != runID
                    }
                    if alreadyCancelled {
                        _ = preLaunchCancelled.setIfFalse()
                        try? stdinPipe.fileHandleForWriting.close()
                        if resumed.setIfFalse() { cont.resume(returning: -1) }
                        return
                    }

                    proc.terminationHandler = { [weak self] finished in
                        let fpid = finished.processIdentifier
                        if fpid > 0 {
                            _ = self?.lock.withLock { self?.ownedSubprocessPIDs.remove(fpid) }
                        }
                        if resumed.setIfFalse() {
                            cont.resume(returning: finished.terminationStatus)
                        }
                    }
                    do {
                        try proc.run()
                        let cpid = proc.processIdentifier
                        if cpid > 0 {
                            _ = Darwin.setpgid(cpid, cpid)
                            self.lock.withLock { _ = self.ownedSubprocessPIDs.insert(cpid) }
                        }
                        let promptBytes = Data((prompt + "\n").utf8)
                        try? stdinPipe.fileHandleForWriting.write(contentsOf: promptBytes)
                        try? stdinPipe.fileHandleForWriting.close()
                    } catch {
                        try? stdinPipe.fileHandleForWriting.close()
                        proc.terminationHandler = nil
                        if resumed.setIfFalse() {
                            cont.resume(throwing: error)
                        }
                        return
                    }

                    // Re-check if cancel arrived concurrently with proc.run().
                    let cancelledDuringLaunch: Bool = lock.withLock {
                        Task.isCancelled || wasCancelled || activeRunID != runID
                    }
                    if cancelledDuringLaunch {
                        _ = preLaunchCancelled.setIfFalse()
                        self.terminateWithEscalation(proc)
                    }

                    // Bounded wall-clock timeout: escalates SIGTERM -> SIGKILL across child tree and resumes continuation.
                    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + max(1.0, timeoutSeconds)) { [weak self] in
                        let stillThisRun: Bool = self?.lock.withLock { self?.activeRunID == runID } ?? false
                        if stillThisRun {
                            _ = timedOutFlag.setIfFalse()
                            self?.terminateWithEscalation(proc)
                            if resumed.setIfFalse() {
                                cont.resume(returning: -1)
                            }
                        }
                    }
                }
            } onCancel: {
                self.lock.withLock {
                    if self.activeRunID == runID { self.wasCancelled = true }
                }
                self.terminateWithEscalation(proc)
            }
        } catch {
            stdoutHandle.readabilityHandler = nil
            stderrHandle.readabilityHandler = nil
            try? stdoutHandle.close()
            try? stderrHandle.close()
            clearIfOwned(runID: runID)
            return (false, "Failed to start Claude Code: \(error.localizedDescription)")
        }

        // Wait up to 500 ms for both pipe readers to reach kernel EOF.
        for _ in 0..<25 {
            if buffers.bothEOFReached() { break }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        stdoutHandle.readabilityHandler = nil
        stderrHandle.readabilityHandler = nil
        buffers.flushStdout()
        try? stdoutHandle.close()
        try? stderrHandle.close()

        let cancelled = lock.withLock {
            let c = wasCancelled || preLaunchCancelled.value || activeRunID != runID
            if activeRunID == runID {
                activeRunID = nil
                activeProcess = nil
            }
            return c
        }

        if timedOutFlag.value {
            return (false, "Claude Code timed out after \(Int(timeoutSeconds)) seconds.")
        }
        if cancelled || Task.isCancelled {
            return (false, "Cancelled.")
        }

        let snap = buffers.snapshot()
        if !snap.denials.isEmpty {
            let list = Array(Set(snap.denials)).sorted().joined(separator: ", ")
            return (false, "Claude Code denied tool permissions for: \(list).")
        }
        if snap.isError {
            let msg = !snap.result.isEmpty ? snap.result : (!snap.stderrText.isEmpty ? String(snap.stderrText.prefix(320)) : "Claude Code reported an error.")
            return (false, msg)
        }
        let chosenText = !snap.result.isEmpty ? snap.result : snap.assistant
        if !chosenText.isEmpty {
            return (exitCode == 0, chosenText)
        }
        if exitCode == 0 {
            return (true, "Completed.")
        }
        return (false, snap.stderrText.isEmpty ? "Claude Code exited with code \(exitCode)." : String(snap.stderrText.prefix(320)))
    }

    private func clearIfOwned(runID: UUID) {
        lock.withLock {
            if activeRunID == runID {
                activeRunID = nil
                activeProcess = nil
            }
        }
    }

    private func terminateWithEscalation(_ proc: Process) {
        let pid = proc.processIdentifier
        guard pid > 0 else { return }
        _ = lock.withLock { ownedSubprocessPIDs.remove(pid) }
        let children = IPCProcessIdentity.childPIDs(of: pid)
        let pgid = Darwin.getpgid(pid)
        if pgid == pid {
            _ = Darwin.kill(-pgid, SIGTERM)
        } else if proc.isRunning {
            proc.terminate()
        }
        for child in children {
            _ = Darwin.kill(child, SIGTERM)
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1.5) {
            let remainingChildren = Set(children).union(IPCProcessIdentity.childPIDs(of: pid))
            if pgid == pid {
                _ = Darwin.kill(-pgid, SIGKILL)
            }
            if proc.isRunning {
                _ = Darwin.kill(pid, SIGKILL)
            }
            for child in remainingChildren {
                _ = Darwin.kill(child, SIGKILL)
            }
        }
    }

    public static let desktopAgentSystemPrompt = """
    You are Glider, a fast macOS desktop control agent driving the user's live desktop via Glider MCP tools.
    Rules:
    1. Call mcp__glider__glider_observe first to inspect frontmost app, window_id list, numbered AX+OCR elements (#1..#N), snapshot_id, and the Set-of-Marks screenshot.
    2. Execute actions with mcp__glider__glider_act. Always pass snapshot_id from glider_observe when clicking by element_id.
    3. Prefer semantic target labels, element_id with snapshot_id, menu_path (op="menu"), focus_window (window_id), or standard macOS shortcuts (op="key", e.g. ["cmd","1"]..["cmd","9"] or ["cmd","shift","]"] / ["cmd","shift","["] to switch tabs in iTerm2, Terminal, Chrome, Safari, Arc, or Finder).
    4. If glider_act returns user_took_control=true or status="stopped", stop immediately and ask the user before taking any more actions. If status="held" due to a target miss, inspect the frame and adjust the step.
    5. If the user asks "where is X" or "show me how", call mcp__glider__glider_annotate instead of clicking.
    6. Reply in 1 to 2 short plain sentences.
    """

    public static func buildCLIArguments(
        prompt: String = "",
        mcpConfigPath: String,
        model: String,
        systemPrompt: String = desktopAgentSystemPrompt
    ) -> [String] {
        // Omit prompt from argv so user prompts are passed via stdin and hidden from `ps`.
        _ = prompt
        var args = [
            "-p",
            "--output-format", "stream-json",
            "--verbose",
            "--strict-mcp-config",
            "--mcp-config", mcpConfigPath,
            "--tools", "",
            "--setting-sources", "",
            "--disable-slash-commands",
            "--no-chrome",
            "--no-session-persistence",
            "--allowedTools", "mcp__glider__*",
            "--system-prompt", systemPrompt
        ]
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedModel.isEmpty {
            args.append(contentsOf: ["--model", trimmedModel])
        }
        return args
    }

    public static func parseNDJSONPayload(_ raw: Data) -> (result: String, assistant: String, isError: Bool, denials: [String]) {
        let buffers = LockedPipeBuffers()
        buffers.appendStdout(raw)
        buffers.flushStdout()
        let s = buffers.snapshot()
        return (s.result, s.assistant, s.isError, s.denials)
    }

    public static func writeTempMCPConfig(gliderExecutable: String) -> URL? {
        let dir = FileManager.default.temporaryDirectory
        let url = dir.appendingPathComponent("glider-mcp-\(UUID().uuidString).json")
        let obj: [String: Any] = [
            "mcpServers": [
                "glider": [
                    "command": gliderExecutable,
                    "args": ["--mcp"]
                ]
            ]
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted]) else {
            return nil
        }
        let fd = Darwin.open(url.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }

        let wroteAll: Bool = data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return false }
            var offset = 0
            while offset < raw.count {
                let n = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if n == 0 { return false }
                offset += n
            }
            return true
        }
        if !wroteAll {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        return url
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var _value = false

    var value: Bool { lock.withLock { _value } }

    func setIfFalse() -> Bool {
        lock.withLock {
            if _value { return false }
            _value = true
            return true
        }
    }
}
