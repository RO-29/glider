import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers
import Vision

public struct RenderedFrame: Sendable {
    public let jpegData: Data
    public let encodedWidth: Int
    public let encodedHeight: Int
    public let logicalBounds: CGRect
    public let frameHash: UInt64
    public let redactedCount: Int
    public let elements: [ElementRecord]

    public func toLogicalPoint(imageX: Double, imageY: Double) -> CGPoint {
        let sx = logicalBounds.width / Double(max(1, encodedWidth))
        let sy = logicalBounds.height / Double(max(1, encodedHeight))
        return CGPoint(
            x: logicalBounds.origin.x + imageX * sx,
            y: logicalBounds.origin.y + imageY * sy
        )
    }

    public func toImagePoint(logicalPoint: CGPoint) -> CGPoint {
        let sx = Double(encodedWidth) / max(1.0, logicalBounds.width)
        let sy = Double(encodedHeight) / max(1.0, logicalBounds.height)
        return CGPoint(
            x: (logicalPoint.x - logicalBounds.origin.x) * sx,
            y: (logicalPoint.y - logicalBounds.origin.y) * sy
        )
    }
}

public enum FrameRenderer {
    /// Downscale, redact secrets and secure fields fail-closed, optionally draw Set-of-Marks, and encode JPEG.
    public static func render(
        image rawImage: CGImage,
        logicalBounds: CGRect,
        secureFieldLogicalRects: [CGRect] = [],
        additionalSensitiveLogicalRects: [CGRect] = [],
        privacyShieldEnabled: Bool = true,
        elementsForSoM: [ElementRecord] = [],
        drawSoM: Bool = false,
        maxWidth: Int = 1280,
        jpegQuality: Double = 0.78
    ) -> (frame: RenderedFrame, observations: [VNRecognizedTextObservation])? {
        let scaled = downscale(rawImage, maxWidth: maxWidth)
        let hash = FrameDiff.dHash(scaled)
        var observations: [VNRecognizedTextObservation] = []
        var working = scaled
        var redactedCount = 0

        if privacyShieldEnabled {
            guard let ocr = try? OCREngine.shared.recognizeThrowing(in: scaled, accurate: false) else {
                return nil
            }
            observations = ocr
            var maskBoxes = PrivacyShield.secretPixelRects(
                from: observations,
                imageWidth: CGFloat(scaled.width),
                imageHeight: CGFloat(scaled.height)
            )
            let combinedLogical = secureFieldLogicalRects + additionalSensitiveLogicalRects
            maskBoxes.append(contentsOf: secureFieldPixelRects(
                combinedLogical,
                within: logicalBounds,
                imageWidth: CGFloat(scaled.width),
                imageHeight: CGFloat(scaled.height)
            ))
            if !maskBoxes.isEmpty {
                guard let masked = PrivacyShield.maskRects(maskBoxes, on: scaled) else {
                    return nil
                }
                working = masked
                redactedCount = maskBoxes.count
            }
        }

        if drawSoM && !elementsForSoM.isEmpty {
            working = drawSetOfMarks(elementsForSoM, on: working, logicalBounds: logicalBounds)
        }

        guard let jpeg = encodeJPEG(working, quality: jpegQuality) else { return nil }
        let frame = RenderedFrame(
            jpegData: jpeg,
            encodedWidth: working.width,
            encodedHeight: working.height,
            logicalBounds: logicalBounds,
            frameHash: hash,
            redactedCount: redactedCount,
            elements: elementsForSoM
        )
        return (frame, observations)
    }

    /// Produce a native-resolution magnified crop with fail-closed secret and secure-field redaction.
    public static func renderMagnifiedCrop(
        from rawImage: CGImage,
        imageLogicalBounds: CGRect,
        cropLogicalRect: CGRect,
        secureFieldLogicalRects: [CGRect] = [],
        additionalSensitiveLogicalRects: [CGRect] = [],
        cursorLogicalPoint: CGPoint? = nil,
        privacyShieldEnabled: Bool = true,
        jpegQuality: Double = 0.85
    ) -> (jpegData: Data, width: Int, height: Int, logicalRect: CGRect)? {
        let clamped = cropLogicalRect.intersection(imageLogicalBounds)
        guard !clamped.isNull, clamped.width >= 16, clamped.height >= 16 else { return nil }

        let sx = CGFloat(rawImage.width) / max(1, imageLogicalBounds.width)
        let sy = CGFloat(rawImage.height) / max(1, imageLogicalBounds.height)
        let minPxX = max(0, Int(floor((clamped.minX - imageLogicalBounds.minX) * sx)))
        let minPxY = max(0, Int(floor((clamped.minY - imageLogicalBounds.minY) * sy)))
        let maxPxX = min(rawImage.width, Int(ceil((clamped.maxX - imageLogicalBounds.minX) * sx)))
        let maxPxY = min(rawImage.height, Int(ceil((clamped.maxY - imageLogicalBounds.minY) * sy)))
        guard maxPxX > minPxX, maxPxY > minPxY else { return nil }
        let cropPx = CGRect(x: minPxX, y: minPxY, width: maxPxX - minPxX, height: maxPxY - minPxY)
        let actualLogicalRect = CGRect(
            x: imageLogicalBounds.minX + CGFloat(minPxX) / sx,
            y: imageLogicalBounds.minY + CGFloat(minPxY) / sy,
            width: CGFloat(maxPxX - minPxX) / sx,
            height: CGFloat(maxPxY - minPxY) / sy
        )
        guard var cropped = rawImage.cropping(to: cropPx) else { return nil }

        if privacyShieldEnabled {
            guard let obs = try? OCREngine.shared.recognizeThrowing(in: cropped, accurate: false) else {
                return nil
            }
            var boxes = PrivacyShield.secretPixelRects(
                from: obs,
                imageWidth: CGFloat(cropped.width),
                imageHeight: CGFloat(cropped.height)
            )
            let combinedLogical = secureFieldLogicalRects + additionalSensitiveLogicalRects
            boxes.append(contentsOf: secureFieldPixelRects(
                combinedLogical,
                within: actualLogicalRect,
                imageWidth: CGFloat(cropped.width),
                imageHeight: CGFloat(cropped.height)
            ))
            if !boxes.isEmpty {
                guard let masked = PrivacyShield.maskRects(boxes, on: cropped) else {
                    return nil
                }
                cropped = masked
            }
        }

        if let cursor = cursorLogicalPoint, actualLogicalRect.contains(cursor) {
            cropped = drawCrosshair(
                on: cropped,
                normalizedX: (cursor.x - actualLogicalRect.origin.x) / max(1, actualLogicalRect.width),
                normalizedYTopLeft: (cursor.y - actualLogicalRect.origin.y) / max(1, actualLogicalRect.height)
            )
        }

        guard let jpeg = encodeJPEG(cropped, quality: jpegQuality) else { return nil }
        return (jpeg, cropped.width, cropped.height, actualLogicalRect)
    }

    public static func secureFieldPixelRects(
        _ logicalRects: [CGRect],
        within logicalBounds: CGRect,
        imageWidth: CGFloat,
        imageHeight: CGFloat
    ) -> [CGRect] {
        guard !logicalRects.isEmpty, logicalBounds.width > 0, logicalBounds.height > 0 else { return [] }
        let sx = imageWidth / max(1, logicalBounds.width)
        let sy = imageHeight / max(1, logicalBounds.height)
        var out: [CGRect] = []
        for sRect in logicalRects {
            let clipped = sRect.intersection(logicalBounds)
            guard !clipped.isNull, clipped.width > 1, clipped.height > 1 else { continue }
            let px = (clipped.origin.x - logicalBounds.origin.x) * sx
            let pw = clipped.width * sx
            let ph = clipped.height * sy
            let pyBottomLeft = imageHeight - ((clipped.origin.y - logicalBounds.origin.y + clipped.height) * sy)
            out.append(CGRect(x: max(0, px - 2), y: max(0, pyBottomLeft - 2), width: pw + 4, height: ph + 4))
        }
        return out
    }

    public static func downscale(_ image: CGImage, maxWidth: Int) -> CGImage {
        guard maxWidth > 0, image.width > maxWidth else { return image }
        let ratio = Double(maxWidth) / Double(image.width)
        let newW = maxWidth
        let newH = max(1, Int((Double(image.height) * ratio).rounded()))
        let cs = image.colorSpace ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: newW,
            height: newH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) ?? CGContext(
            data: nil,
            width: newW,
            height: newH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return image
        }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: newW, height: newH))
        return ctx.makeImage() ?? image
    }

    public static func encodeJPEG(_ image: CGImage, quality: Double) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        let opts: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: max(0.25, min(0.95, quality))
        ]
        CGImageDestinationAddImage(dest, image, opts as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }

    /// Paint crisp numbered badges (`#1`, `#2`, ...) at each interactive element corner.
    public static func drawSetOfMarks(
        _ elements: [ElementRecord],
        on image: CGImage,
        logicalBounds: CGRect
    ) -> CGImage {
        let w = image.width
        let h = image.height
        let cs = image.colorSpace ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return image
        }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))

        let sx = CGFloat(w) / max(1, logicalBounds.width)
        let sy = CGFloat(h) / max(1, logicalBounds.height)
        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 11, nil)

        for item in elements.prefix(90) {
            let r = item.frame.cgRect.intersection(logicalBounds)
            guard !r.isNull, r.width >= 4, r.height >= 4 else { continue }
            let rx = (r.origin.x - logicalBounds.origin.x) * sx
            let rw = r.width * sx
            let rh = r.height * sy
            let ryBL = CGFloat(h) - ((r.origin.y - logicalBounds.origin.y + r.height) * sy)
            let box = CGRect(x: rx, y: ryBL, width: rw, height: rh)

            let accent = item.source == .ax
                ? CGColor(red: 0.08, green: 0.65, blue: 0.96, alpha: 0.92)
                : CGColor(red: 0.96, green: 0.56, blue: 0.12, alpha: 0.92)

            ctx.setStrokeColor(accent)
            ctx.setLineWidth(1.5)
            ctx.stroke(box)

            let label = "\(item.index)"
            let badgeW = max(18, CGFloat(label.count) * 7.5 + 8)
            let badgeH: CGFloat = 16
            let bx = min(CGFloat(w) - badgeW - 1, max(1, box.minX))
            let by = min(CGFloat(h) - badgeH - 1, max(1, box.maxY - badgeH))
            let badgeRect = CGRect(x: bx, y: by, width: badgeW, height: badgeH)

            let pillPath = CGPath(roundedRect: badgeRect, cornerWidth: 4, cornerHeight: 4, transform: nil)
            ctx.setFillColor(accent)
            ctx.addPath(pillPath)
            ctx.fillPath()

            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: CGColor(red: 1, green: 1, blue: 1, alpha: 1)
            ]
            let attrStr = NSAttributedString(string: label, attributes: attrs)
            let line = CTLineCreateWithAttributedString(attrStr)
            let textBounds = CTLineGetBoundsWithOptions(line, [])
            let tx = badgeRect.midX - textBounds.width * 0.5
            let ty = badgeRect.midY - textBounds.height * 0.5 - textBounds.origin.y
            ctx.textPosition = CGPoint(x: tx, y: ty)
            CTLineDraw(line, ctx)
        }

        return ctx.makeImage() ?? image
    }

    private static func drawCrosshair(on image: CGImage, normalizedX: CGFloat, normalizedYTopLeft: CGFloat) -> CGImage {
        let w = image.width
        let h = image.height
        let cs = image.colorSpace ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return image
        }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let cx = normalizedX * CGFloat(w)
        let cy = (1.0 - normalizedYTopLeft) * CGFloat(h)

        ctx.setStrokeColor(CGColor(red: 0.98, green: 0.25, blue: 0.35, alpha: 0.95))
        ctx.setLineWidth(2.0)
        ctx.strokeEllipse(in: CGRect(x: cx - 10, y: cy - 10, width: 20, height: 20))
        ctx.move(to: CGPoint(x: cx - 16, y: cy))
        ctx.addLine(to: CGPoint(x: cx + 16, y: cy))
        ctx.move(to: CGPoint(x: cx, y: cy - 16))
        ctx.addLine(to: CGPoint(x: cx, y: cy + 16))
        ctx.strokePath()
        return ctx.makeImage() ?? image
    }
}
