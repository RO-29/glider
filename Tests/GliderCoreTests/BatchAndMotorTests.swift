import CoreGraphics
import Foundation
import XCTest
@testable import GliderCore

final class BatchAndMotorTests: XCTestCase {
    func testBatchQueueStateLiveSteeringAndHoldRecovery() {
        var state = BatchQueueState()
        let s1 = BatchAction(id: "s1", op: .click, target: "Search")
        let s2 = BatchAction(id: "s2", op: .type, text: "hello")
        let s3 = BatchAction(id: "s3", op: .key, keys: ["return"])

        state.applyEdit(actions: [s1, s2, s3], remove: [], stop: false)
        XCTAssertEqual(state.queue.map(\.id), ["s1", "s2", "s3"])
        XCTAssertEqual(state.status, .running)

        state.heldId = "s2"
        state.status = .held
        let s2Fixed = BatchAction(id: "s2", op: .type, text: "world")
        let s4 = BatchAction(id: "s4", op: .wait, ms: 100)
        state.applyEdit(actions: [s2Fixed, s4], remove: ["s3"], stop: false)

        XCTAssertNil(state.heldId)
        XCTAssertEqual(state.status, .running)
        XCTAssertEqual(state.queue.map(\.id), ["s1", "s2", "s4"])
        XCTAssertEqual(state.queue[1].text, "world")

        state.applyEdit(actions: [], remove: [], stop: true)
        XCTAssertTrue(state.queue.isEmpty)
        XCTAssertEqual(state.status, .stopped)
    }

    func testStopAndClearDoesNotReenterEmergencyStopCallback() async {
        let counter = CounterBox()
        let priorCallback = HardwareGuard.shared.onEmergencyStop
        defer { HardwareGuard.shared.onEmergencyStop = priorCallback }

        HardwareGuard.shared.onEmergencyStop = { _ in
            counter.increment()
        }
        HardwareGuard.shared.requestStop(reason: "internal")
        await BatchExecutor.shared.stopAndClear()
        XCTAssertEqual(counter.value, 0)
    }

    func testStopDuringActiveWaitDoesNotCrashAndClearsQueue() async {
        await BatchExecutor.shared.stopAndClear()
        let execTask = Task {
            await BatchExecutor.shared.execute(
                actions: [
                    BatchAction(id: "w1", op: .wait, ms: 2000),
                    BatchAction(id: "w2", op: .wait, ms: 100)
                ],
                interactiveGUI: false
            )
        }
        try? await Task.sleep(nanoseconds: 60_000_000)
        await BatchExecutor.shared.stopAndClear()
        let res = await execTask.value
        XCTAssertEqual(res.status, .stopped)
        let snap = await BatchExecutor.shared.currentSnapshot()
        XCTAssertTrue(snap.queuedIds.isEmpty)
    }

    func testConcurrentExecuteCallsSerializeCleanlyWithoutTrapping() async {
        await BatchExecutor.shared.stopAndClear()
        async let r1 = BatchExecutor.shared.execute(actions: [BatchAction(id: "c1", op: .wait, ms: 40)])
        async let r2 = BatchExecutor.shared.execute(actions: [BatchAction(id: "c2", op: .wait, ms: 40)])
        let (res1, res2) = await (r1, r2)
        XCTAssertEqual(res1.status, .completed)
        XCTAssertEqual(res2.status, .completed)
    }

    func testStopCancelsAllWaitingBatchesUnderConcurrency() async {
        await BatchExecutor.shared.stopAndClear()
        let first = Task {
            await BatchExecutor.shared.execute(actions: [BatchAction(id: "lead", op: .wait, ms: 1500)])
        }
        try? await Task.sleep(nanoseconds: 40_000_000)

        var waiters: [Task<BatchResult, Never>] = []
        for i in 0..<12 {
            waiters.append(Task {
                await BatchExecutor.shared.execute(actions: [BatchAction(id: "waiter_\(i)", op: .wait, ms: 20)])
            })
        }
        try? await Task.sleep(nanoseconds: 40_000_000)

        await BatchExecutor.shared.stopAndClear()
        let leadRes = await first.value
        XCTAssertEqual(leadRes.status, .stopped)
        for task in waiters {
            let res = await task.value
            XCTAssertEqual(res.status, .stopped)
            XCTAssertTrue(res.executed.isEmpty)
        }
    }

    func testTakeoverHoldIsNotClearedBySameIDActionOverwrite() {
        var state = BatchQueueState(
            queue: [BatchAction(id: "step_1", op: .wait, ms: 100)],
            heldId: "step_1",
            status: .userTookControl
        )
        state.applyEdit(actions: [BatchAction(id: "step_1", op: .wait, ms: 50)], remove: [], stop: false)
        XCTAssertEqual(state.heldId, "step_1")
        XCTAssertEqual(state.status, .userTookControl)
    }

    func testUnknownSnapshotIdIsRejectedCleanly() async {
        await BatchExecutor.shared.stopAndClear()
        let res = await BatchExecutor.shared.execute(actions: [
            BatchAction(id: "snap_test", op: .wait, ms: 20, snapshotId: "snap_nonexistent_999")
        ])
        XCTAssertEqual(res.status, .held)
        XCTAssertEqual(res.heldId, "snap_test")
        XCTAssertTrue(res.holdReason?.contains("expired or unknown") == true)
        let phase = await MainActor.run { RuntimeState.shared.phase }
        XCTAssertNotEqual(phase, .acting)

        // Numbered element_id without snapshot_id must also be rejected and leave RuntimeState clean.
        await BatchExecutor.shared.stopAndClear()
        let unbound = await BatchExecutor.shared.execute(actions: [
            BatchAction(id: "unbound_el", op: .click, elementId: 1)
        ])
        XCTAssertEqual(unbound.status, .held)
        XCTAssertEqual(unbound.heldId, "unbound_el")
        XCTAssertTrue(unbound.holdReason?.contains("snapshot_id") == true)
        let phaseAfterUnbound = await MainActor.run { RuntimeState.shared.phase }
        XCTAssertNotEqual(phaseAfterUnbound, .acting)
        await BatchExecutor.shared.stopAndClear()
    }

    func testMarkStoppedSynchronouslyInvalidatesWaitingBatchBeforeStopAndClear() async {
        await BatchExecutor.shared.stopAndClear()
        let first = Task {
            await BatchExecutor.shared.execute(actions: [BatchAction(id: "lead_sync", op: .wait, ms: 800)])
        }
        try? await Task.sleep(nanoseconds: 40_000_000)

        let waiter = Task {
            await BatchExecutor.shared.execute(actions: [BatchAction(id: "queued_sync", op: .wait, ms: 20)])
        }
        try? await Task.sleep(nanoseconds: 40_000_000)

        // Simulate GUI emergencyStop calling markStopped() before stopAndClear() reaches the actor.
        HardwareGuard.shared.markStopped()
        let firstRes = await first.value
        let waiterRes = await waiter.value
        XCTAssertEqual(firstRes.status, .stopped)
        XCTAssertEqual(waiterRes.status, .stopped)
        XCTAssertTrue(waiterRes.executed.isEmpty)
        await BatchExecutor.shared.stopAndClear()
    }

    func testHardwareGuardEventClassificationDuringConfirmationAndSyntheticGlide() {
        let overlay = CGRect(x: 400, y: 700, width: 420, height: 180)
        HardwareGuard.shared.setProtectedOverlayFrame(overlay, id: "classify_pill")
        let token = HardwareGuard.shared.beginAgentActing()
        defer {
            HardwareGuard.shared.endAgentActing(token: token)
            HardwareGuard.shared.setProtectedOverlayFrame(nil, id: "classify_pill")
            HardwareGuard.shared.clearFlags()
        }

        // During confirmation: click/middle-click inside overlay is allowed; outside or keyDown triggers takeover.
        HardwareGuard.shared.setConfirming(true)
        let now = CFAbsoluteTimeGetCurrent()
        XCTAssertFalse(HardwareGuard.shared.classifyPhysicalEvent(type: .mouseMoved, point: CGPoint(x: 50, y: 50), now: now))
        XCTAssertFalse(HardwareGuard.shared.classifyPhysicalEvent(type: .leftMouseDown, point: CGPoint(x: 450, y: 750), now: now))
        XCTAssertFalse(HardwareGuard.shared.classifyPhysicalEvent(type: .otherMouseDown, point: CGPoint(x: 450, y: 750), now: now))
        XCTAssertTrue(HardwareGuard.shared.classifyPhysicalEvent(type: .leftMouseDown, point: CGPoint(x: 50, y: 50), now: now))

        let tokenMid = HardwareGuard.shared.beginAgentActing()
        defer { HardwareGuard.shared.endAgentActing(token: tokenMid) }
        HardwareGuard.shared.setConfirming(true)
        XCTAssertTrue(HardwareGuard.shared.classifyPhysicalEvent(type: .otherMouseDown, point: CGPoint(x: 50, y: 50), now: now + 0.05))

        // Reset acting state and verify physical keyDown during confirmation triggers takeover.
        let token2 = HardwareGuard.shared.beginAgentActing()
        defer { HardwareGuard.shared.endAgentActing(token: token2) }
        HardwareGuard.shared.setConfirming(true)
        XCTAssertTrue(HardwareGuard.shared.classifyPhysicalEvent(type: .keyDown, point: .zero, now: now + 0.1))

        // Verify small repeated 5pt physical mouse movements during rapid synthetic glides accumulate to takeover.
        let token3 = HardwareGuard.shared.beginAgentActing()
        defer { HardwareGuard.shared.endAgentActing(token: token3) }
        let t0 = CFAbsoluteTimeGetCurrent()
        var triggered = false
        for i in 0..<8 {
            HardwareGuard.shared.recordSyntheticAction(at: CGPoint(x: 100 + i, y: 100))
            if HardwareGuard.shared.classifyPhysicalEvent(type: .mouseMoved, point: CGPoint(x: 105 + i, y: 100), now: t0 + Double(i) * 0.01) {
                triggered = true
                break
            }
        }
        XCTAssertTrue(triggered)
    }

    @MainActor
    func testCommandBarFocusIndependentClassification() {
        XCTAssertTrue(CommandBarController.isFocusIndependentCommand("stop"))
        XCTAssertTrue(CommandBarController.isFocusIndependentCommand("clear overlays"))
        XCTAssertTrue(CommandBarController.isFocusIndependentCommand("open Safari"))
        XCTAssertTrue(CommandBarController.isFocusIndependentCommand("open https://example.com"))
        XCTAssertFalse(CommandBarController.isFocusIndependentCommand("tile left"))
        XCTAssertFalse(CommandBarController.isFocusIndependentCommand("undo"))
        XCTAssertFalse(CommandBarController.isFocusIndependentCommand("scroll down"))
        XCTAssertFalse(CommandBarController.isFocusIndependentCommand("type hello"))
        XCTAssertFalse(CommandBarController.isFocusIndependentCommand("click the Send button"))
    }

    @MainActor
    func testVoiceEngineRejectsRetiredLegacySegmentAndOldSessionCallbacks() {
        VoiceEngine.shared.configureTestState(listening: true, session: 10, segment: 3)
        defer { VoiceEngine.shared.configureTestState(listening: false, session: 11, segment: 4) }

        XCTAssertTrue(VoiceEngine.shared.shouldAcceptLegacyCallback(session: 10, segment: 3))
        XCTAssertFalse(VoiceEngine.shared.shouldAcceptLegacyCallback(session: 10, segment: 2))
        XCTAssertFalse(VoiceEngine.shared.shouldAcceptLegacyCallback(session: 9, segment: 3))
    }

    func testTakeoverPersistsHoldUntilExplicitlyCleared() async {
        await BatchExecutor.shared.stopAndClear()
        let task = Task {
            await BatchExecutor.shared.execute(
                actions: [
                    BatchAction(id: "t1", op: .wait, ms: 1200),
                    BatchAction(id: "t2", op: .wait, ms: 50)
                ],
                interactiveGUI: false
            )
        }
        try? await Task.sleep(nanoseconds: 70_000_000)
        HardwareGuard.shared.simulateTakeoverForTesting()
        let takeoverRes = await task.value
        XCTAssertEqual(takeoverRes.status, .userTookControl)
        XCTAssertTrue(takeoverRes.userTookControl)
        XCTAssertEqual(takeoverRes.heldId, "t1")

        // A later unrelated batch must NOT silently resume over the held queue.
        let followUp = await BatchExecutor.shared.execute(
            actions: [BatchAction(id: "t3", op: .wait, ms: 20)],
            interactiveGUI: false
        )
        XCTAssertEqual(followUp.status, .userTookControl)
        XCTAssertTrue(followUp.userTookControl)
        XCTAssertEqual(followUp.heldId, "t1")

        // Explicitly stopping clears the hold so fresh work executes cleanly.
        await BatchExecutor.shared.stopAndClear()
        let fresh = await BatchExecutor.shared.execute(
            actions: [BatchAction(id: "t4", op: .wait, ms: 20)],
            interactiveGUI: false
        )
        XCTAssertEqual(fresh.status, .completed)
    }

    func testStaleAXElementGenerationIsRejected() async {
        // Bump AccessibilityTree generation by taking a snapshot (returns generation >= 1).
        let snap = AccessibilityTree.shared.captureFrontmost(maxElements: 1, excludedApps: [], redactSecrets: true)
        let staleRecord = ElementRecord(
            index: 42,
            source: .ax,
            role: "AXButton",
            label: "Old Button",
            frame: RectBox(x: 10, y: 10, w: 60, h: 24),
            snapshotGeneration: snap.generation + 999,
            ownerPid: 1
        )
        let resolved = await ElementResolver.resolve(
            action: BatchAction(id: "s1", op: .click, elementId: 42),
            catalog: [staleRecord],
            catalogGeneration: snap.generation + 999,
            excludedApps: [],
            privacyShieldEnabled: true
        )
        XCTAssertNil(resolved)
    }

    func testProtectedOverlayFrameAndConfirmingState() {
        let rect = CGRect(x: 400, y: 700, width: 420, height: 180)
        HardwareGuard.shared.setProtectedOverlayFrame(rect, id: "unit_test_pill")
        defer { HardwareGuard.shared.setProtectedOverlayFrame(nil, id: "unit_test_pill") }

        XCTAssertTrue(HardwareGuard.shared.isPointInProtectedOverlay(CGPoint(x: 500, y: 750)))
        XCTAssertFalse(HardwareGuard.shared.isPointInProtectedOverlay(CGPoint(x: 50, y: 50)))
        HardwareGuard.shared.setConfirming(true)
        HardwareGuard.shared.setConfirming(false)
    }

    func testMultiMonitorAppKitToAXVisibleFrameConversion() {
        let primaryH: CGFloat = 900
        // Primary display (0, 0, 1440, 900) with 25pt menu bar at top -> visibleFrame y=0, h=875 -> AX y=25
        let primary = AccessibilityTree.appKitVisibleFrameToAXRect(
            visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 875),
            primaryScreenHeight: primaryH
        )
        XCTAssertEqual(primary.origin.y, 25, accuracy: 0.01)

        // Secondary monitor stacked above primary with different height (1080h): AppKit origin.y = 900 -> AX origin.y = -1080
        let above = AccessibilityTree.appKitVisibleFrameToAXRect(
            visibleFrame: CGRect(x: 0, y: 900, width: 1920, height: 1080),
            primaryScreenHeight: primaryH
        )
        XCTAssertEqual(above.origin.y, -1080, accuracy: 0.01)

        // Secondary monitor to the left with taller height (1080h), bottom-aligned at y=0 -> AX origin.y = -180
        let leftTall = AccessibilityTree.appKitVisibleFrameToAXRect(
            visibleFrame: CGRect(x: -1920, y: 0, width: 1920, height: 1080),
            primaryScreenHeight: primaryH
        )
        XCTAssertEqual(leftTall.origin.x, -1920, accuracy: 0.01)
        XCTAssertEqual(leftTall.origin.y, -180, accuracy: 0.01)
    }

    func testCanonicalURLKeyDifferentiatesPathsOnSameHost() {
        let docA = SystemActions.canonicalURLKey("https://www.github.com/RO-29/glider/issues/1/")
        let docB = SystemActions.canonicalURLKey("https://github.com/RO-29/glider/issues/2")
        let docASame = SystemActions.canonicalURLKey("http://github.com/RO-29/glider/issues/1")
        XCTAssertNotNil(docA)
        XCTAssertNotEqual(docA, docB)
        XCTAssertEqual(docA, docASame)
    }

    @MainActor
    func testActionJournalTracksReversibleBatchAndClearsCleanly() {
        ActionJournal.shared.clear()
        ActionJournal.shared.beginBatch(label: "test-batch", priorBundleID: "com.apple.Safari", priorAppName: "Safari")
        ActionJournal.shared.record(.openedURL("https://example.com"))
        ActionJournal.shared.record(.typedText(charCount: 5, bundleID: "com.apple.Notes"))
        let summary = ActionJournal.shared.finishBatch()
        XCTAssertNotNil(summary)
        XCTAssertNotNil(ActionJournal.shared.lastCompleted)
        XCTAssertEqual(ActionJournal.shared.lastCompleted?.entries.count, 3)
        ActionJournal.shared.clear()
        XCTAssertNil(ActionJournal.shared.lastCompleted)
    }

    func testInputDriverUTF16ChunkingSpeedAndKeyCodes() {
        let emoji = "Hello 🚀🔥👩‍💻 world " + String(repeating: "a", count: 40)
        let chunks = InputDriver.utf16SafeChunks(emoji, maxUnits: 16)
        let reconstructed = chunks.map { String(utf16CodeUnits: $0, count: $0.count) }.joined()
        XCTAssertEqual(reconstructed, emoji)
        for chunk in chunks {
            XCTAssertLessThanOrEqual(chunk.count, 16)
        }

        XCTAssertEqual(InputDriver.glideDurationMs(distance: 300, speed: .instant), 0)
        XCTAssertLessThan(
            InputDriver.glideDurationMs(distance: 300, speed: .fast),
            InputDriver.glideDurationMs(distance: 300, speed: .teaching)
        )
        XCTAssertEqual(InputDriver.keyCode(for: "return"), 36)
        XCTAssertEqual(InputDriver.keyCode(for: "escape"), 53)
        XCTAssertEqual(InputDriver.keyCode(for: "a"), 0)
        XCTAssertNil(InputDriver.keyCode(for: "nonexistent_key_xyz"))
    }

    func testHardwareGuardTakeoverThreshold() {
        XCTAssertFalse(HardwareGuard.shouldTriggerTakeover(sinceSyntheticSeconds: 0.01, distance: 100))
        XCTAssertFalse(HardwareGuard.shouldTriggerTakeover(sinceSyntheticSeconds: 0.2, distance: 8))
        XCTAssertTrue(HardwareGuard.shouldTriggerTakeover(sinceSyntheticSeconds: 0.2, distance: 32))
    }

    func testLocalCommandRouterParsesFastPathsAndFormatsHeldErrors() {
        XCTAssertEqual(LocalCommandRouter.parse("stop"), .stop)
        XCTAssertEqual(LocalCommandRouter.parse("Undo that!"), .undo)
        XCTAssertEqual(LocalCommandRouter.parse("clear overlays"), .clearOverlays)
        XCTAssertEqual(LocalCommandRouter.parse("tile left"), .tileWindow(.left))
        XCTAssertEqual(LocalCommandRouter.parse("open Safari"), .openApp("Safari"))
        XCTAssertEqual(LocalCommandRouter.parse("open github.com"), .openURL("https://github.com"))
        XCTAssertEqual(LocalCommandRouter.parse("scroll down"), .scroll(dy: -8))
        XCTAssertNil(LocalCommandRouter.parse("find the failed deploy in Jenkins and explain why"))
        // Natural-language tab/window/step instructions and nonexistent apps must pass through to the planner, while "open new tab" maps to Cmd+T.
        XCTAssertNil(LocalCommandRouter.parse("open first tab"))
        XCTAssertEqual(LocalCommandRouter.parse("open new tab"), .hotkey(keys: ["cmd", "t"], label: "New tab"))
        XCTAssertNil(LocalCommandRouter.parse("open to the 1st step of this Tamil"))
        XCTAssertNil(LocalCommandRouter.parse("switch to tab 2"))
        XCTAssertNil(LocalCommandRouter.parse("switch to different tab"))
        XCTAssertNil(LocalCommandRouter.parse("open NonExistentAppXYZ987"))

        let held = BatchResult(status: .held, executed: [], queuedIds: ["s1"], heldId: "s1", holdReason: "Queue held at s1")
        XCTAssertEqual(LocalCommandRouter.formatResult(held, fallbackSuccess: "Opened Safari."), "Queue held at s1")
    }

    func testHardwareGuardIgnoresRestingTrackpadMicroJitterWithoutPriorSyntheticMove() {
        let token = HardwareGuard.shared.beginAgentActing()
        defer {
            HardwareGuard.shared.endAgentActing(token: token)
            HardwareGuard.shared.clearFlags()
        }
        let now = CFAbsoluteTimeGetCurrent()
        // Keyboard-only action records no pointer coordinate.
        HardwareGuard.shared.recordSyntheticAction(at: nil)
        // First 1pt jitter at (1173, 746) must anchor/ignore rather than measuring 1389pt from (0,0).
        let AnchorPt = InputDriver.shared.currentMouseLocation()
        XCTAssertFalse(HardwareGuard.shared.classifyPhysicalEvent(
            type: .mouseMoved,
            point: CGPoint(x: AnchorPt.x + 1.5, y: AnchorPt.y + 1.0),
            now: now + 0.10
        ))
        // Deliberate 40pt physical movement triggers human takeover immediately.
        XCTAssertTrue(HardwareGuard.shared.classifyPhysicalEvent(
            type: .mouseMoved,
            point: CGPoint(x: AnchorPt.x + 42.0, y: AnchorPt.y),
            now: now + 0.20
        ))
    }

    func testResetForNewUserCommandClearsStaleHeldQueue() async {
        await BatchExecutor.shared.stopAndClear()
        let bad = await BatchExecutor.shared.execute(actions: [
            BatchAction(id: "stale_hold", op: .click, elementId: 99)
        ])
        XCTAssertEqual(bad.status, .held)

        await BatchExecutor.shared.resetForNewUserCommand()
        let fresh = await BatchExecutor.shared.execute(actions: [
            BatchAction(id: "fresh_wait", op: .wait, ms: 15)
        ])
        XCTAssertEqual(fresh.status, .completed)
    }
}

private final class CounterBox: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}
