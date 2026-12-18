import CoreGraphics
import Foundation

public enum FrameDiff {
    /// Compute a 64-bit perceptual dHash (9x8 luma horizontal gradients) in <0.3 ms.
    public static func dHash(_ image: CGImage) -> UInt64 {
        let width = 9
        let height = 8
        var pixels = [UInt8](repeating: 0, count: width * height)
        let colorSpace = CGColorSpaceCreateDeviceGray()
        guard let ctx = CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else {
            return 0
        }
        // Use medium interpolation so downsampling box-averages sub-cell UI changes instead of nearest-neighbor point sampling.
        ctx.interpolationQuality = .medium
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))

        var hash: UInt64 = 0
        var bit: UInt64 = 1
        for row in 0..<height {
            let rowOffset = row * width
            for col in 0..<8 {
                if pixels[rowOffset + col] > pixels[rowOffset + col + 1] {
                    hash |= bit
                }
                bit &<<= 1
            }
        }
        return hash
    }

    public static func dHash(
        _ image: CGImage,
        logicalBounds: CGRect,
        focusPoint: CGPoint?,
        regionSize: CGSize = CGSize(width: 360, height: 260)
    ) -> UInt64 {
        guard let pt = focusPoint,
              logicalBounds.width > 0,
              logicalBounds.height > 0,
              logicalBounds.contains(pt) else {
            return dHash(image)
        }
        let targetLogical = CGRect(
            x: pt.x - regionSize.width * 0.5,
            y: pt.y - regionSize.height * 0.5,
            width: regionSize.width,
            height: regionSize.height
        ).intersection(logicalBounds)
        guard !targetLogical.isNull, targetLogical.width >= 24, targetLogical.height >= 24 else {
            return dHash(image)
        }
        let sx = CGFloat(image.width) / logicalBounds.width
        let sy = CGFloat(image.height) / logicalBounds.height
        let minX = max(0, Int(floor((targetLogical.minX - logicalBounds.minX) * sx)))
        let minY = max(0, Int(floor((targetLogical.minY - logicalBounds.minY) * sy)))
        let maxX = min(image.width, Int(ceil((targetLogical.maxX - logicalBounds.minX) * sx)))
        let maxY = min(image.height, Int(ceil((targetLogical.maxY - logicalBounds.minY) * sy)))
        guard maxX - minX >= 9, maxY - minY >= 8,
              let sub = image.cropping(to: CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)) else {
            return dHash(image)
        }
        return dHash(sub)
    }

    public static func hammingDistance(_ a: UInt64, _ b: UInt64) -> Int {
        (a ^ b).nonzeroBitCount
    }

    public static func hasMeaningfulChange(from a: UInt64, to b: UInt64, thresholdBits: Int = 2) -> Bool {
        hammingDistance(a, b) >= thresholdBits
    }
}
