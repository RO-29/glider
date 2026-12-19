import AppKit
import Combine
import SwiftUI

private final class PassthroughOverlayPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private final class InteractiveReplyPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private final class TransparentOverlayHostingView<Content: View>: NSHostingView<Content> {
    override var isOpaque: Bool { false }

    required init(rootView: Content) {
        super.init(rootView: rootView)
        enforceTransparentBacking()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        enforceTransparentBacking()
    }

    override func layout() {
        super.layout()
        enforceTransparentBacking()
    }

    private func enforceTransparentBacking() {
        wantsLayer = true
        layer?.isOpaque = false
        layer?.backgroundColor = NSColor.clear.cgColor
    }
}

@MainActor
private final class CursorRenderModel: ObservableObject {
    @Published var chipFlippedLeft: Bool = false
    @Published var chipFlippedAbove: Bool = false
    @Published var tipInPanel: CGPoint = CGPoint(x: 34, y: 34)
}

/// Action-aware swooping ghost cursor panel allocated only while visible and closed on idle.
@MainActor
public final class AgentCursorOverlayController {
    public static let shared = AgentCursorOverlayController()

    private var panel: PassthroughOverlayPanel?
    private let renderModel = CursorRenderModel()
    private var cancellables: Set<AnyCancellable> = []
    private var swoopTimer: Timer?
    private var currentRenderedPoint: CGPoint?
    private var swoopStartPoint: CGPoint = .zero
    private var swoopEndPoint: CGPoint = .zero
    private var swoopStartTime: CFAbsoluteTime = 0
    private var swoopDuration: Double = 0

    private static let panelWidth: CGFloat = 264
    private static let panelHeight: CGFloat = 112
    private static let estimatedChipSize = CGSize(width: 170, height: 30)

    private init() {}

    public var hasAllocatedPanel: Bool { panel != nil }

    public func start(state: RuntimeState = .shared) {
        Publishers.CombineLatest4(
            state.$cursorVisible,
            state.$cursorPoint,
            state.$clickPulseId,
            state.$cursorAction
        )
        .combineLatest(state.$cursorIsBackgroundGhost)
        .receive(on: RunLoop.main)
        .sink { [weak self] nested, _ in
            let (visible, pt, _, _) = nested
            self?.sync(visible: visible, point: pt, state: state)
        }
        .store(in: &cancellables)
    }

    private func sync(visible: Bool, point: CGPoint, state: RuntimeState) {
        guard visible else {
            swoopTimer?.invalidate()
            swoopTimer = nil
            currentRenderedPoint = nil
            if let existing = panel {
                existing.orderOut(nil)
                existing.close()
                panel = nil
            }
            return
        }

        let p = ensurePanel(state: state)
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let origin = currentRenderedPoint ?? point
        let dist = hypot(point.x - origin.x, point.y - origin.y)
        let duration = OverlayGeometry.swoopDurationSeconds(
            distance: dist,
            speed: state.config.cursorSpeed,
            reduceMotion: reduceMotion
        )

        if duration <= 0.001 || currentRenderedPoint == nil {
            swoopTimer?.invalidate()
            swoopTimer = nil
            currentRenderedPoint = point
            applyFrame(for: point, on: p)
            p.orderFrontRegardless()
            return
        }

        swoopStartPoint = origin
        swoopEndPoint = point
        swoopStartTime = CFAbsoluteTimeGetCurrent()
        swoopDuration = duration

        if swoopTimer == nil {
            swoopTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    self?.tickSwoop()
                }
            }
        }
        p.orderFrontRegardless()
    }

    private func tickSwoop() {
        guard let p = panel else {
            swoopTimer?.invalidate()
            swoopTimer = nil
            return
        }
        let elapsed = CFAbsoluteTimeGetCurrent() - swoopStartTime
        let progress = swoopDuration > 0 ? min(1.0, max(0.0, elapsed / swoopDuration)) : 1.0
        let pt = OverlayGeometry.swoopPoint(
            from: swoopStartPoint,
            to: swoopEndPoint,
            progress: CGFloat(progress),
            maxBow: 16.0
        )
        currentRenderedPoint = pt
        applyFrame(for: pt, on: p)
        if progress >= 1.0 {
            swoopTimer?.invalidate()
            swoopTimer = nil
        }
    }

    private func applyFrame(for point: CGPoint, on panel: NSPanel) {
        let screens = NSScreen.screens
        let primaryH = screens.first?.frame.height ?? NSScreen.main?.frame.height ?? 900
        let screenBounds = screenCGBounds(containing: point, screens: screens, primaryH: primaryH)
        let placement = AgentCursorState.chipPlacement(
            cursorPoint: point,
            chipSize: Self.estimatedChipSize,
            screenBounds: screenBounds
        )
        let tipX: CGFloat = placement.flippedLeft ? (Self.panelWidth - 36) : 36
        let tipY: CGFloat = placement.flippedAbove ? (Self.panelHeight - 36) : 36
        renderModel.chipFlippedLeft = placement.flippedLeft
        renderModel.chipFlippedAbove = placement.flippedAbove
        renderModel.tipInPanel = CGPoint(x: tipX, y: tipY)

        let panelCGOriginX = point.x - tipX
        let panelCGOriginY = point.y - tipY
        let appKitY = primaryH - (panelCGOriginY + Self.panelHeight)
        panel.setFrame(
            NSRect(x: panelCGOriginX, y: appKitY, width: Self.panelWidth, height: Self.panelHeight),
            display: true,
            animate: false
        )
    }

    private func screenCGBounds(containing point: CGPoint, screens: [NSScreen], primaryH: CGFloat) -> CGRect {
        for screen in screens {
            let y = primaryH - (screen.frame.origin.y + screen.frame.height)
            let rect = CGRect(x: screen.frame.origin.x, y: y, width: screen.frame.width, height: screen.frame.height)
            if rect.contains(point) { return rect }
        }
        return CGDisplayBounds(CGMainDisplayID())
    }

    private func ensurePanel(state: RuntimeState) -> PassthroughOverlayPanel {
        if let panel { return panel }
        let p = PassthroughOverlayPanel(
            contentRect: NSRect(x: 0, y: 0, width: Self.panelWidth, height: Self.panelHeight),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.isReleasedWhenClosed = false
        p.hidesOnDeactivate = false
        p.ignoresMouseEvents = true
        p.level = .popUpMenu
        p.sharingType = .none
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        p.contentView = TransparentOverlayHostingView(
            rootView: FloatingCursorRootView(state: state, renderModel: renderModel)
        )
        panel = p
        return p
    }
}

private struct FloatingCursorRootView: View {
    @ObservedObject var state: RuntimeState
    @ObservedObject var renderModel: CursorRenderModel

    var body: some View {
        ZStack(alignment: .topLeading) {
            if state.cursorVisible {
                AgentCursorView(
                    localPoint: renderModel.tipInPanel,
                    clickPulseId: state.clickPulseId,
                    action: state.cursorAction,
                    isBackgroundGhost: state.cursorIsBackgroundGhost,
                    flippedLeft: renderModel.chipFlippedLeft,
                    flippedAbove: renderModel.chipFlippedAbove
                )
            }
        }
        .frame(width: 264, height: 112, alignment: .topLeading)
        .allowsHitTesting(false)
    }
}

@MainActor
public final class OverlayCanvasController {
    public static let shared = OverlayCanvasController()

    private var panels: [CGDirectDisplayID: PassthroughOverlayPanel] = [:]
    private var cancellables: Set<AnyCancellable> = []

    private init() {}

    public var allocatedPanelCount: Int { panels.count }

    public func start(state: RuntimeState = .shared) {
        // Never allocate full-screen or idle overlay panels at startup; build bounded panels only while active.
        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.syncPanels(state: state)
            }
            .store(in: &cancellables)

        Publishers.CombineLatest4(
            state.$annotations,
            state.$guideSteps,
            state.$pendingConfirmation,
            state.$guideIndex
        )
        .combineLatest(state.$cursorTargetRect, state.$cursorDragTrail)
        .receive(on: RunLoop.main)
        .sink { [weak self] _, _, _ in
            self?.syncPanels(state: state)
        }
        .store(in: &cancellables)
    }

    public nonisolated static func boundedOverlayRect(
        annotations: [OverlayAnnotation],
        guideStep: GuideStep?,
        pendingTargetRect: CGRect?,
        displayBounds: CGRect,
        cursorTargetRect: CGRect? = nil,
        cursorDragTrail: [CGPoint] = []
    ) -> CGRect? {
        let clampedDisplay = displayBounds.insetBy(dx: 2, dy: 2)
        guard clampedDisplay.width > 16, clampedDisplay.height > 16 else { return nil }

        var unionRect: CGRect = .null

        for item in annotations {
            var itemRect = item.rect.cgRect
            if itemRect.width < 8 || itemRect.height < 8 {
                itemRect = CGRect(
                    x: itemRect.origin.x - 12,
                    y: itemRect.origin.y - 12,
                    width: max(24, itemRect.width),
                    height: max(24, itemRect.height)
                )
            }
            if let end = item.endPoint?.cgPoint {
                let endBox = CGRect(x: end.x - 16, y: end.y - 16, width: 32, height: 32)
                itemRect = itemRect.union(endBox)
            }
            if let pts = item.points, !pts.isEmpty {
                for p in pts {
                    itemRect = itemRect.union(CGRect(x: p.x - 12, y: p.y - 12, width: 24, height: 24))
                }
            }
            if itemRect.intersects(displayBounds) {
                let padded = itemRect.insetBy(dx: -180, dy: -76)
                unionRect = unionRect.isNull ? padded : unionRect.union(padded)
            }
        }

        if let pending = pendingTargetRect, pending.intersects(displayBounds) {
            let padded = pending.insetBy(dx: -48, dy: -48)
            unionRect = unionRect.isNull ? padded : unionRect.union(padded)
        }

        if let target = cursorTargetRect, target.intersects(displayBounds) {
            let padded = target.insetBy(dx: -24, dy: -24)
            unionRect = unionRect.isNull ? padded : unionRect.union(padded)
        }

        if cursorDragTrail.count >= 2 {
            var trailRect: CGRect = .null
            for pt in cursorDragTrail {
                let box = CGRect(x: pt.x - 14, y: pt.y - 14, width: 28, height: 28)
                trailRect = trailRect.isNull ? box : trailRect.union(box)
            }
            if !trailRect.isNull && trailRect.intersects(displayBounds) {
                unionRect = unionRect.isNull ? trailRect : unionRect.union(trailRect)
            }
        }

        if let guide = guideStep {
            let gRect = guide.targetRect.cgRect
            if gRect.intersects(displayBounds) {
                let padded = gRect.insetBy(dx: -190, dy: -110)
                unionRect = unionRect.isNull ? padded : unionRect.union(padded)
            }
        }

        guard !unionRect.isNull else { return nil }
        let clipped = unionRect.intersection(clampedDisplay)
        guard !clipped.isNull, clipped.width >= 16, clipped.height >= 16 else { return nil }
        return CGRect(
            x: floor(clipped.origin.x),
            y: floor(clipped.origin.y),
            width: ceil(clipped.width),
            height: ceil(clipped.height)
        )
    }

    public func closeAllPanels() {
        for panel in panels.values {
            panel.orderOut(nil)
            panel.close()
        }
        panels.removeAll()
    }

    public func syncPanels(state: RuntimeState) {
        let anns = state.annotations
        let activeGuide = state.activeGuideStep
        let pendingRect = state.pendingConfirmation?.targetRect?.cgRect
        let targetRect = state.cursorTargetRect
        let dragTrail = state.cursorDragTrail
        guard !anns.isEmpty || activeGuide != nil || pendingRect != nil || targetRect != nil || dragTrail.count >= 2 else {
            closeAllPanels()
            return
        }

        closeAllPanels()

        let screens = NSScreen.screens
        let primaryScreen = screens.first ?? NSScreen.main
        let primaryHeight = primaryScreen?.frame.height ?? 900
        for screen in screens {
            guard let idNum = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { continue }
            let displayID = CGDirectDisplayID(idNum.uint32Value)
            let displayOriginY = primaryHeight - (screen.frame.origin.y + screen.frame.height)
            let displayCGFrame = CGRect(x: screen.frame.origin.x, y: displayOriginY, width: screen.frame.width, height: screen.frame.height)

            guard let activeCGRect = Self.boundedOverlayRect(
                annotations: anns,
                guideStep: activeGuide,
                pendingTargetRect: pendingRect,
                displayBounds: displayCGFrame,
                cursorTargetRect: targetRect,
                cursorDragTrail: dragTrail
            ) else {
                continue
            }

            let appKitY = primaryHeight - (activeCGRect.origin.y + activeCGRect.height)
            let panelFrame = NSRect(x: activeCGRect.origin.x, y: appKitY, width: activeCGRect.width, height: activeCGRect.height)

            let panel = PassthroughOverlayPanel(
                contentRect: panelFrame,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = false
            panel.isReleasedWhenClosed = false
            panel.hidesOnDeactivate = false
            panel.ignoresMouseEvents = true
            panel.level = .popUpMenu
            panel.sharingType = .none
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
            panel.contentView = TransparentOverlayHostingView(rootView: OverlayCanvasView(state: state, screenCGFrame: activeCGRect))
            panel.orderFrontRegardless()
            panels[displayID] = panel
        }
    }
}

/// Anchored grow-upward Activity, Reply, and Blocker Recovery card positioned directly above StatusPill.
@MainActor
public final class ReplyPanelController {
    public static let shared = ReplyPanelController()

    private var panel: InteractiveReplyPanel?
    private var hostingView: FirstMouseHostingView<InteractiveReplyCardView>?
    private var cancellables: Set<AnyCancellable> = []

    private init() {}

    public var hasAllocatedPanel: Bool { panel != nil }

    public func start(state: RuntimeState = .shared) {
        Publishers.CombineLatest4(
            state.$replyTitle,
            state.$replyBody,
            state.$blockerCard,
            state.$stepTimeline
        )
        .combineLatest(state.$isStreamingReply, state.$phase, state.$lastRedactedThumbnailJPEG)
        .receive(on: RunLoop.main)
        .sink { [weak self] _, _, _, _ in
            self?.sync(visible: Self.shouldShowCard(for: state), state: state)
        }
        .store(in: &cancellables)

        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.repositionIfVisible()
            }
            .store(in: &cancellables)
    }

    public func repositionIfVisible() {
        guard let p = panel, p.isVisible else { return }
        positionPanel(p)
    }

    private static func shouldShowCard(for state: RuntimeState) -> Bool {
        if state.blockerCard != nil { return true }
        if !state.replyBody.isEmpty { return true }
        if !state.stepTimeline.isEmpty && (state.phase == .acting || state.phase == .thinking || state.isStreamingReply) {
            return true
        }
        return false
    }

    private func sync(visible: Bool, state: RuntimeState) {
        guard visible else {
            if let existing = panel {
                existing.orderOut(nil)
                existing.close()
                hostingView = nil
                panel = nil
            }
            HardwareGuard.shared.setProtectedOverlayFrame(nil, id: "reply_panel")
            return
        }
        let p = ensurePanel(state: state)
        positionPanel(p)
        p.orderFrontRegardless()
    }

    private func ensurePanel(state: RuntimeState) -> InteractiveReplyPanel {
        if let panel { return panel }
        let p = InteractiveReplyPanel(
            contentRect: NSRect(x: 0, y: 0, width: 484, height: 140),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.isReleasedWhenClosed = false
        p.hidesOnDeactivate = false
        p.level = .screenSaver
        p.sharingType = .none
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        let hv = FirstMouseHostingView(rootView: InteractiveReplyCardView(state: state))
        hv.autoresizingMask = [.width, .height]
        hv.sizingOptions = []
        p.contentView = hv
        hostingView = hv
        panel = p
        return p
    }

    private func targetScreen() -> NSScreen? {
        if let pillFrame = StatusPillController.shared.currentAppKitFrame {
            for screen in NSScreen.screens where screen.frame.intersects(pillFrame) {
                return screen
            }
        }
        let screens = NSScreen.screens
        guard let primary = screens.first ?? NSScreen.main else { return nil }
        let primaryH = primary.frame.height
        let cursor = InputDriver.shared.currentMouseLocation()
        for screen in screens {
            let cgFrame = AccessibilityTree.appKitVisibleFrameToAXRect(visibleFrame: screen.frame, primaryScreenHeight: primaryH)
            if cgFrame.contains(cursor) { return screen }
        }
        return NSScreen.main ?? primary
    }

    private func positionPanel(_ panel: NSPanel) {
        guard let screen = targetScreen() else { return }
        let primaryH = NSScreen.screens.first?.frame.height ?? screen.frame.height
        let width: CGFloat = min(484, max(320, screen.visibleFrame.width - 32))
        let maxHeight: CGFloat = min(380, max(160, screen.visibleFrame.height - 140))
        var height: CGFloat = 120
        if let hv = hostingView {
            hv.frame = NSRect(x: 0, y: 0, width: width, height: maxHeight)
            hv.layoutSubtreeIfNeeded()
            let fit = hv.fittingSize
            if fit.height.isFinite && fit.height > 44 {
                height = min(maxHeight, max(78, ceil(fit.height)))
            }
        }

        let pillFrame = StatusPillController.shared.currentAppKitFrame
        let centerX = pillFrame?.midX ?? screen.visibleFrame.midX
        let baseY = (pillFrame?.maxY ?? (screen.visibleFrame.minY + 74)) + 10
        let clampedX = min(
            screen.visibleFrame.maxX - width - 12,
            max(screen.visibleFrame.minX + 12, centerX - width * 0.5)
        )
        let clampedY = min(
            screen.visibleFrame.maxY - height - 12,
            max(screen.visibleFrame.minY + 12, baseY)
        )

        panel.setFrame(NSRect(x: clampedX, y: clampedY, width: width, height: height), display: true, animate: false)
        if let hv = hostingView {
            hv.frame = NSRect(x: 0, y: 0, width: width, height: height)
            hv.layoutSubtreeIfNeeded()
        }
        let actual = panel.frame
        let cgFrame = CGRect(x: actual.origin.x, y: primaryH - actual.maxY, width: actual.width, height: actual.height)
        HardwareGuard.shared.setProtectedOverlayFrame(cgFrame, id: "reply_panel")
    }
}

private struct OverlayCanvasView: View {
    @ObservedObject var state: RuntimeState
    let screenCGFrame: CGRect

    var body: some View {
        let localBounds = CGRect(origin: .zero, size: screenCGFrame.size)

        ZStack(alignment: .topLeading) {
            // Brief pulsing pre-click target highlight for agent clicks.
            if let targetRect = state.cursorTargetRect {
                let r = toLocal(targetRect)
                if r.intersects(localBounds) {
                    PulsingTargetRectView(rect: r, accent: state.cursorIsBackgroundGhost ? GliderPalette.violet : GliderPalette.cyanBright)
                }
            }

            // Fading drag trail when the agent drags items across screen.
            if state.cursorDragTrail.count >= 2 {
                let localTrail = state.cursorDragTrail.map { toLocal($0) }
                DragTrailView(points: localTrail)
            }

            ForEach(state.annotations) { item in
                let r = toLocal(item.rect.cgRect)
                let end = item.endPoint.map { toLocal($0.cgPoint) }
                let localPts = item.points?.map { toLocal($0.cgPoint) }
                let visible = r.intersects(localBounds)
                    || (end.map { localBounds.contains($0) } ?? false)
                    || (localPts?.contains(where: { localBounds.contains($0) }) ?? false)
                if visible {
                    AnnotationItemView(
                        item: item,
                        localRect: r,
                        localEnd: end,
                        localPoints: localPts,
                        screenSize: screenCGFrame.size
                    )
                }
            }

            if let targetRect = state.pendingConfirmation?.targetRect?.cgRect {
                let r = toLocal(targetRect)
                if r.intersects(localBounds) {
                    RoundedRectangle(cornerRadius: 10)
                        .stroke(GliderPalette.amber, style: StrokeStyle(lineWidth: 3, dash: [6, 4]))
                        .background(RoundedRectangle(cornerRadius: 10).fill(GliderPalette.amber.opacity(0.12)))
                        .shadow(color: Color.black.opacity(0.42), radius: 4, y: 1)
                        .shadow(color: GliderPalette.amber.opacity(0.70), radius: 8)
                        .frame(width: max(20, r.width + 12), height: max(20, r.height + 12))
                        .position(x: r.midX, y: r.midY)
                }
            }

            if let guide = state.activeGuideStep {
                let rect = toLocal(guide.targetRect.cgRect)
                if rect.intersects(localBounds) {
                    GuideStepHighlightView(
                        step: guide,
                        index: state.guideIndex + 1,
                        total: state.guideSteps.count,
                        localRect: rect,
                        screenSize: screenCGFrame.size
                    )
                }
            }
        }
        .frame(width: screenCGFrame.width, height: screenCGFrame.height, alignment: .topLeading)
        .allowsHitTesting(false)
    }

    private func toLocal(_ rect: CGRect) -> CGRect {
        CGRect(
            x: rect.origin.x - screenCGFrame.origin.x,
            y: rect.origin.y - screenCGFrame.origin.y,
            width: rect.width,
            height: rect.height
        )
    }

    private func toLocal(_ pt: CGPoint) -> CGPoint {
        CGPoint(x: pt.x - screenCGFrame.origin.x, y: pt.y - screenCGFrame.origin.y)
    }
}

private struct PulsingTargetRectView: View {
    let rect: CGRect
    let accent: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulse = false

    var body: some View {
        RoundedRectangle(cornerRadius: 8)
            .stroke(accent, lineWidth: 2.2)
            .background(RoundedRectangle(cornerRadius: 8).fill(accent.opacity(pulse ? 0.16 : 0.08)))
            .scaleEffect(pulse && !reduceMotion ? 1.04 : 1.0)
            .shadow(color: Color.black.opacity(0.35), radius: 3, y: 1)
            .shadow(color: Color.white.opacity(0.35), radius: 1.5)
            .frame(width: max(18, rect.width + 8), height: max(18, rect.height + 8))
            .position(x: rect.midX, y: rect.midY)
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.easeInOut(duration: 0.28).repeatCount(2, autoreverses: true)) {
                    pulse = true
                }
            }
    }
}

private struct DragTrailView: View {
    let points: [CGPoint]

    var body: some View {
        Canvas { ctx, _ in
            guard points.count >= 2 else { return }
            let count = points.count
            for i in 1..<count {
                let frac = Double(i) / Double(count)
                var seg = Path()
                seg.move(to: points[i - 1])
                seg.addLine(to: points[i])
                ctx.stroke(
                    seg,
                    with: .color(GliderPalette.cyanBright.opacity(0.15 + frac * 0.65)),
                    style: StrokeStyle(lineWidth: 2.0 + CGFloat(frac) * 2.5, lineCap: .round)
                )
            }
        }
    }
}

private func clampedChipPosition(anchorX: CGFloat, preferredY: CGFloat, fallbackY: CGFloat, halfWidth: CGFloat, screenSize: CGSize) -> CGPoint {
    let minX = min(screenSize.width * 0.5, halfWidth + 14)
    let maxX = max(minX, screenSize.width - halfWidth - 14)
    let x = min(maxX, max(minX, anchorX))
    let y = preferredY >= 34 ? min(screenSize.height - 34, preferredY) : min(screenSize.height - 34, max(34, fallbackY))
    return CGPoint(x: x, y: y)
}

private struct AnnotationItemView: View {
    let item: OverlayAnnotation
    let localRect: CGRect
    let localEnd: CGPoint?
    let localPoints: [CGPoint]?
    let screenSize: CGSize

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var drawProgress: CGFloat = 0
    @State private var detailOpacity: Double = 0

    var body: some View {
        let accent = Color(hex: item.colorHex ?? defaultColorHex)
        ZStack(alignment: .topLeading) {
            switch item.kind {
            case .circle, .ellipse:
                Ellipse()
                    .trim(from: 0, to: drawProgress)
                    .stroke(accent, style: StrokeStyle(lineWidth: item.lineWidth ?? 3.0, lineCap: .round))
                    .dualInkShadow()
                    .frame(width: max(24, localRect.width + 14), height: max(24, localRect.height + 14))
                    .position(x: localRect.midX, y: localRect.midY)
                if let label = item.label, !label.isEmpty {
                    let pos = clampedChipPosition(
                        anchorX: localRect.midX,
                        preferredY: localRect.minY - 24,
                        fallbackY: localRect.maxY + 24,
                        halfWidth: min(160, CGFloat(label.count) * 4.2 + 24),
                        screenSize: screenSize
                    )
                    CalloutChip(text: label, accent: accent)
                        .opacity(detailOpacity)
                        .position(pos)
                }

            case .highlight:
                RoundedRectangle(cornerRadius: 6)
                    .fill(accent.opacity(0.28 * detailOpacity))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .trim(from: 0, to: drawProgress)
                            .stroke(accent.opacity(0.92), lineWidth: 1.8)
                    )
                    .dualInkShadow()
                    .frame(width: max(18, localRect.width + 6), height: max(14, localRect.height + 4))
                    .position(x: localRect.midX, y: localRect.midY)
                if let label = item.label, !label.isEmpty {
                    let pos = clampedChipPosition(
                        anchorX: localRect.midX,
                        preferredY: localRect.minY - 22,
                        fallbackY: localRect.maxY + 22,
                        halfWidth: min(160, CGFloat(label.count) * 4.2 + 24),
                        screenSize: screenSize
                    )
                    CalloutChip(text: label, accent: accent)
                        .opacity(detailOpacity)
                        .position(pos)
                }

            case .freehand:
                if let pts = localPoints, pts.count >= 2 {
                    SmoothedFreehandShape(points: pts)
                        .trim(from: 0, to: drawProgress)
                        .stroke(
                            accent.opacity((item.lineWidth ?? 3.5) > 8 ? 0.48 : 0.96),
                            style: StrokeStyle(lineWidth: item.lineWidth ?? 3.5, lineCap: .round, lineJoin: .round)
                        )
                        .dualInkShadow()
                    if let label = item.label, !label.isEmpty, let first = pts.first {
                        let pos = clampedChipPosition(
                            anchorX: first.x,
                            preferredY: first.y - 22,
                            fallbackY: first.y + 22,
                            halfWidth: min(160, CGFloat(label.count) * 4.2 + 24),
                            screenSize: screenSize
                        )
                        CalloutChip(text: label, accent: accent)
                            .opacity(detailOpacity)
                            .position(pos)
                    }
                }

            case .numberedStep:
                ZStack {
                    Circle()
                        .fill(accent)
                        .frame(width: 28, height: 28)
                        .dualInkShadow()
                    Text("\(item.stepNumber ?? 1)")
                        .font(.system(size: 13, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                }
                .opacity(detailOpacity)
                .position(x: localRect.midX, y: localRect.midY)
                if let label = item.label, !label.isEmpty {
                    let pos = clampedChipPosition(
                        anchorX: localRect.midX + 20,
                        preferredY: localRect.minY - 22,
                        fallbackY: localRect.maxY + 24,
                        halfWidth: min(160, CGFloat(label.count) * 4.2 + 24),
                        screenSize: screenSize
                    )
                    CalloutChip(text: label, accent: accent)
                        .opacity(detailOpacity)
                        .position(pos)
                }

            case .point:
                ZStack {
                    Circle()
                        .trim(from: 0, to: drawProgress)
                        .stroke(accent.opacity(0.65), lineWidth: 3)
                        .frame(width: 34, height: 34)
                    Circle()
                        .fill(accent)
                        .overlay(Circle().stroke(.white, lineWidth: 2))
                        .frame(width: 14, height: 14)
                        .dualInkShadow()
                }
                .position(x: localRect.midX, y: localRect.midY)
                if let label = item.label, !label.isEmpty {
                    let pos = clampedChipPosition(
                        anchorX: localRect.midX,
                        preferredY: localRect.minY - 26,
                        fallbackY: localRect.maxY + 26,
                        halfWidth: min(160, CGFloat(label.count) * 4.2 + 24),
                        screenSize: screenSize
                    )
                    CalloutChip(text: label, accent: accent)
                        .opacity(detailOpacity)
                        .position(pos)
                }

            case .box:
                RoundedRectangle(cornerRadius: 9)
                    .fill(accent.opacity(0.10 * detailOpacity))
                    .overlay(
                        RoundedRectangle(cornerRadius: 9)
                            .trim(from: 0, to: drawProgress)
                            .stroke(accent, lineWidth: 2.5)
                    )
                    .dualInkShadow()
                    .frame(width: max(16, localRect.width + 8), height: max(16, localRect.height + 8))
                    .position(x: localRect.midX, y: localRect.midY)
                if let label = item.label, !label.isEmpty {
                    let pos = clampedChipPosition(
                        anchorX: localRect.midX,
                        preferredY: localRect.minY - 22,
                        fallbackY: localRect.maxY + 22,
                        halfWidth: min(160, CGFloat(label.count) * 4.2 + 24),
                        screenSize: screenSize
                    )
                    CalloutChip(text: label, accent: accent)
                        .opacity(detailOpacity)
                        .position(pos)
                }

            case .arrow:
                let start = CGPoint(x: localRect.origin.x, y: localRect.origin.y)
                let end = localEnd ?? CGPoint(x: localRect.maxX, y: localRect.maxY)
                let control = OverlayGeometry.curvedArrowControlPoint(
                    from: start,
                    to: end,
                    in: CGRect(origin: .zero, size: screenSize)
                )
                CurvedArrowShaftShape(start: start, end: end, control: control)
                    .trim(from: 0, to: drawProgress)
                    .stroke(accent, style: StrokeStyle(lineWidth: 3.2, lineCap: .round, lineJoin: .round))
                    .dualInkShadow()
                CurvedArrowHeadShape(control: control, end: end)
                    .stroke(accent, style: StrokeStyle(lineWidth: 3.2, lineCap: .round, lineJoin: .round))
                    .dualInkShadow()
                    .opacity(detailOpacity)
                if let label = item.label, !label.isEmpty {
                    let pos = clampedChipPosition(
                        anchorX: control.x,
                        preferredY: min(start.y, min(end.y, control.y)) - 22,
                        fallbackY: max(start.y, max(end.y, control.y)) + 22,
                        halfWidth: min(160, CGFloat(label.count) * 4.2 + 24),
                        screenSize: screenSize
                    )
                    CalloutChip(text: label, accent: accent)
                        .opacity(detailOpacity)
                        .position(pos)
                }

            case .callout:
                if let label = item.label, !label.isEmpty {
                    let pos = clampedChipPosition(
                        anchorX: localRect.midX,
                        preferredY: localRect.midY,
                        fallbackY: localRect.midY,
                        halfWidth: min(160, CGFloat(label.count) * 4.2 + 24),
                        screenSize: screenSize
                    )
                    CalloutChip(text: label, accent: accent)
                        .opacity(detailOpacity)
                        .position(pos)
                }

            case .spotlight:
                RoundedRectangle(cornerRadius: 14)
                    .trim(from: 0, to: drawProgress)
                    .stroke(accent.opacity(0.45), lineWidth: 5.0)
                    .frame(width: max(22, localRect.width + 20), height: max(22, localRect.height + 20))
                    .position(x: localRect.midX, y: localRect.midY)
                RoundedRectangle(cornerRadius: 11)
                    .fill(accent.opacity(0.12 * detailOpacity))
                    .overlay(
                        RoundedRectangle(cornerRadius: 11)
                            .trim(from: 0, to: drawProgress)
                            .stroke(accent, lineWidth: 2.8)
                    )
                    .dualInkShadow()
                    .frame(width: max(16, localRect.width + 12), height: max(16, localRect.height + 12))
                    .position(x: localRect.midX, y: localRect.midY)
                if let label = item.label, !label.isEmpty {
                    let pos = clampedChipPosition(
                        anchorX: localRect.midX,
                        preferredY: localRect.minY - 26,
                        fallbackY: localRect.maxY + 26,
                        halfWidth: min(160, CGFloat(label.count) * 4.2 + 24),
                        screenSize: screenSize
                    )
                    CalloutChip(text: label, accent: accent)
                        .opacity(detailOpacity)
                        .position(pos)
                }
            }
        }
        .onAppear {
            if reduceMotion {
                drawProgress = 1.0
                detailOpacity = 1.0
            } else {
                drawProgress = 0.0
                detailOpacity = 0.0
                withAnimation(.easeOut(duration: 0.38)) {
                    drawProgress = 1.0
                }
                withAnimation(.easeOut(duration: 0.22).delay(0.22)) {
                    detailOpacity = 1.0
                }
            }
        }
    }

    private var defaultColorHex: String {
        switch item.kind {
        case .circle, .ellipse: return "#38BDF8"
        case .box: return "#34D399"
        case .highlight: return "#FACC15"
        case .arrow: return "#FB923C"
        case .callout: return "#A78BFA"
        case .spotlight: return "#38BDF8"
        case .freehand: return "#38BDF8"
        case .numberedStep: return "#0EA5E9"
        case .point: return "#38BDF8"
        }
    }
}

private extension View {
    func dualInkShadow() -> some View {
        self
            .shadow(color: Color.black.opacity(0.45), radius: 3, y: 1)
            .shadow(color: Color.white.opacity(0.45), radius: 1.5)
    }
}

private struct SmoothedFreehandShape: Shape {
    let points: [CGPoint]
    func path(in rect: CGRect) -> Path {
        OverlayGeometry.smoothedPath(points: points)
    }
}

private struct CurvedArrowShaftShape: Shape {
    let start: CGPoint
    let end: CGPoint
    let control: CGPoint

    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: start)
        p.addQuadCurve(to: end, control: control)
        return p
    }
}

private struct CurvedArrowHeadShape: Shape {
    let control: CGPoint
    let end: CGPoint

    func path(in rect: CGRect) -> Path {
        var p = Path()
        let angle = atan2(end.y - control.y, end.x - control.x)
        let headLen: CGFloat = 14
        let spread: CGFloat = .pi / 6.5
        let p1 = CGPoint(x: end.x - headLen * cos(angle - spread), y: end.y - headLen * sin(angle - spread))
        let p2 = CGPoint(x: end.x - headLen * cos(angle + spread), y: end.y - headLen * sin(angle + spread))
        p.move(to: p1)
        p.addLine(to: end)
        p.addLine(to: p2)
        return p
    }
}

private struct GuideStepHighlightView: View {
    let step: GuideStep
    let index: Int
    let total: Int
    let localRect: CGRect
    let screenSize: CGSize

    var body: some View {
        let accent = GliderPalette.cyanBright
        let bannerPos = clampedChipPosition(
            anchorX: localRect.midX,
            preferredY: localRect.minY - 42,
            fallbackY: localRect.maxY + 42,
            halfWidth: 165,
            screenSize: screenSize
        )
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 10)
                .stroke(accent, lineWidth: 3)
                .background(RoundedRectangle(cornerRadius: 10).fill(accent.opacity(0.12)))
                .dualInkShadow()
                .frame(width: max(20, localRect.width + 12), height: max(20, localRect.height + 12))
                .position(x: localRect.midX, y: localRect.midY)

            VStack(alignment: .leading, spacing: 3) {
                Text("Step \(index) of \(total) · \(step.title)")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.primary)
                if !step.detail.isEmpty {
                    Text(step.detail)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                }
            }
            .frame(maxWidth: 300, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .gliderGlassSurface(cornerRadius: 12, accentColor: accent, accentLineWidth: 1.2)
            .position(bannerPos)
        }
    }
}

private struct AgentCursorView: View {
    let localPoint: CGPoint
    let clickPulseId: Int
    let action: AgentCursorAction
    let isBackgroundGhost: Bool
    let flippedLeft: Bool
    let flippedAbove: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var rippleScale: CGFloat = 0.25
    @State private var rippleOpacity: Double = 0

    var body: some View {
        let pointerTint = isBackgroundGhost ? GliderPalette.violet : GliderPalette.cyanBright
        ZStack(alignment: .topLeading) {
            Circle()
                .stroke(pointerTint, lineWidth: 2.4)
                .frame(width: 44, height: 44)
                .scaleEffect(rippleScale)
                .opacity(rippleOpacity)
                .position(x: localPoint.x, y: localPoint.y)

            if isBackgroundGhost {
                CursorArrowShape()
                    .fill(pointerTint.opacity(0.45))
                    .overlay(
                        CursorArrowShape()
                            .stroke(Color.white.opacity(0.9), style: StrokeStyle(lineWidth: 1.6, dash: [3, 2]))
                    )
                    .opacity(0.55)
                    .dualInkShadow()
                    .frame(width: 22, height: 24)
                    .position(x: localPoint.x + 11, y: localPoint.y + 12)
            } else {
                CursorArrowShape()
                    .fill(pointerTint)
                    .overlay(CursorArrowShape().stroke(.white, lineWidth: 1.6))
                    .dualInkShadow()
                    .frame(width: 22, height: 24)
                    .position(x: localPoint.x + 11, y: localPoint.y + 12)
            }

            if let label = AgentCursorState.sanitizedChipLabel(for: action) {
                cursorActionChip(label: label, tint: pointerTint)
                    .position(x: chipCenterX, y: chipCenterY)
            }
        }
        .onChange(of: clickPulseId) { _, _ in
            guard !reduceMotion else { return }
            rippleScale = 0.25
            rippleOpacity = 0.95
            withAnimation(.easeOut(duration: 0.34)) {
                rippleScale = 1.45
                rippleOpacity = 0
            }
        }
    }

    private var chipCenterX: CGFloat {
        flippedLeft ? max(84, localPoint.x - 94) : min(180, localPoint.x + 98)
    }

    private var chipCenterY: CGFloat {
        flippedAbove ? max(18, localPoint.y - 24) : min(94, localPoint.y + 26)
    }

    private func cursorActionChip(label: String, tint: Color) -> some View {
        HStack(spacing: 5) {
            if case .type = action {
                TypingDotsBadge()
            } else if case .scroll(let dir) = action {
                Image(systemName: scrollSymbol(for: dir))
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(tint)
            } else if isBackgroundGhost {
                Image(systemName: "rectangle.on.rectangle")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(tint)
            }
            Text(label)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .gliderGlassCapsule(accentColor: tint, accentLineWidth: isBackgroundGhost ? 1.2 : 1.0, shadowRadius: 8, shadowY: 3)
        .opacity(isBackgroundGhost ? 0.85 : 1.0)
    }

    private func scrollSymbol(for direction: String) -> String {
        switch direction.lowercased() {
        case "up": return "chevron.up"
        case "down": return "chevron.down"
        case "left": return "chevron.left"
        case "right": return "chevron.right"
        default: return "arrow.up.arrow.down"
        }
    }
}

private struct TypingDotsBadge: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var tick = 0

    var body: some View {
        HStack(spacing: 2.5) {
            ForEach(0..<3, id: \.self) { idx in
                Circle()
                    .fill(GliderPalette.cyanBright)
                    .frame(width: 4, height: 4)
                    .opacity(reduceMotion ? 0.85 : (tick % 3 == idx ? 1.0 : 0.35))
            }
        }
        .task {
            guard !reduceMotion else { return }
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 240_000_000)
                tick &+= 1
            }
        }
    }
}

private struct CursorArrowShape: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: rect.minX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.minX, y: rect.maxY * 0.86))
        p.addLine(to: CGPoint(x: rect.maxX * 0.34, y: rect.maxY * 0.64))
        p.addLine(to: CGPoint(x: rect.maxX * 0.58, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.maxX * 0.72, y: rect.maxY * 0.92))
        p.addLine(to: CGPoint(x: rect.maxX * 0.48, y: rect.maxY * 0.56))
        p.addLine(to: CGPoint(x: rect.maxX * 0.88, y: rect.maxY * 0.56))
        p.closeSubpath()
        return p
    }
}

private struct CalloutChip: View {
    let text: String
    let accent: Color

    var body: some View {
        Text(text)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.primary)
            .lineLimit(1)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .gliderGlassCapsule(accentColor: accent, accentLineWidth: 1.2, shadowRadius: 8, shadowY: 3)
            .dualInkShadow()
    }
}

private struct InteractiveReplyCardView: View {
    @ObservedObject var state: RuntimeState
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var copied = false
    @State private var timelineExpanded = true
    @State private var userToggledTimeline = false

    var body: some View {
        let accent = state.blockerCard != nil ? GliderPalette.amber : Color(hex: state.replyAccentHex)
        VStack(alignment: .leading, spacing: 8) {
            if let blocker = state.blockerCard {
                blockerSection(blocker)
            }

            if !state.lastUserPrompt.isEmpty || state.lastRedactedThumbnailJPEG != nil {
                promptAndThumbnailHeader
            }

            if !state.stepTimeline.isEmpty {
                stepTimelineSection
            }

            if !state.replyBody.isEmpty {
                replySection(accent: accent)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .gliderGlassSurface(cornerRadius: 16, accentColor: accent, accentLineWidth: 1.15)
        .padding(4)
        .onChange(of: state.replyBody) { _, newBody in
            guard !userToggledTimeline else { return }
            let allDone = !state.stepTimeline.isEmpty && state.stepTimeline.allSatisfy { $0.status == .done || $0.status == .failed }
            if !newBody.isEmpty && allDone && state.stepTimeline.count <= 2 {
                timelineExpanded = false
            }
        }
        .onChange(of: state.stepTimelineStartedAt) { _, _ in
            userToggledTimeline = false
            timelineExpanded = true
        }
    }

    private func blockerSection(_ blocker: BlockerCardState) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(GliderPalette.amber)
                Text(blocker.title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.primary)
                Spacer()
                Button {
                    state.clearBlocker()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.secondary)
                        .padding(4)
                        .background(Circle().fill(GliderPalette.subtleFill(for: colorScheme)))
                }
                .buttonStyle(.plain)
            }
            Text(blocker.reason)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 6) {
                ForEach(blocker.actions) { action in
                    Button {
                        AppController.shared.handleBlockerAction(action)
                    } label: {
                        Text(action.title)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(action == .retry ? .white : .primary)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(
                                Capsule().fill(
                                    action == .retry
                                        ? GliderPalette.cyan
                                        : GliderPalette.subtleFill(for: colorScheme)
                                )
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(9)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(GliderPalette.amber.opacity(colorScheme == .dark ? 0.14 : 0.10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(GliderPalette.amber.opacity(0.45), lineWidth: 1))
        )
    }

    private var promptAndThumbnailHeader: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                if !state.lastUserPrompt.isEmpty {
                    Text(state.lastUserPrompt)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 4)
            if let jpeg = state.lastRedactedThumbnailJPEG, let nsImg = NSImage(data: jpeg) {
                Image(nsImage: nsImg)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: 116, height: 72)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .stroke(GliderPalette.hairlineStroke(for: colorScheme), lineWidth: 1)
                    )
                    .help("PrivacyShield redacted snapshot")
            }
        }
    }

    private var stepTimelineSection: some View {
        let isRunning = state.stepTimelineFinishedAt == nil && (state.phase == .acting || state.phase == .thinking || state.isStreamingReply)
        return VStack(alignment: .leading, spacing: 5) {
            Button {
                userToggledTimeline = true
                timelineExpanded.toggle()
            } label: {
                TimelineView(.periodic(from: .now, by: isRunning ? 0.5 : 60.0)) { context in
                    HStack(spacing: 6) {
                        Image(systemName: timelineExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundStyle(.secondary)
                        Text(timelineHeaderText(now: context.date, running: isRunning))
                            .font(.system(size: 11, weight: .semibold).monospacedDigit())
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("\(state.stepTimeline.filter { $0.status == .done }.count)/\(state.stepTimeline.count)")
                            .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                            .foregroundStyle(.tertiary)
                    }
                }
            }
            .buttonStyle(.plain)

            if timelineExpanded {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(state.stepTimeline) { step in
                        HStack(spacing: 7) {
                            stepStatusIcon(step.status)
                            Text(step.label)
                                .font(.system(size: 11.5))
                                .foregroundStyle(step.status == .failed ? GliderPalette.coral : .primary)
                                .lineLimit(1)
                            Spacer(minLength: 4)
                            if let ms = step.durationMs, ms > 0 {
                                Text(String(format: "%.2f s", Double(ms) / 1000.0))
                                    .font(.system(size: 10).monospacedDigit())
                                    .foregroundStyle(.tertiary)
                            }
                        }
                    }
                }
                .padding(.leading, 4)
            }
        }
        .padding(.vertical, 5)
        .padding(.horizontal, 8)
        .background(
            RoundedRectangle(cornerRadius: 9)
                .fill(GliderPalette.subtleFill(for: colorScheme))
        )
    }

    private func timelineHeaderText(now: Date, running: Bool) -> String {
        guard let started = state.stepTimelineStartedAt else { return "Steps" }
        if running {
            let secs = max(0, Int(now.timeIntervalSince(started).rounded()))
            return "Working for \(secs) s"
        }
        let end = state.stepTimelineFinishedAt ?? now
        let secs = max(0.01, end.timeIntervalSince(started))
        return String(format: "Worked for %.1f s", secs)
    }

    @ViewBuilder
    private func stepStatusIcon(_ status: StepTimelineStatus) -> some View {
        switch status {
        case .pending:
            Circle()
                .stroke(Color.secondary.opacity(0.5), lineWidth: 1.3)
                .frame(width: 9, height: 9)
        case .running:
            Circle()
                .fill(GliderPalette.cyan)
                .frame(width: 9, height: 9)
        case .done:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 11))
                .foregroundStyle(GliderPalette.emerald)
        case .failed:
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: 11))
                .foregroundStyle(GliderPalette.coral)
        }
    }

    private func replySection(accent: Color) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Circle()
                    .fill(accent)
                    .frame(width: 7, height: 7)
                Text(state.replyTitle.isEmpty ? "Glider" : state.replyTitle)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                if state.isStreamingReply {
                    StreamingPulseDot(reduceMotion: reduceMotion)
                }
                Spacer()
                Button {
                    if SystemActions.shared.setClipboard(state.replyBody) {
                        copied = true
                        Task { @MainActor in
                            try? await Task.sleep(nanoseconds: 1_500_000_000)
                            copied = false
                        }
                    }
                } label: {
                    Text(copied ? "Copied" : "Copy")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(GliderPalette.subtleFill(for: colorScheme)))
                }
                .buttonStyle(.plain)

                Button {
                    state.clearReply()
                    state.clearStepTimeline()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.secondary)
                        .padding(5)
                        .background(Circle().fill(GliderPalette.subtleFill(for: colorScheme)))
                }
                .buttonStyle(.plain)
            }

            ViewThatFits(in: .vertical) {
                replyMarkdownText
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)

                ScrollView(.vertical) {
                    replyMarkdownText
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxHeight: 210)
            }
        }
    }

    private var replyMarkdownText: some View {
        Group {
            if let attr = try? AttributedString(markdown: state.replyBody, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) {
                Text(attr)
            } else {
                Text(state.replyBody)
            }
        }
        .font(.system(size: 12.5))
        .foregroundStyle(.primary)
        .textSelection(.enabled)
    }
}

private struct StreamingPulseDot: View {
    let reduceMotion: Bool
    @State private var pulse = false

    var body: some View {
        Circle()
            .fill(GliderPalette.cyan)
            .frame(width: 6, height: 6)
            .scaleEffect(pulse && !reduceMotion ? 1.35 : 0.85)
            .opacity(pulse || reduceMotion ? 1.0 : 0.45)
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.easeInOut(duration: 0.7).repeatForever(autoreverses: true)) {
                    pulse = true
                }
            }
    }
}

public extension Color {
    init(hex: String) {
        let cleaned = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var int: UInt64 = 0
        Scanner(string: cleaned).scanHexInt64(&int)
        let r = Double((int >> 16) & 0xFF) / 255.0
        let g = Double((int >> 8) & 0xFF) / 255.0
        let b = Double(int & 0xFF) / 255.0
        self.init(red: r, green: g, blue: b)
    }
}
