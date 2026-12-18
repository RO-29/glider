import AppKit
import Foundation
import GliderCore

let args = Array(CommandLine.arguments.dropFirst())

func argValue(_ flag: String) -> String? {
    guard let idx = args.firstIndex(of: flag), idx + 1 < args.count else { return nil }
    return args[idx + 1]
}

if args.contains("--version") {
    print("Glider \(MCPServer.serverVersion)")
    exit(0)
}

if args.contains("--mcp-config") {
    print(MCPServer.configSnippet())
    exit(0)
}

if args.contains("--mcp") {
    MCPServer.runStdioBlocking()
    exit(0)
}

if args.contains("--mcp-http") {
    let bindSpec = argValue("--mcp-http") ?? "127.0.0.1:8766"
    exit(MCPHTTPServer.runBlocking(bindSpec: bindSpec))
}

if args.contains("--status") {
    let alive = IPCClient.isServerAlive()
    print("gui_ipc=\(alive ? "alive" : "not_running") socket=\(IPCPaths.defaultSocketPath())")
    exit(0)
}

if args.contains("--readiness") {
    let cfg = GliderConfig.load()
    let voice = VoiceEngine.permissionStatus()
    let perms = PermissionSnapshot(
        accessibility: AccessibilityTree.shared.isTrusted(prompt: false),
        screenRecording: ScreenStream.shared.hasPermission(),
        microphone: voice.mic,
        speechRecognition: voice.speech,
        eventTapActive: HardwareGuard.shared.isTapActive
    )
    let snap = ReadinessReporter.writeSnapshot(config: cfg, permissions: perms, ipcAlive: IPCClient.isServerAlive())
    let enc = JSONEncoder()
    enc.outputFormatting = [.prettyPrinted, .sortedKeys]
    if let data = try? enc.encode(snap), let str = String(data: data, encoding: .utf8) {
        print(str)
    }
    exit(0)
}

if args.contains("--replay") {
    let limit = argValue("--replay").flatMap(Int.init) ?? 20
    let records = TelemetryClock.shared.loadRecentRecords(limit: limit)
    print(TelemetryClock.formatReplayTable(records))
    exit(0)
}

if args.contains("--notes") {
    let subIdx = (args.firstIndex(of: "--notes") ?? 0) + 1
    let sub = subIdx < args.count ? args[subIdx] : "list"
    switch sub {
    case "add":
        guard subIdx + 2 < args.count else {
            fputs("Usage: glider --notes add <app> <note>\n", stderr)
            exit(2)
        }
        let app = args[subIdx + 1]
        let note = args[(subIdx + 2)...].joined(separator: " ")
        let res = AppNotesStore.shared.addNote(app: app, note: note)
        print(res.detail)
        exit(res.ok ? 0 : 1)
    case "remove":
        guard subIdx + 2 < args.count, let idx = Int(args[subIdx + 2]) else {
            fputs("Usage: glider --notes remove <app> <index>\n", stderr)
            exit(2)
        }
        AppNotesStore.shared.removeNote(app: args[subIdx + 1], index: idx)
        print("Removed note \(idx) for \(args[subIdx + 1]).")
        exit(0)
    case "clear":
        guard subIdx + 1 < args.count else {
            fputs("Usage: glider --notes clear <app>\n", stderr)
            exit(2)
        }
        AppNotesStore.shared.clearNotes(app: args[subIdx + 1])
        print("Cleared notes for \(args[subIdx + 1]).")
        exit(0)
    default:
        let all = AppNotesStore.shared.listAll()
        if all.isEmpty {
            print("No per-app notes stored.")
        } else {
            for k in all.keys.sorted() {
                print("[\(k)]")
                for (i, n) in (all[k] ?? []).enumerated() { print("  \(i): \(n)") }
            }
        }
        exit(0)
    }
}

if args.contains("--bench") {
    let bounds = CGDisplayBounds(CGMainDisplayID())
    let t0 = Date()
    for i in 0..<2000 {
        _ = CommandGrammar.parseLine("click 500 300", stepId: "b\(i)", logicalBounds: bounds, grid: .normalized1000)
    }
    let grammarMs = Int(Date().timeIntervalSince(t0) * 1000)
    let t1 = Date()
    let axSnap = AccessibilityTree.shared.captureFrontmost(maxElements: 60)
    let axMs = Int(Date().timeIntervalSince(t1) * 1000)
    print("Glider Benchmark:")
    print("  CommandGrammar (2000 parses): \(grammarMs) ms")
    print("  AccessibilityTree frontmost (\(axSnap.elements.count) elements): \(axMs) ms")
    print("  Apple Silicon native: \(ReadinessReporter.isAppleSilicon() ? "yes" : "no")")
    exit(0)
}

if args.contains("--doctor") || args.contains("--models") || args.contains("--text") {
    final class CLIStateBox: @unchecked Sendable {
        let lock = NSLock()
        var code: Int32 = 0
        var done = false
        func finish(code: Int32) {
            lock.withLock { self.code = code; self.done = true }
        }
        var isDone: Bool { lock.withLock { done } }
        var exitCode: Int32 { lock.withLock { code } }
    }
    let box = CLIStateBox()
    Task.detached {
        var finalCode: Int32 = 0
        let cfg = GliderConfig.load()
        if args.contains("--doctor") {
            let voice = await MainActor.run { VoiceEngine.permissionStatus() }
            let perms = PermissionSnapshot(
                accessibility: AccessibilityTree.shared.isTrusted(prompt: false),
                screenRecording: ScreenStream.shared.hasPermission(),
                microphone: voice.mic,
                speechRecognition: voice.speech,
                eventTapActive: HardwareGuard.shared.isTapActive
            )
            print(ReadinessReporter.diagnosticReport(config: cfg, permissions: perms))
            if args.contains("--ping") || argValue("--ping-spec") != nil {
                let spec = argValue("--ping-spec")
                let res = await DirectModelClient.pingProvider(spec: spec, config: cfg)
                print("Ping: \(res.ok ? "PASS" : "FAIL") - \(res.detail)")
                finalCode = res.ok ? 0 : 1
            }
        } else if args.contains("--models") {
            let res = await DirectModelClient.fetchModelCatalog(config: cfg)
            print(res.detail)
            for m in res.models { print("  \(m)") }
            finalCode = res.ok ? 0 : 1
        } else if let text = argValue("--text") {
            var runCfg = cfg
            if let brainStr = argValue("--brain"), let brain = BrainMode(rawValue: brainStr) {
                runCfg.brainMode = brain
            }
            let modeStr = args.contains("--dry-run") ? "dry-run" : (argValue("--mode") ?? runCfg.executionMode.rawValue)
            let mode = ExecutionMode.parse(modeStr) ?? runCfg.executionMode
            let res = await DirectModelClient.runPrompt(prompt: text, config: runCfg, modeOverride: mode)
            print(res.reply)
            finalCode = res.ok ? 0 : 1
        }
        box.finish(code: finalCode)
    }
    while !box.isDone {
        RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.02))
    }
    exit(box.exitCode)
}

@MainActor
func launchGUIApp() {
    let app = NSApplication.shared
    let delegate = AppController.shared
    app.delegate = delegate
    app.run()
}

launchGUIApp()
