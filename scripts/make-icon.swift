import AppKit
import CoreGraphics
import Foundation
import ImageIO

let root = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .deletingLastPathComponent()
let resourcesDir = root.appendingPathComponent("Resources", isDirectory: true)
let icnsURL = resourcesDir.appendingPathComponent("AppIcon.icns")
let tempParent = FileManager.default.temporaryDirectory
    .appendingPathComponent("glider-icon-\(UUID().uuidString)", isDirectory: true)
let iconsetDir = tempParent.appendingPathComponent("AppIcon.iconset", isDirectory: true)

try FileManager.default.createDirectory(at: resourcesDir, withIntermediateDirectories: true)
try FileManager.default.createDirectory(at: iconsetDir, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tempParent) }

enum IconError: Error, CustomStringConvertible {
    case contextCreationFailed(Int)
    case imageCreationFailed(Int)

    var description: String {
        switch self {
        case .contextCreationFailed(let size):
            return "Failed to create CGContext for icon size \(size)x\(size)"
        case .imageCreationFailed(let size):
            return "Failed to render CGImage for icon size \(size)x\(size)"
        }
    }
}

func renderIcon(size: Int) throws -> CGImage {
    let s = CGFloat(size)
    let cs = CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(
        data: nil,
        width: size,
        height: size,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
        throw IconError.contextCreationFailed(size)
    }

    let inset = s * 0.06
    let bgRect = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let radius = s * 0.22
    let bgPath = CGPath(roundedRect: bgRect, cornerWidth: radius, cornerHeight: radius, transform: nil)
    ctx.saveGState()
    ctx.addPath(bgPath)
    ctx.clip()

    let colors = [
        CGColor(red: 0.07, green: 0.13, blue: 0.24, alpha: 1.0),
        CGColor(red: 0.04, green: 0.06, blue: 0.11, alpha: 1.0)
    ] as CFArray
    if let grad = CGGradient(colorsSpace: cs, colors: colors, locations: [0, 1]) {
        ctx.drawRadialGradient(
            grad,
            startCenter: CGPoint(x: s * 0.38, y: s * 0.68),
            startRadius: s * 0.06,
            endCenter: CGPoint(x: s * 0.5, y: s * 0.45),
            endRadius: s * 0.65,
            options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
        )
    }

    for (scale, alpha) in [(0.34, 0.22), (0.24, 0.40)] {
        let r = s * CGFloat(scale)
        let ringRect = CGRect(x: s * 0.5 - r, y: s * 0.5 - r, width: r * 2, height: r * 2)
        ctx.setStrokeColor(CGColor(red: 0.22, green: 0.74, blue: 0.97, alpha: CGFloat(alpha)))
        ctx.setLineWidth(max(1.5, s * 0.018))
        ctx.strokeEllipse(in: ringRect)
    }

    // Aerodynamic delta glider silhouette pointing up-right.
    let wing = CGMutablePath()
    wing.move(to: CGPoint(x: s * 0.78, y: s * 0.76))
    wing.addLine(to: CGPoint(x: s * 0.20, y: s * 0.54))
    wing.addLine(to: CGPoint(x: s * 0.44, y: s * 0.46))
    wing.addLine(to: CGPoint(x: s * 0.78, y: s * 0.76))
    wing.closeSubpath()

    let lowerWing = CGMutablePath()
    lowerWing.move(to: CGPoint(x: s * 0.78, y: s * 0.76))
    lowerWing.addLine(to: CGPoint(x: s * 0.49, y: s * 0.43))
    lowerWing.addLine(to: CGPoint(x: s * 0.56, y: s * 0.22))
    lowerWing.addLine(to: CGPoint(x: s * 0.78, y: s * 0.76))
    lowerWing.closeSubpath()

    ctx.setShadow(
        offset: CGSize(width: 0, height: -s * 0.02),
        blur: s * 0.055,
        color: CGColor(red: 0.22, green: 0.74, blue: 0.97, alpha: 0.65)
    )
    ctx.setFillColor(CGColor(red: 0.96, green: 0.99, blue: 1.0, alpha: 1.0))
    ctx.addPath(wing)
    ctx.fillPath()
    ctx.setFillColor(CGColor(red: 0.44, green: 0.85, blue: 1.0, alpha: 0.92))
    ctx.addPath(lowerWing)
    ctx.fillPath()
    ctx.restoreGState()

    ctx.setStrokeColor(CGColor(red: 0.22, green: 0.74, blue: 0.97, alpha: 0.45))
    ctx.setLineWidth(max(1.0, s * 0.014))
    ctx.addPath(bgPath)
    ctx.strokePath()

    guard let image = ctx.makeImage() else {
        throw IconError.imageCreationFailed(size)
    }
    return image
}

let sizes: [(Int, String)] = [
    (16, "icon_16x16.png"),
    (32, "icon_16x16@2x.png"),
    (32, "icon_32x32.png"),
    (64, "icon_32x32@2x.png"),
    (128, "icon_128x128.png"),
    (256, "icon_128x128@2x.png"),
    (256, "icon_256x256.png"),
    (512, "icon_256x256@2x.png"),
    (512, "icon_512x512.png"),
    (1024, "icon_512x512@2x.png")
]

for (px, filename) in sizes {
    let img = try renderIcon(size: px)
    let outURL = iconsetDir.appendingPathComponent(filename)
    guard let dst = CGImageDestinationCreateWithURL(outURL as CFURL, "public.png" as CFString, 1, nil) else {
        fputs("Failed to create PNG destination for \(filename)\n", stderr)
        exit(1)
    }
    CGImageDestinationAddImage(dst, img, nil)
    guard CGImageDestinationFinalize(dst) else {
        fputs("Failed to write \(filename)\n", stderr)
        exit(1)
    }
}

let proc = Process()
proc.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
proc.arguments = ["-c", "icns", iconsetDir.path, "-o", icnsURL.path]
try proc.run()
proc.waitUntilExit()
if proc.terminationStatus != 0 {
    fputs("iconutil failed with status \(proc.terminationStatus)\n", stderr)
    exit(1)
}
print("Generated \(icnsURL.path)")
