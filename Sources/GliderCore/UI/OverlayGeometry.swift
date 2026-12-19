import AppKit
import CoreGraphics
import Foundation
import ImageIO
import SwiftUI

public enum OverlayGeometry {
    // Choose a quadratic Bezier control point curving toward the side with the most free space inside bounds.
    public nonisolated static func curvedArrowControlPoint(
        from start: CGPoint,
        to end: CGPoint,
        in bounds: CGRect
    ) -> CGPoint {
        let mid = CGPoint(x: (start.x + end.x) * 0.5, y: (start.y + end.y) * 0.5)
        let dx = end.x - start.x
        let dy = end.y - start.y
        let len = hypot(dx, dy)
        guard len >= 1.0 else { return mid }

        let bow = min(56.0, max(16.0, len * 0.22))
        let nx = -dy / len
        let ny = dx / len
        let c1 = CGPoint(x: mid.x + nx * bow, y: mid.y + ny * bow)
        let c2 = CGPoint(x: mid.x - nx * bow, y: mid.y - ny * bow)

        let chosen = edgeClearance(of: c1, in: bounds) >= edgeClearance(of: c2, in: bounds) ? c1 : c2
        guard bounds.width > 24, bounds.height > 24 else { return chosen }
        let safe = bounds.insetBy(dx: 8, dy: 8)
        return CGPoint(
            x: min(max(chosen.x, safe.minX), safe.maxX),
            y: min(max(chosen.y, safe.minY), safe.maxY)
        )
    }

    private nonisolated static func edgeClearance(of point: CGPoint, in bounds: CGRect) -> CGFloat {
        min(
            point.x - bounds.minX,
            bounds.maxX - point.x,
            point.y - bounds.minY,
            bounds.maxY - point.y
        )
    }

    // Smooth a polyline into a quadratic Bezier curve through segment midpoints.
    public nonisolated static func smoothedCGPath(points: [CGPoint]) -> CGPath {
        let path = CGMutablePath()
        guard points.count >= 2 else { return path }
        path.move(to: points[0])
        if points.count == 2 {
            path.addLine(to: points[1])
            return path
        }
        let firstMid = CGPoint(
            x: (points[0].x + points[1].x) * 0.5,
            y: (points[0].y + points[1].y) * 0.5
        )
        path.addLine(to: firstMid)
        for i in 1..<(points.count - 1) {
            let mid = CGPoint(
                x: (points[i].x + points[i + 1].x) * 0.5,
                y: (points[i].y + points[i + 1].y) * 0.5
            )
            path.addQuadCurve(to: mid, control: points[i])
        }
        if let last = points.last {
            path.addLine(to: last)
        }
        return path
    }

    public nonisolated static func smoothedPath(points: [CGPoint]) -> Path {
        Path(smoothedCGPath(points: points))
    }

    // Evaluate a cubic-eased curved cursor swoop with perpendicular bow capped at maxBow (<= 16 pt).
    public nonisolated static func swoopPoint(
        from start: CGPoint,
        to end: CGPoint,
        progress rawT: CGFloat,
        maxBow: CGFloat = 16.0
    ) -> CGPoint {
        let clamped = min(max(rawT, 0), 1)
        let t = 1.0 - pow(1.0 - clamped, 3.0)
        let dx = end.x - start.x
        let dy = end.y - start.y
        let dist = hypot(dx, dy)
        if dist < 6.0 {
            return CGPoint(x: start.x + dx * t, y: start.y + dy * t)
        }

        let bow = min(max(0, maxBow), dist * 0.08)
        var nx = -dy / dist
        var ny = dx / dist
        if ny > 0 {
            nx = -nx
            ny = -ny
        }
        let control = CGPoint(
            x: (start.x + end.x) * 0.5 + nx * bow,
            y: (start.y + end.y) * 0.5 + ny * bow
        )
        let omt = 1.0 - t
        return CGPoint(
            x: omt * omt * start.x + 2.0 * omt * t * control.x + t * t * end.x,
            y: omt * omt * start.y + 2.0 * omt * t * control.y + t * t * end.y
        )
    }

    public nonisolated static func swoopDurationSeconds(
        distance: CGFloat,
        speed: CursorSpeed,
        reduceMotion: Bool
    ) -> Double {
        if reduceMotion || speed == .instant || distance < 4.0 {
            return 0
        }
        let fraction = Double(min(max(distance / 1200.0, 0.0), 1.0))
        switch speed {
        case .instant:
            return 0
        case .fast:
            return 0.18 + fraction * 0.06
        case .smooth:
            return 0.22 + fraction * 0.10
        case .teaching:
            return 0.28 + fraction * 0.14
        }
    }

    // Composite smoothed Screen-Pen strokes onto an already-redacted JPEG image via CoreGraphics.
    public nonisolated static func compositeStrokes(
        _ strokes: [ScreenPenStroke],
        ontoJPEG jpegData: Data,
        canvasSize: CGSize
    ) -> Data? {
        guard canvasSize.width > 0, canvasSize.height > 0,
              let src = CGImageSourceCreateWithData(jpegData as CFData, nil),
              let baseImage = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            return nil
        }

        let pixelW = baseImage.width
        let pixelH = baseImage.height
        guard pixelW > 0, pixelH > 0,
              let ctx = CGContext(
                  data: nil,
                  width: pixelW,
                  height: pixelH,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return nil
        }

        ctx.interpolationQuality = .high
        ctx.draw(baseImage, in: CGRect(x: 0, y: 0, width: pixelW, height: pixelH))

        let sx = CGFloat(pixelW) / canvasSize.width
        let sy = CGFloat(pixelH) / canvasSize.height
        let scaleAvg = max(0.5, (sx + sy) * 0.5)

        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)

        for stroke in strokes where stroke.points.count >= 2 {
            let mapped = stroke.points.map { pt in
                CGPoint(x: pt.x * sx, y: CGFloat(pixelH) - pt.y * sy)
            }
            let cgPath = smoothedCGPath(points: mapped)
            let lineW = max(2.0, stroke.lineWidth * scaleAvg)

            // Draw subtle dark rim first so ink stays visible on both bright and dark windows.
            ctx.setStrokeColor(CGColor(red: 0, green: 0, blue: 0, alpha: 0.45))
            ctx.setLineWidth(lineW + 3.0)
            ctx.addPath(cgPath)
            ctx.strokePath()

            let rgb = parseHexRGB(stroke.colorHex)
            ctx.setStrokeColor(CGColor(red: rgb.r, green: rgb.g, blue: rgb.b, alpha: 0.96))
            ctx.setLineWidth(lineW)
            ctx.addPath(cgPath)
            ctx.strokePath()
        }

        guard let composited = ctx.makeImage() else { return nil }
        return FrameRenderer.encodeJPEG(composited, quality: 0.82)
    }

    public nonisolated static func makeThumbnailJPEG(from jpegData: Data, maxWidth: Int = 280) -> Data? {
        guard maxWidth >= 32,
              let src = CGImageSourceCreateWithData(jpegData as CFData, nil),
              let baseImage = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            return nil
        }
        let origW = baseImage.width
        let origH = baseImage.height
        guard origW > 0, origH > 0 else { return nil }
        if origW <= maxWidth {
            return jpegData
        }
        let scale = Double(maxWidth) / Double(origW)
        let outW = maxWidth
        let outH = max(1, Int((Double(origH) * scale).rounded()))
        guard let ctx = CGContext(
            data: nil,
            width: outW,
            height: outH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        ctx.interpolationQuality = .medium
        ctx.draw(baseImage, in: CGRect(x: 0, y: 0, width: outW, height: outH))
        guard let scaled = ctx.makeImage() else { return nil }
        return FrameRenderer.encodeJPEG(scaled, quality: 0.72)
    }

    public nonisolated static func preparePastedImageJPEG(
        _ image: NSImage,
        maxDimension: Int = 1280,
        quality: Double = 0.78
    ) -> AttachedImageDraft? {
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return nil
        }
        let origW = cg.width
        let origH = cg.height
        guard origW > 0, origH > 0 else { return nil }
        let longest = max(origW, origH)
        let scale = longest > maxDimension ? (Double(maxDimension) / Double(longest)) : 1.0
        let outW = max(1, Int((Double(origW) * scale).rounded()))
        let outH = max(1, Int((Double(origH) * scale).rounded()))

        let finalImage: CGImage
        if outW == origW && outH == origH {
            finalImage = cg
        } else {
            guard let ctx = CGContext(
                data: nil,
                width: outW,
                height: outH,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else {
                return nil
            }
            ctx.interpolationQuality = .high
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: outW, height: outH))
            guard let scaled = ctx.makeImage() else { return nil }
            finalImage = scaled
        }

        guard let jpeg = FrameRenderer.encodeJPEG(finalImage, quality: quality) else { return nil }
        return AttachedImageDraft(
            jpegData: jpeg,
            label: "Image attached",
            pixelWidth: outW,
            pixelHeight: outH,
            isScreenPen: false
        )
    }

    private nonisolated static func parseHexRGB(_ hex: String) -> (r: CGFloat, g: CGFloat, b: CGFloat) {
        let cleaned = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var value: UInt64 = 0
        Scanner(string: cleaned).scanHexInt64(&value)
        guard cleaned.count == 6 else {
            return (0.22, 0.74, 0.97)
        }
        return (
            CGFloat((value >> 16) & 0xFF) / 255.0,
            CGFloat((value >> 8) & 0xFF) / 255.0,
            CGFloat(value & 0xFF) / 255.0
        )
    }
}
