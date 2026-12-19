import AppKit
import CoreGraphics
import SwiftUI

private final class ScreenPenPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
private final class ScreenPenModel: ObservableObject {
    @Published var strokes: [ScreenPenStroke] = []
    @Published var activePoints: [CGPoint] = []
    @Published var isCapturing: Bool = false

    func commitActiveStroke() {
        guard activePoints.count >= 2 else {
            activePoints = []
            return
        }
        strokes.append(ScreenPenStroke(points: activePoints, colorHex: "#38BDF8", lineWidth: 4.5))
        activePoints = []
    }

    func undo() {
        if !activePoints.isEmpty {
            activePoints = []
        } else if !strokes.isEmpty {
            strokes.removeLast()
        }
    }

    func clear() {
        activePoints = []
        strokes = []
    }
}

/// Interactive Screen-Pen overlay ("Circle What You Mean") allocated only while active and closed immediately on exit.
@MainActor
public final class ScreenPenOverlayController {
    public static let shared = ScreenPenOverlayController()

    private var panel: ScreenPenPanel?
    private let model = ScreenPenModel()
    private var keyMonitor: Any?
    private var cursorPushed = false
    private var activeScreenCGFrame: CGRect = .zero

    private init() {}

    public var hasAllocatedPanel: Bool { panel != nil }

    public func toggle() {
        if panel != nil || RuntimeState.shared.isScreenPenActive {
            deactivate()
        } else {
            activate()
        }
    }

    public func activate() {
        if panel != nil { return }
        guard let screen = screenContainingCursor() ?? NSScreen.main ?? NSScreen.screens.first else { return }
        let primaryH = NSScreen.screens.first?.frame.height ?? screen.frame.height
        let cgY = primaryH - (screen.frame.origin.y + screen.frame.height)
        activeScreenCGFrame = CGRect(
            x: screen.frame.origin.x,
            y: cgY,
            width: screen.frame.width,
            height: screen.frame.height
        )

        model.clear()
        model.isCapturing = false
        RuntimeState.shared.isScreenPenActive = true

        let p = ScreenPenPanel(
            contentRect: screen.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.isReleasedWhenClosed = false
        p.hidesOnDeactivate = false
        p.ignoresMouseEvents = false
        p.level = .screenSaver
        p.sharingType = .none
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]

        let root = ScreenPenCanvasView(
            model: model,
            onUseRegion: { [weak self] in self?.confirmAndCapture() },
            onCancel: { [weak self] in self?.deactivate() }
        )
        p.contentView = FirstMouseHostingView(rootView: root)
        panel = p

        if !cursorPushed {
            NSCursor.crosshair.push()
            cursorPushed = true
        }

        installKeyMonitor()
        p.orderFrontRegardless()
        p.makeKey()
    }

    public func deactivate() {
        if let mon = keyMonitor {
            NSEvent.removeMonitor(mon)
            keyMonitor = nil
        }
        if cursorPushed {
            NSCursor.pop()
            cursorPushed = false
        }
        if let existing = panel {
            existing.ignoresMouseEvents = true
            existing.orderOut(nil)
            existing.close()
            panel = nil
        }
        model.clear()
        model.isCapturing = false
        RuntimeState.shared.isScreenPenActive = false
    }

    private func installKeyMonitor() {
        if let mon = keyMonitor {
            NSEvent.removeMonitor(mon)
        }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.panel != nil else { return event }
            if event.keyCode == 53 {
                self.deactivate()
                return nil
            }
            if event.keyCode == 36 || event.keyCode == 76 {
                self.confirmAndCapture()
                return nil
            }
            if event.modifierFlags.contains(.command),
               event.charactersIgnoringModifiers?.lowercased() == "z" {
                self.model.undo()
                return nil
            }
            return event
        }
    }

    private func confirmAndCapture() {
        guard !model.isCapturing else { return }
        model.commitActiveStroke()
        let capturedStrokes = model.strokes
        guard !capturedStrokes.isEmpty else {
            deactivate()
            return
        }
        let canvasSize = activeScreenCGFrame.size
        let centerPoint = CGPoint(x: activeScreenCGFrame.midX, y: activeScreenCGFrame.midY)
        model.isCapturing = true

        // Close the pen window first so neither the canvas nor toolbar appears in the captured frame.
        deactivate()

        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 65_000_000)
            await Self.captureRedactedAndAttach(
                strokes: capturedStrokes,
                canvasSize: canvasSize,
                nearPoint: centerPoint
            )
        }
    }

    private static func captureRedactedAndAttach(
        strokes: [ScreenPenStroke],
        canvasSize: CGSize,
        nearPoint: CGPoint
    ) async {
        let cfg = RuntimeState.shared.config
        let excluded = cfg.excludedAppSet
        let privateBundle = cfg.isPrivateModeActive ? cfg.validatedPrivateBundleID : nil

        guard let raw = try? await ScreenStream.shared.captureLatest(
            excludedApps: excluded,
            privateAppBundleID: privateBundle,
            requirePrivateApp: cfg.isPrivateModeActive,
            nearPoint: nearPoint,
            maxAgeSeconds: 0.15
        ) else {
            RuntimeState.shared.showBlocker(BlockerCardState(
                title: "Screen Capture Needed",
                reason: "Could not capture the screen for Screen-Pen. Check Screen Recording permission in System Settings.",
                actions: [.openSystemPrivacy(pane: "Privacy_ScreenCapture"), .openSettings(tab: "control"), .cancel]
            ))
            SoundFeedback.play(.error)
            return
        }

        // Fail closed through the full PrivacyShield redaction pipeline before compositing strokes.
        let visibleSecure = AccessibilityTree.shared.collectAllVisibleSecureFieldRects(
            in: raw.logicalBounds,
            excludedApps: excluded
        )
        if cfg.privacyShieldEnabled && !visibleSecure.coverageComplete {
            RuntimeState.shared.showReply(
                title: "Screen-Pen Suppressed",
                body: "Privacy Shield could not verify all visible windows for redaction.",
                accentHex: "#F59E0B",
                autoHideSeconds: 5,
                isError: true
            )
            SoundFeedback.play(.error)
            return
        }

        let secretRects: [CGRect]
        if cfg.privacyShieldEnabled {
            guard let obs = try? OCREngine.shared.recognizeThrowing(in: raw.image, accurate: false) else {
                RuntimeState.shared.showReply(
                    title: "Screen-Pen Suppressed",
                    body: "Privacy Shield OCR redaction could not complete.",
                    accentHex: "#F59E0B",
                    autoHideSeconds: 5,
                    isError: true
                )
                SoundFeedback.play(.error)
                return
            }
            secretRects = PrivacyShield.fullFrameSecretLogicalRects(from: obs, logicalBounds: raw.logicalBounds)
        } else {
            secretRects = []
        }

        guard let rendered = FrameRenderer.render(
            image: raw.image,
            logicalBounds: raw.logicalBounds,
            secureFieldLogicalRects: visibleSecure.rects,
            additionalSensitiveLogicalRects: secretRects,
            privacyShieldEnabled: cfg.privacyShieldEnabled,
            maxWidth: 1280,
            jpegQuality: 0.78
        ),
        let composited = OverlayGeometry.compositeStrokes(
            strokes,
            ontoJPEG: rendered.frame.jpegData,
            canvasSize: canvasSize
        ) else {
            SoundFeedback.play(.error)
            return
        }

        let thumb = OverlayGeometry.makeThumbnailJPEG(from: composited)
        RuntimeState.shared.setRedactedThumbnail(thumb)

        if LiveSessionManager.shared.isRunning {
            await LiveSessionManager.shared.sendAnnotatedFrame(
                jpegData: composited,
                caption: "Focus on the circled region in this screen image."
            )
            SoundFeedback.play(.complete)
            return
        }

        let draft = AttachedImageDraft(
            jpegData: composited,
            label: "Region circled",
            pixelWidth: rendered.frame.encodedWidth,
            pixelHeight: rendered.frame.encodedHeight,
            isScreenPen: true
        )
        RuntimeState.shared.setAttachedImage(draft)
        StatusPillController.shared.openInput()
        SoundFeedback.play(.approved)
    }

    private func screenContainingCursor() -> NSScreen? {
        let screens = NSScreen.screens
        guard let primary = screens.first ?? NSScreen.main else { return nil }
        let primaryH = primary.frame.height
        let pt = InputDriver.shared.currentMouseLocation()
        for screen in screens {
            let cgFrame = AccessibilityTree.appKitVisibleFrameToAXRect(
                visibleFrame: screen.frame,
                primaryScreenHeight: primaryH
            )
            if cgFrame.contains(pt) { return screen }
        }
        return NSScreen.main ?? primary
    }
}

private struct ScreenPenCanvasView: View {
    @ObservedObject var model: ScreenPenModel
    let onUseRegion: () -> Void
    let onCancel: () -> Void

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.black.opacity(0.06)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 1, coordinateSpace: .local)
                        .onChanged { value in
                            if model.activePoints.isEmpty {
                                model.activePoints.append(value.startLocation)
                            }
                            if let last = model.activePoints.last {
                                if hypot(value.location.x - last.x, value.location.y - last.y) >= 2.5 {
                                    model.activePoints.append(value.location)
                                }
                            } else {
                                model.activePoints.append(value.location)
                            }
                        }
                        .onEnded { _ in
                            model.commitActiveStroke()
                        }
                )

            ForEach(model.strokes) { stroke in
                strokeShape(points: stroke.points, color: Color(hex: stroke.colorHex), lineWidth: stroke.lineWidth)
            }
            if model.activePoints.count >= 2 {
                strokeShape(points: model.activePoints, color: GliderPalette.cyanBright, lineWidth: 4.5)
            }

            floatingToolbar
                .padding(.bottom, 86)
        }
        .ignoresSafeArea()
    }

    private func strokeShape(points: [CGPoint], color: Color, lineWidth: CGFloat) -> some View {
        OverlayGeometry.smoothedPath(points: points)
            .stroke(color, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round))
            .shadow(color: Color.black.opacity(0.45), radius: 3, y: 1)
            .shadow(color: Color.white.opacity(0.45), radius: 1.5)
            .allowsHitTesting(false)
    }

    private var floatingToolbar: some View {
        HStack(spacing: 8) {
            Image(systemName: "pencil.tip.crop.circle")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(GliderPalette.cyan)
            Text("Circle a region")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.primary)

            Divider().frame(height: 16)

            toolbarButton("Undo", disabled: model.strokes.isEmpty && model.activePoints.isEmpty) {
                model.undo()
            }
            toolbarButton("Clear", disabled: model.strokes.isEmpty && model.activePoints.isEmpty) {
                model.clear()
            }

            Button(action: onUseRegion) {
                Text("Use Region")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(model.strokes.isEmpty ? Color.secondary.opacity(0.4) : GliderPalette.cyan))
            }
            .buttonStyle(.plain)
            .disabled(model.strokes.isEmpty)

            toolbarButton("Cancel", disabled: false) {
                onCancel()
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .gliderGlassCapsule(accentColor: GliderPalette.cyan, accentLineWidth: 1.2)
    }

    private func toolbarButton(_ title: String, disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(disabled ? .tertiary : .primary)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Capsule().fill(Color.primary.opacity(disabled ? 0.04 : 0.10)))
        }
        .buttonStyle(.plain)
        .disabled(disabled)
    }
}
