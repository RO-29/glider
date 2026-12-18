import CoreGraphics
import Foundation
import Vision

private struct CompiledPattern: @unchecked Sendable {
    let regex: NSRegularExpression
}

public enum PrivacyShield {
    public static let selfBundleID = "dev.rohit.Glider"

    private static let protectedSystemBundles: Set<String> = [
        "dev.rohit.glider",
        "com.apple.securityagent",
        "com.apple.coreservicesuiagent",
        "com.apple.localauthentication.uiagent",
        "com.apple.keychainaccess",
        "com.apple.passwords"
    ]

    private static let builtInSecretAppTokens: [String] = [
        "1password", "bitwarden", "dashlane", "keepassxc", "lastpass", "enpass", "keychain access"
    ]

    private static let secretRegex: CompiledPattern? = {
        let patterns = [
            #"(?s:-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----.*?(?:-----END [A-Z0-9 ]*PRIVATE KEY-----|$))"#,
            #"(?:postgres|postgresql|mysql|mongodb(?:\+srv)?|redis|amqp|https?)://[^:\s/@]+:[^@\s/]+@"#,
            #"sk-(?:ant-|proj-|live-|test-|or-v1-)?[A-Za-z0-9_\-]{16,}"#,
            #"(?:sk|rk)_(?:live|test)_[A-Za-z0-9]{16,}"#,
            #"whsec_[A-Za-z0-9]{16,}"#,
            #"gh[pousr]_[A-Za-z0-9]{20,}"#,
            #"github_pat_[A-Za-z0-9_]{22,}"#,
            #"glpat-[A-Za-z0-9_\-]{20,}"#,
            #"hf_[A-Za-z0-9]{20,}"#,
            #"npm_[A-Za-z0-9]{20,}"#,
            #"pypi-[A-Za-z0-9_\-]{20,}"#,
            #"AIza[0-9A-Za-z\-_]{25,}"#,
            #"(?:AKIA|ASIA)[0-9A-Z]{16}"#,
            #"AWS_SECRET_ACCESS_KEY\s*[:=]\s*['"]?[A-Za-z0-9/+=]{32,}['"]?"#,
            #"xox[baprs]-[0-9A-Za-z\-]{12,}"#,
            #"gsk_[A-Za-z0-9]{20,}"#,
            #"xai-[A-Za-z0-9]{20,}"#,
            #"(?:Bearer|Basic)\s+[A-Za-z0-9\-_\.\+/=]{16,}"#,
            #"eyJ[A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]{10,}"#,
            #"\b\d{3}-\d{2}-\d{4}\b"#
        ]
        return (try? NSRegularExpression(pattern: "(?:" + patterns.joined(separator: "|") + ")"))
            .map(CompiledPattern.init)
    }()

    private static let cardRegex: CompiledPattern? = {
        (try? NSRegularExpression(pattern: #"\b\d(?:[ \-]?\d){12,15}\b"#)).map(CompiledPattern.init)
    }()

    public static func isProtectedSystemOrSelf(bundleID: String) -> Bool {
        let low = bundleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return protectedSystemBundles.contains(low)
    }

    public static func isAppExcluded(appName: String, bundleID: String, userExcluded: Set<String>) -> Bool {
        let lowName = appName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let lowBundle = bundleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if isProtectedSystemOrSelf(bundleID: lowBundle) { return true }
        if isDefaultVaultApp(appName: lowName, bundleID: lowBundle) { return true }
        for rawItem in userExcluded {
            let item = rawItem.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !item.isEmpty && (lowName == item || lowName.contains(item) || lowBundle.contains(item)) {
                return true
            }
        }
        return false
    }

    public static func isDefaultVaultApp(appName: String, bundleID: String) -> Bool {
        let combined = (appName + " " + bundleID).lowercased()
        return builtInSecretAppTokens.contains { combined.contains($0) }
    }

    /// Fast byte scan skipping regex work for benign UI labels with zero false negatives.
    public static func quickScanNeedsRegex(_ text: String) -> (patternCandidate: Bool, cardCandidate: Bool) {
        let utf8 = text.utf8
        if utf8.count < 11 { return (false, false) }
        var digits = 0
        var sawDash = false
        var sawColon = false
        var sawAt = false
        var sawUnderscoreOrDot = false
        for b in utf8 {
            if b >= 48 && b <= 57 {
                digits += 1
            } else if b == 45 {
                sawDash = true
            } else if b == 58 {
                sawColon = true
            } else if b == 64 {
                sawAt = true
            } else if b == 95 || b == 46 {
                sawUnderscoreOrDot = true
            }
        }
        let maybePattern = sawUnderscoreOrDot
            || (sawDash && (digits >= 9 || text.contains("sk-") || text.contains("glpat-") || text.contains("pypi-") || text.contains("xai-") || text.contains("xox") || text.contains("-----BEGIN")))
            || (sawColon && sawAt && text.contains("://"))
            || text.contains("Bearer ") || text.contains("Basic ")
            || text.contains("AIza") || text.contains("AKIA") || text.contains("ASIA")
            || text.contains("eyJ")
        return (maybePattern, digits >= 13)
    }

    public static func containsSecret(_ text: String) -> Bool {
        let hint = quickScanNeedsRegex(text)
        guard hint.patternCandidate || hint.cardCandidate else { return false }
        let fullRange = NSRange(location: 0, length: (text as NSString).length)
        if hint.patternCandidate, let rx = secretRegex?.regex,
           rx.firstMatch(in: text, range: fullRange) != nil {
            return true
        }
        if hint.cardCandidate, let rx = cardRegex?.regex {
            let ns = text as NSString
            for match in rx.matches(in: text, range: fullRange) {
                if passesLuhn(ns.substring(with: match.range)) {
                    return true
                }
            }
        }
        return false
    }

    public static func redactText(_ input: String) -> String {
        let hint = quickScanNeedsRegex(input)
        guard hint.patternCandidate || hint.cardCandidate else { return input }
        var out = input
        if hint.patternCandidate, let rx = secretRegex?.regex {
            let range = NSRange(location: 0, length: (out as NSString).length)
            out = rx.stringByReplacingMatches(in: out, range: range, withTemplate: "[REDACTED]")
        }
        if hint.cardCandidate, let rx = cardRegex?.regex {
            let ns = out as NSString
            let matches = rx.matches(in: out, range: NSRange(location: 0, length: ns.length))
            for m in matches.reversed() {
                if passesLuhn(ns.substring(with: m.range)) {
                    out = (out as NSString).replacingCharacters(in: m.range, with: "[REDACTED_CARD]")
                }
            }
        }
        return out
    }

    /// Scrub both pattern secrets and exact saved credentials so errors and logs never leak keys.
    public static func scrubSecrets(_ input: String, extraSecrets: [String] = []) -> String {
        var out = redactText(input)
        let secrets = extraSecrets.isEmpty ? KeychainStore.loadAllNonEmptySecrets() : extraSecrets
        for secret in secrets where secret.count >= 6 {
            out = out.replacingOccurrences(of: secret, with: "[REDACTED_KEY]")
        }
        return out
    }

    public static func passesLuhn(_ raw: String) -> Bool {
        let digits = raw.compactMap(\.wholeNumberValue)
        guard digits.count >= 13, digits.count <= 16 else { return false }
        if Set(digits).count <= 2 { return false }
        var sum = 0
        for (idx, d) in digits.reversed().enumerated() {
            if idx % 2 == 1 {
                let doubled = d * 2
                sum += doubled > 9 ? doubled - 9 : doubled
            } else {
                sum += d
            }
        }
        return sum % 10 == 0
    }

    /// Paint opaque dark masks over secret boxes in bottom-left CGContext pixel coordinates. Fails closed (returns nil).
    public static func maskRects(_ rects: [CGRect], on image: CGImage) -> CGImage? {
        guard !rects.isEmpty else { return image }
        let cs = image.colorSpace ?? CGColorSpaceCreateDeviceRGB()
        let ctx = CGContext(
            data: nil,
            width: image.width,
            height: image.height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) ?? CGContext(
            data: nil,
            width: image.width,
            height: image.height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
        guard let ctx else { return nil }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        ctx.setFillColor(CGColor(red: 0.05, green: 0.05, blue: 0.07, alpha: 1.0))
        for rect in rects {
            ctx.fill(rect)
        }
        return ctx.makeImage()
    }

    /// Shared secret observation index detector (single-line, PEM blocks, and 2-to-3-line soft-wrapped secrets).
    public static func secretObservationIndices(in observations: [VNRecognizedTextObservation]) -> Set<Int> {
        var lines: [(idx: Int, text: String, box: CGRect)] = []
        lines.reserveCapacity(observations.count)
        for (idx, obs) in observations.enumerated() {
            if let text = obs.topCandidates(1).first?.string {
                lines.append((idx, text, obs.boundingBox))
            }
        }
        return secretLineIndices(in: lines)
    }

    public static func secretLineIndices(in lines: [(idx: Int, text: String, box: CGRect)]) -> Set<Int> {
        var masked = Set<Int>()
        for item in lines {
            let upper = item.text.uppercased()
            if containsSecret(item.text)
                || (upper.contains("BEGIN") && upper.contains("PRIVATE KEY"))
                || (upper.contains("-----END") && upper.contains("PRIVATE KEY-----")) {
                masked.insert(item.idx)
            }
        }
        let sorted = lines.sorted { a, b in
            if abs(a.box.midY - b.box.midY) > 0.002 { return a.box.midY > b.box.midY }
            return a.box.minX < b.box.minX
        }
        if sorted.count >= 2 {
            for pos in 0..<(sorted.count - 1) {
                let a = sorted[pos]
                let b = sorted[pos + 1]
                let avgH = max(0.004, (a.box.height + b.box.height) * 0.5)
                let gapAB = a.box.midY - b.box.midY
                if gapAB >= 0, gapAB <= avgH * 2.2,
                   !(masked.contains(a.idx) && masked.contains(b.idx)),
                   containsSecret(a.text + b.text) {
                    masked.insert(a.idx)
                    masked.insert(b.idx)
                }
                if pos + 2 < sorted.count {
                    let c = sorted[pos + 2]
                    let avgHBC = max(0.004, (b.box.height + c.box.height) * 0.5)
                    let gapBC = b.box.midY - c.box.midY
                    if gapAB >= 0, gapAB <= avgH * 2.2,
                       gapBC >= 0, gapBC <= avgHBC * 2.2,
                       !(masked.contains(a.idx) && masked.contains(b.idx) && masked.contains(c.idx)),
                       containsSecret(a.text + b.text + c.text) {
                        masked.insert(a.idx)
                        masked.insert(b.idx)
                        masked.insert(c.idx)
                    }
                }
            }
        }
        return masked
    }

    public static func secretPixelRects(
        from observations: [VNRecognizedTextObservation],
        imageWidth: CGFloat,
        imageHeight: CGFloat
    ) -> [CGRect] {
        guard !observations.isEmpty else { return [] }
        let padX: CGFloat = 6
        let padY: CGFloat = 4

        func boxRect(_ bb: CGRect) -> CGRect {
            CGRect(
                x: max(0, bb.origin.x * imageWidth - padX),
                y: max(0, bb.origin.y * imageHeight - padY),
                width: min(imageWidth, bb.width * imageWidth + padX * 2),
                height: min(imageHeight, bb.height * imageHeight + padY * 2)
            )
        }

        let secretIdx = secretObservationIndices(in: observations)
        var rects: [CGRect] = []
        for idx in secretIdx.sorted() {
            let obs = observations[idx]
            let bb = obs.boundingBox
            let upper = (obs.topCandidates(1).first?.string ?? "").uppercased()
            if upper.contains("BEGIN") && upper.contains("PRIVATE KEY") {
                let dropH = min(bb.origin.y * imageHeight, max(160, bb.height * imageHeight * 14))
                rects.append(CGRect(
                    x: max(0, bb.origin.x * imageWidth - padX),
                    y: max(0, bb.origin.y * imageHeight - dropH),
                    width: min(imageWidth, max(bb.width * imageWidth * 1.4, 380) + padX * 2),
                    height: dropH + bb.height * imageHeight + padY * 2
                ))
            } else if upper.contains("-----END") && upper.contains("PRIVATE KEY-----") {
                let topEdge = bb.maxY * imageHeight
                let riseH = min(max(0, imageHeight - topEdge), max(160, bb.height * imageHeight * 14))
                let y = max(0, bb.origin.y * imageHeight - padY)
                rects.append(CGRect(
                    x: max(0, bb.origin.x * imageWidth - padX),
                    y: y,
                    width: min(imageWidth, max(bb.width * imageWidth * 1.4, 380) + padX * 2),
                    height: min(max(0, imageHeight - y), riseH + bb.height * imageHeight + padY * 2)
                ))
            } else {
                rects.append(boxRect(bb))
            }
        }
        return rects
    }

    /// Project full-resolution Vision OCR secret boxes into logical screen rects so downscaled frames and zoom crops stay masked.
    public static func fullFrameSecretLogicalRects(
        from observations: [VNRecognizedTextObservation],
        logicalBounds: CGRect
    ) -> [CGRect] {
        guard !observations.isEmpty else { return [] }
        var out: [CGRect] = []
        for idx in secretObservationIndices(in: observations) {
            let obs = observations[idx]
            let box = OCREngine.visionToLogical(obs.boundingBox, in: logicalBounds)
            let upper = (obs.topCandidates(1).first?.string ?? "").uppercased()
            if upper.contains("BEGIN") && upper.contains("PRIVATE KEY") {
                let drop = max(160, box.height * 14)
                out.append(CGRect(
                    x: box.minX - 6,
                    y: box.minY - 4,
                    width: max(box.width * 1.4, 380) + 12,
                    height: drop + box.height + 8
                ))
            } else if upper.contains("-----END") && upper.contains("PRIVATE KEY-----") {
                let rise = max(160, box.height * 14)
                out.append(CGRect(
                    x: box.minX - 6,
                    y: max(logicalBounds.minY, box.minY - rise),
                    width: max(box.width * 1.4, 380) + 12,
                    height: rise + box.height + 8
                ))
            } else {
                out.append(box.insetBy(dx: -6, dy: -4))
            }
        }
        return out
    }
}
