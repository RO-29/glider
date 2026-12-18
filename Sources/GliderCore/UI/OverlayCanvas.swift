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

/// Lightweight 68x68 click-through cursor panel closed whenever hidden so zero idle panels remain.
@MainActor
public final class AgentCursorOverlayController {
    public static let shared = AgentCursorOverlayController()

    private var panel: PassthroughOverlayPanel?
    private var cancellables: Set<AnyCancellable> = []

    private init() {}

    public var hasAllocatedPanel: Bool { panel != nil }

    public func start(state: RuntimeState = .shared) {
        Publishers.CombineLatest3(
            state.$cursorVisible,
            state.$cursorPoint,
            state.$clickPulseId
        )
        .receive(on: RunLoop.main)
        .sink { [weak self] visible, pt, _ in
            self?.sync(visible: visible, point: pt, state: state)
        }
        .store(in: &cancellables)
    }

    private func sync(visible: Bool, point: CGPoint, state: RuntimeState) {
        guard visible else {
            if let existing = panel {
                existing.orderOut(nil)
                existing.close()
                panel = nil
            }
            return
        }
        let p = ensurePanel(state: state)
        let primaryH = NSScreen.screens.first?.frame.height ?? NSScreen.main?.frame.height ?? 900
        let size: CGFloat = 68
        let appKitX = point.x - size * 0.5
        let appKitY = (primaryH - point.y) - size * 0.5
        p.setFrame(NSRect(x: appKitX, y: appKitY, width: size, height: size), display: true, animate: false)
        p.orderFrontRegardless()
    }

    private func ensurePanel(state: RuntimeState) -> PassthroughOverlayPanel {
        if let panel { return panel }
        let p = PassthroughOverlayPanel(
            contentRect: NSRect(x: 0, y: 0, width: 68, height: 68),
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
        p.contentView = TransparentOverlayHostingView(rootView: FloatingCursorRootView(state: state))
        panel = p
        return p
    }
}

private struct FloatingCursorRootView: View {
    @ObservedObject var state: RuntimeState

    var body: some View {
        ZStack {
            if state.cursorVisible {
                AgentCursorView(localPoint: CGPoint(x: 34, y: 34), clickPulseId: state.clickPulseId)
            }
        }
        .frame(width: 68, height: 68)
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

        Publishers.CombineLatest3(
            state.$annotations,
            state.$guideSteps,
            state.$pendingConfirmation
        )
        .combineLatest(state.$guideIndex)
        .receive(on: RunLoop.main)
        .sink { [weak self] _, _ in
            self?.syncPanels(state: state)
        }
        .store(in: &cancellables)
    }

    public nonisolated static func boundedOverlayRect(
        annotations: [OverlayAnnotation],
        guideStep: GuideStep?,
        pendingTargetRect: CGRect?,
        displayBounds: CGRect
    ) -> CGRect? {
        let clampedDisplay = displayBounds.insetBy(dx: 2, dy: 2)
        guard clampedDisplay.width > 16, clampedDisplay.height > 16 else { return nil }

        var unionRect: CGRect = .null

        for item in annotations {
            var itemRect = item.rect.cgRect
            if itemRect.width < 8 || itemRect.height < 8 {
                itemRect = CGRect(x: itemRect.origin.x - 12, y: itemRect.origin.y - 12, width: max(24, itemRect.width), height: max(24, itemRect.height))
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
        guard !anns.isEmpty || activeGuide != nil || pendingRect != nil else {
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
                displayBounds: displayCGFrame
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

/// Separate interactive reply card panel so replies remain scrollable, copyable, and dismissible.
@MainActor
public final class ReplyPanelController {
    public static let shared = ReplyPanelController()

    private var panel: InteractiveReplyPanel?
    private var hostingView: FirstMouseHostingView<InteractiveReplyCardView>?
    private var cancellables: Set<AnyCancellable> = []

    private init() {}

    public func start(state: RuntimeState = .shared) {
        Publishers.CombineLatest3(
            state.$replyTitle,
            state.$replyBody,
            state.$replyAccentHex
        )
        .receive(on: RunLoop.main)
        .sink { [weak self] _, body, _ in
            self?.sync(visible: !body.isEmpty, state: state)
        }
        .store(in: &cancellables)

        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, let p = self.panel, p.isVisible else { return }
                self.positionPanel(p)
            }
            .store(in: &cancellables)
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
            contentRect: NSRect(x: 0, y: 0, width: 380, height: 120),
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
        let width: CGFloat = 390
        var height: CGFloat = 110
        if let hv = hostingView {
            hv.frame = NSRect(x: 0, y: 0, width: width, height: 320)
            hv.layoutSubtreeIfNeeded()
            let fit = hv.fittingSize
            if fit.height.isFinite && fit.height > 44 {
                height = min(320, max(76, ceil(fit.height)))
            }
        }
        let x = screen.visibleFrame.maxX - width - 20
        let y = screen.visibleFrame.maxY - height - 20
        panel.setFrame(NSRect(x: x, y: y, width: width, height: height), display: true, animate: false)
        // Match hostingView frame to the final panel bounds so the top header and close button never clip above y=height.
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
            // Render all annotations (including bright glowing spotlight rings) with zero full-screen black dimming.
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

            // Highlight the target element when awaiting user confirmation.
            if let targetRect = state.pendingConfirmation?.targetRect?.cgRect {
                let r = toLocal(targetRect)
                if r.intersects(localBounds) {
                    RoundedRectangle(cornerRadius: 10)
                        .stroke(Color(hex: "#F59E0B"), style: StrokeStyle(lineWidth: 3, dash: [6, 4]))
                        .background(RoundedRectangle(cornerRadius: 10).fill(Color(hex: "#F59E0B").opacity(0.12)))
                        .shadow(color: Color(hex: "#F59E0B").opacity(0.75), radius: 10)
                        .frame(width: max(20, r.width + 12), height: max(20, r.height + 12))
                        .position(x: r.midX, y: r.midY)
                }
            }

            // Interactive Guide step highlight.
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

    var body: some View {
        let accent = Color(hex: item.colorHex ?? defaultColorHex)
        ZStack(alignment: .topLeading) {
            switch item.kind {
            case .circle, .ellipse:
                Ellipse()
                    .stroke(accent, style: StrokeStyle(lineWidth: item.lineWidth ?? 3.0, lineCap: .round))
                    .shadow(color: accent.opacity(0.55), radius: 6)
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
                        .position(pos)
                }

            case .highlight:
                RoundedRectangle(cornerRadius: 6)
                    .fill(accent.opacity(0.32))
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(accent.opacity(0.85), lineWidth: 1.5))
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
                        .position(pos)
                }

            case .freehand:
                if let pts = localPoints, pts.count >= 2 {
                    FreehandVectorShape(points: pts)
                        .stroke(
                            accent.opacity((item.lineWidth ?? 3.5) > 8 ? 0.45 : 0.95),
                            style: StrokeStyle(lineWidth: item.lineWidth ?? 3.5, lineCap: .round, lineJoin: .round)
                        )
                        .shadow(color: accent.opacity(0.45), radius: 4)
                    if let label = item.label, !label.isEmpty, let first = pts.first {
                        let pos = clampedChipPosition(
                            anchorX: first.x,
                            preferredY: first.y - 22,
                            fallbackY: first.y + 22,
                            halfWidth: min(160, CGFloat(label.count) * 4.2 + 24),
                            screenSize: screenSize
                        )
                        CalloutChip(text: label, accent: accent)
                            .position(pos)
                    }
                }

            case .numberedStep:
                ZStack {
                    Circle()
                        .fill(accent)
                        .frame(width: 28, height: 28)
                        .shadow(color: accent.opacity(0.75), radius: 8)
                    Text("\(item.stepNumber ?? 1)")
                        .font(.system(size: 13, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                }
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
                        .position(pos)
                }

            case .point:
                ZStack {
                    Circle()
                        .stroke(accent.opacity(0.45), lineWidth: 3)
                        .frame(width: 34, height: 34)
                    Circle()
                        .fill(accent)
                        .overlay(Circle().stroke(.white, lineWidth: 2))
                        .frame(width: 14, height: 14)
                        .shadow(color: accent.opacity(0.85), radius: 8)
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
                        .position(pos)
                }

            case .box:
                RoundedRectangle(cornerRadius: 9)
                    .stroke(accent, lineWidth: 2.5)
                    .background(RoundedRectangle(cornerRadius: 9).fill(accent.opacity(0.10)))
                    .shadow(color: accent.opacity(0.45), radius: 6)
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
                        .position(pos)
                }

            case .arrow:
                let start = CGPoint(x: localRect.origin.x, y: localRect.origin.y)
                let end = localEnd ?? CGPoint(x: localRect.maxX, y: localRect.maxY)
                ArrowVectorShape(start: start, end: end)
                    .stroke(accent, style: StrokeStyle(lineWidth: 3.2, lineCap: .round, lineJoin: .round))
                    .shadow(color: accent.opacity(0.6), radius: 5)
                if let label = item.label, !label.isEmpty {
                    let pos = clampedChipPosition(
                        anchorX: (start.x + end.x) * 0.5,
                        preferredY: min(start.y, end.y) - 22,
                        fallbackY: max(start.y, end.y) + 22,
                        halfWidth: min(160, CGFloat(label.count) * 4.2 + 24),
                        screenSize: screenSize
                    )
                    CalloutChip(text: label, accent: accent)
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
                        .position(pos)
                }

            case .spotlight:
                RoundedRectangle(cornerRadius: 14)
                    .stroke(accent.opacity(0.45), lineWidth: 5.0)
                    .frame(width: max(22, localRect.width + 20), height: max(22, localRect.height + 20))
                    .position(x: localRect.midX, y: localRect.midY)
                RoundedRectangle(cornerRadius: 11)
                    .stroke(accent, lineWidth: 2.8)
                    .background(RoundedRectangle(cornerRadius: 11).fill(accent.opacity(0.12)))
                    .shadow(color: accent.opacity(0.75), radius: 10)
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
                        .position(pos)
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

private struct FreehandVectorShape: Shape {
    let points: [CGPoint]
    func path(in rect: CGRect) -> Path {
        var p = Path()
        guard let first = points.first else { return p }
        p.move(to: first)
        for pt in points.dropFirst() {
            p.addLine(to: pt)
        }
        return p
    }
}

private struct ArrowVectorShape: Shape {
    let start: CGPoint
    let end: CGPoint

    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: start)
        p.addLine(to: end)
        let angle = atan2(end.y - start.y, end.x - start.x)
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
        let accent = Color(hex: "#38BDF8")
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
                .shadow(color: accent.opacity(0.7), radius: 10)
                .frame(width: max(20, localRect.width + 12), height: max(20, localRect.height + 12))
                .position(x: localRect.midX, y: localRect.midY)

            VStack(alignment: .leading, spacing: 3) {
                Text("Step \(index) of \(total) • \(step.title)")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                if !step.detail.isEmpty {
                    Text(step.detail)
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.85))
                        .lineLimit(3)
                }
            }
            .frame(maxWidth: 300, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 10)
                    .fill(Color(red: 0.08, green: 0.10, blue: 0.14).opacity(0.95))
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(accent.opacity(0.8), lineWidth: 1.2))
            )
            .shadow(color: .black.opacity(0.35), radius: 10, y: 4)
            .position(bannerPos)
        }
    }
}

private struct AgentCursorView: View {
    let localPoint: CGPoint
    let clickPulseId: Int
    @State private var rippleScale: CGFloat = 0.25
    @State private var rippleOpacity: Double = 0

    var body: some View {
        ZStack(alignment: .topLeading) {
            Circle()
                .stroke(Color(hex: "#38BDF8"), lineWidth: 2.5)
                .frame(width: 44, height: 44)
                .scaleEffect(rippleScale)
                .opacity(rippleOpacity)
                .position(x: localPoint.x, y: localPoint.y)

            CursorArrowShape()
                .fill(Color(hex: "#38BDF8"))
                .overlay(CursorArrowShape().stroke(.white, lineWidth: 1.6))
                .shadow(color: Color(hex: "#38BDF8").opacity(0.75), radius: 8)
                .frame(width: 22, height: 24)
                .position(x: localPoint.x + 11, y: localPoint.y + 12)
        }
        .onChange(of: clickPulseId) { _, _ in
            rippleScale = 0.25
            rippleOpacity = 0.95
            withAnimation(.easeOut(duration: 0.34)) {
                rippleScale = 1.45
                rippleOpacity = 0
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
            .foregroundStyle(.white)
            .lineLimit(1)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(
                Capsule()
                    .fill(Color(red: 0.08, green: 0.10, blue: 0.15).opacity(0.92))
                    .overlay(Capsule().stroke(accent.opacity(0.85), lineWidth: 1.2))
            )
            .shadow(color: .black.opacity(0.32), radius: 8, y: 3)
    }
}

private struct InteractiveReplyCardView: View {
    @ObservedObject var state: RuntimeState
    @State private var copied = false

    var body: some View {
        let accent = Color(hex: state.replyAccentHex)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Circle().fill(accent).frame(width: 8, height: 8)
                Text(state.replyTitle.isEmpty ? "Glider" : state.replyTitle)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.95))
                    .lineLimit(1)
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
                        .foregroundStyle(.white.opacity(0.9))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(Color.white.opacity(0.16)))
                }
                .buttonStyle(.plain)

                Button {
                    state.clearReply()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.white.opacity(0.85))
                        .padding(5)
                        .background(Circle().fill(Color.white.opacity(0.14)))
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
                .frame(maxHeight: 244)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(width: 382, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 14)
                .fill(Color(red: 0.08, green: 0.09, blue: 0.13).opacity(0.95))
                .overlay(RoundedRectangle(cornerRadius: 14).stroke(accent.opacity(0.6), lineWidth: 1.2))
        )
        .shadow(color: .black.opacity(0.38), radius: 14, y: 6)
        .padding(4)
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
        .foregroundStyle(.white.opacity(0.93))
        .textSelection(.enabled)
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
