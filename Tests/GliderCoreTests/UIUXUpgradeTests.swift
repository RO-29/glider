import AppKit
import Carbon
import CoreGraphics
import Foundation
import XCTest
@testable import GliderCore

final class UIUXUpgradeTests: XCTestCase {

    // MARK: - Synthesized Glassy Audio Cues

    func testSynthesizeCueSamplesForAllSixCuesAreValidBoundedAndDistinct() {
        let cues: [SoundCue] = [.startListen, .confirm, .approved, .denied, .complete, .error]
        let sampleRate: Double = 44_100
        var dominantEstimates: [SoundCue: Double] = [:]

        for cue in cues {
            let samples = SoundFeedback.synthesizeCueSamples(for: cue, sampleRate: sampleRate)
            XCTAssertFalse(samples.isEmpty, "Cue \(cue) must generate PCM samples")

            var maxAbs: Float = 0
            var zeroCrossings = 0
            var prev: Float = 0
            for (idx, s) in samples.enumerated() {
                XCTAssertTrue(s.isFinite, "Cue \(cue) sample \(idx) must be finite")
                maxAbs = max(maxAbs, abs(s))
                if idx > 0 && ((prev < 0 && s >= 0) || (prev >= 0 && s < 0)) {
                    zeroCrossings += 1
                }
                prev = s
            }
            XCTAssertGreaterThan(maxAbs, 0.02, "Cue \(cue) must be audible")
            XCTAssertLessThanOrEqual(maxAbs, 0.40, "Cue \(cue) amplitude must stay <= 0.40")

            let durationSec = Double(samples.count) / sampleRate
            dominantEstimates[cue] = (Double(zeroCrossings) / 2.0) / max(0.01, durationSec)
        }

        // Distinct cues must not collapse to identical frequency profiles.
        let roundedFrequencies = Set(dominantEstimates.values.map { Int(($0 / 15.0).rounded()) })
        XCTAssertGreaterThanOrEqual(roundedFrequencies.count, 4, "Expected distinct frequency profiles across cues: \(dominantEstimates)")
    }

    // MARK: - Shortcut Formatting

    func testShortcutRecorderFormatsLettersDigitsArrowsFunctionAndSpecialKeys() {
        let ctrlOpt = UInt32(controlKey | optionKey)
        let cmdShift = UInt32(cmdKey | shiftKey)

        // Letters A-Z sample + digits 0-9
        XCTAssertEqual(ShortcutRecorderView.formatShortcut(keyCode: 0, carbonModifiers: cmdShift), "⇧⌘A")
        XCTAssertEqual(ShortcutRecorderView.formatShortcut(keyCode: 46, carbonModifiers: ctrlOpt), "⌃⌥M")
        XCTAssertEqual(ShortcutRecorderView.formatShortcut(keyCode: 6, carbonModifiers: UInt32(cmdKey)), "⌘Z")
        XCTAssertEqual(ShortcutRecorderView.keyLabel(for: 29), "0")
        XCTAssertEqual(ShortcutRecorderView.keyLabel(for: 18), "1")
        XCTAssertEqual(ShortcutRecorderView.keyLabel(for: 25), "9")

        // Arrows and navigation
        XCTAssertEqual(ShortcutRecorderView.keyLabel(for: 123), "←")
        XCTAssertEqual(ShortcutRecorderView.keyLabel(for: 124), "→")
        XCTAssertEqual(ShortcutRecorderView.keyLabel(for: 125), "↓")
        XCTAssertEqual(ShortcutRecorderView.keyLabel(for: 126), "↑")
        XCTAssertEqual(ShortcutRecorderView.keyLabel(for: 115), "Home")
        XCTAssertEqual(ShortcutRecorderView.keyLabel(for: 119), "End")
        XCTAssertEqual(ShortcutRecorderView.keyLabel(for: 116), "PageUp")
        XCTAssertEqual(ShortcutRecorderView.keyLabel(for: 121), "PageDown")

        // Special keys and punctuation
        XCTAssertEqual(ShortcutRecorderView.keyLabel(for: 36), "Return")
        XCTAssertEqual(ShortcutRecorderView.keyLabel(for: 76), "Enter")
        XCTAssertEqual(ShortcutRecorderView.keyLabel(for: 48), "Tab")
        XCTAssertEqual(ShortcutRecorderView.keyLabel(for: 49), "Space")
        XCTAssertEqual(ShortcutRecorderView.keyLabel(for: 51), "Delete")
        XCTAssertEqual(ShortcutRecorderView.keyLabel(for: 117), "Forward Delete")
        XCTAssertEqual(ShortcutRecorderView.keyLabel(for: 53), "Escape")
        XCTAssertEqual(ShortcutRecorderView.keyLabel(for: 27), "-")
        XCTAssertEqual(ShortcutRecorderView.keyLabel(for: 24), "=")
        XCTAssertEqual(ShortcutRecorderView.keyLabel(for: 33), "[")
        XCTAssertEqual(ShortcutRecorderView.keyLabel(for: 30), "]")
        XCTAssertEqual(ShortcutRecorderView.keyLabel(for: 42), "\\")
        XCTAssertEqual(ShortcutRecorderView.keyLabel(for: 41), ";")
        XCTAssertEqual(ShortcutRecorderView.keyLabel(for: 39), "'")
        XCTAssertEqual(ShortcutRecorderView.keyLabel(for: 43), ",")
        XCTAssertEqual(ShortcutRecorderView.keyLabel(for: 47), ".")
        XCTAssertEqual(ShortcutRecorderView.keyLabel(for: 44), "/")
        XCTAssertEqual(ShortcutRecorderView.keyLabel(for: 50), "`")

        // Function keys F1 through F20
        XCTAssertEqual(ShortcutRecorderView.keyLabel(for: 122), "F1")
        XCTAssertEqual(ShortcutRecorderView.keyLabel(for: 109), "F10")
        XCTAssertEqual(ShortcutRecorderView.keyLabel(for: 111), "F12")
        XCTAssertEqual(ShortcutRecorderView.keyLabel(for: 90), "F20")
        XCTAssertEqual(ShortcutRecorderView.formatShortcut(keyCode: 49, carbonModifiers: UInt32(controlKey)), "⌃Space")
    }

    // MARK: - Action-Aware Ghost Cursor Labels & Edge Flipping

    func testAgentCursorSanitizedChipLabelsNeverExposeTypedText() {
        XCTAssertEqual(AgentCursorState.sanitizedChipLabel(for: .type), "Typing")
        XCTAssertEqual(AgentCursorState.sanitizedChipLabel(for: .click(label: "Save")), "Clicking Save")
        XCTAssertEqual(AgentCursorState.sanitizedChipLabel(for: .click(label: nil)), "Clicking")
        XCTAssertEqual(AgentCursorState.sanitizedChipLabel(for: .doubleClick(label: "Row 1")), "Double-clicking Row 1")
        XCTAssertEqual(AgentCursorState.sanitizedChipLabel(for: .rightClick(label: nil)), "Right-clicking")
        XCTAssertEqual(AgentCursorState.sanitizedChipLabel(for: .key(shortcut: "⌘T")), "Pressing ⌘T")
        XCTAssertEqual(AgentCursorState.sanitizedChipLabel(for: .scroll(direction: "down")), "Scrolling down")
        XCTAssertEqual(AgentCursorState.sanitizedChipLabel(for: .drag), "Dragging")
        XCTAssertNil(AgentCursorState.sanitizedChipLabel(for: .move))
        XCTAssertNil(AgentCursorState.sanitizedChipLabel(for: .idle))

        // Long click labels truncate cleanly without leaking large field content.
        let huge = String(repeating: "A", count: 80)
        let clipped = AgentCursorState.sanitizedChipLabel(for: .click(label: huge)) ?? ""
        XCTAssertLessThanOrEqual(clipped.count, 35)
    }

    func testAgentCursorChipFlipsNearRightAndBottomEdges() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let chip = CGSize(width: 140, height: 28)

        let centerPlace = AgentCursorState.chipPlacement(
            cursorPoint: CGPoint(x: 500, y: 400),
            chipSize: chip,
            screenBounds: screen
        )
        XCTAssertFalse(centerPlace.flippedLeft)
        XCTAssertFalse(centerPlace.flippedAbove)

        let cornerPt = CGPoint(x: 1410, y: 880)
        let cornerPlace = AgentCursorState.chipPlacement(
            cursorPoint: cornerPt,
            chipSize: chip,
            screenBounds: screen
        )
        XCTAssertTrue(cornerPlace.flippedLeft)
        XCTAssertTrue(cornerPlace.flippedAbove)
        XCTAssertLessThanOrEqual(cornerPt.x + cornerPlace.offset.x + chip.width, screen.maxX)
        XCTAssertLessThanOrEqual(cornerPt.y + cornerPlace.offset.y + chip.height, screen.maxY)
    }

    // MARK: - OverlayGeometry (Curved Arrows, Freehand Smoothing, Swoop, Stroke Compositing)

    func testCurvedArrowControlPointChoosesOpenQuadrant() {
        let canvas = CGRect(x: 0, y: 0, width: 1000, height: 800)

        // Endpoints clustered near bottom-right should bow toward top-left open space.
        let p1 = CGPoint(x: 820, y: 650)
        let p2 = CGPoint(x: 920, y: 720)
        let mid = CGPoint(x: (p1.x + p2.x) / 2, y: (p1.y + p2.y) / 2)
        let cp = OverlayGeometry.curvedArrowControlPoint(from: p1, to: p2, in: canvas)
        let distMidToCenter = hypot(mid.x - canvas.midX, mid.y - canvas.midY)
        let distCpToCenter = hypot(cp.x - canvas.midX, cp.y - canvas.midY)
        XCTAssertLessThan(distCpToCenter, distMidToCenter, "Control point should curve toward open canvas space")
    }

    func testSmoothedFreehandPathAndSwoopCurveGeometry() {
        let pts = [
            CGPoint(x: 10, y: 10),
            CGPoint(x: 40, y: 25),
            CGPoint(x: 90, y: 15),
            CGPoint(x: 130, y: 60),
        ]
        let cgPath = OverlayGeometry.smoothedCGPath(points: pts)
        XCTAssertFalse(cgPath.isEmpty)
        let box = cgPath.boundingBoxOfPath
        XCTAssertEqual(box.minX, 10, accuracy: 0.5)
        XCTAssertEqual(box.maxX, 130, accuracy: 0.5)
        XCTAssertEqual(box.minY, 10, accuracy: 0.5)
        XCTAssertEqual(box.maxY, 60, accuracy: 0.5)

        let start = CGPoint(x: 100, y: 100)
        let end = CGPoint(x: 400, y: 100)
        let atStart = OverlayGeometry.swoopPoint(from: start, to: end, progress: 0, maxBow: 16)
        let atMid = OverlayGeometry.swoopPoint(from: start, to: end, progress: 0.5, maxBow: 16)
        let atEnd = OverlayGeometry.swoopPoint(from: start, to: end, progress: 1.0, maxBow: 16)
        XCTAssertEqual(atStart.x, start.x, accuracy: 0.01)
        XCTAssertEqual(atEnd.x, end.x, accuracy: 0.01)
        XCTAssertLessThanOrEqual(abs(atMid.y - 100), 16.01)
        XCTAssertGreaterThan(abs(atMid.y - 100), 1.0)

        XCTAssertEqual(OverlayGeometry.swoopDurationSeconds(distance: 500, speed: .smooth, reduceMotion: true), 0)
        let dur = OverlayGeometry.swoopDurationSeconds(distance: 500, speed: .smooth, reduceMotion: false)
        XCTAssertGreaterThanOrEqual(dur, 0.18)
        XCTAssertLessThanOrEqual(dur, 0.42)
    }

    func testCompositeStrokesOntoSyntheticJPEGDrawsVisibleInk() throws {
        let width = 160
        let height = 120
        let cs = CGColorSpaceCreateDeviceRGB()
        let ctx = try XCTUnwrap(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(CGColor(red: 0.1, green: 0.1, blue: 0.12, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let baseImg = try XCTUnwrap(ctx.makeImage())
        let rep = NSBitmapImageRep(cgImage: baseImg)
        let baseJPEG = try XCTUnwrap(rep.representation(using: .jpeg, properties: [.compressionFactor: 0.9]))

        let stroke = ScreenPenStroke(
            points: [
                CGPoint(x: 20, y: 60),
                CGPoint(x: 80, y: 60),
                CGPoint(x: 140, y: 60),
            ],
            colorHex: "#FB923C",
            lineWidth: 6
        )
        let annotatedJPEG = try XCTUnwrap(OverlayGeometry.compositeStrokes(
            [stroke],
            ontoJPEG: baseJPEG,
            canvasSize: CGSize(width: width, height: height)
        ))
        XCTAssertNotEqual(annotatedJPEG, baseJPEG)

        // Verify center pixel along the drawn line shifted toward bright orange.
        let decoded = try XCTUnwrap(NSBitmapImageRep(data: annotatedJPEG))
        let centerColor = try XCTUnwrap(decoded.colorAt(x: 80, y: 60))
        XCTAssertGreaterThan(centerColor.redComponent, 0.5, "Expected bright stroke ink at (80, 60)")

        let thumb = OverlayGeometry.makeThumbnailJPEG(from: annotatedJPEG, maxWidth: 80)
        XCTAssertNotNil(thumb)
    }

    // MARK: - Tap vs Hold Primary Shortcut Classification

    func testHardwareGuardClassifyShortcutPressTapVsHold() {
        XCTAssertEqual(HardwareGuard.classifyShortcutPress(holdDuration: 0.0, threshold: 0.35), .tap)
        XCTAssertEqual(HardwareGuard.classifyShortcutPress(holdDuration: 0.18, threshold: 0.35), .tap)
        XCTAssertEqual(HardwareGuard.classifyShortcutPress(holdDuration: 0.349, threshold: 0.35), .tap)
        XCTAssertEqual(HardwareGuard.classifyShortcutPress(holdDuration: 0.35, threshold: 0.35), .hold)
        XCTAssertEqual(HardwareGuard.classifyShortcutPress(holdDuration: 0.90, threshold: 0.35), .hold)
    }

    // MARK: - Guarded Voice Confirmation

    func testSafetyGateGuardedVoiceDecisionStrictGuards() {
        // Must reject when Voice Mode is inactive.
        XCTAssertEqual(
            SafetyGate.evaluateGuardedVoiceDecision(
                transcript: "yes",
                voiceModeActive: false,
                speakerAudioActive: false,
                promptElapsedSeconds: 1.5
            ),
            .ignore
        )

        // Must reject when Mac speaker audio is active (echo protection).
        XCTAssertEqual(
            SafetyGate.evaluateGuardedVoiceDecision(
                transcript: "yes",
                voiceModeActive: true,
                speakerAudioActive: true,
                promptElapsedSeconds: 1.5
            ),
            .ignore
        )

        // Must reject before the 0.60 s prompt debounce window.
        XCTAssertEqual(
            SafetyGate.evaluateGuardedVoiceDecision(
                transcript: "approve",
                voiceModeActive: true,
                speakerAudioActive: false,
                promptElapsedSeconds: 0.45
            ),
            .ignore
        )

        // Accepts exact short words after debounce when speakers are silent.
        XCTAssertEqual(
            SafetyGate.evaluateGuardedVoiceDecision(
                transcript: "Yes.",
                voiceModeActive: true,
                speakerAudioActive: false,
                promptElapsedSeconds: 0.65
            ),
            .approve
        )
        XCTAssertEqual(
            SafetyGate.evaluateGuardedVoiceDecision(
                transcript: "approve",
                voiceModeActive: true,
                speakerAudioActive: false,
                promptElapsedSeconds: 1.0
            ),
            .approve
        )
        XCTAssertEqual(
            SafetyGate.evaluateGuardedVoiceDecision(
                transcript: "no",
                voiceModeActive: true,
                speakerAudioActive: false,
                promptElapsedSeconds: 0.65
            ),
            .deny
        )
        XCTAssertEqual(
            SafetyGate.evaluateGuardedVoiceDecision(
                transcript: "deny",
                voiceModeActive: true,
                speakerAudioActive: false,
                promptElapsedSeconds: 0.8
            ),
            .deny
        )
        XCTAssertEqual(
            SafetyGate.evaluateGuardedVoiceDecision(
                transcript: "cancel",
                voiceModeActive: true,
                speakerAudioActive: false,
                promptElapsedSeconds: 0.8
            ),
            .deny
        )

        // Rejects ambiguous multi-word phrases.
        XCTAssertEqual(
            SafetyGate.evaluateGuardedVoiceDecision(
                transcript: "yes maybe later",
                voiceModeActive: true,
                speakerAudioActive: false,
                promptElapsedSeconds: 1.2
            ),
            .ignore
        )
        XCTAssertEqual(
            SafetyGate.evaluateGuardedVoiceDecision(
                transcript: "do not approve",
                voiceModeActive: true,
                speakerAudioActive: false,
                promptElapsedSeconds: 1.2
            ),
            .ignore
        )
    }

    // MARK: - RuntimeState Timeline, Blocker, Type-Over & Attached Image State

    @MainActor
    func testRuntimeStateTimelineBlockerTypeOverAndAttachedImageTransitions() {
        let state = RuntimeState.shared
        defer {
            state.clearStepTimeline()
            state.clearBlocker()
            state.dismissPillInput(clearDraft: true)
            state.hideOverlayCursor(immediate: true)
            state.clearLiveTranscript()
            state.phase = .idle
        }

        // Timeline transitions
        state.beginStepTimeline(labels: ["Focus app", "Click Save"])
        XCTAssertEqual(state.stepTimeline.count, 2)
        XCTAssertEqual(state.stepTimeline[0].status, .pending)
        state.appendOrUpdateTimelineStep(id: "s1", label: "Click Save", status: .running)
        XCTAssertTrue(state.stepTimeline.contains(where: { $0.id == "s1" && $0.status == .running }))
        state.appendOrUpdateTimelineStep(id: "s1", label: "Click Save", status: .done, durationMs: 45)
        XCTAssertTrue(state.stepTimeline.contains(where: { $0.id == "s1" && $0.status == .done && $0.durationMs == 45 }))
        state.finishStepTimeline()
        XCTAssertNotNil(state.stepTimelineFinishedAt)

        // Blocker card transitions
        let blocker = BlockerCardState(
            title: "Element Not Found",
            reason: "Could not locate Submit button.",
            actions: [.retry, .switchToGuide, .cancel],
            failedPrompt: "click submit"
        )
        state.showBlocker(blocker)
        XCTAssertEqual(state.blockerCard?.title, "Element Not Found")
        XCTAssertEqual(state.blockerCard?.actions.count, 3)
        state.clearBlocker()
        XCTAssertNil(state.blockerCard)

        // Live transcript committed + interim split
        state.setLiveTranscript(committed: "open safari", interim: "and search")
        XCTAssertEqual(state.committedTranscript, "open safari")
        XCTAssertEqual(state.interimTranscript, "and search")
        XCTAssertEqual(state.liveTranscript, "open safari and search")

        // Type-over from .complete state + attached image draft
        state.markCommandCompleted(durationSeconds: 0.42, status: "Done")
        XCTAssertEqual(state.phase, .complete)
        XCTAssertEqual(state.lastCommandDurationSeconds ?? 0, 0.42, accuracy: 0.001)
        XCTAssertTrue(state.supportsTypeOver)

        state.beginTypeOver(character: "o")
        XCTAssertTrue(state.isPillInputActive)
        XCTAssertEqual(state.pillDraftText, "o")

        let draft = AttachedImageDraft(
            jpegData: Data([0xFF, 0xD8, 0xFF]),
            label: "Image attached",
            pixelWidth: 320,
            pixelHeight: 180
        )
        state.setAttachedImage(draft)
        XCTAssertEqual(state.attachedImage?.label, "Image attached")
        state.dismissPillInput(clearDraft: true)
        XCTAssertFalse(state.isPillInputActive)
        XCTAssertEqual(state.pillDraftText, "")
        XCTAssertNil(state.attachedImage)

        // Drag trail capped at 20 points while agent action guard is active
        HardwareGuard.shared.clearFlags()
        let actToken = HardwareGuard.shared.beginAgentActing()
        defer {
            HardwareGuard.shared.endAgentActing(token: actToken)
            HardwareGuard.shared.clearFlags()
        }
        state.config.showCursorOverlay = true
        for i in 0..<25 {
            state.moveOverlayCursor(
                to: CGPoint(x: Double(i * 10), y: 200),
                action: .drag,
                isBackgroundGhost: true,
                appendDragTrail: true
            )
        }
        XCTAssertEqual(state.cursorDragTrail.count, 20)
        XCTAssertTrue(state.cursorIsBackgroundGhost)
    }
}
