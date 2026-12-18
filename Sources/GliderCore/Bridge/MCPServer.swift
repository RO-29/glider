import AppKit
import CoreGraphics
import Foundation
import Vision

/// Native Swift MCP (2024-11-05) stdio server that proxies to live Glider.app over Unix socket when running.
public enum MCPServer {
    public static let protocolVersion = "2024-11-05"
    public static let serverName = "glider"
    public static let serverVersion = "1.0.0"

    public static func runStdioBlocking(socketPath: String = IPCPaths.defaultSocketPath()) {
        HardwareGuard.shared.onEmergencyStop = { _ in
            Task { await BatchExecutor.shared.stopAndClear(clearHumanPauseLatch: false) }
        }
        if !IPCClient.isServerAlive(socketPath: socketPath) && ProcessInfo.processInfo.environment["GLIDER_ALLOW_HEADLESS"] == "1" {
            HardwareGuard.shared.ensureStarted()
        }

        // Keep the main thread pumping RunLoop.main so @MainActor tasks never deadlock in headless --mcp mode.
        DispatchQueue.global(qos: .userInitiated).async {
            runStdioLoop(socketPath: socketPath)
            fflush(stdout)
            exit(0)
        }
        RunLoop.main.run()
    }

    private static func runStdioLoop(socketPath: String) {
        let stdinHandle = FileHandle.standardInput
        let stdoutHandle = FileHandle.standardOutput
        let stdoutLock = NSLock()
        let inflightGroup = DispatchGroup()
        var buffer = Data()

        let writeLine: @Sendable (Data) -> Void = { data in
            stdoutLock.lock()
            defer { stdoutLock.unlock() }
            var out = data
            out.append(0x0A)
            stdoutHandle.write(out)
        }

        while true {
            let chunk = stdinHandle.availableData
            if chunk.isEmpty { break }
            buffer.append(chunk)

            while let nl = buffer.firstIndex(of: 0x0A) {
                let lineData = Data(buffer[..<nl])
                buffer.removeSubrange(...nl)
                let trimmed = String(decoding: lineData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty, let reqData = trimmed.data(using: .utf8) else { continue }

                // Dispatch each JSON-RPC frame concurrently so glider_close / stop can preempt a long batch.
                inflightGroup.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    defer { inflightGroup.leave() }
                    let reply = dispatchOverTransport(reqData: reqData, socketPath: socketPath)
                    if let reply {
                        writeLine(reply)
                    }
                }
            }
        }
        inflightGroup.wait()
    }

    /// Route one JSON-RPC frame to the live GUI app; fail closed on mutating/observation tools if GUI is down unless explicitly overridden.
    public static func dispatchOverTransport(
        reqData: Data,
        socketPath: String,
        allowHeadlessFallback: Bool = false
    ) -> Data? {
        let meta = inspectRequest(reqData)
        let client = IPCClient(socketPath: socketPath)
        defer { client.close() }

        do {
            return try client.send(reqData)
        } catch IPCBridgeError.connectFailed {
            let envHeadless = ProcessInfo.processInfo.environment["GLIDER_ALLOW_HEADLESS"] == "1"
            if meta.requiresLiveGUI && !allowHeadlessFallback && !envHeadless {
                guard let id = meta.id else { return nil }
                return encodeResult(
                    id: id,
                    result: textResult(
                        "Glider.app GUI is not running. Open /Applications/Glider.app so Privacy Shield, SafetyGate human confirmation, and emergency stop controls are active.",
                        isError: true
                    )
                )
            }
            return runRequestBlockingLocal(reqData)
        } catch IPCBridgeError.unauthorizedPeer {
            guard let id = meta.id else { return nil }
            return encodeError(
                id: id,
                code: -32003,
                message: "Rejected Glider IPC server: peer user or executable path mismatch."
            )
        } catch {
            if meta.requiresGUIDelivery {
                guard let id = meta.id else { return nil }
                return encodeError(
                    id: id,
                    code: -32001,
                    message: "Lost connection to Glider GUI during state-changing operation (\(error.localizedDescription)). Not executed locally to avoid split-brain or duplicate actions."
                )
            }
            let envHeadless = ProcessInfo.processInfo.environment["GLIDER_ALLOW_HEADLESS"] == "1"
            if meta.requiresLiveGUI && !allowHeadlessFallback && !envHeadless {
                guard let id = meta.id else { return nil }
                return encodeError(
                    id: id,
                    code: -32002,
                    message: "Glider GUI connection failed (\(error.localizedDescription))."
                )
            }
            return runRequestBlockingLocal(reqData)
        }
    }

    private static func runRequestBlockingLocal(_ reqData: Data) -> Data? {
        let box = ResponseBox()
        let sem = DispatchSemaphore(value: 0)
        Task.detached {
            let resp = await handleRequest(reqData, interactiveGUI: false)
            box.set(resp)
            sem.signal()
        }
        if Thread.isMainThread {
            while sem.wait(timeout: .now()) == .timedOut {
                _ = RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.005))
            }
        } else {
            sem.wait()
        }
        return box.get()
    }

    private static func inspectRequest(_ data: Data) -> (id: Any?, requiresGUIDelivery: Bool, requiresLiveGUI: Bool) {
        guard let req = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return (nil, false, false)
        }
        let id = req["id"]
        guard (req["method"] as? String) == "tools/call",
              let params = req["params"] as? [String: Any],
              let toolName = params["name"] as? String else {
            return (id, false, false)
        }
        let guiDeliveryTools: Set<String> = [
            "glider_act", "glider_undo", "glider_close", "glider_annotate",
            "glider_run_task", "glider_point", "glider_stop", "glider_set_mode"
        ]
        let guiDelivery = guiDeliveryTools.contains(toolName)
        let liveGUI = guiDelivery || toolName == "glider_observe"
        return (id, guiDelivery, liveGUI)
    }

    public static func configSnippet(executablePath: String? = Bundle.main.executablePath) -> String {
        let path = executablePath ?? "/Applications/Glider.app/Contents/MacOS/Glider"
        let obj: [String: Any] = [
            "mcpServers": [
                "glider": [
                    "command": path,
                    "args": ["--mcp"]
                ]
            ]
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
              let str = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return str
    }

    public static func handleRequest(
        _ data: Data,
        interactiveGUI: Bool = false,
        connectionContext: IPCConnectionContext? = nil
    ) async -> Data? {
        guard let req = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let method = req["method"] as? String else {
            return encodeError(id: NSNull(), code: -32700, message: "Parse error")
        }

        guard let id = req["id"] else {
            return nil
        }
        let params = req["params"] as? [String: Any] ?? [:]

        switch method {
        case "initialize":
            let toolsCap: [String: Any] = [:]
            return encodeResult(id: id, result: [
                "protocolVersion": protocolVersion,
                "capabilities": ["tools": toolsCap],
                "serverInfo": ["name": serverName, "version": serverVersion]
            ])

        case "ping":
            let empty: [String: Any] = [:]
            return encodeResult(id: id, result: empty)

        case "tools/list":
            return encodeResult(id: id, result: ["tools": toolSchemas])

        case "tools/call":
            guard let name = params["name"] as? String else {
                return encodeError(id: id, code: -32602, message: "Missing tool name")
            }
            let args = params["arguments"] as? [String: Any] ?? [:]
            let protectedTools: Set<String> = [
                "glider_observe", "glider_act", "glider_annotate", "glider_undo",
                "glider_run_task", "glider_point", "glider_set_mode"
            ]
            if interactiveGUI, let ctx = connectionContext, protectedTools.contains(name) {
                let isEmergencyStopOnly = (name == "glider_act")
                    && ((args["stop"] as? Bool) == true)
                    && (((args["actions"] as? [Any])?.isEmpty) ?? true)
                    && (((args["commands"] as? String)?.isEmpty) ?? true)
                if !isEmergencyStopOnly {
                    let authorized = await authorizeIPCConnectionIfNeeded(ctx)
                    if !authorized {
                        return encodeResult(
                            id: id,
                            result: textResult("External MCP client session was not approved by the user.", isError: true)
                        )
                    }
                }
            }
            let toolResult = await dispatchTool(
                name: name,
                args: args,
                interactiveGUI: interactiveGUI,
                ownerClientID: connectionContext?.clientID
            )
            return encodeResult(id: id, result: toolResult)

        default:
            return encodeError(id: id, code: -32601, message: "Method not found: \(method)")
        }
    }

    private static func authorizeIPCConnectionIfNeeded(_ ctx: IPCConnectionContext) async -> Bool {
        let ownPID = Darwin.getpid()
        if ctx.peerPID == ownPID || ctx.parentPID == ownPID {
            return true
        }
        if ClaudeCodeRunner.shared.isOwnedSubprocess(pid: ctx.parentPID) {
            return true
        }
        return await SafetyGate.shared.authorizeExternalMCPClient(
            parentPID: ctx.parentPID,
            parentStartEpoch: ctx.parentStartEpoch,
            parentPath: ctx.parentPath
        )
    }

    private static func dispatchTool(
        name: String,
        args: [String: Any],
        interactiveGUI: Bool,
        ownerClientID: String?
    ) async -> [String: Any] {
        switch name {
        case "glider_observe":
            return await handleObserve(args: args)
        case "glider_act":
            return await handleAct(args: args, interactiveGUI: interactiveGUI, ownerClientID: ownerClientID)
        case "glider_annotate":
            return await handleAnnotate(args: args)
        case "glider_status":
            return await handleStatus()
        case "glider_undo":
            let msg = await BatchExecutor.shared.executeUndo(ownerClientID: ownerClientID)
            return textResult(msg)
        case "glider_close":
            await BatchExecutor.shared.stopAndClear(clearHumanPauseLatch: false)
            await MainActor.run {
                SafetyGate.shared.clearSessionApprovals()
                RuntimeState.shared.clearAnnotations()
                RuntimeState.shared.stopGuide()
                RuntimeState.shared.clearReply()
            }
            return textResult("Session closed, session approvals cleared, overlays cleared, control returned.")
        case "glider_run_task":
            return await handleRunTask(args: args)
        case "glider_task_status":
            return handleTaskStatus(args: args)
        case "glider_tasks":
            return handleListTasks()
        case "glider_decide":
            return await handleDecide(args: args)
        case "glider_point":
            return await handlePoint(args: args)
        case "glider_stop":
            await BatchExecutor.shared.stopAndClear(clearHumanPauseLatch: true)
            await MainActor.run {
                SpeechSynthesizer.shared.stopSpeaking()
                RuntimeState.shared.clearAnnotations()
                RuntimeState.shared.stopGuide()
            }
            await LiveSessionManager.shared.stop(reason: "MCP glider_stop")
            return textResult("Stopped all active Glider tasks, Live mode, and overlays.")
        case "glider_set_mode":
            return await handleSetMode(args: args)
        default:
            return textResult("Unknown tool: \(name)", isError: true)
        }
    }

    private static func handleRunTask(args: [String: Any]) async -> [String: Any] {
        guard let prompt = (args["prompt"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !prompt.isEmpty else {
            return textResult("glider_run_task requires non-empty 'prompt'", isError: true)
        }
        let cfg = await MainActor.run { RuntimeState.shared.config }
        let requestedMode = (args["mode"] as? String).flatMap(ExecutionMode.parse) ?? cfg.executionMode
        let record = TaskAndHistoryStore.shared.createTask(title: prompt, mode: requestedMode, provider: cfg.brainMode.rawValue)
        TaskAndHistoryStore.shared.updateTask(id: record.id, status: .active)
        await MainActor.run { RuntimeState.shared.refreshTasksAndHistory() }

        let result = await DirectModelClient.runPrompt(prompt: prompt, config: cfg, modeOverride: requestedMode)
        TaskAndHistoryStore.shared.updateTask(
            id: record.id,
            status: result.ok ? .done : .failed,
            summary: result.reply,
            appendNote: result.reply
        )
        await MainActor.run { RuntimeState.shared.refreshTasksAndHistory() }
        return [
            "content": [["type": "text", "text": "Task \(record.id) (\(result.ok ? "done" : "failed")): \(result.reply)"]],
            "structuredContent": [
                "task_id": record.id,
                "status": result.ok ? "done" : "failed",
                "mode": requestedMode.rawValue,
                "reply": result.reply
            ],
            "isError": !result.ok
        ]
    }

    private static func handleTaskStatus(args: [String: Any]) -> [String: Any] {
        let taskId = args["task_id"] as? String
        let tasks = TaskAndHistoryStore.shared.listTasks()
        let found = taskId.flatMap { id in tasks.first(where: { $0.id == id }) } ?? tasks.first
        guard let t = found else {
            return textResult("No tasks recorded yet.")
        }
        let notes = t.notes.isEmpty ? "none" : t.notes.joined(separator: " | ")
        return textResult("Task \(t.id) [\(t.status.rawValue)] mode=\(t.mode) provider=\(t.provider)\nTitle: \(t.title)\nNotes: \(notes)")
    }

    private static func handleListTasks() -> [String: Any] {
        let tasks = TaskAndHistoryStore.shared.listTasks()
        if tasks.isEmpty { return textResult("No tasks recorded yet.") }
        let lines = tasks.prefix(20).map { "\($0.id) [\($0.status.rawValue)] (\($0.mode)) \($0.title)" }
        return textResult(lines.joined(separator: "\n"))
    }

    private static func handleDecide(args: [String: Any]) async -> [String: Any] {
        guard let question = (args["question"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !question.isEmpty else {
            return textResult("glider_decide requires 'question'", isError: true)
        }
        let options = (args["options"] as? [String]) ?? ["yes", "no"]
        let context = (args["context"] as? String) ?? ""
        let cfg = await MainActor.run { RuntimeState.shared.config }
        let dec = await DecisionEngine.decide(question: question, options: options, contextSummary: context, jpegB64: nil, config: cfg)
        return [
            "content": [["type": "text", "text": "answer=\(dec.answer) backend=\(dec.backend) (\(dec.durationMs)ms) reason=\(dec.reason)"]],
            "structuredContent": [
                "answer": dec.answer,
                "confidence": dec.confidence,
                "reason": dec.reason,
                "backend": dec.backend,
                "duration_ms": dec.durationMs
            ]
        ]
    }

    private static func handlePoint(args: [String: Any]) async -> [String: Any] {
        let target = (args["target"] as? String) ?? ""
        let label = (args["label"] as? String) ?? target
        let cfg = await MainActor.run { RuntimeState.shared.config }
        let hit = await ElementResolver.resolve(
            action: BatchAction(id: "mcp_point", op: .hover, target: target),
            catalog: [],
            excludedApps: cfg.excludedAppSet,
            privacyShieldEnabled: cfg.privacyShieldEnabled,
            vlaEndpoint: cfg.vlaEndpointURL
        )
        guard let hit else {
            return textResult("Could not locate '\(target)' on screen.", isError: true)
        }
        let ann = OverlayAnnotation(
            kind: .point,
            rect: RectBox(x: hit.point.x - 14, y: hit.point.y - 14, w: 28, h: 28),
            label: label,
            colorHex: "#38BDF8",
            ttlSeconds: Self.clampTTL((args["ttl_seconds"] as? NSNumber)?.doubleValue) ?? 6.0
        )
        await MainActor.run { RuntimeState.shared.setAnnotations([ann], append: true) }
        return [
            "content": [["type": "text", "text": "Pinned '\(hit.label)' at (\(Int(hit.point.x)), \(Int(hit.point.y))) via \(hit.tier.rawValue)"]],
            "structuredContent": [
                "x": hit.point.x,
                "y": hit.point.y,
                "label": hit.label,
                "tier": hit.tier.rawValue
            ]
        ]
    }

    private static func handleSetMode(args: [String: Any]) async -> [String: Any] {
        guard let raw = args["mode"] as? String, let mode = ExecutionMode.parse(raw) else {
            return textResult("Invalid mode. Choose one of: dry_run, background, drive, guide", isError: true)
        }
        let allowed: Bool = await MainActor.run {
            if mode == .drive && !RuntimeState.shared.config.allowDriveMode {
                return false
            }
            RuntimeState.shared.config.executionMode = mode
            HardwareGuard.shared.setExecutionMode(mode)
            return true
        }
        if !allowed {
            return textResult("Drive mode is disabled by user policy. Enable 'Allow Drive mode' in Glider Settings first.", isError: true)
        }
        return textResult("Execution mode switched to \(mode.displayName) (\(mode.rawValue)).")
    }

    private static func handleObserve(args: [String: Any]) async -> [String: Any] {
        let cfg = await MainActor.run { RuntimeState.shared.config }
        let excluded = cfg.excludedAppSet
        let includeImage = (args["include_image"] as? Bool) ?? true
        let drawSoM = (args["som"] as? Bool) ?? true
        let maxEl = min(max((args["max_elements"] as? NSNumber)?.intValue ?? 70, 10), 120)
        let maxWidth = min(max((args["max_width"] as? NSNumber)?.intValue ?? 1280, 640), 1920)
        let windowID = (args["window_id"] as? NSNumber)?.uint32Value
        let zoomCursor = (args["zoom_cursor"] as? Bool) ?? false
        let zoomRectDict = args["zoom_rect"] as? [String: Any]

        let cursor = InputDriver.shared.currentMouseLocation()
        let displays = ScreenStream.shared.listDisplays()
        let windows = ScreenStream.shared.listWindows(excludedApps: excluded)

        // When targeting a specific window_id, inspect that window's app rather than stamping frontmost AX marks onto it.
        let axSnap: AXWindowSnapshot
        if cfg.isPrivateModeActive {
            guard let privBid = cfg.validatedPrivateBundleID else {
                return textResult("Private Single-App Mode is active but no shared app bundle ID is selected.", isError: true)
            }
            axSnap = AccessibilityTree.shared.capturePrivateApp(
                bundleID: privBid,
                appName: cfg.privateAppName,
                maxElements: maxEl,
                excludedApps: excluded,
                redactSecrets: cfg.privacyShieldEnabled
            )
            if axSnap.pid <= 0 {
                return textResult("Private Single-App Mode: shared app '\(cfg.privateAppName.isEmpty ? privBid : cfg.privateAppName)' is not visible.", isError: true)
            }
        } else if let wid = windowID, let targetWin = windows.first(where: { $0.windowId == wid }) {
            axSnap = AccessibilityTree.shared.captureWindow(
                pid: targetWin.pid,
                windowFrame: targetWin.frame.cgRect,
                maxElements: maxEl,
                excludedApps: excluded,
                redactSecrets: cfg.privacyShieldEnabled
            )
        } else {
            axSnap = AccessibilityTree.shared.captureFrontmost(
                maxElements: maxEl,
                excludedApps: excluded,
                redactSecrets: cfg.privacyShieldEnabled
            )
        }

        var contentBlocks: [[String: Any]] = []
        var fusedCatalog = axSnap.elements
        var frameMeta = ""

        // Anchor display selection to the observed window's center unless zoom_cursor or zoom_rect targets another display.
        let preferredDisplayPoint: CGPoint = {
            if let z = zoomRectDict,
               let zx = (z["x"] as? NSNumber)?.doubleValue,
               let zy = (z["y"] as? NSNumber)?.doubleValue,
               let zw = (z["w"] as? NSNumber)?.doubleValue,
               let zh = (z["h"] as? NSNumber)?.doubleValue {
                return CGPoint(x: zx + zw * 0.5, y: zy + zh * 0.5)
            }
            if zoomCursor {
                return cursor
            }
            if let wf = axSnap.windowFrame, wf.width > 0, wf.height > 0 {
                return CGPoint(x: wf.midX, y: wf.midY)
            }
            return cursor
        }()

        if includeImage {
            do {
                let raw = try await ScreenStream.shared.captureLatest(
                    excludedApps: excluded,
                    windowID: windowID,
                    privateAppBundleID: cfg.isPrivateModeActive ? cfg.validatedPrivateBundleID : nil,
                    requirePrivateApp: cfg.isPrivateModeActive,
                    nearPoint: preferredDisplayPoint,
                    maxAgeSeconds: 0.35
                )

                // Collect secure password fields across all visible windows FIRST before building OCR or catalog.
                let visibleSecure = AccessibilityTree.shared.collectAllVisibleSecureFieldRects(
                    in: raw.logicalBounds,
                    excludedApps: excluded
                )
                if cfg.privacyShieldEnabled && !visibleSecure.coverageComplete {
                    let reason = visibleSecure.failureReason ?? "incomplete window scan"
                    return textResult("Observation suppressed: Privacy Shield could not verify all visible windows (\(reason)).", isError: true)
                }
                let allSecureRects = axSnap.secureFieldRects + visibleSecure.rects

                let ocrObs: [VNRecognizedTextObservation]
                if cfg.privacyShieldEnabled {
                    ocrObs = try OCREngine.shared.recognizeThrowing(in: raw.image, accurate: false)
                } else {
                    ocrObs = (try? OCREngine.shared.recognizeThrowing(in: raw.image, accurate: false)) ?? []
                }

                let origSecretLogicalRects = cfg.privacyShieldEnabled
                    ? PrivacyShield.fullFrameSecretLogicalRects(from: ocrObs, logicalBounds: raw.logicalBounds)
                    : []
                let allExcludedLogicalRects = cfg.privacyShieldEnabled
                    ? (allSecureRects + origSecretLogicalRects)
                    : []

                let ocrBoxes = OCREngine.shared.extractTextBoxes(
                    from: ocrObs,
                    logicalBounds: raw.logicalBounds,
                    privacyShieldEnabled: cfg.privacyShieldEnabled,
                    excludedLogicalRects: allExcludedLogicalRects,
                    limit: 50
                )
                let candidateCatalog = ElementResolver.fuseCatalog(
                    axElements: axSnap.elements,
                    ocrBoxes: ocrBoxes,
                    excludedLogicalRects: allExcludedLogicalRects,
                    displayBounds: raw.logicalBounds,
                    maxTotal: maxEl
                )

                guard let rendered = FrameRenderer.render(
                    image: raw.image,
                    logicalBounds: raw.logicalBounds,
                    secureFieldLogicalRects: allSecureRects,
                    additionalSensitiveLogicalRects: origSecretLogicalRects,
                    privacyShieldEnabled: cfg.privacyShieldEnabled,
                    elementsForSoM: candidateCatalog,
                    drawSoM: drawSoM,
                    maxWidth: maxWidth,
                    jpegQuality: 0.78
                ) else {
                    return textResult("Observation suppressed: Privacy Shield redaction failed closed.", isError: true)
                }

                let cropRect: CGRect? = {
                    if let z = zoomRectDict,
                       let zx = (z["x"] as? NSNumber)?.doubleValue,
                       let zy = (z["y"] as? NSNumber)?.doubleValue,
                       let zw = (z["w"] as? NSNumber)?.doubleValue,
                       let zh = (z["h"] as? NSNumber)?.doubleValue {
                        return CGRect(x: zx, y: zy, width: zw, height: zh)
                    }
                    if zoomCursor {
                        return CGRect(x: cursor.x - 180, y: cursor.y - 120, width: 360, height: 240)
                    }
                    return nil
                }()

                var renderedCropBlock: [String: Any]?
                var cropMetaSuffix = ""
                if let cropRect {
                    if let crop = FrameRenderer.renderMagnifiedCrop(
                        from: raw.image,
                        imageLogicalBounds: raw.logicalBounds,
                        cropLogicalRect: cropRect,
                        secureFieldLogicalRects: allSecureRects,
                        additionalSensitiveLogicalRects: origSecretLogicalRects,
                        cursorLogicalPoint: cursor,
                        privacyShieldEnabled: cfg.privacyShieldEnabled
                    ) {
                        cropMetaSuffix = " | ZoomCrop: \(crop.width)x\(crop.height)px logical=(\(Int(crop.logicalRect.origin.x)),\(Int(crop.logicalRect.origin.y)),\(Int(crop.logicalRect.width))x\(Int(crop.logicalRect.height)))"
                        renderedCropBlock = [
                            "type": "image",
                            "data": crop.jpegData.base64EncodedString(),
                            "mimeType": "image/jpeg"
                        ]
                    } else if cfg.privacyShieldEnabled {
                        return textResult("Zoom crop suppressed: Privacy Shield redaction failed closed.", isError: true)
                    }
                }

                // Publish catalog only after all Privacy Shield checks, image redaction, and crop checks succeed.
                fusedCatalog = candidateCatalog
                await BatchExecutor.shared.updateCatalog(fusedCatalog, snapshotId: axSnap.snapshotId, generation: axSnap.generation)

                let f = rendered.frame
                frameMeta = "Frame: \(f.encodedWidth)x\(f.encodedHeight)px logical=(\(Int(f.logicalBounds.origin.x)),\(Int(f.logicalBounds.origin.y)),\(Int(f.logicalBounds.width))x\(Int(f.logicalBounds.height))) hash=\(String(f.frameHash, radix: 16)) redacted=\(f.redactedCount) som=\(drawSoM) snapshot_id=\(axSnap.snapshotId)\(cropMetaSuffix)"
                contentBlocks.append([
                    "type": "image",
                    "data": f.jpegData.base64EncodedString(),
                    "mimeType": "image/jpeg"
                ])
                if let renderedCropBlock {
                    contentBlocks.append(renderedCropBlock)
                }
            } catch {
                if cfg.privacyShieldEnabled, error is OCREngineError {
                    return textResult("Observation suppressed: Privacy Shield OCR failed closed (\(error.localizedDescription)).", isError: true)
                }
                frameMeta = "Screenshot unavailable: \(error.localizedDescription)"
                await BatchExecutor.shared.updateCatalog(fusedCatalog, snapshotId: axSnap.snapshotId, generation: axSnap.generation)
            }
        } else {
            if cfg.privacyShieldEnabled {
                let dispBounds = axSnap.windowFrame ?? AccessibilityTree.virtualDesktopCGBounds()
                let visibleSecure = AccessibilityTree.shared.collectAllVisibleSecureFieldRects(in: dispBounds, excludedApps: excluded)
                if !visibleSecure.coverageComplete {
                    let reason = visibleSecure.failureReason ?? "incomplete window scan"
                    return textResult("Observation suppressed: Privacy Shield could not verify visible windows (\(reason)).", isError: true)
                }
                let allSecure = (axSnap.secureFieldRects + visibleSecure.rects).map { $0.insetBy(dx: -3, dy: -3) }
                fusedCatalog = axSnap.elements.filter { el in
                    !allSecure.contains(where: { $0.intersects(el.frame.cgRect) })
                }
            }
            await BatchExecutor.shared.updateCatalog(fusedCatalog, snapshotId: axSnap.snapshotId, generation: axSnap.generation)
        }

        let safeTitle = cfg.privacyShieldEnabled ? PrivacyShield.redactText(axSnap.windowTitle) : axSnap.windowTitle
        var lines: [String] = []
        lines.append("Snapshot: \(axSnap.snapshotId) | Cursor: (\(Int(cursor.x)), \(Int(cursor.y)))")
        if !frameMeta.isEmpty { lines.append(frameMeta) }
        lines.append("Displays: " + displays.map { "id=\($0.displayId) \(Int($0.frame.x)),\(Int($0.frame.y)) \(Int($0.frame.w))x\(Int($0.frame.h))@\($0.scaleFactor)x\($0.isMain ? " [main]" : "")" }.joined(separator: "; "))
        let winPreview = windows.prefix(12).map { "#\($0.windowId) \($0.appName): \"\($0.title.prefix(36))\" (\(Int($0.frame.x)),\(Int($0.frame.y)),\(Int($0.frame.w))x\(Int($0.frame.h)))" }
        lines.append("Windows:\n  " + winPreview.joined(separator: "\n  "))
        lines.append("Frontmost: \(axSnap.privacyHidden ? "[HIDDEN_BY_PRIVACY_SHIELD]" : "\(axSnap.appName) (\(axSnap.bundleID)): \"\(safeTitle)\"")")
        if !fusedCatalog.isEmpty {
            lines.append("Elements (#id [role] \"label\" @(logical_x,logical_y)):")
            for el in fusedCatalog {
                lines.append("  " + el.compactLine(redactSecrets: cfg.privacyShieldEnabled))
            }
        }

        contentBlocks.insert(["type": "text", "text": lines.joined(separator: "\n")], at: 0)
        return [
            "content": contentBlocks,
            "structuredContent": [
                "snapshot_id": axSnap.snapshotId,
                "generation": axSnap.generation,
                "element_count": fusedCatalog.count
            ]
        ]
    }

    private static func handleAct(
        args: [String: Any],
        interactiveGUI: Bool,
        ownerClientID: String?
    ) async -> [String: Any] {
        let stop = (args["stop"] as? Bool) ?? false
        let remove = (args["remove"] as? [String]) ?? []
        let returnFrame = (args["return_frame"] as? Bool) ?? true
        let drawSoM = (args["som"] as? Bool) ?? true
        let zoomCursor = (args["zoom_cursor"] as? Bool) ?? false
        let batchSnapshotId = args["snapshot_id"] as? String
        let modeOverride = (args["mode"] as? String).flatMap(ExecutionMode.parse)

        var parsedActions: [BatchAction] = []
        if let rawList = args["actions"] as? [[String: Any]] {
            for (idx, item) in rawList.enumerated() {
                guard let action = decodeAction(item, fallbackIndex: idx + 1, defaultSnapshotId: batchSnapshotId) else {
                    return textResult("Invalid action at index \(idx): missing or unknown 'op'", isError: true)
                }
                parsedActions.append(action)
            }
        }
        if let cmdStr = args["commands"] as? String, !cmdStr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let bounds = CGDisplayBounds(CGMainDisplayID())
            for (idx, line) in cmdStr.split(separator: "\n").enumerated() {
                if case .action(let act) = CommandGrammar.parseLine(
                    String(line),
                    stepId: "cmd_\(idx + 1)",
                    logicalBounds: bounds,
                    grid: .logical,
                    snapshotId: batchSnapshotId
                ) {
                    parsedActions.append(act)
                }
            }
        }

        let result = await BatchExecutor.shared.execute(
            actions: parsedActions,
            remove: remove,
            stop: stop,
            interactiveGUI: interactiveGUI,
            ownerClientID: ownerClientID,
            modeOverride: modeOverride
        )

        var lines: [String] = []
        lines.append("Batch status: \(result.status.rawValue) (\(result.elapsedMs) ms) | user_took_control: \(result.userTookControl)")
        if result.userTookControl {
            lines.append("HUMAN TAKEOVER: The user moved the mouse, typed, or pressed a kill-switch. Ask the user before resuming.")
        }
        if let heldId = result.heldId {
            lines.append("Held at step: \(heldId): \(result.holdReason ?? "failed")")
        }
        if let token = result.approvalToken {
            lines.append("Approval token: \(token)")
        }
        if !result.queuedIds.isEmpty {
            lines.append("Remaining queued ids: \(result.queuedIds.joined(separator: ", "))")
        }
        for step in result.executed {
            let ptStr = step.resolvedPoint.map { " @(\(Int($0.x)),\(Int($0.y)))" } ?? ""
            lines.append("  [\(step.outcome.rawValue)] \(step.id) (\(step.op.rawValue), \(step.tier.rawValue), \(step.durationMs)ms)\(ptStr): \(step.detail)")
        }

        var contentBlocks: [[String: Any]] = [["type": "text", "text": lines.joined(separator: "\n")]]

        if returnFrame {
            let obs = await handleObserve(args: [
                "include_image": true,
                "som": drawSoM,
                "zoom_cursor": zoomCursor,
                "max_elements": 60
            ])
            if let blocks = obs["content"] as? [[String: Any]] {
                contentBlocks.append(contentsOf: blocks)
            }
        }

        var structured: [String: Any] = [
            "status": result.status.rawValue,
            "user_took_control": result.userTookControl,
            "queued_ids": result.queuedIds,
            "elapsed_ms": result.elapsedMs
        ]
        if let heldId = result.heldId { structured["held_id"] = heldId }
        if let holdReason = result.holdReason { structured["hold_reason"] = holdReason }
        if let token = result.approvalToken { structured["approval_token"] = token }

        return [
            "content": contentBlocks,
            "structuredContent": structured,
            "isError": false
        ]
    }

    private static func handleAnnotate(args: [String: Any]) async -> [String: Any] {
        let clear = (args["clear"] as? Bool) ?? false
        let append = (args["append"] as? Bool) ?? false
        let cfg = await MainActor.run { RuntimeState.shared.config }

        if clear {
            await MainActor.run {
                RuntimeState.shared.clearAnnotations()
                RuntimeState.shared.stopGuide()
                RuntimeState.shared.clearReply()
            }
        }

        var resolvedAnnotations: [OverlayAnnotation] = []
        if let rawAnns = args["annotations"] as? [[String: Any]] {
            for item in rawAnns {
                if let direct = decodeAnnotation(item) {
                    resolvedAnnotations.append(direct)
                } else if let target = item["target"] as? String, !target.isEmpty {
                    let probe = BatchAction(id: "ann_probe", op: .hover, target: target, near: item["near"] as? String)
                    if let hit = await ElementResolver.resolve(
                        action: probe,
                        catalog: [],
                        excludedApps: cfg.excludedAppSet,
                        privacyShieldEnabled: cfg.privacyShieldEnabled
                    ) {
                        let kind = AnnotationKind(rawValue: (item["kind"] as? String) ?? "circle") ?? .circle
                        var endPt: PointBox?
                        if let to = item["end"] as? [String: Any],
                           let ex = (to["x"] as? NSNumber)?.doubleValue,
                           let ey = (to["y"] as? NSNumber)?.doubleValue {
                            endPt = PointBox(x: ex, y: ey)
                        }
                        resolvedAnnotations.append(OverlayAnnotation(
                            kind: kind,
                            rect: RectBox(hit.frame),
                            endPoint: endPt,
                            label: item["label"] as? String,
                            colorHex: item["color"] as? String,
                            ttlSeconds: Self.clampTTL((item["ttl_seconds"] as? NSNumber)?.doubleValue)
                        ))
                    }
                }
            }
            if !resolvedAnnotations.isEmpty {
                await MainActor.run { RuntimeState.shared.setAnnotations(resolvedAnnotations, append: append) }
            }
        }

        var guideCount = 0
        if let rawGuides = args["guide_steps"] as? [[String: Any]], !rawGuides.isEmpty {
            var steps: [GuideStep] = []
            for item in rawGuides {
                let title = (item["title"] as? String) ?? "Step"
                let detail = (item["detail"] as? String) ?? ""
                var rectBox: RectBox?
                if let r = item["rect"] as? [String: Any],
                   let x = (r["x"] as? NSNumber)?.doubleValue,
                   let y = (r["y"] as? NSNumber)?.doubleValue,
                   let w = (r["w"] as? NSNumber)?.doubleValue,
                   let h = (r["h"] as? NSNumber)?.doubleValue {
                    rectBox = RectBox(x: x, y: y, w: w, h: h)
                } else if let target = item["target"] as? String, !target.isEmpty {
                    let probe = BatchAction(id: "guide_probe", op: .hover, target: target)
                    if let hit = await ElementResolver.resolve(
                        action: probe,
                        catalog: [],
                        excludedApps: cfg.excludedAppSet,
                        privacyShieldEnabled: cfg.privacyShieldEnabled
                    ) {
                        rectBox = RectBox(hit.frame)
                    }
                }
                if let rectBox {
                    steps.append(GuideStep(title: title, detail: detail, targetRect: rectBox, targetLabel: item["target"] as? String))
                }
            }
            guideCount = steps.count
            if !steps.isEmpty {
                await MainActor.run { RuntimeState.shared.startGuide(steps) }
            }
        }

        if let toast = args["toast"] as? [String: Any], let body = toast["body"] as? String {
            let title = (toast["title"] as? String) ?? "Glider"
            let color = toast["color"] as? String
            let ttl = Self.clampTTL((toast["ttl_seconds"] as? NSNumber)?.doubleValue) ?? 7.0
            await MainActor.run {
                RuntimeState.shared.showReply(title: title, body: body, accentHex: color, autoHideSeconds: ttl)
            }
        }

        return textResult("Updated overlays: \(resolvedAnnotations.count) annotation(s), \(guideCount) guide step(s).")
    }

    private static func handleStatus() async -> [String: Any] {
        let snap = await BatchExecutor.shared.currentSnapshot()
        let cfg = await MainActor.run { RuntimeState.shared.config }
        let liveOn = await MainActor.run { RuntimeState.shared.isLiveModeActive }
        let egress = EgressDisclosure.describe(for: cfg, liveActive: liveOn)
        let voice = await VoiceEngine.permissionStatus()
        let perms = PermissionSnapshot(
            accessibility: AccessibilityTree.shared.isTrusted(prompt: false),
            screenRecording: ScreenStream.shared.hasPermission(),
            microphone: voice.mic,
            speechRecognition: voice.speech,
            eventTapActive: HardwareGuard.shared.isTapActive
        )
        let hasUndo = await MainActor.run { !RuntimeState.shared.undoSummary.isEmpty }
        let guiAlive = IPCClient.isServerAlive()
        let text = """
        Glider v\(serverVersion)
        GUI Live IPC: \(guiAlive ? "connected" : "headless")
        Mode: \(cfg.executionMode.displayName) (\(cfg.executionMode.rawValue)) | Live: \(liveOn ? "active" : "off")
        Egress: \(egress.menuBadgeText)
        Batch Status: \(snap.status.rawValue) | Held: \(snap.heldId ?? "none") | Queued: \(snap.queuedIds.count)
        Permissions: accessibility=\(perms.accessibility) screenRecording=\(perms.screenRecording) eventTap=\(perms.eventTapActive) mic=\(perms.microphone) speech=\(perms.speechRecognition)
        Undo Available: \(hasUndo ? "yes" : "no")
        """
        return textResult(text)
    }

    public static func clampTTL(_ raw: Double?) -> Double? {
        guard let raw, raw.isFinite, raw > 0 else { return nil }
        return min(max(raw, 0.05), 3600.0)
    }

    public static func decodeAnnotation(_ item: [String: Any]) -> OverlayAnnotation? {
        guard let r = item["rect"] as? [String: Any],
              let x = (r["x"] as? NSNumber)?.doubleValue,
              let y = (r["y"] as? NSNumber)?.doubleValue,
              let w = (r["w"] as? NSNumber)?.doubleValue,
              let h = (r["h"] as? NSNumber)?.doubleValue,
              x.isFinite, y.isFinite, w.isFinite, h.isFinite else {
            return nil
        }
        let kind = AnnotationKind(rawValue: (item["kind"] as? String) ?? "circle") ?? .circle
        var endPt: PointBox?
        if let to = item["end"] as? [String: Any],
           let ex = (to["x"] as? NSNumber)?.doubleValue,
           let ey = (to["y"] as? NSNumber)?.doubleValue,
           ex.isFinite, ey.isFinite {
            endPt = PointBox(x: ex, y: ey)
        }
        return OverlayAnnotation(
            kind: kind,
            rect: RectBox(x: x, y: y, w: w, h: h),
            endPoint: endPt,
            label: item["label"] as? String,
            colorHex: item["color"] as? String,
            ttlSeconds: clampTTL((item["ttl_seconds"] as? NSNumber)?.doubleValue)
        )
    }

    public static func decodeAction(_ dict: [String: Any], fallbackIndex: Int, defaultSnapshotId: String? = nil) -> BatchAction? {
        guard let opStr = dict["op"] as? String, let op = ActionOp(rawValue: opStr) else {
            return nil
        }
        // Generate collision-free IDs when omitted so unrelated requests never overwrite a held step.
        let id = (dict["id"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "step_\(UUID().uuidString.prefix(8))_\(fallbackIndex)"
        let layout = (dict["layout"] as? String).flatMap(WindowTile.init(rawValue:))
        var keys = dict["keys"] as? [String]
        if keys == nil, let single = dict["key"] as? String, !single.isEmpty {
            keys = [single]
        }
        let annotation = (dict["annotation"] as? [String: Any]).flatMap { decodeAnnotation($0) }
        return BatchAction(
            id: id,
            op: op,
            target: dict["target"] as? String,
            role: dict["role"] as? String,
            near: dict["near"] as? String,
            elementId: (dict["element_id"] as? NSNumber)?.intValue,
            x: (dict["x"] as? NSNumber)?.doubleValue,
            y: (dict["y"] as? NSNumber)?.doubleValue,
            toX: (dict["to_x"] as? NSNumber)?.doubleValue,
            toY: (dict["to_y"] as? NSNumber)?.doubleValue,
            text: dict["text"] as? String,
            clearFirst: dict["clear_first"] as? Bool,
            keys: keys,
            dx: (dict["dx"] as? NSNumber)?.intValue,
            dy: (dict["dy"] as? NSNumber)?.intValue,
            ms: (dict["ms"] as? NSNumber)?.intValue,
            timeoutMs: (dict["timeout_ms"] as? NSNumber)?.intValue,
            expectChange: dict["expect_change"] as? Bool,
            background: dict["background"] as? Bool,
            app: dict["app"] as? String,
            url: dict["url"] as? String,
            windowId: (dict["window_id"] as? NSNumber)?.uint32Value,
            layout: layout,
            menuPath: dict["menu_path"] as? String,
            annotation: annotation,
            approvalToken: dict["approval_token"] as? String,
            snapshotId: (dict["snapshot_id"] as? String) ?? defaultSnapshotId
        )
    }

    public static var toolSchemas: [[String: Any]] {
        [
            [
                "name": "glider_observe",
                "description": "Observe macOS desktop state: displays, windows, cursor position, Privacy-Shield-redacted Accessibility + ANE OCR element catalog (#1..#N), redacted screenshot with optional Set-of-Marks numbered badges, and optional magnified Retina cursor/region crop.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "include_image": ["type": "boolean", "description": "Return a redacted JPEG frame (default true)."],
                        "som": ["type": "boolean", "description": "Draw numbered Set-of-Marks badges onto the frame (default true)."],
                        "window_id": ["type": "integer", "description": "Optional specific CGWindowID to capture."],
                        "max_elements": ["type": "integer", "description": "Max fused AX+OCR elements to return (default 70)."],
                        "max_width": ["type": "integer", "description": "Max encoded JPEG width in pixels (default 1280)."],
                        "zoom_cursor": ["type": "boolean", "description": "Include a magnified native Retina crop around the cursor with crosshair."],
                        "zoom_rect": [
                            "type": "object",
                            "description": "Optional logical screen rectangle {x, y, w, h} for a magnified native Retina crop.",
                            "properties": [
                                "x": ["type": "number"], "y": ["type": "number"],
                                "w": ["type": "number"], "h": ["type": "number"]
                            ]
                        ]
                    ]
                ]
            ],
            [
                "name": "glider_act",
                "description": "Execute an ordered batch of ID-addressed macOS actions (Tier-0 AX -> Tier-1 ANE OCR -> SoM/Coord/VLA). Holds automatically on failure, SafetyGate confirmation, or human takeover so later actions never fire blindly. Reuse a queued step id to rewrite it, or pass remove/stop to steer live.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "actions": [
                            "type": "array",
                            "description": "Ordered actions to queue or rewrite by id.",
                            "items": [
                                "type": "object",
                                "properties": [
                                    "id": ["type": "string"],
                                    "op": [
                                        "type": "string",
                                        "enum": [
                                            "click", "double_click", "right_click", "hover", "drag",
                                            "type", "key", "scroll", "wait", "wait_change", "wait_settle",
                                            "open_app", "open_url", "focus_window", "tile_window",
                                            "menu", "ax_set_value", "annotate", "clear_annotations"
                                        ]
                                    ],
                                    "target": ["type": "string", "description": "Visible label for AX/OCR/VLA grounding."],
                                    "role": ["type": "string", "description": "Optional AX role hint (e.g. Button, TextField, Link)."],
                                    "near": ["type": "string", "description": "Nearby landmark text to disambiguate repeated labels."],
                                    "element_id": ["type": "integer", "description": "Numbered #id from glider_observe Set-of-Marks catalog."],
                                    "x": ["type": "number"], "y": ["type": "number"],
                                    "to_x": ["type": "number"], "to_y": ["type": "number"],
                                    "text": ["type": "string"],
                                    "clear_first": ["type": "boolean"],
                                    "keys": ["type": "array", "items": ["type": "string"]],
                                    "key": ["type": "string"],
                                    "dx": ["type": "integer"], "dy": ["type": "integer"],
                                    "ms": ["type": "integer"], "timeout_ms": ["type": "integer"],
                                    "expect_change": ["type": "boolean", "description": "Hold batch if screen hash does not change after step."],
                                    "background": ["type": "boolean", "description": "Prefer background AXPress / cursor-preserving click."],
                                    "app": ["type": "string"],
                                    "url": ["type": "string"],
                                    "window_id": ["type": "integer"],
                                    "layout": ["type": "string"],
                                    "menu_path": ["type": "string"],
                                    "annotation": ["type": "object", "description": "Overlay annotation payload for op=annotate."],
                                    "approval_token": ["type": "string"],
                                    "snapshot_id": ["type": "string", "description": "Snapshot ID from glider_observe; required when element_id is used."]
                                ],
                                "required": ["op"]
                            ]
                        ],
                        "snapshot_id": ["type": "string", "description": "Default snapshot_id from glider_observe applied to all actions in this batch."],
                        "remove": ["type": "array", "items": ["type": "string"], "description": "Queued step ids to drop."],
                        "stop": ["type": "boolean", "description": "Stop active step and clear queue. Send stop requests without bundled actions."],
                        "return_frame": ["type": "boolean", "description": "Return a fresh redacted frame after the batch (default true)."],
                        "som": ["type": "boolean", "description": "Draw Set-of-Marks badges on returned frame (default true)."],
                        "zoom_cursor": ["type": "boolean", "description": "Also return magnified Retina crop around cursor."]
                    ]
                ]
            ],
            [
                "name": "glider_annotate",
                "description": "Draw native Glider on-screen overlays without clicking: circles, boxes, spotlights, arrows, callouts, floating toast cards, or interactive step-by-step guides. Supports either logical rect or semantic target label.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "clear": ["type": "boolean"],
                        "append": ["type": "boolean"],
                        "annotations": ["type": "array", "items": ["type": "object"]],
                        "guide_steps": ["type": "array", "items": ["type": "object"]],
                        "toast": ["type": "object"]
                    ]
                ]
            ],
            [
                "name": "glider_status",
                "description": "Return Glider permission status, event-tap health, live GUI IPC link state, active/held batch state, and undo availability.",
                "inputSchema": ["type": "object", "properties": [String: Any]()]
            ],
            [
                "name": "glider_undo",
                "description": "Rewind the last mutating batch (revert typing, close newly opened tabs, restore clipboard and prior app).",
                "inputSchema": ["type": "object", "properties": [String: Any]()]
            ],
            [
                "name": "glider_close",
                "description": "Stop any active batch, clear session approvals, release modifiers, clear temporary overlays, and return control to the user.",
                "inputSchema": ["type": "object", "properties": [String: Any]()]
            ],
            [
                "name": "glider_run_task",
                "description": "Run a natural-language desktop task through Glider's active planner and record it in persistent task history.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "prompt": ["type": "string", "description": "Natural-language task instruction."],
                        "mode": ["type": "string", "enum": ["dry_run", "background", "drive", "guide"]]
                    ],
                    "required": ["prompt"]
                ]
            ],
            [
                "name": "glider_task_status",
                "description": "Read the status and notes of a persistent Glider task (or the latest task when task_id is omitted).",
                "inputSchema": [
                    "type": "object",
                    "properties": ["task_id": ["type": "string"]]
                ]
            ],
            [
                "name": "glider_tasks",
                "description": "List recent persistent Glider tasks across sessions.",
                "inputSchema": ["type": "object", "properties": [String: Any]()]
            ],
            [
                "name": "glider_decide",
                "description": "Ask Glider's fast bounded Decision Engine to pick one option from a small list (fail-closed).",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "question": ["type": "string"],
                        "options": ["type": "array", "items": ["type": "string"]],
                        "context": ["type": "string"]
                    ],
                    "required": ["question"]
                ]
            ],
            [
                "name": "glider_point",
                "description": "Locate a UI target via Accessibility, Vision OCR, or Pointer Lane and pin an on-screen marker without clicking.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "target": ["type": "string"],
                        "label": ["type": "string"],
                        "ttl_seconds": ["type": "number"]
                    ],
                    "required": ["target"]
                ]
            ],
            [
                "name": "glider_stop",
                "description": "Immediately halt all running Glider tasks, Live mode, speech output, and overlays.",
                "inputSchema": ["type": "object", "properties": [String: Any]()]
            ],
            [
                "name": "glider_set_mode",
                "description": "Switch Glider execution mode (dry_run, background, drive, guide).",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "mode": ["type": "string", "enum": ["dry_run", "background", "drive", "guide"]]
                    ],
                    "required": ["mode"]
                ]
            ]
        ]
    }

    private static func textResult(_ text: String, isError: Bool = false) -> [String: Any] {
        var out: [String: Any] = ["content": [["type": "text", "text": text]]]
        if isError { out["isError"] = true }
        return out
    }

    private static func encodeResult(id: Any, result: [String: Any]) -> Data? {
        try? JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id, "result": result])
    }

    private static func encodeError(id: Any, code: Int, message: String) -> Data? {
        try? JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]])
    }
}

private final class ResponseBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Data?
    func set(_ v: Data?) { lock.withLock { value = v } }
    func get() -> Data? { lock.withLock { value } }
}
