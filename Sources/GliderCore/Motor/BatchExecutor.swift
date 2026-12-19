import AppKit
import CoreGraphics
import Foundation

/// Pure queue state reducer for unit-testable live steering (rewrite by id, append, remove, stop).
public struct BatchQueueState: Sendable, Equatable {
    public var queue: [BatchAction] = []
    public var heldId: String? = nil
    public var status: BatchStatus = .idle

    public init(queue: [BatchAction] = [], heldId: String? = nil, status: BatchStatus = .idle) {
        self.queue = queue
        self.heldId = heldId
        self.status = status
    }

    public mutating func applyEdit(actions: [BatchAction], remove: [String], stop: Bool) {
        if stop {
            queue.removeAll()
            heldId = nil
            status = .stopped
        }
        if !remove.isEmpty {
            let dropSet = Set(remove)
            queue.removeAll { dropSet.contains($0.id) }
            if let hid = heldId, dropSet.contains(hid) {
                heldId = nil
            }
        }
        // Takeover holds require explicit stop or explicit removal of heldId, never accidental ID overwrite.
        let preserveTakeoverHold = (status == .userTookControl && heldId != nil)
        for incoming in actions {
            if let idx = queue.firstIndex(where: { $0.id == incoming.id }) {
                if preserveTakeoverHold && heldId == incoming.id {
                    queue.append(incoming)
                } else {
                    queue[idx] = incoming
                    if heldId == incoming.id { heldId = nil }
                }
            } else {
                queue.append(incoming)
            }
        }
        if !queue.isEmpty && heldId == nil {
            status = .running
        } else if queue.isEmpty && status != .stopped {
            status = .idle
        }
    }
}

private struct StoredCatalogSnapshot {
    let snapshotId: String
    let generation: UInt64
    let elements: [ElementRecord]
}

/// System-1 batched motor executor with cancellation generations, snapshot binding, and persistent holds.
public actor BatchExecutor {
    public static let shared = BatchExecutor()

    private var state = BatchQueueState()
    private var snapshotsById: [String: StoredCatalogSnapshot] = [:]
    private var snapshotOrder: [String] = []
    private var latestSnapshotId: String = ""
    private var latestCatalog: [ElementRecord] = []
    private var latestCatalogGeneration: UInt64 = 0
    private static let maxStoredCatalogs = 8

    private var lastBatchStatus: BatchStatus = .idle
    private var lastExecutedReports: [StepReport] = []

    // stopGeneration invalidates waiting batches; executionGeneration guards active queue mutation.
    private var stopGeneration: UInt64 = 0
    private var executionGeneration: UInt64 = 0
    private var isExecutingLoop = false
    private var activeOwnerClientID: String?
    private var loopWaiters: [(stopGen: UInt64, clientID: String?, cont: CheckedContinuation<Bool, Never>)] = []
    private var activeStepTask: Task<(report: StepReport, approvalToken: String?), Never>?

    private init() {}

    public func updateCatalog(_ elements: [ElementRecord], snapshotId: String = "", generation: UInt64 = 0) {
        let gen = generation != 0 ? generation : (elements.first?.snapshotGeneration ?? latestCatalogGeneration)
        let sid = snapshotId.isEmpty ? AccessibilityTree.shared.currentSnapshotId() : snapshotId
        latestCatalog = elements
        latestCatalogGeneration = gen
        if !sid.isEmpty {
            latestSnapshotId = sid
            snapshotsById[sid] = StoredCatalogSnapshot(snapshotId: sid, generation: gen, elements: elements)
            snapshotOrder.removeAll { $0 == sid }
            snapshotOrder.append(sid)
            while snapshotOrder.count > Self.maxStoredCatalogs {
                let evicted = snapshotOrder.removeFirst()
                snapshotsById.removeValue(forKey: evicted)
            }
        }
    }

    public func currentSnapshot() -> (status: BatchStatus, queuedIds: [String], heldId: String?, recent: [StepReport]) {
        (lastBatchStatus, state.queue.map(\.id), state.heldId, lastExecutedReports)
    }

    private func cancelAllWaiters() {
        let waiters = loopWaiters
        loopWaiters.removeAll()
        for w in waiters {
            w.cont.resume(returning: false)
        }
    }

    public func stopAndClear(clearHumanPauseLatch: Bool = true) async {
        stopGeneration &+= 1
        executionGeneration &+= 1
        if clearHumanPauseLatch {
            HardwareGuard.shared.markStopped(latchHumanPause: false)
            HardwareGuard.shared.clearHumanPauseLatch()
        } else {
            HardwareGuard.shared.markStopped(latchHumanPause: false)
        }
        activeStepTask?.cancel()
        activeStepTask = nil
        activeOwnerClientID = nil
        InputDriver.shared.releaseAllModifiersAndButtons()
        cancelAllWaiters()
        state.queue.removeAll()
        state.heldId = nil
        state.status = .stopped
        lastBatchStatus = .stopped
        await MainActor.run {
            SafetyGate.shared.resolveInteractiveApproval(approved: false, rememberForSession: false)
            RuntimeState.shared.phase = RuntimeState.shared.isMicListening ? .listening : .idle
            RuntimeState.shared.statusText = "Stopped"
            RuntimeState.shared.hideOverlayCursor(immediate: true)
            RuntimeState.shared.clearAnnotations()
        }
    }

    public func cancelClient(clientID: String) async {
        var remaining: [(stopGen: UInt64, clientID: String?, cont: CheckedContinuation<Bool, Never>)] = []
        for w in loopWaiters {
            if w.clientID == clientID {
                w.cont.resume(returning: false)
            } else {
                remaining.append(w)
            }
        }
        loopWaiters = remaining
        if isExecutingLoop && activeOwnerClientID == clientID {
            await stopAndClear(clearHumanPauseLatch: false)
        }
    }

    /// Preempt any running batch and clear human pause latch before starting a fresh user-initiated turn.
    public func resetForNewUserCommand() async {
        if isExecutingLoop {
            await stopAndClear(clearHumanPauseLatch: true)
        } else {
            HardwareGuard.shared.clearFlags()
        }
        state.queue.removeAll()
        state.heldId = nil
        state.status = .idle
        lastBatchStatus = .idle
    }

    public func executeUndo(ownerClientID: String? = nil, modeOverride: ExecutionMode? = nil) async -> String {
        let cfg = await MainActor.run { RuntimeState.shared.config }
        let mode = modeOverride ?? cfg.executionMode
        if mode == .guide {
            return "Guide mode is read-only: undo is blocked."
        }
        if mode == .dryRun {
            let preview = await MainActor.run { ActionJournal.shared.peekPlannedRewind() }
            if preview.isEmpty {
                return "Dry-run undo: nothing recent to undo."
            }
            return "Dry-run undo preview (no OS changes): " + preview.joined(separator: ", ")
        }
        if HardwareGuard.shared.isHumanPauseLatched {
            return "Undo paused after human stop or takeover (\(HardwareGuard.shared.humanPauseReason)). Resume in Glider first."
        }
        let myStopGen = stopGeneration
        let myHwStopEpoch = HardwareGuard.shared.currentStopEpoch
        let acquired = await acquireExecutionSlot(
            expectedStopGen: myStopGen,
            expectedHwStopEpoch: myHwStopEpoch,
            ownerClientID: ownerClientID
        )
        if !acquired {
            return "Undo cancelled."
        }
        defer { releaseExecutionSlot() }
        return await ActionJournal.shared.rewindLastBatch()
    }

    private func acquireExecutionSlot(
        expectedStopGen: UInt64,
        expectedHwStopEpoch: UInt64,
        ownerClientID: String? = nil
    ) async -> Bool {
        while isExecutingLoop {
            if stopGeneration != expectedStopGen || HardwareGuard.shared.currentStopEpoch != expectedHwStopEpoch { return false }
            let granted = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                if stopGeneration != expectedStopGen || HardwareGuard.shared.currentStopEpoch != expectedHwStopEpoch {
                    cont.resume(returning: false)
                } else {
                    loopWaiters.append((stopGen: expectedStopGen, clientID: ownerClientID, cont: cont))
                }
            }
            if !granted || stopGeneration != expectedStopGen || HardwareGuard.shared.currentStopEpoch != expectedHwStopEpoch { return false }
        }
        if stopGeneration != expectedStopGen || HardwareGuard.shared.currentStopEpoch != expectedHwStopEpoch { return false }
        isExecutingLoop = true
        activeOwnerClientID = ownerClientID
        return true
    }

    private func releaseExecutionSlot() {
        isExecutingLoop = false
        activeOwnerClientID = nil
        while !loopWaiters.isEmpty {
            let next = loopWaiters.removeFirst()
            if next.stopGen == stopGeneration {
                next.cont.resume(returning: true)
                return
            } else {
                next.cont.resume(returning: false)
            }
        }
    }

    private func resolveCatalog(for step: BatchAction) -> (snapshotId: String, generation: UInt64, elements: [ElementRecord])? {
        if let requestedSid = step.snapshotId, !requestedSid.isEmpty {
            guard let stored = snapshotsById[requestedSid] else { return nil }
            return (stored.snapshotId, stored.generation, stored.elements)
        }
        return (latestSnapshotId, latestCatalogGeneration, latestCatalog)
    }

    public func execute(
        actions: [BatchAction],
        remove: [String] = [],
        stop: Bool = false,
        interactiveGUI: Bool = false,
        ownerClientID: String? = nil,
        modeOverride: ExecutionMode? = nil
    ) async -> BatchResult {
        let batchStart = Date()

        if stop {
            await stopAndClear(clearHumanPauseLatch: false)
            if !actions.isEmpty {
                return BatchResult(
                    status: .stopped,
                    executed: [],
                    queuedIds: [],
                    heldId: nil,
                    holdReason: "Stopped active queue. Submit new actions in a separate call after stop=true.",
                    userTookControl: HardwareGuard.shared.isHumanPauseLatched,
                    elapsedMs: Int(Date().timeIntervalSince(batchStart) * 1000)
                )
            }
            return BatchResult(
                status: .stopped,
                executed: [],
                queuedIds: [],
                userTookControl: HardwareGuard.shared.isHumanPauseLatched,
                elapsedMs: 0
            )
        }

        if HardwareGuard.shared.isHumanPauseLatched && !actions.isEmpty {
            lastBatchStatus = .userTookControl
            return BatchResult(
                status: .userTookControl,
                executed: [],
                queuedIds: state.queue.map(\.id),
                heldId: state.heldId,
                holdReason: "Paused after human stop or takeover (\(HardwareGuard.shared.humanPauseReason)). Ask the user to resume in Glider or issue a new command.",
                userTookControl: true,
                elapsedMs: 0
            )
        }

        let myStopGen = stopGeneration
        let myHwStopEpoch = HardwareGuard.shared.currentStopEpoch
        let acquired = await acquireExecutionSlot(
            expectedStopGen: myStopGen,
            expectedHwStopEpoch: myHwStopEpoch,
            ownerClientID: ownerClientID
        )
        if !acquired {
            return BatchResult(status: .stopped, executed: [], queuedIds: [], elapsedMs: 0)
        }
        defer { releaseExecutionSlot() }

        state.applyEdit(actions: actions, remove: remove, stop: stop)

        if state.queue.isEmpty {
            let finalStatus: BatchStatus = stop ? .stopped : .idle
            lastBatchStatus = finalStatus
            return BatchResult(status: finalStatus, executed: [], queuedIds: [], elapsedMs: 0)
        }

        if let hid = state.heldId {
            let heldStatus: BatchStatus = (state.status == .userTookControl) ? .userTookControl : .held
            lastBatchStatus = heldStatus
            return BatchResult(
                status: heldStatus,
                executed: [],
                queuedIds: state.queue.map(\.id),
                heldId: hid,
                holdReason: "Batch is held at '\(hid)'. Rewrite or remove '\(hid)' (or pass stop=true) to resume.",
                userTookControl: heldStatus == .userTookControl,
                elapsedMs: 0
            )
        }

        executionGeneration &+= 1
        let myGen = executionGeneration

        let cfg = await MainActor.run { RuntimeState.shared.config }
        let effectiveMode = modeOverride ?? cfg.executionMode
        HardwareGuard.shared.setExecutionMode(effectiveMode)
        HardwareGuard.shared.setPointerTolerance(cfg.pointerTolerance)
        let excludedApps = cfg.excludedAppSet
        let frontBefore = NSWorkspace.shared.frontmostApplication
        let initialCount = state.queue.count
        await MainActor.run {
            ActionJournal.shared.beginBatch(
                label: "batch(\(initialCount))",
                priorBundleID: frontBefore?.bundleIdentifier,
                priorAppName: frontBefore?.localizedName
            )
            RuntimeState.shared.phase = .acting
            RuntimeState.shared.totalSteps = initialCount
            RuntimeState.shared.stepIndex = 0
        }

        // Start HardwareGuard in both GUI and headless --mcp processes before acting.
        HardwareGuard.shared.ensureStarted()
        let hwToken = HardwareGuard.shared.beginAgentActing()
        await ScreenStream.shared.pushHighFPS()
        defer {
            HardwareGuard.shared.endAgentActing(token: hwToken)
            activeStepTask = nil
            Task { await ScreenStream.shared.popHighFPS() }
        }

        var reports: [StepReport] = []
        var completedCount = 0
        let totalPlanned = state.queue.count

        while !state.queue.isEmpty {
            if HardwareGuard.shared.isTakeoverTriggered && stopGeneration == myStopGen && !HardwareGuard.shared.isStopTriggered {
                InputDriver.shared.releaseAllModifiersAndButtons()
                let heldStepId = state.queue.first?.id
                state.heldId = heldStepId
                state.status = .userTookControl
                lastBatchStatus = .userTookControl
                await MainActor.run {
                    _ = ActionJournal.shared.finishBatch()
                    RuntimeState.shared.markUserTookControl(reason: "You took control")
                }
                let elapsed = Int(Date().timeIntervalSince(batchStart) * 1000)
                lastExecutedReports = reports
                return BatchResult(
                    status: .userTookControl,
                    executed: reports,
                    queuedIds: state.queue.map(\.id),
                    heldId: heldStepId,
                    holdReason: "User took control of mouse or keyboard",
                    userTookControl: true,
                    elapsedMs: elapsed
                )
            }

            if stopGeneration != myStopGen || executionGeneration != myGen || HardwareGuard.shared.currentStopEpoch != myHwStopEpoch || HardwareGuard.shared.isStopTriggered {
                InputDriver.shared.releaseAllModifiersAndButtons()
                if executionGeneration == myGen {
                    state.queue.removeAll()
                    state.heldId = nil
                    state.status = .stopped
                    lastBatchStatus = .stopped
                }
                await MainActor.run {
                    _ = ActionJournal.shared.finishBatch()
                    RuntimeState.shared.phase = RuntimeState.shared.isMicListening ? .listening : .idle
                    RuntimeState.shared.statusText = "Stopped"
                    RuntimeState.shared.hideOverlayCursor(immediate: true)
                }
                let elapsed = Int(Date().timeIntervalSince(batchStart) * 1000)
                lastExecutedReports = reports
                return BatchResult(status: .stopped, executed: reports, queuedIds: [], elapsedMs: elapsed)
            }

            let step = state.queue[0]
            completedCount += 1
            let stepLabel = Self.describe(step, redactSecrets: cfg.privacyShieldEnabled)
            let remainingCount = state.queue.count
            await MainActor.run {
                RuntimeState.shared.stepIndex = completedCount
                RuntimeState.shared.totalSteps = max(totalPlanned, completedCount + remainingCount - 1)
                RuntimeState.shared.currentStepLabel = stepLabel
                RuntimeState.shared.statusText = "\(completedCount)/\(RuntimeState.shared.totalSteps) \(stepLabel)"
                RuntimeState.shared.appendOrUpdateTimelineStep(id: step.id, label: stepLabel, status: .running)
                RuntimeState.shared.log("Step \(step.id): \(stepLabel)")
            }

            // Re-check takeover and stop after MainActor suspension before launching the step task.
            if HardwareGuard.shared.isTakeoverTriggered && stopGeneration == myStopGen && !HardwareGuard.shared.isStopTriggered {
                InputDriver.shared.releaseAllModifiersAndButtons()
                state.heldId = step.id
                state.status = .userTookControl
                lastBatchStatus = .userTookControl
                await MainActor.run {
                    _ = ActionJournal.shared.finishBatch()
                    RuntimeState.shared.markUserTookControl(reason: "You took control")
                }
                let elapsed = Int(Date().timeIntervalSince(batchStart) * 1000)
                lastExecutedReports = reports
                return BatchResult(
                    status: .userTookControl,
                    executed: reports,
                    queuedIds: state.queue.map(\.id),
                    heldId: step.id,
                    holdReason: "User took control of mouse or keyboard",
                    userTookControl: true,
                    elapsedMs: elapsed
                )
            }
            if stopGeneration != myStopGen || executionGeneration != myGen || HardwareGuard.shared.currentStopEpoch != myHwStopEpoch || HardwareGuard.shared.isStopTriggered {
                await MainActor.run {
                    _ = ActionJournal.shared.finishBatch()
                    RuntimeState.shared.phase = RuntimeState.shared.isMicListening ? .listening : .idle
                    RuntimeState.shared.statusText = "Stopped"
                    RuntimeState.shared.hideOverlayCursor(immediate: true)
                }
                let elapsed = Int(Date().timeIntervalSince(batchStart) * 1000)
                lastExecutedReports = reports
                return BatchResult(status: .stopped, executed: reports, queuedIds: [], elapsedMs: elapsed)
            }

            // Numbered Set-of-Marks element_id actions must explicitly bind to an observed snapshot_id.
            let hasExplicitSnapshotId = !(step.snapshotId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            if step.elementId != nil && !hasExplicitSnapshotId {
                let report = StepReport(
                    id: step.id,
                    op: step.op,
                    outcome: .failed,
                    detail: "Action with element_id requires snapshot_id from glider_observe to prevent stale target clicks",
                    tier: .none,
                    durationMs: 0
                )
                reports.append(report)
                state.heldId = step.id
                state.status = .held
                lastBatchStatus = .held
                await MainActor.run {
                    _ = ActionJournal.shared.finishBatch()
                    RuntimeState.shared.phase = RuntimeState.shared.isMicListening ? .listening : .idle
                    RuntimeState.shared.statusText = "Held: \(step.id)"
                    RuntimeState.shared.hideOverlayCursor(immediate: false)
                }
                let elapsed = Int(Date().timeIntervalSince(batchStart) * 1000)
                lastExecutedReports = reports
                return BatchResult(status: .held, executed: reports, queuedIds: state.queue.map(\.id), heldId: step.id, holdReason: report.detail, elapsedMs: elapsed)
            }

            let resolvedCatalog = resolveCatalog(for: step)
            if hasExplicitSnapshotId && resolvedCatalog == nil {
                let report = StepReport(
                    id: step.id,
                    op: step.op,
                    outcome: .failed,
                    detail: "Snapshot '\(step.snapshotId ?? "")' expired or unknown; call glider_observe again",
                    tier: .none,
                    durationMs: 0
                )
                reports.append(report)
                state.heldId = step.id
                state.status = .held
                lastBatchStatus = .held
                await MainActor.run {
                    _ = ActionJournal.shared.finishBatch()
                    RuntimeState.shared.phase = RuntimeState.shared.isMicListening ? .listening : .idle
                    RuntimeState.shared.statusText = "Held: \(step.id)"
                    RuntimeState.shared.hideOverlayCursor(immediate: false)
                }
                let elapsed = Int(Date().timeIntervalSince(batchStart) * 1000)
                lastExecutedReports = reports
                return BatchResult(status: .held, executed: reports, queuedIds: state.queue.map(\.id), heldId: step.id, holdReason: report.detail, elapsedMs: elapsed)
            }

            let catalogSid = resolvedCatalog?.snapshotId ?? ""
            let catalogGen = resolvedCatalog?.generation ?? 0
            let catalogItems = resolvedCatalog?.elements ?? []

            let stepTask = Task {
                await Self.runSingleStep(
                    step,
                    catalog: catalogItems,
                    snapshotId: catalogSid,
                    catalogGeneration: catalogGen,
                    config: cfg,
                    executionMode: effectiveMode,
                    excludedApps: excludedApps,
                    interactiveGUI: interactiveGUI
                )
            }
            activeStepTask = stepTask
            let outcome = await stepTask.value
            activeStepTask = nil

            // Only treat post-step epoch mismatch as `.stopped` when explicit stop (not human takeover) fired.
            if stopGeneration != myStopGen
                || executionGeneration != myGen
                || HardwareGuard.shared.isStopTriggered
                || (HardwareGuard.shared.currentStopEpoch != myHwStopEpoch && !HardwareGuard.shared.isTakeoverTriggered) {
                await MainActor.run {
                    _ = ActionJournal.shared.finishBatch()
                    RuntimeState.shared.phase = RuntimeState.shared.isMicListening ? .listening : .idle
                    RuntimeState.shared.statusText = "Stopped"
                    RuntimeState.shared.hideOverlayCursor(immediate: true)
                }
                let elapsed = Int(Date().timeIntervalSince(batchStart) * 1000)
                lastExecutedReports = reports
                return BatchResult(status: .stopped, executed: reports, queuedIds: state.queue.map(\.id), elapsedMs: elapsed)
            }
            if HardwareGuard.shared.isTakeoverTriggered && outcome.report.outcome != .cancelledByUser {
                InputDriver.shared.releaseAllModifiersAndButtons()
                state.heldId = step.id
                state.status = .userTookControl
                lastBatchStatus = .userTookControl
                await MainActor.run {
                    _ = ActionJournal.shared.finishBatch()
                    RuntimeState.shared.markUserTookControl(reason: "You took control")
                }
                let elapsed = Int(Date().timeIntervalSince(batchStart) * 1000)
                lastExecutedReports = reports
                return BatchResult(
                    status: .userTookControl,
                    executed: reports,
                    queuedIds: state.queue.map(\.id),
                    heldId: step.id,
                    holdReason: "User took control of mouse or keyboard",
                    userTookControl: true,
                    elapsedMs: elapsed
                )
            }

            reports.append(outcome.report)

            switch outcome.report.outcome {
            case .succeeded, .skipped, .dryRunPlanned:
                await MainActor.run {
                    RuntimeState.shared.appendOrUpdateTimelineStep(
                        id: step.id,
                        label: stepLabel,
                        status: .done,
                        durationMs: outcome.report.durationMs
                    )
                }
                if state.queue.first?.id == step.id {
                    state.queue.removeFirst()
                }
                if !state.queue.isEmpty {
                    do {
                        try await Task.sleep(nanoseconds: 35_000_000)
                    } catch {
                        // Cancelled by stop; next loop iteration exits cleanly.
                    }
                }

            case .heldForConfirmation:
                state.heldId = step.id
                state.status = .held
                lastBatchStatus = .held
                await MainActor.run {
                    _ = ActionJournal.shared.finishBatch()
                    RuntimeState.shared.appendOrUpdateTimelineStep(id: step.id, label: stepLabel, status: .pending)
                    RuntimeState.shared.phase = .confirming
                    RuntimeState.shared.statusText = outcome.report.detail
                }
                let elapsed = Int(Date().timeIntervalSince(batchStart) * 1000)
                lastExecutedReports = reports
                return BatchResult(
                    status: .held,
                    executed: reports,
                    queuedIds: state.queue.map(\.id),
                    heldId: step.id,
                    holdReason: outcome.report.detail,
                    approvalToken: outcome.approvalToken,
                    elapsedMs: elapsed
                )

            case .failed:
                state.heldId = step.id
                state.status = .held
                lastBatchStatus = .held
                let failureDetail = outcome.report.detail
                await MainActor.run {
                    _ = ActionJournal.shared.finishBatch()
                    RuntimeState.shared.appendOrUpdateTimelineStep(
                        id: step.id,
                        label: stepLabel,
                        status: .failed,
                        durationMs: outcome.report.durationMs
                    )
                    RuntimeState.shared.finishStepTimeline()
                    RuntimeState.shared.phase = RuntimeState.shared.isMicListening ? .listening : .idle
                    RuntimeState.shared.statusText = "Held: \(step.id)"
                    RuntimeState.shared.hideOverlayCursor(immediate: false)
                    if interactiveGUI, let blocker = Self.blockerCard(forFailure: failureDetail, failedPrompt: RuntimeState.shared.lastUserPrompt) {
                        RuntimeState.shared.showBlocker(blocker)
                    }
                }
                let elapsed = Int(Date().timeIntervalSince(batchStart) * 1000)
                lastExecutedReports = reports
                return BatchResult(
                    status: .held,
                    executed: reports,
                    queuedIds: state.queue.map(\.id),
                    heldId: step.id,
                    holdReason: outcome.report.detail,
                    elapsedMs: elapsed
                )

            case .cancelledByUser:
                InputDriver.shared.releaseAllModifiersAndButtons()
                state.heldId = step.id
                state.status = .userTookControl
                lastBatchStatus = .userTookControl
                let cancelDetail = outcome.report.detail
                await MainActor.run {
                    _ = ActionJournal.shared.finishBatch()
                    RuntimeState.shared.appendOrUpdateTimelineStep(
                        id: step.id,
                        label: stepLabel,
                        status: .failed,
                        durationMs: outcome.report.durationMs
                    )
                    RuntimeState.shared.finishStepTimeline()
                    RuntimeState.shared.markUserTookControl(reason: "Cancelled by user")
                    if interactiveGUI && cancelDetail.localizedCaseInsensitiveContains("declined") {
                        RuntimeState.shared.showBlocker(BlockerCardState(
                            title: "Action Declined",
                            reason: cancelDetail,
                            actions: [.switchToGuide, .retry, .cancel],
                            failedPrompt: RuntimeState.shared.lastUserPrompt
                        ))
                    }
                }
                let elapsed = Int(Date().timeIntervalSince(batchStart) * 1000)
                lastExecutedReports = reports
                return BatchResult(
                    status: .userTookControl,
                    executed: reports,
                    queuedIds: state.queue.map(\.id),
                    heldId: step.id,
                    holdReason: outcome.report.detail,
                    userTookControl: true,
                    elapsedMs: elapsed
                )
            }
        }

        // Re-check stop/takeover after exiting the queue loop (e.g. if stop arrived during the final inter-step sleep).
        if HardwareGuard.shared.isTakeoverTriggered {
            state.status = .userTookControl
            lastBatchStatus = .userTookControl
            await MainActor.run {
                _ = ActionJournal.shared.finishBatch()
                RuntimeState.shared.markUserTookControl(reason: "You took control")
            }
            let elapsed = Int(Date().timeIntervalSince(batchStart) * 1000)
            lastExecutedReports = reports
            return BatchResult(status: .userTookControl, executed: reports, queuedIds: state.queue.map(\.id), userTookControl: true, elapsedMs: elapsed)
        }
        if stopGeneration != myStopGen || executionGeneration != myGen || HardwareGuard.shared.currentStopEpoch != myHwStopEpoch || HardwareGuard.shared.isStopTriggered {
            state.status = .stopped
            lastBatchStatus = .stopped
            await MainActor.run {
                _ = ActionJournal.shared.finishBatch()
                RuntimeState.shared.phase = RuntimeState.shared.isMicListening ? .listening : .idle
                RuntimeState.shared.statusText = "Stopped"
                RuntimeState.shared.hideOverlayCursor(immediate: true)
            }
            let elapsed = Int(Date().timeIntervalSince(batchStart) * 1000)
            lastExecutedReports = reports
            return BatchResult(status: .stopped, executed: reports, queuedIds: state.queue.map(\.id), elapsedMs: elapsed)
        }

        state.heldId = nil
        state.status = .completed
        lastBatchStatus = .completed
        await MainActor.run {
            _ = ActionJournal.shared.finishBatch()
            RuntimeState.shared.finishStepTimeline()
            RuntimeState.shared.phase = RuntimeState.shared.isMicListening ? .listening : .idle
            RuntimeState.shared.statusText = RuntimeState.shared.isMicListening ? "Listening..." : "Done"
            RuntimeState.shared.currentStepLabel = ""
            RuntimeState.shared.hideOverlayCursor(immediate: false)
        }
        let elapsed = Int(Date().timeIntervalSince(batchStart) * 1000)
        lastExecutedReports = reports
        return BatchResult(status: .completed, executed: reports, queuedIds: [], elapsedMs: elapsed)
    }

    private static func isStepAborted() -> Bool {
        Task.isCancelled || HardwareGuard.shared.isStopTriggered || HardwareGuard.shared.isTakeoverTriggered
    }

    private static func hitOrWindowOwner(at point: CGPoint) -> AXHitInfo? {
        AccessibilityTree.shared.hitTest(at: point) ?? AccessibilityTree.shared.windowOwnerAtPoint(point)
    }

    private static func runSingleStep(
        _ step: BatchAction,
        catalog: [ElementRecord],
        snapshotId: String,
        catalogGeneration: UInt64,
        config: GliderConfig,
        executionMode: ExecutionMode,
        excludedApps: Set<String>,
        interactiveGUI: Bool
    ) async -> (report: StepReport, approvalToken: String?) {
        let started = Date()
        let ms: () -> Int = { Int(Date().timeIntervalSince(started) * 1000) }
        let bg = (executionMode == .background) || (step.background ?? config.backgroundModeDefault)

        // Guide mode strictly refuses every input or mutating action.
        if executionMode == .guide && step.op.isMutatingOrInputAction {
            return (
                StepReport(
                    id: step.id,
                    op: step.op,
                    outcome: .failed,
                    detail: "Guide mode is read-only and never clicks or types (blocked \(step.op.rawValue)). Use point, highlight, circle, arrow, or say instead.",
                    durationMs: ms()
                ),
                nil
            )
        }

        // Drive mode requires explicit opt-in (`allowDriveMode`) when posting physical pointer/keyboard control.
        if executionMode == .drive && !config.allowDriveMode && step.op.isMutatingOrInputAction {
            return (
                StepReport(
                    id: step.id,
                    op: step.op,
                    outcome: .failed,
                    detail: "Drive mode is off by default. Enable 'Allow Drive mode' in Glider Settings or switch to Background / Dry-run.",
                    durationMs: ms()
                ),
                nil
            )
        }

        // Dry-run mode previews target overlays and posts ZERO OS clicks, keys, or app launches.
        if executionMode == .dryRun && step.op.isMutatingOrInputAction {
            let previewPt: CGPoint = {
                if let x = step.x, let y = step.y, x.isFinite, y.isFinite { return CGPoint(x: x, y: y) }
                if let eid = step.elementId, let rec = catalog.first(where: { $0.index == eid }) { return rec.frame.center }
                return InputDriver.shared.currentMouseLocation()
            }()
            let desc = Self.describe(step, redactSecrets: config.privacyShieldEnabled)
            let ann = OverlayAnnotation(
                kind: .box,
                rect: RectBox(x: previewPt.x - 44, y: previewPt.y - 18, w: 88, h: 36),
                label: "DRY-RUN: \(desc)",
                colorHex: "#F59E0B",
                ttlSeconds: 5.0
            )
            await MainActor.run { RuntimeState.shared.setAnnotations([ann], append: true) }
            return (
                StepReport(
                    id: step.id,
                    op: step.op,
                    outcome: .dryRunPlanned,
                    detail: "Dry-run planned: \(desc)",
                    tier: .system,
                    resolvedPoint: PointBox(previewPt),
                    durationMs: ms()
                ),
                nil
            )
        }

        // Require live hardware takeover event tap before injecting synthetic CGEvent input.
        let hardwareInputOps: Set<ActionOp> = [
            .click, .doubleClick, .rightClick, .hover, .drag,
            .type, .key, .holdKey, .releaseKey, .holdMouse, .releaseMouse, .scroll
        ]
        if hardwareInputOps.contains(step.op) {
            HardwareGuard.shared.ensureStarted()
            if !HardwareGuard.shared.isTapActive {
                return (
                    StepReport(id: step.id, op: step.op, outcome: .failed, detail: "HardwareGuard event tap is inactive; grant Accessibility permission so physical takeover works", durationMs: ms()),
                    nil
                )
            }
        }

        if isStepAborted() {
            return (interruptedReport(step: step, tier: .none, point: nil, durationMs: ms()), nil)
        }

        let needsPointerTarget: Set<ActionOp> = [.click, .doubleClick, .rightClick, .hover]
        var resolved: ResolvedTarget?
        if needsPointerTarget.contains(step.op) {
            resolved = await ElementResolver.resolve(
                action: step,
                catalog: catalog,
                snapshotId: snapshotId.isEmpty ? nil : snapshotId,
                catalogGeneration: catalogGeneration,
                excludedApps: excludedApps,
                privacyShieldEnabled: config.privacyShieldEnabled,
                vlaEndpoint: config.vlaEndpointURL,
                privateAppBundleID: config.isPrivateModeActive ? config.privateAppBundleID : nil,
                privateAppName: config.privateAppName,
                requirePrivateApp: config.isPrivateModeActive
            )
            if resolved == nil {
                return (
                    StepReport(id: step.id, op: step.op, outcome: .failed, detail: "Could not locate target '\(step.target ?? step.elementId.map { "#\($0)" } ?? "point")' via AX or OCR", tier: .none, durationMs: ms()),
                    nil
                )
            }
        }

        let front = NSWorkspace.shared.frontmostApplication
        var hitInfo: AXHitInfo? = resolved.flatMap { hitOrWindowOwner(at: $0.point) }
        var dragStartHit: AXHitInfo? = nil
        var targetPointForDisplay: CGPoint? = resolved?.point

        if step.op == .drag {
            guard let sx = step.x, let sy = step.y, let tx = step.toX, let ty = step.toY,
                  sx.isFinite, sy.isFinite, tx.isFinite, ty.isFinite else {
                return (StepReport(id: step.id, op: step.op, outcome: .failed, detail: "drag requires finite x, y, to_x, to_y", durationMs: ms()), nil)
            }
            let startHit = hitOrWindowOwner(at: CGPoint(x: sx, y: sy))
            let endHit = hitOrWindowOwner(at: CGPoint(x: tx, y: ty))
            guard let sh = startHit, let eh = endHit else {
                return (StepReport(id: step.id, op: step.op, outcome: .failed, detail: "Blocked drag: could not verify target window at both endpoints", durationMs: ms()), nil)
            }
            dragStartHit = sh
            targetPointForDisplay = CGPoint(x: tx, y: ty)
            // Fail closed if EITHER endpoint belongs to an excluded or protected app.
            if PrivacyShield.isProtectedSystemOrSelf(bundleID: sh.bundleID)
                || PrivacyShield.isAppExcluded(appName: sh.appName, bundleID: sh.bundleID, userExcluded: excludedApps) {
                hitInfo = sh
            } else if PrivacyShield.isProtectedSystemOrSelf(bundleID: eh.bundleID)
                || PrivacyShield.isAppExcluded(appName: eh.appName, bundleID: eh.bundleID, userExcluded: excludedApps) {
                hitInfo = eh
            } else {
                hitInfo = eh
            }
        } else if step.op == .scroll {
            let scrollPt = (step.x != nil && step.y != nil && step.x!.isFinite && step.y!.isFinite)
                ? CGPoint(x: step.x!, y: step.y!)
                : InputDriver.shared.currentMouseLocation()
            targetPointForDisplay = scrollPt
            guard let scrollHit = hitOrWindowOwner(at: scrollPt) else {
                return (StepReport(id: step.id, op: step.op, outcome: .failed, detail: "Blocked scroll: could not verify window under pointer", durationMs: ms()), nil)
            }
            hitInfo = scrollHit
        } else if step.op == .axSetValue, let eid = step.elementId {
            let sid = step.snapshotId ?? (snapshotId.isEmpty ? nil : snapshotId)
            guard let elInfo = AccessibilityTree.shared.elementTargetInfo(
                index: eid,
                snapshotId: sid,
                expectedGeneration: catalogGeneration != 0 ? catalogGeneration : nil
            ) else {
                return (
                    StepReport(id: step.id, op: step.op, outcome: .failed, detail: "AX element #\(eid) is stale or not found", tier: .ax, durationMs: ms()),
                    nil
                )
            }
            hitInfo = elInfo
            if let f = elInfo.frame { targetPointForDisplay = CGPoint(x: f.midX, y: f.midY) }
        } else if needsPointerTarget.contains(step.op), let res = resolved {
            guard let actualHit = hitInfo else {
                return (StepReport(id: step.id, op: step.op, outcome: .failed, detail: "Blocked pointer action: could not identify window at (\(Int(res.point.x)),\(Int(res.point.y)))", durationMs: ms()), nil)
            }
            // Enforce observation-time target owner PID and live AX element identity before SafetyGate or click dispatch.
            if let expectedPid = res.ownerPid, expectedPid > 0, actualHit.pid != expectedPid {
                return (
                    StepReport(
                        id: step.id,
                        op: step.op,
                        outcome: .failed,
                        detail: "Target window changed since observation: expected PID \(expectedPid), found \(actualHit.appName.isEmpty ? "PID \(actualHit.pid)" : actualHit.appName). Call glider_observe again.",
                        tier: res.tier,
                        resolvedPoint: PointBox(res.point),
                        durationMs: ms()
                    ),
                    nil
                )
            }
            if !bg, let axIdx = res.axIndex,
               !AccessibilityTree.shared.verifyElementAtPoint(
                   index: axIdx,
                   snapshotId: res.snapshotId,
                   expectedGeneration: res.snapshotGeneration,
                   point: res.point
               ) {
                return (
                    StepReport(
                        id: step.id,
                        op: step.op,
                        outcome: .failed,
                        detail: "AX element #\(axIdx) moved or is occluded at (\(Int(res.point.x)),\(Int(res.point.y))). Call glider_observe again.",
                        tier: res.tier,
                        resolvedPoint: PointBox(res.point),
                        durationMs: ms()
                    ),
                    nil
                )
            }
        }

        // Default verification display to target point or cursor; compute localized baseline hash when nearPoint is known.
        if targetPointForDisplay == nil {
            targetPointForDisplay = InputDriver.shared.currentMouseLocation()
        }
        let targetDisplay = ScreenStream.shared.displayID(containing: targetPointForDisplay)
        var baselineHash: UInt64 = 0
        if step.expectChange == true || step.op == .waitChange {
            if let snapFrame = try? await ScreenStream.shared.captureLatest(
                excludedApps: excludedApps,
                nearPoint: targetPointForDisplay,
                maxAgeSeconds: 0.15
            ) {
                baselineHash = FrameDiff.dHash(snapFrame.image, logicalBounds: snapFrame.logicalBounds, focusPoint: targetPointForDisplay)
            } else {
                baselineHash = ScreenStream.shared.currentHash(forDisplay: targetDisplay)
            }
        }

        let frontPid = front?.processIdentifier ?? 0
        let frontBundle = front?.bundleIdentifier ?? ""
        var effectiveTargetAppName = hitInfo?.appName ?? ""
        var effectiveTargetBundleID = hitInfo?.bundleID ?? ""
        var targetPid = hitInfo?.pid ?? frontPid
        if step.op == .focusWindow, let wid = step.windowId {
            let wins = ScreenStream.shared.listWindows(excludedApps: [])
            if let win = wins.first(where: { $0.windowId == wid }) {
                targetPid = win.pid
                let ownerApp = NSRunningApplication(processIdentifier: win.pid)
                effectiveTargetAppName = ownerApp?.localizedName ?? win.appName
                effectiveTargetBundleID = ownerApp?.bundleIdentifier ?? win.bundleId
            } else {
                effectiveTargetAppName = ""
                effectiveTargetBundleID = ""
                targetPid = 0
            }
        }
        let isPointerAction = needsPointerTarget.contains(step.op) || step.op == .drag || step.op == .scroll
        let focusSig: (windowTitle: String, elementRole: String, elementLabel: String) = isPointerAction
            ? (windowTitle: "", elementRole: "", elementLabel: "")
            : AccessibilityTree.shared.focusedTargetSignature(pid: targetPid)
        let targetWindowTitle = isPointerAction
            ? (hitInfo?.windowTitle ?? "")
            : (!focusSig.windowTitle.isEmpty ? focusSig.windowTitle : (hitInfo?.windowTitle ?? ""))

        let safetyCtx = SafetyContext(
            frontAppName: front?.localizedName ?? "",
            frontBundleID: frontBundle,
            targetAppName: effectiveTargetAppName,
            targetBundleID: effectiveTargetBundleID,
            targetPid: targetPid,
            targetWindowTitle: targetWindowTitle,
            targetElementLabel: hitInfo?.label.isEmpty == false ? (hitInfo?.label ?? "") : (resolved?.label ?? ""),
            focusedElementRole: focusSig.elementRole,
            focusedElementLabel: focusSig.elementLabel,
            targetRect: hitInfo?.frame.map(RectBox.init) ?? resolved.map { RectBox($0.frame) },
            snapshotId: step.snapshotId ?? snapshotId,
            snapshotGeneration: catalogGeneration,
            effectiveBackground: bg,
            excludedApps: excludedApps,
            secureInputActive: InputDriver.shared.isSecureInputActive() || (hitInfo?.isSecure == true),
            privateModeBundleID: config.isPrivateModeActive ? config.privateAppBundleID : nil
        )
        HardwareGuard.shared.setActingTargetPID(targetPid)

        let targetKey = SafetyGate.canonicalActionDigest(action: step, context: safetyCtx)

        // Unified live target verifier shared across interactive, session-approved, token-approved, and post-glide paths.
        let verifyTargetUnchanged: () -> String? = {
            if InputDriver.shared.isSecureInputActive() && (step.op == .type || step.op == .key || step.op == .axSetValue) {
                return "Secure Event Input became active before dispatch"
            }
            let liveFront = NSWorkspace.shared.frontmostApplication
            let liveFrontPid = liveFront?.processIdentifier ?? 0
            let liveFrontBundle = liveFront?.bundleIdentifier ?? ""
            if step.op == .type || step.op == .key || step.op == .menu {
                guard liveFrontPid == frontPid && liveFrontBundle == frontBundle else {
                    return "Target application changed before dispatch; action cancelled for safety"
                }
                let liveSig = AccessibilityTree.shared.focusedTargetSignature(pid: liveFrontPid)
                if liveSig.windowTitle != focusSig.windowTitle
                    || liveSig.elementRole != focusSig.elementRole
                    || liveSig.elementLabel != focusSig.elementLabel {
                    return "Focused window or field changed before dispatch; action cancelled for safety"
                }
            }
            if let pt = resolved?.point {
                guard let liveHit = hitOrWindowOwner(at: pt),
                      let orig = hitInfo,
                      liveHit.pid == orig.pid,
                      liveHit.bundleID == orig.bundleID,
                      liveHit.windowTitle == orig.windowTitle else {
                    return "Target window changed at (\(Int(pt.x)),\(Int(pt.y))) before dispatch; action cancelled for safety"
                }
                if let expPid = resolved?.ownerPid, expPid > 0, liveHit.pid != expPid {
                    return "Target owner PID changed before dispatch; action cancelled for safety"
                }
                if !bg, let axIdx = resolved?.axIndex,
                   !AccessibilityTree.shared.verifyElementAtPoint(
                       index: axIdx,
                       snapshotId: resolved?.snapshotId,
                       expectedGeneration: resolved?.snapshotGeneration,
                       point: pt
                   ) {
                    return "AX element #\(axIdx) moved or became occluded before click"
                }
            } else if step.op == .drag, let sx = step.x, let sy = step.y, let tx = step.toX, let ty = step.toY {
                guard let liveStart = hitOrWindowOwner(at: CGPoint(x: sx, y: sy)),
                      let liveEnd = hitOrWindowOwner(at: CGPoint(x: tx, y: ty)),
                      let origStart = dragStartHit,
                      let orig = hitInfo,
                      liveStart.pid == origStart.pid,
                      liveStart.bundleID == origStart.bundleID,
                      liveEnd.pid == orig.pid,
                      liveEnd.bundleID == orig.bundleID else {
                    return "Drag endpoints changed before dispatch; action cancelled for safety"
                }
            } else if step.op == .scroll, let spt = targetPointForDisplay {
                guard let liveScroll = hitOrWindowOwner(at: spt),
                      let orig = hitInfo,
                      liveScroll.pid == orig.pid,
                      liveScroll.bundleID == orig.bundleID else {
                    return "Scroll target changed before dispatch; action cancelled for safety"
                }
            }
            return nil
        }

        switch SafetyGate.evaluate(action: step, context: safetyCtx) {
        case .allow:
            break
        case .hardBlock(let risk):
            return (
                StepReport(id: step.id, op: step.op, outcome: .failed, detail: "Blocked by SafetyGate: \(risk.reason)", durationMs: ms()),
                nil
            )
        case .confirm(let risk):
            let confirmEnabled = await MainActor.run { RuntimeState.shared.config.confirmDestructive }
            let mustConfirm = risk.alwaysAsk || confirmEnabled
            if mustConfirm {
                let approvedAlready = await MainActor.run {
                    (!risk.alwaysAsk && SafetyGate.shared.isSessionApproved(risk))
                        || SafetyGate.shared.consumeApprovalToken(step.approvalToken, for: risk, stepId: step.id, targetKey: targetKey)
                }
                if !approvedAlready {
                    if interactiveGUI {
                        let ok = await SafetyGate.shared.requestInteractiveApproval(for: risk, forcePrompt: risk.alwaysAsk)
                        if !ok {
                            return (
                                StepReport(id: step.id, op: step.op, outcome: .cancelledByUser, detail: "User declined: \(risk.summary)", durationMs: ms()),
                                nil
                            )
                        }
                        if isStepAborted() {
                            return (interruptedReport(step: step, tier: resolved?.tier ?? .system, point: resolved?.point, durationMs: ms()), nil)
                        }
                        await MainActor.run {
                            RuntimeState.shared.phase = .acting
                            RuntimeState.shared.statusText = "Approved: \(risk.summary)"
                        }
                    } else {
                        // Never return a self-approvable token to an unverified headless caller.
                        return (
                            StepReport(
                                id: step.id,
                                op: step.op,
                                outcome: .heldForConfirmation,
                                detail: "Confirmation required (\(risk.reason)): \(risk.summary). Open Glider.app GUI so the user can interactively approve this action.",
                                durationMs: ms()
                            ),
                            nil
                        )
                    }
                }
                if let driftFailure = verifyTargetUnchanged() {
                    return (
                        StepReport(id: step.id, op: step.op, outcome: .failed, detail: driftFailure, durationMs: ms()),
                        nil
                    )
                }
            }
        }

        // Final cancellation gate immediately before mutating the desktop.
        if isStepAborted() {
            return (interruptedReport(step: step, tier: resolved?.tier ?? .none, point: resolved?.point, durationMs: ms()), nil)
        }

        let requiresAccessibility: Set<ActionOp> = [
            .click, .doubleClick, .rightClick, .hover, .drag, .type, .key, .scroll, .axSetValue, .tileWindow
        ]
        if requiresAccessibility.contains(step.op) && !AccessibilityTree.shared.isTrusted(prompt: false) {
            return (
                StepReport(
                    id: step.id,
                    op: step.op,
                    outcome: .failed,
                    detail: "Accessibility permission is disabled for Glider. Enable Glider in System Settings > Privacy & Security > Accessibility.",
                    tier: resolved?.tier ?? .none,
                    resolvedPoint: resolved.map { PointBox($0.point) },
                    durationMs: ms()
                ),
                nil
            )
        }

        switch step.op {
        case .click, .doubleClick, .rightClick:
            guard let target = resolved else {
                return (StepReport(id: step.id, op: step.op, outcome: .failed, detail: "Missing resolved target", durationMs: ms()), nil)
            }
            let expectedBundle = hitInfo?.bundleID ?? ""
            let isRight = step.op == .rightClick
            let count = step.op == .doubleClick ? 2 : 1
            let safeActionLabel = config.privacyShieldEnabled ? PrivacyShield.redactText(target.label) : target.label
            let clickAction: AgentCursorAction = isRight
                ? .rightClick(label: safeActionLabel)
                : (count >= 2 ? .doubleClick(label: safeActionLabel) : .click(label: safeActionLabel))
            if bg && !isRight && count == 1 {
                await MainActor.run {
                    RuntimeState.shared.moveOverlayCursor(
                        to: target.point,
                        clicked: false,
                        action: clickAction,
                        isBackgroundGhost: true,
                        targetRect: target.frame
                    )
                }
                if let axIdx = target.axIndex {
                    let res = AccessibilityTree.shared.pressElement(
                        index: axIdx,
                        snapshotId: target.snapshotId,
                        expectedGeneration: target.snapshotGeneration,
                        expectedBundleID: expectedBundle.isEmpty ? nil : expectedBundle,
                        backgroundOnly: true
                    )
                    if res.ok {
                        await MainActor.run {
                            RuntimeState.shared.moveOverlayCursor(
                                to: target.point,
                                clicked: true,
                                allowPostClickGrace: true,
                                action: clickAction,
                                isBackgroundGhost: true,
                                targetRect: target.frame
                            )
                        }
                        let changed = await verifyChangeIfNeeded(step: step, baseline: baselineHash, nearPoint: target.point, excludedApps: excludedApps)
                        if let fail = changed.failureDetail {
                            return (StepReport(id: step.id, op: step.op, outcome: .failed, detail: fail, tier: target.tier, resolvedPoint: PointBox(target.point), durationMs: ms(), screenChanged: false), nil)
                        }
                        return (StepReport(id: step.id, op: step.op, outcome: .succeeded, detail: res.detail, tier: target.tier, resolvedPoint: PointBox(target.point), durationMs: ms(), screenChanged: changed.changed), nil)
                    }
                    if res.targetChanged {
                        return (StepReport(id: step.id, op: step.op, outcome: .failed, detail: res.detail, tier: target.tier, resolvedPoint: PointBox(target.point), durationMs: ms()), nil)
                    }
                }
                if isStepAborted() {
                    return (interruptedReport(step: step, tier: target.tier, point: target.point, durationMs: ms()), nil)
                }
                let bgRes = AccessibilityTree.shared.backgroundPress(at: target.point, expectedBundleID: expectedBundle.isEmpty ? nil : expectedBundle)
                if bgRes.targetChanged {
                    return (StepReport(id: step.id, op: step.op, outcome: .failed, detail: bgRes.detail, tier: target.tier, resolvedPoint: PointBox(target.point), durationMs: ms()), nil)
                }
                if bgRes.ok {
                    await MainActor.run {
                        RuntimeState.shared.moveOverlayCursor(
                            to: target.point,
                            clicked: true,
                            allowPostClickGrace: true,
                            action: clickAction,
                            isBackgroundGhost: true,
                            targetRect: target.frame
                        )
                    }
                } else {
                    if isStepAborted() {
                        return (interruptedReport(step: step, tier: target.tier, point: target.point, durationMs: ms()), nil)
                    }
                    // Verify live window ownership before falling back to a physical click.
                    guard let liveHit = hitOrWindowOwner(at: target.point),
                          let orig = hitInfo,
                          liveHit.pid == orig.pid,
                          liveHit.bundleID == orig.bundleID else {
                        return (StepReport(id: step.id, op: step.op, outcome: .failed, detail: "Target window changed before physical click fallback", tier: target.tier, resolvedPoint: PointBox(target.point), durationMs: ms()), nil)
                    }
                    let ok = InputDriver.shared.clickPreservingCursor(
                        at: target.point,
                        clickCount: 1,
                        rightButton: false,
                        actionLabel: safeActionLabel,
                        targetRect: target.frame,
                        verifyBeforeMouseDown: { verifyTargetUnchanged() == nil }
                    )
                    if !ok {
                        if !isStepAborted(), let drift = verifyTargetUnchanged() {
                            return (StepReport(id: step.id, op: step.op, outcome: .failed, detail: drift, tier: target.tier, resolvedPoint: PointBox(target.point), durationMs: ms()), nil)
                        }
                        return (interruptedReport(step: step, tier: target.tier, point: target.point, durationMs: ms()), nil)
                    }
                }
            } else {
                let ok = InputDriver.shared.click(
                    at: target.point,
                    clickCount: count,
                    rightButton: isRight,
                    speed: config.cursorSpeed,
                    actionLabel: safeActionLabel,
                    isBackgroundGhost: bg,
                    targetRect: target.frame,
                    verifyBeforeMouseDown: { verifyTargetUnchanged() == nil }
                )
                if !ok {
                    if !isStepAborted(), let drift = verifyTargetUnchanged() {
                        return (StepReport(id: step.id, op: step.op, outcome: .failed, detail: drift, tier: target.tier, resolvedPoint: PointBox(target.point), durationMs: ms()), nil)
                    }
                    return (interruptedReport(step: step, tier: target.tier, point: target.point, durationMs: ms()), nil)
                }
            }
            let changed = await verifyChangeIfNeeded(step: step, baseline: baselineHash, nearPoint: target.point, excludedApps: excludedApps)
            if let fail = changed.failureDetail {
                return (StepReport(id: step.id, op: step.op, outcome: .failed, detail: fail, tier: target.tier, resolvedPoint: PointBox(target.point), durationMs: ms(), screenChanged: false), nil)
            }
            let safeTargetLabel = config.privacyShieldEnabled ? PrivacyShield.redactText(target.label) : target.label
            return (StepReport(id: step.id, op: step.op, outcome: .succeeded, detail: "\(step.op.rawValue) '\(safeTargetLabel)' via \(target.tier.rawValue)", tier: target.tier, resolvedPoint: PointBox(target.point), durationMs: ms(), screenChanged: changed.changed), nil)

        case .hover:
            guard let target = resolved else {
                return (StepReport(id: step.id, op: step.op, outcome: .failed, detail: "Missing hover target", durationMs: ms()), nil)
            }
            let ok = InputDriver.shared.glideMouse(to: target.point, speed: config.cursorSpeed)
            if !ok { return (interruptedReport(step: step, tier: target.tier, point: target.point, durationMs: ms()), nil) }
            return (StepReport(id: step.id, op: step.op, outcome: .succeeded, detail: "Hovered (\(Int(target.point.x)),\(Int(target.point.y)))", tier: target.tier, resolvedPoint: PointBox(target.point), durationMs: ms()), nil)

        case .drag:
            guard let sx = step.x, let sy = step.y, let tx = step.toX, let ty = step.toY else {
                return (StepReport(id: step.id, op: step.op, outcome: .failed, detail: "drag requires finite x, y, to_x, to_y", durationMs: ms()), nil)
            }
            let ok = InputDriver.shared.drag(
                from: CGPoint(x: sx, y: sy),
                to: CGPoint(x: tx, y: ty),
                speed: config.cursorSpeed,
                verifyBeforeMouseDown: { verifyTargetUnchanged() == nil }
            )
            if !ok {
                if !isStepAborted(), let drift = verifyTargetUnchanged() {
                    return (StepReport(id: step.id, op: step.op, outcome: .failed, detail: drift, tier: .coord, resolvedPoint: PointBox(x: tx, y: ty), durationMs: ms()), nil)
                }
                return (interruptedReport(step: step, tier: .coord, point: CGPoint(x: tx, y: ty), durationMs: ms()), nil)
            }
            return (StepReport(id: step.id, op: step.op, outcome: .succeeded, detail: "Dragged (\(Int(sx)),\(Int(sy))) -> (\(Int(tx)),\(Int(ty)))", tier: .coord, resolvedPoint: PointBox(x: tx, y: ty), durationMs: ms()), nil)

        case .type:
            guard let text = step.text, !text.isEmpty else {
                return (StepReport(id: step.id, op: step.op, outcome: .failed, detail: "type requires non-empty text", durationMs: ms()), nil)
            }
            if let drift = verifyTargetUnchanged() {
                return (StepReport(id: step.id, op: step.op, outcome: .failed, detail: drift, durationMs: ms()), nil)
            }
            let preValueSnap = AccessibilityTree.shared.focusedElementValueSnapshot(pid: targetPid)
            let didClearFirst = (step.clearFirst == true)
            if didClearFirst {
                guard AccessibilityTree.shared.isFocusedElementEditableText(pid: targetPid) else {
                    return (
                        StepReport(
                            id: step.id,
                            op: step.op,
                            outcome: .failed,
                            detail: "Refused clear_first: focused control is not a verified editable text field (role='\(preValueSnap.role)'). Click the text field first.",
                            durationMs: ms()
                        ),
                        nil
                    )
                }
                let preFocusEl = AccessibilityTree.shared.focusedElementToken(pid: targetPid)
                guard InputDriver.shared.pressHotkey(["cmd", "a"]) else {
                    return (interruptedReport(step: step, tier: .system, point: nil, durationMs: ms()), nil)
                }
                usleep(25_000)
                // Verify Cmd+A selected the exact focused field before Delete whenever background mode or clear_first runs.
                let selCheck = AccessibilityTree.shared.verifySelectionCoversWholeField(pid: targetPid, expectedElement: preFocusEl)
                switch selCheck {
                case .emptyField:
                    break
                case .coversWholeField:
                    guard InputDriver.shared.pressHotkey(["delete"]) else {
                        return (interruptedReport(step: step, tier: .system, point: nil, durationMs: ms()), nil)
                    }
                    usleep(20_000)
                case .failed(let reason):
                    if executionMode == .background || bg {
                        return (
                            StepReport(
                                id: step.id,
                                op: step.op,
                                outcome: .failed,
                                detail: "Refused Delete after Cmd+A: \(reason)",
                                durationMs: ms()
                            ),
                            nil
                        )
                    }
                    guard InputDriver.shared.pressHotkey(["delete"]) else {
                        return (interruptedReport(step: step, tier: .system, point: nil, durationMs: ms()), nil)
                    }
                    usleep(20_000)
                }
            }
            await MainActor.run {
                let anchor = targetPointForDisplay ?? InputDriver.shared.currentMouseLocation()
                RuntimeState.shared.moveOverlayCursor(
                    to: anchor,
                    clicked: false,
                    action: .type,
                    isBackgroundGhost: bg
                )
            }
            let ok = InputDriver.shared.typeText(text)
            if !ok {
                return (interruptedReport(step: step, tier: .system, point: nil, durationMs: ms()), nil)
            }
            if SafetyGate.isTerminalContext(appName: safetyCtx.frontAppName, bundleID: frontBundle, context: safetyCtx) {
                SafetyGate.recordTypedTerminalText(
                    bundleID: frontBundle,
                    pid: targetPid,
                    windowTitle: targetWindowTitle,
                    text: text,
                    clearFirst: didClearFirst
                )
            }
            usleep(20_000)
            let postValueSnap = AccessibilityTree.shared.focusedElementValueSnapshot(pid: targetPid)
            let bid = front?.bundleIdentifier
            let typedWinTitle = targetWindowTitle.isEmpty ? nil : targetWindowTitle
            await MainActor.run {
                ActionJournal.shared.record(.typedText(
                    charCount: text.count,
                    bundleID: bid,
                    windowTitle: typedWinTitle,
                    previousValue: preValueSnap.value,
                    expectedPostValue: postValueSnap.value,
                    usedClearFirst: didClearFirst
                ))
            }
            return (StepReport(id: step.id, op: step.op, outcome: .succeeded, detail: "Typed \(text.count) chars", tier: .system, durationMs: ms()), nil)

        case .key:
            guard let keys = step.keys, !keys.isEmpty else {
                return (StepReport(id: step.id, op: step.op, outcome: .failed, detail: "key requires non-empty keys array", durationMs: ms()), nil)
            }
            if let drift = verifyTargetUnchanged() {
                return (StepReport(id: step.id, op: step.op, outcome: .failed, detail: drift, durationMs: ms()), nil)
            }
            await MainActor.run {
                let anchor = targetPointForDisplay ?? InputDriver.shared.currentMouseLocation()
                RuntimeState.shared.moveOverlayCursor(
                    to: anchor,
                    clicked: false,
                    action: .key(shortcut: keys.joined(separator: "+")),
                    isBackgroundGhost: bg
                )
            }
            let ok = InputDriver.shared.pressHotkey(keys)
            if ok, let parsed = InputDriver.canonicalizeHotkey(keys), parsed.keyCode == 36 {
                SafetyGate.clearTypedTerminalBuffer(bundleID: frontBundle, pid: targetPid, windowTitle: targetWindowTitle)
            }
            if !ok && isStepAborted() {
                return (interruptedReport(step: step, tier: .system, point: nil, durationMs: ms()), nil)
            }
            return (StepReport(id: step.id, op: step.op, outcome: ok ? .succeeded : .failed, detail: ok ? "Pressed \(keys.joined(separator: "+"))" : "Unknown key in \(keys)", tier: .system, durationMs: ms()), nil)

        case .scroll:
            let clampedY = max(-500, min(500, step.dy ?? -6))
            let clampedX = max(-500, min(500, step.dx ?? 0))
            let dy = Int32(clampedY)
            let dx = Int32(clampedX)
            let pt: CGPoint? = (step.x != nil && step.y != nil && step.x!.isFinite && step.y!.isFinite)
                ? CGPoint(x: step.x!, y: step.y!) : nil
            let scrollDir: String = {
                if dy > 0 { return "up" }
                if dy < 0 { return "down" }
                if dx > 0 { return "right" }
                if dx < 0 { return "left" }
                return ""
            }()
            await MainActor.run {
                let anchor = pt ?? InputDriver.shared.currentMouseLocation()
                RuntimeState.shared.moveOverlayCursor(
                    to: anchor,
                    clicked: false,
                    action: .scroll(direction: scrollDir),
                    isBackgroundGhost: bg
                )
            }
            let ok = InputDriver.shared.scroll(deltaY: dy, deltaX: dx, at: pt, preserveCursor: bg)
            if !ok { return (interruptedReport(step: step, tier: .coord, point: pt, durationMs: ms()), nil) }
            return (StepReport(id: step.id, op: step.op, outcome: .succeeded, detail: "Scrolled dx=\(dx) dy=\(dy)", tier: .coord, resolvedPoint: pt.map(PointBox.init), durationMs: ms()), nil)

        case .wait:
            HardwareGuard.shared.setPassiveWaitActive(true)
            defer { HardwareGuard.shared.setPassiveWaitActive(false) }
            let waitMs = max(10, min(15_000, step.ms ?? 300))
            var remaining = waitMs
            while remaining > 0 {
                if isStepAborted() {
                    return (interruptedReport(step: step, tier: .system, point: nil, durationMs: ms()), nil)
                }
                let slice = min(remaining, 40)
                do {
                    try await Task.sleep(nanoseconds: UInt64(slice) * 1_000_000)
                } catch {
                    return (StepReport(id: step.id, op: step.op, outcome: .cancelledByUser, detail: "Wait cancelled", tier: .system, durationMs: ms()), nil)
                }
                remaining -= slice
            }
            return (StepReport(id: step.id, op: step.op, outcome: .succeeded, detail: "Waited \(waitMs) ms", tier: .system, durationMs: ms()), nil)

        case .waitChange:
            HardwareGuard.shared.setPassiveWaitActive(true)
            defer { HardwareGuard.shared.setPassiveWaitActive(false) }
            let timeout = max(200, min(15_000, step.timeoutMs ?? 3000))
            let res = await ScreenStream.shared.waitForChange(
                from: baselineHash,
                excludedApps: excludedApps,
                nearPoint: targetPointForDisplay,
                timeoutMs: timeout
            )
            return (StepReport(id: step.id, op: step.op, outcome: res.changed ? .succeeded : .failed, detail: res.changed ? "Screen changed" : "Timed out waiting for screen change (\(timeout) ms)", tier: .system, durationMs: ms(), screenChanged: res.changed), nil)

        case .waitSettle:
            HardwareGuard.shared.setPassiveWaitActive(true)
            defer { HardwareGuard.shared.setPassiveWaitActive(false) }
            let timeout = max(250, min(15_000, step.timeoutMs ?? 2500))
            let res = await ScreenStream.shared.waitForSettle(
                excludedApps: excludedApps,
                nearPoint: targetPointForDisplay,
                timeoutMs: timeout
            )
            return (StepReport(id: step.id, op: step.op, outcome: res.settled ? .succeeded : .failed, detail: res.settled ? "Screen settled" : "Timed out waiting for screen to settle (\(timeout) ms)", tier: .system, durationMs: ms(), screenChanged: res.changedFromStart), nil)

        case .openApp:
            if isStepAborted() { return (interruptedReport(step: step, tier: .system, point: nil, durationMs: ms()), nil) }
            let target = step.app ?? step.target ?? ""
            let res = await SystemActions.shared.openApp(target, excludedApps: excludedApps, activate: executionMode != .background)
            return (StepReport(id: step.id, op: step.op, outcome: res.ok ? .succeeded : .failed, detail: res.detail, tier: .system, durationMs: ms()), nil)

        case .openURL:
            if isStepAborted() { return (interruptedReport(step: step, tier: .system, point: nil, durationMs: ms()), nil) }
            let target = step.url ?? step.target ?? ""
            if target.lowercased().hasPrefix("mailto:") {
                let res = await SystemActions.shared.openMailto(target, privateModeActive: config.isPrivateModeActive)
                return (StepReport(id: step.id, op: step.op, outcome: res.ok ? .succeeded : .failed, detail: res.detail, tier: .system, durationMs: ms()), nil)
            }
            let res = await SystemActions.shared.openURL(target, reuseExistingTab: true, activateBrowser: executionMode != .background && !bg)
            if res.ok && res.openedNewTab {
                await MainActor.run { ActionJournal.shared.record(.openedURL(target)) }
            }
            return (StepReport(id: step.id, op: step.op, outcome: res.ok ? .succeeded : .failed, detail: res.detail, tier: .system, durationMs: ms()), nil)

        case .focusWindow:
            if isStepAborted() { return (interruptedReport(step: step, tier: .system, point: nil, durationMs: ms()), nil) }
            guard let wid = step.windowId else {
                return (StepReport(id: step.id, op: step.op, outcome: .failed, detail: "focus_window requires window_id", durationMs: ms()), nil)
            }
            let res = await SystemActions.shared.focusWindow(windowID: wid, excludedApps: excludedApps)
            return (StepReport(id: step.id, op: step.op, outcome: res.ok ? .succeeded : .failed, detail: res.detail, tier: .system, durationMs: ms()), nil)

        case .tileWindow:
            if isStepAborted() { return (interruptedReport(step: step, tier: .ax, point: nil, durationMs: ms()), nil) }
            let layout = step.layout ?? .maximize
            let res = AccessibilityTree.shared.tileFrontmostWindow(layout, excludedApps: excludedApps)
            return (StepReport(id: step.id, op: step.op, outcome: res.ok ? .succeeded : .failed, detail: res.detail, tier: .ax, durationMs: ms()), nil)

        case .menu:
            if isStepAborted() { return (interruptedReport(step: step, tier: .ax, point: nil, durationMs: ms()), nil) }
            let path = step.menuPath ?? step.target ?? ""
            let res = AccessibilityTree.shared.invokeMenuItem(path: path, excludedApps: excludedApps)
            return (StepReport(id: step.id, op: step.op, outcome: res.ok ? .succeeded : .failed, detail: res.detail, tier: .ax, durationMs: ms()), nil)

        case .axSetValue:
            if isStepAborted() { return (interruptedReport(step: step, tier: .ax, point: nil, durationMs: ms()), nil) }
            guard let eid = step.elementId, let text = step.text else {
                return (StepReport(id: step.id, op: step.op, outcome: .failed, detail: "ax_set_value requires element_id and text", durationMs: ms()), nil)
            }
            let sid = step.snapshotId ?? (snapshotId.isEmpty ? nil : snapshotId)
            let res = AccessibilityTree.shared.setValue(
                index: eid,
                value: text,
                snapshotId: sid,
                expectedGeneration: catalogGeneration != 0 ? catalogGeneration : nil
            )
            return (StepReport(id: step.id, op: step.op, outcome: res.ok ? .succeeded : .failed, detail: res.detail, tier: .ax, durationMs: ms()), nil)

        case .annotate:
            guard let ann = step.annotation else {
                return (StepReport(id: step.id, op: step.op, outcome: .failed, detail: "annotate requires annotation payload", durationMs: ms()), nil)
            }
            await MainActor.run { RuntimeState.shared.setAnnotations([ann], append: true) }
            return (StepReport(id: step.id, op: step.op, outcome: .succeeded, detail: "Added \(ann.kind.rawValue) annotation", tier: .system, durationMs: ms()), nil)

        case .clearAnnotations:
            await MainActor.run {
                RuntimeState.shared.clearAnnotations()
                RuntimeState.shared.stopGuide()
            }
            return (StepReport(id: step.id, op: step.op, outcome: .succeeded, detail: "Cleared overlays", tier: .system, durationMs: ms()), nil)

        case .holdKey:
            guard let k = step.keys?.first, !k.isEmpty else {
                return (StepReport(id: step.id, op: step.op, outcome: .failed, detail: "hold_key requires a key name", durationMs: ms()), nil)
            }
            let ok = InputDriver.shared.holdKey(k)
            return (StepReport(id: step.id, op: step.op, outcome: ok ? .succeeded : .failed, detail: ok ? "Holding key \(k)" : "Failed holding \(k)", tier: .system, durationMs: ms()), nil)

        case .releaseKey:
            guard let k = step.keys?.first, !k.isEmpty else {
                return (StepReport(id: step.id, op: step.op, outcome: .failed, detail: "release_key requires a key name", durationMs: ms()), nil)
            }
            let ok = InputDriver.shared.releaseKey(k)
            return (StepReport(id: step.id, op: step.op, outcome: ok ? .succeeded : .failed, detail: ok ? "Released key \(k)" : "Failed releasing \(k)", tier: .system, durationMs: ms()), nil)

        case .holdMouse:
            let btn = step.button ?? "left"
            let pt: CGPoint? = (step.x != nil && step.y != nil) ? CGPoint(x: step.x!, y: step.y!) : nil
            let ok = InputDriver.shared.holdMouse(button: btn, at: pt)
            return (StepReport(id: step.id, op: step.op, outcome: ok ? .succeeded : .failed, detail: ok ? "Holding \(btn) mouse button" : "Failed holding mouse", tier: .coord, resolvedPoint: pt.map(PointBox.init), durationMs: ms()), nil)

        case .releaseMouse:
            let btn = step.button ?? "left"
            let pt: CGPoint? = (step.x != nil && step.y != nil) ? CGPoint(x: step.x!, y: step.y!) : nil
            let ok = InputDriver.shared.releaseMouse(button: btn, at: pt)
            return (StepReport(id: step.id, op: step.op, outcome: ok ? .succeeded : .failed, detail: ok ? "Released \(btn) mouse button" : "Failed releasing mouse", tier: .coord, resolvedPoint: pt.map(PointBox.init), durationMs: ms()), nil)

        case .focusElement:
            guard let eid = step.elementId else {
                return (StepReport(id: step.id, op: step.op, outcome: .failed, detail: "focus_element requires element_id", durationMs: ms()), nil)
            }
            let sid = step.snapshotId ?? (snapshotId.isEmpty ? nil : snapshotId)
            let res = AccessibilityTree.shared.focusElement(index: eid, snapshotId: sid, expectedGeneration: catalogGeneration != 0 ? catalogGeneration : nil)
            return (StepReport(id: step.id, op: step.op, outcome: res.ok ? .succeeded : .failed, detail: res.detail, tier: .ax, durationMs: ms()), nil)

        case .inspect:
            let rectDesc = "\(Int(step.x ?? 0)),\(Int(step.y ?? 0)) \(Int(step.w ?? 0))x\(Int(step.h ?? 0))"
            return (StepReport(id: step.id, op: step.op, outcome: .succeeded, detail: "Inspected region \(rectDesc)", tier: .ocr, durationMs: ms()), nil)

        case .point:
            let desc = step.target ?? ""
            let hit = await ElementResolver.resolve(
                action: BatchAction(id: step.id, op: .hover, target: desc, elementId: step.elementId, x: step.x, y: step.y, snapshotId: step.snapshotId),
                catalog: catalog,
                snapshotId: snapshotId.isEmpty ? nil : snapshotId,
                catalogGeneration: catalogGeneration,
                excludedApps: excludedApps,
                privacyShieldEnabled: config.privacyShieldEnabled,
                vlaEndpoint: config.vlaEndpointURL
            )
            guard let hit else {
                return (StepReport(id: step.id, op: step.op, outcome: .failed, detail: "Could not locate pointer target '\(desc)'", tier: .none, durationMs: ms()), nil)
            }
            let ann = OverlayAnnotation(
                kind: .point,
                rect: RectBox(x: hit.point.x - 14, y: hit.point.y - 14, w: 28, h: 28),
                label: desc.isEmpty ? hit.label : desc,
                colorHex: "#38BDF8",
                ttlSeconds: 6.0
            )
            await MainActor.run { RuntimeState.shared.setAnnotations([ann], append: true) }
            return (StepReport(id: step.id, op: step.op, outcome: .succeeded, detail: "Pointed at '\(hit.label)' (\(Int(hit.point.x)),\(Int(hit.point.y)))", tier: hit.tier, resolvedPoint: PointBox(hit.point), durationMs: ms()), nil)

        case .say:
            let msg = step.text ?? ""
            await MainActor.run {
                RuntimeState.shared.showReply(title: "Glider", body: msg, autoHideSeconds: 6, speakIfEnabled: true)
            }
            return (StepReport(id: step.id, op: step.op, outcome: .succeeded, detail: msg, tier: .system, durationMs: ms()), nil)

        case .done:
            let msg = step.text ?? "Done."
            await MainActor.run {
                RuntimeState.shared.showReply(title: "Glider", body: msg, autoHideSeconds: 6, speakIfEnabled: true)
            }
            return (StepReport(id: step.id, op: step.op, outcome: .succeeded, detail: msg, tier: .system, durationMs: ms()), nil)
        }
    }

    private static func interruptedReport(step: BatchAction, tier: GroundingTier, point: CGPoint?, durationMs: Int) -> StepReport {
        if HardwareGuard.shared.isTakeoverTriggered || HardwareGuard.shared.isStopTriggered || Task.isCancelled {
            return StepReport(id: step.id, op: step.op, outcome: .cancelledByUser, detail: "Interrupted by user takeover or stop", tier: tier, resolvedPoint: point.map(PointBox.init), durationMs: durationMs)
        }
        return StepReport(id: step.id, op: step.op, outcome: .failed, detail: "Input injection failed for '\(step.id)'", tier: tier, resolvedPoint: point.map(PointBox.init), durationMs: durationMs)
    }

    private static func verifyChangeIfNeeded(
        step: BatchAction,
        baseline: UInt64,
        nearPoint: CGPoint?,
        excludedApps: Set<String>
    ) async -> (changed: Bool?, failureDetail: String?) {
        guard step.expectChange == true else {
            return (nil, nil)
        }
        let timeout = max(350, min(5000, step.timeoutMs ?? 1200))
        let res = await ScreenStream.shared.waitForChange(
            from: baseline,
            excludedApps: excludedApps,
            nearPoint: nearPoint,
            timeoutMs: timeout
        )
        if !res.changed {
            return (false, "Expected visible screen change after '\(step.id)', but screen did not change within \(timeout) ms")
        }
        return (true, nil)
    }

    private static func blockerCard(forFailure detail: String, failedPrompt: String) -> BlockerCardState? {
        let low = detail.lowercased()
        let promptOpt = failedPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : failedPrompt
        if low.contains("accessibility") || low.contains("event tap is inactive") {
            return BlockerCardState(
                title: "Accessibility Permission Needed",
                reason: detail,
                actions: [.openSystemPrivacy(pane: "Privacy_Accessibility"), .openSettings(tab: "control"), .retry, .cancel],
                failedPrompt: promptOpt
            )
        }
        if low.contains("screen recording") {
            return BlockerCardState(
                title: "Screen Recording Needed",
                reason: detail,
                actions: [.openSystemPrivacy(pane: "Privacy_ScreenCapture"), .openSettings(tab: "control"), .retry, .cancel],
                failedPrompt: promptOpt
            )
        }
        if low.contains("blocked by safetygate") || low.contains("private mode") {
            return BlockerCardState(
                title: "Action Blocked",
                reason: detail,
                actions: [.switchToGuide, .openSettings(tab: "privacy"), .cancel],
                failedPrompt: promptOpt
            )
        }
        if low.contains("could not locate") || low.contains("window changed") || low.contains("stale") || low.contains("not found") {
            return BlockerCardState(
                title: "Target Not Found",
                reason: detail,
                actions: [.retry, .switchToGuide, .cancel],
                failedPrompt: promptOpt
            )
        }
        if low.contains("drive mode is off") {
            return BlockerCardState(
                title: "Drive Mode Disabled",
                reason: detail,
                actions: [.openSettings(tab: "control"), .switchToGuide, .cancel],
                failedPrompt: promptOpt
            )
        }
        return BlockerCardState(
            title: "Step Blocked",
            reason: detail,
            actions: [.retry, .switchToGuide, .cancel],
            failedPrompt: promptOpt
        )
    }

    private static func describe(_ step: BatchAction, redactSecrets: Bool = true) -> String {
        switch step.op {
        case .click, .doubleClick, .rightClick:
            if let t = step.target {
                let safe = redactSecrets ? PrivacyShield.redactText(t) : t
                return "\(step.op.rawValue) \"\(safe)\""
            }
            if let id = step.elementId { return "\(step.op.rawValue) #\(id)" }
            return step.op.rawValue
        case .type:
            return "type \((step.text ?? "").count) chars"
        case .key:
            return "key \((step.keys ?? []).joined(separator: "+"))"
        case .openApp:
            return "open \(step.app ?? step.target ?? "app")"
        case .openURL:
            let raw = step.url ?? step.target ?? "url"
            let safe = redactSecrets ? PrivacyShield.redactText(raw) : raw
            return "open \(safe)"
        default:
            return step.op.rawValue
        }
    }
}
