import CoreGraphics
import Foundation
import ImageIO
import XCTest
@testable import GliderCore

final class VisionAndGroundingTests: XCTestCase {
    private func makeTestImage(width: Int, height: Int, stripeX: Int) -> CGImage {
        let cs = CGColorSpaceCreateDeviceRGB()
        let ctx = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.setFillColor(CGColor(red: 0.1, green: 0.15, blue: 0.25, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.setFillColor(CGColor(red: 0.95, green: 0.95, blue: 0.95, alpha: 1))
        ctx.fill(CGRect(x: stripeX, y: 10, width: width / 4, height: height - 20))
        return ctx.makeImage()!
    }

    private func decodeJPEG(_ data: Data) -> CGImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(src, 0, nil)
    }

    private func pixelRed(in image: CGImage, x: Int, yTopLeft: Int) -> UInt8? {
        let cs = CGColorSpaceCreateDeviceRGB()
        var rgba = [UInt8](repeating: 0, count: image.width * image.height * 4)
        guard let ctx = CGContext(
            data: &rgba, width: image.width, height: image.height,
            bitsPerComponent: 8, bytesPerRow: image.width * 4,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let offset = (yTopLeft * image.width + x) * 4
        return rgba[offset]
    }

    func testDHashDetectsVisualChangesAndIsStableForIdenticalFrames() {
        let a = makeTestImage(width: 160, height: 90, stripeX: 10)
        let aCopy = makeTestImage(width: 160, height: 90, stripeX: 10)
        let b = makeTestImage(width: 160, height: 90, stripeX: 100)

        let ha = FrameDiff.dHash(a)
        let haCopy = FrameDiff.dHash(aCopy)
        let hb = FrameDiff.dHash(b)

        XCTAssertEqual(ha, haCopy)
        XCTAssertEqual(FrameDiff.hammingDistance(ha, haCopy), 0)
        XCTAssertFalse(FrameDiff.hasMeaningfulChange(from: ha, to: haCopy))
        XCTAssertGreaterThan(FrameDiff.hammingDistance(ha, hb), 2)
        XCTAssertTrue(FrameDiff.hasMeaningfulChange(from: ha, to: hb))
    }

    func testFrameRendererProducesSetOfMarksAndMagnifiedCrop() {
        let img = makeTestImage(width: 800, height: 500, stripeX: 200)
        let bounds = CGRect(x: 0, y: 0, width: 800, height: 500)
        let el = ElementRecord(
            index: 1,
            source: .ax,
            role: "AXButton",
            label: "Save",
            frame: RectBox(x: 100, y: 100, w: 90, h: 32)
        )

        let rendered = FrameRenderer.render(
            image: img,
            logicalBounds: bounds,
            secureFieldLogicalRects: [],
            privacyShieldEnabled: false,
            elementsForSoM: [el],
            drawSoM: true,
            maxWidth: 640,
            jpegQuality: 0.75
        )
        XCTAssertNotNil(rendered)
        XCTAssertEqual(rendered?.frame.encodedWidth, 640)
        XCTAssertFalse(rendered?.frame.jpegData.isEmpty ?? true)

        let crop = FrameRenderer.renderMagnifiedCrop(
            from: img,
            imageLogicalBounds: bounds,
            cropLogicalRect: CGRect(x: 100, y: 100, width: 120, height: 120),
            cursorLogicalPoint: CGPoint(x: 160, y: 160),
            privacyShieldEnabled: false,
            jpegQuality: 0.8
        )
        XCTAssertNotNil(crop)
        XCTAssertFalse(crop?.jpegData.isEmpty ?? true)
        XCTAssertEqual(crop?.width, 120)
    }

    func testMagnifiedCropMasksSecureFieldsWithTopLeftOrientationOnNegativeMonitorOrigin() throws {
        // 200x200 2x Retina image covering logical bounds (-200, 0, 100, 100).
        let cs = CGColorSpaceCreateDeviceRGB()
        let ctx = try XCTUnwrap(CGContext(
            data: nil, width: 200, height: 200, bitsPerComponent: 8, bytesPerRow: 200 * 4,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 200, height: 200))
        let whiteImg = try XCTUnwrap(ctx.makeImage())

        let logicalBounds = CGRect(x: -200, y: 0, width: 100, height: 100)
        // Secure password box near top-left of the crop region in logical top-left coordinates.
        let secureField = CGRect(x: -190, y: 10, width: 40, height: 20)
        let cropRect = CGRect(x: -200, y: 0, width: 80, height: 80)

        let crop = try XCTUnwrap(FrameRenderer.renderMagnifiedCrop(
            from: whiteImg,
            imageLogicalBounds: logicalBounds,
            cropLogicalRect: cropRect,
            secureFieldLogicalRects: [secureField],
            privacyShieldEnabled: true,
            jpegQuality: 0.95
        ))
        let decoded = try XCTUnwrap(decodeJPEG(crop.jpegData))
        // Inside secureField in 2x crop pixels: x = (-170 - -200)*2 = 60, yTopLeft = 20*2 = 40 -> dark masked pixel.
        let maskedRed = try XCTUnwrap(pixelRed(in: decoded, x: 60, yTopLeft: 40))
        // Bottom area of crop outside secureField (yTopLeft = 140) stays bright white.
        let unmaskedRed = try XCTUnwrap(pixelRed(in: decoded, x: 60, yTopLeft: 140))
        XCTAssertLessThan(maskedRed, 45)
        XCTAssertGreaterThan(unmaskedRed, 220)

        // Additional full-frame secret rects must also mask regions inside a magnified crop with no recognizable local text.
        let fullFrameSecretRect = CGRect(x: -160, y: 50, width: 30, height: 15)
        let cropWithSecret = try XCTUnwrap(FrameRenderer.renderMagnifiedCrop(
            from: whiteImg,
            imageLogicalBounds: logicalBounds,
            cropLogicalRect: cropRect,
            secureFieldLogicalRects: [],
            additionalSensitiveLogicalRects: [fullFrameSecretRect],
            privacyShieldEnabled: true,
            jpegQuality: 0.95
        ))
        let decodedSecret = try XCTUnwrap(decodeJPEG(cropWithSecret.jpegData))
        let secretMaskedRed = try XCTUnwrap(pixelRed(in: decodedSecret, x: 110, yTopLeft: 114))
        let secretCleanRed = try XCTUnwrap(pixelRed(in: decodedSecret, x: 20, yTopLeft: 20))
        XCTAssertLessThan(secretMaskedRed, 45)
        XCTAssertGreaterThan(secretCleanRed, 220)
    }

    func testFuseCatalogDeduplicatesOverlappingOCRAndDisambiguatesWithNearLandmark() {
        let ax = [
            ElementRecord(index: 1, source: .ax, role: "AXButton", label: "Save", frame: RectBox(x: 100, y: 100, w: 80, h: 30)),
            ElementRecord(index: 2, source: .ax, role: "AXStaticText", label: "Billing", frame: RectBox(x: 460, y: 100, w: 80, h: 24)),
            ElementRecord(index: 3, source: .ax, role: "AXButton", label: "Save", frame: RectBox(x: 500, y: 140, w: 80, h: 30)),
        ]
        let ocr = [
            OCRMatch(text: "Save", frame: CGRect(x: 102, y: 102, width: 76, height: 26), confidence: 0.99),
            OCRMatch(text: "Export CSV", frame: CGRect(x: 100, y: 300, width: 110, height: 24), confidence: 0.95),
        ]

        let fused = ElementResolver.fuseCatalog(axElements: ax, ocrBoxes: ocr)
        XCTAssertEqual(fused.count, 4)
        XCTAssertEqual(fused.last?.label, "Export CSV")
        XCTAssertEqual(fused.last?.source, .ocr)

        let nearBilling = ElementResolver.bestAXMatch(
            query: "Save",
            roleFilter: "Button",
            nearLabel: "Billing",
            in: fused
        )
        XCTAssertEqual(nearBilling?.index, 3)
    }
}
