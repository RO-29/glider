import CoreGraphics
import Foundation
import Vision

public struct ResolvedTarget: Sendable {
    public let point: CGPoint
    public let frame: CGRect
    public let tier: GroundingTier
    public let label: String
    public let axIndex: Int?
    public let snapshotId: String?
    public let snapshotGeneration: UInt64?
    public let ownerPid: Int32?

    public init(
        point: CGPoint,
        frame: CGRect,
        tier: GroundingTier,
        label: String,
        axIndex: Int? = nil,
        snapshotId: String? = nil,
        snapshotGeneration: UInt64? = nil,
        ownerPid: Int32? = nil
    ) {
        self.point = point
        self.frame = frame
        self.tier = tier
        self.label = label
        self.axIndex = axIndex
        self.snapshotId = snapshotId
        self.snapshotGeneration = snapshotGeneration
        self.ownerPid = ownerPid
    }
}

/// Three-tier target grounding waterfall: AX tree -> ANE Vision OCR -> SoM/Coordinates/Optional VLA.
public enum ElementResolver {
    /// Merge AX elements with non-overlapping OCR boxes into a numbered Set-of-Marks catalog.
    public static func fuseCatalog(
        axElements: [ElementRecord],
        ocrBoxes: [OCRMatch],
        excludedLogicalRects: [CGRect] = [],
        displayBounds: CGRect? = nil,
        ownerPidForPoint: ((CGPoint) -> Int32?)? = nil,
        maxTotal: Int = 90
    ) -> [ElementRecord] {
        let paddedExcluded = excludedLogicalRects.map { $0.insetBy(dx: -3, dy: -3) }
        let filteredAX = axElements.filter { el in
            let r = el.frame.cgRect
            if let disp = displayBounds, !r.intersects(disp) { return false }
            if paddedExcluded.contains(where: { $0.intersects(r) }) { return false }
            return true
        }
        var result = Array(filteredAX.prefix(maxTotal))
        var nextIndex = (result.map(\.index).max() ?? 0) + 1
        let gen = axElements.first?.snapshotGeneration ?? 0

        for box in ocrBoxes {
            guard result.count < maxTotal else { break }
            if let disp = displayBounds, !box.frame.intersects(disp) { continue }
            if paddedExcluded.contains(where: { $0.intersects(box.frame) }) { continue }
            let overlapsAX = result.contains { existing in
                let r = existing.frame.cgRect
                let inter = r.intersection(box.frame)
                guard !inter.isNull else { return false }
                let minArea = min(r.width * r.height, box.frame.width * box.frame.height)
                return minArea > 0 && (inter.width * inter.height) / minArea > 0.45
            }
            if overlapsAX { continue }
            let pid = ownerPidForPoint?(box.center) ?? AccessibilityTree.shared.windowOwnerAtPoint(box.center)?.pid
            result.append(ElementRecord(
                index: nextIndex,
                source: .ocr,
                role: "Text",
                label: String(box.text.prefix(80)),
                value: nil,
                frame: RectBox(box.frame),
                enabled: true,
                focused: false,
                secure: false,
                snapshotGeneration: gen,
                ownerPid: pid
            ))
            nextIndex += 1
        }
        return result
    }

    public static func scoreElement(
        _ element: ElementRecord,
        query: String,
        roleFilter: String?,
        nearPoint: CGPoint?
    ) -> Double {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return 0 }
        let label = element.label.lowercased()
        let val = (element.value ?? "").lowercased()

        var score: Double = 0
        if label == q {
            score += 100
        } else if label.hasPrefix(q) {
            score += 82
        } else if SafetyGate.containsWord(q, in: label) {
            score += 72
        } else if label.contains(q) {
            score += 56
        } else if !val.isEmpty && val.contains(q) {
            score += 42
        } else {
            return 0
        }

        if let roleFilter, !roleFilter.isEmpty {
            let rf = roleFilter.lowercased().replacingOccurrences(of: "_", with: "")
            let er = element.role.lowercased().replacingOccurrences(of: "_", with: "")
            if er == rf || er.contains(rf) {
                score += 26
            } else {
                score -= 10
            }
        }

        if element.enabled { score += 8 }
        if element.focused { score += 4 }

        if let nearPoint {
            let dist = hypot(element.frame.center.x - nearPoint.x, element.frame.center.y - nearPoint.y)
            score += max(0, 32.0 - Double(dist) / 28.0)
        }
        return score
    }

    public static func bestAXMatch(
        query: String,
        roleFilter: String?,
        nearLabel: String?,
        in elements: [ElementRecord]
    ) -> ElementRecord? {
        var nearPt: CGPoint?
        if let nearLabel, !nearLabel.isEmpty {
            nearPt = elements
                .max { scoreElement($0, query: nearLabel, roleFilter: nil, nearPoint: nil) < scoreElement($1, query: nearLabel, roleFilter: nil, nearPoint: nil) }
                .flatMap { scoreElement($0, query: nearLabel, roleFilter: nil, nearPoint: nil) > 0 ? $0.frame.center : nil }
        }
        var best: (el: ElementRecord, score: Double)?
        for el in elements {
            let s = scoreElement(el, query: query, roleFilter: roleFilter, nearPoint: nearPt)
            guard s > 0 else { continue }
            if best == nil || s > best!.score {
                best = (el, s)
            }
        }
        return best?.el
    }

    public static func resolve(
        action: BatchAction,
        catalog: [ElementRecord],
        snapshotId: String? = nil,
        catalogGeneration: UInt64 = 0,
        excludedApps: Set<String>,
        privacyShieldEnabled: Bool,
        vlaEndpoint: String = "",
        privateAppBundleID: String? = nil,
        privateAppName: String = "",
        requirePrivateApp: Bool = false
    ) async -> ResolvedTarget? {
        if requirePrivateApp {
            guard let privBid = privateAppBundleID?.trimmingCharacters(in: .whitespacesAndNewlines), !privBid.isEmpty else {
                return nil
            }
        }
        // 1. Direct numbered SoM/AX element ID strictly bound to its snapshot ID, generation, and live coordinates.
        if let eid = action.elementId {
            let sid = action.snapshotId ?? snapshotId
            if let item = catalog.first(where: { $0.index == eid }) {
                let effectiveGen = item.snapshotGeneration != 0 ? item.snapshotGeneration : catalogGeneration
                if item.source == .ax {
                    if let sid, !sid.isEmpty {
                        guard let liveRec = AccessibilityTree.shared.liveVerifiedElementRecord(
                            index: eid,
                            snapshotId: sid,
                            expectedGeneration: effectiveGen != 0 ? effectiveGen : nil
                        ) else {
                            return nil
                        }
                        return ResolvedTarget(
                            point: liveRec.frame.center,
                            frame: liveRec.frame.cgRect,
                            tier: .ax,
                            label: liveRec.label,
                            axIndex: liveRec.index,
                            snapshotId: sid,
                            snapshotGeneration: effectiveGen != 0 ? effectiveGen : nil,
                            ownerPid: liveRec.ownerPid
                        )
                    } else {
                        let currentAXGen = AccessibilityTree.shared.currentGeneration()
                        if effectiveGen != 0 && currentAXGen != 0 && effectiveGen != currentAXGen {
                            return nil
                        }
                        if let liveRec = AccessibilityTree.shared.liveVerifiedElementRecord(
                            index: eid,
                            snapshotId: nil,
                            expectedGeneration: effectiveGen != 0 ? effectiveGen : nil
                        ) {
                            return ResolvedTarget(
                                point: liveRec.frame.center,
                                frame: liveRec.frame.cgRect,
                                tier: .ax,
                                label: liveRec.label,
                                axIndex: liveRec.index,
                                snapshotId: nil,
                                snapshotGeneration: effectiveGen != 0 ? effectiveGen : nil,
                                ownerPid: liveRec.ownerPid
                            )
                        }
                    }
                } else {
                    if catalogGeneration != 0 && effectiveGen != 0 && effectiveGen != catalogGeneration {
                        return nil
                    }
                }
                return ResolvedTarget(
                    point: item.frame.center,
                    frame: item.frame.cgRect,
                    tier: item.source == .ax ? .ax : .som,
                    label: item.label,
                    axIndex: item.source == .ax ? item.index : nil,
                    snapshotId: sid,
                    snapshotGeneration: effectiveGen != 0 ? effectiveGen : nil,
                    ownerPid: item.ownerPid
                )
            }
            if let liveRec = AccessibilityTree.shared.liveVerifiedElementRecord(
                index: eid,
                snapshotId: sid,
                expectedGeneration: catalogGeneration != 0 ? catalogGeneration : nil
            ) {
                return ResolvedTarget(
                    point: liveRec.frame.center,
                    frame: liveRec.frame.cgRect,
                    tier: .ax,
                    label: liveRec.label,
                    axIndex: liveRec.index,
                    snapshotId: sid,
                    snapshotGeneration: liveRec.snapshotGeneration,
                    ownerPid: liveRec.ownerPid
                )
            }
            return nil
        }

        // 2. Semantic target via Tier 0 (AX) -> Tier 1 (ANE Vision OCR) -> Tier 2 (Optional VLA).
        if let target = action.target, !target.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let axSnap: AXWindowSnapshot
            if requirePrivateApp || (privateAppBundleID?.isEmpty == false) {
                guard let privBid = privateAppBundleID?.trimmingCharacters(in: .whitespacesAndNewlines), !privBid.isEmpty else {
                    return nil
                }
                axSnap = AccessibilityTree.shared.capturePrivateApp(
                    bundleID: privBid,
                    appName: privateAppName,
                    maxElements: 80,
                    excludedApps: excludedApps,
                    redactSecrets: privacyShieldEnabled
                )
                guard axSnap.pid > 0 else { return nil }
            } else {
                axSnap = AccessibilityTree.shared.captureFrontmost(
                    maxElements: 80,
                    excludedApps: excludedApps,
                    redactSecrets: privacyShieldEnabled
                )
            }
            if let hit = bestAXMatch(query: target, roleFilter: action.role, nearLabel: action.near, in: axSnap.elements) {
                return ResolvedTarget(
                    point: hit.frame.center,
                    frame: hit.frame.cgRect,
                    tier: .ax,
                    label: hit.label,
                    axIndex: hit.index,
                    snapshotId: axSnap.snapshotId,
                    snapshotGeneration: axSnap.generation,
                    ownerPid: axSnap.pid
                )
            }

            // Capture the display containing the active window (or cursor) for secondary-monitor OCR.
            let focusPoint = axSnap.windowFrame.map { CGPoint(x: $0.midX, y: $0.midY) }
                ?? InputDriver.shared.currentMouseLocation()
            if let raw = try? await ScreenStream.shared.captureLatest(
                excludedApps: excludedApps,
                privateAppBundleID: privateAppBundleID,
                requirePrivateApp: requirePrivateApp,
                nearPoint: focusPoint,
                maxAgeSeconds: 0.5
            ) {
                let visibleSecure = AccessibilityTree.shared.collectAllVisibleSecureFieldRects(
                    in: raw.logicalBounds,
                    excludedApps: excludedApps
                )
                if privacyShieldEnabled && !visibleSecure.coverageComplete {
                    return nil
                }
                let obs: [VNRecognizedTextObservation]
                if privacyShieldEnabled {
                    guard let verifiedObs = try? OCREngine.shared.recognizeThrowing(in: raw.image, accurate: false) else {
                        return nil
                    }
                    obs = verifiedObs
                } else {
                    obs = OCREngine.shared.recognize(in: raw.image, accurate: false)
                }
                let allSecure = axSnap.secureFieldRects + visibleSecure.rects
                let fullSecretRects = privacyShieldEnabled
                    ? PrivacyShield.fullFrameSecretLogicalRects(from: obs, logicalBounds: raw.logicalBounds)
                    : []
                let combinedExcludedRects = allSecure + fullSecretRects

                var nearPt: CGPoint?
                if let near = action.near, !near.isEmpty {
                    nearPt = OCREngine.shared.findText(
                        near,
                        in: obs,
                        logicalBounds: raw.logicalBounds,
                        privacyShieldEnabled: privacyShieldEnabled,
                        excludedLogicalRects: combinedExcludedRects
                    )?.center
                }
                if let ocrHit = OCREngine.shared.findText(
                    target,
                    in: obs,
                    logicalBounds: raw.logicalBounds,
                    privacyShieldEnabled: privacyShieldEnabled,
                    excludedLogicalRects: combinedExcludedRects,
                    nearPoint: nearPt ?? focusPoint
                ) {
                    let ownerPid = AccessibilityTree.shared.windowOwnerAtPoint(ocrHit.center)?.pid
                    return ResolvedTarget(
                        point: ocrHit.center,
                        frame: ocrHit.frame,
                        tier: .ocr,
                        label: ocrHit.text,
                        axIndex: nil,
                        ownerPid: ownerPid
                    )
                }

                // Tier 2: Optional VLA grounding endpoint using full Privacy Shield + cross-window secure-field redaction.
                if !vlaEndpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    if let rendered = FrameRenderer.render(
                        image: raw.image,
                        logicalBounds: raw.logicalBounds,
                        secureFieldLogicalRects: allSecure,
                        additionalSensitiveLogicalRects: fullSecretRects,
                        privacyShieldEnabled: privacyShieldEnabled,
                        maxWidth: 1024,
                        jpegQuality: 0.72
                    ),
                       let normPt = await DirectModelClient.locateTargetPoint(
                           description: target,
                           jpegData: rendered.frame.jpegData,
                           endpointURL: vlaEndpoint
                       ) {
                        let imgX = normPt.x * Double(rendered.frame.encodedWidth)
                        let imgY = normPt.y * Double(rendered.frame.encodedHeight)
                        let logicalPt = rendered.frame.toLogicalPoint(imageX: imgX, imageY: imgY)
                        let box = CGRect(x: logicalPt.x - 18, y: logicalPt.y - 18, width: 36, height: 36)
                        let ownerPid = AccessibilityTree.shared.windowOwnerAtPoint(logicalPt)?.pid
                        return ResolvedTarget(
                            point: logicalPt,
                            frame: box,
                            tier: .vla,
                            label: target,
                            axIndex: nil,
                            ownerPid: ownerPid
                        )
                    }
                }
            }
            return nil
        }

        // 3. Explicit logical screen coordinates.
        if let x = action.x, let y = action.y, x.isFinite, y.isFinite {
            let pt = CGPoint(x: x, y: y)
            let hit = AccessibilityTree.shared.hitTest(at: pt)
            let rect = hit?.frame ?? CGRect(x: x - 14, y: y - 14, width: 28, height: 28)
            return ResolvedTarget(point: pt, frame: rect, tier: .coord, label: hit?.label ?? "", axIndex: nil, ownerPid: hit?.pid)
        }

        return nil
    }
}
