import CoreGraphics
import CryptoKit
import Foundation
import Vision

public enum OCREngineError: Error, LocalizedError, Sendable {
    case recognitionFailed(String)

    public var errorDescription: String? {
        switch self {
        case .recognitionFailed(let msg): return "OCR failed: \(msg)"
        }
    }
}

public struct OCRMatch: Sendable, Equatable {
    public let text: String
    public let frame: CGRect
    public let center: CGPoint
    public let confidence: Float

    public init(text: String, frame: CGRect, confidence: Float) {
        self.text = text
        self.frame = frame
        self.center = CGPoint(x: frame.midX, y: frame.midY)
        self.confidence = confidence
    }
}

private struct CachedOCRResult: @unchecked Sendable {
    let contentDigest: Data
    let observations: [VNRecognizedTextObservation]
}

public final class OCREngine: @unchecked Sendable {
    public static let shared = OCREngine()

    private let lock = NSLock()
    private var cache: CachedOCRResult?

    private init() {}

    public func invalidateCache() {
        lock.withLock { cache = nil }
    }

    /// Exact image-content digest so subtle secret edits never reuse stale OCR observations.
    public static func imageContentDigest(_ image: CGImage) -> Data? {
        guard let rawData = image.dataProvider?.data as Data? else { return nil }
        var hasher = SHA256()
        var meta = (image.width, image.height, image.bytesPerRow, image.bitsPerPixel)
        withUnsafeBytes(of: &meta) { hasher.update(bufferPointer: $0) }
        hasher.update(data: rawData)
        return Data(hasher.finalize())
    }

    public func recognizeThrowing(
        in image: CGImage,
        accurate: Bool = false
    ) throws -> [VNRecognizedTextObservation] {
        let digest = accurate ? nil : Self.imageContentDigest(image)
        if let digest, let cached = lock.withLock({ cache }), cached.contentDigest == digest {
            return cached.observations
        }

        var results: [VNRecognizedTextObservation] = []
        var callbackError: Error?
        let request = VNRecognizeTextRequest { req, err in
            if let err {
                callbackError = err
                return
            }
            if let obs = req.results as? [VNRecognizedTextObservation] {
                results = obs
            }
        }
        request.recognitionLevel = accurate ? .accurate : .fast
        request.usesLanguageCorrection = accurate

        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        do {
            try handler.perform([request])
        } catch {
            throw OCREngineError.recognitionFailed(error.localizedDescription)
        }
        if let callbackError {
            throw OCREngineError.recognitionFailed(callbackError.localizedDescription)
        }

        if let digest {
            lock.withLock { cache = CachedOCRResult(contentDigest: digest, observations: results) }
        }
        return results
    }

    public func recognize(
        in image: CGImage,
        frameHash: UInt64? = nil,
        accurate: Bool = false
    ) -> [VNRecognizedTextObservation] {
        (try? recognizeThrowing(in: image, accurate: accurate)) ?? []
    }

    public func findText(
        _ query: String,
        in observations: [VNRecognizedTextObservation],
        logicalBounds: CGRect,
        privacyShieldEnabled: Bool,
        excludedLogicalRects: [CGRect] = [],
        nearPoint: CGPoint? = nil
    ) -> OCRMatch? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let qLow = trimmed.lowercased()
        guard !qLow.isEmpty, !observations.isEmpty else { return nil }

        let paddedExcluded = privacyShieldEnabled ? excludedLogicalRects.map { $0.insetBy(dx: -3, dy: -3) } : []
        let secretIdx = privacyShieldEnabled ? PrivacyShield.secretObservationIndices(in: observations) : []
        var candidates: [(match: OCRMatch, rank: Int)] = []
        for (idx, obs) in observations.enumerated() {
            if secretIdx.contains(idx) { continue }
            let obsLogical = Self.visionToLogical(obs.boundingBox, in: logicalBounds)
            if paddedExcluded.contains(where: { $0.intersects(obsLogical) }) { continue }
            guard let top = obs.topCandidates(1).first else { continue }
            let str = top.string
            if privacyShieldEnabled && PrivacyShield.containsSecret(str) { continue }

            let lineLow = str.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let exactLine = (lineLow == qLow)
            var searchStart = str.startIndex
            while let range = str.range(of: trimmed, options: [.caseInsensitive], range: searchStart..<str.endIndex) {
                let bb: CGRect
                if let subBox = try? top.boundingBox(for: range)?.boundingBox,
                   subBox.width > 0.0005, subBox.height > 0.0005 {
                    bb = subBox
                } else {
                    bb = obs.boundingBox
                }
                let rect = Self.visionToLogical(bb, in: logicalBounds)
                if !paddedExcluded.contains(where: { $0.intersects(rect) }) {
                    let matched = String(str[range])
                    let wordBound = SafetyGate.containsWord(qLow, in: lineLow)
                    let rank = exactLine ? 3 : (wordBound ? 2 : 1)
                    candidates.append((OCRMatch(text: matched, frame: rect, confidence: top.confidence), rank))
                }
                searchStart = range.upperBound
            }
        }

        guard let topRank = candidates.map(\.rank).max() else { return nil }
        let bestPool = candidates.filter { $0.rank == topRank }.map(\.match)
        if let nearPoint {
            return bestPool.min { a, b in
                let da = hypot(a.center.x - nearPoint.x, a.center.y - nearPoint.y)
                let db = hypot(b.center.x - nearPoint.x, b.center.y - nearPoint.y)
                if abs(da - db) > 1.5 { return da < db }
                return a.confidence > b.confidence
            }
        }
        return bestPool.max { $0.confidence < $1.confidence }
    }

    public func extractTextBoxes(
        from observations: [VNRecognizedTextObservation],
        logicalBounds: CGRect,
        privacyShieldEnabled: Bool,
        excludedLogicalRects: [CGRect] = [],
        limit: Int = 80
    ) -> [OCRMatch] {
        let paddedExcluded = privacyShieldEnabled ? excludedLogicalRects.map { $0.insetBy(dx: -3, dy: -3) } : []
        let secretIdx = privacyShieldEnabled ? PrivacyShield.secretObservationIndices(in: observations) : []
        var out: [OCRMatch] = []
        out.reserveCapacity(min(observations.count, limit))
        for (idx, obs) in observations.enumerated() {
            guard out.count < limit else { break }
            if secretIdx.contains(idx) { continue }
            guard let top = obs.topCandidates(1).first else { continue }
            let text = top.string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, text.count <= 80 else { continue }
            if privacyShieldEnabled && PrivacyShield.containsSecret(text) { continue }
            let rect = Self.visionToLogical(obs.boundingBox, in: logicalBounds)
            guard rect.width >= 6, rect.height >= 6 else { continue }
            if paddedExcluded.contains(where: { $0.intersects(rect) }) { continue }
            out.append(OCRMatch(text: text, frame: rect, confidence: top.confidence))
        }
        return out
    }

    public static func visionToLogical(_ bb: CGRect, in logicalBounds: CGRect) -> CGRect {
        CGRect(
            x: logicalBounds.origin.x + bb.origin.x * logicalBounds.width,
            y: logicalBounds.origin.y + (1.0 - bb.origin.y - bb.height) * logicalBounds.height,
            width: bb.width * logicalBounds.width,
            height: bb.height * logicalBounds.height
        )
    }
}
