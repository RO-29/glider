import Darwin
import Foundation

/// Runs local Codex CLI using the user's signed-in ChatGPT plan (no API key) in locked-down read-only ephemeral mode.
public final class CodexPlanRunner: @unchecked Sendable {
    public static let shared = CodexPlanRunner()

    private let lock = NSLock()
    private var activeProcess: Process?
    private var wasCancelled = false

    private init() {}

    public nonisolated static func resolveCodexBinary(configuredPath: String) -> String? {
        let fm = FileManager.default
        let trimmed = configuredPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty && fm.isExecutableFile(atPath: trimmed) {
            return trimmed
        }
        let home = fm.homeDirectoryForCurrentUser.path
        let candidates = [
            "\(home)/.local/bin/codex",
            "/opt/homebrew/bin/codex",
            "/usr/local/bin/codex",
            "\(home)/.npm-global/bin/codex"
        ]
        for path in candidates where fm.isExecutableFile(atPath: path) {
            return path
        }
        return nil
    }

    public func cancelActive() async {
        let proc: Process? = lock.withLock {
            wasCancelled = true
            let p = activeProcess
            activeProcess = nil
            return p
        }
        if let proc {
            terminateTree(proc)
        }
    }

    public func run(
        prompt: String,
        systemContext: String,
        imageTempURL: URL?,
        config: GliderConfig,
        timeoutSeconds: Double = 120
    ) async -> (ok: Bool, text: String) {
        guard let codexPath = Self.resolveCodexBinary(configuredPath: config.chatgptCLIPath) else {
            return (false, "Codex CLI not found. Install Codex CLI and run `codex login` to use your ChatGPT plan, or pick another model in Settings.")
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: codexPath)
        proc.currentDirectoryURL = FileManager.default.temporaryDirectory

        var args = [
            "exec",
            "--sandbox", "read-only",
            "--ephemeral",
            "--skip-git-repo-check"
        ]
        let model = config.chatgptModel.trimmingCharacters(in: .whitespacesAndNewlines)
        if !model.isEmpty {
            args.append(contentsOf: ["-m", model])
        }
        if let img = imageTempURL {
            args.append(contentsOf: ["-i", img.path])
        }
        args.append("-")
        proc.arguments = args

        var env = ProcessInfo.processInfo.environment
        for k in ["AM_HOST_ID", "CLAUDECODE", "CLAUDE_CODE_SESSION_ID"] {
            env.removeValue(forKey: k)
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        env["PATH"] = "\(home)/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:" + (env["PATH"] ?? "")
        proc.environment = env

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        proc.standardInput = stdinPipe
        proc.standardOutput = stdoutPipe
        proc.standardError = stderrPipe

        let outBuf = CodexPipeBox()
        let errBuf = CodexPipeBox()
        let ioGroup = DispatchGroup()
        ioGroup.enter()
        stdoutPipe.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if d.isEmpty {
                h.readabilityHandler = nil
                ioGroup.leave()
            } else {
                outBuf.append(d)
            }
        }
        ioGroup.enter()
        stderrPipe.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if d.isEmpty {
                h.readabilityHandler = nil
                ioGroup.leave()
            } else {
                errBuf.append(d)
            }
        }

        let prior: Process? = lock.withLock {
            wasCancelled = false
            let p = activeProcess
            activeProcess = proc
            return p
        }
        if let prior { terminateTree(prior) }

        let fullPrompt = systemContext + "\n\nUser request:\n" + prompt + "\n"
        let timedOutFlag = CodexOnceFlag()

        let code: Int32
        do {
            code = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Int32, Error>) in
                    let done = CodexOnceFlag()
                    proc.terminationHandler = { finished in
                        let status = finished.terminationStatus
                        // Wait for both stdout and stderr pipes to hit EOF before resuming.
                        ioGroup.notify(queue: DispatchQueue.global(qos: .userInitiated)) {
                            if done.trigger() { cont.resume(returning: status) }
                        }
                    }
                    do {
                        try proc.run()
                        let pid = proc.processIdentifier
                        if pid > 0 { _ = Darwin.setpgid(pid, pid) }
                        try? stdinPipe.fileHandleForWriting.write(contentsOf: Data(fullPrompt.utf8))
                        try? stdinPipe.fileHandleForWriting.close()
                    } catch {
                        try? stdinPipe.fileHandleForWriting.close()
                        stdoutPipe.fileHandleForReading.readabilityHandler = nil
                        stderrPipe.fileHandleForReading.readabilityHandler = nil
                        if done.trigger() { cont.resume(throwing: error) }
                        return
                    }
                    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + max(5, timeoutSeconds)) { [weak self] in
                        if proc.isRunning {
                            _ = timedOutFlag.trigger()
                            self?.terminateTree(proc)
                            if done.trigger() { cont.resume(returning: -1) }
                        }
                    }
                }
            } onCancel: {
                self.lock.withLock { self.wasCancelled = true }
                self.terminateTree(proc)
            }
        } catch {
            lock.withLock { if activeProcess === proc { activeProcess = nil } }
            return (false, "Failed to launch Codex CLI: \(error.localizedDescription)")
        }

        lock.withLock { if activeProcess === proc { activeProcess = nil } }

        if code == -1 && !timedOutFlag.trigger() {
            return (false, "Codex CLI timed out after \(Int(timeoutSeconds))s.")
        }
        if lock.withLock({ wasCancelled }) || Task.isCancelled {
            return (false, "Cancelled.")
        }
        if outBuf.didOverflow() {
            return (false, "Codex CLI output exceeded 256 KiB limit and was truncated.")
        }

        let outText = outBuf.text().trimmingCharacters(in: .whitespacesAndNewlines)
        let errText = errBuf.text().trimmingCharacters(in: .whitespacesAndNewlines)
        if code != 0 {
            let lowErr = errText.lowercased()
            if lowErr.contains("login") || lowErr.contains("auth") || lowErr.contains("unauthorized") {
                return (false, "ChatGPT Plan session not signed in. Run `codex login` in Terminal and try again.")
            }
            if lowErr.contains("model") && (lowErr.contains("not found") || lowErr.contains("unavailable") || lowErr.contains("does not have access")) {
                return (false, "Your ChatGPT plan does not offer model '\(model)'. Clear the ChatGPT model field in Settings to use the plan default.")
            }
            let safeErr = PrivacyShield.redactText(String(errText.prefix(280)))
            return (false, safeErr.isEmpty ? "Codex CLI exited with code \(code)." : safeErr)
        }
        return (!outText.isEmpty, outText.isEmpty ? "Empty reply from Codex CLI." : outText)
    }

    private func terminateTree(_ proc: Process) {
        let pid = proc.processIdentifier
        guard pid > 0 else { return }
        let pgid = Darwin.getpgid(pid)
        if pgid == pid { _ = Darwin.kill(-pgid, SIGTERM) } else if proc.isRunning { proc.terminate() }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1.0) {
            if pgid == pid { _ = Darwin.kill(-pgid, SIGKILL) }
            if proc.isRunning { _ = Darwin.kill(pid, SIGKILL) }
        }
    }
}

private final class CodexPipeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private var overflowed = false
    func append(_ chunk: Data) {
        lock.withLock {
            if data.count + chunk.count > 256 * 1024 {
                overflowed = true
            }
            if data.count < 256 * 1024 {
                data.append(chunk.prefix(256 * 1024 - data.count))
            }
        }
    }
    func didOverflow() -> Bool {
        lock.withLock { overflowed }
    }
    func text() -> String {
        lock.withLock { String(decoding: data, as: UTF8.self) }
    }
}

private final class CodexOnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    func trigger() -> Bool {
        lock.withLock {
            if fired { return false }
            fired = true
            return true
        }
    }
}
