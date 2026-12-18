import CoreGraphics
import Foundation

public enum CoordinateGrid: Sendable, Equatable {
    case logical
    case screenshotPixels(width: Double, height: Double)
    case normalized1000

    public static func detectForModel(_ modelName: String, imageWidth: Double, imageHeight: Double) -> CoordinateGrid {
        let low = modelName.lowercased()
        if low.contains("qwen3-vl") || low.contains("qwen3.5") || low.contains("qwen2.5-vl")
            || low.contains("holo3") || low.contains("gemini") {
            return .normalized1000
        }
        return .screenshotPixels(width: imageWidth, height: imageHeight)
    }

    public func toLogicalPoint(x: Double, y: Double, logicalBounds: CGRect) -> CGPoint {
        switch self {
        case .logical:
            return CGPoint(x: x, y: y)
        case .normalized1000:
            let nx = min(1000, max(0, x)) / 1000.0
            let ny = min(1000, max(0, y)) / 1000.0
            return CGPoint(
                x: logicalBounds.origin.x + nx * logicalBounds.width,
                y: logicalBounds.origin.y + ny * logicalBounds.height
            )
        case .screenshotPixels(let w, let h):
            let sx = logicalBounds.width / max(1.0, w)
            let sy = logicalBounds.height / max(1.0, h)
            return CGPoint(
                x: logicalBounds.origin.x + x * sx,
                y: logicalBounds.origin.y + y * sy
            )
        }
    }

    public func toLogicalSize(w: Double, h: Double, logicalBounds: CGRect) -> CGSize {
        switch self {
        case .logical:
            return CGSize(width: w, height: h)
        case .normalized1000:
            return CGSize(
                width: (max(0, w) / 1000.0) * logicalBounds.width,
                height: (max(0, h) / 1000.0) * logicalBounds.height
            )
        case .screenshotPixels(let imgW, let imgH):
            return CGSize(
                width: max(0, w) * (logicalBounds.width / max(1.0, imgW)),
                height: max(0, h) * (logicalBounds.height / max(1.0, imgH))
            )
        }
    }
}

public enum ParsedGrammarDirective: Sendable, Equatable {
    case action(BatchAction)
    case taskAdd(String)
    case taskActivate(String)
    case taskDone(String)
    case taskNote(String)
}

/// Line-by-line command grammar parser supporting pixel and 0..1000 normalized grids.
public enum CommandGrammar {
    public static func parseLine(
        _ rawLine: String,
        stepId: String,
        logicalBounds: CGRect,
        grid: CoordinateGrid = .logical,
        snapshotId: String? = nil
    ) -> ParsedGrammarDirective? {
        let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("#"), !trimmed.hasPrefix("//"), !trimmed.hasPrefix("```") else {
            return nil
        }

        let tokens = tokenize(trimmed)
        guard let headRaw = tokens.first else { return nil }
        let head = headRaw.lowercased()

        func mapPt(_ xStr: String, _ yStr: String) -> CGPoint? {
            guard let x = Double(xStr), let y = Double(yStr), x.isFinite, y.isFinite else { return nil }
            return grid.toLogicalPoint(x: x, y: y, logicalBounds: logicalBounds)
        }

        func mapRect(_ xStr: String, _ yStr: String, _ wStr: String, _ hStr: String) -> RectBox? {
            guard let origin = mapPt(xStr, yStr),
                  let w = Double(wStr), let h = Double(hStr), w.isFinite, h.isFinite, w > 0, h > 0 else { return nil }
            let sz = grid.toLogicalSize(w: w, h: h, logicalBounds: logicalBounds)
            return RectBox(x: origin.x, y: origin.y, w: sz.width, h: sz.height)
        }

        func parseElementID(_ tok: String) -> Int? {
            guard tok.hasPrefix("#") else { return nil }
            return Int(tok.dropFirst())
        }

        switch head {
        case "move":
            guard tokens.count >= 3, let pt = mapPt(tokens[1], tokens[2]) else { return nil }
            return .action(BatchAction(id: stepId, op: .hover, x: pt.x, y: pt.y, snapshotId: snapshotId))

        case "click":
            guard tokens.count >= 3, let pt = mapPt(tokens[1], tokens[2]) else { return nil }
            var btn = "left"
            var count = 1
            for extra in tokens.dropFirst(3) {
                let low = extra.lowercased()
                if ["left", "right", "middle"].contains(low) {
                    btn = low
                } else if low.hasPrefix("x"), let n = Int(low.dropFirst()), n >= 1, n <= 3 {
                    count = n
                }
            }
            let op: ActionOp = btn == "right" ? .rightClick : (count >= 2 ? .doubleClick : .click)
            return .action(BatchAction(id: stepId, op: op, x: pt.x, y: pt.y, button: btn, clickCount: count, snapshotId: snapshotId))

        case "double":
            guard tokens.count >= 3, let pt = mapPt(tokens[1], tokens[2]) else { return nil }
            return .action(BatchAction(id: stepId, op: .doubleClick, x: pt.x, y: pt.y, clickCount: 2, snapshotId: snapshotId))

        case "drag":
            guard tokens.count >= 5,
                  let p1 = mapPt(tokens[1], tokens[2]),
                  let p2 = mapPt(tokens[3], tokens[4]) else { return nil }
            return .action(BatchAction(id: stepId, op: .drag, x: p1.x, y: p1.y, toX: p2.x, toY: p2.y, snapshotId: snapshotId))

        case "scroll":
            guard tokens.count >= 5,
                  let pt = mapPt(tokens[1], tokens[2]),
                  let dx = Int(tokens[3]), let dy = Int(tokens[4]) else { return nil }
            return .action(BatchAction(id: stepId, op: .scroll, x: pt.x, y: pt.y, dx: dx, dy: dy, snapshotId: snapshotId))

        case "type":
            if tokens.count >= 3, let eid = parseElementID(tokens[1]) {
                let text = tokens[2]
                return .action(BatchAction(id: stepId, op: .axSetValue, elementId: eid, text: text, snapshotId: snapshotId))
            }
            guard tokens.count >= 2 else { return nil }
            return .action(BatchAction(id: stepId, op: .type, text: tokens[1], snapshotId: snapshotId))

        case "press":
            guard tokens.count >= 2 else { return nil }
            if let eid = parseElementID(tokens[1]) {
                return .action(BatchAction(id: stepId, op: .click, elementId: eid, background: true, snapshotId: snapshotId))
            }
            let keySpec = tokens.dropFirst().joined(separator: "+")
            return .action(BatchAction(id: stepId, op: .key, keys: [keySpec], snapshotId: snapshotId))

        case "focus":
            guard tokens.count >= 2, let eid = parseElementID(tokens[1]) else { return nil }
            return .action(BatchAction(id: stepId, op: .focusElement, elementId: eid, snapshotId: snapshotId))

        case "hold":
            guard tokens.count >= 2 else { return nil }
            if tokens[1].lowercased() == "mouse" {
                let btn = tokens.count >= 3 ? tokens[2].lowercased() : "left"
                return .action(BatchAction(id: stepId, op: .holdMouse, button: btn, snapshotId: snapshotId))
            }
            return .action(BatchAction(id: stepId, op: .holdKey, keys: [tokens[1]], snapshotId: snapshotId))

        case "release":
            guard tokens.count >= 2 else { return nil }
            if tokens[1].lowercased() == "mouse" {
                let btn = tokens.count >= 3 ? tokens[2].lowercased() : "left"
                return .action(BatchAction(id: stepId, op: .releaseMouse, button: btn, snapshotId: snapshotId))
            }
            return .action(BatchAction(id: stepId, op: .releaseKey, keys: [tokens[1]], snapshotId: snapshotId))

        case "wait":
            guard tokens.count >= 2, let ms = Int(tokens[1]) else { return nil }
            return .action(BatchAction(id: stepId, op: .wait, ms: ms, snapshotId: snapshotId))

        case "inspect":
            guard tokens.count >= 5, let rect = mapRect(tokens[1], tokens[2], tokens[3], tokens[4]) else { return nil }
            return .action(BatchAction(id: stepId, op: .inspect, x: rect.x, y: rect.y, w: rect.w, h: rect.h, snapshotId: snapshotId))

        case "say":
            guard tokens.count >= 2 else { return nil }
            return .action(BatchAction(id: stepId, op: .say, text: tokens[1], snapshotId: snapshotId))

        case "done":
            let summary = tokens.count >= 2 ? tokens[1] : "Done."
            return .action(BatchAction(id: stepId, op: .done, text: summary, snapshotId: snapshotId))

        case "task":
            guard tokens.count >= 3 else { return nil }
            switch tokens[1].lowercased() {
            case "add": return .taskAdd(tokens[2])
            case "activate": return .taskActivate(tokens[2])
            case "done": return .taskDone(tokens[2])
            default: return nil
            }

        case "note":
            guard tokens.count >= 2 else { return nil }
            return .taskNote(tokens[1])

        case "open":
            guard tokens.count >= 2 else { return nil }
            let target = tokens[1].trimmingCharacters(in: .whitespacesAndNewlines)
            let low = target.lowercased()
            if low.hasPrefix("http://") || low.hasPrefix("https://") || low.hasPrefix("mailto:") || LocalCommandRouter.looksLikeURL(target) {
                return .action(BatchAction(id: stepId, op: .openURL, url: target, snapshotId: snapshotId))
            }
            return .action(BatchAction(id: stepId, op: .openApp, app: target, snapshotId: snapshotId))

        case "point":
            if tokens.count >= 2, let eid = parseElementID(tokens[1]) {
                let label = tokens.count >= 3 ? tokens[2] : nil
                let ann = OverlayAnnotation(kind: .point, rect: RectBox(x: 0, y: 0, w: 24, h: 24), label: label)
                return .action(BatchAction(id: stepId, op: .annotate, target: nil, elementId: eid, annotation: ann, snapshotId: snapshotId))
            }
            if tokens.count >= 3, let pt = mapPt(tokens[1], tokens[2]) {
                let label = tokens.count >= 4 ? tokens[3] : nil
                let ann = OverlayAnnotation(kind: .point, rect: RectBox(x: pt.x - 12, y: pt.y - 12, w: 24, h: 24), label: label)
                return .action(BatchAction(id: stepId, op: .annotate, annotation: ann, snapshotId: snapshotId))
            }
            guard tokens.count >= 2 else { return nil }
            return .action(BatchAction(id: stepId, op: .point, target: tokens[1], snapshotId: snapshotId))

        case "circle":
            guard tokens.count >= 4, let pt = mapPt(tokens[1], tokens[2]), let r = Double(tokens[3]), r > 0 else { return nil }
            let rSz = grid.toLogicalSize(w: r * 2, h: r * 2, logicalBounds: logicalBounds)
            let label = tokens.count >= 5 ? tokens[4] : nil
            let ann = OverlayAnnotation(kind: .circle, rect: RectBox(x: pt.x - rSz.width * 0.5, y: pt.y - rSz.height * 0.5, w: rSz.width, h: rSz.height), label: label)
            return .action(BatchAction(id: stepId, op: .annotate, annotation: ann, snapshotId: snapshotId))

        case "ellipse":
            guard tokens.count >= 5, let rect = mapRect(tokens[1], tokens[2], tokens[3], tokens[4]) else { return nil }
            let label = tokens.count >= 6 ? tokens[5] : nil
            let ann = OverlayAnnotation(kind: .ellipse, rect: rect, label: label)
            return .action(BatchAction(id: stepId, op: .annotate, annotation: ann, snapshotId: snapshotId))

        case "box":
            guard tokens.count >= 5, let rect = mapRect(tokens[1], tokens[2], tokens[3], tokens[4]) else { return nil }
            let label = tokens.count >= 6 ? tokens[5] : nil
            let ann = OverlayAnnotation(kind: .box, rect: rect, label: label)
            return .action(BatchAction(id: stepId, op: .annotate, annotation: ann, snapshotId: snapshotId))

        case "highlight":
            guard tokens.count >= 5, let rect = mapRect(tokens[1], tokens[2], tokens[3], tokens[4]) else { return nil }
            let label = tokens.count >= 6 ? tokens[5] : nil
            let ann = OverlayAnnotation(kind: .highlight, rect: rect, label: label, colorHex: "#FACC15")
            return .action(BatchAction(id: stepId, op: .annotate, annotation: ann, snapshotId: snapshotId))

        case "arrow":
            guard tokens.count >= 5,
                  let p1 = mapPt(tokens[1], tokens[2]),
                  let p2 = mapPt(tokens[3], tokens[4]) else { return nil }
            // Reject degenerate arrows whose start and end land on the same pixel.
            guard hypot(p2.x - p1.x, p2.y - p1.y) >= 1.0 else { return nil }
            let label = tokens.count >= 6 ? tokens[5] : nil
            let ann = OverlayAnnotation(
                kind: .arrow,
                rect: RectBox(x: p1.x, y: p1.y, w: max(1, abs(p2.x - p1.x)), h: max(1, abs(p2.y - p1.y))),
                endPoint: PointBox(p2),
                label: label
            )
            return .action(BatchAction(id: stepId, op: .annotate, annotation: ann, snapshotId: snapshotId))

        case "freehand", "ink", "marker":
            var pts: [PointBox] = []
            var label: String? = nil
            for tok in tokens.dropFirst() {
                let pair = tok.split(separator: ",")
                if pair.count == 2, let pt = mapPt(String(pair[0]), String(pair[1])) {
                    pts.append(PointBox(pt))
                } else if label == nil {
                    label = tok
                }
            }
            guard pts.count >= 2 else { return nil }
            let xs = pts.map(\.x)
            let ys = pts.map(\.y)
            let minX = xs.min() ?? 0
            let maxX = xs.max() ?? 0
            let minY = ys.min() ?? 0
            let maxY = ys.max() ?? 0
            let isMarker = head == "marker"
            let ann = OverlayAnnotation(
                kind: .freehand,
                rect: RectBox(x: minX, y: minY, w: max(4, maxX - minX), h: max(4, maxY - minY)),
                points: pts,
                lineWidth: isMarker ? 14.0 : 3.5,
                label: label,
                colorHex: isMarker ? "#FACC15" : "#38BDF8"
            )
            return .action(BatchAction(id: stepId, op: .annotate, annotation: ann, snapshotId: snapshotId))

        case "step":
            guard tokens.count >= 5, let num = Int(tokens[1]), let pt = mapPt(tokens[2], tokens[3]) else { return nil }
            let label = tokens[4]
            let ann = OverlayAnnotation(
                kind: .numberedStep,
                rect: RectBox(x: pt.x - 16, y: pt.y - 16, w: 32, h: 32),
                stepNumber: num,
                label: label
            )
            return .action(BatchAction(id: stepId, op: .annotate, annotation: ann, snapshotId: snapshotId))

        case "clear":
            return .action(BatchAction(id: stepId, op: .clearAnnotations, snapshotId: snapshotId))

        default:
            return nil
        }
    }

    public static func tokenize(_ line: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var inQuotes = false
        var escaped = false

        for ch in line {
            if escaped {
                switch ch {
                case "n": current.append("\n")
                case "t": current.append("\t")
                case "\"": current.append("\"")
                case "\\": current.append("\\")
                default: current.append(ch)
                }
                escaped = false
                continue
            }
            if ch == "\\" && inQuotes {
                escaped = true
                continue
            }
            if ch == "\"" {
                if inQuotes {
                    tokens.append(current)
                    current = ""
                    inQuotes = false
                } else {
                    if !current.isEmpty {
                        tokens.append(current)
                        current = ""
                    }
                    inQuotes = true
                }
                continue
            }
            if ch.isWhitespace && !inQuotes {
                if !current.isEmpty {
                    tokens.append(current)
                    current = ""
                }
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty && !inQuotes {
            tokens.append(current)
        }
        return tokens
    }
}

/// Accumulates streamed chunks into complete lines and drops incomplete final lines when truncated.
public struct StreamLineBuffer: Sendable {
    private var remainder: String = ""

    public init() {}

    public mutating func push(_ chunk: String) -> [String] {
        remainder.append(chunk)
        var completed: [String] = []
        while let nl = remainder.firstIndex(of: "\n") {
            let line = String(remainder[..<nl]).trimmingCharacters(in: .whitespacesAndNewlines)
            remainder = String(remainder[remainder.index(after: nl)...])
            if !line.isEmpty {
                completed.append(line)
            }
        }
        return completed
    }

    /// Flush any final line only when the stream completed normally without hitting max_tokens truncation.
    public mutating func finish(truncated: Bool) -> [String] {
        let tail = remainder.trimmingCharacters(in: .whitespacesAndNewlines)
        remainder = ""
        guard !truncated, !tail.isEmpty else { return [] }
        return [tail]
    }
}
